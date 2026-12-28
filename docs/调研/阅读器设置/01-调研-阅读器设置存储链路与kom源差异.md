# 01-调研：阅读器设置存储链路与 kom 源差异（阅读模式为何"前两个能存、其余存不住"）

> 2026-12-02 后按 41 号计划改为会话内派生，本文"临时改 settings[9]"的机制描述成为历史前提（结论与影响面仍成立）。
> 2026-12-05 起按 41 §10 改为本地图集尊重全局；本页原「无章节图集保留单页」前提已被取代。

- 状态: 已完成（参考、非执行）
- 调研日期：2026-12-02
- 修订日期：2026-12-02（按 `03-审查-调研结论核验.md` 的 must-fix 1/2/3/4 与 should-fix 修订；见文末修订记录）
- 作者：r1c-root-off（只读根因调研子代理）
- 关联：`lib/base.dart:1169/1230`、`lib/pages/reader/reading_settings.dart`、`lib/pages/reader/image_view.dart:105`、`lib/pages/reader/reading_logic.dart`、`lib/pages/reader/comic_reading_page.dart`、`lib/foundation/download_model.dart`、`lib/foundation/online_download_manager.dart`、`docs/架构/reader.md`；审查见同目录 `03-审查-调研结论核验.md`，横向影响面见同目录 `02-调研-各阅读来源设置持久化现状.md`。
- 证据口径：`【事实】`=已读源码可复核；`【推断】`=基于已读代码路径的分析（未真机）；`【未确认】`=仓库内无法确认。
- 调研性质：**本地代码只读调研**（不联网、不改代码、不跑构建/测试）。
- 工作目录：`D:\Flutter_Projucts\PicaComic\PicaKeep`。
- **用户实测前提（截图事实，03 审查 must-fix 4 补充）**：用户从「已下载」列表点开 Komiic 条目 → 详情面板 → 点「阅读」进入阅读器，即**已下载 komiic**，不是在线 komiic 页面。

---

## 用户原文与需求理解

### 逐字原话

> 「kom源的漫画阅读的时候进行的阅读器设置不能保存…阅读模式只有默认的这个左右，设其他的不行(我又测了一下是前两个可以)退出阅读后再进去还是这个默认的。顺带看看这个问题是否还在其他的比如压缩包、图集之类…」

### 需求理解

1. 用户的核心现象：读 **kom 源**漫画时，阅读器设置（尤其"阅读模式"）退出再进不能保留；阅读模式只剩默认的"左右"，改成其他项无效；复测确认**只有前两个选项**（从左至右、从右至左）能保持，第 3～6 项（从上至下 / 从上至下(连续) / 双页 / 双页(反向)）都会被退回默认。
2. 要求：① 列出阅读模式全部选项（文案、枚举、默认值、当前值来源）；② 打通"点选→写哪个对象/key→是否落盘→退出是否再写→重进从哪读→渲染怎么用"的完整链路；③ 判定为什么前两个能存、其余不能；④ 查 kom 源是否特殊（是否声明阅读方式/方向、是否覆盖全局，与 jm/pixiv/本地源对比）；⑤ 给根因链与最小修复面；⑥ 附表说明面板其余项各存哪、是否持久化。
3. 附带范围：确认同类问题是否也存在于压缩包、图集等其他阅读形态。

---

## 1. 阅读模式全部选项：文案 / 枚举 / 默认值 / 当前值来源

| # | 面板文案 | `settings[9]` 存储值 | `ReadingMethod` 枚举（index） | 备注 |
|---|---|---|---|---|
| 1 | 从左至右 | `"1"` | `leftToRight`(0) | **默认值** |
| 2 | 从右至左 | `"2"` | `rightToLeft`(1) | 用户所说"前两个"之一 |
| 3 | 从上至下 | `"3"` | `topToBottom`(2) | |
| 4 | 从上至下(连续) | `"4"` | `topToBottomContinuously`(3) | |
| 5 | 双页 | `"5"` | `twoPage`(4) | |
| 6 | 双页(反向) | `"6"` | `twoPageReversed`(5) | |

- 文案列表：`reading_settings.dart:57-64`（主面板副标题）与 `reading_settings.dart:543-550`（"阅读模式"二级页 options）。两处顺序一致。
- 枚举定义：`reading_type.dart:5-11`（`leftToRight, rightToLeft, topToBottom, topToBottomContinuously, twoPage, twoPageReversed`）。
- 存储值：`appdata.settings[9]`，取值 `"1".."6"`（1-based）。
- 默认值：`base.dart:70` — `"1", //9` → **从左至右**，与用户"默认的这个左右"一致。
- 当前值来源：全局唯一槽 `settings[9]`。读取点：
  - `reading_logic.dart:599-600`：`ReadingMethod get readingMethod => ReadingMethod.values[int.parse(appdata.settings[9]) - 1];`
  - `reading_settings.dart:64`：副标题用 `[ ... ][int.parse(appdata.settings[9]) - 1]`。
  - `image_view.dart:155`（`settings[9]=="3"` 决定纵向/横向）、`image_view.dart:166`（`settings[9]=="2"` 决定反向）。
- **"前两个"指认**：`settings[9]` 为 `"1"`（从左至右）与 `"2"`（从右至左），即 `ReadingMethod.leftToRight` / `rightToLeft`。原因见 §3/§5。

---

## 2. 完整链路（每步 `文件:行号`）

1. **点选**：主面板 "阅读模式" 行 `onTap` 把 `i` 切到二级页（`reading_settings.dart:66-68`）；二级页 `RadioGroup.onChanged`/每个 `ListTile.onTap` 调 `setValue(index+1)`（`reading_settings.dart:576-594`）。
2. **写哪个对象/key**：`setValue` 把 `value = i` 后写 `appdata.settings[9] = value.toString()`（`reading_settings.dart:530-531`）。注意 `value` 是面板局部副本（`:35`），但真正写入的是全局 `appdata.settings[9]`，**不是只改副本**。
3. **是否落盘**：`setValue` 内调用 `appdata.writeData()`（`reading_settings.dart:532`，未 await）。`writeData() = updateSettings() + writeHistory()`（`base.dart:869-872`）；`updateSettings`→`_updateSettings` 用 `captureSnapshotDelta()`（`base.dart:763`）捕获非受保护槽 delta，再 `settingsCommit.commitCapturedSnapshot(delta)`（`base.dart:845-848`）写盘。`settings[9]` 是普通槽，**会正常落盘**。受保护三槽是 132/137/180（`base.dart:1219` 注释），与槽 9 无关。
4. **退出时是否再写**：`ComicReadingPage` 的 `dispose` 调 `_restoreOverriddenPageMode(logic)`（`comic_reading_page.dart:402` → `:247-256`）。它**只在进入时发生过覆盖**（`overriddenPageMode != null`）且 `settings[9]` 仍等于被覆盖的 `'1'` 时，把内存值改回 `previous`；**不调用 `writeData()/updateSettings()`，不落盘**。
5. **重进从哪读**：仍是同一 `appdata.settings[9]`（进程内单例数组）；冷启动由 `readSettings` 从 `settings` 文件/prefs 镜像恢复（`base.dart` 的 `readEssentialData`→`readSettings`，`base.dart:874-897`）。归一化在 `base.dart:506-821` 区间内多处进行，**均不含槽 9**（实测起点 `:506`，非 `:507`），不会被默认值兜底改写。
6. **渲染怎么用**：
   - 分支选择：`image_view.dart:282-309` — `readingMethod.index < 3` → `single()`；`== topToBottomContinuously` → 连续；否则 `doublePage()`。
   - `single()`：`axis` 与 `reverse` 直接读 `settings[9]`（`image_view.dart:155`、`:166`）。
   - 翻页/跳页：`reading_logic.dart:602-620` 等按 `readingMethod.index` 分支。
   - 失败诊断上报 `readingMode: logic.readingMethod.name`（`image_view.dart:105`）。

---

## 3. 为什么"前两个能存、其余不能"——逐条判定

| 候选 | 判定 | 依据 |
|---|---|---|
| a) 部分写持久化槽位、部分只写内存 `appdata.readerSettings`（`base.dart:1230`） | **不成立（对阅读模式）** | `ReaderSettings` 类（`base.dart:1230-1237`）与 `appdata.readerSettings`（`base.dart:1169`）除声明/实例化外**全仓无任何读写**（grep 仅两条），是死骨架。阅读模式实际只写 `appdata.settings[9]`。真正"只存内存"的隐忧是面板"首页显示单张图片"写 `implicitData[1]`（见 §6），与本现象无关。 |
| b) 读回被默认值兜底覆盖 | **不成立** | 默认 `"1"`（`base.dart:70`）只在用户从未设过时生效；`base.dart:506-821` 区间内多处归一化**均不含槽 9**，不会把用户值改回默认。 |
| c) 阅读器初始化按源/按漫画类型强制覆盖 | **成立，主因** | `ComicReadingPage` 构造调 `_applyDefaultPageModeForSource`（`comic_reading_page.dart:217` → `:228-241`）：当 `comicType ∈ {pixiv, other}` 且当前 `settings[9]` 非 `'1'/'2'` 时，`logic.overriddenPageMode = current; settings[9] = '1';`（`:239-240`，**只改内存**）。退出还原见 `:247-256`（挂 `:402`），仅当仍为 `'1'` 才还原且不落盘。`'1'/'2'` 在 `:236-238` 直接 `return` → 所以"前两个可以"。 |
| d) `SettingsCommitCoordinator` 阻断或归一化改回默认 | **不成立** | 槽 9 非受保护槽，`updateSettings` 正常把它记入 delta 并提交（`base.dart:763`、`:835-848`）；coordinator 的阻断/回滚只针对布局迁移与受保护三槽（132/137/180，`base.dart:1219` 注释），无针对槽 9 的阻断或归一化。 |
| e) 写读 key 不一致 | **不成立** | 写 `settings[9]`（`reading_settings.dart:531`）；读 `settings[9]`（`reading_logic.dart:600`、`image_view.dart:155/166`、`reading_settings.dart:64`）。完全一致。 |
| f) 面板只改本地副本 | **不成立** | 面板局部 `value`（`reading_settings.dart:35`）仅供 `RadioGroup` 显示；`setValue` 直接写 `appdata.settings[9]` 并 `writeData`（`:531-532`）。 |

**结论**：c 是根因；前两个（`'1'/'2'`）因被 `_applyDefaultPageModeForSource` 显式跳过而保持；第 3～6 项每次进阅读器都被临时改回 `'1'`，故"设其他的不行、退出再进还是默认"。

补充（**升级为代码可证，真机复现频次待确认**）：一旦进入覆盖期，`settings[9]` 内存里是临时 `'1'`；此时任何 `appdata.writeData()` 都会走 `writeData → updateSettings → captureSnapshotDelta()`（`base.dart:869-872`、`:736-739`、`:763`），把 live 的 `'1'` 当作本次变更，再经 `commitCapturedSnapshot`（`base.dart:845-848`）落盘，覆盖用户原先存的 `'3'..'6'`。面板内 `writeData()` 调用点很多（如 `reading_settings.dart:78`、`:95`、`:125`、`:162`），而 dispose 的 `_restoreOverriddenPageMode`（`comic_reading_page.dart:247-256`、`:402`）只改内存、不落盘 → **盘上会残留 `'1'`**。故"存不住"不止是"看起来没保住"，而是"盘上真被改写"。`【代码可证；真机复现频次未确认】`

---

## 4. kom 源是否特殊：源定义 vs 其他来源

- **没有任何源声明"阅读方式/方向"**：内置源与声明式源定义里都没有阅读模式/方向字段。`lib/comic_source/**` 中 `reading/direction/mode` 命中仅为"分页 mode、账号 mode、收藏夹"等语义（如 `declarative/definition.dart:440-445` 只校验 pagination 的 `mode∈{none,page}`），**不存在按源声明阅读方向的机制**。`【事实】`
- 差异**完全来自 `readingData.comicType`**，`_applyDefaultPageModeForSource` 只对 `ComicType.pixiv` 与 `ComicType.other` 生效（`comic_reading_page.dart:230`）。`【事实】`

### 4.1 已下载 komiic 的正确因果归因（03 审查 must-fix 1 修正）

**不是**走 `DownloadType.komiic` 分支（`download_model.dart:25-27`）——这条路径对"已下载列表"条目**不执行**。实际链路：

1. 「已下载」列表里的 komiic 条目是 `CustomDownloadedItem`（新链路 `OnlineDownloadedCustom extends CustomDownloadedItem`，`online_download_manager.dart:4852`）；下载完成写 `sourceKey='Komiic'`（队列侧见 `online_download_manager.dart:3621-3624`）。
2. `CustomDownloadedItem.type` getter **恒返回 `DownloadType.other`**（`download_model.dart:1162`）。
3. `CustomDownloadedItem.createReadingPage → createLocalReadingData`（`download_model.dart:1277-1300`），其 `comicType: comicTypeForDownloadType(type)`（`:1295`）；`type` 是 `DownloadType.other` → 命中 `comicTypeForDownloadType` 的 `DownloadType.other` 分支（`download_model.dart:31-33`）→ **`ComicType.other`**。
4. 新链路 `OnlineDownloadedCustom.createReadingPage`（`online_download_manager.dart:4941-4970`）同样 `comicType: comicTypeForDownloadType(type)`（`:4959`），`type` 仍为父类 getter 的 `DownloadType.other` → 同样 `ComicType.other`。

> 修复判别键必须用 **`sourceKey ∈ {'Komiic','copy_manga'}` 或 `startsWith('custom_')`**（部分历史 key 为 `copy_manga`/`custom_*`），**不得用 `DownloadType` 或 `ComicType.other` 粗判**——否则改不动（03 审查 must-fix 1/2）。

### 4.2 各来源形态对照

| 来源形态 | `comicType` 实际值 | 是否触发 `settings[9]` 覆盖 | 证据 |
|---|---|---|---|
| **已下载 komiic（用户截图路径）** | `ComicType.other`（经 `CustomDownloadedItem.type=DownloadType.other`） | **是** | `download_model.dart:1162`、`:31-33`、`:1295`；`online_download_manager.dart:4852`、`:4959` |
| 在线 **Komiic** | `ComicType.komiic` | **否**（附注：按代码不命中；若真机也报不保存则另立议题） | `komiic_reading_data.dart:39` |
| 在线 jm | `ComicType.jm` | 否 | `jm_reading_data.dart:36` |
| 在线 pixiv | `ComicType.pixiv` | 是（本意，pixiv 是单图/少量图；见 `comic_reading_page.dart:221-227` 注释） | `pixiv_reading_data.dart:45`、`comic_reading_page.dart:230` |
| 本地压缩包 / 图集（Album） | `DownloadType.other`/`favorite → ComicType.other` | **是（压缩包）；图集为刻意单页，属产品意图** | `download_model.dart:31-33`、`local_library.dart:506`、`comic_reading_page.dart:221-227` |
| 声明式自定义源 | `ComicType.other` | 是（是否保留强制单页需按产品意图逐类决定） | `declarative_comic_page.dart:228` |
| 远程库条目 | `ComicType.other` | 是（同上，需产品意图） | `remote_library_data_source.dart:992` |
| 图片收藏（已下载回归） | `ComicType.other` | 是（同上，需产品意图） | `image_favorites_open.dart:323` |

> **未确认项收敛（must-fix 4）**：用户截图已证明入口是「已下载」列表 → 详情 → 「阅读」，结论定为「**已下载 komiic → `CustomDownloadedItem.type=other` → `ComicType.other` → 命中覆盖**」。在线 komiic（`komiic_reading_data.dart:39` → `ComicType.komiic`）按代码不命中，降为**附注**，不再作为未决分叉。

---

## 5. 根因链 + 最小修复面候选

### 5.1 根因链

1. 用户从「已下载」列表点 komiic 条目 → 详情 → 「阅读」`createReadingPage`。该条目为 `CustomDownloadedItem`（新链路 `OnlineDownloadedCustom`，`online_download_manager.dart:4852`）。
2. `CreateReadingPage/createLocalReadingData` 用 `comicTypeForDownloadType(type)`（`download_model.dart:1295`）；`CustomDownloadedItem.type => DownloadType.other`（`:1162`）→ `ComicType.other`（`:31-33`；Online 链路 `online_download_manager.dart:4959`）。
3. 每次构造 `ComicReadingPage` 都会跑 `_applyDefaultPageModeForSource`（`comic_reading_page.dart:217`）。
4. 该函数对 `comicType ∈ {pixiv, other}` 且 `settings[9] ∉ {'1','2'}` 的作品，把 `settings[9]` 临时改成 `'1'`，原值存 `overriddenPageMode`（`:230-241`，仅内存，不落盘）。
5. 阅读器所有渲染/手势点都直接读 `settings[9]`（`reading_logic.dart:599-600`、`image_view.dart:155/166/282-309`、`touch_control.dart` 等十余处）→ 一律按单页"从左至右"呈现。
6. 退出 `_restoreOverriddenPageMode`（`:247-256`，挂 `:402`）只在仍为 `'1'` 时把内存改回原值，不落盘。
7. `'1'/'2'` 被 `:236-238` 跳过，所以"前两个可以"；其余每次重进都被重置为 `'1'`，所以"设其他的不行、退出再进还是默认"。
8. 覆盖期内若有其它写盘动作，`writeData → updateSettings → captureSnapshotDelta`（`base.dart:869-872`、`:763`）会把临时 `'1'` 落盘（`base.dart:845-848`），退出还原只改内存 → 盘上残留 `'1'`，用户原值真丢。

### 5.2 最小修复面候选（只列方向与文件，不在本次执行）

1. **改判定不用 `ComicType.other` 兜底桶、也不用 `DownloadType`**：`comic_reading_page.dart:228-241` 改为基于稳定的 `sourceKey` 精确名单判定——把**有章节的漫画源**从 `ComicType.other` 兜底桶里摘出：`sourceKey ∈ {'Komiic','copy_manga'}` 或 `startsWith('custom_')`（大小写按项目既有 `'Komiic'`/`komiic` 口径归一化，可参考 `reader_image_quality.dart:210-227` 的 `kReaderComicSourceKeys`/`readerReadingIsComic`）。
   - **必须保留** `pixiv` 与**本地图集/album** 的刻意单页意图（`comic_reading_page.dart:221-227` 注释：Pixiv 单图/少量图、本地图集无固定版式），不得放宽成"所有 other 都保留用户值"。
   - 远程库 / 图片收藏 / 声明式源：**逐类按产品意图决定**，不要一概而论；Komiic 是中文条漫（`def.dart:14-17`），默认可能应为"从上至下"，需产品确认。
2. **必须修复：覆盖期禁止污染 `settings[9]` 落盘**。推荐**取消临时改全局 `settings[9]`**，改为按会话解析"有效阅读方式"供各读取点使用；若保留临时改，则写盘时必须跳过 slot 9，或在退出还原后补一次落盘（注意避免覆盖并发新值）。**只改显示不修落盘仍会真丢。**
3. KoMiic 条漫默认（should-fix）：按产品确认是否把 Komiic 默认设为"从上至下"，而非单页"从左至右"。
4. （次要、与本现象无直接因果）"首页显示单张图片"的 `implicitData[1]` 补 `writeImplicitData()`（`reading_settings.dart:75-82`）。

涉及文件：`comic_reading_page.dart`（:217/:221-227/:228-256/:402）、`reading_logic.dart`（:599-600）、`reading_settings.dart`（:531-532、:75-82）、`download_model.dart`（:31-33、:1162、:1277-1300）、`online_download_manager.dart`（:4852、:4941-4970、:3621-3624）、`local_library.dart`（:506），必要时 `base.dart`（`_updateSettings`）。

---

## 6. 面板其余项：各存哪、是否持久化

> 落点均为全局 `appdata.settings[...]`，经 `updateSettings()`/`writeData()` 落盘（写盘机制见 §2.3），除注明外。行号均在 `reading_settings.dart`。

| 面板项 | 存储落点 | 是否持久化 | 行号 |
|---|---|---|---|
| 阅读模式 | `settings[9]` | 写入会落盘，但 `ComicType.other/pixiv` 会被进器临时覆盖（已下载 komiic 命中），实际"存不住"；覆盖期写盘还会把 `'1'` 落盘 | `:531-532` |
| 首页显示单张图片（仅双页模式显示） | `appdata.implicitData[1]` | **否/疑似仅内存**：`writeData()` 不写 `implicitData`，只有 `writeImplicitData()` 才落盘 | `:75-82` |
| 点按翻页 | `settings[0]` | 是 | `:91-95` |
| 点按翻页识别范围 | `settings[40]` | 是 | `:124-126` |
| 反转点按翻页 | `settings[70]` | 是 | `:147-148` |
| 使用音量键翻页 | `settings[7]` | 是 | `:158-162` |
| 自动翻页时间间隔 | `settings[33]` | 是 | `:189-190` |
| 保持屏幕常亮 | `settings[14]` | 是 | `:215-219` |
| 深色模式下降低图片亮度 | `settings[18]` | 是 | `:230-234` |
| 阅读器背景色 | `settings[81]`（`readerBackgroundSettingIndex`） | 是（`_persist` 落盘+失败回滚） | `:240-243`；`components/reader_background_setting.dart:90-110`；`reader_background.dart:25` |
| 固定屏幕方向 | `settings[76]` | 是 | `:257-259` |
| 图片缩放 | `settings[41]` | 是 | `:284-285` |
| 原始像素（1:1） | 无（纯动作，调用 `logic.showNativePixels()`） | —（不写设置） | `:304-315` |
| 双击缩放 | `settings[49]` | 是 | `:324-326` |
| 限制图片最大显示宽度 | `settings[43]` | 是 | `:340-341` |
| 图片最大显示宽度 | `settings[127]`（`readerMaxDisplayWidthSettingIndex`） | 是 | `:372-374`；`reader_image_quality.dart:172` |
| 长按缩放 | `settings[55]` | 是 | `:400-401` |
| 显示页面信息 | `settings[57]` | 是 | `:412-413` |
| 图片显示（禁用占位） | 显示读 `settings[130]`（`readerImagePipelineSettingIndex`），`enabled:false` 不写 | —（禁用，只读） | `:419-435`；`reader_image_quality.dart:32` |
| 大图策略（`ReaderLargeImagePolicySetting`，禁用） | `settings[130]`，`onChanged: _ignorePolicy` 空实现 | —（禁用，只读） | `:436-440`、`:602` |
| 设置分流（子页） | 仅"重启阅读器"按钮，无设置存储 | — | `:441-494` |

**要点**：除"阅读模式"（受来源临时覆盖影响）与"首页显示单张图片"（`implicitData[1]` 未随 `writeData` 落盘）外，其余项都写 `appdata.settings[...]` 并正常持久化。

---

## 7. 未确认 / 待主代理核实

- ~~用户口语 "kom" 究竟指在线内置 Komiic 还是已下载 komiic~~ → **已由截图解决**：入口为「已下载」列表 → 详情 → 阅读，判定为**已下载 komiic**（`CustomDownloadedItem.type=DownloadType.other` → `ComicType.other`）。
- **在线 komiic 附注**：`komiic_reading_data.dart:39` → `ComicType.komiic`，按代码不命中覆盖；若真机在线入口也报"不保存"，另行立议题。
- 「后果 B」（覆盖期 `'1'` 被写盘）：**代码可证**（`base.dart:763`、`:845-848`、`:869-872` + dispose `_restoreOverriddenPageMode` 只改内存）；**真机复现频次未确认**。
- 远程库 / 图片收藏 / 声明式源是否应强制单页，属**产品意图**，需产品确认，不是代码事实。
- 本次未运行 flutter/dart/测试，所有结论基于静态读码；行号以当前工作树为准。

---

## 修订记录（按 03 审查）

> 被审对象：本文件 01。审查结论「需修复」。以下为本次修订逐条对应。

| 审查项 | 修订内容 |
|---|---|
| must-fix 1（因果归因） | §4.1 重写已下载 komiic 因果链：`CustomDownloadedItem.type => DownloadType.other`（`download_model.dart:1162`）→ `comicTypeForDownloadType(DownloadType.other)`（`:31-33`）→ `ComicType.other`（`:1295`）；新链路 `OnlineDownloadedCustom`（`online_download_manager.dart:4852`、`:4959`）、下载写 `sourceKey='Komiic'`（`:3621-3624`）。明确 `DownloadType.komiic` 分支（`:25-27`）在该路径不执行。§4.2 表格同步修正。 |
| must-fix 2（修复判别键） | §4.1 末尾与 §5.2 修复候选 1 明确：判别用 `sourceKey ∈ {'Komiic','copy_manga'}` 或 `startsWith('custom_')`，**不得用 `DownloadType`/`ComicType.other` 粗判**。 |
| must-fix 3（后果 B 升级） | §3 补充段与 §7：由 `【推断】` 升级为「代码可证、真机复现频次未确认」，引 `base.dart:763`、`:845-848`、`:869-872` 与 dispose `:247-256`、`:402`；§5.2 把「覆盖期禁止污染 `settings[9]` 落盘」列为**必须修复项**。 |
| must-fix 4（收敛未确认项） | 头部加「用户实测前提」；§4.2 末尾与 §7 收敛为「已下载 komiic → other → 命中覆盖」；在线 komiic 降为附注，不再作为未决分叉。 |
| 修复方向补约束 | §5.2 写明必须保留 `pixiv` 与本地图集/album 的刻意单页意图（`comic_reading_page.dart:221-227`），只把"有章节的漫画源"从 `ComicType.other` 兜底桶摘出；远程库/图片收藏/声明式逐类按产品意图决定；Komiic 条漫默认需产品确认（`def.dart:14-17`）。 |
| should-fix 归一化范围 | §2 步 5、§3-b 改为「`base.dart:506-821` 区间内多处归一化，均不含槽 9」。 |
| should-fix 首页单张行号 | §6 表行号改为 `:75-82`。 |
| should-fix 补直接证据 | §4.1 补 `CustomDownloadedItem.type`（`download_model.dart:1162`）作为直接证据。 |
| should-fix 补实测前提 | 头部与 §4.2、§7 补「已下载列表 → 详情 → 阅读」。 |

**未删除原事实**：§1/§2/§3 候选 a/b/d/e/f、§6 全表、§3 主因判定均保留；仅修正 §4 归因、升级 §3 后果 B、收敛 §7 未确认项并补充修复约束。