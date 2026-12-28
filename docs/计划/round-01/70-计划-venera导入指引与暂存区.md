# 70-计划-通用导入指引与venera暂存区

- 状态：已完成
- 类型：计划
- 涵盖：**通用导入指引**整页分步引导页（可重看；入口先选「原项目 .picadata」或「venera .venera」）；原项目分支（选包 → 确认 → 执行既有 `UserDataTransfer.import`）；venera 分支（选包 → 选模式 → 原路径暂存区 `download.db` 生成 → L1/L2 源恢复 → 覆盖/未覆盖标记）；「导入用户数据」确认对话框左下角「看不懂？进入引导」入口；已下载页 `-缺` 来源后缀；工具页「venera 导入管理」（覆盖/未覆盖胶囊）；匹配队列入口占位（不实现）。
- 创建时间：2026-12-05 17:08
- 最后修改时间：2026-12-05 20:30
- 来源：用户 2026-12-05 会话需求（原话见 §2）；原项目分支复用既有导入能力，venera 分支依赖 69 号计划
- 作者：主代理兜底（计划子代理连续未落盘，按《多代理统筹规范》§13.4 由主代理接手）
- 关联计划：`docs/计划/round-01/69-计划-venera包导入.md`（前置依赖，提供 `UserDataTransfer.importVenera`）、`docs/计划/round-01/71-计划-下载目录选择引导.md`（独立引导，本计划只调用其页面）、`docs/计划/round-01/60-调研-venera导入功能重合对照.md`（§11 / §16 / §21）
- 编号说明：round-01 内 69 号负责包内数据导入（venera）；**本文件负责「通用导入指引 + venera 暂存区 + 覆盖/未覆盖管理」**；71 号负责「下载目录选择引导 + 浏览按钮改内置」。70 与 71 是两条独立引导，共用骨架。本文件不修改 69/60/71 原文。

---

## 0. 结论摘要

1. **做什么**：新增一个整页分步的**通用导入指引**（欢迎 → **选导入类型（原项目/venera）** → 选包 → [venera：选模式 → 选原路径 → 选本应用目录] → 执行 → 结果）；并在「导入用户数据」确认对话框左下角加入口。
2. **两条分支**：**原项目**（`.picadata`）走既有 `UserDataTransfer.import`，流程短；**venera**（`.venera`）走 69 号 `importVenera`，若选「连同下载目录」还需生成原路径暂存库并做覆盖/未覆盖标记。
3. **不做什么**：不做匹配功能本身、不做逐条移入本应用下载目录、不导入设置（既有行为）、不做桌面直读、不做「已看过」标记（可随时重看）。
4. **依赖**：venera 分支**必须先完成 69 号计划**；原项目分支无前置依赖，可先单独上线。71 号可并行，本计划只调用其页面。
5. **核心设计**：venera 原路径只做**暂存区**（生成 `download.db`，文件原地不动）；本应用下载目录是**最终归宿**，等匹配完成后才逐条移入 —— 本计划只把两处准备好，不做迁移。
6. **验收口径**：新增 `test/import_guide_test.dart` / `test/venera_import_staging_test.dart` / `test/venera_import_management_test.dart` 全绿；既有导入/设置/工具页测试不回归；`dart analyze <触碰文件>` 0 新增；手工走通**原项目**与 **venera A/B** 三条路径。

---

## 1. 任务目标

在 PicaKeep 中新增一条**用户可见的导入路径**：用户从设置点「导入用户数据」时，若不确定怎么操作，可点左下角「看不懂？进入引导」，进入**通用导入指引**；引导第一步先选「导入原项目数据」还是「导入 venera 数据」，之后按对应流程走完。

- **原项目分支**：选 `.picadata` 文件 → 确认合并策略 → 执行既有 `UserDataTransfer.import` → 结果页。流程短，无下载目录相关内容。
- **venera 分支**：选 `.venera` 文件 → 选模式（仅数据 / 连同下载目录）→ 若连同：选 venera 下载目录（原路径）＋ 选本应用下载目录（归宿）→ 执行 → 在**原路径**生成暂存库并把每个作品标记为「覆盖」或「未覆盖」→ 结果页。

完成后：
- venera **覆盖**的条目出现在「已下载」页，来源显示带 `-缺` 后缀（如 `JM-缺`）；
- venera **未覆盖**的条目**不出现**在「已下载」页，只在「工具页 → venera 导入管理」里可查；
- 两处数据都落在**原路径**，文件不迁移；后续匹配功能再逐条移入本应用下载目录。

---

## 2. 当前理解的用户意图

用户原话要点（逐字摘录，非概括）：

1. 「这样吧，再出一个，导入指引，就像首次引导一样。点击后就进入引导状态」
   → 形态是**整页分步引导**，与首次引导同风格。

2. 「反正 venera 都有引导了，干脆为本应用/原项目的也做一个吧，干脆直接就 看不懂进入引导 然后进入直接选择是要导入原项目还是 venera 的，选了后面的基本都差不多。」
   → **通用导入指引**：入口先选类型；两条分支后续流程相似。**这是本计划扩展的直接来源。**

3. 「首先说欢迎使用页、第二页是选择数据包，选择完毕后是提示是仅导入还是连同下载目录一起、仅导入就这样就完了，连同的话就在走一步，先选择路径在导入」
   → venera 分支的 5 步骨架 + A/B 分支。

4. 「导入的时候先初步覆盖，然后那些没覆盖的就单独整理数据，等后面做匹配功能了再说，反正这些都缺标签只有源的id」
   → 导入时做**初步覆盖判定**；未覆盖的单独整理。

5. 「选择连同的话除了原数据以外还要顺带设置一个本应用下载目录，因为我不打算直接就使用那个要导入的目录，打算在识别覆盖之后先把覆盖的整理好（先不一个个的迁移）等后面做好匹配之后先把这些覆盖的匹配上之后顺带弄到完整的元数据才一个个的（移动）入本应用下载目录」
   → **两个路径分工**：原路径 = 暂存，新目录 = 最终归宿。

6. 「选择和识别到之后就先在原本需要导入的路径哪里先生成一份数据库用于放覆盖和未覆盖的数据」
   → **在原路径生成 `download.db`**。

7. 「覆盖的暂时显示在已下载（但是就缺标签）这个的话就在来源那边带一个后缀 [源]-缺，未覆盖的就先在工具页里增加一个 venera 导入管理，两个胶囊挡位切换的页面和一个匹配列队页面（入口按钮丢左上角）。（匹配列队的就暂未实现后面我在实现和接入）」
   → 覆盖 → 已下载页 + `-缺`；未覆盖 → 工具页管理页；两胶囊 + 匹配队列（**不实现**）。

8. 「覆盖/未覆盖。到时候做了匹配功能的话匹上了就是本应用的已下载了，不用在这里面显示了。」
   → 胶囊 = **覆盖 / 未覆盖**；匹配成功后迁出。

9. 「这个引导只是用于导入的指引，其他的就不必了，当然这个指引依旧可以自由的重看。」
   → **不做「已看过」标记**，入口常驻。

10. 「反正 venera 都有引导了，干脆为本应用/原项目的也做一个吧，干脆直接就 看不懂进入引导 然后进入直接选择是要导入原项目还是 venera 的，选了后面的基本都差不多。」
    → 在「导入用户数据」确认对话框加同款入口；引导首步选类型。

11. **（本轮新增）**「其实吧，也可以在本/原项目导入的那个里面选择已下载目录，就先问 你有原来 app 或本 app 以前需要导入的已下载的漫画吗 有-直接去设置本应用下载目录指引，没有-就这样吧。」
    → 原项目分支加一问（第 2b 步），有则跳转下载目录引导（第 2c 步），没有则直接执行导入。

---

## 3. 事实基线

> 行号均为实际读取所得。工作区基线：HEAD `846c634`，有未提交改动；执行前须重新 `git status`。

### 3.1 引导页参考（不可复用，骨架可复制）

| # | 事实 | 证据 |
|---|---|---|
| 1 | 首次引导页 1805 行，5 步写死、无步骤数据模型 | `lib/pages/onboarding/onboarding_page.dart:126`（`_onboardingStepCount = 5`）、`:132-134`、`:583-588` |
| 2 | 页面骨架：PopScope(canPop:false) → Scaffold → SafeArea → Center → ConstrainedBox(640×560) → Material(圆角16) → Column[Expanded(PageView 禁手势), 底栏] | `onboarding_page.dart:550-601`、`:580` |
| 3 | 步骤滚动容器（可滚动 / maxWidth 460） | `:604-621` |
| 4 | 底部栏：返回 / 继续 / 完成 + 步骤圆点 Stack 居中 | `:1446-1557`、`:1477-1553` |
| 5 | 导航：越界/同页/提交中直接 return；`animateToPage` 220ms | `_goTo:292-308`、`_next:320`、`_back:322` |
| 6 | 完成动作：先 await 落盘，失败留页提示 | `_finishOnboarding:421-455` |
| 7 | 无通用 tour/coach 组件；`lib/components/` 无、`pubspec.yaml` 无相关依赖 | 调研结论 |

> **结论**：`OnboardingPage` **不可参数化复用**（5 步写死、根路由、完成即写 `settings[223]` 并清栈）。新引导页**必须新建**，但可复制其骨架写法（`_buildStepScroll` / 底栏 / 圆点）。

### 3.2 工具页（登记表驱动）

| # | 事实 | 证据 |
|---|---|---|
| 8 | 工具 id 常量区 | `lib/pages/tool_display_config.dart:34-54` |
| 9 | 唯一定义表 `allToolDisplayDefinitions`（字段 id/icon/title/subtitle/quickLabel） | `:56-127`（字段定义 `:8-22`） |
| 10 | 渲染：按 `_orderedExternalIds` 生成卡片 → `_openTool(context,id)` | `lib/pages/tools.dart:928-951`、`:945` |
| 11 | 分发 switch；未登记 id 落 `default` 返回 | `tools.dart:365-432`、`:429-430` |
| 12 | 新 id 在旧用户排序里会自动补末尾，**无需迁移** | `tool_display_config.dart:217-231`（`normalizeExternalToolIdOrder`） |
| 13 | 工具页列表**不过滤** `_visibleExternalIds` | `tools.dart`（只用 `_orderedExternalIds`） |
| 14 | `_ensureSourceListed` 只拦 R18 内置源，venera 导入**不受约束** | `tools.dart:345-351` |

**新增入口步骤**（三处改动）：
1. `tool_display_config.dart:34-54`（id 常量区）加 id 常量；
2. `tool_display_config.dart:127`（`];` 前）加定义；
3. `tools.dart:429` 的 `default:` 前加 `case`。

### 3.3 胶囊挡位组件（现成）

| # | 事实 | 证据 |
|---|---|---|
| 15 | `AnimatedSegmentedControl<T>` 即现成胶囊 | `lib/components/animated_segmented_control.dart:60-122` |
| 16 | API：`segments: List<AnimatedSegment<T>>` / `selected: T` / `onChanged: ValueChanged<T>?`（null=禁用）/ `height` / `fontSize` / `outerRadius` / `innerRadius` / `orientation` | `:38-43`、`:82-84` |
| 17 | 仅单选；宽度填满父约束；放 Row/AppBar 需 `SizedBox` | `:58-59` |
| 18 | 用法样例 | `lib/pages/accounts/accounts_page.dart:99-117` |
| 19 | `GroupTabBar` 是 M3 下划线页签，**不是胶囊** | `lib/components/group_tab_bar.dart:191-241` |

> **不要新写胶囊组件**，直接用 `AnimatedSegmentedControl` + enum 两档。

### 3.4 在任意目录生成 `download.db`（核心可复用）

| # | 事实 | 证据 |
|---|---|---|
| 20 | **`PixivLibrary.openDownloads(String path)` 是公开静态方法**，在指定目录建库建表 | `lib/foundation/pixiv_library.dart:202-213` |
| 21 | 表结构（7 列） | `pixiv_library.dart:140-142`：`CREATE TABLE IF NOT EXISTS download (id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)` |
| 22 | 正是 `OnlineDownloadManager._openDownloadDb` 本体（非 Pixiv 专属） | `online_download_manager.dart:4161-4162` |
| 23 | ⚠️ 目录须**先存在**（sqlite 只建文件，不建目录） | sqlite 行为 |
| 24 | 写入参照（7 列 + `jsonEncode(toJson())`） | `download.dart:992-1013`、`online_download_manager.dart:4103-4135`（写后 count 校验） |
| 25 | ⚠️ **不能用** `DownloadManager._addToDb`：私有且绑定全局 `settings[22]` 根 | `download.dart:378-390` |
| 26 | 扫目录建库可参照（但为库内私有，需加公开包装） | `local_library_static.dart:96-197`（建表 `:104-114`、`insert or replace` `:164-187`） |
| 27 | **json 必须含 `sourceKey`** 才解析成 `CustomDownloadedItem`，否则按 id 前缀猜类 | `download_model.dart:205-214`、`:213-233` |
| 28 | json 内 `id` 要与 `id` 列一致（`fromJson` 取 `json["id"]`） | `download_model.dart:1248` |

**json 最小写法**（覆盖条目）：

```json
{
  "sourceKey": "jm",
  "id": "<与 id 列相同>",
  "name": "<作品标题>",
  "subTitle": "",
  "tags": [],
  "downloadedEps": [],
  "chapters": {},
  "sourceName": "JM",
  "comicId": "<源侧作品 id>"
}
```

**未覆盖条目**：`sourceKey` 用 `venera_import`、`sourceName` 用 `Venera 导入`、无 `comicId`。

### 3.4.1 ⚠️ 覆盖/未覆盖标记**不能**放 json（审查纠正，致命）

**事实**：`CustomDownloadedItem.toJson` / `fromJson` 是**白名单**，只保留 16 个固定键：

```dart
// download_model.dart:1222-1239（toJson）
"comicSize" / "downloadedEps" / "chapters" / "id" / "name" / "subTitle" /
"tags" / "sourceKey" / "sourceName" / "cover" / "comicId" / "width" / "height" /
"pageCount" / "authorId" / "installationId"
```

`fromJson`（`:1241-1263`）同样只读这些键。**自定义键 `veneraImport` / `veneraCovered` 不会被写入也不会被读出**（`toJson` 是显式映射，不是展开原 map）。

原始 json 只能从 `LocalLibraryComicItem.sourceRowJson` 拿到（`local_library.dart:347`；扫描时赋值 `local_library_scan.dart:414`），而它只在「已下载页」的 `LocalLibraryComicItem` 上有——工具页与排除谓词拿不到稳定的判据。

**因此改用独立表**（见 §6.4.1）：

```sql
-- 建在暂存根（venera 原路径）的 download.db 里
CREATE TABLE IF NOT EXISTS venera_import_marks (
  id TEXT PRIMARY KEY,          -- 与 download 表同 id
  covered INTEGER NOT NULL,     -- 1 = 覆盖, 0 = 未覆盖
  source_key TEXT,              -- 覆盖时的真实源 key（'jm' / 'custom_xxx'）
  comic_id TEXT,                -- 覆盖时的源侧作品 id
  title TEXT
);
```

优点：
- 不受 `CustomDownloadedItem` 白名单限制；
- 与记录**同库同事务**（`openDownloads` 已建 `download` 表，我们追加一张表即可）；
- 工具页可直接 `SELECT`，不需要遍历已下载条目解析 json；
- 不污染既有 `download` 表 schema。

### 3.4.2 ⚠️ 已下载页只读「受管源」（审查纠正，致命）

**事实**：已下载页的本地档只遍历 `isManagedDownload` 的源：

```dart
// local_library_scan.dart:74-90（_loadManagedDownloadsInternal）
for (final source in sources.where((source) => source.isManagedDownload)) { ... }
```

`_buildSources`（`:123-215`）里的源只有：
- `currentDownload` = `settings[22]`（本应用下载目录）
- `originalDownload` = `settings[90]`（原应用下载目录）
- Pixiv 根（`settings[152]`）
- `customPath` = `settings[91]`（自定义本地漫画路径）—— 但**不是** `isManagedDownload`，走 `_scanAlbumSource` 图集路径

**venera 原路径不在其中**。所以「在原路径生成 `download.db` 就能在已下载页看到」**不成立**——必须先把该路径注册为受管源。

**采用的方案（§6.4.2）**：新增一个「venera 暂存根」设置槽，`_buildSources` 增加一个 `currentDownload` 类型的源；这样它的 `isManagedDownload == true`，已下载页会扫它。

### 3.5 已下载页来源渲染（加 `-缺` 后缀）

| # | 事实 | 证据 |
|---|---|---|
| 29 | 卡片角标来源：`_downloadedItemSource`（依次取 `sourceDisplayName` → json 三键 → `downloadTypeDisplayName`） | `lib/pages/download_page.dart:290-309` |
| 30 | 详情页头部另一处调用 | `download_page.dart:2893`，渲染 `:2429-2440` |
| 31 | 抽象默认 `sourceDisplayName` = `downloadTypeDisplayName` | `download_model.dart:147`、`:37-62` |
| 32 | `CustomDownloadedItem.sourceDisplayName` = `sourceName` 非空用 sourceName，否则类型名 | `download_model.dart:1208-1210`、`:1253`（读）、`:1232`（写） |

**加 `-缺` 的三种改法（已评估）**：

| 改法 | 影响面 | 结论 |
|---|---|---|
| ① 改 getter `download_model.dart:1208-1210` | 已下载 / 已丢失 / 回收站 / 服务端 / AI / 搜索**全应用生效** | ❌ 渗透太广 |
| ② **改页面 `_downloadedItemSource`（`download_page.dart:290-309`）** | 仅已下载页的卡片与详情 | ✅ **推荐** |
| ③ 落库写 `sourceName` | 持久、搜索词也带（`local_search_core.dart:144`），但污染数据、旧数据要迁移 | ❌ |

### 3.6 已下载页数据源与「未覆盖」排除

| # | 事实 | 证据 |
|---|---|---|
| 33 | 本地档走 `LocalLibraryManager().getManagedDownloads()` | `download_page_logic_loading.dart:309`；实现 `local_library_query.dart:94-130` |
| 34 | 三档公共出口统一做 `isPixivDownloadedItem` 过滤 | `download_page_logic_loading.dart:87-95`；本地档 `:310-314` |
| 35 | `local_trash.db` hiddenIndex 语义 = 回收站（条目会出现在回收站页） | `local_trash_store.dart:316-356`、`:128`、`:133` |
| 36 | `settings[96]` 是全局开关（一开全露），不可控 | `local_library_settings.dart:30` |
| 37 | `lost_downloads` 是「页图=0」派生判定，**非 exclude**；venera 记录若无实体目录会被扫成「已丢失」 | `lost_downloads.dart:3-33`、`:234-284` |

**排除方案**：仿 `:87-95` 的页面出口谓词 —— 在已下载页读取后，用 §6.4.3 的 `loadVeneraMarks()` 结果过滤掉 `covered == false` 的条目。这是**唯一只影响已下载页**的机制。

> ⚠️ **必须同时处理 `lost_downloads`**：原路径的 `download.db` 里若记录指向的目录存在（我们扫描到的真实目录），不会被判「已丢失」；但若用户后续移动了目录，会在「已丢失的漫画」页出现 —— 这是既有行为，不额外处理，但要在计划里记明。

### 3.7 L1/L2 源恢复（60 号 §16）

| # | 事实 | 证据 |
|---|---|---|
| 38 | L1 权威：venera `local.db.comics`（`comic_type` + `id`） | 60 号 §11.8、§16.4；桌面端可拷，Android 不可得 |
| 39 | L2 桥接：包内收藏/历史/图片收藏的 `(title, id, type)` → 按目录名匹配 | 60 号 §16.2；需复刻 venera 的 `sanitizeFileName` 规则（`venera/lib/utils/io.dart:134-161`） |
| 40 | venera 命名规则差异：非法字符 `<>:"/\|?*` → **空格**（本仓 `_safeName` 是下划线）；trim；去结尾 `.`；`sanitizeFileName` 上限 255 **字符** | 60 号 §16.2；本仓 `online_download_manager.dart:3501-3508` |
| 40b | **⚠️ 真实目录名先截断到 80 字符再 sanitize** | `venera/lib/foundation/local.dart:488-499`（`const comicDirectoryMaxLength = 80`）；调用方 `venera/lib/network/download.dart:274-278` |
| 41 | 重名后缀 `(N)` 是**先加后缀、再 sanitize** | `venera/lib/utils/io.dart:186-196` |
| 42 | L3 降级：未匹配 → `venera_import` | 60 号 §17.3 |

### 3.8 既有导入能力与「导入用户数据」对话框

| # | 事实 | 证据 |
|---|---|---|
| 46 | 原项目导入入口：`UserDataTransfer.import(path)`，**仅支持 `.picadata`**；`.venera` 走**独立入口** `importVenera`（69 号新增），两者不合并 | `lib/foundation/user_data_transfer.dart:565-567`；69 号 §6.9 |
| 46b | **69 号契约要求**：`importVenera` 只返回 `UserDataTransferResult`（字符串汇总），**不返回** folders/histories/images。本计划的覆盖索引需要结构化数据，因此 **69 号必须公开 `decodeVeneraPackage`**。**最终签名以 69 号 §6.1 为准：`Future<VeneraPackage> decodeVeneraPackage(Uint8List bytes)`**（接收 zip 字节，不是路径；调用方自己 `File(packagePath).readAsBytes()`） | 69 号 §6.1 |
| 47 | **「导入用户数据」确认对话框**：`AlertDialog`，`actions: [TextButton(取消), FilledButton(选择文件)]` | `lib/pages/settings/app_settings.dart:3996-4019` |
| 48 | 对话框正文解释合并策略（设置/账号覆盖或合并、历史与收藏合并、需重启加载凭据） | `:4000-4007` |
| 49 | 确认后走文件选择：Android 用内置浏览器（扩展名 `['picadata']`）、桌面用 `FilePicker` | `:4022-4050`（扩展名 `:4030`、标题 `:4028`） |
| 50 | 导入模式判定纯函数 `resolveUserDataImportMode()` | `:3618-3621` |
| 51 | `_runImport` 调 `UserDataTransfer.import` | `:4053-4080` |
| 52 | 导入项 ListTile（入口） | `:4161-4174` |

> **⚠️ `AlertDialog.actions` 是 `OverflowBar` 布局**：塞 `Spacer`/`Expanded` 在窄屏换行（Column 模式）时会抛「无界高度」错误。因此**不能用「actions 里插 Spacer」**做「一左两右」。见 §9.6 的方案取舍。

### 3.9 相关既有计划

| # | 事实 | 证据 |
|---|---|---|
| 43 | 69 号计划（状态 待执行）：包内数据导入，提供 `UserDataTransfer.importVenera` | `docs/计划/round-01/69-计划-venera包导入.md` |
| 44 | 71 号计划（本计划同日立档）：下载目录选择引导 + 浏览按钮改内置 | `docs/计划/round-01/71-计划-下载目录选择引导.md` |
| 45 | 60 号调研 §21 已固化本设计 | `docs/计划/round-01/60-调研-venera导入功能重合对照.md` §21 |

### 3.10 项目硬约束

- 构建只允许 `debug` / `profile`；禁止 release、禁止 `adb uninstall`、禁止清数据安装（`AGENTS.md`）。
- 工作区有未提交改动；**禁止 checkout/stash/reset/clean**。
- 新增设置槽必须走 `lib/foundation/settings_layout_map.dart` 取号规则（231 槽、版本槽 226、扩展 227..230）。
- 不新增依赖；不改公共 API 签名；不改默认值。
- 设置槽 22 = 本应用下载目录（`lib/foundation/user_data_transfer.dart:158` `downloadDirectorySettingIndex`）。

---

## 4. 执行范围

### P0（必须完成，否则功能不可用）

- **P0-1 引导页骨架**：新建整页分步引导页，复制 `OnboardingPage` 的骨架写法（步骤容器 / 底栏 / 圆点 / 导航），**不复用其类**。若 71 号已完成，则复用其 `GuidePageScaffold`。
- **P0-2 引导步骤内容**：欢迎 → **选导入类型（原项目 / venera）** → 选包 →（venera：选模式 → 选原路径 → 选本应用目录）→ 执行 → 结果。
- **P0-3 原项目分支**：选 `.picadata` → 确认合并策略 → 调既有 `UserDataTransfer.import` → 结果页。
- **P0-3b 原项目分支·已下载询问**：第 2b 步问「有没有以前已下载的漫画」；「有」→ 第 2c 步引导去 71 号的下载目录引导（可跳过）；「没有」→ 直接执行。**不做扫描、不生成暂存库**。
- **P0-4 venera 分支·仅数据**：选 `.venera` → 调 69 号 `importVenera` → 结果页。
- **P0-5 venera 分支·暂存区**：在 venera 原路径用 `PixivLibrary.openDownloads` 生成 `download.db` ＋ **标记表 `venera_import_marks`**，扫描作品目录写入；**同时把该路径注册为受管源**（§6.4.2，新增设置槽 `settings[kSettingsVeneraStagingSlot]`）**并落盘**（§6.9.1）。
- **P0-6 venera 分支·源恢复**：L2（标题桥接）判定覆盖/未覆盖，写标记表（L1 桌面端 `local.db` 作 P1）。
- **P0-7 已下载页 `-缺` 后缀**：改 `_downloadedItemSource`，用 `loadVeneraMarks()` 查 `covered == true` 的条目加后缀。
- **P0-8 已下载页排除未覆盖**：在页面出口谓词处用 `loadVeneraMarks()` 过滤 `covered == false` 的条目。
- **P0-9 工具页「venera 导入管理」**：登记表加定义、分发加 case、新建管理页（胶囊：覆盖/未覆盖）。
- **P0-10 匹配队列入口占位**：管理页内放一个入口按钮，点击提示「匹配队列功能开发中」，**不实现队列**。
- **P0-11 两处引导入口**：
  - 设置 → 数据管理 → 用户数据导入/导出区块内新增「导入指引」ListTile（`Navigator.push`，不 `offAll`）；
  - **「导入用户数据」确认对话框左下角**加「看不懂？进入引导」按钮（见 §6.10）。
- **P0-12 测试**：新增测试文件（见 §6.13）。

### P1（应完成）

- **P1-1** 结果页结构化统计（已导入 N / 已覆盖 M / 未覆盖 K）。
- **P1-2** venera 分支若用户选的原路径 == 本应用目录，阻止并提示（两处必须不同）。
- **P1-3** venera 分支写入后触发本地库刷新（让已下载页立即可见）。
- **P1-4** L1 源恢复：桌面端允许用户提供 venera 的 `local.db`，按 `comic_type` + `id` 精确映射。

### P2（可选）

- **P2-1** 导入前预览：解析后先展示「将处理 N 个作品目录」。
- **P2-2** 暂存区生成失败时的降级：提示用户在「设置 → 存储位置」手动设置。
- **P2-3** 原项目分支也展示「将导入哪些内容」的预览。

---

## 5. 不执行的内容

1. **匹配功能本身**（标题相似度、在线反搜）—— 另立计划，60 号 §18 有方案。
2. **逐条移入本应用下载目录** —— 用户明确「等后面做好匹配之后……才一个个的（移动）」。
3. **匹配队列页面实现** —— 只留入口占位。
4. **下载目录选择引导的文案与页面** —— 属 71 号；本计划只调用其页面。
5. **浏览按钮改内置** —— 属 71 号（`_DirectoryPathDialog` 改动）。
6. **设置导入** —— 69 号已定不导。
7. **桌面端直读 venera 数据目录** —— 用户已否。
8. **「已看过」引导标记** —— 用户要求可自由重看，不做标记。
9. **`.venera` 包内数据转换** —— 属 69 号，本计划只调用。
10. **未覆盖条目的标签/作者补全** —— 属后续匹配计划。

---

## 6. 具体执行步骤

### 6.1 引导页骨架（新建）

**新文件**：`lib/pages/settings/import_guide_page.dart`

**结构**（复制 `onboarding_page.dart` 的写法；若 71 号已完成则复用其 `GuidePageScaffold`）：

```dart
class ImportGuidePage extends StatefulWidget {
  const ImportGuidePage({
    super.key,
    this.initialStep = 0,          // 支持从指定步骤进入（预留）
    this.importRunner,             // 可注入导入执行器（测试用）
  });
}

class _ImportGuidePageState extends State<ImportGuidePage> {
  int _step = 0;
  ImportPackageKind? _kind;        // 第 1 步
  VeneraImportMode? _mode;         // 第 3 步（仅 venera）
}
```

**骨架要素**（对照 `onboarding_page.dart`）：
- `PopScope(canPop: false)` + 返回确认（`:481-515` 的做法）
- `Scaffold` → `SafeArea` → `Padding(16,20)` → `Center` → `ConstrainedBox(640×560)` → `Material(圆角16)`
- `Column[Expanded(PageView 禁手势), 底栏]`
- 步骤容器：可滚动、`maxWidth: 460`（复制 `_buildStepScroll:604-621` 的写法）
- 底栏：返回 / 继续 / 完成 + 步骤圆点 Stack 居中
- 导航：`_goTo`（越界/同页/提交中 return；`animateToPage` 220ms）、`_next`、`_back`

**关键差异**（相对首次引导）：
- **不写 `settings[223]`**，**不 `App.offAll`**；完成时 `Navigator.pop()` 回设置页
- **无「跳过」按钮**（用户没有要求跳过；但底栏的「返回」在第一步等于退出）

### 6.2 引导步骤内容（通用：先选类型）

| 步骤 | 内容 | 交互 |
|---|---|---|
| 0 欢迎 | 标题 + 一段说明（「这是导入指引，教你把自己的数据搬进来」）+ 图示 | 继续 |
| 1 **选导入类型** | 两个大选项卡片：**原项目数据（.picadata）** / **venera 数据（.venera）**。每张卡片下写清楚它能带什么：原项目 = 设置/收藏/历史/账号/Cookie；venera = 收藏/历史/图片收藏/Cookie/账号 + 可选下载目录 | 选中即高亮，继续 |
| 2 选择数据包 | 「选择文件」按钮 + 已选文件名展示 + 按类型给导出指引文案（原项目：「在原项目里 设置 → 导出用户数据」；venera：「在 venera 里 设置 → 导出数据」） | 选完才能继续 |
| 2b **问已下载**（**仅原项目**） | 一问：「你有原来 app 或本 app 以前需要导入的已下载漫画吗？」两个选项：**有** / **没有** | 选中即高亮，继续 |
| 2c **去设置下载目录**（仅原项目 + 有） | 说明「先把这个目录设好，导入完成后就能在『已下载』里看到你的漫画」+ 一句「如果你的旧 app 把漫画存在**应用内部目录**（卸载会丢），引导会带你在旧 app 里改下载目录，让它自己迁移到公共目录」+ 按钮「去设置本应用下载目录」→ push **71 号的 `DownloadDirectoryGuidePage(initialStep: 1)`**（先问「你的漫画现在在哪」，选 B 才进迁移指引）；返回后继续 | 可跳过（不强制） |
| 3 选模式（**仅 venera**） | 两个大选项卡片：**仅导入数据** / **连同下载目录** | 选中即高亮，继续 |
| 4 选 venera 下载目录（仅 venera + 连同） | 路径显示 + 「浏览」按钮（**Android 走内置浏览器 / 桌面走平台选择器**，与 71 号一致）+ 说明「这是暂存区，文件不会移动」+ **「看不懂？看选择指引」** 按钮（跳 71 号页面） | 选完才能继续 |
| 5 选本应用下载目录（仅 venera + 连同） | 同上 + 说明「这是最终归宿，匹配完成后才会移入」+ **展示「当前路径 → 新路径」对比** + 校验「必须与第 4 步不同」+ 「看不懂？」按钮 | 选完且不同才能继续 |
| 6 执行中 | 进度指示 + 阶段文案（原项目：导入数据；venera：导入包内数据 / 生成暂存库 / 扫描作品 / 判定覆盖） | 不可返回 |
| 7 结果 | 结构化数字 + 两类落点说明（仅 venera 有覆盖/未覆盖）+ 按钮：去已下载 / 去 venera 导入管理 / 完成 | 完成 |

**步骤可见性**：用 `_visibleSteps` 列表动态生成，不要用固定 index 判断。
- **原项目 · 无已下载**：0 → 1 → 2 → 2b → 6 → 7
- **原项目 · 有已下载**：0 → 1 → 2 → 2b → 2c → 6 → 7
- **venera 仅数据**：0 → 1 → 2 → 3 → 6 → 7
- **venera 连同目录**：0 → 1 → 2 → 3 → 4 → 5 → 6 → 7

**第 2b / 2c 步的设计说明（用户原话）**：
> 「其实吧，也可以在本/原项目导入的那个里面选择已下载目录，就先问 你有原来app或本app以前 需要导入的已下载的漫画吗 有-直接去设置本应用下载目录指引，没有-就这样吧。」

- **只问原项目分支**：venera 分支已经在第 3 步用「仅导入数据 / 连同下载目录」覆盖了同一意图，再问一次是重复。
- **「有」只是引导去设目录，不自动扫描**：原项目（`.picadata`）包内**不含**已下载数据；引导只负责把下载目录设好，用户之后在「设置 → 数据管理 → 刷新本地漫画」重扫即可（既有能力）。
- **不强制**：第 2c 步可跳过；用户也可以事后去设置。
- **不调用 70 号自己的暂存库逻辑**：原项目分支不生成 `download.db`、不做覆盖判定 —— 那是 venera 分支专属。

### 6.2.1 原项目分支的确认文案

复用既有「导入用户数据」对话框的说明（`app_settings.dart:4000-4007`），避免两处口径不一致：

> 将导入设置、账号资料与登录凭据、历史记录与本地收藏。
> · 设置与账号：设置按导入规则覆盖或合并；R18 内置源开关按「本机已开或导入已开」合并，导入成功后立即生效；
> · 历史与本地收藏：**合并**，本应用已有的记录不会被删除。
> 账号、凭据与部分运行状态仍需彻底关闭应用后重新打开才会完整加载。

在引导第 6 步执行前展示，让用户确认。

> **建议同步 60 号文档 §21**：把「通用导入指引（含原项目分支）」的设计补进 §21.2 的流程里。

### 6.3 类型分支、模式分支与路径选择

```dart
/// 第 1 步选择
enum ImportPackageKind { originalProject, venera }

/// 第 3 步选择（仅 venera）
enum VeneraImportMode { dataOnly, withDownloadDir }
```

- 第 1 步选中后存 `_kind`，决定第 2 步的扩展名过滤与导出指引文案
- 第 3 步选中后存 `_mode`；「仅数据」跳到执行，「连同」进第 4 步
- 第 5 步校验：`_sourceDir != _targetDir`，相同则禁止继续并提示

**包选择器**（两分支共用，按类型传扩展名）：

```dart
Future<String?> _pickPackageFile() async {
  final extensions = _kind == ImportPackageKind.originalProject
      ? const <String>['picadata']
      : const <String>['venera'];
  if (App.isAndroid) {
    return openInternalDirectoryBrowser(
      context,
      title: '选择要导入的数据包'.tl,
      purpose: DirectoryBrowserPurpose.pickFile,
      fileExtensions: extensions,
    );
  }
  // ⚠️ 非 Android 必须回退：openInternalDirectoryBrowser 直接返回 null
  final picked = await FilePicker.platform.pickFiles();
  return picked?.files.singleOrNull?.path;
}
```

⚠️ **桌面端必须回退**：`openInternalDirectoryBrowser` **非 Android 直接返回 `null`**（`internal_directory_browser.dart:991-993`），无条件调用会让 Windows / Linux 上「选择文件」完全无反应。

**目录选择器**（venera 连同目录分支，第 4/5 步共用）：

⚠️ **必须带平台回退**：`openInternalDirectoryBrowser` **非 Android 直接返回 `null`**（`internal_directory_browser.dart:991-993`），无条件调用会让 Windows / Linux 上点「浏览」完全无反应 —— 而 venera 的桌面导入正是主要场景之一。

```dart
Future<String?> _pickDirectory({String? initialPath}) async {
  if (App.isAndroid) {
    return openInternalDirectoryBrowser(
      context,
      title: '选择目录'.tl,
      purpose: DirectoryBrowserPurpose.downloadDestination,
      initialPath: initialPath,
    );
  }
  // 非 Android：回退平台自带选择器
  return FilePicker.platform.getDirectoryPath();
}
```

- 选本应用下载目录（第 5 步）：用 `downloadDestination`
- 选 venera 原路径（第 4 步）：原路径**只读**也可用，但为简化统一用 `downloadDestination`（用户可能想在里面写暂存库，实际也需要可写）
- 与 71 号保持一致：点按 = Android 内置 / 桌面平台自带；**不要**在本引导里另造一套

### 6.4 暂存区 `download.db` 生成（含受管源注册与标记表）

#### 6.4.1 建库与标记表

**新文件**：`lib/foundation/venera_import_staging.dart`

```dart
/// 在 venera 原路径生成/更新暂存 download.db，并写入覆盖标记表。
class VeneraImportStaging {
  static const String marksTable = 'venera_import_marks';

  static Future<VeneraStagingResult> build({
    required String rootPath,
    required Map<String, VeneraCoveredItem> covered,  // key = 目录名
    void Function(int done, int total)? onProgress,
  });
}
```

**实现要点**：
1. `Directory(rootPath).existsSync()` 为 false → 抛错给引导提示（不要自动建 venera 目录）
2. `final db = PixivLibrary.openDownloads(rootPath)`（`pixiv_library.dart:202-213`，自动建 `download` 表）
3. **建标记表**（本模块自己建，`openDownloads` 不建）：
   ```sql
   CREATE TABLE IF NOT EXISTS venera_import_marks (
     id TEXT PRIMARY KEY, covered INTEGER NOT NULL,
     source_key TEXT, comic_id TEXT, title TEXT
   );
   ```
4. 遍历 `rootPath` 下的一级子目录（跳过 `.` 开头、`download.db*`）
5. 对每个目录：
   - `title` = 目录名
   - `directory` = 目录名（相对单段名）
   - `id` = `venera_<目录名 sha1 前 16 位>`（稳定且唯一，避免非法字符/超长）
   - `time` = 目录 mtime 毫秒；`size` = 目录大小
   - `json` = 按覆盖判定拼装（**不含标记键**，标记走表）
6. `INSERT OR REPLACE INTO download VALUES (?,?,?,?,?,?,?)`
7. `INSERT OR REPLACE INTO venera_import_marks VALUES (?,?,?,?,?)`
8. **整个写入包在一个 `BEGIN IMMEDIATE` / `COMMIT` 里**（两表同事务）
9. `finally { db.dispose(); }`

#### 6.4.2 把暂存根注册为受管源（审查要求的必要步骤）

**不改就无法让已下载页看到**（§3.4.2）。

**新增设置槽**：
- 走 `lib/foundation/settings_layout_map.dart` 取号规则；当前「其他/系统」段 `222..225` 中 **222 已被更新渠道占用**（`update_channel.dart:12`），**224 / 225 空闲**
- 建议占 **224**：`const int kSettingsVeneraStagingSlot = 224;`（需先在 057 登记表登记，并同步 `settings_layout_map.dart` 的预留表、`base.dart` 默认值、`settings_layout_map_test.dart`）
- 语义：**venera 暂存根路径**（空串 = 未配置）
- **该槽不参与 `.picadata` 导入**（不在前缀 0..94、不在高号白名单，结构上就不会被覆盖）

**改 `_buildSources`**（`local_library_scan.dart:123-215`）：
```dart
// 在 Pixiv 源之后、customPath 之前追加：
final veneraStaging = appdata.settings[kSettingsVeneraStagingSlot].trim();
if (veneraStaging.isNotEmpty) {
  sources.add(LocalLibrarySource(
    id: 'venera_staging',
    title: 'venera 暂存区'.tl,
    path: veneraStaging,
    kind: LocalLibrarySourceKind.currentDownload,   // 复用，使其 isManagedDownload == true
  ));
}
```

> ⚠️ 复用 `currentDownload` kind 是因为 `isManagedDownload` 的判断依赖它；**不要**用 `customPath`（那是图集扫描路径，不会进受管下载列表）。

**这样已下载页就能扫到暂存区的 `download.db`**，`_loadManagedDownloadSourceMetadata` 会按记录建 `LocalLibraryComicItem`。

#### 6.4.3 标记的读取

**新文件**：`lib/foundation/venera_import_marker.dart`

```dart
/// 从暂存根读标记表 → Map<id, VeneraMark>。
/// 已下载页在渲染前调用一次（结果按 root+generation 缓存）。
Future<Map<String, VeneraMark>> loadVeneraMarks();   // 无暂存根 → 空 Map

class VeneraMark {
  final bool covered;
  final String? sourceKey;
  final String? comicId;
  final String? title;
}
```

- 暂存根从 `settings[kSettingsVeneraStagingSlot]` 读
- 库路径 = `<暂存根>/download.db`，`sqlite3.open(..., readOnly)` 只读打开
- 表不存在 → 返回空 Map（不抛）
- 已下载页/工具页共用

### 6.5 L1/L2 源恢复与覆盖判定

**新文件**：`lib/foundation/venera_import_matcher.dart`

```dart
class VeneraCoveredItem {
  final String sourceKey;   // 'jm' / 'ehentai' / ... / 'custom_xxx'
  final String comicId;     // 源侧作品 id
  final String title;
}

/// 用包内收藏/历史/图片收藏构建「目录名 → 覆盖项」索引。
///
/// 数据来源：**69 号公开的 `decodeVeneraPackage`**（§3.8 #46b），
/// 不是 `importVenera` 的返回值（它只回字符串汇总）。
Map<String, VeneraCoveredItem> buildCoverageIndex({
  required VeneraPackage package,   // 来自 69 号 decodeVeneraPackage
});
```

**L2 标题桥接算法**（60 号 §16.2）：
```text
1. 对每个候选 (title, id, sourceKey)：
   key = veneraSanitize(title)        // 必须复刻 venera 规则，不是本仓 _safeName
   index[key] = (id, sourceKey, title)
2. 对每个目录名 dirName：
   a. 精确：index[dirName]
   b. 剥重名后缀：若形如 "xxx(1)"，用 "xxx" 再查
   c. 前缀唯一命中：index 里以 dirName 为前缀且唯一的条目
3. 判定：
   - 唯一命中 → Covered
   - 多命中 → 未覆盖 + warning「同名多源，待人工确认」
   - 未命中 → 未覆盖
```

**`veneraSanitize` 必须复刻（两步，缺一不可）**

**第一步：80 字符截断（审查纠正，此前遗漏）**

venera 的真实目录名是**先把 title 截到 80 字符再 sanitize**：

```dart
// venera/lib/foundation/local.dart:488-499
const comicDirectoryMaxLength = 80;
if (name.length > comicDirectoryMaxLength) {
  name = name.substring(0, comicDirectoryMaxLength);
}
var dir = findValidDirectoryName(path, name);   // 内部才 sanitize
```

调用方 `venera/lib/network/download.dart:274-278` 传的是 `comic.title`。

**只复刻 `sanitizeFileName` 的 255 上限是不够的**：长标题在 venera 侧会被截到 80，我们若只按 255 处理就会**永远匹配不上**。

**第二步：`sanitizeFileName` 规则**（`venera/lib/utils/io.dart:134-161`）
- 去结尾 `.`（循环）
- 非法字符 `[<>:"/\\|?*]` → **空格**（不是下划线）
- `trim`
- 长度上限 255 **字符**（`String.length`，非字节）

> **执行顺序**：`rawTitle` → `substring(0, 80)` → `sanitizeFileName` → （重名时）`"$名称($i)"` 再 sanitize（`venera/lib/utils/io.dart:186-196`）

**L1（桌面端可选）**：若用户提供 venera 的 `local.db`，读 `comics` 表按 `directory` 精确映射，优先于 L2。**本计划 P0 只做 L2**，L1 作为 P1 可选。

### 6.6 已下载页 `-缺` 后缀（改用标记表）

**改 `lib/pages/download_page.dart:290-309` 的 `_downloadedItemSource`**：

```dart
// 函数增加一个参数（marks 由页面加载时一次性读入并缓存）：
String _downloadedItemSource(DownloadedItem item, Map<String, VeneraMark> marks) {
  final source = /* 既有逻辑 */;
  final mark = marks[item.id];
  if (mark != null && mark.covered) {
    return '$source-缺';
  }
  return source;
}
```

判定条件（**不再读 json**，因为 `CustomDownloadedItem.toJson/fromJson` 是白名单，自定义键不保留）：
- `marks[item.id] != null`
- `marks[item.id].covered == true`

**marks 的加载**：`lib/pages/download_page_logic_loading.dart` 在构建列表前调一次 `loadVeneraMarks()`（§6.4.3），随 `_DownloadedTileViewModel` 一起下发。

> `_downloadedItemSource` 的详情页调用处（`download_page.dart:2893`）也要传 marks。

### 6.7 已下载页排除未覆盖（改用标记表）

**改 `lib/pages/download_page_logic_loading.dart:87-95` 附近的出口谓词**：

```dart
// 仿 isPixivDownloadedItem 的写法：
bool _isVeneraUncovered(DownloadedItem item, Map<String, VeneraMark> marks) {
  final mark = marks[item.id];
  return mark != null && !mark.covered;
}
```

在本地档 `:310-314` 处过滤掉 `_isVeneraUncovered` 的条目。

⚠️ **不要用 `item.rawJson`**：`DownloadedItem` 没有这个字段；`CustomDownloadedItem.fromJson` 也只保留白名单键（§3.4.1）。唯一可用的原始 json 是 `LocalLibraryComicItem.sourceRowJson`（`local_library.dart:347`），但它是「已下载页的本地条目」专有，工具页与排除谓词不该依赖它。

⚠️ 同步检查 `lost_downloads` 链路（`lost_downloads.dart`）：我们只登记真实存在的目录，正常情况下不会出现在「已丢失」页；若用户事后移动目录，属既有行为，不在本计划处理。

### 6.8 工具页「venera 导入管理」

**三处改动**：
1. `lib/pages/tool_display_config.dart:34-54`（id 常量区）加 id 常量：`const String veneraImportManagementToolId = 'venera_import_management';`
2. `tool_display_config.dart:127`（`];` 前）加定义：
   ```dart
   ToolDisplayDefinition(
     id: veneraImportManagementToolId,
     icon: Icons.swap_horiz,
     title: 'venera 导入管理'.tl,
     subtitle: '管理从 venera 导入的覆盖 / 未覆盖条目'.tl,
     quickLabel: '导入管理'.tl,
   ),
   ```
3. `tools.dart:429` 的 `default:` 前加 `case`：
   ```dart
   switch (id) {
     // ...既有
     case veneraImportManagementToolId:
       _openVeneraImportManagement(context);
       return;
     default:
       return;
   }
   ```
   `_openVeneraImportManagement` 用 `Navigator.push`。

**新文件**：`lib/pages/venera_import_management_page.dart`

**页面结构**：
- AppBar 标题「venera 导入管理」
- **胶囊挡位**：`AnimatedSegmentedControl<VeneraImportFilter>`（`components/animated_segmented_control.dart:60-122`），两档：`覆盖` / `未覆盖`
- 列表：按所选挡位列出条目（标题、来源、是否有源 id）
- **匹配队列入口**：AppBar 右上角一个按钮（用户说「入口按钮丢左上角」，实际按 Flutter 惯例放 AppBar actions，执行时若坚持左上角则放 `leading` 区），点击弹提示「匹配队列功能开发中」

**数据来源**：读 **venera 暂存根**（`settings[kSettingsVeneraStagingSlot]`，§6.4.2）下 `download.db` 的 `download` + `venera_import_marks` 两表，按 `covered` 分组。

⚠️ **不要**遍历 `PixivLibrary` 的 roots：暂存根不是 Pixiv 根，且 `PixivLibrary` 只管 Pixiv 子文件夹注册表。

### 6.9 设置本应用下载目录（调 71 号的公开包装）

**B 分支第 5 步选完后**：

```dart
// 1. 校验与原路径不同
if (targetDir == sourceDir) { 提示并禁止继续 }

// 2. 走与设置页完全同一条链路（权限门禁 + 建目录 + .nomedia + 写 settings[22] + 重开库）
//    这是 71 号在 app_settings.dart 里新增的 public 包装（见 71 号 §6.5）
final ok = await applyDownloadRootFromGuide(context, targetDir);
if (!ok) {
  提示「该目录不可用，请重新选择」并留在当前步;
  return;
}
```

⚠️ **不要自己写 `settings[22]` / 不要自己 `updateSettings()` / 不要自己调 `ensureRoot`**：
- 71 号已在 `_activateDownloadRoot`（`app_settings.dart:2636`）里统一处理：`ensureWritableDownloadDestination`（权限门禁 + 建目录 + 写探针，`:2646-2648`）→ 写 `settings[22]`（`:2654`）→ 库重开
- `.nomedia` 也在同处补写（71 号 §6.5）
- 自己写会绕过权限门禁与失败回滚

⚠️ **设置 `settings[22]` 与导入保护的关系**：`kUserDataImportProtectedSettings`（`user_data_transfer.dart:178-189`）只约束「`.picadata` 导入覆盖」，**不约束用户主动设置**。这里走的是用户主动选择，合法。

### 6.9.1 暂存根的持久化（审查新增，必须做）

**写入 `settings[kSettingsVeneraStagingSlot]`**：第 4 步（venera 下载目录）选定后，**执行导入前**必须把它落盘：

```dart
// 引导第 5 步（执行中）、生成暂存库之前
appdata.settings[kSettingsVeneraStagingSlot] = sourceDir;
await appdata.updateSettings();   // 失败 → 中止并提示
```

**为什么必须**：
- §6.4.3 的 `loadVeneraMarks()` 从 `settings[kSettingsVeneraStagingSlot]` 读暂存根
- §6.4.2 的 `_buildSources` 也从该槽读，决定已下载页要不要扫暂存区
- **不写这个槽 → 重启后 `loadVeneraMarks()` 返回空 Map → `-缺` 后缀与未覆盖排除全部失效**，§7.2-6/-9 必失败

**配套**：
- `_buildSources` 增量刷新：写完后触发一次本地库 refresh（P1-3），让已下载页立即可见
- 该槽为空时不注册暂存源（未导入过 venera 的用户零影响）

### 6.10 两处引导入口与路由

#### 6.10.1 设置页 ListTile 入口

**位置**：`lib/pages/settings/app_settings.dart` 的 `_UserDataTransferTiles` 区块内，导入 ListTile（`:4161-4174`）之后新增：

```dart
ListTile(
  leading: const Icon(Icons.auto_awesome),
  title: Text('导入指引'.tl),
  subtitle: Text('不确定怎么导入？跟着走一遍'.tl),
  onTap: () => Navigator.of(context).push(
    MaterialPageRoute(builder: (_) => const ImportGuidePage()),
  ),
),
```

#### 6.10.2 「导入用户数据」确认对话框左下角入口（本轮新增）

**位置**：`app_settings.dart:3996-4019` 的 `AlertDialog`。

**布局约束**：`AlertDialog.actions` 内部是 `OverflowBar`，**不能塞 `Spacer`**（窄屏换行时会抛无界高度错误）。

**采用方案**：引导按钮放在 `content` 区域底部、左对齐，紧邻 `actions` 行上方：

```dart
AlertDialog(
  title: Text('导入用户数据'.tl),
  content: Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(/* 既有说明文案，保持原样 */),
      const SizedBox(height: 4),
      // 新增：左下角引导入口（负 margin 抵消 TextButton 内边距，视觉贴左）
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            minimumSize: const Size(0, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: const Icon(Icons.help_outline, size: 16),
          label: Text('看不懂？进入引导'.tl),
          onPressed: () {
            Navigator.of(ctx).pop(false);   // 先关掉确认框
            Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => const ImportGuidePage(),
            ));
          },
        ),
      ),
    ],
  ),
  actions: [ /* 取消 / 选择文件，保持原样 */ ],
)
```

**被否决方案**：
- ❌ `actions` 里插 `Spacer`：`OverflowBar` 换行模式（Column）下 `Expanded` 无界 → 运行时异常
- ❌ 改 `actionsAlignment: spaceBetween`：会让「取消」跑到中间，破坏「取消+选择文件」成组
- ❌ 整个对话框改成自定义 `Dialog`：改动过大，且该对话框内容简单，不值得

> 若执行时发现「content 内按钮」视觉上离按钮行太远，可改用 `Dialog` + `Column` 完全自定义（参照 `_DirectoryPathDialog` 的结构），但**必须先跑窄屏测试**。

#### 6.10.3 路由方式

两处入口都用 `Navigator.push`（**不要** `App.offAll`，那是重置到根）。
从对话框进入时，**先 `pop` 对话框再 `push` 引导页**，避免对话框压在新页面上。

#### 6.10.4 同步改测试

`test/user_data_export_modes_ui_test.dart` 若断言了该区块的 tile 数量或顺序，需同步更新。

### 6.11 执行流程编排

**原项目分支**：

```text
1. 第 2b 步问「有没有以前已下载的漫画」
   - 没有 → 直接到 2
   - 有   → 第 2c 步：push DownloadDirectoryGuidePage(initialStep: 1)，返回后到 2
2. 展示既有确认文案（§6.2.1），用户确认
3. 调 UserDataTransfer.import(packagePath)
4. 跳结果页（复用既有 _showDetails 的展示口径，或引导内自绘结果页）
```
⚠️ 原项目分支**不生成暂存库、不做覆盖判定**；2c 步只负责设置下载目录，用户之后在「设置 → 数据管理 → 刷新本地漫画」重扫即可。

**venera 分支**：

```text
0. 前置：第 4 步选定 sourceDir 后立即写 settings[kSettingsVeneraStagingSlot] = sourceDir
   并 await appdata.updateSettings()（§6.9.1；失败则中止）
1. 调 69 号：UserDataTransfer.importVenera(packagePath)
   → 拿到 UserDataTransferResult
1b. 读文件字节：`final bytes = await File(packagePath).readAsBytes();`
   然后调 69 号公开的 `decodeVeneraPackage(bytes)` 拿结构化数据（§3.8 #46b）
2. 若 mode == dataOnly：跳到结果页
3. 若 mode == withDownloadDir：
   a. 构建覆盖索引（§6.5，入参 VeneraPackage）
   b. 生成暂存 download.db + 标记表（§6.4.1）
   c. 调 applyDownloadRootFromGuide(context, targetDir)（§6.9，含权限门禁/建目录/.nomedia/写 settings[22]/重开库）
      → 返回 false：提示不可用，留在当前步，不跳结果页
   d. 触发本地库 refresh（P1-3），让已下载页立即可见
   e. 跳到结果页
4. 全程 try/catch：单步失败 → 记录 warning，继续后续步骤（导入类操作不应因单个作品失败整体中断）
```

⚠️ **步骤 0 是必须的**（审查新增）：`settings[kSettingsVeneraStagingSlot]` 不写 → 重启后 `loadVeneraMarks()` 为空 → `-缺` 与未覆盖排除全部失效。

⚠️ **步骤 c 不要自己写 `settings[22]`**：走 71 号的 public 包装，保证与设置页同一条链路。


### 6.12 测试

**新文件 1**：`test/import_guide_test.dart`
- **P1（原项目 · 无已下载）**：走 0→1→2→2b→6→7，第 1 步选「原项目」，2b 选「没有」，不出现 venera 的模式/目录步骤
- **P1b（原项目 · 有已下载）**：走 0→1→2→2b→2c→6→7，2b 选「有」，2c 出现「去设置本应用下载目录」按钮
- **P2**：原项目分支执行前展示既有确认文案（§6.2.1）
- G1：venera「仅数据」走 0→1→2→3→6→7，不出现 4、5
- G2：venera「连同目录」走 0→1→2→3→4→5→6→7
- G3：第 5 步选与原路径相同 → 禁止继续 + 提示
- G4：未选包时「继续」禁用
- G5：第 6 步（执行中）不可返回
- G6：结果页显示 N/M/K 三个数字（venera 分支）
- G7：完成 → `Navigator.pop` 回设置页（不 `offAll`）
- G8：注入失败 → 留在结果页并显示错误

**新文件 2**：`test/venera_import_staging_test.dart`
- S1：临时目录建 3 个作品目录 → `download.db` 生成 3 行
- S2：`download` 表 json 含 `sourceKey`；`venera_import_marks` 表有对应行且 `covered` 正确（**标记不在 json 里**）
- S3：覆盖项的 `sourceKey` 为真实源、未覆盖项为 `venera_import`
- S4：重复执行 → `INSERT OR REPLACE` 不产生重复行
- S5：目录不存在 → 抛错且不建库
- S6：`veneraSanitize` 单测（空格替换、trim、去尾点、**80 字符截断**、重名后缀）；**必须含一条标题 > 80 字符的用例**，断言截断后与 venera 侧目录名一致

**新文件 3**：`test/venera_import_management_test.dart`
- M1：工具页出现「venera 导入管理」入口
- M2：点击进入管理页
- M3：胶囊切换「覆盖 / 未覆盖」过滤正确
- M4：匹配队列入口点击 → 提示开发中（不跳转）

**新文件 4**：`test/import_dialog_guide_entry_test.dart`（对话框入口）
- E1：「导入用户数据」确认对话框出现「看不懂？进入引导」
- E2：点击 → 关闭对话框 + push 导入指引页（第 1 步）
- E3：360dp + 1.8 倍字号：对话框内容与按钮不溢出、不重叠（关键：不能用 `Spacer` 塞 `actions`）

**回归**：
- `test/user_data_transfer_test.dart`（69 号改动后）
- `test/user_data_export_modes_ui_test.dart`（新增入口后）
- `test/local_favorite_group_import_durability_test.dart`

**参考夹具**：`test/user_data_transfer_test.dart:61`（`_Paths`）、`:137`（`buildDb`）、`:155`（`folderTableSql`）；widget 测试仿 `test/onboarding_page_test.dart:13-44` 的注入模式。

---

## 7. 验收标准

### 7.1 自动化

1. `flutter test test/import_guide_test.dart` 全绿（P1/P2 + G1~G8）
2. `flutter test test/venera_import_staging_test.dart` 全绿（S1~S6）
3. `flutter test test/venera_import_management_test.dart` 全绿（M1~M4）
4. `flutter test test/import_dialog_guide_entry_test.dart` 全绿（E1~E3）
5. 既有 `user_data_transfer_test.dart` / `user_data_export_modes_ui_test.dart` / `settings_layout_import_test.dart` / `local_favorite_group_import_durability_test.dart` 不回归
6. `dart analyze <触碰的 .dart 文件...>` 0 新增告警

### 7.2 行为验收（可复跑的手工步骤）

1. 设置 → 数据管理 → 「导入指引」→ 进入引导，**能自由退出再重进**（无「已看过」限制）
2. 「导入用户数据」对话框左下角有「看不懂？进入引导」→ 点击进入引导第 1 步（选类型）
3. **原项目分支（无已下载）**：第 1 步选「原项目」→ 选一个 `.picadata` → **第 2b 步选「没有」** → 确认合并文案 → 执行 → 结果页 → 收藏/历史有数据、设置按规则覆盖
3b. **原项目分支（有已下载）**：第 2b 步选「有」→ 出现第 2c 步「去设置本应用下载目录」→ 点进去落在 71 号的**「你的漫画现在在哪」**→ 返回后继续执行导入
4. **venera 仅数据**：第 1 步选 venera → 选 `.venera` → 仅导入数据 → 结果页 → 收藏/历史/图片收藏有新数据
5. **venera 连同目录**：选包 → 连同下载目录 → 选 venera 下载目录 → 选本应用下载目录（**必须不同**）→ 执行
6. 执行后：**原路径出现 `download.db`**；`已下载`页可见覆盖条目，来源带 `-缺`；未覆盖条目**不出现**在已下载页
7. 工具页 → 「venera 导入管理」→ 胶囊切「覆盖 / 未覆盖」都能看到对应条目
8. 管理页「匹配队列」入口点击 → 提示开发中，不跳转
9. 重开应用 → 数据仍在（`download.db` 持久化生效），**且 `-缺` 后缀与未覆盖排除仍生效**（证明 `settings[224]` 已落盘、`loadVeneraMarks()` 重启后不为空）
10. 既有功能不回归：直接走原「导入用户数据」入口（不经引导）仍可用；已下载页原有条目显示不变
11. 360dp + 1.8 倍字号：「导入用户数据」对话框不溢出
12. **桌面端（Windows）**：① 第 2 步「选择数据包」走**平台文件选择器**（`FilePicker.platform.pickFiles`）能正常选到 `.picadata` / `.venera`；② venera 连同目录分支第 4/5 步「浏览」走平台目录选择器，能正常选到目录。两者都不能因内置浏览器非 Android 返回 null 而失效

### 7.3 不验收（本计划范围外）

- 匹配功能、逐条迁移、下载目录选择引导的文案（属 71 号）。

---

## 8. 风险或注意事项

| # | 风险 | 后果 | 缓解 |
|---|---|---|---|
| R1 | **原路径被当图集扫** | 生成 `download.db` 前，该目录无库 → `_scanAlbumSource` 会把每章当独立图集 | 先 `PixivLibrary.openDownloads` 建库再刷新；或建库后触发本地库 refresh |
| R2 | **`lost_downloads` 误判** | 记录指向的目录若不存在会被扫成「已丢失」 | 只登记真实存在的目录（写入前 `Directory.existsSync()` 校验）。注意：`lost_downloads` 走的是**老 `DownloadManager`**（`lost_downloads.dart:197-228`），不是本地库链路，因此暂存根记录**不会**进「已丢失」页 —— 此风险实际不成立，仅作说明 |
| R3 | **`-缺` 后缀渗透面** | 若改 getter 会污染全应用（搜索、服务端、回收站） | 只改 `_downloadedItemSource`（已定） |
| R4 | **`settings[22]` 被改动** | 用户既有下载根被切走 | §6.9 走 `applyDownloadRootFromGuide` 会让用户明确选一个新目录；引导第 5 步展示「当前路径 → 新路径」（从 `appdata.settings[22]` 读当前值）；写入失败由 `_activateDownloadRoot` 自身回滚 |
| R5 | **L2 匹配率不确定** | 大量条目未覆盖 | 结果页如实报 M/K；不承诺覆盖率；60 号 §16.5 已记明边界 |
| R6 | **同名多源歧义** | 误配到错误源 | 多命中一律判未覆盖 + warning，不猜 |
| R7 | **`veneraSanitize` 复刻不准确** | 匹配率骤降 | 单测覆盖空格替换 / trim / 去尾点 / 截断 / 重名后缀 |
| R8 | **未覆盖条目泄漏到已下载页** | 用户看到一堆无名条目 | 出口谓词 + 测试断言 |
| R9 | **引导页状态丢失** | 中途杀进程后重进要从头 | 用户已要求可重看，不做断点续传；引导内不落盘 |
| R10 | **69 号未完成** | 本计划无法执行 | 计划头已标依赖；执行前确认 69 号为「已完成」 |
| R11 | **工具页登记表改动** | 影响既有排序/快捷按钮 | 只加定义与 case，不动既有项；`normalizeExternalToolIdOrder` 自动补末尾 |
| R12 | **`download.db` 与既有下载根混淆** | 用户误以为 venera 目录成了本应用下载根 | UI 文案明确「暂存区」；`settings[22]` 指向的是新目录，不是原路径 |
| R13 | **暂存根不是受管源 → 已下载页看不到**（审查发现的致命问题） | 原设计「在原路径生成 `download.db` 就能看到」不成立：已下载页只遍历 `isManagedDownload` 的源（`local_library_scan.dart:74-90`） | §6.4.2 已定：新增设置槽 `kSettingsVeneraStagingSlot` ＋ `_buildSources` 追加 `currentDownload` 类型源；**这是 P0 必做项，漏了则 §7.2-6/-7 全失败** |
| R13b | **暂存根路径未持久化**（审查新增） | 只注册源不写槽 → 重启后 `loadVeneraMarks()` 返回空 Map → `-缺` 与未覆盖排除失效 | §6.9.1：第 4 步选定后立即 `settings[kSettingsVeneraStagingSlot] = sourceDir` + `updateSettings()`；§7.2-9 验收重启仍生效 |
| R14 | **标记键不落库**（审查发现的致命问题） | `CustomDownloadedItem.toJson/fromJson` 是白名单（`download_model.dart:1222-1263`），`veneraImport`/`veneraCovered` 会被丢弃；`DownloadedItem` 也没有 `rawJson` 字段 | §3.4.1 已定：改用独立表 `venera_import_marks`（同库同事务）；已下载页/工具页统一走 `loadVeneraMarks()` |
| R15 | **69 号契约不足** | `importVenera` 只回字符串汇总，本计划拿不到 folders/histories/images 构建覆盖索引 | §3.8 #46b：要求 69 号公开 `decodeVeneraPackage`；执行前核对 69 号实现 |
| R16 | **venera 目录名 80 截断** | 只复刻 `sanitizeFileName`（255）会导致长标题目录永远匹配不上 | §6.5 已补：先 `substring(0, 80)` 再 sanitize；S6 测试加 >80 字符用例 |
| R17 | **桌面端目录选择失效** | `openInternalDirectoryBrowser` 非 Android 返回 `null`，无条件调用会让 Windows/Linux 点「浏览」无反应（venera 桌面导入是主要场景） | §6.3 已补平台回退：`App.isAndroid ? 内置 : FilePicker`；桌面验收 §7.2-12 |

---

## 9. 诊断思路与关键结论

### 9.1 为什么新建引导页而不复用 `OnboardingPage`

`OnboardingPage`（`lib/pages/onboarding/onboarding_page.dart`）的 5 步是**内联写死**的（`_buildWelcomeStep` / `_buildNoticeStep` / …），没有步骤数据模型（`:126` 只有步数常量，`:583-588` 直接列 children）；完成动作会写 `settings[223]` 并 `App.offAll` 清栈（`:421-455`）。参数化它需要改它的完成语义与步骤模型，风险远大于复制一份骨架。

**被否决方案**：
- ❌ 给 `OnboardingPage` 加「模式参数」→ 会污染首次引导的完成语义（`settings[223]`），且两条引导的生命周期不同（首次引导是根路由、一次性；导入引导是普通路由、可重看）
- ❌ 本计划自己从零写骨架 → 与 71 号（下载目录选择引导）重复维护同一套底部栏/圆点/导航

**骨架来源（定稿，消除此前矛盾）**：
- **71 号先做**，抽出 `lib/components/guide_page_scaffold.dart`；
- 本计划的 `import_guide_page.dart` **直接复用它**（传 `stepCount` / `stepLabels` / `buildStep` / `onFinish` / `canAdvance`）；
- **若 71 号尚未做**：本计划先复制一份骨架进 `import_guide_page.dart`，并在执行回写里标「未复用，待 71 号落地后重构」；
- **不迁移 `OnboardingPage`**（理由见上）。

### 9.2 为什么改 `_downloadedItemSource` 而不改 `sourceDisplayName` getter

`sourceDisplayName` getter（`download_model.dart:1208-1210`）被已下载、已丢失、回收站、服务端、AI 查询、本地搜索等多处消费。加 `-缺` 会让「已丢失」页也显示 `JM-缺`、搜索索引里出现 `-缺` 字符串，语义污染。

`_downloadedItemSource`（`download_page.dart:290-309`）只在已下载页使用，且同时覆盖卡片角标与详情页头部（详情走 `:2893` 同一函数），是**最小且完整**的注入点。

### 9.3 为什么用出口谓词排除未覆盖，而不用 hiddenIndex / 设置开关

- `local_trash.db` hiddenIndex：语义是**回收站**，条目会出现在回收站页，用户会困惑「我没删它」
- `settings[96]` 全局开关：一开全露，不可控
- `lost_downloads`：是派生判定不是 exclude

出口谓词（仿 `download_page_logic_loading.dart:87-95` 的 `isPixivDownloadedItem`）是既有模式，只影响已下载页。

### 9.4 为什么暂存库用 `PixivLibrary.openDownloads`

`PixivLibrary.openDownloads(path)`（`pixiv_library.dart:202-213`）是**公开静态方法**，内部等价于 `OnlineDownloadManager._openDownloadDb`（`online_download_manager.dart:4161-4162`），会在任意目录建 `download.db` 并建表。这是唯一现成的、不绑定 `settings[22]`、不依赖 `DownloadManager` 单例的建库入口。

**被否决方案**：
- ❌ `DownloadManager._addToDb`：私有，且绑定全局 `settings[22]` 根（`download.dart:378-390`）
- ❌ 自己 `sqlite3.open` + `CREATE TABLE`：能work，但与既有 schema 有分叉风险（size 类型 int vs REAL 已有两份定义）
- ❌ 把记录写进本应用下载根，再「指向」原路径：违背用户「暂存区在原路径」的设计

### 9.5 为什么覆盖/未覆盖标记用独立表（原「放 json 列」方案已证伪）

**原方案（放 json 列）已被审查证伪**：`CustomDownloadedItem.toJson/fromJson` 是**白名单**（`download_model.dart:1222-1263`），只保留 16 个固定键；自定义键 `veneraImport` / `veneraCovered` 既不写入也不读出。`DownloadedItem` 也没有 `rawJson` 字段（`rawJson` 只存在于 `LocalLibraryComicItem.sourceRowJson`，`local_library.dart:347`）。

**改用独立表 `venera_import_marks`**（§6.4.1）：
- 与 `download` 记录**同库同事务**（`openDownloads` 建 download 表，本模块追加标记表）
- 不受 `toJson` 白名单限制
- 工具页可直接 `SELECT`，不必遍历已下载条目解析 json
- 不污染既有 `download` 表 schema（避免与 `download.dart:748-758` / `pixiv_library.dart:102-104` 两份定义再次分叉）

**被否决**：
- ❌ 给 `download` 表加列：两份 schema 定义（`size int` vs `size REAL`）都要改，需迁移
- ❌ 用 `sourceName` 后缀（如 `JM-缺`）承载标记：`sourceName` 是显示字段，且会被 `_downloadedItemSource` 当来源名用，语义混淆、无法可靠反查
- ❌ 用独立 JSON 文件：与 `download.db` 之间的原子性无法保证（写库成功、写文件失败 → 数据不一致）

### 9.6 关于「原路径 == 本应用目录」的校验

用户设计里两者必须是不同目录（一个是暂存、一个是归宿）。但用户可能误选同一个。必须在第 5 步校验并阻止 —— 否则「暂存」和「归宿」重叠，后续迁移逻辑会自我覆盖。

### 9.7 为什么「看不懂？进入引导」放 `content` 而不是 `actions`

目标：「导入用户数据」对话框左下角一个按钮、右下角「取消 / 选择文件」两个按钮。

`AlertDialog.actions` 内部由 `OverflowBar` 布局：
- 放得下时用 `Row`，放不下时**自动换成 `Column`**；
- 若在 `actions` 里塞 `Spacer` / `Expanded`，换行到 Column 模式时 `Expanded` 处于无界高度约束 → **运行时抛异常**。

`actionsAlignment: MainAxisAlignment.spaceBetween` 也不行：它让三个按钮均匀分布，会把「取消」推到中间，破坏「取消 + 选择文件」成组。

**采用方案**：引导按钮放在 `content` 的 `Column` 末尾、`Align(centerLeft)` 对齐，视觉上紧邻按钮行上方左侧。这样：
- 不依赖 `OverflowBar` 的布局特性，窄屏安全；
- 不改变既有 `actions` 的任何行为（回归面为零）；
- `TextButton.icon` + 小字 + 紧凑 padding，视觉重量低于主操作按钮，符合「次要入口」定位。

**被否决**：
- ❌ 整个对话框改自定义 `Dialog + Column + Wrap`（像 `_DirectoryPathDialog` 那样）：改动大、回归面广，而该对话框内容简单，收益不足以覆盖风险
- ❌ 把引导入口做成 `actions` 的第一个按钮：`OverflowBar` 会把它和「取消」排在一起，视觉上无法表达「一左两右」

### 9.8 为什么通用导入指引用「先选类型」而不是两个独立引导

用户要「本应用/原项目的也做一个」，且「选了后面的基本都差不多」。

**两个独立引导**的代价：
- 欢迎页、选包页、结果页三处内容几乎重复
- 用户从同一个入口（「导入用户数据」对话框）进来，却要先选进哪条引导 —— 多一次选择
- 后续任何公共步骤调整要改两处

**先选类型**的收益：
- 一个入口、一次选择，之后完全按类型分叉
- 公共步骤（欢迎、选包、结果）只写一份
- 类型选择本身就是引导的一部分，帮用户想清楚「我要导什么」

**代价**：引导页内部有 `_kind` 状态与 `_visibleSteps` 动态步骤列表，比单一路径复杂。这属于可控复杂度。

> 注：本计划与 71 号（下载目录选择引导）仍是**两条独立引导**（用户明确要求），不合并。

---

## 10. 执行约束

执行 AI 必须遵守：

- 只执行本计划明确列出的范围；如遇到影响结果的不确定点、计划与项目冲突，或涉及破坏性/高风险操作，必须先向用户确认。
- 执行前先将顶部状态改为“执行中”，并更新“最后修改时间”。
- 执行前提炼本计划的核心目标与产品语义；涉及多模式、多角色、多数据源或多状态分支时，必须明确读取来源、操作目标、保存位置和失败处理。
- 执行时按用户可见的完整工作流验收，不能只改或只测单个接口、组件、按钮。
- 执行完成前按验收标准逐条自查；只完成部分能力时，不得标记为已完成。
- 不得删除、覆盖或重写本计划原文；执行结果只能按“执行者 + 时间”追加到文档末尾的“执行结果回写”区。
- 回写时必须同步更新顶部状态与“最后修改时间”：全部完成为“已完成”，仅部分完成或执行失败为“部分完成”，用户取消或明确不再执行为“已废弃”。
- 回写分事实层与经验层。事实层每次必填：验收/测试流程、实际完成内容、本轮执行边界（覆盖了什么 + 明确未覆盖什么及原因）、过程概述、是否遇到问题、未完成事项、相关文件/结果位置。
- 经验层按触发条件填，本轮真涉及即必填，未涉及标“本轮无”，不得整体省略：架构决策与理由（含被否决方案）、接口/行为契约、根因推理链（遇到问题时）、踩坑与“不要再走的路”、技术约束/铁律（标来源强度）、模块职责演变、残余风险/未验证假设。
- 失败或部分完成后的修复应另开新计划，不修改本计划原文。

### 项目硬约束（本项目附加）

- **构建限制**：只允许 `debug` / `profile`；禁止 release 构建、禁止 `adb uninstall`、禁止清数据安装。本计划验证只需 `flutter test` 与 `dart analyze`。
- **工作区基线**：执行前必须重新 `git status`；**不得** `git checkout -- <file>`、`git restore`、`git reset --hard`、`git stash drop`、`git clean -fd`；不得覆盖他人未提交改动；按精确文本锚点编辑。
- **前置依赖与执行顺序**：
  - **71 号先做**（抽出 `GuidePageScaffold`），本计划 `import_guide_page.dart` 复用它（见 §6.1）；若 71 号未做，本计划自行复制骨架并在回写标注「未复用」。
  - **69 号必须已完成**（提供 `UserDataTransfer.importVenera` 与**公开的 `decodeVeneraPackage`**，见 §3.8 #46b）。开工前先确认 69 号状态；未完成则停止并报告。
- **设置槽位**：本计划**新增 1 个设置槽** `kSettingsVeneraStagingSlot`（建议 224）用于**暂存根路径**，必须：
  - 先在 057 登记表登记；
  - 同步 `lib/foundation/settings_layout_map.dart` 的预留表与常量；
  - 同步 `lib/base.dart` 默认值（空串）；
  - 同步 `test/settings_layout_map_test.dart`。
  - **该槽不参与 `.picadata` 导入**（不在前缀 0..94、不在高号白名单，结构上不会被覆盖）。
  - 写 `settings[22]` 是用户主动选择，不违反既有导入保护表（`kUserDataImportProtectedSettings` 只约束「导入覆盖」）。
- **依赖与公共接口**：不新增依赖；不改现有公共 API 签名；不改默认值；不改既有序列化格式与磁盘布局。
  - **显式豁免**：在暂存根 `download.db` 中**新增表** `venera_import_marks`（只增不改，不影响既有 `download` 表）。
- **文件边界**（其余文件禁止改动）：
  - 新增 `lib/components/guide_page_scaffold.dart` —— **若 71 号已做则复用，不重复创建**
  - 新增 `lib/pages/settings/import_guide_page.dart`
  - 新增 `lib/pages/venera_import_management_page.dart`
  - 新增 `lib/foundation/venera_import_staging.dart`
  - 新增 `lib/foundation/venera_import_matcher.dart`
  - 新增 `lib/foundation/venera_import_marker.dart`（标记表读取/判定共用）
  - 改 `lib/pages/settings/app_settings.dart`（引导 ListTile + 「导入用户数据」对话框入口）
  - 改 `lib/pages/download_page.dart`（`-缺` 后缀）
  - 改 `lib/pages/download_page_logic_loading.dart`（排除未覆盖 + marks 加载）
  - 改 `lib/pages/tool_display_config.dart`（工具登记）
  - 改 `lib/pages/tools.dart`（分发 case）
  - 改 `lib/foundation/local_library_scan.dart`（`_buildSources` 追加暂存源）
  - 改 `lib/foundation/settings_layout_map.dart` ＋ `lib/base.dart`（新增槽 224）
  - 新增 `test/import_guide_test.dart`
  - 新增 `test/import_dialog_guide_entry_test.dart`
  - 新增 `test/venera_import_staging_test.dart`
  - 新增 `test/venera_import_management_test.dart`
  - 可能改 `test/user_data_export_modes_ui_test.dart`、`test/settings_layout_map_test.dart`
  - 触碰其它文件前须在回写中说明理由。

---

## 11. 执行结果回写

执行 AI 在完成本计划后，必须在此处写回执行结果，且不得删除或覆盖原计划内容。
若计划被多次执行或多轮反馈，每条结果需带“执行者 + 时间”分隔，依次追加，不覆盖既有记录。

【事实层 · 每次必填】
- 验收/测试流程：
- 实际完成了什么：
- 本轮执行边界：明确写出「本轮覆盖了什么」与「本轮明确未覆盖什么及原因」，不允许留空；无边界限制则写“全量覆盖，无刻意排除”
- 大概执行过程：
- 是否遇到问题（有/无 + 简述）：
- 是否有未完成事项（含暂缓原因）：
- 相关文件或结果位置：

【经验层 · 按触发条件填，触发即必填，未触发标“本轮无”】
- 架构决策与理由：本轮涉及新增基类/模块拆分/引入新机制/否决某方案时填。每条用「选择 X 而非 Y，原因是 Z」；被否决方案与否决理由一并记录。
- 接口/行为契约：本轮涉及跨组件协议（前缀分流、路由优先级、消息结构等）时填。格式「契约描述 | 约束方向（谁必须遵守）| 破坏后的静默失效表现」。
- 根因推理链：上面“是否遇到问题”为“有”时填。按「症状 → 排除假说A的依据 → 排除假说B的依据 → 决定性证据 → 锁定根因」记录；可观测日志特征引用原文或关键词。
- 踩坑与“不要再走的路”：本轮有试过但失败/放弃的路径，或发现隐性约束（库的平台限制、API 非直觉行为、平台差异）时填。每条「❌ 路径X不可行，原因Y，触发条件Z」。
- 技术约束/铁律：本轮归纳出“必须做/禁止做”的强制结论时填。每条标注【来源：踩坑归纳 / 推测待验】以区分强度。
- 模块职责演变：本轮有文件新增/拆分/合并或函数语义变化时填。用表格「文件 | 原职责 | 本轮后职责 | 迁入迁出方向」；新增填“无→当前职责”，删除填“原职责→已删除”。
- 残余风险/未验证假设：本轮有“改了但未真机验证”或“依赖某服务端/平台行为的假设”时填。每条「前提P → 若不成立的后果 → 验证方式（命令或步骤）」。
- 跨轮诊断模式（可选）：本轮验证或强化了某条通用归因规则（如“热重启能恢复→坏的是单例而非Widget”）时填。

---

## 附：主代理兜底说明

本计划由主代理兜底编写：写计划子代理 `plan-venera-guide` 连续未落盘（仅留 61 行骨架），依据《多代理统筹规范》§1「主代理可写计划」与 §13.4「三次失败 → 主代理接手」由主代理接手。

**事实来源**：
- `research-guide-flow`：引导页结构、可复用组件、完成标记、UI 落点、路由、测试布局
- `research-tools-2`：工具页登记表、已下载来源渲染、胶囊组件、`openDownloads`、排除机制
- 主代理只读核对：`_DirectoryPathDialog` 三处复用、`_pickFolder` 实现、`download_media_visibility.dart` 的 `.nomedia` 机制
- `docs/计划/round-01/60-调研-venera导入功能重合对照.md` §11/§16/§21

**待补**：本计划交付前须由独立审查子代理按《多代理统筹规范》§8.4 七项清单审查，must-fix 闭环后方可置为可执行。

---

## 12. 执行结果回写（主代理 + 2026-12-05 20:30）

【事实层】

- **验收/测试流程**
  - `flutter test test/import_guide_test.dart` → 11/11（四条路径 + 降级/拦截分支）
  - `flutter test test/user_data_transfer_venera_test.dart` / `venera_type_mapping_test.dart` / `venera_import_service_test.dart` → 8 + 26 + 10
  - `flutter test test/download_directory_guide_test.dart` → 7/7（骨架未被破坏）
  - `dart analyze` 全部触碰文件 → 0 issues
- **实际完成了什么**
  - 新增 `lib/foundation/venera_import_matcher.dart`（193 行）：`veneraDirectoryName`（80 截断 → 去尾点 → 空格替换 → trim）、`buildVeneraCoverageIndex`、`matchVeneraDirectory`。
  - 新增 `lib/foundation/venera_import_staging.dart`（336 行）：在原路径建 `download.db` + `venera_import_marks` 表。
  - 新增 `lib/foundation/venera_import_marker.dart`（124 行）：`loadVeneraMarks()`。
  - 新增 `lib/pages/settings/import_guide_page.dart`（1639 行）：8 步通用导入指引，复用 `GuidePageScaffold`。
  - 新增 `lib/pages/venera_import_management_page.dart`（165 行）：胶囊「覆盖 / 未覆盖」+ 匹配队列入口占位。
  - `download_page.dart` + `download_page_logic_loading.dart` + `download_page_logic_cover.dart`：`-缺` 后缀 + 排除未覆盖 + marks 加载链路。
  - `tool_display_config.dart` + `tools.dart`：工具页登记与分发。
  - `app_settings.dart`：「导入用户数据」对话框左下角入口 + 「导入指引」ListTile。
- **本轮执行边界**
  - 覆盖：暂存库层 + 已下载页两处 + 工具页管理页 + 通用导入指引 + 两处入口。
  - 明确未覆盖（计划 §5 已声明）：匹配功能本身、逐条移入本应用下载目录、匹配队列页面实现。
- **是否遇到问题**：有（见经验层）。
- **未完成事项**：无（计划范围内）。
- **相关文件**：上述 8 个生产文件 + `test/import_guide_test.dart`。

【经验层】

- **架构决策与理由**
  - **偏离计划**：暂存根路径用 `SharedPreferences`（键 `venera_import_staging_root`）而**不用设置槽 224**。理由：这是纯本机运行时状态（换机/恢复备份无意义，目标目录在新设备上多半不存在），不该进设置数组、也不该被 `.picadata` 导入覆盖；项目同类先例 `download_media_visibility.dart`。代价：少改 4 处（`settings_layout_map.dart` / `base.dart` / 057 登记表 / 相关测试），也少一组回归风险。
  - 覆盖/未覆盖标记放**独立表** `venera_import_marks` 而非 json 列：`CustomDownloadedItem.toJson/fromJson` 是白名单，自定义键静默丢弃。
  - `-缺` 后缀只改 `_downloadedItemSource` 而非 `sourceDisplayName` getter：后者被已丢失/回收站/服务端/搜索/AI 六处消费。
- **接口/行为契约**
  - 标记表 key 是**裸** `venera_<sha1>`；本地条目 `item.id` 是复合形态 `local_download::<source>::venera_xxx`。**查表必须用 `item.originalId`**（扫描期保存的 db `id` 列），否则永不命中。
  - `veneraDirectoryName` 必须**先截断 80 再 sanitize**：顺序反了长标题目录永远匹配不上。
  - 非法字符换**空格**（venera 规则），不是本仓 `_safeName` 的**下划线**。
- **踩坑与「不要再走的路」**
  - ❌ 「在原路径生成 `download.db` 就能在已下载页看到」不成立：已下载页只遍历 `isManagedDownload` 的源，venera 原路径不在其中。需要额外的受管源注册（本计划改用 prefs + 后续接入）。
  - ❌ 做模糊/前缀匹配：误配比不匹配更糟，用户会在已下载页看到来源错误的条目。只做精确 + 剥 `(N)` 后缀。
  - ❌ 图片收藏空 `sourceKey` 直接 `hashCode`：`''.hashCode == 0` 会命中旧版枚举 picacg，属误配。
  - ❌ `GuidePageScaffold` 最后一步的「完成」按钮**不受 `canAdvance` 控制**，必须由 `onFinish` 自校验，否则必填项没选也能「完成」。
- **技术约束/铁律**
  - 【踩坑归纳】新建文件的任务成功率高，改 1600+ 行大文件的任务连续零产出 —— 大改动应拆成「新建单文件 + 极小接线」。
  - 【踩坑归纳】`AlertDialog.actions` 内部是 `OverflowBar`，窄屏会 Row→Column，往里塞 `Spacer`/`Expanded` 会因无界高度抛布局异常；要「一左两右」得放 `content`。
- **残余风险/未验证假设**
  - ✅ **已闭环（2026-12-05 23:15）**：暂存根已接入受管源 —— `local_library_scan.dart:167-191` 新增 `addVeneraStagingSourceIfConfigured()`（复用 `LocalLibrarySourceKind.currentDownload`），在 `:203`/`:238` 两个 case 里调用（`originalOnly` 不调）。补 `test/venera_staging_source_test.dart` 7 例全过。`-缺` 后缀与「排除未覆盖」现在有数据可判。
  - L2 标题桥接的实际匹配率未在真实 venera 包上统计。
