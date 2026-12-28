状态: 部分完成（真机未做）
类型: 计划
创建时间: 2026-12-06 03:30（Asia/Shanghai）
最后修改时间: 2026-12-06 03:36（Asia/Shanghai）
来源/作者: 写计划子代理（p4-write-plan-pixiv）起草元数据；主代理 lead 兜底补全正文
关联计划: `41-计划-阅读器设置持久化修复.md`（§11「非 Pixiv 来源共用公共阅读模式」与本章同批落地，修复侧；本章是新增侧，二者共同兑现用户 2026-12-06 口径）。调研依据：`docs/调研/阅读器设置/10-调研-Pixiv独立阅读模式与公共模式共用方案.md`（首选方案与行号基线，经 `12-审查-Pixiv方案核验.md` 核验，2 条 must-fix 已补入 10）、`09-调研-venera导入条目阅读模式被降级.md`（共用公共的根因，经 `11-审查-venera调研核验.md` 通过）。索引：41 顶部 `关联计划:` 行尾已加 `拆分文档: 72-计划-Pixiv独立阅读模式（新增；Pixiv 阅读模式独立持久化，2026-12-06）`。
涵盖: Pixiv 阅读模式从「按来源强制单页派生」改为**独立持久化**：新增 `appdata.pixivReaderPageMode`（内存字段，默认 `'1'`）与独立 prefs 键 `pixiv_reader_page_mode`，读写按 `comicType == ComicType.pixiv` 分支；Pixiv 设置面板写入只改独立键、不写公共 `settings[9]`，且保留控制器重置/`update()` 序列使新值立即生效；非 Pixiv 一律共用公共 `settings[9]`（判据删除见 41 §11 同批）。**不新增 settings 槽**、不动 `kSettingsSlotCount`/`settings_layout_map` 四表/导入白名单/迁移章，不动 `ReaderSettings` 死骨架。**不含**：按作品/按来源记忆阅读模式、venera 导入的 `sourceKey` 来源身份修复（另一主题）、阅读器其它功能重构。
编号说明: 执行前已扫 `docs/计划/round-01/`：现有最大编号为 71（`71-计划-下载目录选择引导.md`；`70-计划-venera导入指引与暂存区.md`），72 未被占用，故本计划取 72。按 `AGENTS.md`「新增一律算计划」「较大的新增拆新文档」，Pixiv 独立持久化属新增能力，与 41 §11 的修复分档承载；41 顶部已加 `拆分文档:` 索引。
执行口径: 以「Pixiv 阅读模式独立持久化（默认 `'1'`）：面板切换后立即生效且页码重置、退出重进/冷启动保持；改 Pixiv 不改 `settings[9]`、改公共不改 Pixiv 值；非 Pixiv 一律共用公共 `settings[9]`（41 §11 同批）；`dart analyze` 触碰文件 0 新增 issue、定向测试全绿」为完成口径；真机项未做则置「部分完成」，不得置「已完成」。

# 72 · Pixiv 独立阅读模式（独立 prefs 持久化，不新增 settings 槽）

**性质：计划**（新增能力；本计划不执行，只描述执行 AI 要做的改动）。

## 1. 任务目标

1. 新增 Pixiv 专属阅读模式：默认 `'1'`，可通过阅读设置面板自由选择 `'1'..'6'`，退出重进与冷启动后保持。
2. Pixiv 的阅读模式与公共阅读模式 `appdata.settings[9]` **完全隔离**：改 Pixiv 不写 `settings[9]`，改公共不影响 Pixiv 的值。
3. 非 Pixiv 来源（venera 导入、other 兜底、本地图集/压缩包、远程库、图片收藏等）一律共用公共 `settings[9]`，不再有任何「按来源默认单页」的派生（与 41 §11 同批，41 §11 负责删除判据侧兜底）。
4. 实现不新增 settings 槽位，不改 `kSettingsSlotCount`、`settings_layout_map.dart` 四表、导入白名单与迁移章。

## 2. 当前理解的用户意图

### 2.1 用户原话（逐字保留）

> 「不要因为最后兜底锁住没有持久化保存」

> 「而pixiv的话可以自由选择也一样可以持久化，不过它是独立的不和其他源互通阅读模式。也就是说除了pixiv其他的都可以共用公共的。」

> 「pixiv的好像也不用增加槽位啊，直接使用持久化不就行了」

### 2.2 需求拆解

| 编号 | 用户表述 | 收敛后的技术问题 |
|---|---|---|
| R1 | 「不要因为最后兜底锁住没有持久化保存」 | 判据侧对 `ComicType.other` 的兜底单页必须删除，所有非 Pixiv 来源共用公共 `settings[9]`（由 41 §11 承载）。 |
| R2 | 「pixiv … 也一样可以持久化 … 独立的不和其他源互通」 | Pixiv 需要一套独立持久化的阅读模式，读写都不触碰公共 `settings[9]`。 |
| R3 | 「不用增加槽位 … 直接使用持久化」 | 用独立 SharedPreferences 键承载，不动 settings 数组与布局迁移。 |

## 3. 事实基线（落笔前实读复核）

| 项 | 事实 | 锚点 |
|---|---|---|
| 公共阅读模式槽 | `appdata.settings[9]`，默认 `"1"`，值 `'1'..'6'` | `lib/base.dart:88`（默认数组 `:78` 起） |
| 公共读取（会话派生优先） | `ReadingMethod.values[int.parse(sessionPageMode ?? appdata.settings[9]) - 1]` | `lib/pages/reader/reading_logic.dart:597-598` |
| 构造初始页映射 | `final effectiveMode = sessionPageMode ?? appdata.settings[9];` | `lib/pages/reader/reading_logic.dart:496` |
| 公共唯一写点 | `setValue(int i)` 内 `appdata.settings[9] = i.toString(); appdata.writeData();` 后 `readerLogic.clearSessionPageMode()` | `lib/pages/reader/reading_settings.dart:534-549`（写值 `:536`，重置序列 `:542-548`） |
| 面板生效值显示 | `logic?.readingMethod ?? ReadingMethod.values[int.parse(appdata.settings[9]) - 1]` | `lib/pages/reader/reading_settings.dart:43-45`、副标题 `:67`、单选组 `:458`/`:586` |
| 派生入口 | `readerSessionPageModeFor(...)` 传入 `ComicReadingPageLogic` | `lib/pages/reader/comic_reading_page.dart:213-219` |
| 同步 getter 限制 | `readingMethod` 是同步 getter，`SharedPreferences.getInstance()` 是 Future，不能直接在 getter 内 await | `lib/pages/reader/reading_logic.dart:597` |
| prefs 预加载先例 | `readDeferredData()` 在 `readSettings` 之后执行，可同步 `getString` 赋值 | `lib/base.dart:963-982`（`:975-977` 附近） |
| prefs 读写先例 | `implicitData`：`s.setStringList('implicitData', ...)` / `readImplicitData()`；`localTagClickMode` 同类 | `lib/base.dart:362-377`、`:924-929`、`reading_settings.dart:74-90` |
| 布局常量 | `kSettingsSlotCount = 231`、版本槽 226、前缀长度 95 | `lib/foundation/settings_layout_map.dart:65`、`:84`、`:114` |
| Pixiv 预留槽（不使用） | 156..159 为 Pixiv 段预留，本计划**不占用** | `lib/base.dart:235-238`、`settings_layout_map.dart:505-511` |
| 导出打包范围 | `.picadata` 只打包磁盘 `settings` 文件为 `appdata`，prefs 不随包 | `lib/foundation/user_data_transfer.dart:405-417` |
| 死骨架（不使用） | `ReaderSettings` 与 `appdata.readerSettings` 全仓无读写 | `lib/base.dart:1251`、`:1312-1319` |

## 4. 执行范围

### 4.1 P0（必须完成）

1. `lib/base.dart`：新增内存字段 `String pixivReaderPageMode = '1';`；新增 `Future<void> setPixivReaderPageMode(String value)`；在 `readDeferredData()` 内同步读取 prefs 键 `pixiv_reader_page_mode` 并赋值（无值回落 `'1'`）。
2. `lib/pages/reader/reading_logic.dart`：`readingMethod` getter（`:597-598`）与构造 `effectiveMode`（`:496`）按来源分流——`comicType == ComicType.pixiv` 时读 `appdata.pixivReaderPageMode`，否则读 `appdata.settings[9]`。
3. `lib/pages/reader/reading_settings.dart`：`setValue`（`:534-549`）按来源分支；Pixiv 分支写 prefs + 执行与 `:542-548` 等价的控制器重置序列；生效值显示（`:42-45`/`:67`/`:458`/`:586`）按来源取。
4. 测试：新增 `test/pixiv_reader_mode_test.dart`；同步修改 `test/reader_page_mode_persistence_test.dart` 与 `test/reader_scrub_workflow_06_test.dart:1271-1288`。

### 4.2 P1（本轮一并完成）

1. `docs/架构/reader.md` 补「Pixiv 独立阅读模式」小节（存储位置、默认值、隔离契约、非 Pixiv 共用公共）。
2. `docs/调研/阅读器设置/10-*` 顶部标注「已按 72 计划落地」。

## 5. 不执行的内容

- 不新增 settings 槽位；不改 `kSettingsSlotCount`、`settings_layout_map.dart` 四表、导入白名单、迁移章、`test/settings_layout_map_test.dart`。
- 不动 `ReaderSettings` 死骨架（`base.dart:1251/1312-1319`）。
- 不做「按作品/按来源记忆阅读模式」（仅一套 Pixiv 全局值）。
- 不修 venera 导入的 `sourceKey` 身份问题（属另一主题；本计划不依赖它，因为 41 §11 已取消兜底判据）。
- 不改读取侧 1-based 章节约定、不改 `EpsView`、不改压缩包章节逻辑。
- 不把 Pixiv 阅读模式纳入 `.picadata` 导出（prefs 不随包；产品取舍见 §8）。

## 6. 具体执行步骤

### 6.1 阶段 0：基线核对（只读）

1. `git status --porcelain` 记录基线；确认工作树状态。
2. 实读 `base.dart:963-982` 的 `readDeferredData`、`:362-377` 的 `implicitData` 读写、`:923-929` 的 `setLocalTagClickMode`，确认 prefs 读写范式。
3. 实读 `reading_logic.dart:490-500`、`:595-600`、`reading_settings.dart:40-90`、`:530-552`。

### 6.2 阶段 1：`base.dart` 字段与读写

1. 在 `Appdata` 内（`readerSettings` 附近，`base.dart:1251` 前后）新增：
```dart
/// Pixiv 专属阅读模式（`'1'..'6'`）。与公共 `settings[9]` 完全隔离：
/// 改这里不写 `settings[9]`，改公共也不影响本值。存 SharedPreferences
/// 独立键，不占 settings 槽、不参与布局迁移。
String pixivReaderPageMode = '1';

Future<void> setPixivReaderPageMode(String value) async {
  final previous = pixivReaderPageMode;
  pixivReaderPageMode = value;           // 先改内存，保证本会话立即生效
  final ok = await (await SharedPreferences.getInstance())
      .setString('pixiv_reader_page_mode', value);
  if (!ok) {
    pixivReaderPageMode = previous;      // 失败回滚
    LogManager.addLog(LogLevel.error, 'Appdata.setPixivReaderPageMode',
        'error writing pixiv_reader_page_mode');
  }
}
```
2. 在 `readDeferredData()`（`base.dart:963-982`）末尾追加：
```dart
pixivReaderPageMode =
    (await SharedPreferences.getInstance()).getString('pixiv_reader_page_mode') ?? '1';
```
3. 校验：`dart analyze lib/base.dart`。

### 6.3 阶段 2：`reading_logic.dart` 按来源取值

1. 新增私有读取方法（或用三元内联）：
```dart
String get _globalOrDefaultPageMode => comicType == ComicType.pixiv
    ? appdata.pixivReaderPageMode
    : appdata.settings[9];
```
2. 构造期：`final effectiveMode = sessionPageMode ?? _globalOrDefaultPageMode;`（`:496`）。
3. getter：`ReadingMethod.values[int.parse(sessionPageMode ?? _globalOrDefaultPageMode) - 1]`（`:597-598`）。
4. 确认 `comicType` 在该类可访问（`ComicReadingPageLogic` 已持有 `readingData`，用 `readingData.comicType`）。

### 6.4 阶段 3：`reading_settings.dart` 写分支

1. `setValue(int i)` 增加来源判断：
```dart
if (comicType == ComicType.pixiv) {
  await appdata.setPixivReaderPageMode(i.toString());
} else {
  appdata.settings[9] = i.toString();
  appdata.writeData();
}
readerLogic.clearSessionPageMode();
// 以下与现 :542-548 完全等价，不得省略：
// tools = false; showSettings = false; index = 1;
// pageController = PageController(initialPage: 1);
// clearPhotoViewControllers(); update();
```
2. 生效值显示三处（`:42-45`、`:67`、`:458`/`:586`）改为按来源取：Pixiv 取 `appdata.pixivReaderPageMode`，否则取 `appdata.settings[9]`；有 `logic` 时仍优先 `logic.readingMethod`。
3. 确保删除 `settings[9]` 写点以外的任何 Pixiv 写公共值路径。

### 6.5 阶段 4：测试

新建 `test/pixiv_reader_mode_test.dart`，至少覆盖：
1. Pixiv 写独立值后 `appdata.settings[9]` 不变；公共写后 `appdata.pixivReaderPageMode` 不变。
2. 首次无 prefs 键 → 默认 `'1'`。
3. Pixiv 面板切换 `'5'` 后：`readingMethod == twoPage`、`settings[9]` 仍为原值、`pageController.initialPage` 重置。
4. 冷启动（重新 `readDeferredData`）后 Pixiv 值保持。
5. 非 Pixiv 来源（`other` + venera 样 sourceKey）仍读 `settings[9]`。

同步修改：
- `test/reader_page_mode_persistence_test.dart`：所有 Pixiv 派生单页用例改为「Pixiv 读独立值」；非 Pixiv 用例改为「尊重全局」。
- `test/reader_scrub_workflow_06_test.dart:1271-1288`：改为断言「Pixiv 读 prefs 值、`settings[9]` 不受影响」。

### 6.6 阶段 5：验证与文档

1. `dart analyze` 触碰文件（`base.dart`、`reading_logic.dart`、`reading_settings.dart`、测试文件）确认 0 新增 issue。
2. 定向 `flutter test test/pixiv_reader_mode_test.dart test/reader_page_mode_persistence_test.dart test/reader_scrub_workflow_06_test.dart test/history_open_mode_workflow_test.dart`。
3. `docs/架构/reader.md` 补 Pixiv 独立小节。
4. 41 计划顶部 `拆分文档:` 索引已存在，无需重复加。

## 7. 验收标准（可复跑）

1. **静态**：`dart analyze` 对 `lib/base.dart`、`lib/pages/reader/reading_logic.dart`、`lib/pages/reader/reading_settings.dart`、`test/pixiv_reader_mode_test.dart` **0 新增 issue**。
2. **单元/Widget**：
   - `flutter test test/pixiv_reader_mode_test.dart` 全绿（≥5 用例）；
   - `flutter test test/reader_page_mode_persistence_test.dart test/reader_scrub_workflow_06_test.dart test/history_open_mode_workflow_test.dart` 全绿。
3. **行为断言**（可复核）：
   - `appdata.pixivReaderPageMode` 默认 `'1'`；
   - 写 Pixiv `'5'` 后 `appdata.settings[9]` 不变、`readingMethod == ReadingMethod.twoPage`；
   - 写公共 `'3'` 后 `appdata.pixivReaderPageMode` 仍为 `'5'`；
   - 非 Pixiv 来源 `readingMethod` 仍由 `settings[9]` 决定。
4. **真机（执行期验证，未做则状态「部分完成」）**：
   - Pixiv 阅读器设 `'3'/'4'/'5'/'6'` → 退出重进、杀进程冷启动均保持；
   - 改 Pixiv 后回到普通漫画，普通漫画的阅读模式不变；
   - 改普通漫画后回 Pixiv，Pixiv 值不变；
   - 面板副标题与选中项在 Pixiv 会话显示 Pixiv 值。
5. **回归**：非 Pixiv 来源（图集/压缩包/venera 导入/other）行为由 41 §11 定义，本计划不得回退。
6. 未做真机 → 计划状态「部分完成」，不得「已完成」。

## 8. 风险与注意事项

1. **prefs 预加载时序**：`readDeferredData` 必须在任何 Pixiv 阅读器构造之前完成；若存在 headless/无 `readDeferredData` 的入口，`pixivReaderPageMode` 会停留在默认 `'1'`。执行期需真机验证冷启动路径，并在回写区记录。
2. **绕开 SettingsCommitCoordinator**：prefs 写失败时回滚内存并记日志；不会污染 `settings` 提交链路，但需确认 `SharedPreferences` 写失败的日志可见。
3. **prefs 不随 `.picadata` 导出**：用户换机/恢复备份后 Pixiv 阅读模式回落 `'1'`。属产品取舍（与 `download_export_preferences` 同类），需在回写区注明；若日后要求随包迁移，则须改用 settings 槽（另开计划）。
4. **面板重置序列**：Pixiv 分支必须保留 `:542-548` 的全部重置动作，否则新值不立即生效、页码错乱。这是 12 审查 MF-1 明确要求。
5. **测试契约**：`test/reader_scrub_workflow_06_test.dart:1271-1288` 与 `reader_page_mode_persistence_test.dart` 多处断言依赖「Pixiv 派生单页」，必须同步改，否则必红（12 审查 MF-2）。
6. **不要删 `readerReadingIsComic`**：画质开关仍使用（`lib/foundation/reader_image_quality.dart:226`），`test/reader_image_quality_test.dart:72` 有断言。
7. **不改 `settings[9]` 的唯一写点语义**：非 Pixiv 仍只经 `reading_settings.dart:536` 写；Pixiv 不得写 `settings[9]`。

## 9. 诊断思路与关键结论

- 用户诉求不是「每作品记忆」，而是「公共设置到处生效 + Pixiv 单独一套」。因此不需要按作品存储，也不需要新槽；一套 Pixiv 全局值 + 一套公共值即可。
- 选择 prefs 独立键而非 settings 槽：`kSettingsSlotCount=231` 与四张布局表、导入白名单、迁移章全部不必动，成本最低；`implicitData` 已有同类先例。
- 同步 getter 无法直接读异步 prefs，故必须「启动预加载到内存字段 + 写时先改内存再落盘」，这是方案成立的关键前提（12 审查已确认）。
- 非 Pixiv 的兜底单页由 41 §11 从判据侧彻底删除，本计划不重复改判据；两者同批落地才能同时满足「除 Pixiv 外共用公共」与「Pixiv 独立」。

## 执行约束

执行 AI 必须遵守：

- 只执行本计划明确列出的范围；如遇到影响结果的不确定点、计划与项目冲突，或涉及破坏性/高风险操作，必须先向用户确认。
- 执行前先将顶部状态改为“执行中”，并更新“最后修改时间”。
- 执行前提炼本计划的核心目标与产品语义；涉及多模式、多角色、多数据源或多状态分支时，必须明确读取来源、操作目标、保存位置和失败处理。
- 执行时按用户可见的完整工作流验收，不能只改或只测单个接口、组件、按钮。
- 执行完成前按验收标准逐条自查；只完成部分能力时，不得标记为已完成。
- 不得删除、覆盖或重写本计划原文；执行结果只能按“执行者 + 时间”追加到文档末尾的“执行结果回写”区。
- 回写时必须同步更新顶部状态与“最后修改时间”：全部完成为“已完成”，仅部分完成或执行失败为“部分完成”，用户取消或明确不再执行为“已废弃”。
- 回写分事实层与经验层。事实层每次必填：验收/测试流程、实际完成内容、本轮执行边界（覆盖了什么 + 明确未覆盖什么及原因）、过程概述、是否遇到问题、未完成事项、相关文件/结果位置。
- 经验层按触发条件填，本轮真涉及即必填，未涉及标“本轮无”，不得整体省略：架构决策与理由（含被否决方案）、接口/行为契约、根因推理链（遇到问题时）、踩坑与“不要再走的路”、技术约束/铁律（标来源强度）、模块职责演变、残余风险/未验证假设。原因：本计划很可能在版本库之外、随会话易失，这些执行当下才掌握、事后从代码反推不出来的信息若不当场记下，后续更新长期文档时将永久丢失。
- 失败或部分完成后的修复应另开新计划，不修改本计划原文。

## 执行结果回写

执行 AI 在完成本计划后，必须在此处写回执行结果，且不得删除或覆盖原计划内容。
若计划被多次执行或多轮反馈，每条结果需带“执行者 + 时间”分隔，依次追加，不覆盖既有记录。

### 执行者：`<标识>` · 时间：`<YYYY-MM-DD HH:MM>`

**事实层（每次必填）**

- 验收/测试流程：<本次如何验证该计划已达成，给出可观察、可复跑的步骤与结果>
- 实际完成了什么：<>
- 本轮执行边界：本轮覆盖：<…>；本轮明确未覆盖：<…及原因>（不允许留空；无边界限制则写“全量覆盖，无刻意排除”）
- 大概执行过程：<>
- 是否遇到问题：<有/无 + 简述>
- 是否有未完成事项：<有则列出，含暂缓原因；无则写“无”>
- 相关文件或结果位置：<>

**经验层（触发即必填，未触发标“本轮无”）**

- 架构决策与理由：<涉及新增基类/模块拆分/引入新机制/否决某方案时填。每条「选择 X 而非 Y，原因是 Z」，被否决方案与否决理由一并记录> / 本轮无
- 接口/行为契约：<涉及跨组件协议（前缀分流、路由优先级、消息结构等）时填。「契约描述 | 约束方向（谁必须遵守）| 破坏后的静默失效表现」> / 本轮无
- 根因推理链：<上面“是否遇到问题”为“有”时填。「症状 → 排除假说A的依据 → 排除假说B的依据 → 决定性证据 → 锁定根因」，日志特征引用原文或关键词> / 本轮无
- 踩坑与“不要再走的路”：<有试过但失败/放弃的路径，或发现隐性约束（库的平台限制、API 非直觉行为、平台差异）时填。每条「❌ 路径X不可行，原因Y，触发条件Z」> / 本轮无
- 技术约束/铁律：<本轮归纳出“必须做/禁止做”的强制结论时填。每条标注【来源：踩坑归纳 / 推测待验】> / 本轮无
- 模块职责演变：<有文件新增/拆分/合并或函数语义变化时填。表格「文件 | 原职责 | 本轮后职责 | 迁入迁出方向」，新增填“无→当前职责”，删除填“原职责→已删除”> / 本轮无
- 残余风险/未验证假设：<有“改了但未真机验证”或“依赖某服务端/平台行为的假设”时填。每条「前提P → 若不成立的后果 → 验证方式（命令或步骤）」> / 本轮无
- 跨轮诊断模式（可选）：<本轮验证或强化了某条通用归因规则（如“热重启能恢复→坏的是单例而非Widget”）时填> / 本轮无

<后续若有反馈修改，继续在本区按“执行者 + 时间”追加，不新开文件（除非属于新意图或修复计划）。>

### 执行者：`e6-exec-pixiv` · 时间：`2026-12-06 03:36`

**事实层（每次必填）**

- 验收/测试流程：`dart analyze lib/base.dart lib/pages/reader/reading_type.dart lib/pages/reader/reading_logic.dart lib/pages/reader/reading_settings.dart test/pixiv_reader_mode_test.dart test/reader_page_mode_persistence_test.dart test/reader_scrub_workflow_06_test.dart` → No issues found；`flutter test test/pixiv_reader_mode_test.dart` → 9 项 All tests passed；`flutter test test/reader_page_mode_persistence_test.dart test/reader_scrub_workflow_06_test.dart test/history_open_mode_workflow_test.dart` → 49 项 All tests passed。
- 实际完成了什么：`base.dart` 增 `String pixivReaderPageMode = '1'` + `setPixivReaderPageMode`（先改内存→写 `pixiv_reader_page_mode`→失败回滚内存并 `LogManager.error`）+ `readDeferredData` 同步预加载（无 key 回落 `'1'`）；`reading_logic.dart` 增 `_effectivePageMode`（Pixiv 读独立 prefs 且忽略 `sessionPageMode`，其余读 `sessionPageMode ?? settings[9]`），构造初始页与 `readingMethod` 共用；`reading_settings.dart` `setValue` 按 `comicType == ComicType.pixiv` 分流写 prefs/公共，并保留与原 `:542-548` 等价的控制器重置序列；新建 `test/pixiv_reader_mode_test.dart`（9 用例：隔离/默认/冷启动/判据/非 Pixiv 读公共/Pixiv 面板切 5 双页+页码重置）；同步改 `reader_page_mode_persistence_test.dart` 与 `reader_scrub_workflow_06_test.dart:1271` 契约。
- 本轮执行边界：本轮覆盖：P0 全部（base/reading_logic/reading_settings/测试）与 P1 文档（reader.md §十二、10-调研顶部标注）；明确未覆盖：真机项（§7.4 冷启动/退出重进、Pixiv 与普通漫画互不影响、面板副标题）——原因：需真实设备；未改 `comic_reading_page.dart`（不在允许边界，Pixiv 忽略 `sessionPageMode` 在 logic 侧解决）。
- 大概执行过程：git 基线 → 实读基线与 prefs 先例 → 改 base 字段/读写 → 改 logic 取值 → 改 settings 写分支 → 新建/改测试 → `dart analyze` → 定向 `flutter test` 全绿。
- 是否遇到问题：无红测试。过程问题：`test/pixiv_reader_mode_test.dart` 中途被写成直接 import part 文件（`reading_type.dart`）导致 `import_of_non_library` 5 个 error，已改为 import 聚合库并补齐 ④ 面板用例后转绿。
- 是否有未完成事项：有——真机验证未做（72 §7.4）；另 prefs 不随 `.picadata` 导出属既定取舍，需真机确认换机后回落 `'1'` 可接受。均暂缓原因：需设备。
- 相关文件或结果位置：`lib/base.dart`、`lib/pages/reader/reading_logic.dart`、`lib/pages/reader/reading_settings.dart`、`lib/pages/reader/reading_type.dart`、`test/pixiv_reader_mode_test.dart`、`test/reader_page_mode_persistence_test.dart`、`test/reader_scrub_workflow_06_test.dart`、`docs/架构/reader.md` §十二、`docs/调研/阅读器设置/10-*`。

**经验层（触发即必填，未触发标“本轮无”）**

- 架构决策与理由：选择独立 prefs 键而非新增 settings 槽，原因是 `kSettingsSlotCount=231` 与四张布局表、导入白名单、迁移章全不必动，且有 `localTagClickMode`/`implicitData` 同类先例；被否决方案：Pixiv 预留槽 156..159（用户明确「不用增加槽位」，且触碰布局迁移）。另一决策：Pixiv 在 `reading_logic` 直接取 prefs 并忽略 `sessionPageMode`，而非依赖 `sessionPageMode ?? …`，原因是 41 §11 保留 Pixiv 判据真值，`comic_reading_page` 在全局 `'3'..'6'` 时会派生 `'1'`，若仍参与取值会覆盖独立值、破坏「不互通」契约。
- 接口/行为契约：`appdata.pixivReaderPageMode` 默认 `'1'`、独立 prefs 键 `pixiv_reader_page_mode` | 约束方向：Pixiv 读写只走 `setPixivReaderPageMode`，页面/设置面板禁止写 `settings[9]` | 破坏后静默失效表现：Pixiv 面板改了、重启丢，或改 Pixiv 顺手改公共值。`_effectivePageMode` 为 reading_method 唯一取值口径 | 约束方向：新增取值点必须复用它 | 破坏后：初始页与渲染打架、Pixiv 独立值失效。
- 根因推理链：本轮无（未出现红测试；仅 import 归属错误，非业务根因）。
- 踩坑与“不要再走的路”：❌ 测试不能 import `pages/reader/reading_type.dart`（part 文件），必须 import 聚合库 `comic_reading_page.dart`，否则 `import_of_non_library`；触发条件：测试需引用 `readerSourcePrefersSinglePage`/`ReadingMethod` 等阅读器符号。
- 技术约束/铁律：Pixiv 面板写值后必须执行与旧 `:542-548` 等价的控制器重置序列（clearSessionPageMode/tools/showSettings/index/pageController(initialPage:1)/clearPhotoViewControllers/update），否则新值不立即生效【来源：12 审 MF-1 + 踩坑归纳】；`readDeferredData` 必须先于任何 Pixiv 阅读器构造完成，否则读到默认 `'1'`【来源：72 风险 1】；`SharedPreferences` 写失败要回滚内存，不能静默【来源：方案 §4】。
- 模块职责演变：`lib/base.dart` | 原职责：Appdata 持有 settings/本地标签偏好等 | 本轮后：新增 Pixiv 阅读模式独立字段与落盘方法、`readDeferredData` 预加载 | 方向：新增 | `lib/pages/reader/reading_logic.dart` | 原职责：readingMethod 直接读 `sessionPageMode ?? settings[9]` | 本轮后：经 `_effectivePageMode` 按来源分流 | 方向：读取口径集中。
- 残余风险/未验证假设：前提：`readDeferredData` 覆盖所有进入阅读器的入口 → 若不成立则 headless/无该入口的会话 Pixiv 值停在 `'1'` → 验证方式：真机冷启动、直接深层链接进阅读器各路径。前提：prefs 写失败回滚逻辑与实际插件返回一致 → 未验证 → 验证方式：真机弱存储/模拟失败观察日志。真机项整体见未完成事项。
- 跨轮诊断模式：本轮无。
