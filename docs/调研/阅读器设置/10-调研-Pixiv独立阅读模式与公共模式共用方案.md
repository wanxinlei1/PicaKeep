# 10-调研-Pixiv 独立阅读模式与公共阅读模式共用方案

- 状态: 已完成（参考、非执行）
- 创建时间: 2026-12-06
- 最后修改时间: 2026-12-06 03:12（按 12 审查打补丁）
- 落地状态: **已按 72 计划落地（2026-12-06）**——Pixiv 独立 prefs 键 `pixiv_reader_page_mode`、`_effectivePageMode` 按来源取值、非 Pixiv 共用 `settings[9]`；代码与定向测试完成，真机待验证。
- 作者: r8-pixiv-mode（只读调研子代理）
- 关联:
  - [41-计划-阅读器设置持久化修复.md](../../计划/round-01/41-计划-阅读器设置持久化修复.md)（§10 本地图集早退已落；§11 待追加「非 Pixiv 共用公共」修复）
  - 阅读器设置调研 01~08（存储链路 / 各来源持久化现状 / 图集不保存）
  - [60-调研-venera 导入功能重合对照.md](../../计划/round-01/60-调研-venera导入功能重合对照.md)、[69-计划-venera包导入.md](../../计划/round-01/69-计划-venera包导入.md)
  - [docs/架构/reader.md](../../架构/reader.md) §十二「阅读模式与按来源单页默认」

> 说明：本文为只读调研结论，**不含任何执行动作**；所有行号以本次实读为准，并列出与任务书给定行号的漂移（见 §0.3）。

## 用户原文与需求理解

### 用户原文（逐字）

1. 「不要因为最后兜底锁住没有持久化保存」
2. 「而pixiv的话可以自由选择也一样可以持久化，不过它是独立的不和其他源互通阅读模式。也就是说除了pixiv其他的都可以共用公共的。」

后续补充（方案前提变更，来自主代理转述的用户原话）：

3. 「pixiv的好像也不用增加槽位啊，直接使用持久化不就行了」

### 需求拆解

**【事实】两部分需求（拆开看）：**

- **需求一（修复，非 Pixiv 共用公共）**：除 Pixiv 外，所有阅读来源——venera 导入的 `local_download::` 条目、`ComicType.other` 兜底桶、本地图集/压缩包、远程库单话、图片收藏等——**必须共用同一个公共阅读模式设置**（现有 `appdata.settings[9]`，`'1'..'6'`，默认 `'1'`）。任何来源都**不得**因为「最后兜底 / 默认单页」把它降级成单页；用户设置必须持久化且在所有来源生效。这正是「不要因为最后兜底锁住没有持久化保存」的诉求。
- **需求二（新增，Pixiv 独立）**：Pixiv 有**一套独立的**阅读模式设置，可自由选择、可持久化，但**不与公共设置互通**：改 Pixiv 不影响公共，改公共不影响 Pixiv。「除了 pixiv 其他的都可以共用公共的」。

**【事实】方案前提已变更（用户第三条）**：**不再以「新增 settings 槽」为主方案**，改为「Pixiv 阅读模式直接用独立持久化（SharedPreferences）存」。因此本文以「独立 prefs key」为首选方案，槽位方案降为次选对比。

## 0. 关键事实基线与行号核对

### 0.1 存储链路（实读）

| 项 | 事实 | 文件:行号 |
|---|---|---|
| 公共阅读模式槽 | `appdata.settings[9]`，数组默认 `"1"`（注释 `//9`），值 `'1'..'6'` | `lib/base.dart:88`（默认数组 `:78` 起） |
| 读取（会话派生优先） | `ReadingMethod.values[int.parse(sessionPageMode ?? appdata.settings[9]) - 1]` | `lib/pages/reader/reading_logic.dart:597-598` |
| 读取（构造初始页映射） | `final effectiveMode = sessionPageMode ?? appdata.settings[9];` | `lib/pages/reader/reading_logic.dart:496` |
| 唯一写点 | `setValue(int i)` 内 `appdata.settings[9] = i.toString(); appdata.writeData();` 随后 `readerLogic.clearSessionPageMode()` | `lib/pages/reader/reading_settings.dart:534-549`（写值在 `:536`） |
| 生效值显示（无 logic 回退） | `logic?.readingMethod ?? ReadingMethod.values[int.parse(appdata.settings[9]) - 1]` | `lib/pages/reader/reading_settings.dart:43-45` |
| 面板副标题 | `[ ... ][effectiveMethod.index]` | `lib/pages/reader/reading_settings.dart:60-67` |
| 面板模式候选组 | `buildReadingMethodSetting(effectiveMethod)`，`groupValue: effectiveMethod.index + 1` | `lib/pages/reader/reading_settings.dart:458`、`:585-586` |
| 会话派生入口 | `readerSessionPageModeFor(comicType, sourceKey, hasEp, eps, globalPageMode: appdata.settings[9])` | `lib/pages/reader/comic_reading_page.dart:213-219` |
| `sessionPageMode` 字段 | `String? sessionPageMode;`（`null`=沿用全局） | `lib/pages/reader/reading_logic.dart:198` |
| `clearSessionPageMode()` | `sessionPageMode = null;` | `lib/pages/reader/reading_logic.dart:610-611` |

### 0.2 派生纯函数（实读）

- `readerSourcePrefersSinglePage({comicType, sourceKey, hasEp, eps})` — `lib/pages/reader/reading_type.dart:35-50`：
  - `:41` `if (comicType == ComicType.pixiv) return true;`
  - `:42` `if (comicType != ComicType.other) return false;`
  - `:44-48` other 桶：漫画源集合 / `custom_` / `local_album` 均 `return false`；
  - `:49` `return !(hasEp && eps != null && eps.length > 1);` ← **「最后兜底单页」就在这里**（other 桶里既非漫画源、非 custom_、非 local_album 时，无多话即判单页）。
- `readerSessionPageModeFor(...)` — `lib/pages/reader/reading_type.dart:56-72`：`preferSinglePage` 为真且全局非 `'1'/'2'` 时返回 `'1'`，否则 `null`（不写盘）。
- `readerReadingIsComic(sourceKey)` — `lib/foundation/reader_image_quality.dart:226-227`，按小写比对 `kReaderComicSourceKeys`。

### 0.3 任务书给定行号 vs 实读（漂移登记）

| 任务书给定 | 实读 | 说明 |
|---|---|---|
| `base.dart:70` 默认 `'1'` | `lib/base.dart:88` | 默认数组在 `:78` 起，`[9]` 对应第 88 行 |
| `base.dart:1169` `ReaderSettings` 实例 | `lib/base.dart:1251` | `ReaderSettings readerSettings = ReaderSettings();` |
| `base.dart:1230-1237` `ReaderSettings` 类定义 | `lib/base.dart:1312-1319` | 6 个字段 |
| `reading_logic.dart:598` | 一致 | ✓ |
| `reading_settings.dart:536` 写点 / `:42-45/67/458/586` 生效显示 | 一致 | ✓ |
| `comic_reading_page.dart:212-218` | `lib/pages/reader/comic_reading_page.dart:213-219` | `:212` 是注释行，派生调用跨 `:213-219`（§0.1/§2.3/§10 均已用此范围） |
| `settings_layout_map.dart:53/62/65` | 一致（`:53` 前缀冻结声明、`:62` 布局构成、`:65` `kSettingsSlotCount=231`） | ✓ |

### 0.4 `ReaderSettings` 死骨架（实读）

- 实例：`lib/base.dart:1251` `ReaderSettings readerSettings = ReaderSettings();`
- 定义：`lib/base.dart:1312-1319`，字段 `readerType / readerDirection / readingDirection / pageTurningInterval / preload / readingBounds`。
- **【事实】全仓除定义与实例外，无任何读写点**（本次检索 `readerSettings.` / `ReaderSettings` 仅命中 `base.dart` 两处）→ 确为**死骨架**，没有任何序列化 / 落盘通道。

## 1. 槽位可用性（背景，非主方案）

**【事实】布局总览**（`lib/foundation/settings_layout_map.dart`）：

- 布局 = 前缀 0..94（冻结 95 项，`kSettingsLayoutPrefixLength=95` @ `:114`）+ 重排区 95..225（131 项）+ 版本槽 226 + 扩展段 227..230（4 项）= **231**；`kSettingsSlotCount = 231` @ `:65`；版本槽固定 226 @ `:84`。
- **Pixiv 模块段 = 146..159**（10 活 + 4 预留）@ `:344-350`；**Pixiv 预留区 = 156..159** @ `:505-511`（`ownerNote` 明确「Pixiv 模块…扩展」）。
- 冻结区 0..94 **不经过映射表**；重排区 95..225 内新增功能**只能占本模块段尾预留槽**，且需先在 057 登记表登记（`settings_layout_map.dart:40-52` 维护规则）。

**【事实】部分已知槽语义（以 `base.dart` 默认数组注释 + 消费点为准）：**

| 槽 | 默认 | 语义 | 依据 |
|---:|---|---|---|
| 0 | `1` | 点按翻页 | `reading_settings.dart:31/97` |
| 7 | `1` | 音量键翻页 | `reading_settings.dart:32` |
| 9 | `1` | **阅读模式（公共）** | `base.dart:88`、`reading_settings.dart:536` |
| 14 | `1` | 阅读常亮 | `reading_settings.dart:33` |
| 18 | `0` | 低亮度 | `reading_settings.dart:34` |
| 27 | `0` | 主题 | `base.dart:1352`（`_Settings.theme`） |
| 32 | `0` | 深色模式 | `base.dart:1358`（`_Settings.darkMode`） |
| 81 | `2` | 阅读背景 | `base.dart:160` |
| 92 | `0` | 本地图集图片排序 | `base.dart:171` |
| 102 | `{}` | 图集合集外壳目录识别 JSON | `base.dart:181` |
| 127 | `980` | 阅读最大显示宽度 px | `base.dart:206` |
| 130 | `''` | 阅读器图像管线策略（派生槽） | `base.dart:209` |
| 156..159 | `''` | **Pixiv 段预留槽（阶段二）** | `base.dart:235-238` |
| 221 | `''` | 版本化漫画源管理 JSON（派生槽） | `base.dart:300` |
| 226 | `''` | layoutVersion（仅迁移模块可写） | `base.dart:305` |

**【未确认】** 33/35/40/41/43/44/49/52/55/57/63/70/76/83 等冻结前缀槽的具体语义本次未逐槽核对（原槽位方案已非主方案，不再逐槽展开）。**【事实】** 95..225 的已登记占用与预留以 `settings_layout_map.dart` 的 `kSettingsLayoutSegment`（`:286-386`）/ `kSettingsLayoutReservedRange`（`:445-549`）为唯一真相，其中 192..199、204..206、209、216..218、222..225 等为各模块段尾预留空位。

> 结论：槽位方案技术上可行（把 Pixiv 阅读模式放 156），但需同步改默认数组、段表 active/reserved 计数、预留区范围、`settings_layout_map_test`，并登记 057；**用户的第三条原话明确否掉了这条路**，故不作主方案。

## 2. 首选方案：Pixiv 阅读模式用独立 SharedPreferences key 持久化

### 2.1 现有 prefs 通道盘点（实读，说明「有无统一封装 / 键常量表」）

**【事实】项目无全项目统一 prefs 封装**（部分模块自带轻量封装，如 `illust_folder_preferences.dart:10-17`、`announcement_service.dart:223-238`，可注入 loader），其余模块直接 `SharedPreferences.getInstance()`，键多为字面量或模块内常量。代表性调用点：

- `lib/base.dart`：`implicitData` 读写在 `:362-377`（`setStringList("implicitData", ...)` / `getStringList`）；`localTagClickMode` 独立键在 `:924-929`（`setString`）与 `:975`（读）；`localSearchSmartMatch` 在 `:931-936` / `:976`；`firstUse` 在 `:910-913`；`settings` 镜像在 `:512`、`:941`。
- 【事实】「独立 prefs 字段、不进 versioned settings」的**现成先例**：`localTagClickMode`（`base.dart:68` 注释明确「不放进 settings 数组…沿用 searchHistory/favoriteTags 的独立 prefs 字段模式」）、`localSearchSmartMatch`（`base.dart:931-936`）、以及 P2「首页显示单张图片」走 `implicitData[1]`（`reading_settings.dart:75-89` 写、`base.dart:362-377` 落盘）。
- 模块自带键常量的先例：`kDownloadExportPreferencesPrefsKey`（`lib/foundation/download_export/download_export_preferences.dart:157-183`，读 `:157-166` 永不抛、写 `:172-183` 失败抛 `StateError`）；`kVeneraStagingRootPrefsKey`（`lib/pages/settings/import_guide_page.dart:1110-1111`）；`_prefsKey`（`lib/foundation/download_migration_controller.dart:505-547`）。
- 结论：**新增一个 `pixiv_reader_page_mode` 键完全符合项目既有「独立 prefs 字段」模式**，不需要统一封装也能落地。

### 2.2 是否完全不动布局相关表（明确回答）

**【事实】回答：是。** 采用独立 prefs key 方案时，以下**全部不动**：

| 对象 | 是否改动 | 依据 |
|---|---|---|
| `base.dart` 默认 `settings` 数组（长度 231） | **否** | 独立 prefs 字段不进入 `settings`（先例 `localTagClickMode` 见 `base.dart:59-68` 注释：进 settings 会改 live 长度触发迁移阻断） |
| `kSettingsSlotCount`（231） | **否** | 同上，不加槽 |
| `settings_layout_map.dart` 四张表（映射/反向/段/预留） | **否** | 不加槽，无索引 |
| `test/settings_layout_map_test.dart` | **否** | 正反表与段算术无变化 |
| `user_data_transfer.dart` 导入白名单/受保护清单/`_importSettings` | **否** | 不走 settings 数组，导出打包的是磁盘 `settings` 文件（`user_data_transfer.dart:405-417`），prefs 键不在其中，天然不参与导入 |
| `settings_commit` 受保护槽清单 | **否** | 不新增受保护 settings 槽 |
| 迁移章 / 版本章（226） | **否** | 不触碰布局版本 |

**【事实】** `base.dart` **文件本身会新增**一个字段与读写方法（仿 `implicitData`/`localTagClickMode`），但**默认 `settings` 数组不动**——这两点不矛盾。

### 2.3 改造清单（新增独立 prefs 键 `pixiv_reader_page_mode`）

**【推断】最小改动落点：**

1. `lib/base.dart`：
   - 新增字段（仿 `implicitData`/`localTagClickMode`，放在 `:68` 附近或 `implicitData` 旁）：
     ```dart
     /// Pixiv 独立阅读模式（'1'..'6'）；独立 prefs，不进 versioned settings。
     /// 默认 '1'（沿用旧 Pixiv 单页呈现，见调研 §2.5）。
     String pixivReaderPageMode = '1';
     ```
   - 新增写方法（仿 `setLocalTagClickMode` @ `:924-929`）：
     ```dart
     Future<void> setPixivReaderPageMode(String value) async {
       pixivReaderPageMode = normalize(value);       // '1'..'6'
       final s = await SharedPreferences.getInstance();
       final ok = await s.setString('pixiv_reader_page_mode', pixivReaderPageMode);
       if (!ok) { /* 记日志 + 由调用方提示，见 §4 */ }
     }
     ```
   - 在 `readDeferredData()`（`lib/base.dart:963-982`，`implicitData` 旁 `:977`）新增读：
     ```dart
     pixivReaderPageMode = s.getString('pixiv_reader_page_mode') ?? '1';
     ```
2. `lib/pages/reader/reading_logic.dart`：新增「有效模式」取值，Pixiv 读 prefs，其余读 `settings[9]`：
   ```dart
   String get effectivePageMode =>
       data.comicType == ComicType.pixiv
           ? appdata.pixivReaderPageMode
           : (sessionPageMode ?? appdata.settings[9]);
   ```
   并把构造期 `:496` 的 `final effectiveMode = sessionPageMode ?? appdata.settings[9];` 改为 `final effectiveMode = effectivePageMode;`（**注意**：此时 `effectivePageMode` 依赖 `data`/`sessionPageMode` 已就绪，构造体内顺序需保证 `sessionPageMode` 先读入），把 `:597-598` 的 `readingMethod` 改为 `ReadingMethod.values[int.parse(effectivePageMode) - 1]`。这样初始页 `_getPage/_getIndex`（`:469-488`）与渲染共用同一 Pixiv 值。
3. `lib/pages/reader/comic_reading_page.dart:213-219`：Pixiv 不再走「强制单页派生」。方案二选一（推荐前者）：
   - (推荐) `sessionPageMode` 传入改为「仅非 Pixiv 才调用派生」，Pixiv 传 `null`；实际取值由 `effectivePageMode` 读 prefs 负责：
     ```dart
     final sessionPageMode = readingData.comicType == ComicType.pixiv
         ? null
         : readerSessionPageModeFor(... globalPageMode: appdata.settings[9]);
     ```
   - 或直接把 `readerSourcePrefersSinglePage` 的 Pixiv 分支删掉（见 §3 与 §5），让派生恒为 `null`。
4. `lib/pages/reader/reading_settings.dart`：
   - `setValue(int i)`（`:534-549`）按来源分支：Pixiv → `await appdata.setPixivReaderPageMode(i.toString())` 并令 `readerLogic.sessionPageMode` 保持由 prefs 驱动（即不写 `settings[9]`）；非 Pixiv → 维持原逻辑（写 `settings[9]` + `writeData()` + `clearSessionPageMode()`）。
   - **【must-fix·12 审查】控制器重置序列不可省**：现有非 Pixiv 流程在 `:538-548` 依次执行 `clearSessionPageMode()` / `tools=false` / `showSettings=false` / `index=1` / `pageController=PageController(initialPage:1)` / `clearPhotoViewControllers()` / `update()`。Pixiv 分支写 prefs 后**仍须执行与 `:542-548` 等价的 logic 重置 + `update()`**，并按新模式用 `_getPage/_getIndex`（`reading_logic.dart:469-488`）重算初始页（即 `PageController(initialPage: <新模式对应页>)`，不能照抄 `initialPage:1`）。否则面板切换后页码不重置、视图不 `update`，新值不能立即生效。
   - 生效值显示 `:43-45`：`logic?.readingMethod` 已按 `effectivePageMode` 返回，Pixiv 自动显示 prefs 值；无 logic 回退仍 `settings[9]`（**Pixiv 无 logic 时无法感知 prefs**，属可接受降级，见 §4 风险）。`:60-67`、`:458`、`:585-586` 均由 `effectiveMethod` 派生，无需单独改。

**判据统一用 `comicType == ComicType.pixiv`**（`ComicType` 定义见 `lib/foundation/def.dart:5-18`，Pixiv 有专属 `ComicType.pixiv`，第十八轮起不再归 `other`，见 `download_model.dart:28-30`）。

### 2.4 导入导出 / 云备份兼容性

- **【事实】`.picadata` 不携带该键**：导出把磁盘 `settings` 文件原样改名 `appdata` 打包（`user_data_transfer.dart:405-417`），导入只处理 `appdata`/`settings`（`:940-1114`）。prefs 键不在该文件内，因而**不会**随 `.picadata` 导出/导入。
- **【事实】项目内未发现云备份功能**（检索 `cloudBackup`/`webdav`/「云备份」仅命中 `user_data_transfer.dart:116` 注释提及原项目 webdav 槽用法，无实现）。
- **【推断】可接受**：阅读模式属**设备级 UX 偏好**，与「首页显示单张图片」(`implicitData[1]`)、`localTagClickMode` 等同类——这些 prefs 字段同样不随 `.picadata` 迁移，已是既定且被接受的口径（`download_export_preferences.dart:11` 明确「不随 `.picadata` 导出包迁移（用户 2026-11-28 已接受）」）。影响：换机/恢复备份后 Pixiv 阅读模式回落默认 `'1'`，需用户重设；不影响其余数据。
- **【对照风险】** `operation_queue_notification_settings.dart:6-8` 曾明确「必须随 `.picadata` 导出/导入迁移，所以**不能**走 SharedPreferences」——若产品要求 Pixiv 阅读模式也必须随备份迁移，则 prefs 方案不满足该硬约束，需改回 settings 槽。**这是本方案唯一需要主代理/用户确认的取舍**（见 §10 未确认项）。

### 2.5 默认值与存量迁移

- **【推断】推荐默认 `'1'`（固定），而非回落 `settings[9]`**：当前 Pixiv 在全局非 `'1'/'2'` 时被强制派生单页（`reading_type.dart:41` `return true` + `:56-71`）。若默认取 `settings[9]`（用户当前可能是 `'5'` 双页），升级后 Pixiv 会突然变双页，违反「保持现状」直觉；固定 `'1'` 则保持「Pixiv 单页」既有体验，用户可再自选。
- 存量平滑：无该 key 的旧用户读取返回 `null` → 取 `'1'`，无需迁移脚本、无需写盘；首次在 Pixiv 会话改模式时写入。
- **【推断】** 若产品偏好「Pixiv 初始继承公共值」，可改读取为 `s.getString('pixiv_reader_page_mode') ?? appdata.settings[9]`，但需注意此时 `settings[9]` 必须在读取时机已就绪（`readDeferredData` 在 `readSettings` 之后，`settings` 已就绪，可满足）。二者取一，**推荐固定 `'1'`**。

## 3. 修复部分（非 Pixiv 一律共用公共模式）—— 追加 41 §11

**【事实】根因**：`readerSourcePrefersSinglePage`（`reading_type.dart:35-50`）对 `ComicType.other` 桶在「非漫画源、非 `custom_`、非 `local_album`」时，走 `:49` `return !(hasEp && eps.length > 1)` → 无多话即判单页，于是 venera 导入条目（`sourceKey='other'`，见 §5）、远程库无 eps 单话、无源图片收藏等**被兜底锁成单页**，且会话派生只返回 `'1'` 不落盘 → 「最后兜底锁住没有持久化保存」原样出现。

**【推断】最小修复**：把 `readerSourcePrefersSinglePage` 对**非 Pixiv 来源一律 `return false`**，即删除 `:42-49` 的 other 桶判定（漫画源集合 / `custom_` / `local_album` / 多话兜底全部不再需要），只保留 Pixiv 分支（Pixiv 改由独立模式接管，若与 §2 同批落地则该分支也可删）。判据仍统一收口在这一纯函数，页面层不另写来源判断。

**受影响行为（修复后 = 全部尊重 `settings[9]`）：**

| 来源 | 修复前 | 修复后 |
|---|---|---|
| venera 导入条目（`local_download::`，`sourceKey='other'`） | 无 eps → 单页 | 尊重公共 `settings[9]` |
| `ComicType.other` 兜底 | 无多话 → 单页 | 尊重公共 |
| 本地图集 / 本地压缩包 | 已在 41 §10 早退为 false（尊重全局） | 保持 false（被更宽规则覆盖，行为一致） |
| 远程库单话（无 eps） | 单页 | 尊重公共 |
| 远程库/收藏多话 | 尊重全局 | 尊重全局（不变） |
| 图片收藏（`sourceKey` 空 / `local_album`） | 空则单页 | 尊重公共 |
| 具名漫画源（jm 等）、`custom_*`、copy_manga | 尊重全局 | 尊重全局（不变） |
| Pixiv | 强制单页（派生 `'1'`） | 由 §2 独立模式接管，不再强制单页 |

**与 41 §10 的合并**：§10 只为 `local_album` 加了早退（`:46-48`）。§11 把早退放宽为「非 Pixiv 全 false」后，`local_album` 早退被**更宽规则覆盖**（结果一致，不再需要单列，可删除或保留为注释说明历史）。§11 是 §10 的超集。**收尾建议（should-fix·12 审查）**：`reading_type.dart:46-48` 的 `local_album` 早退在「非 Pixiv 全 false」后成为不可达分支，**保留无害**（结果一致、不改行为），补一行历史注释说明它来自 41 §10 即可，不必删除。

## 4. 风险与失败处理（绕开 SettingsCommitCoordinator 是否造成分裂）

- **【事实】`settings[9]` 走 `SettingsCommitCoordinator`（disk 权威 + prefs 镜像）**：写入路径为 `reading_settings.dart:536` 设值 → `appdata.writeData()`（`base.dart:919-922`）→ `_updateSettings()` → `settingsCommit.commitCapturedSnapshot`（`base.dart:895-898`），公共设置有一致性保障。注：`base.dart:402-408` 是 `setSearchMode` 的 `commitPatch` 示例（commitPatch 另一入口），不是 `settings[9]` 写点。`implicitData` 则**绕过**协调器、直接 `s.setStringList`（`base.dart:362-365`）。
- **【推断】绕开协调器不会与 `settings[9]` 产生分裂**：`pixiv_reader_page_mode` 是**独立键、独立权威**，从不参与 `settings` 数组的 disk/prefs 双写，二者互不覆盖，因此不存在「disk 与 prefs 镜像不一致」这类**跨源**分裂。
- **【事实】`implicitData` 先例的失败处理偏弱**：`reading_settings.dart:75-89`（实读 `:74-90`）中「首页显示单张图片」用 `unawaited(appdata.writeImplicitData())`（`:84`），写失败仅静默（fire-and-forget），无回滚提示。
- **【推断】建议改进**：`setPixivReaderPageMode` 用 `await s.setString(...)` 并在 `ok==false` 时记 `LogManager` + 由调用方（设置面板）提示，避免「看着改了、重启丢」。同时**内存值先更新**，UI 立即反映；持久化失败不阻断本次会话（与 `download_export_preferences.dart:172-183` 抛 `StateError` 由调用方捕获的模式一致）。
- **【未确认】Pixiv 无 logic 的面板回退**：`reading_settings.dart:43-45` 在无 `ComicReadingPageLogic` 时回退 `settings[9]`，此时无法感知 Pixiv prefs；仅影响「独立 pump 面板」的显示，不改写，属可接受降级（与现有 P2/无 logic 回退同性质）。

## 5. venera sourceKey 附加修复评估

- **【事实】** venera 导入条目在本地库里 `DownloadType` 为 `other` → `comicTypeForDownloadType(other)=ComicType.other`（`download_model.dart:31-33`）、`sourceKeyForDownloadType(other)='other'`（`download_model.dart:102-103`）；本地阅读数据透传 `sourceKey: _sourceKeyForDownloadType(type)`（`local_library.dart:504`，转调 `download_model.dart:80`）。
- **【推断】只取消兜底判据即可满足「共用公共」**：修复后 `readerSourcePrefersSinglePage` 对 `ComicType.other` 一律 `false`，venera 条目（`sourceKey='other'`）已改走公共 `settings[9]`。**因此「阅读模式共用」不依赖修改 venera 导入侧的 `sourceKey`**。
- **【推断】** 但 `sourceKey='other'` 会**丢失来源身份**，连带影响：来源视图归类、标签隔离、本地详情推荐 scope（`download_model.dart:64-79` 注释即为此表单一入口）、`readerReadingIsComic` 高清判据等。这属**「venera 导入来源身份」另一主题**，不应并入本次修复（否则混淆「阅读模式」与「来源身份」两条线）。建议另开待办/计划，不在 41 §11 处理。

## 6. 测试契约（`test/reader_page_mode_persistence_test.dart`）

**【事实】现文件行号（实读 444 行）：**

**修复部分（§11）需改：**

| 用例 | 行号 | 改动 |
|---|---|---|
| `多话远程库不单页；无 eps 的远程库单页` | `:235-252` | 第二条 `:244-251` `无 eps 远程库 → isTrue` 改为 **isFalse**，标题同步改「无 eps 远程库也尊重全局」 |
| `大小写与空白归一：komiic 命中集合` | `:138-147` | 仍 false，无需改 |
| 其余非 Pixiv 用例（`:92-136`、`:199-233`、`:254-263`） | — | 期望 false/null，修复后仍成立 |

**Pixiv 独立（新增计划）需改：**

| 用例 | 行号 | 改动 |
|---|---|---|
| `Pixiv 恒单页；全局 1/2 早退，其余派生成 1` | `:149-182` | 旧「强制单页」契约失效，改为覆盖「Pixiv 读独立 prefs 值」 |
| `Pixiv 设 5：settings 仍 5，readingMethod 为会话派生单页` | `:286-303` | 改为「设 prefs=`'5'` → `readingMethod==twoPage` 且 `settings[9]` 不受影响」 |
| `Pixiv 会话（全局 5）副标题为「从左至右」` | `:384-400` | 改为「Pixiv prefs 默认 `'1'`（或设值）→ 副标题对应」 |
| 构造/退出不改 `settings[9]` 组 | `:266-381` | 保留，Pixiv 用例断言 `settings[9]` 恒不变（更严） |

**补充契约（must-fix·12 审查，易漏）：** `test/reader_scrub_workflow_06_test.dart:1271-1288` 亦属测试契约——该用例 `mount(..., mode:'5', type: ComicType.pixiv)`，断言 `appdata.settings[9] == '5'` 且 `logic.readingMethod == leftToRight`（`:1272-1277`），即「Pixiv 会话派生单页」契约。Pixiv 改读独立 prefs 后语义变为「Pixiv 读 prefs 值、`settings[9]` 不受影响」，需同步改断言（默认 prefs `'1'` 下数值可能仍碰巧通过，但契约描述已失真）。

**新增建议用例：** ①Pixiv 独立写不影响 `settings[9]`、公共写不影响 pixiv prefs；②首次无 key → 默认 `'1'`；③`setPixivReaderPageMode` 落盘后 `SharedPreferences.getString('pixiv_reader_page_mode')` 读到；④非 Pixiv（jm/other/local_album/venera `other`）一律读 `settings[9]`（§11）。

**注意：** 现有 `:432-443` 的 P2 用例演示了 `SharedPreferences.setMockInitialValues` 模式，新增 Pixiv prefs 用例可照抄。

## 7. 架构文档同步

**【事实】`docs/架构/reader.md` 现有 §十二（`:104-117`）**，需改：

- `:110` 存储位置行：补「Pixiv 阅读模式存独立 prefs `pixiv_reader_page_mode`（默认 `'1'`），其余来源存 `settings[9]`」。
- `:114` 判别口径行：删除 other 桶兜底描述，改为「非 Pixiv 一律尊重 `settings[9]`；Pixiv 走独立 prefs」。
- `:115` 保留单页默认来源行：按 §3 修复后**不再有任何按来源强制单页**；本地图集/压缩包自 41 §10 尊重全局的表述保留并升级为「全部非 Pixiv 尊重全局」。
- `:116` 铁律行：补「页面层禁止直接改 `settings[9]`；Pixiv 只改 `appdata.setPixivReaderPageMode`」。

## 8. 两种方案对比（简要）

| 维度 | 方案一（首选）独立 prefs key | 方案二 `ReaderSettings` 死骨架 |
|---|---|---|
| 可行性 | 【事实】照 `implicitData`/`localTagClickMode` 先例，成熟 | 【事实】类存在（`base.dart:1312-1319`）但全仓无读写、**无序列化/落盘通道**，需自行补 JSON 编解码 + 落盘 |
| 改动面 | base.dart 加字段/方法/读取；reading_logic/comic_reading_page/reading_settings 分支 | 需给 `ReaderSettings` 加 `toJson/fromJson` + 持久化（等于再造一套 prefs/磁盘通道），改动更大 |
| 是否触碰布局迁移 | **否** | **否**（但需自建存储，复杂度更高） |
| 与 `settings[9]` 关系 | 独立键，互不影响 | 独立对象，互不影响 |
| 结论 | **推荐**：最轻、最贴合既有模式 | 次选：更重，收益相同 |

> 说明：原「新增 settings 槽（如 156）」方案已被用户第三条原话否掉，仅列为历史备选：技术上需改默认数组/段表/预留区/`settings_layout_map_test`/057 登记，成本高于 prefs 且触碰布局（详见 §1）。

## 9. 落点与编号建议

**【事实】`docs/计划/round-01/` 当前最大编号 = 71**（`70-计划-venera导入指引与暂存区.md`、`71-计划-下载目录选择引导.md`）。按 AGENTS「新增一律算计划、修复文档不混入新增」：

- **修复部分（非 Pixiv 共用公共）** → 追加到 [41-计划-阅读器设置持久化修复.md](../../计划/round-01/41-计划-阅读器设置持久化修复.md) **§11**（同主题追加章节，不新开编号；改 `reading_type.dart` + 测试 + reader.md）。
- **Pixiv 独立模式（新增）** → 新开一份计划，建议编号 **`72-计划-Pixiv阅读模式独立持久化.md`**（新主题、最大号 +1），并在 41 顶部加一行 `拆分文档: 72-计划-…（新增）` 索引。
- 本文档自身在 `docs/调研/阅读器设置/10-…`，作为两者共同依据。

## 10. 结论汇总

1. **首选 = 独立 prefs key `pixiv_reader_page_mode`**（仿 `implicitData`/`localTagClickMode`），**完全不动** `base.dart` 默认数组 / `kSettingsSlotCount` / `settings_layout_map` 四张表 / 导入白名单 / `settings_layout_map_test` / 迁移章；仅在 `base.dart` 文件新增字段与读写方法。默认 `'1'`，无 key 旧用户平滑回落。
2. **修复（非 Pixiv 共用公共）**：把 `readerSourcePrefersSinglePage` 对非 Pixiv 一律 `false`，删除 `reading_type.dart:42-49` 兜底；`local_album`（§10）被更宽规则覆盖、行为一致，`reading_type.dart:46-48` 早退保留无害、补历史注释即可（不可达但勿删）；venera（`sourceKey='other'`）随之共用公共，**无需**为阅读模式改 `sourceKey`。
3. **Pixiv 独立**：`effectivePageMode` / `readingMethod` / `setValue` 按 `comicType == ComicType.pixiv` 分支读/写 prefs；`comic_reading_page.dart:213-219` 对 Pixiv 传 `null`（或删 Pixiv 派生分支）。
4. **导入导出/云备份**：该键不随 `.picadata`、无云备份，属设备级偏好（与 `implicitData` 同类，已接受）；**唯一待确认**：产品是否要求 Pixiv 阅读模式随备份迁移（若要求则违背 `operation_queue_notification_settings.dart:6-8` 的既定口径，需改走 settings 槽）。
5. **落点**：41 §11（修复）+ 新计划 `72`（Pixiv 独立新增）。

## 修订记录（按 12 审查）
- MF-1：补 setValue 控制器重置序列（Pixiv 分支写 prefs 后仍执行 :542-548 等价重置 + update）。
- MF-2：§6 增列 test/reader_scrub_workflow_06_test.dart:1271-1288 契约。
- SF 1~5：笔误、写盘路径、行号统一、prefs 封装措辞、local_album 冗余注释。
