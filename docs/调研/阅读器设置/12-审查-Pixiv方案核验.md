# 12-审查-Pixiv方案核验

- 状态：已完成（参考、非执行）
- 时间：2026-12-06 03:02（Asia/Shanghai）
- 作者：v8-verify-pixiv（独立验证/审查子代理，只读）
- 被审对象：`docs\调研\阅读器设置\10-调研-Pixiv独立阅读模式与公共模式共用方案.md`（作者 r8-pixiv-mode）
- 结论：**需修复**（主体结论经实读成立，作参考可用；但有 2 处计划缺口需补，见 must-fix）

## 一、结论

10 文档的核心判断经独立实读**基本成立**：

1. **首选方案（独立 prefs key `pixiv_reader_page_mode`）成立**；「完全不动布局」属实——详见第四节。
2. **修复方向（非 Pixiv 一律 `false`）成立**；`local_album` 早退被更宽规则覆盖、行为一致，判断正确。
3. **同步 getter 不可直接读异步 prefs** 的关键点，作者已用「启动预加载到内存字段」正确化解，方案可行。
4. 但计划完整性有 2 处缺口（must-fix），另有多处证据笔误/表述绝对化（should-fix）。

故结论为**需修复**，不是「错误/推翻」。

## 二、must-fix（≤5）

1. **`lib\pages\reader\reading_settings.dart:534-549` — Pixiv 分支须保留控制器重置序列 — 证据**：现有 `setValue` 非 Pixiv 全流程在 `:538-548`（`clearSessionPageMode` / `tools=false` / `showSettings=false` / `index=1` / `pageController=PageController(initialPage:1)` / `clearPhotoViewControllers()` / `update()`）；10 文档 §2.3 第 4 点仅写「令 `readerLogic.sessionPageMode` 保持由 prefs 驱动（即不写 `settings[9]`）」，未交代这些重置。若 Pixiv 分支只改成 `await setPixivReaderPageMode(...)`，面板切换后页码不重置、视图不 `update()`，新值不能立即生效。**改法**：Pixiv 分支写 prefs 后，仍执行与 `:542-548` 等价的 logic 重置 + `update()`（并按新模式的 `_getPage/_getIndex` 重算初始页）。

2. **`test\reader_scrub_workflow_06_test.dart:1271-1288` — 测试契约漏列 — 证据**：该用例用 `mount(..., mode:'5', type: ComicType.pixiv)`，断言 `appdata.settings[9]=='5'` 且 `logic.readingMethod==leftToRight`（`:1272-1277`），正是「Pixiv 会话派生单页」契约。10 文档 §6「测试契约」**只列了** `test\reader_page_mode_persistence_test.dart`，未提本文件。Pixiv 改读独立 prefs 后，本用例的语义基础改变（默认 prefs `'1'` 下数值可能仍通过，但契约描述失真；若 prefs 被设为非 `'1'` 则直接红）。**改法**：§6 增列该用例，改为「Pixiv 读 prefs 值、`settings[9]` 不受影响」。

## 三、should-fix

1. **`10-…md:223` 笔误**：`writing_settings.dart:75-89` → 应为 `reading_settings.dart:75-89`（该「首页显示单张图片」写 `implicitData[1]` 的代码实读在 `reading_settings.dart:74-90`，`:84` 为 `unawaited(appdata.writeImplicitData())`）。
2. **`10-…md:221` 证据行不精确**：`settings[9]` 的实际写盘路径是 `reading_settings.dart:536` 设值 → `appdata.writeData()`（`base.dart:919-922`）→ `_updateSettings()` → `settingsCommit.commitCapturedSnapshot`（`base.dart:895-898`）。文档引的 `base.dart:402-408` 是 `setSearchMode` 的 `commitPatch` 示例，非 `settings[9]` 写点。建议改引 `base.dart:895-898`（可保留 `:402-408` 作为「commitPatch 另一入口」注）。
3. **`§0.3` 行号自相矛盾**：表中称 `comic_reading_page.dart:212-218` 一致，实读 `readerSessionPageModeFor` 调用跨 `:213-219`（`:212` 是注释行）；本文 §0.1/§2.3/§10 又都用 `213-219`。统一为 `213-219`。
4. **`§2.1`「各模块直接 `SharedPreferences.getInstance()`」略绝对**：`illust_folder_preferences.dart:10-17`、`download_media_visibility.dart`、`announcement_service.dart:223-238` 已有可注入 `loader` 的模块级封装。「无**全项目统一**封装」成立，建议改措辞为「无全项目统一封装，部分模块自带轻量封装（可注入 loader）」。不影响结论。
5. **41 顶部 `涵盖:`（`41…md:7`）需同步**：仍写「保留 Pixiv 与无章节图集单页默认」；§11 落地后「无章节图集单页默认」彻底消失（§10 已推翻「无章节图集」，§11 再覆盖 Pixiv 之外的兜底）。建议 §11 一并改 41 顶部 `涵盖:`/状态。
6. **§10/§11 冗余提示**：按「非 Pixiv 全 `false`」后，`reading_type.dart:46-48` 的 `local_album` 早退成为不可达分支，保留无害，建议加一句历史注释说明（作者结论「可保留/可注释」正确，仅补提示）。

## 四、独立核对

### 4.1 抽验表（实读，>12 条）

| 引用 | 实读结论 |
|---|---|
| `base.dart:88` 默认 `"1" //9` | 一致（默认数组 `:78` 起、`:88` 为 `[9]`） |
| `base.dart:235-238` 156..159 预留 | 一致（Pixiv 段预留） |
| `base.dart:362-377` `implicitData` 读写 | 一致 |
| `base.dart:924-929` `setLocalTagClickMode` | 一致 |
| `base.dart:1251` `ReaderSettings` 实例 | 一致 |
| `base.dart:1312-1319` 类定义（6 字段） | 一致 |
| `reading_logic.dart:496` 构造 `sessionPageMode ?? settings[9]` | 一致 |
| `reading_logic.dart:597-598` `readingMethod` 同步 getter | 一致 |
| `reading_logic.dart:610-611` `clearSessionPageMode` | 一致 |
| `reading_settings.dart:43-45` 无 logic 回退 | 一致 |
| `reading_settings.dart:458/585-586` `effectiveMethod.index+1` | 一致 |
| `reading_settings.dart:534-549/536` 写 `settings[9]` | 一致 |
| `reading_type.dart:35-50/41/42/44-48/49` | 一致 |
| `reading_type.dart:56-72` `readerSessionPageModeFor` | 一致 |
| `comic_reading_page.dart:213-219` 派生入口 | 一致（§0.3 写 212-218 为漂移，见 should-fix 3） |
| `user_data_transfer.dart:405-417` `settings→appdata` 打包 | 一致 |
| `settings_layout_map.dart:65/84/114/344-350/505-511` | 一致（231 / 226 / 95 / 146-159 / 156-159） |
| `test:138-147/149-182/199-233/235-252(244-251)/254-263/286-303/384-400/432-443` | 全一致 |
| `def.dart:5-18` `ComicType`（pixiv/other） | 一致 |
| `download_model.dart:27-33/64-79/80/102-103` | 一致 |
| `local_library.dart:504` `sourceKey:_sourceKeyForDownloadType` | 一致（`:510` 同） |
| `reader_image_quality.dart:226-227` `readerReadingIsComic` | 一致 |
| `download_export_preferences.dart:11/157-183` | 一致（`:11` 不随包迁移、写失败 `StateError`） |
| `operation_queue_notification_settings.dart:6-8` | 一致（必须随包迁移、不能走 prefs） |

### 4.2 关键问项独立结论

- **「完全不动布局」是否属实（任务 2）**：**属实**。`base.dart` 默认数组实为 231 项（`:79` 的 `//0` 至 `:309` 的 `//230`），与 `kSettingsSlotCount=231`（`settings_layout_map.dart:65`）一致；数组长度校验在 `base.dart:1275-1279`（`rawSettings.length != kSettingsSlotCount` 即抛）。新增独立 prefs key 不进数组 → 长度仍 231 → 不触发迁移阻断/长度断言；四张表（映射/反向/段/预留）无索引变化；`test/settings_layout_map_test.dart` 无需改。**无隐藏依赖被破坏**。唯一注意：`base.dart` 文件本身会新增字段/方法（作者已在 §2.2 明确这点，不矛盾）。
- **prefs 通道（任务 3）**：**「无全项目统一封装」成立**（详见 should-fix 4 的措辞细化）；`implicitData` 读写见 `base.dart:362-377`、`localTagClickMode` 见 `:924-929`、P2 见 `reading_settings.dart:74-90`。**同步 getter 不可直接读 prefs**：`reading_logic.dart:597` 是同步 getter，而 `SharedPreferences.getInstance()` 是 `Future`——作者方案用「`readDeferredData()`（`base.dart:963-982`，在 `:975-977` 旁）预加载到内存字段 `appdata.pixivReaderPageMode`，getter 同步读该字段」，**正确、可行**。`setPixivReaderPageMode` 应先同步改内存字段再 `await` 落盘，保证本会话即时生效（作者 §4 已提）。
- **默认值/迁移（任务 4）**：作者推荐固定 `'1'`、无 key 旧用户回落 `'1'`，与「Pixiv 历来被强制单页」保持一致，**合理**；给了「改回落 `settings[9]`」的备选但需 `settings` 已就绪（`readDeferredData` 在 `readSettings` 之后，可满足），亦合理。二者取一，推荐固定 `'1'` 无异议。
- **导入导出（任务 5）**：`.picadata` 只打包磁盘 `settings` 文件并改名 `appdata`（`user_data_transfer.dart:405-417`），prefs key 不随包，**属实**；lib 内无云备份/WebDAV 同步实现（仅 `user_data_transfer.dart:116` 注释提及原项目 webdav 槽语义），**属实**。
- **遗漏点（任务 6）**：除 `reading_logic.dart:496/597-598`、`reading_settings.dart:43-45/534-549`、`comic_reading_page.dart:213-219`、`reading_type.dart` 外，全仓直接读 `settings[9]` 的点**仅**上述几处（grep `settings\[9\]` 命中 12 条，实体写/读点集中在 `reading_logic:496/598`、`reading_settings:45/536`、`comic_reading_page:218`）。作者已覆盖主链；**漏** `test/reader_scrub_workflow_06_test.dart:1271-1288`（见 must-fix 2）与 `setValue` 重置序列（见 must-fix 1）。`singlePageForFirstScreen`（`reading_logic.dart:465`，用 `implicitData[1]`）属双页「首页单张」语义，非来源判定，不需按 Pixiv 区分；`readDeferredData` 内 `readImplicitData()` 为 fire-and-forget（`:977`），新 Pixiv 读取建议直接 `s.getString(...)` 同步赋值（作者已如此写）。
- **与 41 §10（任务 7）**：41 确有 §10（`41…md:669` 起「本地图集阅读模式不保存」）、尚无 §11。§10 仅 `local_album` 早退；§11 若「非 Pixiv 全 false」，§10 早退被覆盖成不可达、**保留无害**，作者判断正确；建议加历史注释（should-fix 6）。
- **落点/编号（任务 8）**：`docs\计划\round-01\` 实见 `70`、`71` 为最大（另有 `69` 等），**最大=71 属实**。修复追加 41 §11（同主题追加、不新开号，符合 AGENTS「同主题追加」）；Pixiv 独立新增开 `72`（新主题、最大号+1，符合「新增一律算计划」），并在 41 顶部加 `拆分文档:` 索引——**合规**。

### 4.3 越界声明

本次仅只读源码/测试/文档与核对行号，**未改 10 文档、未改任何代码、未跑 flutter/dart/build/test、未 git 写、未派子代理**；唯一写入为本审查文件 `12-审查-Pixiv方案核验.md`。

## 五、是否可交

**可交（作参考、非执行）**。主体结论（独立 prefs 首选、完全不动布局、同步 getter 需启动预加载、修复方向、落点编号）经实读成立，可作 41 §11 与 72 新计划的依据。但交执行前需补 must-fix 2 处（`setValue` 重置序列、漏列测试契约），并建议顺手修 should-fix 的笔误/行号不一致。

## 六、未确认

- 真机上 `readDeferredData()` 是否**一定**早于任何 Pixiv 阅读器构造（存在 headless 入口时）——静态可推，未实测。
- 「Pixiv 阅读模式是否需随 `.picadata` 迁移」属产品取舍（作者 §2.4/§10 已列为唯一待确认），非本文能定。
- `settings_layout_map.dart:114`（`kSettingsLayoutPrefixLength=95`）已实读一致，但 95..225 各段具体占用未逐段复算（原槽方案已非主方案，从略）。
