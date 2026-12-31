- 状态：持续中
- 类型：计划
- 涵盖：venera 导入链路改造（新增「已下载清单收藏夹」引导、`.js` 源真正装载、下载目录处理方式选择、文案人性化重写）+ 新增「匹配队列」（反向搜索补全元数据、三档筛选、按源并发调度、可选迁移文件）+ 配套的并发调度器（不同源并发、同源串行）。
- 创建时间：2026-12-08 11:40
- 最后修改时间：2026-12-22（§15 T1/T2 已执行，见 §15.13）
- 来源：用户 2026-12-08 会话需求
- 关联计划：69（venera 包导入，已完成）、70（导入指引与暂存区，已完成）、71（下载目录选择引导）、73（JS 源运行时）、88（JS 源真实兼容度与 API 补全）
- 前置结论：73 §16（编码器 + JM 调度器）、88 §9.2（安装期白名单）已落地；88 §9.3 记录「同 key 静默覆盖」是导入的硬约束

# 89 · 计划 · venera 导入改造与匹配队列

## 0. 结论摘要

现有 venera 导入（69/70）能搬收藏、历史、账号、Cookie，但有三个缺口：

1. **`.js` 源被丢弃** —— `user_data_transfer_venera.dart:889` 只提取 key 不保留字节，`venera_import_service.dart:189` 直接 `continue`。JS 源引擎（73/77/88）已具备运行能力，这条限制过时。
2. **已下载数据认不出来** —— venera 的 `local.db` 和我们的 `download` 表字段不同（60 号调研 §D1），无法直接映射。
3. **缺元数据的条目没人补** —— 收藏里有些条目只有标题、没有源、没有标签/作者/封面。

本计划的做法：

- 让用户在 venera 里把「已下载」全选塞进一个**指定名字的本地收藏夹**（`PicaKeep-已下载`），导入时按名字认领 → 解决缺口 2，不用解析 `local.db`
- 导入后按「收藏夹补大部分、匹配队列补剩余」两段式补全 → 解决缺口 3
- `.js` 真正装进引擎 → 解决缺口 1
- 新增**匹配队列**：三档（覆盖/未覆盖/已匹配）、反向搜索、按源并发调度、可选迁移文件

## 1. 事实基线

### 1.1 现状（代码位置）

| 项 | 位置 | 现状 |
|---|---|---|
| `.js` 丢弃 | `lib/foundation/user_data_transfer_venera.dart:889-892` | 只提取 key，不保留字节 |
| `.js` 跳过写入 | `lib/foundation/venera_import_service.dart:189-190` | `if (baseName.endsWith('.js')) continue;` |
| 「本仓不能运行」警告 | `lib/foundation/user_data_transfer_venera.dart:814-815` | 需删除 |
| 「更新信息」字段 | `lib/foundation/local_favorite_group_service.dart:1625-1633` | 只能更新 `name/author/tags/coverPath` 四个 |
| 匹配队列 | `lib/pages/venera_import_management_page.dart:54-56` | 占位：`SnackBar('匹配队列功能开发中')` |
| 引导步骤枚举 | `lib/pages/settings/import_guide_page.dart:105-116` | `welcome/packageKind/packageFile/hasOldDownloads/setupDownloadDir/veneraMode/veneraSource/veneraTarget/running/result` |

### 1.2 关键约束

- **venera 收藏夹名即 SQLite 表名**（`favorites.dart:523-536`）：`create table "$name"(...)`，名字直接拼进 SQL。校验只有「非空 / ≤50 字符 / 不重名」（`favorite_actions.dart:68-78`），**不过滤特殊字符**。
- **`PicaKeep-已下载` 这个名字是安全的**：11 字符、无引号、无分号；但 SQLite 表名默认不区分大小写，**导入时必须按不区分大小写匹配**。
- **`install` 对同 key 静默覆盖**（88 §9.3）：`nhentai` 六个文件共用 key，只有 `nhentai(4).js` 能装上。导入必须检测冲突并报告。
- **导入时不调 `init()`**（88 §5.3）：否则 38 源 × 最长 20s 超时，导入卡十几分钟。

## 2. 用户已定的设计决策

| # | 决策 | 说明 |
|---|---|---|
| D1 | 收藏夹名 `PicaKeep-已下载` | 引导页给复制按钮，用户也可手打 |
| D2 | 引导新增 A1/A2 两步 | 选包+选文件之后才出现（选了 venera 才走这条） |
| D3 | 「跳过」= 静默 | 之后不再提「没找到」 |
| D4 | 「我已建好」不即时校验 | 校验留到导入解析阶段；找不到时提示并返回第 3 步 |
| D5 | 仅检查条件 | 只有「文件也要」模式才检查收藏夹；「只要数据」不检查 |
| D6 | 两个下载目录并存 | 本应用目录照选；venera 目录作为来源 |
| D7 | 文件处理由用户选 | 匹配页面勾选「迁移到本应用目录」，默认不迁移 |
| D8 | 迁移前提 | 元数据完整才迁移；匹配失败的不动 |
| D9 | 三档互斥 | 覆盖（有源）/ 未覆盖（无源）/ 已匹配（完成）；匹配成功即从前者**移到**已匹配 |
| D10 | 封面只记 URL | 没有封面缓存才下载 |
| D11 | 「更新信息」与匹配队列是同一套能力 | 收藏页单条 = 匹配页批量 |
| D12 | 调度：不同源并发、同源串行 1 | 用户原话 |
| D13 | 匹配页面两个入口 | 引导结果页 + 工具页，同一功能两套外壳 |
| D14 | 匹配可暂停/取消/续跑 | 失败的不动，后续从工具页继续 |
| D15 | 文案要「说人话」 | 现有文案是全是实现术语，需重写 |

## 3. 引导流程图（最终）

```
0 welcome
    ↓
1 packageKind            ← 选 .picadata / .venera
    ↓ （venera）
2 packageFile            ← 选 .venera 文件
    ↓
┌─────────────────────────────────────────────────┐
│ 3 【新增】你有没有在 venera 里存过漫画？          │
│                                                 │
│   存过 → 需要先建一个收藏夹当清单               │
│   名字：PicaKeep-已下载        [ 📋 复制 ]       │
│                                                 │
│   [ 我有下载，继续 ]     [ 没有，跳过 ]          │
└─────────────────────────────────────────────────┘
    ↓ 我有下载                    ↓ 没有，跳过
┌─────────────────────────────┐     │
│ 4 【新增】在 venera 里怎么建 │     │
│                             │     │
│ ① 打开 venera               │     │
│ ② 收藏 → + 新建             │     │
│ ③ 名字粘贴 PicaKeep-已下载  │     │
│ ④ 已下载页 → 全选           │     │
│ ⑤ 加入那个收藏夹            │     │
│                             │     │
│ [ 建好了，继续 ]            │     │
└─────────────────────────────┘     │
    ↓                               │
5 veneraMode              ← 只要数据 / 数据和文件都要
    ↓ 数据和文件都要
6 veneraSource            ← 选 venera 下载目录
    ↓
7 veneraTarget            ← 选本应用下载目录
    ↓
8 running                 ← 执行导入（进度）
    ↓
9 result                  ← 结果页 → [ 看看匹配进度 ]
    ↓
匹配页面（引导版外壳）
```

**分支判定（`_visibleSteps` 实装）**：

```dart
// venera · 跳过收藏夹引导 · 仅数据
[welcome, packageKind, packageFile, hasDownloads(跳过), veneraMode, running, result]
// venera · 建收藏夹 · 仅数据
[welcome, packageKind, packageFile, hasDownloads(继续), downloadListGuide, veneraMode, running, result]
// venera · 建收藏夹 · 连目录
[welcome, packageKind, packageFile, hasDownloads(继续), downloadListGuide, veneraMode, veneraSource, veneraTarget, running, result]
// venera · 跳过 · 连目录
[welcome, packageKind, packageFile, hasDownloads(跳过), veneraMode, veneraSource, veneraTarget, running, result]
```

### 3.1 步骤 3 的校验行为

```
用户点 [ 我有下载，继续 ]
  └→ 记 hasDownloadList = true，进入步骤 4

用户点 [ 没有，跳过 ]
  └→ 记 hasDownloadList = false，跳过步骤 4
  └→ 导入时静默按「没有已下载数据」处理，不再提示
```

**导入期校验（仅当 `hasDownloadList && 文件也要`）**：

```
解析 .venera 的收藏夹列表
  ├ 找到名字 = PicaKeep-已下载（不区分大小写、去首尾空格）
  │    └→ VeneraDownloadListOutcome.matched，认作已下载清单
  └ 没找到
       └→ VeneraDownloadListOutcome.missing
          ⚠️ 不中断导入（ok 仍为 true，收藏/历史/账号/源照常写入），
             只在结果里标记 missing，由 UI 层给用户：
             「没找到 PicaKeep-已下载 这个收藏夹，名字对不对？还是没把已下载加进去？」
             [ 返回第 3 步重来 ]   [ 继续导入（按没有已下载处理） ]
```

> **实现已按此落地**：判定集中在 `venera_download_list.dart` 的纯函数
> `decideVeneraDownloadListClaim`，四态 `skipped / notApplicable / missing / matched`。
> 「不中断」的理由：用户忘了建收藏夹不该让整个导入失败——数据已经解析出来了，
> 白跑一遍代价太大；「返回引导页重来」的入口交给 UI 层（T5）。

## 4. 匹配队列设计

### 4.1 三档

| 档 | 定义 | 判定时机 |
|---|---|---|
| **覆盖** | 有源（能确定 comic id） | 导入时 |
| **未覆盖** | 无源（靠反向搜索） | 导入时 |
| **已匹配** | 元数据补全完成 | 匹配成功后移入 |

**互斥**：一条数据只在一个档。匹配成功从「覆盖/未覆盖」**移到**「已匹配」。

**计数时机**：导入时算（不卡——导入本来就在扫包）。结果页直接显示，匹配页无需二次扫描。

### 4.2 反向搜索链路（未覆盖档）

```
1. 去干扰：只保留作品名
     【汉化组】作品名 (C101) [作者] [DL版]
              ↓
            作品名

2. 判断语言 → 选源
     日文标题      → picacg / jm
     罗马音 / 英文 → ehentai / nhentai

3. 用作品名搜索

4. 相似度匹配（与返回结果的完整标题比）
     ├ 达阈值 → 采纳
     └ 未达   → 跳过，留在未覆盖档

5. 匹配成功 → 拉详情 → 补全 → 移到已匹配
```

**去干扰规则（初版，用户已同意我写他审）**：

```dart
/// 从漫画标题里剥掉汉化组 / 展会 / 版本 / 作者等附加信息，只留作品名。
///
/// 输入示例：
///   【汉化组】作品名 (C101) [作者] [DL版]  → 作品名
///   [中国翻訳] 作品名 (コミック) [DL版]    → 作品名
///   (C97) [サークル名 (作者)] 作品名       → 作品名
///   作品名 - 第1話                        → 作品名
String stripTitleNoise(String raw);
```

剥除清单：

| 类型 | 模式 | 例 |
|---|---|---|
| 方括号内容 | `[...]`、`［...］` | `[中国翻訳]`、`[DL版]`、`[作者名]` |
| 花括号内容 | `{...}`、`｛...｝` | `{漢化}` |
| 全角/半角括号 + 展会号 | `(C\d+)`、`（C\d+）` | `(C101)` |
| 圆括号内容（首尾） | 开头或结尾的 `(...)` | `(コミック)` |
| 第 N 话后缀 | `\s*-\s*第?\d+[話话集]?.*$` | ` - 第1話` |
| 保留 | 作品名本体（含空格、英文、日文假名、数字） | — |

⚠️ **不剥中间的括号**（可能是作品名的一部分，如 `(仮)`），只剥**开头和结尾**的。

**相似度算法**：编辑距离归一化，阈值 **0.85**。

```dart
double similarity(String a, String b) {
  // Levenshtein / max(len) 的补；两侧都先 normalize（小写、去空格、全半角统一）
}
```

⚠️ 阈值可能需要实测调整，先按 0.85，匹配队列里记录「实际相似度」供回溯。

### 4.3 补全字段

| 目标表 | 可补字段 | 说明 |
|---|---|---|
| **收藏夹**（`updateComicInfoAsync`） | `name` / `author` / `tags` / `coverPath` | 现有 4 个 |
| **收藏夹（需扩展）** | 简介、状态、章节数、最新话、更新时间 | **需要加字段 + 改签名** |
| **download 表** | `download_model.dart` 40+ 字段 | 字段多，按需补 |

**本轮范围**：先补收藏夹现有 4 个 + download 表的核心字段；扩展字段单独评估。

### 4.4 调度器

```
源 A ─ ████████  (串行 1)
源 B ─ ████████  (串行 1)      ← 三个源并行
源 C ─ ████████  (串行 1)
```

**与 `ImageWorkScheduler` 的区别**：这是**任务调度**（按源分 lane，纯计数），不是内存调度（无 `estimatedBytes` 语义）。**新建轻量调度器**，不复用图片那套。

```dart
/// 按源隔离的并发调度器：不同源可并行，同源串行。
class SourceTaskScheduler {
  SourceTaskScheduler({this.maxConcurrentSources = 3});
  Future<T> run<T>(String sourceKey, Future<T> Function() task);
}
```

**参数**：

| 项 | 值 |
|---|---|
| 最大并发源数 | 3（默认） |
| 同源并发 | 1（固定） |
| 失败重试 | 固定 2 次（沿用 JM 那套），退避 200ms × (n+1) |
| 不重试 | 用户取消、abort |

### 4.5 迁移文件

```
匹配成功 且 勾选「迁移到本应用目录」
  ↓
元数据完整？
  ├ 完整 → 移动文件
  │        venera目录/作品/章节/页图
  │          → 本应用目录/作品/章节/页图
  │        → 更新 download 表路径
  │        （移动不是复制）
  └ 不完整 → 不移动

匹配失败 → 不移动，留在原处
```

⚠️ 迁移开关只在「文件也要」模式出现。

## 5. 文案重写对照

| 位置 | 现有文案 | 重写后 |
|---|---|---|
| veneraMode 选项 1 副标题 | 「收藏、历史、图片收藏、Cookie、账号。」 | 「收藏、历史、账号，还有你装的那些源。照片文件留在原来位置。」 |
| veneraMode 选项 2 副标题 | 「在 venera 的下载根生成暂存库，再把本应用的下载目录指向最终归宿。」 | 「收藏和历史照搬，下载过的漫画也能一起挪过来。文件挪不挪，导入完再决定。」 |
| hasOldDownloads 标题 | 「如果你的旧 app 把漫画存在应用内部目录」 | 「你的旧 app 里存着下载的漫画吗？」 |
| veneraSource 标题 | 「选之前确认」 | （按实际内容重写） |

**原则**：不出现「暂存库」「下载根」「指向」「归宿」这类实现词；用「文件」「文件夹」「挪过来」。

## 6. 任务拆分

| # | 任务 | 改动范围 | 依赖 |
|---|---|---|---|
| T1 | 轻量按源调度器 `SourceTaskScheduler` | `lib/foundation/` 新建 | 无 |
| T2 | 标题去干扰 + 相似度匹配 | `lib/foundation/` 新建（纯函数，可单测） | 无 |
| T3 | `.js` 装载进导入链路 | `user_data_transfer_venera.dart`、`venera_import_service.dart` | 88 §9.2 已完成 |
| T4 | `PicaKeep-已下载` 认领（不区分大小写） | `user_data_transfer_venera.dart` | 无 |
| T5 | 引导新增步骤 3/4 + 文案重写 | `import_guide_page.dart` | T4 |
| T6 | 匹配队列数据模型 + 三档存储 | 新建 | T4 |
| T7 | 匹配执行（覆盖档直接拉详情；未覆盖档反向搜索） | 新建 | T1/T2/T6 |
| T8 | 匹配页面（引导版 + 工具版） | 新建 | T6/T7 |
| T9 | 迁移文件逻辑 | 新建 | T7 |
| T10 | 「更新信息」字段扩展 | `local_favorite_group_service.dart` | 待评估 |

**建议顺序**：T1 → T2 → T3 → T4 → T6 → T7 → T8 → T5 → T9 → T10

（T5 文案与引导放后，因为要等 T4 的认领语义定稿）

## 7. 验收标准

1. 导入 `C:\Users\tanad\Downloads\1796496419.venera`：`.js` 源装上 28~30 个，失败清单逐条给原因，同 key 冲突被报告（不静默覆盖），整个导入 < 30 秒（证明没调 `init()`）
2. 有 `PicaKeep-已下载` 收藏夹时按它认领已下载（`matched`）；没有时记为 `missing` 但**导入不中断**（`ok == true`），由 UI 提供「返回引导页重来」入口
3. 「有没有下载」选跳过 + 名字对不上 → 不提示；选继续 + 名字对不上 → 提示 + 可返回第 3 步
4. 匹配队列：三档计数正确、互斥迁移正确、可暂停/取消/续跑
5. 调度器：不同源并行、同源串行（采样验证）
6. 迁移：勾选后元数据完整的才移动，失败的不动
7. 文案：无「暂存库/下载根/归宿」等实现词

## 8. 风险

| # | 风险 | 缓解 |
|---|---|---|
| R1 | 用户忘了建收藏夹或名字打错 | 复制按钮；不区分大小写 + 去空格；找不到时给明确提示和返回入口 |
| R2 | 反向搜索误匹配（相似度高但是不同作品） | 阈值 0.85；记录相似度供回溯；匹配结果可人工复核（后续） |
| R3 | 同源并发撞限速（429） | 同源严格串行 1 |
| R4 | 迁移中途失败留下半个文件 | 移动前校验元数据完整；失败不移动；已移动的记录路径 |
| R5 | 匹配耗时过长 | 进度条 + 可暂停/取消；后台继续 |
| R6 | 「更新信息」扩展字段改动面大 | T10 单独评估，不阻塞主链路 |

## 9. 待办占位

- [ ] T1~T10 逐项实装
- [ ] 89 §5 文案按最终 UI 复核
- [ ] 更新 73 号 §16 的待办 109（本计划 T3 完成后闭环）

## 10. 真实数据实测：去噪规则验证（2026-12-08）

> 用主力机真实下载目录（`/storage/emulated/0/1/pica/picakeep/magadownload/`，**1375 个目录名**）验证 `comic_title_matcher.dart`，发现三类测试用例没覆盖的真实情况。

### 10.1 统计

| 指标 | 数量 | 占比 |
|---|---|---|
| 总数 | 1375 | — |
| 剥成空 | 44 | 3.2% |
| 剥成 ≤2 字 | 10 | 0.7% |
| 正常产出 | 1321 | 96.1% |

### 10.2 真实命名结构（jm）

高度规范，噪音只在首尾：

```
(展会/活动) [社团 (作者)] 作品名 (原作系列) [语言] [汉化组]
(C100)      [Kinokonomi (kino)] Title (Blue Archive) [Chinese] [禁漫漢化組]
```

**中间的作品名很干净**，现有「只剥首尾」的规则是对的（中间括号可能是标题一部分）。

日文/英文原文与中文译名并存，用 ` _ ` 分隔——**保留这个结构是对的**，搜索时两种语言都可能命中。

### 10.3 三类真实情况（测试用例未覆盖）

**① 「作者/社团 + 作品集名」——剥成空是正确行为**

```
[Fatalpulse(朝凪)][畫礫26]
[Marked-two(スガヒデオ)][Marked Girls vol.18]
```

没有独立作品名，剥掉括号本就该空。**这不是 bug。**

**② 多作品合集目录——「一个目录 = 一部作品」的假设不成立**

```
[[Fatalpulse(朝凪)][畫礫26], [Marked-two(スガヒデオ)][Marked Girls vol.18],
 [Novia(羅ぶい)][俺とメイドの入れ替わりライフ], ...][3]
```

一个目录塞几十部作品，逗号分隔、外层套 `[...][N]`。无法用标题反查。

**③ 短标题是合法的，不是误剥**

```
(C91) [极少少女] 空想 (东方Project)   → "空想"   ✅ 真标题
[Nothing3000]丛雨 [AI Generated]      → "丛雨"   ✅ 真标题
[HIKA] 洛茜（终末地） [AI Generated]   → "洛茜"   ✅ 真标题
```

### 10.4 由此确定的规则调整

| 调整 | 说明 |
|---|---|
| **「剥成空」定性为「无法反查」** | 不是失败。匹配队列里标记为「需人工指定」或跳过，不污染失败统计 |
| **删除「≤2 字符算异常」判据** | 短标题合法，该判据是错的 |
| **多作品合集目录单独归类** | 一个目录对应多部作品，不适用单标题反查；需在匹配阶段识别并标记 |

### 10.5 待确认

**多作品合集目录在实际使用中如何处理**：
- 当成「一个合集」管理？
- 还是根本不该出现在导入里？
- 需要用户确认（已向用户提出）

### 10.6 验证素材

- `build/real_download_names.txt`（1375 行，来自主力机真实目录）

## 11. 手动匹配（手动指定）设计（2026-12-08）

> 自动匹配不可能 100% 命中：标题被剥成空、搜索无结果、相似度不够、合集类目录……都需要人工兜底。用户定：**手动匹配 = 手动指定**（选源 + 填 id），不做「搜索 + 候选列表」那套复杂交互。

### 11.1 界面

```
┌────────────────────────────────────────────┐
│  手动指定                                   │
│                                            │
│  这条数据：                                 │
│  ┌──────────────────────────────────────┐ │
│  │ 畫礫26                                │ │
│  │ 目录：Fatalpulse(朝凪)/畫礫26         │ │
│  └──────────────────────────────────────┘ │
│                                            │
│  来源  [ 禁漫 (jm)        ▾ ]              │
│                                            │
│  作品 id / 链接                            │
│  [ 422389                            ]     │
│  支持直接粘贴链接，会自动解析出 id          │
│                                            │
│  [ 确认指定 ]    [ 跳过 ]                  │
└────────────────────────────────────────────┘
```

**只有两个输入**：源 + 作品 id。粘贴链接时自动从 URL 抠出 id。

### 11.2 入口

「未匹配」档里点某条 → 进入手动指定页（或弹窗）。

### 11.3 源下拉列表

- 全部已启用的源（内置 + 已装载的 JS 源）
- 按名称排序
- 带搜索框（源多时用）

### 11.4 指定成功后的行为

| 项 | 行为 |
|---|---|
| 档位 | 从「未覆盖」移到「已匹配」 |
| 元数据 | 立即用该源拉 detail 补全 |
| 标记 | 记录「此条为手动指定」，供后续自动更新时**不覆盖**用户的选择 |
| 持久化 | 手动指定的映射要落盘，重启仍在 |

### 11.5 跳过 vs 手动指定 vs 不需要匹配

三个不同动作，不能混：

| 动作 | 语义 | 下次是否再出现 |
|---|---|---|
| **跳过** | 这次先不管 | 会（仍在未覆盖档） |
| **手动指定** | 用户指定了正确来源 | 不会（移到已匹配） |
| **标记不需要匹配** | 这条本来就不该匹配（如合集、画集） | 不会（移出队列，单独归档） |

### 11.6 待确认（不阻塞开发）

- 源下拉是否按「最近使用」排序
- 是否需要批量手动指定（预计不需要）

## 12. 真实数据验证发现的 bug（2026-12-08）

### 12.1 「双括号结构」被剥成空（已修，见 §12.2）

用主力机 1375 个真实目录名验证，**44 条被剥成空**，结构全部是：

```
[社团名(作者名)][作品名]
```

实例：
```
[Fatalpulse(朝凪)][畫礫26]
[Marked-two(スガヒデオ)][Marked Girls vol.18]
[きのこのみ(kino)][Daydream Garden]
[milkberry, against(如月みゆ, すみい)][Lolita x Lolita]
```

**第一个方括号**是社团+作者（噪音），**第二个方括号是作品名**（必须保留）。原实现一轮轮剥开头括号，把两个都剥了。

**修正方向**：剥除动作**不能使结果变空**；剥掉第一个后若只剩单个括号块，该块是作品名，改为「去括号保留内容」。

### 12.2 纠正：不存在「多作品合集目录」

早期误判：看到形如
```
[[Fatalpulse(朝凪)][畫礫26], [Marked-two(スガヒデオ)][Marked Girls vol.18], ...][3]
```
以为是「一个目录含多部作品」。

**经核实是 PowerShell 控制台渲染乱码**——`read` 干净输出后确认，真实目录都是**一条一部作品**，最长目录名 202 字符，不存在合并行。

**教训**：PowerShell 控制台处理含中日文的超长行会错乱，**探针输出必须写文件再用 read 读**，不能直接 print 到控制台看。

## 13. T1~T4 交付记录（2026-12-08）

> 基础四件（调度器 / 标题匹配 / `.js` 装载 / 已下载清单认领）已完成并通过验收。T5~T10 未开始。

### 13.1 交付清单

| 任务 | 文件 | 行数 | 测试 |
|---|---|---|---|
| **T1** 按源调度器 | `lib/foundation/source_task_scheduler.dart` | 361 | 13 例全绿 |
| | `test/source_task_scheduler_test.dart` | 329 | — |
| **T2** 标题去噪 + 相似度 | `lib/foundation/comic_title_matcher.dart` | 418 | 70 例全绿 |
| | `test/comic_title_matcher_test.dart` | 393 | — |
| **T3** `.js` 装载 | `user_data_transfer_venera.dart`（1113 行）、`venera_import_service.dart`（951 行）、`user_data_transfer.dart`（+93） | — | 180 条相关测试全过 |
| **T4** 已下载清单认领 | `lib/foundation/venera_download_list.dart` | 239 | 29 例全绿 |
| | `test/venera_download_list_test.dart` | 507 | — |

`dart analyze lib` → **No issues found!**

### 13.2 T1 的额外设计（比要求更严）

- **同步先占槽**：`if (!_tryAcquireSlot())` — 有空位立刻执行，不先进队列；避免「刚 `run` 就被 `cancelPending` 误杀」，`pendingTaskCount` 也不短暂撒谎
- **名额转让**：释放时直接把名额转给队首，而非「先减再加」，杜绝瞬时越界
- **`SourceTaskCancelled` 独立异常**：区分「没轮到」与「执行失败」，批量任务里用户取消不该把排队任务记成失败

### 13.3 T2 的三次迭代（教训）

| 版本 | 问题 | 真实数据（1375 条）empty |
|---|---|---|
| v1 | 漏 `【】`；`\d{1,4}` 误剥年份；单位可选让英文标题被剥光 | 44 |
| v2（过度矫正） | 加了「三道闸」后**所有用例原样返回**，连原来能用的都坏了 | 0（假象） |
| **v3（最终）** | 净空闸 / 退化闸 / 信息闸三闸 + 整体去括号兜底 | **0（真）** |

**最终验证**（`build/t2_verify.txt`）：

| 输入 | 输出 |
|---|---|
| `[Fatalpulse(朝凪)][畫礫26]` | `畫礫26` |
| `[Marked-two(スガヒデオ)][Marked Girls vol.18]` | `Marked Girls vol.18` |
| `[milkberry, against(如月みゆ, すみい)][Lolita x Lolita]` | `Lolita x Lolita` |
| `【汉化组】作品名 (C101) [作者] [DL版]` | `作品名` |
| `[中国翻訳] 進撃の巨人 (コミック) [DL版]` | `進撃の巨人` |
| `One Piece - 第1話` | `One Piece` |
| `作品名(中間)続` | 原样（中间括号保留） |
| `[DL版]` | `''`（纯噪音） |
| `1984` / `作品名 2077` | 原样（不误剥数字） |

真实数据：`empty=0  short=11  unchanged=103`

### 13.4 T3 的两个遗留缺口

**① `.data` 路径不一致（已用 `initialData` 补，但有边界）**

- `.data` 只写到 `comic_source/`（内置源口径）
- JS 运行时读 `js_sources/<key>.data`
- T3 用 `install(initialData: 该源的 .data)` 把数据随安装带进去
- ⚠️ **已存在的同 key 源不会被补数据**（因为 `refuseExistingKey: true` 直接跳过安装）

**② 未做 `.js` 的端到端验证**

T3 只做了单测（180 条），**没有用真实 `.venera` 包跑一遍导入**。真包里 38 个源能否装上、几个冲突、几个失败，还没实测。

### 13.5 T4 的两处架构调整（合理，接受）

1. **`VeneraImportMode` 在页面层**（`import_guide_page.dart:96`），`foundation` 不能反向依赖 → 改用两个 bool 透传（`guideSaidHasDownloadList` / `modeProcessesDownloads`）。**T5 接 UI 时需给 `VeneraPackageImporter` typedef 加这两个参数。**
2. **返回 `VeneraDownloadListClaim`（夹名 + 有序 List）** 而非 `Set`：需要夹名、需保 `display_order` 顺序。

### 13.6 待办

- [ ] **T5** 引导新增步骤 3/4 + 文案重写（需先改 `VeneraPackageImporter` typedef）
- [ ] **T6** 匹配队列数据模型（三档存储）
- [ ] **T7** 匹配执行（覆盖档拉详情 / 未覆盖档反向搜索 / 手动指定）
- [ ] **T8** 匹配页面（引导版 + 工具版）
- [ ] **T9** 迁移文件
- [ ] **T10** 更新字段扩展
- [ ] **真实包端到端验证**：用 `C:\Users\tanad\Downloads\1796496419.venera` 跑一遍，确认 38 个源的实际装载结果

## 14. 执行计划（2026-12-21，T6–T8）

> 口径：2026-12-21 对提交 `254c21c`（122 已合入、工作树干净）**只读核对**；未构建、未跑测试、未联网。行号为该提交实测，执行前请重新 grep。前 13 章未改（§2 已定 D1–D15 全部沿用），本章只追加。
>
> - **问题**：导入后的匹配仍是占位——管理页「匹配队列」按钮只弹「功能开发中」（`venera_import_management_page.dart:54-58`），三档模型 / 匹配执行 / 匹配页都不存在；`venera_import_marks` 是导入时快照且会被 `INSERT OR REPLACE` 重建（`venera_import_staging.dart:85-87`），藏不下匹配状态；122 的 `fetchOnlineComicDetail` 没有匹配侧消费方。
> - **方案**：在应用数据目录建**独立匹配库** `venera_match.db`，以「暂存目录条目（`download.id = venera_<sha1 前 16>`）」为行、`covered / uncovered / matched` 三档为状态（另有 `ignored` 归档态）；基线来自 `loadVeneraMarks` 快照 + 导入包收藏夹条目线索（不依赖未接线的 claim）；覆盖档走 `fetchOnlineComicDetail`，未覆盖档走 `stripTitleNoise + titleSimilarity` 反向搜索，手动指定走同一执行入口；`SourceTaskScheduler` 按源调度（只有 `failed` 类重试）；成功先写回暂存库 `download` 行 json，再用 `updateComicInfo` 写收藏夹四字段，最后迁入「已匹配」。管理页改为三档视图并补逐条/批量触发。
> - **验收**：新增 `venera_match_*` 单测/页面测试全过，既有 venera / 统一详情 / 更新信息回归全过，`dart analyze lib` 0；真机项见 §14.7.3（真包 + 真目录下三档计数正确、覆盖档每条 1 次详情、写回可见、重导不丢已匹配、取消续跑正常）。

### 14.1 范围界定（T6–T8 进；T5 / T9 / T10 出本轮）

| 编号 | 内容 | 本轮 | 理由 / 落点 |
|---|---|---|---|
| **T6** | 匹配队列数据模型 + 三档存储 + 基线同步 + 重导回放 | **做（核心）** | 后续地基。新增独立库/表；`VeneraCoveredItem` 只增可选字段；导入页在暂存库成功处加 **staging 后同步钩子**（不动步骤与文案） |
| **T7** | 匹配执行：覆盖档详情、未覆盖档反向搜索、手动指定、写回、调度 | **做（核心）** | 复用 `fetchOnlineComicDetail` / `stripTitleNoise` / `titleSimilarity` / `SourceTaskScheduler` / `updateComicInfo`；新 `venera_match_runner.dart` 等 |
| **T8** | 匹配页面（管理页三档化 + 逐条/批量 + 手动指定 + 进度/取消） | **做（核心）** | 替换 `venera_import_management_page.dart` 占位；引导结果页加「看看匹配进度」入口（只加按钮/路由，不改引导步骤） |
| **T5** | 引导新增步骤 3/4 + 文案重写 + `VeneraPackageImporter` 加两 bool | **不做（P1）** | 属引导体验；与匹配执行解耦——本计划不依赖 claim（见 §14.2.2），不做 T5 也能完整落地三档与执行 |
| **T9** | 迁移文件（勾选后移动目录 + 改 download 路径） | **不做（P1，依赖 T7）** | 移动文件风险高、还需元数据完整判据；D7/D8 口径不变（默认不迁移、元数据完整才迁） |
| **T10** | 「更新信息」字段扩展（简介/状态/章节数/最新话/更新时间） | **不做（P1）** | 改 `updateComicInfo` 签名/schema 面大；本轮只写现有 4 字段 + download 记录已有 json 字段（§14.4.5） |
| 附 | 真实包端到端验证（§13.6 最后一行） | 真机验收项（§14.7.3） | 计划阶段不执行；不删任何既有待办 |

**为何 T6–T8 必须同轮**：T6 只存没人看；T8 无 T7 点了没反馈（正是现状）；T7 无 T6 无处记三档与失败分类。**拆法**见 §14.6（T6.1–T6.3、T7.1–T7.5、T8.1–T8.3），可逐步提交、每步独立验收。
**T5 不做会不会卡住？** 不会：`guideSaidHasDownloadList` / `modeProcessesDownloads` 目前无调用点传 true（`import_guide_page.dart:1021-1023` 只传 path；`app_settings.dart:4293` 同），故 `downloadList` 恒为 `null`、`downloadListOutcome` 恒为 `skipped`。匹配基线改用「marks（staging 已写出）+ 导入包内收藏夹条目线索」自足；T5 落地后 claim 仅作可选输入（清单夹展示/筛选），不影响本轮设计。

### 14.2 事实基线（`254c21c`）

#### 14.2.1 现状与缺口

| 项 | 位置（行号） | 现状 |
|---|---|---|
| 匹配入口占位 | `lib/pages/venera_import_management_page.dart:54-58`、`:71-74` | `_showMatchQueueHint` 只弹 `SnackBar('匹配队列功能开发中')` |
| 管理页只有两档 | 同文件 `:14`、`:38-42`、`:45-52`、`:64-66`、`:81-91` | `VeneraManagementFilter { covered, uncovered }`；直接 `loadVeneraMarks()` 只读展示；无「已匹配」 |
| 管理页入口 | `lib/pages/tools.dart:430-435` | 工具页 `veneraImportManagementToolId` → `VeneraImportManagementPage` |
| 三档模型 / 匹配页 / 执行器 | — | 全仓不存在（`grep 匹配队列` 仅管理页占位） |
| marks 表会被重建 | `lib/foundation/venera_import_staging.dart:63`、`:69-76`、`:85-87`、`:150-156` | `venera_import_marks` 的写是 `INSERT OR REPLACE`，重跑 staging 按目录全量重写 → **匹配状态不能写这里** |
| 覆盖判定已有（纯函数） | `lib/foundation/venera_import_matcher.dart:109-151`、`:161-176` | `buildVeneraCoverageIndex` + `matchVeneraDirectory`（目录名精确 + 重名后缀）把目录判成 covered/uncovered 写进 marks |
| `VeneraCoveredItem` 只有 3 字段 | `venera_import_matcher.dart:17-36` | `sourceKey/comicId/title`；`VeneraFavoriteItem`（`user_data_transfer_venera.dart:26-41`）已有 `author/coverPath/tags` 未带过来，也没有「来自哪个夹 / target / type」 |
| 清单认领链未接线 | `venera_download_list.dart:196-224`；`venera_import_service.dart:71-75`、`:173-199`；`user_data_transfer.dart:644-668` | `decideVeneraDownloadListClaim` 已备，但 `import_guide_page.dart:1021-1023` 调 `importVenera(packagePath)` 不传两 bool；`UserDataTransferResult` 只转出 `outcome`/`entryCount`（`:655-666`，字段 `:202-234`），`VeneraImportOutcome.downloadList`（`venera_import_service.dart:1198`）**丢了**；全仓无调用点传 `guideSaidHasDownloadList: true` |
| 清单夹当普通收藏夹导入 | `venera_import_service.dart:712-827`（`:733-740` 无排除） | 不排除 `PicaKeep-已下载`；导入后它也是本地收藏夹 |
| 暂存库构建已接 | `import_guide_page.dart:1059-1140` | `withDownloadDir`：`buildVeneraCoverageIndex(package)`（`:1075`）→ `VeneraImportStaging.build`（`:1082-1093`）→ 写 `kVeneraStagingRootPrefsKey`（`:1111`）；`_stagingBuilt` 在 `:233` |
| 暂存库只读读取端 | `venera_import_marker.dart:22`、`:25-44`、`:55-102`、`:107-117` | `VeneraMark{covered,sourceKey,comicId,title}`、`loadVeneraMarks()`、`readVeneraStagingRoot()`；另一个消费方是已下载页 `download_page_logic_loading.dart:21` |
| 暂存 download 记录 | `venera_import_staging.dart:80-82`、`:126-148`、`:198-201`、`:210-230` | `_downloadJson` 只写 `sourceKey/id/name/subTitle/tags/downloadedEps/chapters/sourceName/comicId/comicSize`；`tags` 恒 `[]`、无 `cover/uploader`；`title`/`json.name` = 目录名；`id` = `venera_<sha1 前 16>` |
| download 类型分派 | `download_model.dart:213-214` | 含 `sourceKey` 键即走 `CustomDownloadedItem.fromJson`（改 sourceKey 值不会换类型）；字段 `:1134-1214`：有 `tags/sourceKey/sourceName/cover/comicId/uploader/pageCount/authorId`，**无 `author`** |
| 收藏夹写回能力 | `local_favorites_comics.dart:263-295`、`:308-368`；`local_favorite_group_service.dart:1625-1651` | `updateComicInfo(folder,target,type,name/author/tags/coverPath)`；只按 `(target,type)` 定位，不新建；**`updateComicInfoWithoutNotification` 无变化返回 `false`（`:360`）**，`updateComicInfoAsync` 把「无变化」和「记录不存在」混成 `false` |
| 「更新信息」批量入口 | `local_favorites_update.dart:193-200`、`:393-441` | `updateLocalFavoritesCardInfo` 是「按夹重取详情」路径，不适合已拿到 `OnlineComicDetail` 的写回；本轮直接用 `updateComicInfo`，不重复取数 |
| tags 清洗口径 | `local_favorites_update.dart:128-138` | `sanitizeFavoriteTags`：trim、丢空、过滤纯数字、去重；空 → 不写（保留原值） |
| 统一详情入口（122） | `online_comic_detail.dart:59-71`、`:92-139`、`:149-150`、`:157-263`；`online_detail_info.dart:121-127`、`:144-150`、`:562-625`、`:676-678` | `fetchOnlineComicDetail(sourceKey,target,…)` 返回 `detail/rawDetail/fromCache/failureKind/errorMessage/isSuccess/retryable`（`retryable` 仅 `failed`，`online_comic_detail.dart:138`）；失败分类 `invalidTarget/unsupportedSource/unsupportedDetail/failed`；15s 超时；TTL 5min / LRU 128；成功但 `tags` 空不写缓存；sourceKey 只认内置 6 源小写 + JS `custom_js_<key>` |
| target 规范化 | `online_detail_info.dart:233-249`、`:261-…`；`js_comic_identity.dart:34-40` | `resolveDetailTargetId`：jm/nh/pixiv 抽数字、**ehentai 只接受完整画廊链接**、picacg/komiic 原样；JS 先剥包装再包 `js:custom_js_<key>:<id>` |
| 反向搜索零件 | `comic_title_matcher.dart:21`、`:72-92`、`:108-129`、`:141-159` | `defaultTitleMatchThreshold = 0.85`、`stripTitleNoise`、`normalizeForCompare`、`titleSimilarity`；**无生产引用**。空串对空串返回 1.0（`:144-145`）→ 必须先判空 |
| 调度器零件 | `source_task_scheduler.dart:31-38`、`:96-100`、`:167-172`、`:180-195`、`:202-215` | `SourceTaskScheduler(maxConcurrentSources: 3, retryLimit: 2, retryBaseDelay: 200ms)`；`run(sourceKey, task, {shouldRetry})`；`cancelPending()` 只取消排队、不中断执行中；默认对任意异常重试 |
| 搜索能力 | `comic_source.dart:50-54`、`:103-106`、`:1199-1202`、`:1580-1633`；`search_query.dart:64-99`；`online_search_logic.dart:91-170`、`:198-216` | `SearchPageData.loadPage` / `openSession(query)`；`prepare` 在页面层做 `isEnabled` / `requiresLogin+isLoggedIn` / `effectiveKeyword` 归一；**foundation 层没有可直接用的无 UI 单源搜索入口** |
| JS 源 key 口径 | `lookup.dart:15`、`:34-42`、`:48-52`；`storage_handlers.dart:208`；`user_data_transfer_venera.dart:1250-1259` | 本仓 JS 源 key 是 `custom_js_<key>`；venera 映射产出的是 `custom_<key>` → **两者不一致，须归一** |
| 应用数据目录 | `app.dart:167`、`:183`、`:191` | `App.dataPath`（`late final`，启动时定）；独立匹配库放这里 |

#### 14.2.2 由现状推出的硬约束（执行时必须遵守）

1. **匹配状态必须独立存储**，不写 `venera_import_marks`：staging 重建用 `INSERT OR REPLACE` 整表重写，且 marks 在 venera 目录的 `download.db` 里，用户删/移目录即丢。
2. **基线只信「暂存库 + 包内线索」**，不信 claim（`downloadList` 已被丢、bool 无调用点传 true）。
3. **写回两条落点**：a) 暂存库 `download` 行 json；b) 收藏夹条目 4 字段（`updateComicInfo`）。下载记录无 `author`、`name` 是目录名；收藏夹可写 `author`、`coverPath` 为 URL。
4. **sourceKey / target 必须先归一**：`VeneraCoveredItem.sourceKey` 可能是 `custom_<key>` 或图片收藏原始串，而统一详情只认内置小写或 `custom_js_<key>`；EH target 须完整链接。
5. **staging 重导会重置 download 行 json** → 已匹配元数据必须能「回放」。
6. **`updateComicInfo` 的 `false` 不等于失败**（无变化/记录不存在/夹不存在都 false）→ 写收藏夹前先按 `(folder,target,type)` 判存在，存在且 false 视为成功（无需改动）。
7. **`fetchOnlineComicDetail` 不抛异常**（失败在返回值里），而 `SourceTaskScheduler` 重试靠 task 抛异常触发 → 执行层需把 `failed` 包成可重试异常，其余分类不抛、不重试。
8. **`cancelPending()` 不中断执行中任务** → 取消由执行器在任务边界检查取消标志；暂停 = 不再提交后续任务。

### 14.3 数据模型（T6）

#### 14.3.1 条目定义与身份

- **条目 = 暂存库的一条下载记录/目录**（不是收藏夹条目）：`entry_id = download.id = 'venera_<sha1(directoryName) 前 16 位>'`（`venera_import_staging.dart:198-201`）；`directory_name = download.title = json.name`；同根下一条对应一个一级作品目录（`:272-283`）。
- 收藏夹条目只是它的**来源线索**（覆盖档命中的 `favorite_folder/target/type`）；无目录的收藏条目不归本队列管。
- 反向对象（若用户要求「收藏夹里无源条目」也匹配）需另设 `source_kind='favorite'` 行——本轮不做，见 §14.9-1。

#### 14.3.2 独立库与表结构草案

- **文件**：`${App.dataPath}/venera_match.db`（独立 SQLite，`sqlite3` 直接开；Windows 复用 `ensureVeneraStagingSqliteLibrary` 的库注入逻辑，`venera_import_staging.dart:325-336`）。不写 venera 目录 `download.db` 的状态表（只写回 `download` 行 json）；不写 marks 表。
- 库/表不存在 → 页面按「无匹配数据」空态，不崩；首次 sync 建库。
- 不存「匹配中」运行态（只内存），避免崩溃后留永远进行中的行；不存详情大字段（简介/章节留给 122 的进程内 LRU）。

```sql
CREATE TABLE IF NOT EXISTS venera_match_entries (
  root_path         TEXT NOT NULL,   -- 暂存根绝对路径（规范化、去尾分隔符）
  entry_id          TEXT NOT NULL,   -- = download.id = 'venera_<sha1 前 16>'
  directory_name    TEXT NOT NULL,   -- = download.title = 目录名
  -- ① 导入基线快照（来自 VeneraMark；sync 时写）
  baseline_covered   INTEGER NOT NULL,  -- 0/1
  baseline_source_key TEXT,             -- VeneraMark.sourceKey（旧口径，如 custom_<key>）
  baseline_comic_id   TEXT,             -- VeneraMark.comicId
  baseline_title      TEXT,             -- VeneraMark.title（= 目录名）
  -- ② 收藏夹线索（T6.2 扩展 VeneraCoveredItem 带入；旧 marks 无 → NULL）
  favorite_folder   TEXT,
  favorite_target   TEXT,              -- VeneraFavoriteItem.id（= 导入后 FavoriteItem.target）
  favorite_type     INTEGER,           -- FavoriteType.key
  -- ③ 状态
  state             TEXT NOT NULL
                    CHECK (state IN ('covered','uncovered','matched','ignored')),
  matched_source_key TEXT,             -- 统一详情口径（内置小写 / custom_js_<key>）
  matched_target     TEXT,             -- 统一详情 canonical target（detail.target）
  matched_comic_id   TEXT,             -- 写回 download 的 comicId（detail.id）
  match_via          TEXT,             -- 'covered' | 'auto' | 'manual'
  similarity         REAL,             -- 反向搜索最高分（非自动匹配为 NULL）
  matched_meta_json  TEXT,             -- 写回用元数据快照（重导回放/展示）
  favorite_write_state TEXT,           -- NULL | updated | unchanged | missing | skipped | failed
  -- ④ 失败 / 计数
  last_error_kind    TEXT,             -- 见 §14.4.1
  last_error_message TEXT,
  attempt_count      INTEGER NOT NULL DEFAULT 0,
  matched_at         INTEGER,          -- 毫秒
  updated_at         INTEGER NOT NULL,
  PRIMARY KEY (root_path, entry_id)
);
CREATE INDEX IF NOT EXISTS idx_venera_match_state
  ON venera_match_entries(root_path, state);

CREATE TABLE IF NOT EXISTS venera_match_meta (
  key   TEXT PRIMARY KEY,   -- 'last_sync_root' / 'last_sync_at' / 'marks_fingerprint'
  value TEXT NOT NULL
);
```

- **主键 `(root_path, entry_id)`**：`entry_id` 只由目录名哈希；带根路径才能只显示当前暂存根、避免换根串状态。`root_path` 用 `p.normalize(p.absolute(...))`（同 `pixiv_library.dart:113-115`）。
- **`baseline_*` 是 `VeneraMark` 的快照**：marks 被重写后仍能解释「为何在覆盖/未覆盖档」；sync 按 `entry_id` 对账。
- **`favorite_*` 仅收藏夹来源才有**：`favorite_folder` = 原始夹名（trim 同导入口径）、`favorite_target` = `VeneraFavoriteItem.id`（**不是 canonical target**，`updateComicInfo` 按导入时原 target 定位）、`favorite_type` = `mapVeneraFavoriteType(...).type`。历史/图片收藏命中、旧 marks 同步来的行均为 NULL → 收藏夹写回记 `skipped`。
- **`matched_source_key/target/comic_id`** 用统一详情口径；`matched_target` 取 `fetchOnlineComicDetail` 返回的 `detail.target`（canonical）；`matched_comic_id` 取 `detail.id`（EH 为 `getGalleryId(link)`、JS 为 `comicId`，`online_comic_detail.dart:195-196`）。
- **`matched_meta_json`**：`{title, author, cover, tags, uploader, subTitle, pageCount, sourceName}` JSON，与 `matched_at` 构成重导回放的最小快照。
- **`ignored`**：89 §11.5 的「标记不需要匹配」；不计入三档，单独入口可恢复。

#### 14.3.3 三档与状态机

| 当前状态 | 触发 | 新状态 | 说明 |
|---|---|---|---|
| （无行） | staging 成功 / 首次 sync | `covered` 或 `uncovered` | 按 `VeneraMark.covered` |
| `covered` | 覆盖档匹配成功 | `matched`（`match_via='covered'`） | 详情成功 + 下载记录写回成功（§14.4.5） |
| `covered`/`uncovered` | 手动指定成功 | `matched`（`match_via='manual'`） | 用用户给的源/id；持久化；手动不被自动覆盖 |
| `uncovered` | 反向搜索达阈值 + 详情 + 写回成功 | `matched`（`match_via='auto'`） | 记 `similarity` |
| `covered`/`uncovered` | 标记不需要匹配 | `ignored` | 不计三档 |
| `ignored` | 重新加入匹配 | `baseline_covered ? covered : uncovered` | 清 `matched_*`、错误 |
| `matched` | 重新匹配 | 回 baseline 档 | 清 `matched_*`/meta/错误/`match_via` |
| 任意未匹配 | `failed`/`writeFailed`/`invalidTarget`/`unsupportedSource`/`unsupportedDetail`/`noMatch`/`noSearchableSource` | **不变**（保持原档） | 只写 `last_error_*`、`attempt_count` |
| `matched`（`match_via='manual'`） | 自动任务/同步 | 跳过（保留） | 89 §11.4「不覆盖用户选择」 |

- 三档**互斥**：`state` 单值；计数 `SELECT state, COUNT(*) … GROUP BY state`；`ignored` 单独显示。
- **「跳过」不落库**：§11.5「这次先不管，下次还会出现」= 不提供持久化跳过（或仅本会话隐藏，P1）；永久不匹配用 `ignored`。
- **空标题**：`stripTitleNoise` 为空 → `noMatch`（89 §10.4：无法反查，不算失败统计）。

#### 14.3.4 与 `VeneraMark` 的关系

- `VeneraMark`（`venera_import_marker.dart:25-44`）是只读投影 `{covered,sourceKey,comicId,title}`，来自 `venera_import_marks`，只表达「导入时目录在包里有来源」；不含匹配完成状态。
- 匹配表**不替代** marks，也不写 marks；`baseline_*` 是 sync 时刻的快照：`covered→baseline_covered`、`sourceKey→baseline_source_key`、`comicId→baseline_comic_id`、`title→baseline_title`（`directory_name` 也取 title，为空回退 `download.title`）。
- 读链路：旧管理页/已下载页仍读 `loadVeneraMarks()`（不动）；新管理页与执行器读 `venera_match.db`；`loadVeneraMarks()` 保留为「同步输入 + 已下载页来源标签」的唯一入口。
- 写入归属：marks 只由 `VeneraImportStaging.build` 写；匹配表只由新的 `VeneraMatchStore` 写；二者只通过 `sync` 单向对账（marks/download → 匹配库）。

#### 14.3.5 基线同步、重导回放与空快照护栏

**同步时机**（幂等）：
1. **staging 成功后的钩子（T6.3）**：`import_guide_page.dart` 的 `_importDownloadDirectory` 在 `_stagingBuilt` 写 prefs 之后（`:1107-1115` 尾部）追加 `await VeneraMatchStore.instance.syncFromStaging(rootPath: sourceDir, coverageIndex: coverageIndex)`；失败只记 warning 不阻断导入（沿用该函数「每步独立降级」风格 `:1052-1058`）。
2. **匹配页/管理页打开时 warm-up**：库为空或 `last_sync_at` 落后（如 marks 文件 mtime 更新）→ 用 `readVeneraStagingRoot()` 调 `syncFromStaging`；未配置 → 空态。升级前已有暂存库的用户无需重导。

**`syncFromStaging` 算法**：
1. 读根路径（入参或 `readVeneraStagingRoot()`）、`marks = loadVeneraMarks()`、download 表（校验 entry 存在、取 title 兜底）。
2. **空快照护栏**：`marks.isEmpty` 而本根已有匹配行 → **只读不删**，返回 `skippedEmpty`，页面提示「暂存库为空或未构建」。防暂存根未挂载/读失败把千条状态清空。
3. 对每个 `(entry_id, mark)`：
   - 无行 → INSERT：`state = mark.covered ? 'covered' : 'uncovered'`，填 `baseline_*`、`directory_name`；`coverageIndex` 有扩展线索则填 `favorite_*`。
   - 有行且 baseline 相同 → 只刷新 `directory_name` / `favorite_*`（有新线索时）/ `updated_at`，**不动 state**（含 matched/ignored）。
   - 有行且 baseline 变化 → 更新 `baseline_*`：
     - `match_via='manual'` → **保留 matched**（仅更新 baseline）；
     - 否则旧 state 为 `covered`/`uncovered` → 切到新 baseline 对应档；
     - 否则旧 state 为 `matched`：新 marks 仍 covered 且 `resolve(baseline_source_key)==matched_source_key` 且 `mark.comicId` 可 canonical 成 `matched_target` → **保留 matched**；否则重置为 `covered`/`uncovered` 并清 matched 字段（提示「导入基线变了，需重新匹配」）；
     - `ignored` → 保留。
4. marks 没有而本根匹配表有的行 → **以当前目录实际存在为准对账**（`download` 表 ∪ 当前一级作品目录扫描）：不再「marks 没有就删」——`VeneraImportStaging.build` 是逐条 `INSERT OR REPLACE`（不删旧行，`:150-156`），目录已删的 marks 残留会被当成有效；staging 重建后旧行也可能是幽灵。仅在护栏通过后执行；删除条件必须是「目录不存在 **且** download 行不存在」，具体口径以 `loadVeneraMarks` / `download` 实际内容为准并在执行记录写明。
5. 记录 `last_sync_root/at` 与 `marks_fingerprint`（`entry_id|covered|sourceKey|comicId` 排序后哈希）。
6. **重导回放**：staging 重写把 download 行 json 洗回初始值 → 对 `state='matched'` 且 `matched_meta_json` 非空的行，用同一写回器把快照重新写进 download 行（**不重拉网络**）；回放失败只记 `replayFailed`（可再试），状态仍 matched。`matched_meta_json` 为空（旧数据）→ 重置到 baseline 档提示重匹配，避免「已匹配但下载记录空」。
   - ⚠️ **回放必须一并写回 `sourceKey` 与 `comicId`**（来源 = 匹配行的 `matched_source_key` 换算下载口径、`matched_comic_id`）——只回放 `matched_meta_json` 不够：staging 重建会把 json 洗回 `sourceKey='venera_import'`、`comicId=''`，未覆盖档 matched 重导后会丢源/id；manual 保留 matched 同理。实现：回放器输入 = `matched_meta_json` + `matched_source_key` + `matched_comic_id` + `matched_target`（任一缺失 → 按「旧数据无可回放」重置 baseline 档）。
7. 全部在一个 `BEGIN IMMEDIATE … COMMIT` 事务里；失败回滚，不半途改状态。

**与暂存库写的竞态**：写 download 行时 `busy_timeout`（`loadVeneraMarks` 用 2000ms，`venera_import_marker.dart:69-71`）重试 1–2 次，仍失败归 `writeFailed`（可重试）；staging 构建期间不可并行触发匹配（入口/按钮状态保障）。

#### 14.3.6 `VeneraCoveredItem` 扩展（只增可选字段）

```dart
class VeneraCoveredItem {
  final String sourceKey;
  final String comicId;
  final String title;
  // 新增（可选，默认 null；既有构造点零改）：
  final String? favoriteFolder; // 命中的收藏夹名（历史/图片收藏命中为 null）
  final String? favoriteTarget; // VeneraFavoriteItem.id
  final int? favoriteType;      // FavoriteType.key
  final String? author;         // 预留展示/离线写回（P1）
  final List<String> tags;      // 同上（默认 const []）
  final String? coverPath;      // 同上（VeneraFavoriteItem.coverPath）
  final String? origin;         // 'folder' | 'history' | 'imageFavorite'（诊断）
}
```

- `buildVeneraCoverageIndex`（`venera_import_matcher.dart:109-151`）在收藏夹来源（`:115-122`）填全；历史/图片收藏来源只填 `origin`；`_putCoverage` 的 `putIfAbsent`（`:185-192`）先到先得不变（收藏夹优先于历史/图片收藏，`:104-105` 已有注释）。
- 用 `favoriteTarget`（原 id）而非 canonical：`updateComicInfo` 定位的是 `_importFavorites` 写入的 `FavoriteItem(target: it.id, type: FavoriteType(mapping.type))`（`venera_import_service.dart:777-786`）。
- 既有 `VeneraCoveredItem` 构造全可选 → 不破坏现有测试；`venera_import_staging.dart` 不读新字段（零影响）。

### 14.4 匹配执行（T7）

#### 14.4.1 内部结果分类与失败处置

| 结果 | 来源 | 重试 | 状态 | 页面显示 |
|---|---|---|---|---|
| `success` | 详情成功 + 下载记录写回成功（收藏夹写入的 skipped/missing 不算失败，§14.4.5） | — | → `matched` | 「已匹配 · 源名」 |
| `failed` | 122 `failed`（网络/超时/引擎/解析） | **是**（调度器 `retryLimit=2`，退避 200ms×(n+1)） | 不变 | 失败原因 + 「重试」 |
| `invalidTarget` | 122 `invalidTarget` | 否 | 不变 | 「作品标识无效」+「手动指定」 |
| `unsupportedSource` | 122 `unsupportedSource`（含 `custom_<key>` 未能归一到已装 JS 源、未知源） | 否 | 不变 | 「不支持的来源」+「手动指定」 |
| `unsupportedDetail` | 122 `unsupportedDetail`（JS 未实现 `comic.loadInfo`） | 否 | 不变 | 「该源未提供详情」+「手动指定」 |
| `writeFailed` | 详情成功但写 download 行失败（IO/忙/锁） | 是 | 不变 | 「写回失败」+「重试」 |
| `noMatch` | 未覆盖档：剥后为空 / 搜索无结果 / 最高相似度 < 0.85 | 否 | 不变（留在未覆盖） | 「未找到相似结果 / 需人工指定」+「手动指定」 |
| `noSearchableSource` | 未覆盖档：无可用源（停用/未登录/无 `searchPageData`）或空标题 | 否 | 不变 | 「没有可用的搜索源（检查登录/启用）」 |
| `cancelled` | 排队取消（`SourceTaskCancelled`）或边界取消 | — | 不变 | 不算失败、不写错误 |
| `replayFailed` | 重导回放写 download 失败 | 可再试（下次 sync） | 仍 `matched` | 提示「元数据回放失败」 |

- **只对 `failed`/`writeFailed` 重试**（122 §4.2 失败语义 + 本表）；`last_error_kind` 存枚举，`attempt_count` 每次尝试 +1（含重试）；取消不写错误。
- 详情默认 `useCache: true, writeCache: true`；`fromCache=true` 可记为 0 次网络；`tags` 空成功不写缓存（`online_detail_info.dart:676-678`），下条可能再取，不影响正确性。

#### 14.4.2 覆盖档：`fetchOnlineComicDetail` → 写回

1. **sourceKey 归一**：`resolveVeneraDetailSourceKey(baseline_source_key)`：
   - 内置 6 源（小写）→ 原样；
   - `custom_js_<key>` → 若该 JS 源存在（`jsSourceRecordFor` 或 `ComicSource.find`）→ 原样；
   - `custom_<key>`（venera 旧口径）→ 拼 `custom_js_<key>`，若已装 → 用它；`custom_<key>_2` 剥后缀再试一次；
   - 其它（未知串、`custom_<key>` 但 JS 源未装）→ `unsupportedSource`（不重试，可手动指定）。
   - 调统一入口前按 `ComicSource.isEnabled` 前置拦截（`comic_source.dart:105-106`；交接待办 154 口径）。
2. **target**：直接传 `baseline_comic_id` 给 `fetchOnlineComicDetail`（入口内部做 canonical）；**不要**用 `favorite_target` 当详情 target（它只是收藏定位）。
   - 待真包验证：EH 若 `comicId` 是 `gid-token` 而非完整链接 → `invalidTarget`（`online_detail_info.dart:233-249`）；若确如此，是否加「仅 ehentai 的 `https://e-hentai.org/g/<gid>/<token>/` 拼接」待拍板（§14.9-8）。
3. 调 `fetchOnlineComicDetail(sourceKey: 归一后, target: baseline_comic_id)`；成功取 `detail`（`title/author/coverUrl/tags/uploader/subTitle/pageCount/id/target`）→ §14.4.5 写回 → 写匹配表：`state='matched', match_via='covered', matched_source_key=归一后, matched_target=detail.target, matched_comic_id=detail.id, matched_meta_json=…, similarity=NULL`。
4. 覆盖档**不搜索**；归一失败/不支持 → `unsupportedSource`/`unsupportedDetail`，页面给「手动指定」出路。
5. `detail.tags` 或 `title` 空仍可成功（122 语义）：空字段不覆盖原值，不算失败。

#### 14.4.3 未覆盖档：反向搜索（89 §4.2）

- **去噪**：`stripTitleNoise(directory_name)`（`comic_title_matcher.dart:72-92`）；结果为空 → 不搜、`noMatch`（提示「需人工指定」）。**先判空再比相似度**（空对空返回 1.0）。不设「≤2 字算异常」阈值（§10.4）。
- **候选源（推荐默认）**：内置 4 源 `picacg / jm / ehentai / nhentai`，按标题语言排前后并「命中即停」：
  - 含平假名/片假名（U+3040–U+30FF）→ 先 `[picacg, jm]`，再 `[ehentai, nhentai]`；
  - 拉丁字母为主且无 CJK → 先 `[ehentai, nhentai]`，再 `[picacg, jm]`；
  - 其它（中文等）→ 先 `[jm, picacg]`，再 `[ehentai, nhentai]`。
  - 搜索前过滤：`source.isEnabled` 且 `searchPageData != null` 且 `(!requiresLogin || isLoggedIn)`（同 `online_search_logic.dart:92-98`、`:62` 口径）；JS 源本轮不参与自动反向搜索（多组选项；`online_search_logic.dart:209-211` 对多组直接报错）。
- **搜索调用**：`source.searchPageData!.openSession(SearchQuery(sourceKey: source.key, inputKeyword: stripped, option: data.defaultOption, effectiveKeyword: stripped))` 取第 1 页（`SearchQuery` 字段 `search_query.dart:64-99`；`openSession` 默认实现 `comic_source.dart:1631-1632`）。
  - 不在 foundation 里 import 页面层 `online_search_logic.dart`；把「启用/登录检查 + 取第 1 页」做成 `lib/foundation/venera_match_search.dart` 的薄函数，与 `online_search_logic.dart:91-98` 同口径（**单点定义，不两套**；或把检查提到 `comic_source.dart` 公共函数，二选一）。
- **相似度**：候选 `BaseComic.title`（`base_comic.dart:1-21`）；`titleSimilarity(stripped, candidate.title)`（`:141-159`），另算 `titleSimilarity(stripped, stripTitleNoise(candidate.title))`，**两者取高**；最高分 ≥ `defaultTitleMatchThreshold`（0.85，`:21`）才采纳；记录最高分与最高候选；同分取先出现者。
- **搜索错误处理**：某源 `Res.error`（`res.dart:29-63`）→ 继续下一个候选源；全部源都出错且无任何成功结果 → `failed`（可重试）；有源成功但均未达阈值 → `noMatch`。
- **采纳后**：用该源 key + 候选 `id` 调 `fetchOnlineComicDetail` → §14.4.2 第 3 步同款写回 → `match_via='auto'`、`similarity=最高分`；`matched_source_key` 用该内置源小写 key。
- **不猜**：未达阈值/无结果/无可用源均**留在未覆盖档**，不自动手动、不写「已匹配」。

#### 14.4.4 手动指定（89 §11）

- 入口：未覆盖档、失败行、已匹配行的单条操作 → 底部弹层/对话框：
  - 显示 `directory_name`；
  - **来源**下拉：全部已启用源（`ComicSource.availableSources`，`comic_source.dart:103-104`；内置 + 已装 JS；按 `name` 排序；多时带搜索框）；值为 `source.key`；
  - **作品 id / 链接**：单输入框；直接作为 target 传统一详情（`resolveDetailTargetId` 对 jm/nh/pixiv 自动抽 id/链接，pixiv 支持 `/artworks/<id>`，EH 需完整链接，picacg/komiic 原样）。
  - 「确认指定」/「取消」。
- **链接→id 的通用解析是 122 §4.7 的 P1（未做）**：本计划不新增 URL 抠 id；能被 `resolveDetailTargetId` 直接接受的形态就成功，否则 `invalidTarget` 并提示。若要「任意链接自动认源/认 id」→ P1。
- 行为：确认 → 单条执行（不搜索、`match_via='manual'`）；详情成功 + 写回成功 → `state='matched'` 并持久化（重启仍在）；失败 → 不改 state，就地展示分类错误，可改 id 重试。
- 手动结果不被自动任务覆盖（批量扫到 `match_via='manual'` 的 matched 跳過）；sync 的 baseline 变化也保留（§14.3.5）。
- 手动指定的收藏夹写回：通常无 `favorite_*` → 只写 download 记录，`favorite_write_state='skipped'`。
- 「不需要匹配」→ `state='ignored'`；「重新加入匹配」→ 回 baseline 档。不做「候选列表」搜索 UI（§11 已定：手动匹配 = 手动指定）。

#### 14.4.5 写回（两条落点）

**A. 暂存库 `download` 行 json（读-改-写，幂等）**
- 打开：`PixivLibrary.openDownloads(root)`（`pixiv_library.dart:202-213`）；取 `SELECT json FROM download WHERE id = ?`；decode → 只改以下键（**白名单语义：存在覆盖、不存在新增**）：
  - `sourceKey`：下载记录口径（与导入覆盖档一致，写 `VeneraTypeMapping.sourceKey`；手动/自动的源 key 换算：内置同名、JS `custom_js_<key>` → `custom_<key>`）；**匹配表 `matched_source_key` 仍存统一详情口径**（§14.9-4 可拍板统一）；
  - `comicId`：`detail.id`；**⚠️ EH 例外写 `detail.target`（完整画廊链接）**——EH 的 `comicId` 若是 `gid-token`（`getGalleryId` 形态）会让本地详情页「在线详情」入口打不开（`EhentaiComicPageV2(link)` 需完整链接，`eh_comic_page_v2.dart:98/112`）；各源实现前用 `comicPageBuilder` / `resolveOpenTarget` 核对可接受形态，T7.1 验收加一条（EH target 可点击进详情）。
  - `sourceName`：源显示名（`ComicSource.find(key)?.name`，未知保持原值）；
  - `cover`：`detail.coverUrl`（非空才写）；
  - `tags`：`sanitizeFavoriteTags(detail.tags)`（非空才写；空保留原值——覆盖档原为 `[]` 则保持空）；
  - `uploader`：`detail.uploader`（非空写）；`subTitle`：`detail.subTitle`（非空写）；`pageCount`：`detail.pageCount`（非空写）。
  - **不写** `name`/`id`/`title` 列/`directory`/`time`/`size`/`downloadedEps`/`chapters`：`download.title` 与 `json.name` 是目录名（`venera_import_staging.dart:126-148`），改了会破坏目录对应与已下载页显示。
- 写：`UPDATE download SET json = ? WHERE id = ?`（不 `INSERT OR REPLACE` 整行）；json 内 `id` 保持 = `entry_id`（`download_model.dart:210-217` 的三个对齐点仍成立）。
- 改 `sourceKey` 不换解析类型（含 `sourceKey` 键仍走 `CustomDownloadedItem`，`:213-214`），但 `local_comic_detail_page.dart:2162` 的 `isJsSourceKey(concrete.sourceKey)` 可能对 JS 源匹配行变 true → 见 §14.8 R5。
- 失败（IO/忙/锁）→ `writeFailed`（可重试）；`matched_meta_json` 记录写回字段快照供回放。

**B. 收藏夹条目 4 字段（仅当 `favorite_folder/target/type` 非空）**
- 先查：`LocalFavoritesManager().getAllComics(favorite_folder)`（用法同 `local_favorites_update.dart:204`）中找 `target == favorite_target && type.key == favorite_type`：
  - 找不到 → `favorite_write_state='missing'`（不算失败：可能已删/被移动；页面提示「只补了下载记录」）；
  - 找到 → `LocalFavoritesManager().updateComicInfo(folder, favorite_target, favorite_type, name:, author:, tags:, coverPath:)`（`local_favorites_comics.dart:278-295` → `local_favorite_group_service.dart:1625-1651`）：
    - `name = detail.title`（trim 空 → null 保留原值；§14.9-6 是否写标题待拍板，推荐写）；
    - `author = detail.author`（空 → null）；
    - `tags = sanitizeFavoriteTags(detail.tags)` 非空才传（空不传，保留原值；同 120 口径 `local_favorites_update.dart:403-423`）；
    - `coverPath = detail.coverUrl`（空 → null）。
  - 返回 `false`：因已预先查存在 → 视为 `unchanged`（无变化 = 幂等成功），**不当失败**（`:360` 的语义）。
  - 异常 → `favorite_write_state='failed'`；**不阻塞 `matched`**（download 已成功）：页面提示可重试（§14.9-11 可拍板改为阻塞）。
- 不改收藏条目的 `time`/`display_order`（`local_favorites_comics.dart:269-272` 既有不变量）。

**C. 单条顺序与失败语义**
1. 详情成功 → 2. 写 download 行（失败 → `writeFailed`，状态不变）→ 3. 写收藏夹（失败/缺失只记状态，不回滚）→ 4. 表行一次 UPDATE：`state='matched'` + `matched_*` + `matched_meta_json` + `favorite_write_state` + 清错误。
- 崩溃在 2/3 与 4 之间：下载行/收藏已补，状态仍原档 → 重跑同值覆盖，幂等可接受。

#### 14.4.6 调度（`SourceTaskScheduler`）

- 一轮批量建一个 `SourceTaskScheduler(maxConcurrentSources: 3, retryLimit: 2, retryBaseDelay: 200ms)`（默认，`source_task_scheduler.dart:32-38`），结束/取消后 `dispose()`（`:180-195`）。
- **任务按真实源 key 分 lane**（`run(sourceKey, task)`，`:96-100`）：同源串行、不同源并发。
- **覆盖档**：lane key = 归一后的详情源 key；归一失败不入队，直接 `unsupportedSource`。
- **未覆盖档两阶段**（避免在 lane 内嵌套 `run` 另一源造成跨 lane 占槽互等）：
  - 阶段 1「搜索」：**先提交、后 await**——对每条未覆盖 entry 按候选源顺序**并发提交** `scheduler.run(源 key, () => searchOneSource(...))`（把 Future 收集进列表，`await Future.wait(...)`；不要逐条 `await`，否则活跃源恒为 1，D12 不成立）；命中即停并记入 `pendingDetails`；未命中/不可用记 `noMatch`/`noSearchableSource`。
  - 阶段 2「详情+写回」：对 `pendingDetails` 同样**先提交后 await** `scheduler.run(详情源 key, () => fetchAndWrite(...))`（跨源并发、同源由 scheduler 串行；与覆盖档同一执行函数）。
- **重试映射**：`_fetchAndWrite` 收到 `failed` 时抛可重试异常（`_RetryableMatchFailure`），`run(..., shouldRetry: (e) => e is _RetryableMatchFailure)`；`writeFailed` 同类；`invalidTarget/unsupported*` 直接返回结果对象（不抛、不重试）。搜索单源 `Res.error` 不重试、继续下一源。
- **取消/暂停/续跑**：
  - runner 持 `isCancelled`/`isPaused` 标志；每个任务开始前检查 → 已取消则抛 `SourceTaskCancelled`（`:10-15`）并结束。
  - 取消：置标志 → `scheduler.cancelPending()`（`:167-172`，只取消排队）→ 等进行中任务自然结束 → `dispose()`；已完成写库保留，未开始保持原档，可续跑。
  - 暂停（若做）：置 `paused` → 不再提交新任务 → 等进行中结束；「继续」从游标续提。若成本高，初版可只做「取消 + 续跑」并把按钮文案改为「停止」。
  - 续跑：再点匹配读当前 `covered/uncovered` 行；`matched` 跳过；`failed/writeFailed` 重试；`noMatch/noSearchableSource` 默认也重跑（源登录状态可能已变）。
- **进度/去重**：`onProgress(completed, total)`、`activeSourceCount`（`:78`）/`pendingTaskCount`（`:84`）；同一 entry 禁止并发；重复点击由 `isRunning` 拦截；批量开始时固定一次条目快照；页面退出 → 停提交（不后台偷跑，§14.9-9）。
- **停用源前置**：详情/搜索前 `ComicSource.isEnabled` 检查（交接待办 154 / 122 §12.4 偏差 6）。

#### 14.4.7 与「更新信息」的关系（D11）

- 本轮**不替换** `local_favorites_update.dart:193-462` 的「更新信息」（收藏页按夹重取详情），匹配页只服务「已下载目录」；共用 `sanitizeFavoriteTags`、`updateComicInfo`、`fetchOnlineComicDetail` 与同一套 tags/author/cover 口径。两者都写「详情全量 tags（sanitize 后）」；合并留给 P1（避免改动已验收链路）。

### 14.5 匹配页面（T8）

#### 14.5.1 入口与空态

- **主入口（工具版）**：`tools.dart:430-435` 的 `VeneraImportManagementPage` 保留并改为三档匹配页（页面类名可保留，内部换数据源；AppBar 标题「venera 导入管理」或「匹配队列」）；**删除 SnackBar 占位**（`venera_import_management_page.dart:54-58`）。
- **次入口（引导版）**：`import_guide_page.dart` 结果页加「看看匹配进度」按钮 → push 同一 `VeneraImportManagementPage`（只加按钮/路由，不改引导步骤、不动 `VeneraPackageImporter` typedef）。仅 `withDownloadDir` 且 `_stagingBuilt` 为 true 时显示；`dataOnly` 不显示（无暂存库，匹配无输入）。
- **空态**：未配置暂存根 / marks 为空 / 匹配库为空且 sync 得空 → 「还没有可匹配的下载记录。请先在导入指引里选『连同下载目录』导入一次 venera 数据。」（可选跳转按钮）。库损坏 → 显示错误 + 重试，不崩。
- **加载**：进页面 →（需要时）`syncFromStaging` → 读三档计数 + 当前档列表；下拉刷新重读；读取期间用现有 `CircularProgressIndicator` 占位（`:124`）。

#### 14.5.2 三档视图

- 顶部分段控（复用 `AnimatedSegmentedControl`，现有 `:81-91`）：「覆盖 N / 未覆盖 N / 已匹配 N」；`ignored` 不计入，单独入口「已忽略 N 条」。
- 计数条：`覆盖 @covered 条 / 未覆盖 @uncovered 条`（沿用现有 `.tlParams` 文案，`:106-109`）。
- 行（ListTile，沿用 `:148-164` 结构）：
  - 标题：`directory_name`；
  - 副标题（按档 + 状态）：
    - 覆盖：「来源：<源显示名/sourceKey>」+（未匹配 / 匹配中 / 失败原因）；
    - 未覆盖：「未匹配到任何源」+（失败原因：`noMatch`→「未找到相似结果」、`noSearchableSource`→「无可用搜索源」、`invalidTarget` 等）；
    - 已匹配：「<源名> · <id/target>」，可标 `via`（覆盖/自动/手动）与 `similarity`（如「相似度 0.92」）；
  - trailing：未匹配行 → 单条「匹配」+「…」菜单（手动指定 / 不需要匹配）；失败行 → 「重试」；已匹配行 → 「重新匹配」（可选「手动指定」）。
- 空档文案按档区分（如「这一档还没有条目」）。

#### 14.5.3 逐条与批量触发

- **逐条**：
  - 「匹配这一条」：按 state 走覆盖档执行 / 未覆盖档搜索；行内 spinner/状态；结束刷新该行与计数；
  - 「手动指定」：§14.4.4 弹层；成功后刷新；
  - 「不需要匹配」/「重新加入匹配」/「重新匹配」。
- **批量**（顶栏或底部）：
  - 推荐：`补全覆盖 N`（覆盖档未匹配）、`搜索未覆盖 N`（未覆盖档）、`匹配全部未匹配`（两者合并）；最简版可只做「匹配全部未匹配」+「仅重试失败」；
  - 运行中：进度条 `已完成 / 总数` + 阶段（「拉取详情…」/「搜索中…」）+ 暂停（若做）/取消；
  - 完成摘要：`成功 N / 未找到 N / 不支持 N / 失败 N / 取消 M`（风格同 `LocalFavoriteUpdateReport` 摘要 `local_favorites_update.dart:464-478`）；
  - 批量前：无可用源/无未匹配 → 直接提示，不空跑。
- 本轮不做多选；将来若要复用 `BatchDownloadSelectionMarker` / `OperationQueueController` 公共层（115/116 结论：不整体复用 `BatchDownloadSession`）。

#### 14.5.4 刷新与文案

- 收藏夹写回后的列表刷新由 `updateComicInfoAsync` 内部的 `_emitAndSync` 负责（`local_favorite_group_service.dart:1645-1648`）；已下载页显示新字段依赖其下次加载/既有刷新机制（实现时查 `download_snapshot_reader` / `App.localDataVersion` 等既有路径，不新造）。
- 匹配表变化由页面 `setState` 重读；不依赖 marks 变化通知。
- 文案：「说人话」——不出现「暂存库」「下载根」「归宿」等实现词（89 §5 原则）；用「已下载目录」「来源」「匹配」「作品 id」。

### 14.6 任务拆分（T6.1–T8.3）

| 编号 | 内容 | 主要文件（新/改） | 依赖 | 该步验收 |
|---|---|---|---|---|
| **T6.1** | 匹配库 + DDL + CRUD + 按根/档/单条查询 + 状态机（covered/uncovered/matched/ignored）+ 计数 | 新 `lib/foundation/venera_match_store.dart`；新 `test/venera_match_store_test.dart` | — | 单测：建库/幂等/根隔离/状态转移/计数/损坏降级；`dart analyze lib` 0 |
| **T6.2** | `VeneraCoveredItem` 扩展（favorite_folder/target/type/author/tags/coverPath/origin）+ `buildVeneraCoverageIndex` 填线索 + 旧测试兼容 | `lib/foundation/venera_import_matcher.dart`（+ 测试） | — | 既有 matcher/`import_guide_test`/`venera_staging_source_test` 全绿；新增线索断言（收藏夹来源有 `favorite_*`，历史/图片收藏为 null） |
| **T6.3** | `syncFromStaging`：读 marks + diff + 空快照护栏 + 回放 + 指纹；导入页 staging 成功尾部加钩子；管理页 warm-up（可随 T8.1） | `venera_match_store.dart`；`import_guide_page.dart`（`_importDownloadDirectory` 尾部 `:1107-1115`）；新 `test/venera_match_sync_test.dart`（可注入 root/marks） | T6.1/T6.2 | sync 测试：新增/基线不变保留 matched/基线变化重置/manual 保留/空 marks 不删/目录消失删除/回放/指纹；`import_guide_test` 不红 |
| **T7.1** | 写回器：download 行 json 读改写（只改约定键）；收藏夹 4 字段（先判存在；false=unchanged；missing/skipped/failed）；`matched_meta_json` 快照与回放 | 新 `lib/foundation/venera_match_writer.dart`；新 `test/venera_match_writer_test.dart` | T6.1 | 单测：只改约定键；id/name/title 不变；tags 空保留；收藏不存在→missing；存在无变化→unchanged；回放幂等 |
| **T7.2** | 覆盖档执行：sourceKey 归一（`custom_<key>`→`custom_js_<key>`；内置小写；未装/停用→unsupportedSource）；`fetchOnlineComicDetail` → 写回 → matched；失败分类落表 | 新 `lib/foundation/venera_match_runner.dart` | T6.1/T7.1 | 单测（注入 `detailFetcher`）：成功写回 + 状态；invalidTarget/unsupportedSource/unsupportedDetail 不重试；failed 重试 2 次；停用源拦截 |
| **T7.3** | 未覆盖档反向搜索：纯函数（语言候选序、`stripTitleNoise`、相似度取高、0.85、命中即停、空标题→noMatch）+ 搜索适配（启用/登录前置；`SearchPageData.openSession` 第 1 页） | 新 `lib/foundation/venera_match_search.dart`；新 `test/venera_match_search_test.dart` | T7.2（复用详情+写回） | 单测（注入搜索函数）：空/纯噪音→noMatch；日/英/中排序；0.85 边界；候选标题 strip 后取高；搜索失败继续下一源；全不可用→noSearchableSource |
| **T7.4** | 批量调度：两阶段（先搜后详情）；`SourceTaskScheduler` 按真实源 key 分 lane；`failed`/`writeFailed` 可重试异常映射；取消/暂停/续跑；进度；dispose；重复点击拦截 | `venera_match_runner.dart`（扩展）+ 新 `test/venera_match_runner_test.dart` | T7.2/T7.3 | 单测：同源串行/不同源并发（采样）；重试次数；取消后已完成保留、未开始不入账、可续跑；进度计数；无嵌套 lane 等待 |
| **T7.5** | 手动指定 / 跳过 / 不需要匹配 / 重新匹配 / 重新加入：单条 API（override source+target, via manual）；状态迁移；手动不被自动覆盖 | `venera_match_runner.dart` + `venera_match_store.dart`（+ 测试） | T7.2 | 单测：manual 成功→matched/manual；失败不改状态；自动批量跳过 manual；ignored 恢复；baseline 变化保留 manual |
| **T8.1** | 管理页三档化：读匹配库（warm-up）；三档分段/计数/列表/行状态与错误/空态/下拉刷新；删除占位 SnackBar | `lib/pages/venera_import_management_page.dart`（改）+ 页面测试 | T6.1/T6.3/T7.4 | widget 测试（注入 store/runner 假实现）：三档切换/计数/空态/失败原因/单条回调；占位文案消失 |
| **T8.2** | 逐条/批量交互：单条匹配、手动指定弹层（源下拉+搜索/id 输入）、不需要匹配、批量匹配/重试失败/进度/暂停/取消/结果摘要 | 页面 + 可拆 `lib/pages/venera_match_*` 组件；新测试 | T8.1/T7.4/T7.5 | widget 测试：源下拉过滤/排序；空/非法输入提示；批量进度与取消；结果摘要计数 |
| **T8.3** | 引导结果页入口：`import_guide_page.dart` 结果页加「看看匹配进度」（仅 withDownloadDir 且 staging 成功）；跳转管理页；不改步骤/typedef/文案重写 | `import_guide_page.dart`（小改）+ 测试 | T8.1 | `import_guide_test` 增用例：按钮出现条件/导航；既有步骤测试不红 |

**顺序**：T6.1 → T6.2 → T6.3 → T7.1 → T7.2 → T7.3 → T7.4 → T7.5 → T8.1 → T8.2 → T8.3。
**每步完成**：跑该步新增测试 + 相关回归（`$env:PUB_CACHE='D:\DevCache\pub'`，`flutter test --no-pub …`）→ `dart analyze lib` 0 → 在 §14.12 追加一行执行记录。

### 14.7 验收

#### 14.7.1 自动化（新增）

| 测试文件 | 覆盖 |
|---|---|
| `test/venera_match_store_test.dart` | DDL / 根隔离 / 状态机 / 计数 / 忽略与恢复 / 损坏降级 |
| `test/venera_match_sync_test.dart` | 新增条目 / 基线不变保留 / 基线变化重置 / 手动保留 / 空 marks 护栏 / 目录消失清理 / 回放 / 指纹 |
| `test/venera_match_writer_test.dart` | download 仅改约定键（title/name/id 不变）；收藏 4 字段；missing/unchanged/skipped/failed；回放幂等 |
| `test/venera_match_runner_test.dart` | 覆盖档成功/失败分类/重试次数；调度同源串行；取消续跑；进度；手动指定；ignored；manual 不被覆盖 |
| `test/venera_match_search_test.dart` | 去噪空→noMatch；语言候选序；相似度取高与 0.85 边界；命中即停；源不可用；搜索错误继续下一源 |
| 页面测试（T8 并入） | 三档切换、计数、空态、手动指定弹层、批量进度/取消、引导结果页入口 |

#### 14.7.2 回归与静态检查
- `dart analyze lib` → **No issues found!**
- 既有回归全绿：`test/source_task_scheduler_test.dart`、`test/comic_title_matcher_test.dart`、`test/venera_download_list_test.dart`、`test/venera_import_service_test.dart`、`test/venera_type_mapping_test.dart`、`test/venera_staging_source_test.dart`、`test/import_guide_test.dart`、`test/online_comic_detail_test.dart`、`test/online_detail_info_test.dart`、`test/local_favorites_update_js_test.dart`。
- 测试用临时目录 + 可注入 rootPath/dbPath/fetcher/searchFn（不连真网、不依赖设备）。
- **本计划阶段未跑任何命令**（只读核对）；以上为执行时要求。

#### 14.7.3 真机项（列单，需用户/真包验证；执行者不假称通过）
1. **真包 + 真下载目录**（如 `C:\Users\tanad\Downloads\1796496419.venera` 或用户现包 + 真 venera 下载根）：一次性「连同下载目录」导入后 → 工具页「venera 导入管理」→ 三档计数与导入时覆盖/未覆盖数一致（覆盖 + 未覆盖 = 目录总数；已匹配 = 0）。
2. **覆盖档单条**：点「匹配」→ 成功移入已匹配（via=覆盖）；收藏夹对应条目 name/author/tags/cover 已变；已下载页该目录显示真实来源/封面/标签（若页面读取 json）；再次匹配不再发网络请求（已 matched 跳过）。
3. **覆盖档批量**：3 源并发、同源串行（日志/抓包）；429/超时按 `failed` 重试最多 2 次；`invalidTarget`/`unsupportedSource` 不重试且显示原因。
4. **未覆盖档**：一条未覆盖目录「匹配这一条」→ 搜索命中 → 已匹配（可显示相似度）；剥成空的目录显示「需人工指定」不崩。
5. **手动指定**：未覆盖/失败行 → 选源 + 填 id → 成功移入已匹配且重启仍在；自动批量不覆盖；错误 id → 显示错误且状态不变。
6. **不需要匹配/恢复**：标 ignored 不计三档；恢复后回原档。
7. **暂停/取消/续跑**：批量取消 → 已完成保留、未开始回原档；再点从剩余继续；暂停/继续不重跑已完成。
8. **重导不丢匹配**（核心）：已匹配若干条后重跑导入（连同下载目录，staging 重建）→ 已匹配仍在三档且 download json 的 tags/cover/sourceKey 被回放（不重拉）；基线变化行按 §14.3.5 重置并提示。
9. **空态**：dataOnly / 未建暂存库 / 删暂存根 → 空态引导不崩。
10. **既有「更新信息」回归**：收藏页单条/批量更新信息行为不变。
11. **观感**：深色模式/窄屏三档分段与列表不溢出；文案无实现词。
（真机项完成前不把 §14 或 89 标为已完成；是否写入 `交接待办.md` 由 lead 定。）

### 14.8 风险与未知

| # | 风险 / 未知 | 影响 | 缓解 / 验证 |
|---|---|---|---|
| R1 | `VeneraCoveredItem.sourceKey` 与统一详情口径不同（`custom_<key>` vs `custom_js_<key>`；图片收藏还可能原样兜底） | 覆盖档大量 `unsupportedSource` | §14.4.2 归一函数 + 单测；`jsSourceRecordFor` 判已装；`_2` 后缀重试；否则可手动指定 |
| R2 | EH 的 `comicId` 可能是 `gid-token` 而非完整链接 | 覆盖档 EH 全 `invalidTarget`（`online_detail_info.dart:233-249`） | 真包实测（§14.7.3-3）；若确如此 → 是否加兜底拼链待拍板（§14.9-8） |
| R3 | staging 重导重写 download 行 json | 已匹配元数据被洗回空 | sync 后回放 `matched_meta_json`；失败记 `replayFailed` 可重试 |
| R4 | 写 `download.db` 与 staging/下载页并发 | `SQLITE_BUSY`/锁 | 单行短事务 + `busy_timeout` + 重试 → `writeFailed`；不在导入中并行匹配 |
| R5 | 写真实 `sourceKey` 影响 `CustomDownloadedItem.sourceKey` 消费点（如 `local_comic_detail_page.dart:2162` 的 `isJsSourceKey` 分支） | 本地详情页行为变化 | 推荐下载记录用旧口径（内置小写 / `custom_<key>`），匹配表另存详情口径；实现前 grep 全部消费点（§14.9-4） |
| R6 | `download` 记录无 `author` 字段 | 下载记录看不到作者 | 作者只写收藏夹 4 字段；下载 author 属 T10（P1） |
| R7 | `updateComicInfo` false 语义 + `PicaKeep-已下载` 夹也当普通收藏夹 | 误判失败 / 写错夹 | 写前判存在（§14.4.5B）；`favorite_folder` 取导入时命中原夹，清单夹命中也照写；`missing` 提示可查 |
| R8 | 旧暂存库/旧 marks 无 `favorite_*` 线索 | 收藏夹不写回（只写 download） | 记 `skipped` 并提示「重导一次可写入收藏夹」；P1 按 `(comicId,type)` 跨夹反查 |
| R9 | 反向搜索误配（0.85 也可能同作者不同作品） | 错误来源 | 阈值 0.85、记录 similarity、P1 候选复核；手动可改；89 §8 R2 已记 |
| R10 | 反向搜索请求量（未覆盖 × 最多 4 源） | 慢/限速 | 语言排序 + 命中即停 + 同源串行；可暂停/取消；只第 1 页不翻页 |
| R11 | `OnlineSearchLogic.prepare` 在页面层；JS 多组选项不能直接 `loadPage` | 前置口径分裂 | `venera_match_search.dart` 薄函数与 `online_search_logic.dart:91-98` 同口径（单点）；内置 4 源单值；JS 不参与自动搜索（P1） |
| R12 | 统一入口不抛异常 & 调度器靠异常重试 | `failed` 不重试 / 误重试 | 执行层把 `failed`/`writeFailed` 包成可重试异常 + `shouldRetry`；其余分类返回结果不抛；单测锁定次数 |
| R13 | 已停用 JS 源统一入口仍可取详情（交接待办 154） | 停用源被匹配 | 调统一入口前 `ComicSource.isEnabled` 拦截 |
| R14 | 空 marks（暂存根暂读写失败）触发同步清空 | 丢匹配进度 | 空快照护栏：只读不删 + 页面提示 |
| R15 | 暂存根移动/删除/换根 | 残留旧行、回放写错根 | 主键含 `root_path`；只显示当前根；换根按目录消失清理；删根后空态 |
| R16 | 详情成功但 `tags` 空不写缓存 | 重复请求 | 视为成功；空 tags 不覆盖原值；无正确性问题 |
| R17 | 写收藏夹逐条触发 `_emitAndSync`（`local_favorite_group_service.dart:1645-1648`） | 列表抖动/耗时 | 单条 1 次（一夹）可接受；批量优化 P1 |
| R18 | 页面退出后继续跑/后台被杀 | 进度/状态不一致 | 初版退出即停提交（进行中收尾），可续跑；后台继续 P1 |
| R19 | Windows SQLite 动态库 | 测试/真机崩 | 复用 `ensureVeneraStagingSqliteLibrary`（`:325-336`）；测试用临时库 |
| R20 | 1375 条大目录首屏/查询耗时 | 首屏慢 | 三档走索引 + COUNT；不一次载入详情；真机计时（可选） |

### 14.9 需用户拍板项（附推荐默认）

| # | 问题 | 推荐默认 | 备选 |
|---|---|---|---|
| 1 | 匹配对象只有「下载目录条目」；「收藏夹里无源条目」要不要也进队列 | **只做下载目录条目**（89 §10/§11 口径；收藏夹缺元数据用「更新信息」） | 增加 `source_kind='favorite'` 行（范围更大、要新基线） |
| 2 | 未覆盖档自动搜索候选源 | **内置 4 源（picacg/jm/ehentai/nhentai）**，按标题语言排前后、命中即停；过滤未启用/未登录/无搜索；JS 源不参与 | 允许 JS 源（要处理多组选项）或只搜 2 源 |
| 3 | 相似度阈值与比较口径 | **沿用 0.85**；候选原始标题与 `stripTitleNoise(候选)` 取高；空标题不搜 | 实测后调阈值 |
| 4 | 下载记录 `sourceKey` 写旧口径（`custom_<key>`）还是统一详情口径（`custom_js_<key>`） | **写旧口径**（与导入覆盖档一致，不改 `CustomDownloadedItem.sourceKey` 现有消费行为）；匹配表另存详情口径 | 统一改详情口径（需核算 `local_comic_detail_page.dart:2162` 等） |
| 5 | 是否改下载记录 `json.name`/`title` 为详情标题 | **不改**：保持目录名（与目录一致）；收藏夹条目才写详情标题 | 改 `json.name`（需处理与目录差异） |
| 6 | 匹配成功后收藏夹 `name` 写详情标题还是保留原名 | **写详情标题**（`updateComicInfo` 支持） | 保留原名 |
| 7 | 手动指定是否要「粘贴任意链接自动识别源/id」 | **本轮不做通用链接解析**（122 P1 未做）；`resolveDetailTargetId` 直接接受的形态可用，其它报 invalidTarget 提示 | 另开小任务做 URL→source/id（依赖 122 P1） |
| 8 | EH 的 `comicId` 若为 `gid-token`，是否加拼完整链接兜底 | **待真包实测后定**；若是则仅 ehentai 拼 `https://e-hentai.org/g/<gid>/<token>/`（写单测） | 全部归 invalidTarget（用户手动指定链接） |
| 9 | 匹配页离开后是否后台继续 | **初版停止提交（可续跑）**，不后台偷跑网络 | 后台继续（需通知/进度框架） |
| 10 | 「暂停」是否初版就做（vs 取消+续跑） | **做取消+续跑**；暂停若成本高先用取消+续跑并改文案 | 完整暂停（队列游标） |
| 11 | 收藏夹写回失败是否阻塞 `matched` | **不阻塞**（download 成功即 matched；`favorite_write_state=failed` 单独提示） | 阻塞整条（两处都成功才 matched） |
| 12 | 已匹配是否允许「重新匹配/重试」 | **做「重新匹配」**（回 baseline 档）与失败重试 | P1 |
| 13 | 匹配页是否显示 `similarity` | 显示（仅未覆盖自动匹配成功） | 不显示 |
| 14 | 是否把「已下载清单」claim 用于筛选/展示（等 T5 接线） | **本轮不用**；T5 后作可选输入 | 本轮先接 T5（不建议） |

### 14.10 与前序计划 / 邻近主题的关系

- **122（统一详情）**：本计划是 122 §5.1「导入 ven 的匹配」的落地。只用 `fetchOnlineComicDetail` + 失败分类 + `detail` 字段（`online_comic_detail.dart:157-263`）；不重写 7 源映射、不重写缓存；不做 122 §4.7 的「链接→id 解析」（P1）。
- **120（收藏到本地详情全量 tags）**：写回沿用 120 口径——`tags` 全量 + `sanitizeFavoriteTags`（`local_favorites_update.dart:128-138`、`:403-423`）；收藏写回走 `updateComicInfo`（`local_favorites_comics.dart:278-295`）；详情缓存复用（TTL 5min / LRU 128、空 tags 不写缓存）。不改「更新信息」现有行为（`local_favorites_update.dart:193-462`）。
- **89 前文**：D1–D15 全部沿用（D9 三档互斥；D11 更新信息同套能力；D12 不同源并发同源串行；D14 可暂停/取消/续跑）。§4.1 → §14.3.3；§4.2 → §14.4.3；§4.3 → §14.4.5（download 核心 json 键 + 收藏夹 4 字段）；§4.4 → §14.4.6；§11 → §14.4.4；§10.4 剥空 = 无法反查 → `noMatch`；T1/T2 零件复用；T4 claim 本轮不依赖；T5/T9/T10 不纳入（§14.1）。
- **116（自定义源长按多选与批量下载）**：只借用「按源调度 / JS 身份 / 源 key 工具」认知；将来复用时用 `BatchDownloadSelectionMarker` / `OperationQueueController` 公共层，**不整体复用 `BatchDownloadSession`**；不动 116 的文件。
- **118（转存本地与在线搜索收藏本地）**：复用 `FavoriteItem` / `FavoriteType` 的 JS 写入形态与「不写错 picacg」原则；匹配页不新建收藏、不走 `buildOnlineFavoriteItem`；不涉及转存。
- **AI 主线（另一子代理）**：**不碰 `lib/foundation/ai/**`**，不依赖 AI；共享只有 `OnlineComicDetail` / `fetchOnlineComicDetail`（122）与 `SourceTaskScheduler`（各自建实例）。
- **交接待办 / 架构页**：本轮只改本文件；第 153 条「后置主线」的 ven 匹配部分由 lead 在 T6–T8 完成后回写；本计划的真机项不预先写入待办。

### 14.11 本轮不做 / 后续候选（P1）

- T5（引导步骤 3/4 + 文案重写 + `VeneraPackageImporter` 两 bool + 把 `downloadList` 转出 `UserDataTransferResult`）；
- T9 迁移文件（D7/D8）；T10 字段扩展（简介/状态/章节数/最新话/更新时间 + download 记录 `author` 字段）；
- JS 源参与自动反向搜索 / 多组选项搜索；
- 候选列表复核 UI（搜索候选可人工挑选）；
- 多选批量、后台继续、逐条「更新信息」统一到匹配表；
- 已下载清单 claim 的筛选/展示；
- 收藏夹跨夹全量反查（旧 marks 无 `favorite_*` 时）；
- 已匹配条目的详情预览（章节/简介）——本轮只写 4 字段 + download 核心键。

### 14.12 执行记录（2026-12-21 执行 T6–T8）

> 2026-12-21 执行 T6–T8（T5 / T9 / T10 按 §14.1 不做）。每步一行（日期 / 步骤 / 测试与 analyze / 偏差或说明）；**未做真机项**（§14.7.3 仍为待验收清单，执行者不假称通过）：测试全部用临时目录 + 注入 fetcher / 搜索 / 根路径，不联网、不依赖设备。执行期间未动 `pubspec.yaml` / `lib/foundation/ai/**` / `online_comic_detail.dart` / `online_detail_info.dart` / `docs/架构/**` / `交接待办.md`；未 commit。
- 2026-12-21 · **T6.1** 匹配库：新增 `lib/foundation/venera_match_store.dart`（`VeneraMatchStore`：`venera_match_entries` / `venera_match_meta` DDL、四档枚举 + 结果分类 / 失败语义枚举、`counts` / `listEntries` / `entry` / `markMatched` / `recordFailure` / `markIgnored` / `restoreIgnored` / `resetToBaseline` / `markReplayFailed` / `clearReplayError` / 元数据键值 / `withWriteTransaction` / `insertBaselineEntry`（测试预置））；读路径库或表不存在 → 空数据且不建库；损坏抛异常交页面错误态。 · `test/venera_match_store_test.dart` **21 通过**；`dart analyze lib` 0。 · 偏差：`markMatched` 记一次成功尝试（`attempt_count+1`，与 `recordFailure` 同口径「每次真正尝试 +1」）；`attempt_count` 在「重新匹配」`resetToBaseline` 时清零（§14.9-12 重新匹配 = 回 baseline 档）。
- 2026-12-21 · **T6.2** `VeneraCoveredItem` 扩展：`lib/foundation/venera_import_matcher.dart` 增可选 `favoriteFolder / favoriteTarget / favoriteType / author / tags / coverPath / origin`（三常量 `veneraCoverageOrigin*` + `hasFavoriteClue`）；`buildVeneraCoverageIndex` 收藏夹来源填全线索（夹名 trim 同导入口径），历史 / 图片收藏只填 `origin`；`putIfAbsent` 先到先得不变。 · `test/venera_import_matcher_test.dart` **9 通过**；既有 `venera_staging_source_test` / `import_guide_test` 全绿；analyze 0。 · 偏差：无（三字段旧构造全默认兼容）。
- 2026-12-21 · **T6.3** 基线同步 + 回放：新增 `lib/foundation/venera_match_sync.dart`（`VeneraMatchSyncResult` / `VeneraMatchSyncStatus{synced,skippedEmpty,noRoot,rootMissing}` / `veneraMarksFingerprint` / `VeneraMatchSyncer.syncFromStaging`：空快照护栏只读不删、根缺失只读不删、对账以 `download` 表 ∪ 一级目录扫描为准（幽灵 mark 不建行、二者都不在才删）、基线相同只刷新、基线变化 manual 保留 / 自动仅同源且 canonical target 相同才保留、否则重置回 baseline 档、matched+meta 可行回放（M1：`matched_meta_json`+`matched_source_key`+`matched_comic_id`+`matched_target`），回放失败记 `replayFailed` 下次 sync 重试、旧数据无可回放重置、整批在一个 `BEGIN IMMEDIATE…COMMIT` 事务；`coverageIndex` 空 = 不刷新收藏夹线索）。导入页：`import_guide_page.dart` 新增 `syncMatchAfterStaging` 注入并用 `_syncVeneraMatchAfterStaging` 在 staging 成功写 prefs 后同步（失败只记 warning，不阻断）。 · `test/venera_match_sync_test.dart` **21 通过**；`import_guide_test` 13→15 通过。 · 偏差：① 把 staging 私有目录→id 算法公开为 `VeneraImportStaging.workIdForDirectory`（单一来源，避免对账另算一份 sha1；`venera_import_staging.dart` 小改）；② 新增 `rootMissing`（删根只读不删，页面空态），与 `skippedEmpty` 护栏并存以同时满足「不误清」与「删根空态」；③ 回放/对账实现集中在 sync 文件而非 store；④ `to 页` 的 warm-up 由页面 `initState` 调 sync（见 T8.1），管理页 `_initialize` 读暂存根→同步→读库。
- 2026-12-21 · **T7.1** 写回器：新增 `lib/foundation/venera_match_writer.dart`（`VeneraMatchWriter.writeDownload`：白名单「存在覆盖、不存在新增」仅改 `sourceKey/comicId/sourceName/cover/tags/uploader/subTitle/pageCount`，`UPDATE download SET json=? WHERE id=?`，不碰 name / id / title 列 / directory / time / size；空值 / sanitize 后空 tags 保留原值；IO / 锁类失败按 `downloadWriteAttempts=2` 重试）；`writeFavorite` / `writeFavoriteForEntry`：无线索 skipped、存在性按 `(target, type∈等价类型集)` 判、存在后 `updateComicInfo` 返回 false → unchanged、抛异常 / 查不到 → failed / missing（不阻塞 matched）；`veneraMatchMetaFromDetail` / `veneraMatchWritebackForDetail`（EH `comicId=detail.target` 完整链接；其它 `detail.id`） / `veneraDownloadSourceKeyForDetailSource`（内置小写 / JS→旧口径 `custom_<key>`） / `veneraMatchWritebackForReplay`（M1 + EH 用 `matched_target` 取完整链接）。 · `test/venera_match_writer_test.dart` **18 通过**。 · 偏差：`writeDownload` 的「存在性 unknown」在 `recordFailure` 之前不改变 `attempt_count` 语义；`matchedAt` 取 `markMatched` 的 `now`（测试时钟注入 store）。
- 2026-12-21 · **T7.2** 覆盖档执行：新增 `lib/foundation/venera_match_source_key.dart`（`resolveVeneraDetailSourceKey`：内置 6 源小写；`custom_js_<key>` 原样需已装；`custom_<key>` → `custom_js_<key>`（先原串再剥 `_2`）；其它 null；`defaultVeneraMatchSourceEnabled` / `defaultVeneraJsSourceInstalled`）与 `lib/foundation/venera_match_runner.dart`（`VeneraMatchRunner.matchEntry`：覆盖档归一→停用源前置拦截→`fetchOnlineComicDetail(useCache/writeCache true)`→写回两步→`markMatched(via covered)`；失败分类映射 failed/retryable 仅 `failed`/`writeFailed`，invalidTarget/unsupportedSource/unsupportedDetail 直接落表不重试；`_RetryableMatchFailure` → `shouldRetry`；写回失败整条重跑，重试时详情命中 5 分钟缓存）。 · `test/venera_match_source_key_test.dart` **6 通过**；runner 覆盖档组通过。 · 偏差：无；`matchedComicId` 取 `detail.id`、`matchedTarget` 取 `detail.target`、`matchedSourceKey` 取 `detail.sourceKey`。
- 2026-12-21 · **T7.3** 反向搜索：新增 `lib/foundation/venera_match_search.dart`（`veneraSearchCandidateSourceKeys`：假名→`[picacg,jm,ehentai,nhentai]`、无 CJK 且含拉丁→`[ehentai,nhentai,picacg,jm]`、其它→`[jm,picacg,ehentai,nhentai]`；`stripVeneraTitleForSearch`；`veneraSearchTitleScore` 取原题 / strip 后高分；`pickVeneraSearchCandidate` 阈值 0.85、同分取先出现；`veneraSearchSourceUsable` 与 `online_search_logic` 同口径；`veneraSearchFirstPage` 用 `SearchPageData.openSession(SearchQuery)` 第 1 页）；未覆盖档搜索在 runner 内：剥空→noMatch 不搜；无可用源→noSearchableSource；全部源出错→failed（不抛重试、只落表）；有成功但未达阈→noMatch；**按候选源顺序采纳第一个命中源**（一个 hit 即停）。 · `test/venera_match_search_test.dart` **11 通过**；runner 搜索组通过。 · 偏差：搜索阶段整体 `failed` 不经调度器自动重试（该阶段不在 scheduler 任务内）；下次「匹配」/「仅重试失败」会再跑。
- 2026-12-21 · **T7.4** 批量调度：`VeneraMatchRunner.runBatch(scope: allUnmatched | covered | uncovered | retryFailed, onProgress)`：先固定条目快照；覆盖档 + 未覆盖档各自的**触发任务**统一先提交进 `SourceTaskScheduler`（`maxConcurrentSources:3, retryLimit:2`，lane = 归一后的真实详情源 key）再 `Future.wait`（M5）；未覆盖档阶段 1 搜索（每条目全部可用候选源任务先提交后 await）、阶段 2 命中详情+写回统一提交；`cancel()` 置标志 + `cancelPending()`，任务边界抛 `SourceTaskCancelled`，已完成写库保留、未开始保持原档、可续跑；`isRunning` 拦截重复批量和并发单条；`dispose` 于终于；进度 `{completed,total,stage,activeSourceCount,pendingTaskCount}`；`VeneraMatchBatchReport` 摘要「成功 N / 未找到 N / 不支持 N / 失败 N / 取消 N」。 · `test/venera_match_runner_test.dart` **34 通过**（含覆盖档、搜索、批量、手动组）。 · 偏差：未实现「暂停」（按 §14.9-10 推荐只做取消 + 续跑，页面按钮为「停止」）；`retryFailed` 仅匹配 `lastErrorKind` 为 `failed`/`writeFailed` 的待匹配行。
- 2026-12-21 · **T7.5** 手动 / 忽略 / 重新匹配：`manualMatch(sourceKey,target)`（直接传统一详情入口，`via=manual`、`similarity=null`；不支持的 sourceKey → unsupportedSource；失败不改 state、结果就地返回；成功覆盖为 manual）；`ignoreEntry` / `restoreIgnored`；`rematchEntry` = `resetToBaseline` + 以 `useCache:false` 重新执行（失败停 baseline 档 + 错误）；自动批量不处理 matched（含 manual）；基线变化保留 manual 已在 T6.3。 · runner 测试 **34 通过**（含 T7.5 组全部）。 · 偏差：`rematchEntry` 用 `useCache:false` 强制刷新详情（避免 5 分钟 TTL 内重新匹配拿到旧结果；常规匹配 / 批量仍 `useCache:true`）。
- 2026-12-21 · **T8.1** 管理页三档化：重写 `lib/pages/venera_import_management_page.dart`（删除「匹配队列功能开发中」SnackBar 占位；构造可注入 `repository / runner / readStagingRoot / syncStaging / manualSources`；进页读根→warm-up 同步（失败不阻断读库、顶部提示）→读四档计数+当前档列表；三档分段「覆盖 N / 未覆盖 N / 已匹配 N」+ 计数条 + 「已忽略 N 条」入口；列表行：标题目录名、副标题按档（来源+待匹配/失败原因；未匹配到任何源；源名 · id · via · 相似度 · 收藏夹写回状态 / 回放失败）；空态（未配置根 / `rootMissing` / 库空）、空档文案、库读取错误态 + 重试、空快照护栏提示；下拉刷新重跑初始化）。 · `test/venera_match_page_test.dart` 前 7 个用例通过。 · 偏差：① 空快照护栏 / 根缺失的提示由页面顶部 notice 展示并保留已有数据；② 页面刷新用 `sync`（initState 调 `_initialize(fromRefresh: true)` 避免 initState 内 setState 风险）；③ 行副标题对 `ComicSource.find` 容错（测试 / 未注册源显示 raw key）。
- 2026-12-21 · **T8.2** 逐条 / 批量交互：行内「匹配 / 重试」→ `matchEntry`，已匹配行「重新匹配」→ `rematchEntry`，更多菜单「手动指定 / 不需要匹配」；手动指定弹层「来源（按显示名排序 + 搜索过滤，过滤声明式源 ✓）+ 作品 id/链接 + 空输入提示 + 确认指定」；已忽略弹层逐条「重新加入匹配」；底部「匹配全部未匹配（N）」与「仅重试失败（M）」（M>0 才显示）；运行中进度条（`已完成 x / y · 正在搜索… / 正在拉取详情…` + 停止）；完成摘要条（成功 / 未找到 / 不支持 / 失败 / 取消）。 · `test/venera_match_page_test.dart` **14 通过**。 · 偏差：① 批量按「最简版」只做「匹配全部未匹配」+「仅重试失败」，未单做「补全覆盖 N / 搜索未覆盖 N」按钮；② 未做「无可用搜索源」的批量前空跑拦截（无可用源时 runner 逐条落 `noSearchableSource` 并在摘要「未找到 N」+ 行失败原因体现）；③ 「停止」= 取消（§14.9-10 推荐）；④ 未做多选 / 候选列表。
- 2026-12-21 · **T8.3** 引导结果页入口：`import_guide_page.dart` 在 `_stagingBuilt` 的「已下载」面板内加「看看匹配进度」按钮（`import-guide-result-match`）→ push 管理页（可注入 `matchManagementPageBuilder`）；`dataOnly` / 暂存库失败不出现；不改引导步骤与 `VeneraPackageImporter` typedef。 · `test/import_guide_test.dart` **15 通过**（新增 2 条：按钮出现 + 跳转、仅数据不出现）。 · 偏差：无。
- 2026-12-21 · **全量回归**：`dart analyze lib` → **No issues found!**；`flutter test --no-pub` 跑 §14.7.2 既有回归 10 文件 + 新增 8 文件共 18 个测试文件 **448 通过 / 0 失败**（新增：store 21、matcher 9、sync 21、writer 18、source_key 6、search 11、runner 34、page 14；回归：scheduler / title_matcher / download_list / import_service / type_mapping / staging_source / import_guide 15 / online_comic_detail / online_detail_info / local_favorites_update_js 全绿）。 · 未执行 §14.7.3 真机项（真包 + 真下载目录 + 可点击 EH 链接 + 重导回放 + 观感），待用户/真机验收；未改 AI 主线文件、未 commit。
- 2026-12-21 · **T5（补做，见 §14.14）**：引导步骤 3/4（已下载清单 + 复制）+ `VeneraPackageImporter` 两个 bool + `importVenera` 真传参 + 结果页消费 outcome + 手动选择收藏夹（引导结果页 / 匹配页两个入口）。测试：import_guide 15→21、match_page 14→19、download_list 29→32、import_service 23→24；`dart analyze lib` 0；未改 `venera_match_*` / AI 主线 / pubspec；未 commit。
- 2026-12-21 · **T5 验证 should-fix（见 §14.14 末节「验证 should-fix 处理」）**：6 条全处理（sync 状态校验 / 空根拒绝 / 加载禁用 / 清除 + 守卫 / 换夹与清除回滚线索 / 拆文件 + 集成测试）。新增 `lib/foundation/venera_manual_download_list.dart`；`venera_match_sync.dart` 仅加可选 `replaceFavoriteClues`；改两页 + 测试。四文件 import_guide 21 / match_page 26 / download_list 32 / import_service 24 = **103**（原 96）；新增 manual 8 + integration 2；sync 24（+3）；15 文件 **270 通过**；`dart analyze lib` 0、触碰测试文件 analyze 0；未 commit。

### 14.13 审查修订（2026-12-21）

独立审查子代理 `review-venera-match-plan` 对 §14 做了只读审查（抽查 30+ 处、未发现行号错误）。**5 条 must-fix 已全部改入正文**：

| # | 问题 | 处置（正文） |
|---|---|---|
| M1 | 重导回放只回放 `matched_meta_json`，缺 `sourceKey`/`comicId` → staging 重写后 json 被洗回 `venera_import` / 空 | §14.3.5-6：回放输入 = `matched_meta_json` + `matched_source_key` + `matched_comic_id` + `matched_target` |
| M2 | §14.4.5-A「存在才写」与「新增 cover/uploader/pageCount」矛盾（staging json 没有这些键 → 字面永不写） | §14.4.5-A 改为「**白名单语义：存在覆盖、不存在新增**」 |
| M3 | `comicId=detail.id`（EH=gid-token）会弄坏本地详情页「在线详情」入口 | §14.4.5-A：EH 写 `detail.target`（完整链接）；各源用 `comicPageBuilder` 核对；T7.1 加验收 |
| M4 | 对账依据错：staging 逐条 upsert **不删旧行** →「marks 没有就删」删不掉残留、还会建幽灵行 | §14.3.5-4：以当前目录实际存在为准（`download` 表 ∪ 一级目录扫描）；删除条件「目录不存在 **且** download 行不存在」 |
| M5 | 两阶段逐条 `await scheduler.run` → 活跃源恒 1（D12 不同源并发不成立） | §14.4.6：改为「**先提交、后 await**（`Future.wait`）」 |

**Should-fix / nit 的处理**（执行时按此执行）：
- warm-up（14.3.5-2）无 `coverageIndex` → `syncFromStaging` 的 `coverageIndex` 可空：不传 = 不刷新 `favorite_*` 线索、**不清旧值**。
- 填 `favorite_*` 走 `matchVeneraDirectory`（含 `(1)` 回退），别直查 `index[directory_name]`。
- 空标题统一归 `noMatch`（§14.4.1 与 §14.3.3 / §14.4.3 口径对齐）。
- 手动指定来源下拉**过滤声明式源**（`comic_source.dart` 的 `availableSources` 含声明式源；选中必 `unsupportedSource`）。
- `cover=coverUrl` 已下载页不显示（`localCoverPath` 只认 `File.existsSync`）→ 验收写明或接 D10。
- `type.key == favorite_type` 与 `_equivalentTypeList` 同口径。
- `replayFailed` 的「下次 sync」触发时机写明；§11.1 的「粘贴链接自动解析」在 §14.4.4 已降级 → 在 §11.1 加注（P1）。
- 措辞：staging 是「逐条 `INSERT OR REPLACE` / upsert，不删旧行」，不是「整表重建」；`custom_<key>_2` 先试原串再剥；`matched_meta_json.title` 用途、`attempt_count` 续跑是否清零写明；`online_search_logic.dart` 实际在 `lib/pages/online_search/`。
- 已知事实（执行时用）：`availableSources` 含声明式源；`download.id=venera_<sha1前16>`、`entry_id=download.id` 成立；`VeneraFavoriteItem` 有 author/coverPath/tags；`titleSimilarity('','')=1.0`。

### 14.14 T5 引导步骤（已下载清单）+ 手动选择收藏夹（2026-12-21）

> 补 89 §3 / §3.1 一直没落地的 T5（引导步骤 3/4 + 两个 bool 透传 + 结果页消费 outcome），
> 并按用户「引导时如果没找到，可以保留一个手动选择收藏夹的入口吗（我用来测试）」加
> 「手动选择收藏夹」。用户最终说「都要」（引导 T5 + 手动选夹入口）。

**问题**

- §3 原设计的步骤 3（你有没有在 venera 里存过漫画？）与步骤 4（建 `PicaKeep-已下载`
  收藏夹 + 复制）在 `import_guide_page.dart` 的 `_ImportGuideStep` 里**不存在**；
  `VeneraPackageImporter` typedef 只有 `packagePath` 一个参数，`_executeImport` 调
  `importVenera` 不传两个 bool → `decideVeneraDownloadListClaim` 永远落 `skipped`，
  认领链虽已实现但**从未接过线**。
- 结果页不消费 `UserDataTransferResult.veneraDownloadListOutcome`；`VeneraImportOutcome.downloadList`
  （已认领的夹名 + 条目）在 `UserDataTransfer.importVenera` 处被丢掉（§14.11 的 T5 条目）。
- 用户按引导建夹后若名字不对 / 忘加作品，导入结果只落 `missing`；没有「手动从包内
  收藏夹里选一个当已下载清单」的入口（测试用尤其需要）。

**方案**

1. **引导两步（T5）**：`_ImportGuideStep` 增 `veneraHasDownloads`、`veneraDownloadListGuide`，
   插在 `packageFile` 与 `veneraMode` 之间；`_visibleSteps` 仅当「我有下载，继续」才含
   步骤 4。步骤 3 问题「你有没有在 venera 里存过漫画？」→「我有下载，继续」/
   「没有，跳过」；步骤 4 显示建夹步骤（打开 venera → 收藏 → + 新建 → 名字粘贴 →
   已下载页 → 全选 → 加入收藏夹）+ `PicaKeep-已下载` + 「复制」按钮
   （`Clipboard.setData` + SnackBar）。`_blockingReason` / `_canAdvance` 补必填校验。
2. **接线**：`VeneraPackageImporter` typedef 扩为
   `(String packagePath, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads})`；
   `_executeImport` 传 `guideSaidHasDownloadList: _guideSaidHasDownloadList ?? false`
   与 `modeProcessesDownloads: _mode == withDownloadDir`。`UserDataTransferResult` 增
   `veneraDownloadList`（`VeneraDownloadListClaim?`），`importVenera` 原样转出
   `VeneraImportOutcome.downloadList`（补 §14.11 的「把 downloadList 转出」）。
3. **结果页消费 outcome**：结果页渲染「已下载清单」面板：
   - `matched` → 「已认领已下载清单 N 条（收藏夹「<名>」）」；
   - `missing` → 89 §3.1 文案「没找到 PicaKeep-已下载 这个收藏夹，名字对不对？
     还是没把已下载加进去？」+「手动选择收藏夹」按钮；
   - `skipped` / `notApplicable` → 不显示该面板。
4. **手动选择收藏夹（入口 1：引导结果页 missing 提示里）**：弹层列**包内收藏夹**
   （`package.folders`：夹名 + 条数），选定 = 把该夹当「已下载清单」；结果页显示
   「手动选择的已下载清单：<夹名>（N 条）」。
5. **手动选择收藏夹（入口 2：匹配页）**：AppBar 图标按钮（`venera-match-manual-download-list`）；
   候选 = **本地收藏夹**（`LocalFavoriteGroupService.instance.allFolders`：夹名 + count，
   可测试注入 `manualFolderOptions`）；选定后在顶部显示「手动选择的已下载清单：<夹名>（N 条）」
   并让选择**有实际效果**：读该夹条目（`getAllComics`，可注入 `manualFolderEntries`）→
   构造覆盖索引（`buildVeneraManualFolderCoverageIndex`，只填 favorite 线索：夹名 /
   target / type）→ 调 `syncStaging(rootPath, coverageIndex: index)` 把 `favorite_*`
   线索写进匹配行 → 之后这些条目匹配成功时元数据会写回该夹（`VeneraMatchWriter.writeFavorite`）。
   warm-up 同步不传 coverageIndex，不会清掉已写入的线索。
6. **存储（选了什么、存在哪）**：`VeneraManualDownloadListSelection`（`rootPath` /
   `folderName` / `entryCount` / `source=package|local`）序列化存 **SharedPreferences**
   key `venera_import_manual_download_list`（`kVeneraManualDownloadListPrefsKey`），按
   归一化暂存根 `rootPath` 隔离（与匹配库主键同一口径 `normalizeVeneraMatchRoot`）；
   引导页与匹配页共用：引导选包内夹 → 结果页与随后打开的匹配页都能读到；匹配页选本地夹
   覆盖旧值。**影响**：匹配页顶部展示 + 该夹条目作为 favorite 线索刷新（见 5）；
   「已下载清单」仍不改变下载目录扫描与三档基线——它是线索与展示，不是新的档位。
7. **不改**：`venera_match_*`（除自动生成的「手动选夹→刷新线索」用既有
   `syncFromStaging` 的 `coverageIndex` 入口，不改其行为）；`lib/foundation/ai/**`；
   `pubspec.yaml`；不联网。引导页的 `_decodedPackage` 只留在本页 State，不持久化原包。

**验收**

- 引导 venerate 路径：`welcome → packageKind → packageFile → veneraHasDownloads`
  →（「我有下载，继续」）`veneraDownloadListGuide`（见 `PicaKeep-已下载` + 复制按钮）→
  `veneraMode` → …；选「没有，跳过」直接 `veneraMode`、不出现建夹步骤。
- 复制按钮写入剪贴板 `PicaKeep-已下载` 并给 SnackBar。
- `_executeImport` 实传两个 bool（注入 importer 捕获）：
  「有下载 + 连同目录」→ `true/true`；「跳过 + 仅数据」→ `false/false`；「有下载 + 仅数据」→ `true/false`。
- 结果页：`matched` 显示「已认领已下载清单 N 条」；`missing` 显示 89 §3.1 提示 +
  「手动选择收藏夹」入口（包内夹可选）；`skipped` / `notApplicable` 不显示。
- missing → 手动选包内夹 → 结果页显示「手动选择的已下载清单：<夹名>（N 条）」，且
  prefs 记录正确（root 归一 + 夹名 + 条数）。
- 匹配页：AppBar 入口可点；选本地夹（注入或本地收藏夹）→ 显示「手动选择的已下载清单：
  <夹名>（N 条）」→ 调 `syncStaging` 带由该夹条目构造的 coverageIndex（favorite 线索
  含夹名 / target / type）；并发起后重新读库；打开页面时能读回已存的选择（root 不同不显示）。
- 回归：`test/import_guide_test.dart`（原 15 + 新增）、`test/venera_match_page_test.dart`
  （原 14 + 新增）、`test/venera_download_list_test.dart`、`test/venera_import_service_test.dart`
  等全绿；`dart analyze lib` → 0。
- 真机/真包项（未做）：真 venera 包走一遍步骤 3/4 + 复制到 venera 建夹；真本地
  收藏夹走匹配页手动选夹 → 匹配一条 → 看 `favorite_write_state` 与收藏夹字段。

**执行记录（2026-12-21）**

- **改动文件**：`lib/pages/settings/import_guide_page.dart`（步骤 3/4、typedef 两个必填 bool、Outcome 面板、手动选夹方法、`_decodedPackage`）；`lib/pages/venera_import_management_page.dart`（AppBar 入口 + `showVeneraDownloadListFolderPicker` 共用弹层 + 顶部「手动选择的已下载清单」条 + 选夹后 `coverageIndex` 刷新线索 + `manualFolderOptions` / `manualFolderEntries` 注入）；`lib/foundation/venera_download_list.dart`（`VeneraDownloadListFolderOption` / `VeneraManualFolderEntry` / `VeneraManualDownloadListSelection` + encode/tryParse + prefs 存取 + `buildVeneraManualFolderCoverageIndex`）；`lib/foundation/user_data_transfer.dart`（`UserDataTransferResult.veneraDownloadList`，`importVenera` 转出 `VeneraImportOutcome.downloadList`）；测试 `test/import_guide_test.dart` / `test/venera_match_page_test.dart` / `test/venera_download_list_test.dart` / `test/venera_import_service_test.dart`；文档 89 本文 + `docs/架构/00-总览.md` 一行 + `交接待办.md` 第 159 条。
- **实现要点**：步骤 3 未回答时 `_canAdvance` 返回 false（`_blockingReason` 同步加防御性校验）；步骤 4 用 `Clipboard.setData(text: 'PicaKeep-已下载')` + SnackBar「已复制：…」。`_executeImport` 传 `guideSaidHasDownloadList: _guideSaidHasDownloadList ?? false` 与 `modeProcessesDownloads: _mode == VeneraImportMode.withDownloadDir`；`VeneraPackageImporter` 改为 `(String packagePath, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads})`，默认真实实现用私有 `_importVeneraPackage` 转 `UserDataTransfer.importVenera`。结果页审计 `result.veneraDownloadListOutcome`：matched → `已认领已下载清单 N 条（收藏夹「X」）`（夹名来自新转出的 `veneraDownloadList`，缺省退化为不带夹名）；missing → 89 §3.1 文案 + `import-guide-download-list-manual` 按钮；skipped / notApplicable → 该面板整体不渲染。结果页的手动选夹候选来自本页 `_decodedPackage.folders`（name.trim + items.length），选择 → `VeneraManualDownloadListSelection(rootPath: normalizeVeneraMatchRoot(_sourceDir), folderName, entryCount, source: package)` 存 prefs，并立即显示 `手动选择的已下载清单：<夹名>（N 条）`。匹配页候选默认 `LocalFavoriteGroupService.instance.allFolders`（ensureReady 后）；选择 → 存 prefs（source: local）→ 顶部展示 → 读 `getAllComics` 条目 → `buildVeneraManualFolderCoverageIndex`（只填 favorite 三线索，键 `veneraDirectoryName(name)`、`putIfAbsent` 先到先得）→ `syncStaging(rootPath, coverageIndex: index)` → reload；失败只 SnackBar 提示不撤选择。手动选择存储键 `venera_import_manual_download_list`（JSON），按归一化暂存根隔离；`saveVeneraManualDownloadListSelection` 在存储层统一调用 `normalizeVeneraMatchRoot`。
- **测试（实跑）**：`dart analyze lib` → **No issues found!**；`flutter test --no-pub test/import_guide_test.dart` → **21 通过**（原 15 + 新 6：步骤 3→4/复制、没有跳过、bool 传参 true/true 与 true/false、matched 展示、missing 手动选夹 + prefs）；`test/venera_match_page_test.dart` → **19 通过**（原 14 + 新 5：入口选夹→banner + coverageIndex 线索 + prefs、同根读回、异根不显示、空态入口/空候选、线索刷新失败仍保存）；`test/venera_download_list_test.dart` → **32 通过**（原 29 + 新 3：选择编码/容错、save-load 根隔离、coverageIndex 线索）；`test/venera_import_service_test.dart` → **24 通过**（原 23 + 新 V10b：两个 bool 透传 + `UserDataTransferResult.veneraDownloadList` 转出）；另跑回归 10 文件 166 通过（store/sync/runner/search/source_key/writer/import_matcher/staging_source/type_mapping/user_data_transfer_venera）与 4 文件 151 通过（user_data_transfer / platform / comic_source_settings_venera / local_favorite_groups_transfer）。全程未联网、未 build/run、未 `dart format`、未动 `venera_match_*`（`syncFromStaging` 的 `coverageIndex` 入口是既有参数，仅调用它）、未改 `lib/foundation/ai/**` / `online_detail_*` / `pubspec.yaml`；未 commit。
- **同步改写既有测试（因结构变化）**：`test/import_guide_test.dart` 的 10 个 venera 用例在选包后补「没有，跳过」一步（原直接到 veneraMode）；9 处 `importVeneraPackage` 注入闭包补两个 required 命名参数；既有断言未删未改。`test/venera_match_page_test.dart` 的 `sync` 注入闭包补可选 `coverageIndex`、`makePage` 透传新增两个手动选夹注入；现有 14 例断言不变。
- **偏差 / 限制**：① 引导结果页 missing 手动选夹只做「标记为已下载清单 + 展示 + 持久化（供匹配页读）」，**不重跑 sync**：该夹本来就在导入期 `buildVeneraCoverageIndex` 的全量收藏夹线索里，重跑无增量。② 匹配页手动选夹的覆盖索引 `sourceKey` 留空、`comicId` 填 target：`syncFromStaging` 的 `_favoriteClue` 只消费 `favorite_folder/target/type` 三项，`hasFavoriteClue` 也只判这三项；不使用该索引走覆盖档。③ 未做「返回第 3 步重来」与「清除手动选择」：前者用重新进引导代替，后者选另一个夹即覆盖。④ 「玄学夹」真机/真包未验（本地收藏夹实际夹名与包内夹名一致、`getAllComics` 返回条目、写回该夹等只能真机看）。⑤ 引导页 `_blockingReason` 的「请先回答…」分支在 UI 上不可达（步骤 3 的继续按钮已禁用），仅作防御保留、无 UI 测试。

#### 验证 should-fix 处理（2026-12-21）

> 验证子代理 `verify-t5-guide-manual-folder` 对 §14.14 报 **6 条 should-fix（无 must-fix）**。本节逐条回写：怎么改的 / 哪些没改 & 为什么。**本节取代上面「执行记录」③ 的「未做清除手动选择」「选另一个夹即覆盖」两条旧限制**，并收回「不改 `venera_match_*`」的旧表述（只对 `venera_match_sync.dart` 加了 1 个可选参数，见 5）。

| # | should-fix | 处置 |
|---|---|---|
| 1 | `_applyManualSelectionClues` 不检查 sync 返回的 status | **已修**：读 `VeneraMatchSyncResult`，只有 `synced` 才提示「匹配线索已刷新」；`noRoot` / `rootMissing` / `skippedEmpty` 统一提示「已保存手动选择，但未生效：<原因>」（`_syncStatusReason` 给人话原因）；抛异常仍是「刷新匹配线索失败：…」。测试：match_page「skippedEmpty…」「rootMissing…」2 条，断言出现「未生效」且不出现「线索已刷新」。 |
| 2 | 空态没有 root 时选夹会存 `rootPath=''` | **已修**：管理页入口先过 `_manualUnavailableReason()`——没有暂存根 / `rootMissing` 时直接 SnackBar 拒绝，**不弹层、不读候选、不写 prefs**；选夹确认后再校验一次加载态与根；`saveVeneraManualDownloadListSelection` 存储层对空根抛 `ArgumentError`（不再落盘）；引导页选夹同样空根拒绝并提示。原「空态入口仍可点选夹」测试改为「拒绝选夹 + 提示」；「有根但无候选」弹层空态另立 1 条；manual 单测「save 拒绝空根」1 条。 |
| 3 | `_loading` 期间 AppBar 仍可点（先存空 root 再被 `_initialize` 覆盖） | **已修**：AppBar 入口与顶部条「更换」「清除」都按 `(_loading \|\| _running \|\| _manualBusy)` 禁用；新增 `_manualBusy` 覆盖「选夹 → 保存 → 刷新线索」整段并防重入；选夹确认后若 `_loading` 或根已变 → 提示并放弃。测试：match_page「加载中：AppBar 入口禁用；加载完成后恢复可点」。 |
| 4 | 缺「清除选择」；「返回第 3 步重来」；引导页选夹是否影响线索 | **已修（清除）**：① 管理页顶部条加「清除」（`venera-match-manual-download-list-clear`，`_clearManualDownloadListSelection`）：删 prefs → 有线索备份则按备份回滚（见 5）→ 无备份（引导页选的包内夹，从没动过线索）只删选择、不动匹配库；回滚同步非 `synced` / 抛异常 → 提示「线索未能恢复 / 恢复失败」并保留备份；`removed=false`（选择已被别处改掉）只刷新展示不删。② 引导结果页已选清单行加「清除」（`import-guide-download-list-manual-clear`，仅 `source=package`）；`clearVeneraManualDownloadListSelection({rootPath, folderName, source})` 只在根 / 夹名 / 来源都对上时才删——对不上时按 prefs 刷新展示，避免引导页旧展示把匹配页刚改的选择删掉；`source=local` 在引导页只展示「这个选择是在匹配页设置的；要更换或清除，请回匹配页操作」；从匹配页返回引导结果页时 `_openMatchProgress` 重新按 prefs 刷新展示。<br>**未做：「返回第 3 步重来」→ 留 P2**：引导步骤状态集中在 `_ImportGuidePageState`（类型 / 包 / 下载根 / 目标目录 / 步骤 3 回答 / 解码包 / 执行阶段 / 结果），此时导入已写库；重置需回退到选包并清理结果相关状态，成本不小；用户重新进入引导即可重来（已有路径），本轮不做。<br>**核实（不改行为）：成立**——`buildVeneraCoverageIndex(package)` 在导入期就遍历 `package.folders` **全部**收藏夹，所有能映射的收藏条目都已带 favorite 三线索写入覆盖索引；引导结果页选包内夹只是把「当作已下载清单」的标记存下来展示，不调 sync、不改线索；匹配页读回后展示同一选择。 |
| 5 | 「选另一个夹即覆盖」对新夹未包含的旧线索行不成立（旧 `favorite_*` 残留） | **已修**：`venera_match_sync.dart` 的 `syncFromStaging` 新增可选 `replaceFavoriteClues`（默认 false → warm-up / 旧调用「未命中保留旧值」语义完全不变）：为 true 时在同一事务里先清本根 `favorite_folder/target/type` 与 `favorite_write_state`，再按 `coverageIndex` 回填；不清 baseline / 档位 / 匹配结果 / 错误。管理页把手动选择做成「叠加层」：首次生效前把当前带线索的行拍成 `VeneraManualClueSnapshot`（prefs `venera_import_manual_download_list_baseline`，只记完整线索行）；选夹/换夹的覆盖索引 = `mergeVeneraManualCoverageIndex(manualIndex: 新夹, baseline: 快照)`（**新夹优先**；其余目录回滚基线；新夹能经 `(1)` 后缀回退命中的行不再恢复基线）；清除 = `buildVeneraManualClueSnapshotCoverageIndex(快照)` + `replace` 回滚，成功后才删快照。`VeneraMatchPageSync` / `_defaultSyncStaging` 透传 `replaceFavoriteClues`。测试：sync +3（清旧线索+写回状态、空索引只清线索、默认 false 保留旧值）、manual 单测（快照往返 / 索引合成 / `(1)` 回退优先级）、match_page 首测断言「新夹优先 + 基线回填」、integration 2 条真实状态机。<br>**已知边界**：快照以**首次**选夹生效时为准（换夹复用）；生效期间若重新导入新增了行，清除时按快照 replace 会把这些新行的线索清掉（注意：快照「**有即复用、不重拍**」，并非「重新选夹就重新拍快照」；重导换了 marks 基线后清除时按指纹跳过回滚，见下方「第四轮」）。 |
| 6 | 测试缺口 / 耦合 | **已修**：① 拆文件 `lib/foundation/venera_manual_download_list.dart`：手动选择的模型 / prefs 存取 / 线索快照 / 覆盖索引合成全部搬去；`venera_download_list.dart` 回归纯认领语义（去掉 prefs / matcher / store 依赖）。② 测试：新增 `test/venera_manual_download_list_test.dart`（8 条：清除守卫、拒绝空根、快照往返与按根隔离、索引合成）；新增 `test/venera_manual_download_list_integration_test.dart`（2 条：真实 store + syncer + writer + runner 跑「选夹→线索→runner 匹配写回新夹→换夹清旧线索并回滚→清除回滚基线」，以及「清除后再选重新拍基线、换夹/清除同样成立」）；match_page +7（加载禁用、skippedEmpty、rootMissing、无备份清除、rootMissing 拒绝、清除回滚 rootMissing 保留备份，另原空态用例拆 2 条）；import_guide missing 用例扩展（清除正常 / 匹配页改过不误删只刷新 / 返回后刷新）；sync +3。`dart analyze lib` 0、触碰的 6 个测试文件 analyze 0；15 个 venera 相关 + `import_guide_test` 文件 **270 通过**（四文件 import_guide 21 / match_page 26 / download_list 32 / import_service 24 = **103**；sync 24；manual 8；integration 2）。 |

**改动文件**：`lib/foundation/venera_manual_download_list.dart`（新）；`lib/foundation/venera_download_list.dart`（移除手动选择段、去耦合）；`lib/foundation/venera_match_sync.dart`（仅 `replaceFavoriteClues` 可选参数 + 事务内清线索，+21 行）；`lib/pages/venera_import_management_page.dart`；`lib/pages/settings/import_guide_page.dart`；测试 `test/venera_match_page_test.dart` / `test/import_guide_test.dart` / `test/venera_match_sync_test.dart` / `test/venera_download_list_test.dart` / `test/venera_manual_download_list_test.dart`（新）/ `test/venera_manual_download_list_integration_test.dart`（新）；文档 89 本节 + `docs/架构/00-总览.md` T5 一句 + `交接待办.md` 159。
**未改**：`user_data_transfer.dart`、`venera_match_store.dart` / `venera_match_writer.dart` / `venera_match_runner.dart` / `venera_match_search.dart` / `venera_match_source_key.dart`、`lib/foundation/ai/**`、`online_detail_*`、`pubspec.yaml`。
**仍留**：真机/真包项（见 `交接待办.md` 159）未验；「返回第 3 步重来」P2；集成测试是纯 `test()` 的真实 store/syncer/writer/runner 状态机（不是点 UI），页面点选→参数传递由 match_page widget 测试的假 sync 断言覆盖（两段合起来覆盖「选夹 → 真实 sync → 匹配写回」）；真机「玄学夹」写回仍未验。

#### 验证复审（2026-12-21，第二轮）：新发现边界 must-fix 已修

`verify-t5-should-fix` 复核上一轮 6 条修复：`dart analyze lib` 0、7 文件 137 通过、补跑 15 文件 270 通过；6 条均有实质修复；**新发现 1 条边界 must-fix（已修）** + 若干 should-fix（未修，记此）。

| 级别 | 问题 | 处置 |
|---|---|---|
| **must（边界）** | `replaceFavoriteClues` 的 UPDATE 清全根线索，回填却只遍历 `marks`；marks 外但目录仍在的对账保留行被清空线索/写回状态，首次选夹即丢、清除时快照回填不到 | **已修**：`venera_match_sync.dart` 在 staleIds 对账保留行后补「按本轮 coverageIndex 回填线索」（`favorite_folder/target/type`；写回状态保持 replace 的 NULL）。新测「replaceFavoriteClues：marks 外的保留行（对账保留）也按新索引回填线索，不被清空」；`venera_match_sync_test` 24→**25** 全过 |
| should | 下拉刷新（`fromRefresh:true`）不置 `_loading` → 入口仍可点、确认后只查 `_loading`，刷新结束 setState 可能用旧选择覆盖 | 未修 |
| should | 应用线索期间可并发行内/批量匹配（`_manualBusy` 未禁它们） | 未修 |
| should | local 选择态下引导页仍显示「手动选择收藏夹」：改选 package 覆盖选择却不动线索 → 引导页「清除」只删 prefs、不删快照/不回滚 → 线索残留、快照孤儿 | 未修 |
| should | 选择与线索快照只有一条全局 prefs（「按根隔离」对快照不成立）：B 根选夹会覆盖 A 根快照致无法回滚 | 未修 |
| low | 回滚走 `matchVeneraDirectory` 的 `(1)` 回退可能给基线无线索的「X (1)」误恢复「X」线索；重导后旧快照可能恢复旧线索；「重新选夹重新拍快照」文档措辞（实际有快照即复用） | 未修 |

**第二轮实测**：`dart analyze lib` 0；`venera_match_sync_test.dart` 25 通过（新增用例）；其余 7 文件 137 不变。
**本轮改动**：`lib/foundation/venera_match_sync.dart`（+22 行，stale 保留行回填）、`test/venera_match_sync_test.dart`（+37 行，新用例）。

#### 第三轮：剩余 should-fix + 选夹命中数（2026-12-21）

> 范围：第二轮复审记下的 3 条未修 should-fix（下拉刷新竞态 / 并发匹配 / local 选择态引导页）+ 用户顺带需求「手动选了收藏夹后，收藏夹条数（N）与实际命中下载条目数（M）的匹配数」。**问题 / 方案 / 验收** 见下表；本轮未动 `venera_match_sync.dart` / `venera_match_store.dart` / `pubspec.yaml` / AI 主线。

> 本节取代 §14.14 先前关于「顶部条只显示（N 条）」「引导页 local 选择态仍可再选包内夹」「`_loading` 之外无刷新锁」的描述；命中数只在匹配页顶部条显示，引导页 `import-guide-download-list-manual-selected` 文案保持「（N 条）」。

| 项 | 问题 | 方案（改法） | 验收（实测） |
|---|---|---|---|
| ① 下拉刷新竞态 | `_initialize(fromRefresh: true)` 不置 `_loading`；刷新 `await sync` 的几秒里 AppBar 选夹入口 / 顶部条 / 行内 / 批量仍可点；刷新结束时用刷新前读到的 `_manualSelection` 等旧值覆盖进行中的操作 | 新增 `_refreshing`（**不置 `_loading`**：整页 chrome / 列表保持可见）；统一 `_actionsLocked = _loading \|\| _refreshing \|\| _running \|\| _manualBusy`。`onRefresh` 走 `_onPullToRefresh()`：`_actionsLocked` 时直接忽略本次下拉（不并发同步），否则置 `_refreshing=true` 再 `_initialize(skipLoading: true)`；`_initialize` 参数改 `skipLoading`，`finally`（含异常）复位 `_refreshing`。prefs 选择改到 counts / entries / all **之后**读（紧邻 setState）；另加 `_manualSelectionRevision`：读取前记版本、回填前比对，期间本页已更新选择则不回填旧值；本页改选择统一走 `_updateManualSelection()`（版本 +1，命中数置「未算」） | 新测「下拉刷新进行中：整页 chrome 保留、入口 / 顶部条 / 行内 / 批量禁用；完成按最新 prefs 回填」：挂起刷新后 `venera-match-run-all` 仍在但 onPressed null，AppBar 入口 / 顶部条「更换」「清除」/ 行内「匹配」均 null；刷新期间把 prefs 改成新夹 → 完成后 banner 显示新夹（读刷新后的最新值）、入口与按钮恢复可点 |
| ② 应用线索期间并发匹配 | `_manualBusy` 只禁入口；行内「匹配 / 重试」「重新匹配」、更多菜单、底部「匹配全部未匹配 / 仅重试失败」仍可按，与选夹的线索同步并发 | `_actionsLocked` 统一上锁：行内按钮 `onPressed`、`PopupMenuButton.enabled`、批量两按钮、已忽略入口、切档 `onChanged` 都看它；方法开头再守（`_matchSingle` / `_rematch` / `_manualMatch` / `_ignore` / `_runBatch` / `_showIgnoredSheet` / `_switchFilter`）。`_chooseManualDownloadListFolder` 确认选择后的复核仍用 `_loading \|\| _refreshing \|\| _running`（自身 `_manualBusy` 不算拒绝原因） | 新测「选夹 / 应用线索进行中（_manualBusy）：行内匹配/重试与批量按钮禁用、下拉刷新被忽略」：弹层打开与线索同步挂起两阶段，行内「匹配」/「匹配全部」/「仅重试失败」onPressed 均为 null、AppBar 入口 null；挂起期间直接调 `RefreshIndicator.onRefresh()` 不触发新 sync；完成后恢复可点 |
| ③ local 选择态引导页 | 匹配页选本地夹（`source=local`）后回到引导结果页 missing，仍显示「手动选择收藏夹」；再选包内夹只覆盖 prefs、不动匹配页线索与快照，引导页「清除」只删 prefs → 线索残留、快照成孤儿 | 引导结果页 `manual != null && manual.source != package`（local 选择态）时**隐藏**「手动选择收藏夹」按钮（`import-guide-download-list-manual`），保留已选清单展示 + 「这个选择是在匹配页设置的；要更换或清除，请回匹配页操作。」（`...-manual-elsewhere`）；`_chooseManualDownloadListFolder()` 兜底拒绝非 package 来源改选；`_clearManualDownloadListSelection()` 只处理 package 来源（防御，UI 已无入口） | 新测「local 选择态（匹配页设的本地夹）：结果页隐藏『手动选择收藏夹』，只展示并指路回匹配页」：进入匹配页写 local prefs 并返回 → `import-guide-download-list-manual` / `manual-clear` 均 findsNothing，`manual-selected`（仍是 `（5 条）` 文案）/ `manual-elsewhere` / missing 提示仍在，prefs 仍是该 local 选择；既有「匹配页改过选择不误删」用例仍过 |
| ④ 选夹命中数（新增） | 顶部条只显示选中夹条目数 N（选项 `entryCount`），看不出这些条目中有多少真的对应到下载条目；用户问「选了个收藏夹但实际结果并不全时能否看出匹配数」 | 命中口径：**匹配表行**带完整 `favorite_*` 线索（`hasFavoriteClue`）且 `favorite_folder.trim() == 选夹名.trim()` 的行数（全部档位，含 matched / ignored；不按档筛）。新增纯函数 `countVeneraManualFavoriteHits({folderName, entries})`（`venera_manual_download_list.dart`，不读 prefs / 不碰库）；管理页新增 `int? _manualHitCount`，在 `_initialize`（读全量行后）与每次 `_reload` 现算；`_updateManualSelection` 先置 null，`_applyManualSelectionClues` 无论成功 / 未生效 / 中途失败都 `finally { await _reload(); }`，清除的 `!removed` 分支也 `_reload()`。banner 文案：`手动选择的已下载清单：<夹名>（收藏夹 N 条 · 命中 M 条）`；M 未算出时显示 `命中统计中…`。**不改 model / prefs JSON**（不存 `matchedCount`），旧数据读回自动现算，不会过期 | 单测 `venera_manual_download_list_test` +1（全命中 / 部分命中 / 零命中 / trim / 缺 target 或 type 不计 / 别的夹不计）；`venera_match_page_test` +2：部分命中（收藏夹 3 条 = 下载一/二/三，只有下载一/二有对应下载目录 → 文案 `（收藏夹 3 条 · 命中 2 条）`，fake sync 真按 `coverageIndex` 写线索，未命中的「其他下载」无线索）、全命中 2/2 后换到零命中夹 → `（收藏夹 3 条 · 命中 0 条）` 且旧夹线索已清（不残留上一夹命中）；既有 banner 断言更新为新文案（假 sync 不写线索的用例命中 0） |

**命中数语义与边界（已定）**：
- 按「下载条目行」计数，不是按收藏夹条目反查：一个夹内条目若同时对应 `X` 与 `X (1)` 两个下载目录，两行都带该夹线索 → M 可大于 N；因此**不**展示 `N-M`「未命中条数」（避免负数 / 重名折叠误导）。未命中下载目录的夹内条目自然不计入 M。
- 带同夹名线索的导入期自动线索行（基线 / `旧收藏` 等）同样计入：它们表示该下载条目确属这个夹；手动换夹后旧夹线索按快照回滚，选中夹的 M 仍只数 `favorite_folder == 当前夹名` 的行。
- 引导结果页的 `import-guide-download-list-manual-selected` 仍只显示 `（N 条）`（引导页不读匹配库）；命中数只在匹配页顶部条展示。banner 里的 N 仍是选项 `entryCount`（选夹时读到），M 是匹配表现算行数，两者来源不同，可能随重导 / 后续同步变化。

**改动文件**：`lib/foundation/venera_manual_download_list.dart`（+`countVeneraManualFavoriteHits`）、`lib/pages/venera_import_management_page.dart`（`_refreshing` / `_manualHitCount` / `_manualSelectionRevision` / `_actionsLocked` / `_onPullToRefresh` / `_updateManualSelection` / `_applyManualSelectionClues` 收尾 `_reload` / banner 文案 / 各按钮与守卫）、`lib/pages/settings/import_guide_page.dart`（local 选择态隐藏选手动选夹入口 + 方法兜底）、`test/venera_manual_download_list_test.dart`、`test/venera_match_page_test.dart`、`test/import_guide_test.dart`。

**第三轮实测**：`dart analyze lib test/venera_match_page_test.dart test/import_guide_test.dart test/venera_manual_download_list_test.dart` → **No issues found!**；`venera_manual_download_list_test` **9 通过**（原 8 + 命中数 1）；`venera_match_page_test` **30 通过**（原 26 + 4：部分命中 / 全命中→零命中 / 刷新竞态 / `_manualBusy` 并发）；`import_guide_test` **22 通过**（原 21 + local 选择态 1）；`venera_manual_download_list_integration_test` 2、`venera_match_sync_test` 25、`venera_download_list_test` 32 均通过（本轮回归 6 文件合计 **120 通过**）。全程未联网、未 build/run/pub get/format、未 commit。

**仍留**：① 真机「玄学夹」写回、真实包内夹名、复制按钮 / 窄屏观感等（见 `交接待办.md` 159）；② 引导页选包内夹后回匹配页的命中数依赖导入期覆盖索引写入的线索，真包数据待真机核对；③ 本轮未做「未命中夹内条目 / 未在收藏夹中的下载条目」明细列表（仅计数）；④ 第二轮余下的 2 条 should-fix / low（多根共用一份快照 / 回滚 `(1)` 回退误恢复、重导后旧快照措辞）仍未修。

#### 第四轮：3 条 low 收尾（2026-12-22）

> 收掉第二轮复审记下、第三轮后仍留的 3 条 low（⑤-1 / ⑤-2 / ⑤-3）。本轮只动 `venera_match_sync.dart` / `venera_manual_download_list.dart` / `venera_import_management_page.dart` + 相关测试 + 本文档；未联网、未 build/run/pub get/format、未 commit。

| 项 | 问题 | 方案（改法） | 验收（实测） |
|---|---|---|---|
| **⑤-1** 回滚 `(1)` 后缀误填 | 清除回滚走 `matchVeneraDirectory` 的 `(1)` 回退：目录里同时有「X」「X (1)」、快照只记「X」时，回滚会把「X」的线索误填给本来无线索的「X (1)」 | `VeneraMatchSyncer.syncFromStaging` 新增可选 `bool exactFavoriteClues = false`（默认 false 保持旧语义）→ 透传 `_syncInTransaction` → `_favoriteClue(exact:)`：exact 时只 `coverageIndex[directoryName]` **精确查**（不走 `matchVeneraDirectory` 后缀回退）。**清除回滚**（`_clearManualDownloadListSelection` 的 `sync`）传 `exactFavoriteClues: true`；**换夹/选夹**（`_applyManualSelectionClues` 的 merged index）仍走回退（默认 false），保证手动夹标题「X」能命中目录「X (1)」。连带 `typedef VeneraMatchPageSync` / `_defaultSyncStaging` / 测试 `makePage` 类型与默认 lambda 同步加该命名参数 | sync 单测 +2：「exact=true 只精确命中，X 线索不误填 X (1)」「exact=false（换夹）X 仍命中 X (1)」；page 测「清除…换夹仍走 (1) 回退、清除回滚走精确命中」断言选夹传 false / 清除传 true |
| **⑤-2** 重导后旧快照 | `VeneraManualClueSnapshot` 全局单条；`_applyManualSelectionClues` 只在 `baseline == null` 时拍快照（有即复用）。选夹后重导 / staging 重建换了 marks 基线 → 清除时按旧快照回滚 → 恢复过期线索 | `VeneraManualClueSnapshot` 新增可选 `String? marksFingerprint`（`encode` 仅非空写入；`tryParse` 缺省 → null，兼容旧数据）。拍快照处用 `loadVeneraMarks()` + `veneraMarksFingerprint()` 算好存入（页面新增可选注入 `loadMarks`，生产默认 `loadVeneraMarks`；读取异常 → null）。清除回滚前 `_isClueSnapshotStale`：现算指纹与快照记录都非空且不同 → **跳过回滚**，仍删选择 + 删快照并提示「导入基线已变化，旧线索不再回滚」；任一为 null（旧数据 / 读不到）→ 按现行行为回滚 | manual 单测 +1（marksFingerprint 往返 / 未传 / 旧 JSON 缺字段 → null）；page 测 +2：「选夹后改 marks（重导）→ 跳过回滚 + 提示 + 删快照」「marks 未变 → 照旧回滚」 |
| **⑤-3** 文档措辞 | §14.14 写「重新选夹重新拍快照」不实：实际 `if (baseline == null)` 才拍、有快照就复用 | 改 §14.14 T5 should-fix 表第 5 行「已知边界」为「快照**有即复用、不重拍**；重导换基线后清除按指纹跳过回滚」，并新增本节记录三条处理 | 文档一致性已核对 |

**改动文件**：`lib/foundation/venera_match_sync.dart`（`syncFromStaging`/`_syncInTransaction`/`_favoriteClue` 加 `exactFavoriteClues`）、`lib/foundation/venera_manual_download_list.dart`（`VeneraManualClueSnapshot` +`marksFingerprint`）、`lib/pages/venera_import_management_page.dart`（`typedef` / `_defaultSyncStaging` / 新增 `loadMarks` 注入 / `_safeMarksFingerprint` / `_isClueSnapshotStale` / 拍快照存指纹 / 清除传 `exactFavoriteClues: true` 且判过期）、`test/venera_match_sync_test.dart`、`test/venera_match_page_test.dart`、`test/venera_manual_download_list_test.dart`、`test/venera_manual_download_list_integration_test.dart`（`runSync` 加参、清除传 exact=true）。

**第四轮实测**：`dart analyze lib` → **No issues found!**；`dart analyze lib test` 相关文件无 error/warning（其余警告全在本轮未触碰的其他测试文件）。回归：`venera_manual_download_list_test` + `venera_match_sync_test` **37 通过**；`venera_match_page_test` **32 通过**；`venera_manual_download_list_integration_test` + `import_guide_test` + `venera_download_list_test` **56 通过**；本轮合计 **125 通过**（上一轮 6 文件 120 + 新增 5）。

**仍留**：多根共用一份快照 / 真机「玄学夹」写回 / 真包命中数核对等仍见上文与 `交接待办.md` 159；本轮无新增遗留。

### 14.15 JsSources.onIndexChanged 从未接线：导入装完 JS 源不重启不生效（2026-12-22）

> 真机日志实证的一条「静默失效」：venera 导入把 ~30 个 JS 源装上后，匹配全部提示
> 「来源未启用或不可用，需手动指定」；只要重启一次就正常。根因不在匹配链路，而在
> 「装完源没有通知来源注册表」这根线从没接上。本节记录根因、修法、幂等核查与测试。

**问题（根因）**

- `lib/comic_source/js_source/sources.dart` 的 `JsSources.onIndexChanged` 是个
  `static void Function()?`，注释写明「由 `ComicSource` 在装载 JS 源时把
  `refreshJsSourceRegistrations` 挂过来，导入装上的源就能立刻出现在来源列表里，
  不用等用户重启应用」。但**全仓 grep `onIndexChanged\s*=` → 0 处赋值**，回调
  永远是 `null`。
- `JsSources.install()`（末尾 `onIndexChanged?.call()`）和 `JsSources.remove()`
  都在索引提交后调这个回调，于是**空转**；`ComicSource._loadCustomSources()`
  在 `await JsSources.load(...)` 之后虽然直接调了 `refreshJsSourceRegistrations()`，
  却没把回调挂上。
- 真机日志（第一次启动）：启动「已装载 0 个源」→ 14:13:05 导入装上 ~30 个 JS 源
  → 之后匹配全挂：`venera_match_runner.dart` 的 `_sourceEnabled`
  （`defaultVeneraMatchSourceEnabled` → `ComicSource.find(detailSourceKey)`）返回
  null → `unsupportedSource`「来源未启用或不可用，需手动指定」。第二次启动
  （「已装载 30 个源」）就正常——差别只在重启时会走 `_loadCustomSources` 并刷新一次。

**方案**

1. 新增 `ComicSource.bindJsSourceIndexCallback()`：把
   `JsSources.onIndexChanged` 指向 `ComicSource.refreshJsSourceRegistrations`。
   放在 `refreshJsSourceRegistrations` 上方，带完整注释说明「为什么要这根接线 +
   幂等与生命周期」。
2. `_loadCustomSources()` 里，在 `JsSources.load(...)` 的 `try/catch` **之后**、
   `refreshJsSourceRegistrations()` **之前**调用它。放 try/catch 之后是为了
   「装载失败也照样挂好回调」——老用户照常启动，后续导入仍能即时生效。
3. **静态生命周期**：只是给一个 `static` 函数指针赋同一个静态方法，重复赋值无副作用，
   `ComicSource.init()` 被多次调用也安全；回调同步执行且只读内存索引，不建引擎。
4. **测试隔离**：`JsSources.resetStoreForTesting()`（`@visibleForTesting`，供用例间
   复位）里补 `onIndexChanged = null;`——它也是进程级 static 状态，用例之间不清会
   让上一个用例挂上的 `refreshJsSourceRegistrations` 在本用例的 install/remove 里被
   误触发，污染对来源注册表的断言。
5. **重复调用核查（结论：幂等，保持各调用点现状，最小改动）**：
   `refreshJsSourceRegistrations()` 对已注册 key 直接 `continue`（不重建、不重复 add），
   末尾 `removeWhere` 只摘不在索引里的 `custom_js_*`，`applyCustomSourceOrderToRegistrations`
   只原地重排、不增删。因此挂上回调后：
   - 装源：`install` → 索引提交 → 回调刷新一次 → 调用点（`source_actions.dart`
     603/730/877/924、`js_sources_page.dart` 126/177、`source_repository_page.dart` 142）
     再手动刷新一次 = 第二次全部 `continue`，结果与一次相同，无重复条目、无闪烁、
     不丢选择态、不重建 `FavoriteData`（同名 key 已存在，根本不会走到重建）。
   - 卸源：`remove` → 回调摘空壳一次 → 调用点再刷新一次，`removeWhere` 无变化。
   故保留现有手动 `refreshJsSourceRegistrations()` 调用点，只补上这根从未存在的线。

**验收**

- `test/js_source_hot_register_test.dart`（新增，5 条全过）：
  1. `bindJsSourceIndexCallback()` 把 `JsSources.onIndexChanged` 接到
     `ComicSource.refreshJsSourceRegistrations`（接线前为 null）；
  2. 重复接线幂等、不抛错、仍指向同一函数；
  3. 「install 末尾等价两步」（提交索引 + 触发回调）后 `ComicSource.find('custom_js_newjs')`
     可见、出现在 `ComicSource.sources`、名字正确；
  4. 已有源不受影响，回调只补新源（重复 refresh 不产生重复条目）；
  5. 「remove 末尾等价两步」后 `ComicSource.find` 找不到该源（摘掉空壳）。
  - 说明：不真跑 `JsSources.install`（它要建真实 QuickJS 引擎，`flutter_qjs` 原生库
    在单测环境不可用）；install 对上层**可见的效果**只有「提交索引(`_commitIndex`) +
    调 `onIndexChanged`」两步，测试精确复刻这两步，`install` 里那行 `onIndexChanged?.call()`
    由源码锁住。
- `dart analyze lib` → **No issues found!**（本轮改动文件与新增测试同样 0 issue）。
- 相关回归（13 文件）**246 通过**：`js_runtime_outcome` / `js_wnacg_account` /
  `js_source_login_entry` / `js_source_batch_candidates` / `js_source_favorites` /
  `online_search_option_list_pipeline` / `source_settings_wiring` /
  `comic_source_type_registry_index` / `comic_source_switch_integration` /
  `comic_source_persistence` / `accounts_page_source_groups` /
  `favorite_open_candidate_chain` / `history_open_candidate_chain`。

**改动文件**：`lib/comic_source/comic_source.dart`（新增 `bindJsSourceIndexCallback()` + 在 `_loadCustomSources()` 装载后调用）；`lib/comic_source/js_source/sources.dart`（`resetStoreForTesting()` 清 `onIndexChanged`）；`test/js_source_hot_register_test.dart`（新）；本文档 89 §14.15。

**仍留**：真机复验「venera 导入装上 JS 源后，不重启即可在来源列表出现、匹配可用」需在真机跑一遍（见 `交接待办.md` 新增条目）。本次未联网、未 build/run/pub get/format、未改 `pubspec.yaml`、未动 `lib/foundation/ai/**` / `online_detail_*` / `venera_match_*`；未 commit。

### 14.16 手动指定改独立页 + 匹配前预检（2026-12-22，第五轮）

**问题（真机反馈）**

- 用户：「第二次这个手动指定应该更人性化一点，比如先选来源然后直接以作品名字搜，至于作品 id 或是链接那是第二选择。」
- 用户：「没有预先提示网络、登录等问题。」
- 用户确认的交互：手动指定「选源的别列表，直接复用在线搜索的那个选源的样式，也别底部弹窗了，直接单开一个页面」；搜索范围**只搜选中的来源**；点匹配前**先预检并弹提示**；其 NH 情况为「登录了 JS 的源，内置 NH 没登录/没过盾」。
- 现状：`_ManualMatchSheet` 是底部弹窗（普通 `ListTile` 来源列表 + 「搜索来源」输入框 + 唯一「作品 id 或链接」输入框），没有按名称搜索；`_runBatch` 直接开跑，对源未启用 / 内置 NH 未登录或没过盾 / 最近被 CF 403 或 429 拦过没有任何前置提示——批量会直接撞 Cloudflare 人机验证页或 HTTP 429。

**方案 A：手动指定改独立页面**（新 `lib/pages/venera_match_manual_specify_page.dart`）

1. `VeneraMatchManualSpecifyPage`：管理页 `_manualMatch` 改走 `showVeneraManualMatchPage`（`AppPageRoute` push，非底部弹层）；页面返回 `VeneraManualMatchSelection(sourceKey, target)`，管理页拿到后仍走 `_runner.manualMatch(...)`（via=manual，既有详情 + 写回路径不变）。删除 `_ManualMatchInput` 与 `_ManualMatchSheet`。
2. 选源复用在线搜索页 `_SearchConfigContent` 的 `OptionChip`（`lib/components/option_chip.dart`）：`Wrap` + 每源一颗 `OptionChip`（key `venera-manual-source-<key>`），候选仍来自 `_resolveManualSources()`（已启用、过滤声明式源、按显示名排序）；不再用 `ListTile` 列表 / 来源搜索框。
3. 选完来源 → 自动把条目名 `entry.directoryName` 预填进「作品名或关键词」输入框（可改）→ 自动只搜这个来源；搜索走与在线搜索同一套入口：`OnlineSearchLogic.initialQuery` → `OnlineSearchLogic.prepare` → `SearchPageData.openSession(query)(1)`（只取第 1 页、只搜选中的源）。结果列表显示封面（`cover`；无图/加载失败有占位）、标题、作者（`BaseComic.subTitle`）；点一条即 `Navigator.pop` 回传 `BaseComic.id`。
4. 「按 id 或链接」保留为页内第二个模式（`OptionChip` 切换，默认是「按名称搜索」）：输入框 `venera-manual-target` +「确认指定」`venera-manual-confirm`，走原校验（请选择来源 / 请输入作品 id 或链接）。
5. 可读提示：未选源点搜索 →「请先选择来源」；空关键词 →「请输入要搜索的作品名」；空结果 →「没有找到相关作品，换个关键词再试」；加载中 → 转圈 +「正在搜索…」；搜索失败 → 错误文案；未登录源 →「该来源需要登录后才能搜索，请先到「在线搜索 → 账号」登录，或改用「按 id 或链接」」；`searchPageData == null` →「该来源不支持关键词搜索，请改用「按 id 或链接」」；空来源列表 →「没有可用的来源，请先到「设置 → 漫画源」启用来源」；单源时自动选中并自动按条目名搜索一次。
6. 测试注入：管理页新增 `manualSearchFetcher`（传给页面），默认 null → 走真实搜索入口。

**方案 B：匹配前预检**（新 `lib/foundation/venera_match_precheck.dart`，纯函数、探针可注入）

1. `selectVeneraMatchPrecheckEntries(all, scope)`：与 runner `_selectTargets` 同口径筛出本次要处理的条目（`allUnmatched` = covered + uncovered；`retryFailed` = failed/writeFailed）。
2. `runVeneraMatchPrecheck(entries, probe)` 按「当时的真实数据」判 5 类：
   - `sourceUnavailable`：covered 条目的 `baselineSourceKey` 经 `resolveVeneraDetailSourceKey` 归不到可用源，或 `ComicSource.isEnabled == false`（默认探针在源注册表里找不到该 key 时宽松放过，避免注册表未就绪/单测环境误报）；
   - `nhentaiNotLoggedIn` / `nhentaiNoClearance`：本次会用到内置 NH（covered 且归一为 `nhentai`，或存在 uncovered 条目——自动搜索候选固定含内置 4 源）时看内置 NH：登录态 `ComicSource.isLoggedIn`（登录页写 `data['token']`）；过盾看 cookie jar 里是否有非空 `cf_clearance`（`SingleInstanceCookieJar.instance` × `https://nhentai.net/`）。内置 NH 未注册（`ComicSource.find('nhentai') == null`）→ 不提示；
   - `cloudflareBlocked`：`last_error_message` 匹配 `cloudflare|人机验证|challenge|http 403|403`；
   - `rateLimited`：`last_error_message` 匹配 `http 429|429|too many requests|请求过于频繁|限流`。
3. `_runBatch` 在 `total > 0` 后先读全量 `listEntries` → 按 scope 筛 → 跑预检：有问题 → `_showPrecheckDialog` 列出每条问题的标题 / 详情 / 涉及条目（最多 3 个样本 + 总条数）/ 建议；底部按钮「取消」（不跑）/「仍然匹配」（pop true 才继续）。**没有问题 → 不弹窗直接开跑**。预检读库失败不阻塞主流程。
4. 测试注入：管理页新增 `precheckProbe`（`VeneraMatchPrecheckProbe`：`sourceEnabled` / `resolveSource` / `nhentaiStatus` / `sourceDisplayName`），默认用真实探测（`defaultVeneraPrecheck*`）。行内「匹配/重试」按钮未接预检（可选范围，本轮只做批量入口：匹配全部未匹配 / 仅重试失败）。

**验收**

- `test/venera_match_manual_specify_page_test.dart`（新增，6 条全过）：初始预填 + 未选源提示；选源 → 自动按标题搜索 → 结果（标题/作者）→ 点结果回传；改词重新搜索 + 换源只搜选中源；加载中 / 搜索失败 / 空结果 / 空关键词；未登录 / 不支持搜索的提示 + 「按 id 或链接」回传；空来源 + 返回 null。
- `test/venera_match_page_test.dart`：手动指定 2 条（独立页选源 → 自动搜 → 点结果 → runner manual 写回；页内切「按 id 或链接」+ 空输入提示）；预检 5 条（源未启用弹窗 → 取消不跑 → 仍然匹配才跑；无问题不弹；内置 NH 未登录；已登录但无过盾凭证；最近被 CF 403 / 429 拦过 → 取消 → 仍然匹配重试成功）。
- `test/venera_match_precheck_test.dart`（新增，17 条全过）：scope 筛选、源未启用 / 未安装、NH 三态 + uncovered、CF / 429 / 超时、多问题顺序、样本上限、默认 probe 不误报。
- `dart analyze lib` → **No issues found!**（新增测试 0 issue）。
- 6 文件回归 **131 通过**（`venera_match_page_test` / `import_guide_test` / `venera_manual_download_list_test` / `venera_manual_download_list_integration_test` / `venera_match_sync_test` / `venera_download_list_test`；上一轮 125，净增 6：手动指定旧 1 条换新 2 条 + 预检 5 条）。
- 未跑真机（未联网 / build / run / pub get）；真机复验项见 `交接待办.md`。

**改动文件**：新增 `lib/pages/venera_match_manual_specify_page.dart`、`lib/foundation/venera_match_precheck.dart`、`test/venera_match_precheck_test.dart`、`test/venera_match_manual_specify_page_test.dart`；改 `lib/pages/venera_import_management_page.dart`（`_manualMatch` push 新页面、删 `_ManualMatchInput` / `_ManualMatchSheet`、`_runBatch` 预检 + `_showPrecheckDialog`、构造参数 `manualSearchFetcher` / `precheckProbe`）；改 `test/venera_match_page_test.dart`（重写手动指定 2 条 + 新增预检组 + `namedSearchSource` / `makePage` 新参数）；本文档 89 §14.16。

**仍留**：真机复验（见 `交接待办.md` 新增条目）；行内「匹配 / 重试」按钮的预检（可选，未做）。

## 14.17 真机反馈：收藏页「已下载」徽标 + NH 封面加载（2026-12-22）

> 用户完成 venera 导入 + 匹配（§14，「已匹配 43」）后，本地收藏夹「默认-测试已下载」
> 里的 NH 条目：①不显示「已下载」徽标；②内置 nhentai 停用、JS nhentai 源启用时，
> 收藏页封面加载不出来（能点进去加载在线详情页）。本节记根因、修法、T9 现状与边界。
> 未联网 / 未 build/run/pub get/format；未 commit。

### 14.17.1 问题 1：「已下载」徽标不显示

**根因（已证实）：候选下载 id 与 venera 暂存行主键对不上，且扫描没有补任何可命中的别名。**

| 环节 | 事实（改前） |
|---|---|
| 暂存行主键 | `VeneraImportStaging.workIdForDirectory` = `'venera_${sha1(目录名).substring(0,16)}'`（`venera_import_staging.dart:199-201`） |
| 匹配写回 | 只改行 json：`SELECT json … UPDATE download SET json = ? WHERE id = ?`（`venera_match_writer.dart:151-203`），写 `sourceKey`/`comicId`（`:214-218`）；**`id` 列不变** |
| 收藏候选 | `FavoriteItem.candidateDownloadIds()` → `_buildFavoriteDownloadIdCandidates`（`lib/foundation/local_favorites.dart:179` 起）；NH(`type=6`) → `target`、`nhentai<target>`（原 `:236-239`）；JS 源 → `js_<sha256>`；**没有任何候选是 `venera_<sha1>`** |
| 收藏页判定 | `_isDownloaded`（`pages/favorites/local_favorites.dart` 改前 `1047-1060`，现 `1103` 起）→ `LocalLibraryManager().findCachedByCandidates(candidates)` → `findCachedById`（`local_library_query.dart:160-173`：`_idIndex[id] ?? _aliasIndex[id]`） / `DownloadManager().resolveExistingId` |
| 本地库别名 | 扫描时 `LocalLibraryComicItem.aliases = [rawId, itemDirectory]`（原 `local_library_scan.dart:431`、`:666`）→ `_indexItem` 写 `_aliasIndex`（现 `:1372` 起）；**没有按写回字段的别名** |
| 其余 venera 处理 | `local_library_scan.dart` 的 venera_staging 源（改前 `167-188`，现 `183-204`）把暂存根当 `currentDownload` 源扫（复用已下载页/打开/删除链路）；`download_page.dart:291-308` 的 `_veneraMarkLookupId` 用 `originalId`(rawId) 查 venera 标记表（`-缺` 展示，`venera_import_marker.dart`）——**都不产生收藏候选可命中的别名** |

→ `nhentai687575`（候选）∩ `{venera_xxx, 目录名}`（alias）= ∅ ⇒ 徽标恒不显示。**不是**写回失败，
也不是 `findCachedByCandidates` 不查别名；`favoriteTarget`（`_favoriteTargetForDownloaded`）只是
「从已下载条目转收藏」用的来源标识，不参与查找。

**修法**：两侧共用一个「写回身份键」，作为**额外**别名/候选把 venera 行接上（不改行 id、不改真实候选的
first/顺序、不按模糊标题猜）：

- `lib/foundation/local_favorites.dart`：
  - `favoriteDownloadWritebackKey(sourceKey, comicId)` → `'pk-fav-wb::<归一化裸 sourceKey>::<comicId>'`
    （先剥 `custom_js_` 再剥 `custom_`；空值返回空串）。**不是真实下载 id**，不会命中 `DownloadManager`。
  - `_favoriteWritebackTarget(target, type)`：由收藏 `(type, target)` 反推 `(sourceKey, comicId)`——
    sourceKey 走 `builtinSourceKeyOf` / `sourceKeyOf` / `jsPrefixedSourceKeyForBareHash`；comicId 先
    `JsComicIdentity.comicIdOfTarget` 剥 `js:` 包装，再按源剥 `nhentai`/`jm`/`pixiv`/`komiic`/`hitomi`/`Ht`
    前缀；EH 写回的是完整链接，收藏只有 gid-token（无 scheme）→ 返回 null；声明式/本地引用 → null。
    **宁缺勿错**：推导不出就不生成候选。
  - `_buildFavoriteDownloadIdCandidates` 末尾追加该键（不早于既有候选，`toDownloadId()` first 不变）。
- `lib/foundation/local_library_scan.dart`：`_favoriteWritebackAliases(item)` 从 `item.toJson()` 取
  `sourceKey`+`comicId` 算同一键；两处 `LocalLibraryComicItem.aliases` 追加（`_scanDownloadSource` 与
  `_loadManagedDownloadSourceMetadata`）。写回前 `sourceKey=venera_import` / `comicId` 空 → 不生成。

**为什么选它**：`candidateDownloadIds` 的所有消费方（徽标、导出、服务端 `/favorites`、AI 本地查询、
本地搜索、在线详情「已下载」）一次性一致命中；本地库只需扫描时多算一个字符串别名（O(1) 索引），
不额外查库；键 = 归一化源 key + 作品 id 精确匹配，不同源/不同作品不串（`nhentai|687575` ≠ `jm|687575`
≠ `nhentai|687576`）。未改 `venera_match_*` / 写回器 / 行 id / 收藏 target、type。

### 14.17.2 问题 2：内置源停用时 NH 收藏封面加载不出来

**根因（已证实）：收藏页 `headersBuilder` 在源停用时返回 `null` = `resolveWorkCover` 判定
「该地址不允许请求」，网络兜底被放弃；而同站点的 JS nhentai 源并不提供 `imageHeadersBuilder`，
`ComicSource.find(coverIdentity.sourceKey)` 只会找到内置 `nhentai`、永远走不到 JS 源。**

证据链：

1. 收藏条目的 `coverIdentity = favoriteCoverOwnerIdentity(comic.type.key, comic.target)`；NH 收藏
   `type=6` → `CoverIdentity.fromSource('nhentai', target)`（`cover_owner_bindings.dart:71-91`），
   与「内置 NH 还是 JS NH」无关（venera 收藏 type 固定映射到内置 6：`user_data_transfer_venera.dart:1139-1172`）。
2. `ComicSource.find('nhentai')` 命中内置源（`comic_source.dart:839-846`）；JS 源注册 key 是
   `custom_js_<jsKey>`（`comic_source.dart:705-706`），且 `refreshJsSourceRegistrations` 构造
   `ComicSource.named(...)` 时**没有传 `imageHeadersBuilder`**（`:718-786`）。
3. 改前收藏页（原 `local_favorites.dart:1445-1460`）：`if (source != null && !source.isEnabled) return null;`
   → `resolveWorkCover` 在 `headersBuilder(url) == null` 时直接 `return null`（`work_cover_resolver.dart:282-284`），
   不发起图片请求。
4. 对照：`local_search_cover.dart:87-96`、`history_cover.dart:58-79` 都**不检查 isEnabled**，直接用
   `imageHeadersBuilder`；`local_favorites.dart` 是唯一因停用而拒绝出头的收藏封面链路。
5. NH 图片 CDN 只需要 `Referer: https://nhentai.net/`（`comic_source/built_in/nhentai.dart:153` 常量，
   不依赖登录态/源 API）。详情页能开是因为走 `JsComicPage`（`comic_source.dart:179-203`），与收藏页
   headersBuilder 无关；`JsComicPage` 的缩略图头当前为空表（`js_comic_page.dart:393-401`），阅读原图才走
   `runtime.loadImageBytes`（`comic.onImageLoad`，`js_comic_page.dart:1254-1255、1372-1384`）。

**修法**：抽出 `favoriteCoverRequestHeaders(...)`（`lib/pages/favorites/local_favorites.dart` 顶层，
测试可注入 `findSource`）：

- `declared`（声明式引用）→ null（既有行为：runtime 负责）；`coverIdentity == null` → `{}`（不阻断）；
- 源启用 / 找不到 → 源自己的 `imageHeadersBuilder?.call(CustomComic(...)) ?? {}`（既有行为）；
- 源停用 → 用 `ComicSourceTypeRegistry.normalizeSourceKey` 得裸 key，找 `custom_js_<裸key>`：
  存在且启用 → 若 JS 源自带图片头则用 JS 源的，否则**借用停用内置源的常量图片头**
  （NH = `Referer: https://nhentai.net/`）；JS 源不存在/也停用 → 仍返回 null（维持「停用即不联网」）。
- 收藏页 `headersBuilder` 改为调用它；`getCoverIdentity` 逻辑不变。

### 14.17.3 T9 结论：没有「移动到本应用下载目录」选项是「未做」，不是 bug

- 89 §14.1 明确 T9（迁移文件：勾选后移动目录 + 改 download 路径）**不做（P1，依赖 T7）**；§14.11
  「本轮不做」同样列了 T9；D7/D8 口径不变（默认不迁移、元数据完整才迁）。§6 的 T9 表格只列了
  「新建、依赖 T7」，没有进入 T6–T8 执行记录。
- 现状：匹配写回只改 download 行 json 元数据，不移动任何文件；匹配页 / 匹配结果 / 引导结果页都没有
  迁移勾选项或「移动到本应用下载目录」入口；没有迁移实现可复用（`venera_match_runner` 无移动逻辑）。
- 入口建议（将来做 T9 时）：① 匹配页批量完成后 / 已匹配筛选里的「迁移文件」次要操作；或 ② 导入结果
  页「已下载清单」面板里的勾选（类似 §3 的 `PicaKeep-已下载` 说明）。前置条件：只迁「元数据完整
  （matched 且有 source）」的条目；要处理跨盘 / 目标目录重名 / 空间不足 / 进度与取消 / 失败回滚；
  迁移后需同步更新 `download.directory`、行 id（`venera_<sha1>` 以目录名为键）与收藏候选、封面归属。
  属独立 P1 主题，本次不实现。

### 14.17.4 实测与改动文件

- **新增测试** `test/venera_favorite_download_badge_test.dart`（**17 通过**）：
  - 候选：NH 候选含写回键且 first 不变；带前缀 target 同键；`custom_nhentai` / `custom_js_nhentai` 与
    `nhentai` 归一后同键；EH gid-token 不生成；声明式/本地引用不生成；不同源/不同作品键不同；
  - 本地库（临时根 + `download.db`）：写回后 json 的 `venera_xxx` 行被 `findCachedByCandidates`
    命中、真实 id 形态 `nhentai687575` 仍查不到；未写回行不被命中；**真实 `VeneraMatchWriter.writeDownload`
    只改 json 后**重新 `manager.refresh()` → 命中；
  - `favoriteCoverRequestHeaders` 8 条：declared→null、无身份→{}、启用用源头、停用无 JS 源→null、
    停用+JS 启用借用内置来源头、两者停用→null、JS 自带来源头优先、`custom_nhentai` 旧口径也能找 JS 源。
- **既有测试调整**：`test/js_source_batch_candidates_test.dart` 的「内置 JM 候选长度 == 2」改为
  「前两项不变 + 含写回键 + 不含任何 `js_` 前缀」（防串源的原意保留；写回键不是 JS 哈希）。
- **实测**：`dart analyze lib` → **No issues found!**；新增测试 **17 通过**；
  `js_source_batch_candidates_test` **11 通过**；`js_source_batch_candidates + local_favorite_js_batch +
  venera_match_page_test` **57 通过**；`venera_match_writer_test / local_favorites_update_js_test /
  favorite_export_adapter_test / local_favorite_cover_open_test / local_library_scan_migration_artifacts_test /
  local_search_local_favorite_test` 均通过（与 `local_library_search_cover_test` 合计 +89）。
  收尾复跑 9 文件（新增 17 条 + 上述 b/c 两组 + writer/update_js/export/cover_open/migration/local_search）
  → **124 通过**（不含 `venera_match_page_test` 并行改动与 `local_library_search_cover_test` 基线）。
  `local_library_search_cover_test` 有 5 条失败（4 条 `waitFor` 等图片像素超时 + `tearDownAll` 临时目录
  被占用）：**对照实验**（临时去掉 alias 追加后重跑）同样 5 条失败 → 属基线既有、与本次改动无关。
- **改动文件**：`lib/foundation/local_favorites.dart`（写回键 + 反推 + 候选追加）、
  `lib/foundation/local_library_scan.dart`（`_favoriteWritebackAliases` + 两处 aliases）、
  `lib/pages/favorites/local_favorites.dart`（`favoriteCoverRequestHeaders` + 调它）、
  `test/venera_favorite_download_badge_test.dart`（新）、`test/js_source_batch_candidates_test.dart`（1 条断言）、
  本文档 89 §14.17、`交接待办.md`（真机复验项）。未改 `comic_source.dart` / `venera_import_management_page.dart` /
  `import_guide_page.dart` / `lib/foundation/ai/**` / `online_detail_*` / `pubspec.yaml`；未 commit。

### 14.17.5 仍需真机 / 边界

- **真机复验（未做）**：① 已匹配的 NH 收藏条目在收藏页出现「已下载」徽标（若本地库已加载/刷新）；
  ② 内置 NH 停用 + JS NH 源启用时收藏页 NH 封面正常显示（内置 NH 启用或 JS 源也停用时行为不变）；
  ③ 重进收藏页/下拉刷新后复核；④ 确认无「其它源/其它作品被误标已下载」。
- **写回键不命中的情形（宁缺勿错，属已知边界）**：EH 收藏 target 为 gid-token（写回 comicId 是完整链接）；
  用户手动把作品匹配到「与收藏 type 不同源」的源（如 NH 收藏手动匹配成别的源）；收藏 target 为
  `local_*` / 声明式引用；未装且未导入 JS 源时 type 无法反查 sourceKey。后续若需要「按匹配关系」关联，
  可在匹配表 `favorite_folder/target/type ↔ entry_id` 上补（本轮不做）。
- **既有行为未改**：`ComicSourceTypeRegistry.normalizeSourceKey('custom_js_x')` 只剥一层（得 `js_x`）；
  写回键函数自行先剥 `custom_js_` 再剥 `custom_`。停用源若既没有 JS 等价源也没有启用源，收藏封面
  仍不联网（`headersBuilder` 返回 null）。
- 本地库首次扫描完成前 `_isDownloaded` 可能短暂为 false（既有行为，未改）。

### 14.18 第五轮验证复审与补修（2026-12-22）

> 三个执行子代理完成后，独立验证子代理 `verify-hotreg-manual-precheck`（§14.15 + §14.16）与 `verify-fav-badge-cover`（§14.17）结论均为 **PASS-with-issues**。下面记它们新发现的 must / should，以及本轮补修。

| 级别 | 问题 | 处置 |
|---|---|---|
| **must**（§14.17） | **Komiic 收藏必不亮「已下载」**：`_buildFavoriteDownloadIdCandidates` 的 Komiic 分支提前 `return` 跳过了写回键追加；且旧 hash 形态（`'Komiic'.hashCode`）经历史别名回 `'Komiic'`，写回行是 `'komiic'`，大小写不同也对不上 | **已修**：把写回键追加抽成 `_addFavoriteWritebackCandidate` 并在 Komiic 分支 return 前调用（尾部同）；`_favoriteWritebackTarget` 对内置/旧 hash 形态（`isBuiltinOrLegacyFavoriteType(type)`）的 sourceKey 做小写归一（JS 源 key 大小写敏感，保留原样）。新测：`venera_favorite_download_badge_test` 的「Komiic 收藏也生成写回键（内置 8 与旧 hash 形态，大小写归一）」 |
| should（§14.16） | **uncovered 档预检误报「内置 NH 未登录」+ 漏报「没有可用搜索源」**：预检把 uncovered 条目一律算作「可能用到内置 NH」；但 runner 只在 `veneraSearchSourceUsable` 为真时才用该源，未登录的 NH 会被过滤 → 误报；4 源全不可用会 `noSearchableSource`，预检反而没报 | **已修**：`VeneraMatchPrecheckProbe` 加 `searchSourceUsable` 探针（默认 `defaultVeneraPrecheckSearchSourceUsable`：`ComicSource.find` 找不到时宽松放过，同 `defaultVeneraPrecheckSourceEnabled` 取舍）；uncovered 分支先 `stripVeneraTitleForSearch`（剥空 → runner 直接 `noMatch`，不判），再按 `veneraSearchCandidateSourceKeys` 过滤可用源：可用为空 → 新 issue `noSearchableSource`（「没有可用的自动搜索来源」）；可用含 `nhentai` 才计入 NH 检查；新测 2 条 |
| should（§14.17） | JS 裸哈希 / 源未装未索引时写回键不生成（宁缺勿错） | 保留（已知边界，见 §14.17.5） |
| should（§14.17） | 测试缺口：Komiic / 跨源同 id / JS 裸哈希未覆盖 | 已补 Komiic 纯函数用例；跨源/同 id 由既有「不同源/不同作品不生成相同写回键」覆盖 |
| low | 注释章节号误引（`local_favorites.dart` 两处、`pages/favorites/local_favorites.dart` 一处写 §14.16） | 已改 §14.17 |
| 遗留 | 行内单条「匹配/重试」未接预检（子代理已列，批量已做） | 留（可选）；用户确认的是「点匹配前预检」的批量路径 |
| 遗留 | §14.15 热注册测试不真正跑 `install`（真实 install 要 QuickJS 引擎），以「提交索引 + 触发回调」两步等价复刻 | 留（测试环境限制） |
| 基线 | `local_library_search_cover_test` 5 条失败 | 与本次改动无关（验证子代理核过：不触本次接口/候选，属基线） |

**第五轮补修实测**：`dart analyze lib` → 0；`venera_match_precheck_test` 17→**19**、`venera_favorite_download_badge_test` 17→**18** 全过；11 文件回归 **190 通过**（上轮 187 + 新 3）。
**本轮补修文件**：`lib/foundation/local_favorites.dart`（Komiic 写回键 + 大小写归一 + 注释）、`lib/foundation/venera_match_precheck.dart`（uncovered 可用性过滤 + `noSearchableSource`）、`lib/foundation/local_library_scan.dart` / `lib/pages/favorites/local_favorites.dart`（注释章节号）、`test/venera_match_precheck_test.dart`、`test/venera_favorite_download_badge_test.dart`。

### 14.19 本地详情页「在线详情」走候选链 + 标签回退（2026-12-22）

**问题（真机 2026-12-22 16:05 反馈，日志 `picakeep-log-20261222_155501.txt`）**

1. 已下载条目（venera 导入 NH，`CustomDownloadedItem.sourceKey='nhentai'`、`comic.type=other`）在本地详情页点「在线详情」→ 弹出「站点验证页 / Cloudflare 403」，显示来源 nhentai / 作品 687575 / 诊断地址 `https://nhentai.net/g/687575/`；而在线搜索等普通入口（候选链）在 R18 未开、同站点 JS 源可用时会降级到 `custom_js_nhentai` 并提示「R18 开关未打开…已改用 JS 源…」。
2. 同一本地条目「信息」区没有标签，收藏页同一作品有标签。

**根因**

1. `_onVisitOnline` 对内建四源直接 `App.pushInner(() => *ComicPageV2(...))`，`else` 只走 `buildLocalItemOnlineComicPage` → `resolveLocalItemComicSource(comic)` → `ComicSource.find(sourceKey)` → 直接拿该源 `comicPageBuilder`。**两条路都没有经过 R18 / 停用判定与同站点降级**；venera 写回的 `sourceKey='nhentai'` 命中内置 NH → 直接发 `NH Request https://nhentai.net/g/687575/` 全 403。普通入口走 `source_open_candidates.dart` 候选链 → 内置 NH 被 R18 隐藏 → JS `custom_js_nhentai` → 提示。两边行为分叉。
2. `VeneraImportStaging._downloadJson` 固定写 `'tags': <String>[]`；命中覆盖项 `VeneraCoveredItem.tags`（来自收藏夹 `item.tags`）没有写进下载行 json；旧库也不会自动补。详情页 `_buildInfoGroups` 只读 `concrete.tags / comic.tags`，两者为空 → 无标签组。

**方案**

1. `lib/foundation/source_open_candidates.dart`：
   - `buildSourceOpenCandidates` 加可选 `anchorSourceKey`：非空时只按它（`siteKeyOfSourceKey`）推导站点锚点，`domain/typeValue` 不参与、不做 `_sourceDeclaresType` 哈希消歧、不走 hash 兜底；空串与旧调用一致。
   - 抽出公共 `r18FallbackNotice(blocked, opened)`；`history_open.dart` 改用（文案去掉 label 与「打开」间的旧空格，与用户反馈引用一致）。收藏页 `pages/favorites/local_favorites.dart` 仍有私有同文案实现（有空格），未在本次允许改动范围内。
2. `lib/pages/local_comic_detail_page.dart`：
   - `localDetailOnlineAnchorSourceKey(comic)`：优先 `CustomDownloadedItem.sourceKey`（venera 写回 / JS / 自定义源），否则 `sourceKeyForDownloadType(comic.type)`（`other/favorite` 无锚点 → 不生成候选）。
   - `buildLocalDetailOnlineCandidates` → `buildSourceOpenCandidates(anchorSourceKey: …)`；`resolveLocalDetailOnlineId(comic, candidate)` 按**候选站点**归一 id：EH 用完整画廊链接（`resolveEhGalleryLink`，或在写回 `comicId` 上 `normalizeEhGalleryLink`）、JM/NH 取数字、Pixiv 取数字、其余原文；`CustomDownloadedItem` 优先 `comicId`（`resolveLocalItemComicSourceId`），内置条目用 `resolveOnlineRawId`。
   - `resolveLocalDetailOnlineOpen(comic)`：按候选序尝试；不可用候选收集原因；可用候选走 `ComicSource.find(...).comicPageBuilder`（内置四源经其 `comicPageBuilder` 得到与旧 `*ComicPageV2` 等价的页面；Pixiv / Komiic 同旧）；R18 隐藏后由非内置源成功时带 `r18FallbackNotice`；全部失败 `；` 合并原因；普通降级（内置手动停用 → JS 兜底）不提示。
   - `_onVisitOnline` 改为调用上述结果：失败 `_showMessage(合并原因)`；成功有 notice 先 `_showMessage(notice)` 再 `App.pushInner(() => page)`（`MaterialApp` 根 `ScaffoldMessenger` 在 Navigator 之上，SnackBar 随新路由继续显示）。
   - `supportsVisitOnline`：四源仍 `supportsUpdateInfo`（入口不因 R18/停用消失，点击给合并原因，保持既有「四源回归」测试）；其余用 `localDetailOnlineHasOpenableSource`——候选链里存在「已注册源 + 有 `comicPageBuilder` + id 可归一」的同站点实现即显示。venera 写回 NH 在 R18 关且 JS 可用或未装时都保留入口（点击给原因/JS 打开）；未注册拷贝漫画 / other 无 sourceKey / 空源表仍旧隐藏。
   - 标签回退（只读）：`resolveLocalDetailFavoriteTagsFallback(comic, favorites)` 用 `LocalLibraryComicItem.aliases` 与 `FavoriteItem.candidateDownloadIds()` 求交集（含 rawId、目录名、`pk-fav-wb::…` 写回键；收藏 target 为 `venera_xxx` 时 rawId 也能命中）；只有 `LocalLibraryComicItem` 自身无标签时，`initState` 异步调 `defaultLocalDetailFavoriteTagsLoader`（未 ready 时 `ensureReady()`，异常吞掉），`identical(_comic, comic)` 且 id 一致才 setState；`_buildInfoGroups` 自身 tags 优先、空才用回退。
   - `localDetailTagDisplaySource(comic)`：写回条目 `type=other` 按锚点 `siteKeyOfSourceKey` 还原为 `nhentai/ehentai`（`custom_js_nhentai` 也认），让回退标签按 NS 分组并走既有翻译；`_refreshTagTranslationsWhenReady` 同步改用它。
   - `_resolveCoverIfNeeded`：`fileSystemPath` 为空直接返回（省无意义空路径 IO，也让 widget 测试不依赖 `App.dataPath`）。
   - 新增 widget 测试接缝 `debugFavoriteTagsLoader`（生产 null）。
3. `lib/foundation/venera_import_staging.dart`：`_downloadJson` 增加 `tags` 参数写 `hit?.tags`（去空白 / 空项 / 去重），未覆盖为 `[]`；`INSERT OR REPLACE` 幂等重建即生效。已存在的旧库：详情页收藏回退立即生效（只读、不改库）；重建/重导后 json 自带 tags。
4. `lib/pages/history_open.dart`：删除私有 `_r18FallbackNotice`，改调公共函数（行为一致）。

**验收 / 实测（2026-12-22）**

- `dart analyze lib` → **No issues found!**；3 个新增测试文件 `dart analyze` → 0。
- 新增测试：
  - `test/local_comic_detail_online_candidates_test.dart` **19 通过**：锚点候选（R18 隐藏 + JS 可用 / 大写 Komiic / 无关站点不进 / 空锚点等价未传）；写回 NH、managed 包装、`DownloadType.nhentai` 三类条目 R18 隐藏时选 `custom_js_nhentai` + R18 提示 + id=`comicId`；内置可用优先内置不提示；JS 优先；内置手动停用 → JS 不提示；R18 + JS 未装 / JS 停用 → 合并原因（含「；」）；EH 降级传完整链接；JM 降级传纯数字；无站点信息给可读原因；`supportsVisitOnline`（写回 NH + R18 关且 JS 可用/未装都可见；拷贝漫画 / 无站点隐藏）。
  - `test/venera_import_staging_tags_test.dart` **3 通过**：真实 `build()` 落库后 `download` 行 json 的 `tags` = 清洗后 `hit.tags`、可被 `CustomDownloadedItem.fromJson` 读回；未覆盖为 `[]`；重复构建幂等。
  - `test/local_comic_detail_favorite_tags_fallback_test.dart` **11 通过**：rawId / 写回键 / `venera_xxx` target 命中、空标签收藏跳过、跨源同号不串、非 `LocalLibraryComicItem` 跳过；`localDetailTagDisplaySource`；widget（无标签 → 回退标签按 NH 分组可见；type=other 写回条目同样；自身有标签优先且不调回退）。
- 既有回归（均通过）：
  - `local_comic_detail_online_entry_test` / `online_id` / `tag_display` / `history_open_candidate_chain` / `venera_staging_source` → **58 通过**；
  - 最终聚焦复跑（3 个新文件 + `online_entry` + `online_id` + `tag_display` + `history_open_candidate_chain` + `venera_staging_source` + `local_comic_detail_update_info` + `venera_import_matcher`）→ **113 通过**；
  - 历史 / venera 批次（`history_open_target/workflow/mode*`、`venera_match_writer`、`venera_import_matcher/service`、`venera_download_list`、`venera_favorite_download_badge`、`venera_manual_download_list_integration`）→ **174 通过**；
  - 本地收藏 / 扫描批次（`local_favorite_tags_batch_update`、`local_favorite_membership`、`local_favorites_update_js`、`local_favorite_cover_open`、`js_source_batch_candidates`、`local_library_scan_migration_artifacts`）→ **85 通过**；
  - 页面级 widget 批次（`local_comic_detail_info_layout`、`local_comic_detail_update_info`、`local_detail_recommendation_isolation`、`explore_favorite_cover_continuity`、`js_download_uploader`、`pixiv_related_columns`）→ **53 通过 / 3 失败**；3 条失败（`local_comic_detail_info_layout` 的 EH 大字号用例 `App.dataPath` 未初始化、`local_detail_recommendation_isolation` A5 图集 `localCoverIdentityForPath('')` 抛 ArgumentError、`explore_favorite_cover_continuity` 像素色断言）在**独立 git worktree 的 HEAD 13c7ae2 上逐字复现同一失败** → 基线既有、与本次无关（worktree 跑完已移除，未动当前工作区）。
- 未联网 / 未 build-run / 未 `dart format` / 未 commit / 未改 pubspec / 未改 `lib/comic_source/**` / `ai/**` / `online_detail_*` / `venera_match_*`。

**改动文件**

`lib/foundation/source_open_candidates.dart`（anchorSourceKey + 公共 r18FallbackNotice）、`lib/pages/local_comic_detail_page.dart`（候选链解析 / 结果 / 提示 / 入口可见性 + 标签回退 + 封面空路径守卫 + 测试接缝 + import 调整）、`lib/foundation/venera_import_staging.dart`（staging tags）、`lib/pages/history_open.dart`（复用公共提示）、`test/local_comic_detail_online_candidates_test.dart`（新）、`test/venera_import_staging_tags_test.dart`（新）、`test/local_comic_detail_favorite_tags_fallback_test.dart`（新）、本文档 89 §14.19、`交接待办.md`（真机复验项）。

**遗留 / 风险**

- **真机未验**：需 K30 系列（debug/profile，保留数据）复验：① R18 关 + `custom_js_nhentai` 可用时，venera 写回 NH 的本地详情点「在线详情」→ 进 JS NH 页并出现 R18 提示；② R18 开 / 内置 NH 启用时仍进内置页；③ 全部不可用时提示合并原因（含开关路径）；④ 旧库（未重导）本地详情信息区出现收藏标签、可点击搜索、写回条目按 NS 分组；⑤ 重导/重建 staging 后下载行 json 自带 tags；⑥ 入口在 R18 关 + JS 未装时仍可见、点击给原因；⑦ 提示 SnackBar 在跳转后仍可见。
- **旧库数据**：已有 staging `download.db` 不会自动重写 tags（重导/重建后生效）；标签回退只覆盖「关联收藏存在且收藏有 tags」的条目；收藏不存在/无 tags 的旧行仍无标签。
- **标签回退读取时机**：每页一次；仅 `LocalLibraryComicItem` 自身无标签时触发；`allComics()` 全量扫描收藏夹（异步、异常吞掉）；收藏量大时首次进入详情有轻微延迟；收藏标签后续变更需重进页面才刷新。
- **收藏页提示文案**：`pages/favorites/local_favorites.dart` 的 `_r18FallbackNotice` 未改（不在允许范围），与历史/本地详情仅差一个空格；后续可统一到 `r18FallbackNotice`。
- **标签翻译预热**：写回 NH/EH 的 `_observeUntranslatedTags` 仍按 `concrete.type`（other）提前返回（不收集未翻译标签，本轮不动）；显示层已按锚点来源类型走翻译表。
- **基线失败 3 条**：见上（非本次引入，已用 worktree 对照证实），未修。

### 14.20 「已下载 → 收藏到本地」把 JS 源识别成 Picacg（2026-12-22）

**问题（真机）**：主力机上把已下载的绅士漫画（`js_226885…`，JS 源）收藏到本地 → 收藏夹里显示 **Picacg**；点进本地详情页来源却是「绅士漫画」。

**根因**：`FavoriteItem.fromDownloadedItem` 的 `_customFavoriteType` 只认 `comic is CustomDownloadedItem`。下载页传进来的是 `LocalLibraryComicItem` 包装层（`toJson()` 不带 `sourceKey`/`comicId`——它们在 `sourceRowJson` 里）→ 落到 `FavoriteType(0)` = Picacg；`_customFavoriteTarget` 同理退化成 `_stripLocalDownloadPrefix(comic.id)`（`js_…`）。

**修法**（`lib/foundation/local_favorites.dart`）：
- 新增 `_customDownloadedIdentity`：`CustomDownloadedItem` 直接取 `sourceKey/comicId/installationId`；`LocalLibraryComicItem` 解 `sourceRowJson` 取同名字段。
- `_customFavoriteType`：内置来源（venera 写回的 `ehentai`/`nhentai` 等）归回内置枚举；JS 源用 `sourceKey.hashCode`（显示名走来源注册表 →「绅士漫画」）。
- `_customFavoriteTarget`：用还原的 `comicId`（declarative 的 `installationId` 也读回）。

**测试**：新增 `test/favorite_from_downloaded_identity_test.dart` 4 条（JS 包装层→hash 类型；ehentai 写回行→内置枚举；无 sourceRowJson→Picacg 旧行为；CustomDownloadedItem 行为不变）。

**实测**：新测 4 文件 **37 通过**（33 + 4）；19 文件回归 325 通过 + 1 基线失败（`local_comic_detail_info_layout_test` 的 `direct EH detail…`：`App.dataPath` 未初始化——在干净 worktree `13c7ae2` 上同样失败，非本次引入）。

---

## 15. 导入即归一 + 搬入本应用下载目录（2026-12-22，大改）

> 用户 2026-12-22 拍板：「可以按照你说的来，先完整的敲定一份计划，我们大改。」本节为定稿计划；实施按 T1–T9 分步、每步测试+回写。
> 与 §14 的 T 编号独立（§15 用 T1–T9）。

### 15.1 背景：为什么必须大改

§14 的 T6–T8 把 venera 下载行做成了一套「另类条目」：
- id = `venera_<sha1(目录名)>`；sourceKey 旧口径（`custom_wnacg` / `nhentai`）；tags 固定 `[]`；`CustomDownloadedItem` → `comic.type` 恒为 `DownloadType.other`。
- 下游大量按 `DownloadType` / `sourceKey` 分流的代码因此掉进 `other` 分支：在线详情走内置源 403、EH/NH 标签不翻译、收藏到本地认成 Picacg、更新信息报「本地记录未找到」、下载过不提示、已下载页里 venera 行与 JS 自下行是**两条 id 不同的记录**。
- §14.17 / §14.19 / §14.20 是在「不归一」前提下的止血兼容；治本 = **导入时归一**。

用户原话：「既然能在导入的收藏数据里获取到对应的，那么就能把它转成我们这边统一的格式吧，反正都是重新生成的已下载数据库」；「这样就不用匹配了，直接以更新信息的方式来更新就行了，其余的在匹配」。

**目标**
1. 导入时，凡**有线索**的目录直接生成本应用正常下载行：统一 id + 统一 sourceKey + `tags/author/cover`（= 与 JS 自下 / 内置原生下载一致的条目）。
2. 引导里可选**搬**：把 venera 暂存目录的条目「目录 + download 行 + 索引」整体搬进本应用下载目录 → 真正一套。
3. 线索不足的 → 保留 `venera_<sha1>`，走匹配（自动反搜 / 手动指定）。
4. 匹配页退化为「补全 / 待处理」：未覆盖反搜 + 手动指定 + 更新信息（补详情）。
5. `.nomedia` 护栏、进度 UI（不卡、可取消、离页继续、续跑）、撞车跳过+告警。

### 15.2 用户已拍板的决策（2026-12-22）

| # | 问题 | 决定 |
|---|---|---|
| A1 | 「线索」认哪些 | 收藏夹 / 阅读历史 / 图片收藏 **都认**（收藏最全：带 tags/author/cover） |
| A2 | 命中置信 | **标题归一后完全一致**才归一；相似度命中只当线索（不直接改 id） |
| B1 | 搬什么 | 只搬**可归一的**（有线索）；没线索的留 venera 目录等匹配 |
| B2 | move 还是 copy | **move**：校验通过才删源 |
| B3 | 撞车（目标已有同作品/同名目录） | **跳过 + 一条告警**（不覆盖已有下载；以后再说） |
| C | 入口 | 「已匹配」页「**全部搬到本应用下载目录**」+ 行内「**搬这一条**」；**引导里加三选**：搬 / 不搬 / 以后再说（=不搬）；**选搬时提示**「venera 原应用里将不再显示这些已下载条目（可能显示为空白）」 |
| D | 进度 UI | 独立进度页；不卡主线程；可取消、离页继续、重启续跑 |
| E | `.nomedia` | venera 下载根 + 本应用下载根都检查（选定后 / 迁移前），没有就补；**不加开关 UI**（已有 `download_root_media_visible` 只对本应用目录有效） |
| F | 老数据（现有 50 本 / 44 已匹配） | **不迁**（测试数据，用户之后重新导入）；不保留旧 `venera_…` alias |
| G | 匹配页 | 保留，定位为「补全 / 待处理」；「更新信息」扩到 JS 源 |

### 15.3 统一 id 规则（`unifiedDownloadIdFor`）

| 源 | 统一 sourceKey | 统一 download id | 依据（本应用原生规则） |
|---|---|---|---|
| JS 源（ven `custom_<key>` → 归一） | `custom_js_<jsKey>`（原大小写） | `js_<sha256('custom_js_<jsKey>:<comicId>')>` | `OnlineDownloadManager.jsDownloadId` → `JsComicIdentity.downloadId`（`online_download_manager.dart:1991`） |
| nhentai | `nhentai` | `nhentai<comicId>` | `online_download_manager.dart:282` |
| jm | `jm` | `jm<comicId>` | `:278` |
| ehentai | `ehentai` | gallery id `<gid>-<token>`（`getGalleryId(link)`） | `:280` |
| picacg | `picacg` | `<comicId>`（数字） | default `_comic!.id`（`:293`） |
| pixiv | `pixiv` | `pixiv<comicId>` | `:286` |
| komiic | `komiic` | `komiic<comicId>` | `:291` |
| 其它（hitomi/htManga/未知） | — | **不归一**（本应用无内置实现） | 保持 `venera_…` 等匹配 |

**纯函数** `String? unifiedDownloadIdFor(String sourceKey, String comicId)`：
- sourceKey 归一：剥 `custom_` / `custom_js_`、内置小写、JS jsKey 保留原大小写；
- comicId 为空 / 非法（含 `/` 等）→ null；
- 输出必须与本应用原生下载 id 同形（上表依据）；**逐源单测**，含「venera 的 comicId 形态 → 统一 id」样例（NH 数字、JM 数字、EH 链接、picacg 数字、JS 任意 id）。

### 15.4 线索与「归一」的产出

`buildVeneraCoverageIndex(package)` 已产三类线索（收藏夹 / 历史 / 图片收藏）→ `VeneraCoveredItem{sourceKey, comicId, title, favorite*, author, tags, coverPath, origin}`。

**归一条件**（全部满足）：
1. 目录名命中线索（`matchVeneraDirectory`）；
2. **归一后完全一致**（A2）：`veneraDirectoryName(hit.title) == veneraDirectoryName(目录名)`（`(1)` 后缀回退命中的不算「一致」→ 只当线索）；
3. `unifiedDownloadIdFor(hit.sourceKey, hit.comicId)` 非 null；
4. 该统一 id 在本轮未分配给别的目录（否则按 B3 跳）。

**归一产出**（写进 staging download 行 json）：
- `id` = 统一 id（不再 `venera_<sha1>`）
- `sourceKey` = 统一 sourceKey（JS `custom_js_<key>`；内置小写）
- `comicId`、`title`（`hit.title` 非空用 hit，否则目录名）
- `tags` = `sanitizeFavoriteTags(hit.tags)`；`author` = `hit.author`；`cover` = `hit.coverPath`
- `sourceName` = 显示名；`pageCount`/`uploader`/`sourceTime` 无 → 留给「更新信息」
- `chapters`/`downloadedEps` 用单章默认
- 原始 id（`venera_<sha1>`）只在日志里记，不入库（F 不保留 alias）

**不归一**（保持 `venera_<sha1>`、`sourceKey=venera_import`、tags 空）：无线索 / 线索命中但 id 生成失败 / 命中冲突 / 标题非完全一致。这些继续走匹配；匹配成功后是否需要把 id 改成统一 id —— **要**（`匹配成功 → 写回 + 若可归一 → 改 id + 搬`，见 15.5）。

### 15.5 「搬一条」= 目录 + 行 + 索引（move）

**一条** = 一个作品目录 `venera 暂存根/<dir>` + staging download.db 里它那一行 + 匹配表/线索里引用它的部分。

路径：`venera 暂存根/<dir>` → `<本应用下载目录>/<dir>`；行：staging 行 → 本应用 `download.db`（同统一 id）。

**单条流程（可重入）**
1. **源**：确认源目录存在；确认本应用下载根存在（没有就建）；**`.nomedia` 检查**（两处，没有就补）。
2. **目标预检**：目标目录不存在、本应用 download.db 无同 id 行；已存在 → **跳过 + 告警**（B3）。
3. **搬文件**：
   - **整目录 rename 快路径**：同卷 + 目标空 + 无 pending 时可 rename（复用 `download_directory_migration` 的整目录 rename 思路/准入）；
   - 否则走**快速拷贝 + 校验 + 删源**：复用 `download_directory_migration` 的 fast copy 内核（4 worker 按目录分散、`__picakeep_partial__` 暂存名、复制双判 `writtenBytes>=size && 长度匹配`、删源前 `syncCopiedDataToDisk`）；
   - 复用其 **`DownloadMigrationProgress` 口径**：`total`/`completed` 都是**文件数**。
4. **写行**：把统一 id 的 download 行 upsert 进本应用 `download.db`（`id/title/time/directory/size/json`；`directory` 用相对目录名）。先写目标库、再删 staging 行。
5. **提交**：文件校验通过 → 删 staging 行 → 删源目录（move）→ 记「已搬」。
6. **失败**：保留源、删已写目标（或 mark partial）、记失败条目（可重试）。

**幂等 / 重跑**：已搬的（staging 无行）→ 跳过。**取消**：已搬的保留，未搬的留在源。**同 id 两条目录**：第一条搬，其余跳过 + 告警。

### 15.6 撞车（B3：跳过 + 一条告警）

- 目标目录已存在 / 目标库已有同 id 行 → 跳过，不覆盖；汇总告警「已跳过 N 条：本应用下载目录已有同作品」。
- 本轮不做「覆盖/改名/合并」；后续再说。

### 15.7 进度 UI（不卡、可取消、离页继续、续跑）

- **模型**（复用 `DownloadMigrationProgress` 口径）：`total`（文件数）、`completed`、当前条目名、当前文件、`failed`、`skipped`、字节/速度。
- **独立页面**：从「已匹配」页「全部搬到本应用下载目录」进入；进度条 + `已完成 / 总数` + 当前条目 + 失败/跳过计数 + 「取消」；结束给汇总（搬了 N / 跳过 M / 失败 K）。
- **不卡主线程**：重 IO 放后台 isolate（复用 `runMigrationIo` / `download_directory_migration` 的通行做法）；进度经节流（≥100ms）上报；页面只订阅。
- **离页继续**：控制器放 app 级单例（如 `VeneraMoveController.instance`），页面只是订阅者；跑完/失败给 SnackBar 或通知。
- **重启续跑**：持久化 pending（未搬/失败/已搬清单）；进入页面或启动时发现 pending → 提示「继续上次未完成的搬迁」。
- **取消**：停止派发新文件；当前文件做完即停；已搬保留。

### 15.8 `.nomedia`

- 位置：`venera_import_staging_root`（ven 下载根）与 本应用下载目录（`settings[22]`）。
- 时机：引导里选定目录后、导入建暂存库时、搬前 —— 检查 `File(p.join(root, kNoMediaFileName)).existsSync()`，没有就写空文件。
- 复用常量 `kNoMediaFileName = '.nomedia'`（`download_directory_migration.dart:34`）。
- **不加开关 UI**；已有 `download_root_media_visible` 开关只对本应用目录有效（用户 E2 决定）。
- 失败不阻断（记 warning）。

### 15.9 引导里的三选

- 在 venera 引导里（「已下载清单」/ 下载目录之后）加入：**搬 / 不搬 / 以后再说（=不搬）**。
- 选「搬」时提示：「搬到本应用下载目录后，venera 原应用里将不再显示这些已下载条目（可能显示为空白）」。
- 选择记 prefs；选「搬」→ 导入完成后自动跑同一套搬迁控制器（也可在已匹配页再点）。
- 与既有 `veneraMode`（dataOnly / withDownloadDir）并存：选「搬」隐含要处理下载目录。

### 15.10 任务拆分（T1–T9）

| 任务 | 内容 | 验收 |
|---|---|---|
| **T1** | `unifiedDownloadIdFor` 纯函数 + 逐源单测（JS/内置/hitomi-未知不归一） | 单测；与本应用原生下载 id 逐源对照 |
| **T2** | 导入时归一：`VeneraImportStaging.build` 的 hit 分支用统一 id/sourceKey/tags/author/cover；`venera_import_marks` id 同步；不归一条件 | 单测：命中→统一 id；未命中→venera_；`(1)` 回退不归一；同 id 冲突处理 |
| **T3** | 收藏 type 口径统一（JS → `custom_js_<key>` hash；已修 fromDownloaded 身份）+ 与归一行的 `candidateDownloadIds` 对齐 | 单测 |
| **T4** | `.nomedia` 护栏（两目录，选定后/导入/搬前） | 单测 |
| **T5** | 搬迁引擎 + 控制器：单条搬（rename 快路径 / fast copy+校验+删源）、撞车跳过+告警、幂等、取消、pending | 单测 + 真实临时目录集成 |
| **T6** | 进度 UI 页 + 订阅 + 离页继续 + 续跑 | widget 测试 |
| **T7** | 入口：已匹配页「全部搬」+ 行内「搬这一条」+ 引导三选 + 提示 | widget 测试 |
| **T8** | 匹配页定位「补全 / 待处理」；更新信息扩 JS 源；匹配成功后若可归一 → 改 id + 可搬 | 测试 |
| **T9** | 文档 + 真机清单（待办） | — |

**实施顺序**：T1 → T2 → T3 → T4 → T5 → T6/T7 → T8 → T9。

### 15.11 风险

- **误配**：标题归一「完全一致」也可能同名不同作（同名作品少见）；只记日志不报错，可重新导入。
- **JS 源未装**：归一后 sourceKey 是 `custom_js_<key>` 但 JS 源没装 → `ComicSource.find` 找不到；与 JS 自下一样（无在线详情），源装上即可。
- **ehentai 的 comicId 形态**（链接 / gid-token）：`getGalleryId` 归一一遍，拿不到 → 不归一。
- **搬文件失败**：move 只在双判校验通过后删源；失败保留源。
- **同名目录/同 id 撞车**：跳过 + 告警（B3）。
- **不迁移老数据**：旧 `venera_…` 行仍按 §14 兼容逻辑可用（用户会重导）。

### 15.12 测试与验收

- 自动化：T1–T8 各步单测/集成/ widget 测试；`dart analyze lib` → 0。
- 真机（待办）：
  1. 引导选「搬」→ 导入后条目出现在本应用下载目录、id 为统一 id（`js_…`/`nhentai…`）、在线详情可开（R18 时降级 JS）、标签有、翻译有、已下载徽标在；
  2. 引导选「不搬」→ 行为同 §14（venera 行），在线详情候选链可用；
  3. 「已匹配」页「全部搬到本应用下载目录」→ 进度页不卡、可取消；搬完本应用下载页出现条目；原 venera 那边淡出；
  4. 撞车：目标已有同作品 → 跳过 + 告警；
  5. 两目录都有 `.nomedia`；
  6. 取消/离页/重启续跑正常。

### 15.13 执行记录：T1/T2（2026-12-22）

- 问题：§15 大改前两步——「venera 口径 `(sourceKey, comicId)` → 本应用统一下载 id」缺一个与原生下载 id 逐源同形的纯函数；`VeneraImportStaging.build` 命中线索时仍写 `venera_<sha1>`、旧口径 sourceKey，归一条件与冲突规则无处落地。另：旧 staging 库 / 旧 match DB 重导时，旧 `venera_` download/marks 行与旧 match entry 会残留，与新建的统一 entry 并存（详见下「重导收口」）。
- 方案：新增 `lib/foundation/venera_unified_identity.dart`（T1）；`VeneraImportStaging.build` 满足「标题归一后完全一致 + 统一 id 可生成 + 本轮未占用」时写统一 id / 统一 sourceKey / tags / author / cover，冲突记 warning 并保留 `venera_` 行（T2）；另加同目录旧行清理 + `venera_match_sync._readReality` 最小改动做重导收口（经 lead 同意）。
- 验收：T1 逐源单测；T2 单测（命中→统一 id、未命中→`venera_`、`(1)` 回退不归一、同 id 冲突后一条不归一、重导替换）；`dart analyze lib` → 0；相关回归通过。实测见下。

**T1 `unifiedDownloadIdFor`（`lib/foundation/venera_unified_identity.dart`，新增）**

- `String? unifiedSourceKeyForVeneraSourceKey(String sourceKey)`：内置 6 源（大小写不敏感）→ 小写；`custom_js_<jsKey>` 原样（保留大小写）；`custom_<jsKey>` → `custom_js_<jsKey>`；其它 / 空 → null。
- `String? unifiedDownloadIdFor(String sourceKey, String comicId)`（逐源对齐原生下载 id）：
  - JS：`JsComicIdentity(custom_js_<jsKey>, comicId).downloadId`（= `js_<sha256('custom_js_<jsKey>:<comicId>')>`）；**JS comicId 不拒绝 `/`**（`JsComicIdentity` 明文允许完整 URL，原生 `jsDownloadId` 同形哈希；拒绝会与原生分叉）。
  - jm / nhentai / pixiv：先拒 `/`、`\`、空白，再复用 `favorite_source_id.dart` 的 `extractJmNumericId` / `extractNhentaiNumericId` / `extractPixivNumericId`（裸数字与 `jm123` 历史前缀等价），拼 `jm` / `nhentai` / `pixiv` 前缀。
  - picacg：裸 id（trim；非空、无 `/` `\` 空白；数字或 24 位 ObjectId 原样）；komiic：`komiic<id>`（同上合法性）。
  - ehentai：`getGalleryId(comicId)`（输入可为画廊链接或 `gid-token`）→ 结果必须匹配 `^\d+-[a-z0-9]+$` 才返回，否则 null（防把未识别的链接 / 任意串当 id）。
  - 其它源（hitomi / htManga / 未知 / 声明式）/ 空 / 非法 → null。
  - 依赖方向：`get_gallery_id.dart` 纯函数、无 import；`foundation → network` 是本仓既有方向（`online_download_manager` / `ai_cover_loader` 同）。
- 说明：`custom_<key>_2`（类型哈希碰撞回退形态）**不剥离**——纯函数不知道哪个 JS 源已安装，无法区分「源 key 本身以 `_2` 结尾」与「碰撞回退」；按字面拼装，这类（概率极低）线索可能拼出 `custom_js_<key>_2` 与实际安装源不一致，见「遗留」。

**T2 `VeneraImportStaging.build` 导入时归一（`lib/foundation/venera_import_staging.dart`）**

- 条件（全部满足）：`hit != null`；`veneraDirectoryName(hit.title) == veneraDirectoryName(目录名)`（`(1)` / ` (1)` 后缀回退命中不算）；`unifiedSourceKeyForVeneraSourceKey` 与 `unifiedDownloadIdFor` 均非 null；统一 id 本轮未被先处理的目录占用（目录按名排序，第一条归一，其余不归一 + warning + 统计）。
- 归一行：`download.id` = 统一 id；`download.title` / `directory` 仍目录名；json：`sourceKey` = 统一 sourceKey、`sourceName` 同统一 sourceKey、`comicId` = `hit.comicId.trim()`、`name` = `hit.title`（非空，否则目录名）、`tags` = 清洗后的 `hit.tags`、`subTitle` = `hit.author`（空则 `''`）、`cover` = `hit.coverPath`（非空才写键）、`time` / `comicSize` 仍 mtime / size、`downloadedEps=[]` / `chapters={}`；marks：`id` 同统一 id、`covered=1`、`source_key` = 统一 sourceKey、`comic_id`、`title` = 目录名。
- 不归一（未命中 / `(1)` 回退 / 源不可归一 / 统一 id 冲突 / 标题不一致）：`id` = `venera_<sha1>`；json `sourceKey='venera_import'`、`comicId=''`、`tags=[]`、`subTitle=''`、无 `cover`；marks 仍 `covered=1` + 命中旧口径 `source_key`/`comic_id`（供 §14 匹配队列，匹配逻辑未改）。
  - ⚠️ 行为变化：§14.19 原来「只要有 hit 就写 hit.tags」；T2 起**只有归一行**写 tags / author / cover，未归一行统一回到 §15.4 的 venera 形状（线索只进 marks）——`(1)` 回退行的下载卡片标签因此延后到匹配写回。
- 统计：`VeneraStagingResult` 新增 `normalized`、`normalizationConflicts`（构造参数默认 0，既有调用 / 测试构造不破）；冲突另汇总一条 `warnings`（含目录名、占用者、统一 id，复用 `_previewList` 截断）；`covered` 语义不变（含未归一命中），`uncovered = total - covered`。
- 重导收口（a，经 lead 同意）：每个现存目录先删「同 `directory` / `title` 且 `id` 不同」的旧 download / marks 行（旧 `venera_<sha1>` 或线索变化前的旧统一 id；归一线索消失时也替换），整轮无条件执行、重复构建（id 相同）不删行，幂等；同目录名在本根下唯一，按目录名删不误伤别的目录。

**下游：`venera_match_sync._readReality` 最小改动（b，经 lead 同意）**

- 原目录扫描无条件 `ids.add(workIdForDirectory(name))` → 归一后旧 `venera_<sha1>` 的 match entry 永远被判「目录还在」而删不掉，与新建统一 entry 并存（标 `js_…` 与 `venera_…` 在 `downloadRowPriority` 同分，旧行还可能抢先显示）。改为：先收集 download 表已有行的目录名（`directory` 列；空回退 `title` 列），扫描到该目录时不再补 raw id；无 download 行的目录仍补（保留 M4 兜底）。
- 效果：带线索重导后旧 `venera_` entry（含 matched / manual）被对账删除、新统一 entry 建立；线索消失重导时旧统一 entry 被删、`venera_` entry 重建。同步 / 回放 / 三档语义不变。

**实测（2026-12-22）**

- `dart analyze lib` → **No issues found!**；改动的 4 个测试文件 `dart analyze` → **No issues found!**。
- 新增 / 加强测试（全过）：
  - `test/venera_unified_identity_test.dart`（新）**19 通过**：sourceKey 归一（内置大小写 / 旧口径 / 统一口径 / 空未知）；逐源 id（NH/JM/Pixiv/Komiic/Picacg/EH 链接与 gid-token）；JS `custom_wnacg` 与 `JsComicIdentity` 同式（crypto 独立算）、保留大小写、URL id；空 / 非法（`/`、空白、非数字、EH 非画廊）→ null；未知源 / hitomi / htManga → null。
  - `test/venera_import_staging_normalized_test.dart`（新）**9 通过**：命中归一（id/sourceKey/name/tags/subTitle/cover、`CustomDownloadedItem` 可读回、marks 同 id）；旧口径 `custom_wnacg` → `custom_js_wnacg` + jsDownloadId；未命中保持 venera_ 全空；`(1)` / ` (1)` 回退不归一（仍 covered 线索 + 旧 marks）；同统一 id 冲突（第一条归一、后一条不归一 + warning 内容）；未知源 hitomi 命中不归一；`name` 优先 hit.title（含 `?`→空格归一一致）与空标题回退目录名；重复构建幂等；重导旧行替换（旧 venera_ → 统一 → 线索消失回 venera_）。
  - `test/venera_import_staging_tags_test.dart`（加强）：命中行 id 断言 `nhentai687575`、未覆盖行 id 断言 `venera_<sha1>`；原 3 条全过。
  - `test/venera_match_sync_test.dart`：`firstSync` 甲改用统一 id `jm350234`（新增 marks 键断言：有 `jm350234`、无 `rawIdA`），`firstSyncUncovered` 保留 raw id；新增「T2 重导」2 条（旧 venera_ matched entry → 重导后 removed=1 + 新统一 covered entry；线索消失 → 旧统一 entry 被删、venera_ entry 重建）；**29 通过**。
- 回归：`flutter test --no-pub` 跑 `test/venera_*_test.dart`（20 文件，含新增 2 个）+ `test/import_guide_test.dart` → **364 通过 / 0 失败**（page / runner / writer / store / search / source_key / precheck / manual_specify_page / manual_download_list* / download_list / import_service / import_matcher / type_mapping / staging_source / badge / import_guide 全绿）。
- 未联网 / 未 build-run / 未 `dart format` / 未 `git commit` / 未改 pubspec / 未改 `ai/**`、`online_detail_*`、`local_favorites.dart`；`venera_match_*` 仅 `venera_match_sync._readReality`（上，经同意）。

**改动文件**

`lib/foundation/venera_unified_identity.dart`（新）、`lib/foundation/venera_import_staging.dart`、`lib/foundation/venera_match_sync.dart`（`_readReality` 最小改动，经 lead 同意）、`test/venera_unified_identity_test.dart`（新）、`test/venera_import_staging_normalized_test.dart`（新）、`test/venera_import_staging_tags_test.dart`、`test/venera_match_sync_test.dart`、本文档 89 §15.13。

**遗留 / 风险**

- **真机未验**：T2 归一后的条目在已下载页 / 本地详情 / 在线详情 / 更新信息 / 收藏徽标 / 匹配页的表现需真机（与 T3–T8 一起验）；本轮仅自动化。
- **`sourceName` 仍非人类显示名**：按现行 `_downloadJson` 口径写「与统一 sourceKey 同源」（内置 `jm` / `nhentai`…、JS `custom_js_<key>`），未接 `ComicSource.find` 显示名（避免 staging 依赖源注册表）；若 UI 需要中文源名（禁漫 / E-Hentai 等），留给后续任务或在调用侧映射。
- **`custom_<key>_2`**：见 T1 说明；碰撞回退形态的线索会被拼成 `custom_js_<key>_2`，与真实安装的 `custom_js_<key>` 可能对不上（概率极低）。如后续要收口，需带「已安装」信息用 `resolveVeneraDetailSourceKey` 判定。
- **未归一命中行不再有 tags / author / cover**：`(1)` 回退行等要等匹配成功写回（§14.19 的「命中就写 tags」被 §15.4 取代）；若希望回退行保留收藏 tags 可再议（改动仅一处三元判断）。
- **旧注释未同步（不在本轮允许改的文件）**：`download_page.dart:291-299`、`venera_import_marker.dart:46-49`、`venera_match_store.dart:8-9/281`、`local_library_scan.dart:31`、`local_favorites.dart:131-132` 仍写「暂存行主键 = `venera_<sha1>`」；**行为**按行实际 id 工作（`item.id` / `originalId` / marks key），仅注释陈旧；T3 对齐候选下载 id 时一并更新。
- **未重导的旧库**：仍按 §14 兼容可用（F 不迁）；重导一次即按新口径收口（旧 download/marks 行替换、旧 match entry 下次 sync 删除）。

### 15.14 执行记录：T3 收藏 type 口径 + T4 `.nomedia` 护栏（2026-12-22）

**T3 收藏 type 口径统一**
- `user_data_transfer_venera.dart` `_mapVeneraType`：非内置源的 type 由 `'custom_<key>'.hashCode` → **`'custom_js_<key>'.hashCode`**（与 JS 自下载、归一后下载行对齐：`candidateDownloadIds` → `JsComicIdentity('custom_js_<key>', comicId).downloadId` 直接命中统一 id）。撞已占用枚举值回退 `custom_js_<key>_2`。
- `VeneraTypeMapping.sourceKey` **仍返回旧口径 `custom_<key>`**：覆盖线索 / 匹配基线 / 来源索引登记按旧口径解析（`unifiedDownloadIdFor` 两种前缀都接受）。
- 兼容：旧收藏（`custom_<key>` hash）不迁移（用户重导）。EH 完整链接 target 的收藏经写回键 `pk-fav-wb::ehentai::<link>` 命中归一行（T2 归一 json.comicId = 链接）。
- 更新测试：`venera_type_mapping_test`、`venera_import_matcher_test`、`venera_import_service_test`。

**T4 `.nomedia` 护栏**
- 新 `lib/foundation/no_media_guard.dart`：`ensureNoMediaInRootSync(root)` / `ensureNoMediaInRoot(root)`（目录不存在→false 不建；已有不动；没有→写空文件；失败 false）。
- `import_guide_page._importDownloadDirectory` 在选定目录后对 **venera 下载根（_sourceDir）+ 本应用下载目录（_targetDir）** 各调一次（只对存在的目录；写不进记 warning、不阻断导入）。不加开关 UI；`download_root_media_visible` 仍只管本应用目录。
- 测试：`no_media_guard_test`（5）；`import_guide_test` 新增 widget 测试（真实临时目录：target 已有 `.nomedia` 保持原样、source 补上、其它文件不动）。
- **踩坑**：`testWidgets` 的 FakeAsync 里 `await Directory.exists()/createTemp()` 等真实异步 IO **不会完成** → 测试挂死。helper 同时给 sync 版；guide 调用用 sync；widget 测试建目录/清理/断言全用 sync API。

**实测**：`dart analyze lib` 0；`venera_*` + `import_guide_test` + `no_media_guard_test` 共 370 通过。
**遗留**：T5 搬前还要再调一次（届时接上）；「初次选定」在「执行导入」时调（效果 = 确定目录后）。

### 15.15 执行记录：T5 搬迁引擎 + 控制器（2026-12-22）

- 问题：§15.4/§15.5 的统一下载行（id = `nhentai<id>` / `jm<id>` / `js_<hash>` …）只写进了 venera 暂存库，条目仍躺在 venera 暂存根，本应用下载目录 / 下载页看不到；需要「搬一条」（目录 + download 行 + 覆盖标记一起 move 进本应用下载根）与不卡、可取消、可续跑的 app 级控制器，供 T6/T7 UI 订阅。
- 方案：新增 `lib/foundation/venera_move.dart`（`VeneraMoveEngine` 单条/批量、结果与进度模型、可搬/目录名纯函数）、`lib/foundation/venera_move_pending.dart`（续跑记录 + prefs 键 `venera_move_pending`）、`lib/foundation/venera_move_controller.dart`（`VeneraMoveController.instance` 单例）；不碰 UI。
- 验收：`dart analyze lib` → 0；新增 `test/venera_move_test.dart`（20）与 `test/venera_move_controller_test.dart`（21）；`venera_*_test.dart` + `import_guide_test` + `no_media_guard_test` 全批 411 通过；`download_directory_nomedia_test` + `download_directory_whole_rename_test` 26 通过。真机未验（见遗留）。

**引擎（`venera_move.dart`）**

- **可搬口径** `isMovableVeneraStagingRow(id, jsonText)`：`id` 非 `venera_` 开头（T2 写的统一 id 行），或 `unifiedDownloadIdFor(json.sourceKey, json.comicId) == id`；未归一 `venera_` 行不搬、留在暂存根（B1）。`isSafeVeneraMoveDirectoryName`：目录名必须是单段名（无 `/` `\` NUL、非 `.`/`..`、非 partial 残留名），否则不搬。
- **待搬清单** `listMovableEntries()`：只读（`OpenMode.readOnly`，不建库、不写 `.nomedia`），只列「可搬 + 目录名合法 + 源目录存在」；`moveAll` 以它为清单（按 staging `download` 表 rowid 顺序）。
- **单条流程（幂等、可重入）** `_moveEntry`：
  1. 预检：源目录存在；目标根不存在就建；两处根 `ensureNoMediaInRootSync`（T4 `no_media_guard.dart`；写不进只记 warnings）。
  2. 撞车（B3）：目标目录已存在 / 本应用库已有同 id 或同 `directory` 行 → skipped（`reason` 记明），**不动源**、不覆盖目标。
  3. 搬文件：
     - **整目录 rename 快路径**：`retryWindowsRename(Directory(source).rename(target))`；搬前 `_snapshotTree(source)`、搬后 `_snapshotTree(target)` 复核（相对路径 + 大小 + 目录集合），复核不过尝试 rename 回源并记 failed；
     - rename 失败（跨卷等）→ **copy 路径**：`runFastCopy(sourceRoot: 源目录, targetRoot: stagingPathFor(目标目录))`（复用 4 worker / 按目录分散 / 单文件双判内核；暂存名 `.__picakeep_partial__` / `.pk_partial_<hash>`，本地库扫描会排除）；再独立 `_snapshotTree` 校验；通过才 `rename(partial → 最终目录)`，随后 `syncCopiedDataToDisk(force: true)`（删源前唯一能发现写回失败的地方，与 `download_directory_migration` 同一次序）；不通过 / 异常 → 删 partial / 目标，源保留。
  4. **写本应用下载行**：`PixivLibrary.openDownloads(targetRoot)`，`BEGIN IMMEDIATE` 内复查 `id` / `directory` 撞车后 `INSERT INTO download(id, title, subtitle, time, directory, size, json)`（不是 `OR REPLACE`；撞车 → skipped）；`id/title/subtitle/time/directory/size/json` 与 staging 行**逐列原值**，`directory` 用相对目录名。
  5. **删暂存行**：同一事务删 `download` 行 + `venera_import_marks` 同 id 行（表不存在则只删 download）。一起删的原因：mark 行按统一 id 存，留着会让已下载页给刚搬来的统一行挂「-缺」后缀，也会让匹配同步当成暂存还在的条目。
  6. **删源目录**（move 提交点）：copy 路径删源；删源失败**只记 warning 并仍算 moved**（此时目标文件与两处行都已完整；回滚会删掉唯一完整副本；暂存行已删，重跑不会重复搬，只提示手动清理）。
  7. 失败回滚：写行失败 / 删暂存行失败 / 校验失败 → 删目标行 + 回滚文件（rename 路径 rename 回源；copy 路径删目标目录 / partial）→ 源、暂存行与 marks 原样；回滚失败写进 reason / warnings（数据仍在目标）。
  - 顺序总结：**文件就位 → 写目标行 → 删暂存行（提交） → 删源（清理）**。崩溃窗口与幂等：暂存行还在就还会重列；目标在就撞车 skip。
- **取消**：`moveAll(shouldStop)` 只在**条目边界**（每条开始前）检查；当前条目做完再停；不把 `shouldStop` 传进 `runFastCopy`（半途取消会回滚整条白搬）。结果 `stopped=true`、`entries` 只含已处理、`remainingIds` 为未处理 id。
- **结果 / 进度**：
  - `VeneraMoveEntryResult{id,name,status(moved/skipped/failed),reason,viaRename,files,bytes}`；
  - `VeneraMoveResult{entries,totalEntries,stopped,warnings,remainingIds}` + getters `moved/skipped/failed`、`movedNames/skippedNames/failedNames`、`failures`、`failedIds`、`success`；
  - `VeneraMoveProgress{totalEntries,doneEntries,movedEntries,skippedEntries,failedEntries,currentEntry,entryIndex(1-based),currentFile,totalFiles,doneFiles,totalBytes,doneBytes}` + `fraction/currentEntryFraction/isComplete`；条目开始 / 结束必发，复制中按 `progressIntervalMs`（默认 100ms）节流；回调异常不影响搬迁；空清单发一帧 0/0。条目口径（条数）与文件/字节口径（当前条目）并存，与 `DownloadMigrationProgress` 的「文件数只管进度条、条目数管续跑」同一思路。
  - 撞车汇总 warning：`已跳过 N 条：本应用下载目录已有同作品或同名目录（…）`。
  - 诊断 seam：`VeneraMoveHooks(beforeStep: …)` + `VeneraMoveSteps` 常量（测试注入失败点；生产不设置）；打开库前调 `ensureVeneraStagingSqliteLibrary`（Windows `sqlite3.dll`）。
- **入口**：`moveAll({onProgress, shouldStop})`、`moveById(id)`（行内「搬这一条」；不存在 / 未归一 / 非法目录 / 源缺失 → failed 带原因）、`moveEntry(entry)`；构造校验两根基空 / 相同 / 互相嵌套 → `ArgumentError`；`moveAll` 对「准备目标根失败」逐条 failed（不抛）。

**控制器（`venera_move_controller.dart`）**

- `VeneraMoveController extends ChangeNotifier`，`VeneraMoveController.instance` app 级单例；页面只订阅。
- 状态 `VeneraMoveStatus{idle,running,done,cancelled,error}`；`isRunning`、`isCancelling`、`isBusy`、`progress`、`result`、`errorMessage`、`pending`、`hasPending`。
- `start({stagingRoot, targetRoot})`：解析根（默认 `readVeneraStagingRoot()` + `resolvedDownloadRoot(configured: appdata.settings[22])`）；开始前 `listMovableEntries()` 把全部待搬 id 写 pending；`moveAll(onProgress: 通知, shouldStop: () => _cancelRequested)`；结束 pending = 失败 id + 取消剩余 id（已搬 / 已跳过销账；无待办清键）；`stopped → cancelled`、有失败条目仍 `done`（看 `result.failed`）；启动配置缺失 / 根非法 / 引擎抛错 → `error` + `errorMessage`（返回空结果）。
- `cancel()`：置停止标志并 `notifyListeners`（`isCancelling`）；引擎在条目边界停；重复调用幂等。
- `refreshPending()`：读 prefs 刷新 `pending/hasPending`（**运行中不覆盖内存态**）；`clearPending()`：清内存与 prefs（不删文件；运行中不生效）。**不自动启动**：启动 / 进页是否提示或续跑由 T6/T7 用 `hasPending` 决定；`start()` 重跑幂等，不依赖 pending 清单。
- `moveOne(id)`：单条「搬这一条」，不进批量进度；批量进行中拒绝（failed reason）；成功 / 跳过时把该 id 从 pending 的两个清单销账；不改批量 status。
- 防重入：`start()` 在 running / 单条进行中直接返回上一轮结果（不启第二轮）。
- pending 记录 `VeneraMovePending{schema:1, stagingRoot, targetRoot, pendingIds, failedIds, updatedAt}`；prefs 键 **`venera_move_pending`**（`kVeneraMovePendingPrefsKey`）；读损坏 / 缺根 / 无 id → null；id 去空去重保序；`pendingIds` = 未完成（失败 + 取消剩余），`failedIds` 是上次失败且**尚未搬走**的子集（UI 可区分）。

**顺带补：本地库扫描识别 `.pk_partial_` 短前缀（T5 发现，1 行逻辑 + 用例）**

- 问题：`local_library_scan._isMigrationArtifactName` 只排除 `*.__picakeep_partial__` 后缀，不认超长名字用的 `.pk_partial_<hash>` 短前缀。db 驱动路径不受影响（T5 不给暂存目录写行），但**无 `download.db` 的目录回退模式**会把复制窗口里的 `.pk_partial_*` 暂存目录列成作品。`download_directory_migration` 的短名前缀本来就有同样的漏网，T5 的 copy 路径与它共用 `stagingPathFor`，因此顺手补上。
- 改法：`_isMigrationArtifactName` 加 `name.startsWith(kDownloadMigrationShortPartialPrefix)`（`local_library.dart` 的 import `show` 同步加常量）；`local_library_scan_migration_artifacts_test` 的目录回退与 db 驱动两个用例各加一条 `.pk_partial_<hash>` 断言。

**改动文件**：`lib/foundation/venera_move.dart`（新）、`lib/foundation/venera_move_pending.dart`（新）、`lib/foundation/venera_move_controller.dart`（新）、`test/venera_move_test.dart`（新）、`test/venera_move_controller_test.dart`（新）；顺带 `lib/foundation/local_library.dart`、`lib/foundation/local_library_scan.dart`、`test/local_library_scan_migration_artifacts_test.dart`（上段）；本文档 §15.15。未改 UI / `ai/**` / `online_detail_*` / `pubspec` / `venera_match_*` / `venera_import_*`；未 commit。

**实测（2026-12-22）**

- `dart analyze lib` → **No issues found!**；三个新 lib 文件与两个新测试文件 analyze → 0。
- `test/venera_move_test.dart` **20 通过**：纯函数（可搬口径 / 目录名 / 构造 / progress）；rename 快路径成功（行逐列一致、marks 删、两处 `.nomedia`、进度帧）；list 只读；moveById（成功 / 重复 / 未归一 / 不存在 / 空 id）；未归一不搬；撞车（目录已存在 / 库已有同 id）skip 且不动源与目标；copy 路径复用 `runFastCopy`（`debugFastCopyInvocationCount` 增加）+ 无 partial 残留；copy 后失败、copy 写行失败、删源失败 warning；rename 写行失败回滚回源、afterWriteRow 失败、删暂存行失败回滚；取消（条目边界 / 一开始就停 / 续跑）；幂等。
- `test/venera_move_controller_test.dart` **21 通过**：pending 存取 / parse / copyWith；controller 初始与单例；成功（running→done、进度、监听、pending 清）；目标配置空 / 暂存根未配置 / 空清单 / 根非法 → error 或 done 语义；失败 pending + 重启 `refreshPending` + 重试清空；取消 cancelled + pending 剩余 + 续跑；失败 + 取消组合 pending；`clearPending`；运行中 refresh 不覆盖 + 重入 start；`moveOne` 销账 / 未归一 / 运行中拒绝 / 配置缺失；损坏 db → error；引擎工厂异常 → error；`CustomDownloadedItem.fromJson` 读回。
- 回归：`venera_*_test.dart`（含新增 2 个）+ `import_guide_test` + `no_media_guard_test` **411 通过**；`download_directory_nomedia_test` + `download_directory_whole_rename_test` **26 通过**。
- 顺带修复回归：`local_library_scan_migration_artifacts_test` **3 通过**（新增 `.pk_partial_` 断言）。
- 真机 / 实机未验（不跑 build/run）：两处根 `.nomedia` 生效、大目录复制吞吐、真正跨卷 rename 回退、真实 Windows 锁导致的删源失败等仍待 T6/T7 后真机清单（§15.12）。

**遗留 / 风险**

- **搬运后本应用下载列表刷新**：搬直接写 `download.db` + 目录，没有通知本应用下载页 / 本地库缓存失效；T6/T7 页面进入 / 返回时的刷新由 UI 负责（或后续接入既有本地库刷新通知）。
- **UI 未接**：进度页 / 「搬这一条」/ 引导三选 → T6/T7；真机验证清单 → T9。
- **sync 失败 / rename 复核失败 / 回滚失败**：只用 hook 注入点测了路径；真实 fsync / 写回错误（ENOSPC / EIO）未在真机造。
- **删源失败**（部分删除 / 被占用）：按「已 moved + warning」处理，源目录残留需用户手动清理（暂存行已删，重跑不会重复；目标撞车 skip）。
- **staging 作品目录根级 meta 文件**（`.nomedia` / `download.db*`）：copy 路径按 `runFastCopy` 口径不复制（只搬内容）；rename 路径整目录带过去，无碍。
- **pending 只按 id + 两根**：换根后旧记录是否误提示由 UI 判断（可比对 `pending.stagingRoot/targetRoot`）；`refreshPending()` 不自动对根。
- 未改 `交接待办.md` / `docs/架构/**`（T9 统一收口；T5 边界只允许 89 文档）。

### 15.16 执行记录：T6 进度 UI + T7 入口（2026-12-22）

- 问题：T5 的搬迁引擎 / 控制器已就绪，但没有可订阅的进度页（进度、取消、离页继续、续跑提示、失败 / 跳过明细）；也没有入口 ——「已匹配」页不能发起「全部搬」/「搬这一条」，引导三选未落地；搬完也没有刷新本应用下载 / 本地库与匹配列表（已搬条目仍留在匹配表里）。
- 方案：新增 `lib/pages/venera_move_progress_page.dart`（只订阅 `VeneraMoveController`，整页 `ListenableBuilder`，无同步 IO）；`venera_import_management_page.dart` 加「全部搬到本应用下载目录」+ 确认框 + 行内「搬这一条」+ 运行中横幅 + 搬完刷新；`import_guide_page.dart` 加 withDownloadDir 专属三选步骤与选「搬」后的自动启动；控制器补只读探测 `listMovableEntries` 与 `onDataChanged` 通知（默认 `App.notifyLocalDataChanged`，有搬成才发）；`VeneraMatchStore` 补 `removeEntries`（搬完清匹配表里已搬行）；管理页监听控制器，后台跑完 / 从进度页返回后清行并重新 warm-up 同步刷新列表。
- 验收：`dart analyze lib` → No issues found!；新增 `test/venera_move_progress_page_test.dart`（9）、`test/venera_move_entry_test.dart`（7）；`import_guide_test` 23 → 30、`venera_match_page_test` 38、`venera_move_controller_test` 21 → 25；全批 438 通过 / 0 失败。真机未验（§15.12 清单留 T9）。

**T6 进度页（`lib/pages/venera_move_progress_page.dart`，新增）**

- `VeneraMoveProgressPage({controller})`：`controller` 可注入（为空 `VeneraMoveController.instance`）；`initState` 调 `refreshPending()`（读持久化续跑记录，不自动启动）；整页 `ListenableBuilder(listenable: _controller)`；页面不持有搬迁生命周期、不做任何 IO；`dispose` 不 dispose 控制器。
- 状态机映射（`VeneraMoveStatus`）：
  - `idle`：无 pending → 标题「准备搬到本应用下载目录」+ 说明（只搬已匹配到来源的、是移动不是复制、撞车跳过）+「开始搬」（`venera-move-start`）；有 pending → 标题「上次有未完成的搬迁（N 条）」+ 提示卡（`venera-move-pending`；`failedIds` 非空追加「其中 K 条上次失败」；忽略 `venera-move-clear-pending` 只清提示）+「继续搬（N 条）」（`venera-move-resume`）。**不自动重跑**（`start()` 幂等重扫）。
  - `running`：标题「正在搬到本应用下载目录…」（`isCancelling` →「正在取消搬迁…」）；`LinearProgressIndicator`（`venera-move-progress-bar`，`progress.fraction`；progress 为空 / total ≤ 0 → indeterminate）；「已完成 X / Y 条」「第 i / N 条」；当前条目名（`venera-move-current-entry`）；复制路径下当前文件 + 条目内文件 / 字节进度条（`venera-move-current-file` / `venera-move-entry-progress-bar` / `venera-move-entry-progress-text`）；已搬 / 跳过 / 失败三计数（`venera-move-count-*`）；「取消搬迁」（`venera-move-cancel`，`isCancelling` 时禁用并显示「正在取消…」）；离页提示「离开这个页面不会中断搬迁…」。
  - `done`：标题「搬迁完成」（有失败 →「搬迁完成，有 K 条没搬成」；0 条 →「没有可搬的条目」）；汇总「共 N 条：搬了 X 条 / 跳过 Y 条 / 失败 Z 条」（`venera-move-summary`）；提醒列表（`venera-move-warnings`）；失败明细（`venera-move-failed-<id>`：name + reason）与跳过明细（`venera-move-skipped-<id>`）；全清 →「全部顺利搬完…」（0 条时不显示）；有 pending → 提示卡「还有 N 条没有搬完」+「继续搬（N 条）」+「完成」；无 pending →「完成」（`venera-move-done` → `maybePop`）。
  - `cancelled`：标题「已取消搬迁」；汇总（已处理部分）；有 pending → 提示卡 +「继续搬（N 条）」+「完成」；无 →「完成」。
  - `error`：标题「搬迁出错了」+ `errorMessage`（`venera-move-error` / `venera-move-error-message`）+「重试」（`venera-move-retry` → `start()`）+「返回」（`venera-move-done`）。
- 计数 / 汇总：done / cancelled 取 `controller.result`；running 取 `controller.progress`。明细最多列 60 条，超出显示「还有 N 条未列出」。
- **离页继续**：控制器是 app 级单例；页面 pop 后后台仍跑，再进入按当前 `status` 直接显示（测试覆盖：running 时 pop → 后台完成 → 重进显示「搬迁完成」）。
- **跑完刷新**：控制器在有条目「搬成」（`start()` 结束时 `result.moved > 0` / `moveOne()` 返回 moved）后调用 `onDataChanged`（缺省 `App.notifyLocalDataChanged()`：`localDataVersion` + `App.updater` + `me_page` 刷新，下载页 / 本地库 / 徽标订阅同一套；不额外调 `ComicSource.notifyAvailabilityChanged`）。失败 / 跳过 / 空清单 / 未搬成不发。`onDataChanged` 可注入（测试不碰 App 级监听）。

**T7 入口**

- 控制器小改（T5 边界 + 说明）：
  - `listMovableEntries({stagingRoot, targetRoot})`：只读探测可搬清单（与 `start()` 同源根解析；未配置 / loader 抛错 / 根非法 → 空清单，不抛、不改状态机、不写 pending）。
  - 构造参数 `onDataChanged`（默认 `App.notifyLocalDataChanged`）；`start()` 结束（done / cancelled 且 moved > 0）与 `moveOne()` moved 后各发一次。
- `lib/foundation/venera_match_store.dart`：新增 `removeEntries({rootPath, entryIds})`（一条 `DELETE ... WHERE root_path = ? AND entry_id IN (...)`；只删传入 id，返回删除行数；**不**改 `VeneraMatchRepository` 接口，避免破坏各测试 fake；页面只在 `_repository is VeneraMatchStore` 时调用）。
- 「已匹配」页（`lib/pages/venera_import_management_page.dart`）：
  - 构造新增可注入 `moveController` / `listMovableEntries` / `moveProgressPageBuilder`；`initState` 监听控制器（`_onMoveControllerChanged`：仅状态变化才 `setState`；`running → 结束` 时 `unawaited(_refreshAfterMove())`），`dispose` 移除监听。
  - 每次 `_initialize` / `_reload` 重读可搬清单（`_movableEntries`）；`_actionsLocked` 纳入 `_moveController.isBusy`（搬迁中禁用匹配 / 选夹 / 切档 / 下拉刷新等）；单条搬时 `_busyEntryIds` 走行内 spinner 并禁用「全部搬」。
  - 底部栏：有可搬条目 → `FilledButton.tonalIcon`「全部搬到本应用下载目录（N）」（`venera-move-all`）；没有 → 不显示按钮 + 说明（`venera-move-empty-hint`：「没有可搬的条目：只有已匹配到来源、并且作品目录还在 venera 下载目录里的作品才能搬。」）。**按「有可搬条目」显示，不限定 `matched` 档**：T2 归一条目在 `covered` 档（默认档），只限 matched 档会使默认档看不到入口。
  - `_confirmMoveAll`：`AlertDialog`（`venera-move-all-dialog`）说明是「移动不是复制」、**「搬到本应用下载目录后，venera 原应用里将不再显示这些已下载条目（可能显示为空白）。」**（`venera-move-all-warning`，error 色）、撞车自动跳过、取消保留已搬；按钮「取消」（`venera-move-all-cancel`）/「开始搬」（`venera-move-all-confirm`）。确认后 `unawaited(_moveController.start(stagingRoot: _rootPath))` 再 push 进度页（`moveProgressPageBuilder` 缺省 `VeneraMoveProgressPage(controller: _moveController)`）。
  - 行内「搬这一条」：仅 `_isEntryMovable(entry)`（`entry.entryId` 在可搬清单里）时在 trailing 显示 `TextButton`（`venera-move-row-<entryId>`，文案「搬这一条」）；未归一 `venera_` 行不显示。点击 `_moveOne` → `_moveController.moveOne(id, stagingRoot: _rootPath)`；SnackBar：moved「「name」已搬到本应用下载目录」/ skipped「已跳过「name」：原因」/ failed「「name」没搬成：原因」（异常兜底 failed）。
  - **列表刷新 + 匹配表清理**：`_refreshAfterMove`：moved ids = 本次 `_movedEntryIds` + `controller.result` 的 moved；`VeneraMatchStore.removeEntries` 删匹配行，然后 `_initialize(skipLoading: true)`（重新 warm-up 同步 + 计数 + 条目 + 可搬清单）。被匹配 / 选夹锁住时置 `_moveRefreshPending`，在 `_reload` / `_initialize` 的 finally 中 `_flushPendingMoveRefresh()` 补一次；从进度页返回、后台 `running → 结束` 都会触发。**为什么显式删**：全部搬完时 `venera_import_marks` 被搬空，`VeneraMatchSyncer.syncFromStaging` 的「空快照护栏」会 `skippedEmpty` 只读不删；只靠同步会残留已搬行。
  - 运行中横幅（`venera-move-running-banner`）：「正在把作品搬到本应用下载目录…」+「查看进度」（`venera-move-view-progress` → push 进度页）；离页后台跑完后随刷新收起。
- 引导三选（`lib/pages/settings/import_guide_page.dart`）：
  - 新 `enum VeneraImportMoveChoice { move, keep, later }`；prefs 键 **`venera_import_move_choice`**（`kVeneraImportMoveChoicePrefsKey`，存 `move` / `keep` / `later`）；`saveVeneraImportMoveChoice()` / `loadVeneraImportMoveChoice()`（未知值 / 缺失 → null）。
  - 新步骤 `_ImportGuideStep.veneraMoveChoice`：只在 venera · `withDownloadDir` 时出现在 `veneraTarget` 之后（dataOnly 不出现）；label「是否搬到本应用下载目录」；`_canAdvance` 要求已选，未选时点最后一步「开始导入」被 `_blockingReason` 拦成「请先选择要不要把已下载的作品搬到本应用下载目录」（一选即清错）。换导入类型清空选择；切 dataOnly 时保留原选择（不显示、不阻塞），切回 withDownloadDir 仍可见。
  - 三张单选卡：「搬」（`import-guide-move-move`）/「不搬」（`import-guide-move-keep`）/「以后再说」（`import-guide-move-later`，说明「之后可以在「已匹配」页点「全部搬到本应用下载目录」」）。选「搬」时显示 error 色警示条（`import-guide-move-warning` / `import-guide-move-warning-text`）：**「搬到本应用下载目录后，venera 原应用里将不再显示这些已下载条目（可能显示为空白）。」**；选其它项警示消失。每次改选写 prefs（失败不影响流程）。
  - 执行：`_beginRun` 在结果页状态落定后 `await _maybeStartMoveAfterImport()`：仅 venera · withDownloadDir · `_moveChoice == move` 时 `unawaited(controller.start(stagingRoot: _sourceDir, targetRoot: _targetDir))` 并 push 进度页（`moveProgressPageBuilder` 缺省 `VeneraMoveProgressPage(controller)`；注入 `moveController` 为空用 instance）。`start()` 开头同步置 running → 页面一打开即显示进度；没有可搬条目也进进度页，`start()` 立刻以 0 条结束并显示「没有可搬的条目」。不搬 / 以后再说 → 不启动、不跳页、直接结果页。进度页返回后回到导入结果页（既有「看看匹配进度」保持）。
  - 构造新增可注入 `moveController` / `moveProgressPageBuilder`。
- 引导测试同步：既有 withDownloadDir 流程用例在目标目录步骤后统一经 `_advanceMoveChoiceLater`（先「继续」进三选 → 选「以后再说」→「开始导入」）；原「未选目标目录点开始导入被拦」与「源 / 目标同位置 → 被拦」两条改为断言 target 步 `guide-next` 禁用 + 提示（三选成为最后一步后 target 步不再有 finish 按钮）；360dp + 1.8× 用例顺带覆盖三选页（含选「搬」后的警示条）不溢出。

**实测（2026-12-22）**

- `dart analyze lib` → **No issues found!**；改动的测试文件 `dart analyze` → **No issues found!**。
- 新增 `test/venera_move_progress_page_test.dart` **9 通过**：idle 文案 / 按钮；running（进度条 0 → 0.5、当前条目、计数、取消按钮）→ done 汇总 + `onDataChanged` 1 次；取消（「正在取消…」→ 已取消 + 「还有 1 条没有搬完」+ 继续重扫搬完 + 通知 2 次）；重启 pending 提示 / 不自动跑 / 忽略清 prefs；点「继续搬」；失败 / 跳过明细 + warnings + 继续；空清单「没有可搬的条目」；error + 重试；离页继续（pop 后后台完成，重进看到 done）。
- 新增 `test/venera_move_entry_test.dart` **7 通过**：「全部搬」按钮 / 确认框 move 文案 / 取消不跑 / 确认启动并进进度页 / 返回已匹配行消失 + 根参数传给引擎；无可搬条目无按钮 + 提示 + 行内不显示；「搬这一条」成功 SnackBar + 行消失 + 通知；跳过 / 失败 SnackBar + 行保留；离页继续横幅 + 后台跑完自动刷新收起；`removeEntries` 只删传入 id、返回行数、幂等 / 空参。
- `test/import_guide_test.dart` **30 通过**（原 23 + 新 7：仅数据无三选；三选出现 / 未选拦截 / 选搬警示文案 + prefs `move`/`keep`/`later`；选搬 → 真进度页 → 完成回结果页 + 根传参；不搬 / 以后再说不触发；选搬但无可搬条目仍进进度页显示空态；`loadVeneraImportMoveChoice`）。
- `test/venera_match_page_test.dart` **38 通过**（makePage 默认注入空可搬清单 / fake 进度页；既有匹配、手动选夹、预检等未受影响）；`test/venera_move_controller_test.dart` **25 通过**（原 21 + 新 4：`listMovableEntries` 只读 / 显式根覆盖 / 错误兜底；`onDataChanged` 批量与单条）。
- 回归：`test/venera_*_test.dart`（26 文件，含新增 2 个）+ `import_guide_test` + `no_media_guard_test` → **438 通过 / 0 失败**。
- 未联网 / 未 build-run / 未 `dart format` / 未改 `pubspec` / 未改 `ai/**`、`online_detail_*` / 未 commit。

**改动文件**

`lib/pages/venera_move_progress_page.dart`（新）、`lib/pages/venera_import_management_page.dart`、`lib/pages/settings/import_guide_page.dart`、`lib/foundation/venera_move_controller.dart`（+`listMovableEntries` / `onDataChanged`）、`lib/foundation/venera_match_store.dart`（+`removeEntries`）；`test/venera_move_progress_page_test.dart`（新）、`test/venera_move_entry_test.dart`（新）、`test/import_guide_test.dart`、`test/venera_match_page_test.dart`、`test/venera_move_controller_test.dart`；本文档 §15.16。

**遗留 / 风险**

- **真机未验**：§15.12 真机清单（引导选搬 → 下载页 / 本地库 / 详情可见；离页继续；取消；重启续跑；撞车跳过；`.nomedia`）仍待 T9。
- **入口不限档位**：T2 归一条目在 covered 档（默认档）可搬；T8 匹配成功且改统一 id 后也会自动出现「搬这一条」；未归一行（`venera_`）在 T8 之前没有搬入口。
- **匹配表清理依赖 `VeneraMatchStore.removeEntries`**：`VeneraMatchRepository` 接口未加删除（避免破坏测试 fake）；若 repository 不是 `VeneraMatchStore`（纯 fake），已搬行不会自动从匹配表删除（页面仍按可搬清单更新按钮 / 行内入口）。
- **全部搬完后在别的入口搬空 staging**：`VeneraMatchSyncer.syncFromStaging` 的「marks 空 → skippedEmpty」护栏仍在（`venera_match_sync.dart` 未改）；本页搬迁路径靠 `removeEntries` 清掉，但若将来从别处搬空 staging，已匹配页 warm-up 仍会保留旧匹配行（需后续在同步层收口）。
- **引导选「搬」的根**：用引导里选好的 `_sourceDir` / `_targetDir` 直接传给控制器（不依赖 `settings[22]` 写入时序）；若 `applyDownloadRootFromGuide` 失败，搬迁仍按所选 target 尝试并已有 warning。
- **`pending` 忽略只清提示不删文件**；换根 / 重导后的旧 pending 未按根过滤（既有 T5 语义，UI 原样展示）。
- **后台完成后的已匹配页刷新**由管理页监听控制器完成（`running → 非 running`）；若用户不在管理页（在下载页 / 其它页），本地库 / 下载页靠 `App.notifyLocalDataChanged` 刷新，已匹配页下次打开会 warm-up 重新同步；`removeEntries` 的清理只在管理页触发（若在进度页由引导进入、完成后直接回结果页，已匹配页尚未打开；打开时 warm-up 同步若 marks 为空可能不删 —— 见上条）。

### 15.17 执行记录：T8「更新信息」修复 + JS 源支持（2026-12-22）

- 问题：①真机收藏页点「更新信息」toast「已更新 0 条，2 条更新失败。原因示例：本地记录未找到」——`updateComicInfo*` 的 `false` 同时表示「字段无变化」与「找不到记录」，`updateLocalFavoritesCardInfo` 一律当 failed（匹配写回已把 name/author/tags/cover 写过，再点更新拿到相同详情 → 假失败）。②T2 归一后的 JS 源 / venera 写回内置源行是 `CustomDownloadedItem`（type 恒 other），本地详情页「更新信息」只认旧四源 `DownloadType`，菜单不出现且 `_onUpdateInfo` 无对应分支。
- 方案：①收藏侧改**三态** `LocalFavoriteComicInfoUpdateOutcome{updated, unchanged, notFound}`（`updateComicInfoOutcome` / `updateComicInfoOutcomeAsync` / `updateComicInfoDetailedWithoutNotification`）；旧 `updateComicInfo` 的 bool 语义（true=实际写入）与 `updateComicInfoWithoutNotification` 保持不动（venera 匹配写回等老调用方不受影响）。`unchanged`（记录存在、库内已一致）**算成功/「已是最新」**、不进 failed；只有 `notFound` 才 failed + 首错「本地记录未找到」。②本地详情页新增统一详情路径：`resolveLocalDetailUpdateInfoPlan` 归一出 `(sourceKey, target)` → `fetchOnlineComicDetail` → `UpdateInfoFetchResult.online(OnlineComicDetail)` → `buildUpdatedCustomDownloadedRecord` 写回 download 行元数据；`supportsLocalItemUpdateInfo` 控制菜单可见性（`supportsUpdateInfo(DownloadType)` 与 `supportsVisitOnline` 语义不变）。
- 验收：`dart analyze lib` → **No issues found!**；新测试 29 通过（7 + 22）；指定 5 文件回归 89 通过；相邻回归 8 文件 80 通过 / 1 个**基线**失败（见下）；`local_comic_detail_info_layout_test` 12 通过 / 1 个已知基线失败。

**T8-1 收藏「更新信息」三态（`local_favorites*.dart` + `local_favorite_group_service.dart` + `local_favorites_update.dart`）**

- 新枚举 `LocalFavoriteComicInfoUpdateOutcome { updated, unchanged, notFound }`（`local_favorites.dart`）。
- `updateComicInfoDetailedWithoutNotification`（part，`local_favorites_comics.dart`）：同一段 SQL 读取/写入逻辑改为返回三态；`target`/`type` 为空、夹表不存在、无 `(target,type)` 行 → `notFound`；有行但 4 个字段（name/author/tags/cover_path）均相同 → `unchanged`；有 SET → `updated`。旧 `updateComicInfoWithoutNotification` 改为「`== updated`」的 bool 包装（语义不变）。
- `LocalFavoritesManager.updateComicInfoOutcome`（async）→ `LocalFavoriteGroupService.updateComicInfoOutcomeAsync`：只有 `updated` 才 `_emitAndSync`；`unchanged`/`notFound` 不 emit。旧 `updateComicInfoAsync` 委托三态并 `== updated`。
- `LocalFavoriteUpdateReport` 加 `unchanged`（默认 0，旧构造不破）；`updateLocalFavoritesCardInfo` 三处置换 `manager.updateComicInfoOutcome`：`updated → updated++/anyPersisted`、`unchanged → unchanged++`、`notFound → failed++ + firstError ??= '本地记录未找到'`；`buildLocalFavoriteUpdateSummary`：`updated>0` 出「已更新 N 条」、`unchanged>0` 出「M 条已是最新」；两者都 0 才保留「已更新 0 条」（全 failed 旧口径）；全 unsupported 文案不变。
- `test/local_favorites_update_js_test.dart` 旧断言「第三次（库内已一致）→ failed=1 + 本地记录未找到」改为 `unchanged=1 / failed=0 / firstErrorMessage=null` + 摘要含「已是最新」。
- 新增 `test/local_favorites_update_unchanged_test.dart`（7 通过）：真实库+假 jm 源+注入 DTO——真机场景 2 条已一致 → `updated=0/unchanged=2/failed=0`、摘要「2 条已是最新」无失败/未找到；一条改动一条一致 → `updated=1/unchanged=1`；真找不到（合法 jm 数字 id 不在库）→ `failed=1`+「本地记录未找到」且不新建；`updateComicInfoOutcome` 三态；旧 bool API 语义；摘要全 failed 旧口径 / 更新+已是最新。

**T8-2 本地详情页「更新信息」JS 源（`local_comic_detail_page.dart`）**

- `resolveLocalDetailUpdateInfoPlan(comic, {jsSourceInstalled, sourceEnabled})`（顶层纯函数）：
  - 来源只看 `CustomDownloadedItem.sourceKey`（`CustomDownloadedItem` 直读 / `LocalLibraryComicItem.sourceRowJson` 还原）；内置 6 源大小写不敏感 → 小写；`custom_js_<key>` 原样（保留大小写）；`custom_<key>`（venera 旧口径）→ `resolveVeneraDetailSourceKey`（复用匹配侧，含 `_2` 碰撞回退），要求已装；**已注册的** `custom_<key>` 声明式源 → 不支持；hitomi / htmanga / copy_manga / `venera_import` / 空 → 不支持。
  - 未装 JS 源 / 已停用 / 缺在线 id / EH 非完整链接 → `supported=true` + 可读 `errorMessage`（入口可见、点击提示，不发请求不崩；与在线详情候选链「不悄悄隐藏」同口径）。
  - target：优先 `comicId`（EH 为完整链接）；JS 源**不**拿 `js_<hash>` 下载 id 当作品 id；非 JS 老记录缺 `comicId` 回退 `resolveLocalItemComicSourceId` 剥前缀（`nhentai123`→`123`）；最终 `onlineDetailCanonicalTarget` 校验。
  - `supportsLocalItemUpdateInfo(comic)` = 旧 `supportsUpdateInfo(type)` 或 `plan.supported`；`_showTitleActionsMenu` 的 `showUpdateInfo` 改用它（`supportsUpdateInfo` 本体与 `supportsVisitOnline` 不动，既有断言照过）。Pixiv / Komiic 等 `CustomDownloadedItem` 因内置 6 源同样受益（统一详情本就走它们）。
- `_onUpdateInfo` else 分支（旧四源原生分支不动）：`fetchOnlineComicDetail(sourceKey, target, useCache:false)`（用户主动更新强制新取；成功后按入口默认 `writeCache:true` 且 tags 非空时写缓存）→ 失败用 `errorMessage ?? failureKind.defaultMessage`；`UpdateInfoFetchResult.online(OnlineComicDetail)`。
- 写回：`buildUpdatedCustomDownloadedRecord(existing, detail)`（`buildUpdatedDownloadedRecord` 新增 online 分支）：`name←title`、`subTitle←author`（空→`detail.subTitle`→原值；`CustomDownloadedItem.subTitle` 是作者展示位）、`tags←sanitizeFavoriteTags`（清洗空→原值）、`cover←coverUrl`、`uploader`、`pageCount`（>0）；空字段一律保留原值。结构/身份字段（id/sourceKey/sourceName/comicId/chapters/downloadedEps/comicSize/installationId/width/height/authorId）不动；不写 description（CustomDownloadedItem JSON 无此键）、不以在线章节覆盖本地章节。随后沿用 `_applyUpdateInfoOverwrite` 写 `title/subtitle/json` 三列、刷新 `_comic` 内存态 → 「信息已更新」。
- 测试缝：`LocalComicDetailPage.debugOnlineComicDetailFetcher`（`OnlineComicDetailFetcher?`）与 `debugUpdateSourceDbRowMetadata`（`LocalDetailUpdateInfoWriter?`）；生产 `null` → `TrashManager.instance.updateSourceDbRowMetadata`（widget FakeAsync 下不碰真实 sqlite IO）。
- 新增 `test/local_comic_detail_update_info_js_source_test.dart`（22 通过）：plan 归一（JS/旧口径/`_2`/内置 NH·EH/停用/未装/EH 非链接/缺 comicId/未知/已注册声明式/包装层）；`supportsLocalItemUpdateInfo` 可见性（旧四源不变、JS 未装也可见、未知不可见）；`buildUpdatedCustomDownloadedRecord` 字段/保留/清洗/空值/pageCount/JSON 往返 + `buildUpdatedDownloadedRecord` online 接入；3 条 widget（注入 fetcher+writer）：成功 → fetcher 收到 `(custom_js_jstest, js:custom_js_jstest:work-1)`、写回新 json、提示「信息已更新」；取数失败 → 提示「更新信息失败：网络炸了」不写库；JS 源未装 → 菜单仍可见、点击给可读「未安装」原因、不发请求不写库。

**实测（2026-12-22）**

- `dart analyze lib` → **No issues found!**；新测试 2 个 + 改过的 `local_favorites_update_js_test.dart` analyze → 0。
- 新测试：`local_favorites_update_unchanged_test.dart` **7 通过**；`local_comic_detail_update_info_js_source_test.dart` **22 通过**（合计 29）。
- 指定回归 5 文件 **89 通过**：`local_favorite_update_info_test`、`local_favorites_update_js_test`、`local_comic_detail_update_info_test`、`local_comic_detail_online_entry_test`、`local_favorite_tags_batch_update_test`。
- 相邻回归 8 文件 **80 通过 / 1 失败**（`local_comic_detail_online_candidates_test`、`local_comic_detail_favorite_tags_fallback_test`、`local_comic_detail_online_id_test`、`js_download_uploader_test`、`local_detail_recommendation_isolation_test`、`local_folder_update_batch_test`、`favorite_from_downloaded_identity_test`、`local_favorites_selection_frame_test`）：唯一失败 = `local_detail_recommendation_isolation_test`「图集当前项 → 空态为『暂无可推荐的本地图集』」——`_historyTargetsFor` → `localCoverReferenceForItem` → `localCoverIdentityForPath('')` 抛 `ArgumentError path ""`。**已证基线**：把 `local_comic_detail_page.dart` 临时换回 HEAD 版（`git show HEAD:`）同样失败；该链路与 cover 文件均不在 T8 diff 内（恢复校验通过）。
- `local_comic_detail_info_layout_test` → **12 通过 / 1 失败**：`direct EH detail keeps summary information usable…`（`App.dataPath` 未初始化）——已知基线（见 §14.20 记录）。

**改动文件**

`lib/foundation/local_favorites.dart`、`lib/foundation/local_favorites_comics.dart`、`lib/foundation/local_favorite_group_service.dart`、`lib/foundation/local_favorites_update.dart`、`lib/pages/local_comic_detail_page.dart`、`test/local_favorites_update_js_test.dart`（旧断言）、`test/local_favorites_update_unchanged_test.dart`（新）、`test/local_comic_detail_update_info_js_source_test.dart`（新）、本文档 §15.17。未动 T6/T7 文件（`venera_import_management_page.dart` / `import_guide_page.dart` / `venera_move*` / `venera_match_store.dart`）、`ai/**`、`online_detail_*`、pubspec；未 commit / 未 format / 未 build-run / 未联网。

**遗留 / 风险**

- **真机未验**：收藏「已是最新」toast、本地详情 JS 源条目的「更新信息」（统一详情、写回、页面刷新）需真机；本轮仅自动化 + 注入 fetcher。
- **匹配页「已匹配」定位/改名（补全 / 待处理）**：可选低优先，未做（本轮 T8 只做到 更新信息 语义 + JS 源）。
- **统一详情写回的字段口径**：`subTitle` 取 `detail.author` 优先（CustomDownloadedItem 的 subTitle 是作者展示位）；对 JS 原生下载行意味着 `subTitle` 从原来的 `JsComicDetail.subTitle` 改为 `(uploader ?? subTitle)`（统一详情 author 口径）。若真机上发现「副标题/作者」展示错位，可改为按源区分；不写 description、不用在线 chapters 覆盖本地 chapters（保留本地下载结构）。
- **自定义声明式源未注册时**的 `custom_<key>` 不可与 venera 旧口径区分：按旧口径处理 → 入口可见、点击提示「JS 源未安装」（可读）；已注册的声明式源明确不支持。
- **`custom_<key>_2`**：沿用 `resolveVeneraDetailSourceKey` 的剥 `_2` 回退（与匹配侧一致）；未装同名 JS 源仍会报未安装。
- **`unchanged` 判定只比 4 个可写字段**（name/author/tags/cover_path）；若详情只带来相同值 → 已是最新；若详情为空的字段不会写入（保原值）。旧四源的原生分支不走三态（详情成功即写回成功/失败）。

## 16. 读取异常时保护本地记录（2026-12-30）

问题：第 156 条 S2 记录了两侧都读取失败的风险。实际删除的是匹配表中的行，单侧读失败或中断也可能遗漏仍存在的记录。
方案：数据库只读打开，查表与一级目录扫描均成功才进入对账事务。缺库、缺表、损坏或扫描中断时保留状态，界面提示后重试。
验收：用隔离 SQLite 文件验证缺库、坏库、目录中断三种场景。确认缺库不建库、已有忽略状态不变、未出现在本次标记内的记录仍在，完整空快照仍可正常清理。
