# 11-审查：venera 调研（09）核验

- 状态：已完成（参考、非执行）
- 时间：2026-12-06 02:38（Asia/Shanghai）
- 作者：只读审查子代理 `v7-verify-venera`
- 被审对象：`docs/调研/阅读器设置/09-调研-venera导入条目阅读模式被降级.md`（作者 r7-venera-mode）
- 结论：**通过**（核心结论 1–6 全部复核为真；0 条 must-fix；5 条 should-fix，均为措辞/证据补强，不推翻结论）
- 性质：只读源码与文档，未改代码、未跑 flutter/dart/build/test/adb、未做 git 写、未派子代理。唯一写入=本文件。

---

## 1. 独立复推判据（任务 2）

代入 venera 条目的阅读数据实际入参：`comicType=ComicType.other`、`sourceKey='other'`、`hasEp=false`、`eps=null`。

`readerSourcePrefersSinglePage`（`lib/pages/reader/reading_type.dart:35-50`）逐步：

| 行 | 代码 | 本条结果 |
|---|---|---|
| `:41` | `if (comicType == ComicType.pixiv) return true;` | `other≠pixiv` → 不命中 |
| `:42` | `if (comicType != ComicType.other) return false;` | `other==other` → 条件假 |
| `:43` | `final key = sourceKey.trim().toLowerCase();` | `key='other'` |
| `:44` | `if (readerReadingIsComic(key)) return false;` | 漫画集合（`reader_image_quality.dart:210-220`）不含 `other` → false |
| `:45` | `if (key.startsWith('custom_')) return false;` | 不命中 |
| `:48` | `if (key == 'local_album') return false;` | 不命中 |
| `:49` | `return !(hasEp && eps != null && eps.length > 1);` | `hasEp=false` → `!(false)` = **true** |

**命中行=`reading_type.dart:49`**。再由 `readerSessionPageModeFor`（`:56-71`）：`:69` 不早退、`:70` 全局非 '1'/'2' 不早退、`:71` 返回 `'1'` → 单页。与 09 §4 一致，复推成立。

## 2. sourceKey 被压成 'other' 的原因（任务 3）

- `createLocalReadingData` 用 `sourceKey: _sourceKeyForDownloadType(type)`（`local_library.dart:504`），`type` 是 `LocalLibraryComicItem` 的 getter（`:355`）→ `_type`。
- `_type` 来自扫描：`localType = _effectiveDownloadTypeForLocalItem(baseItem, rawId)`（`local_library_scan.dart:385-386`，`:416 type: localType`）。`baseItem` 为 `CustomDownloadedItem`，`_isRescannedLocalRecord` 对其直接 `return false`（`local_library_static.dart:46-53`）→ `_effectiveDownloadTypeForLocalItem` 返回 `item.type`（`:63`）= `DownloadType.other`（`download_model.dart:1162`）。
- `_sourceKeyForDownloadType` 转调 `sourceKeyForDownloadType`（`local_library_static.dart:1278-1280`），`DownloadType.other` → `'other'`（`download_model.dart:102-103`）。**链路成立。**
- **真实 'picacg' 在哪**：在 `baseItem`（`CustomDownloadedItem`）的 `sourceKey` 字段（json `sourceKey='picacg'`，`venera_import_staging.dart:145,218`）及 `sourceName='picacg'`（`:226`）。
- **为何未用于阅读 sourceKey**：`LocalLibraryComicItem` **无 `sourceKey` 字段**（`local_library.dart:325-349`），`createLocalReadingData` 只按 `type` 反推；扫描只把 `sourceDisplayName` 保留为 `'picacg'`（`local_library_scan.dart:421-422` → `local_library_static.dart:71-72`），而该值属显示语义（`download_page.dart:320-322` 明确警告），未被阅读数据读取。

## 3. 影响面（任务 4）

- **同源非 venera**：其它 `local_download::` 若由 `CustomDownloadedItem` 落库，`type` 恒 other → 阅读 `sourceKey='other'`；构造见 `online_download_manager.dart:1807-1823`（声明式，`sourceKey=comic.sourceKey`）、`:1840-1853`（Komiic，`sourceKey:'Komiic'`）。但**普通已下载条目是否经 `local_library_scan` 成 `LocalLibraryComicItem` 未证实**——与 09 §6【未确认】一致，勿升格为事实。
- **`picacg-缺` 条目**：`-缺` 仅当 venera 标记 `covered=1`（`download_page.dart:331-334`），即「venera 导入且被覆盖」；单目录形态 `hasEp=false` → 中招（多目录/多话罕见例外，`eps>1` 时 `:49` false）。
- **`ComicType.other` 下还会落 `:49` 的**：`sourceKey` 为 `'other'`、空 `''`（老数据，`download_model.dart:1252` 默认）或任何不在漫画集合、非 `custom_`、非 `local_album` 的键。注意 `copy_manga`/`komiic` 若保留真实 `DownloadType` 则 `:44` 早退，不中招；只有被压成 other 的 Custom 条目才中招。

## 4. 遗漏 / 第二处问题（任务 5）

- **`tagSource` 同病**：`local_library.dart:510 tagSource: _sourceKeyForDownloadType(type)` 同样得 `'other'`，标签/推荐 scope 归类也会错——与阅读 sourceKey 是同一根因的另一后果，09 未点明。
- **`type` 层面**：`CustomDownloadedItem.type` 恒 other 是设计（`download_model.dart:1162`），故 `comicType` 也只能是 other（`:31-33`），`:42` 无法挽回。
- **`originalId` 可作恢复源**：`originalId=venera_<sha1>`（`local_library_scan.dart:415`）是 `download` 表主键、非 sourceKey；但 venera 标记表以它为键存了 `source_key`（`venera_import_marker.dart:25-30,48-49,90`），`loadVeneraMarks()[originalId].sourceKey` 可取回 `'picacg'`——这是 09 未提的**备选回填路径**。
- **`sourceDisplayName` 仅显示用**：确认；但对此条恰好=`'picacg'`，属"可读但非契约"。
- **另一条正确路径已存在**：`CustomDownloadedItem.createLocalReadingData()`（`download_model.dart:1281-1301`）直接用真实 `sourceKey`——证明"丢 sourceKey"只发生在 `LocalLibraryComicItem` 这条通用转换，强化根因、也让方案 c 更精确（让本地库条目复用同源）。

## 5. 方案评估复核（任务 6）

- **a**（恒 null）：解「全部保存」，但连 Pixiv 默认单页也取消，**超出**「除 Pixiv 外共用公共」，与 41 §10 冲突最大。
- **b**（只留 Pixiv）：**同时满足**「全局都可保存」+「除 Pixiv 外共用公共」，是干净解；需改 `:35-50` 结构、同步测试/文档。
- **c**（修 venera 写入真实 sourceKey）：只解 venera，`other`/空老数据仍单页；对用户"全部"诉求**不完整**，但修数据一致性（含 `tagSource`）。
- **d**（`''`/`other` 早退 false）：最小止血，已知来源效果近似 b；但语义是"unknown 不降级"，对未来合法非漫画源仍放行、且不修数据。
- **重复判断**：采纳 a 后 b/c/d 全冗余；采纳 b 后 c 对"降级症状"冗余（但 c 仍修 `tagSource`/数据一致性，非纯重复）；c+d 互补（c 治本、d 兜残）。
- **真正解用户诉求的组合**：**b**；若求最小改动可 **d**（≈b 的已知来源效果）。c 需叠 d（或叠 b）才覆盖"全部"。

## 6. 与 41 §10 的关系（任务 7）

41 §10 的 `local_album` 早退（`reading_type.dart:46-48`）在 `ComicType.other` 且 `sourceKey='local_album'` 时生效。若采纳 **b/a**（非 pixiv 一律 false），该早退被 `:42`/结构覆盖 → **冗余但保留无害**（`41:640` 的"删除即复发"警告仅对保留 `:49` 的结构成立；b 结构下 local_album 不再走到 `:49`）。若采纳 **c/d**，保留 `:49` 结构时该早退**仍必需**（d 只早退 `''`/`other`，不覆盖 `local_album`）。结论：b/a 下冗余可留；c/d 下不可删。

## 7. 抽验表（任务 1：≥12 条 `文件:行号`）

| 09 引用 | 实读核对 | 一致 |
|---|---|---|
| `local_library_scan.dart:369` | `'local_download::${source.id}::$rawId'` | ✔ |
| `download_model.dart:1162` | `DownloadType get type => DownloadType.other;` | ✔ |
| `download_model.dart:1208-1210` | `sourceDisplayName => sourceName.isEmpty ? … : sourceName` | ✔ |
| `local_library.dart:504` | `sourceKey: _sourceKeyForDownloadType(type)` | ✔ |
| `local_library.dart:493-499` | `hasEp`/`epsMap` 赋值 | ✔ |
| `local_library.dart:389-393` | `hasMultipleEpisodes` getter | ✔（任务清单写 388-392，应为 389-393，见 S3） |
| `reading_type.dart:44 / :49` | 漫画集合早退 / 多话兜底 | ✔ |
| `download_page.dart:291-331` | `_veneraMarkLookupId`/`-缺` 区段 | ✔ |
| `download_page.dart:300-308 / 323-334` | 标记键 / 后缀生成 | ✔ |
| `venera_import_staging.dart:198-201` | `_workId` sha1 前 16 | ✔ |
| `venera_import_staging.dart:127,145,218,223-226` | 写 id/sourceKey/json 字段 | ✔ |
| `download_model.dart:80-105 / 102-103` | `sourceKeyForDownloadType`，other→'other' | ✔ |
| `download_model.dart:31-33 / 213-214 / 1145` | other→ComicType.other / fromJson 分流 / eps getter | ✔ |
| `local_library_static.dart:56-64 / 66-73 / 403-408 / 1278-1280` | 有效类型 / 显示名 / 章节名 / 转调 | ✔ |
| `reader_image_quality.dart:210-220` | `kReaderComicSourceKeys` 集合 | ✔ |
| `comic_reading_page.dart:213-219` | 调用 `readerSessionPageModeFor` | ✔ |
| `venera_import_matcher.dart:117-133,182-190` | `_putCoverage(sourceKey,comicId)` | ✔（grep 命中） |
| `venera_import_marker.dart:48-49,90` | 键=id，读 `source_key` | ✔ |

`41:639/640/504/464/669/671` 抽读均在位（§10「方向 A / 不选只留 Pixiv」、老数据 `''` 残余、验收条）。**未发现臆造行号。**

## 8. should-fix（不影响结论）

- **S1** `09 §2.1` 表 `downloadedEps=[]` 有误：`baseItem.downloadedEps` 为空时 `local_library_scan.dart:390-392` 按 `eps.length` 生成；`eps=_buildLocalEpisodeNames(0)=['全部']`（长度 1）→ 实为 **`[0]`**。`hasMultipleEpisodes` 仍 false，结论不变。
- **S2** `09 §2.2/§5`「sourceKey 在扫描阶段就被丢弃」措辞过强：venera 真实 key 仍以 `LocalLibraryComicItem.sourceDisplayName='picacg'` 残留，且 `originalId` 可经 `loadVeneraMarks().sourceKey` 反查；只是二者非阅读数据契约。建议补作方案 c 的备选证据。
- **S3** 任务清单/`§2.1` 的 `local_library.dart:388-392` 应为 `389-393`。
- **S4** 补证 `download_model.dart:1281-1301` `CustomDownloadedItem.createLocalReadingData()` 用真实 sourceKey，锁定"仅本地库转换丢 key"。
- **S5** `09 §6`「Komiic/copy 单话中招」保持【推断/未确认】标签，勿因 `online_download_manager.dart` 构造存在即断言已中招。

## 9. 是否可交

**可交。** 核心结论（itemId、type=other、displayName='picacg'、hasEp=false/eps=null、`-缺`=covered、根因=`local_library.dart:504`+`download_model.dart:1162,102-103`+`reading_type.dart:44/49`）经独立实读全部成立，判据复推与方案评估方向无误；仅需按 S1–S5 做措辞与证据补强，无需返工根因或结论。
