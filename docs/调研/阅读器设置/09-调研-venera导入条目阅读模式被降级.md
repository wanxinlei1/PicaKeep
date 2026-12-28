# 09-调研：venera 导入条目阅读模式被降级（判据链 / 来源键丢失 / 影响面 / 方案评估）

- 状态: 已完成（参考、非执行）
- 创建时间：2026-12-06 02:21（Asia/Shanghai）
- 最后修改时间：2026-12-06 02:21（Asia/Shanghai；首版）
- 作者：只读调研子代理（r7-venera-mode）
- 关联：`docs/计划/round-01/41-计划-阅读器设置持久化修复.md`（41 号；§10 已执行「本地图集尊重全局」，真机未做）。**本主题若成立，将作为 41 §11 追加**（同主题「阅读模式持久化」，按 `AGENTS.md`「编号 = 主题」不新开编号）。
- 性质：参考型调研。只读代码与文档，**未改代码、未跑 flutter/dart/build/test/adb**、未做 git 写操作、未派子代理。
- 证据口径：`【事实】`=本次实读源码/文档可复核（附 `文件:行号`）；`【推断】`=由代码路径推导、缺真机/运行证据；`【未确认】`=本次无法证实。

---

## 1. 用户原文与需求理解

### 1.1 用户原文（逐字）

> 「导入的venvar漫画会阅读时锁单页，虽然可以切换但没有持久化保存阅读设置。也就只有阅读时阅读器设置会变成单页，虽然可以手动切换但没有持久化保存设置
> 所以能不能全部都可以保存啊，怎么会默认降级呢」

### 1.2 截图事实（本次任务给定，作为观察证据）

- 图1：工具页「venera 导入管理」，**覆盖 1 条 / 未覆盖 0 条**；条目「C102おまけ本 アリスとの後日談 爱丽丝酱的后日谈」，副标题「来源：picacg · **缺标签**」。
- 图2：「已下载」页该条目，4.71MB，右下角来源标显示「**picacg-缺**」。

### 1.3 需求理解

1. **要修的对象**：venera 导入到本地库的漫画，进阅读器后被「按来源默认」压成单页（`ReadingMethod.leftToRight`），用户设的全局阅读模式（`settings[9]`）看似没生效。
2. **可手动切换但不保存**：用户能在阅读器里切走单页，但下次重进又回到单页——这正是 41 号已修机制「会话内派生、不写全局」的表现：派生值覆盖了用户全局值，全局值本身未丢。
3. **核心诉求**：用户要求「**全部都可以保存**」，即所有来源都尊重用户全局阅读设置；并质疑「怎么会默认降级」——**反对继续按来源默认单页**。
4. **边界**：用户没有提到要保留 Pixiv 单页；其原话倾向「全部都能保存」，因此 Pixiv 是否继续强制单页，是本次方案必须显式对比的分歧点（见 §8）。

---

## 2. venera 导入的已下载条目实际字段（任务 1）

### 2.1 构造链路

venera 导入 = 在原 venera 根下写一份标准 `download.db`（`venera_import_staging.dart:80-149`），本仓按普通「本地库来源」扫描成 `LocalLibraryComicItem`。

【事实】扫描构造点：`lib/foundation/local_library_scan.dart:413-441`（`LocalLibraryComicItem(...)` 整块）。

| 字段 | 实际值 | 依据 |
|---|---|---|
| `itemId` | `local_download::<LocalLibrarySource.id>::venera_<sha1 前 16>` | `local_library_scan.dart:369`（`'local_download::${source.id}::$rawId'`）＋ `venera_import_staging.dart:198-201`（`_workId` 取 sha1 前 16） |
| `originalId` | `venera_<sha1 前 16>`（即 db 的 `id` 列 `rawId`） | `local_library_scan.dart:415`；venera 写入侧 `venera_import_staging.dart:127,134-135` |
| `type` | **`DownloadType.other`** | 条目由 json 含 `sourceKey` → 解析成 `CustomDownloadedItem`（`download_model.dart:213-214`），该类 `type` getter **恒为 `DownloadType.other`**（`download_model.dart:1162`）；`_effectiveDownloadTypeForLocalItem` 直接返回 `item.type`（`local_library_static.dart:56-64`） |
| `sourceDisplayName` | **`'picacg'`** | `local_library_scan.dart:421-422` → `local_library_static.dart:66-73`（`CustomDownloadedItem` 分支返回 `item.sourceDisplayName`）→ `download_model.dart:1208-1210`（= `sourceName`）；json `sourceName = sourceKey`，覆盖条目为真实 key `'picacg'`（`venera_import_staging.dart:145,217-229`） |
| `episodeFiles` | **`{}`（空）**【推断】 | `local_library_scan.dart:424-425`（`cachedItem?.episodeFiles ?? const <int, List<String>>{}`）。新导入目录未进封面/文件缓存时为空 |
| `eps` | **`['全部']`（长度 1）** | `local_library_scan.dart:387-389`：`baseItem.eps` 为空 → `_buildLocalEpisodeNames(baseItem.downloadedEps.length=0)`；`_buildLocalEpisodeNames(0)` 在 `local_library_static.dart:403-408` 返回 `const ['全部']`。`baseItem.eps` 为空是因为 `CustomDownloadedItem.eps = chapters?.values ?? ['EP 1']`（`download_model.dart:1145`），而 venera json 的 `chapters` 是**空对象 `{}` 而非 null**（`venera_import_staging.dart:224`），故 `values` 为空列表 |
| `downloadedEps` | **`[]`（空）** | `local_library_scan.dart:390-392`；venera json 写 `'downloadedEps': []`（`venera_import_staging.dart:223`） |
| `hasEp`（阅读数据） | **`false`** | `hasMultipleEpisodes`（`local_library.dart:389-393`）：`episodeFiles.length>1` 假、`!containsKey(0)&&containsKey(1)` 假、`_eps.length>1`（1>1）假、`_downloadedEps.length>1`（0>1）假 → false；`createLocalReadingData` 里 `hasEp = hasMultipleEpisodes`、`epsMap = hasEp ? … : null`（`local_library.dart:493-499`） |

### 2.2 关键分叉（本调研的核心事实）

【事实】**同一条目在两条路径上看到两个不同的 `sourceKey`**：

- 已下载页 / 工具页：走 `CustomDownloadedItem.sourceDisplayName` / `sourceKey`，是 json 里的真实值 **`'picacg'`**（`download_model.dart:1208-1210`、`1164`）。
- 阅读器：走 `LocalLibraryComicItem.createLocalReadingData` → `sourceKey: _sourceKeyForDownloadType(type)`（`local_library.dart:504`；私有包装定义在 `local_library_static.dart:1278-1280`，转调 `download_model.dart:80-105`），`type=DownloadType.other` → **`'other'`**（`download_model.dart:102-103`）。

【事实】`LocalLibraryComicItem` **根本没有 `sourceKey` 字段**（字段清单 `local_library.dart:325-349`），json 里的 `'picacg'` 在扫描阶段就被丢弃，只能靠 `DownloadType` 反推，而 `CustomDownloadedItem.type` 恒为 `other`，于是必然退化成 `'other'`。

---

## 3. 「picacg-缺」是什么（任务 2）

【事实】来源文案生成：`download_page.dart:310-357`。

1. `_downloadedItemSource(item, veneraMarks)`（`:323-335`）先取 `_downloadedItemSourceLabel(item)` 得到基础来源名，再查 venera 标记：`final mark = veneraMarks?[_veneraMarkLookupId(item)]`（`:328`）。
2. **`-缺` 的触发条件是 `mark != null && mark.covered`**：满足则返回 `'$source-缺'`（`:331-334`）；否则原样返回（`:332`）。
3. `_downloadedItemSourceLabel`（`:338-357`）优先 `item.sourceDisplayName`，本条为 `'picacg'`（见 §2）；`_veneraMarkLookupId`（`:300-308`）用 `originalId`（= `venera_<sha1>`）去查标记表，与标记表主键一致（`venera_import_marker.dart:48-49`）。

【事实】`covered` 的语义：venera 匹配器只在**同时拿到 `sourceKey` 与 `comicId`** 时才写入覆盖索引（`venera_import_matcher.dart:117-133`，`_putCoverage` 入参 `sourceKey/comicId` 见 `:182-190`）。因此 `covered=1` 意味着**来源能被认出、`sourceKey` 是存在的（`'picacg'`）**。

【结论】`-缺` **不是**「缺 sourceKey」，而是「命中源、但条目没有标签（元数据不全）」的展示后缀；它与截图「来源：picacg · 缺标签」「覆盖 1 / 未覆盖 0」完全吻合。**【事实】它是已下载页展示层的显示名**（`--` 后缀只在 `_downloadedItemSource` 产生；代码明确警告不要下沉到 `sourceDisplayName` getter，`download_page.dart:320-322`），**不是 sourceKey**。

---

## 4. 为什么会被判单页（任务 3，逐行推演）

【事实】判据：`lib/pages/reader/reading_type.dart:35-50`；调用点：`lib/pages/reader/comic_reading_page.dart:213-219`。

代入本条目的**阅读数据实际值**：`comicType = ComicType.other`（`download_model.dart:31-33`）、`sourceKey = 'other'`（`download_model.dart:102-103` → `local_library.dart:504`）、`hasEp = false`、`eps = null`（`local_library.dart:493-499`）。

| 行 | 代码 | 本条结果 |
|---|---|---|
| `:41` | `if (comicType == ComicType.pixiv) return true;` | `other` ≠ `pixiv` → 不命中 |
| `:42` | `if (comicType != ComicType.other) return false;` | `comicType == other` → 条件假 → 不返回 |
| `:43` | `final key = sourceKey.trim().toLowerCase();` | `key = 'other'` |
| `:44` | `if (readerReadingIsComic(key)) return false;` | 漫画集合仅 `picacg/ehentai/jm/hitomi/htmanga/nhentai/copy_manga/komiic`（`reader_image_quality.dart:210-220`），不含 `'other'` → `false` → 不返回 |
| `:45` | `if (key.startsWith('custom_')) return false;` | `'other'` 不以 `custom_` 开头 → 不返回 |
| `:48` | `if (key == 'local_album') return false;` | ≠ `local_album` → 不返回 |
| `:49` | `return !(hasEp && eps != null && eps.length > 1);` | `hasEp=false` → `!(false)` = **`true`** |

→ `readerSourcePrefersSinglePage` **返回 `true`**；再由 `readerSessionPageModeFor`（`:56-71`）：`:69` 不返回 null，`:70` 全局非 `'1'/'2'` 不早退，`:71` **返回 `'1'`** → 阅读器按单页左→右呈现。**【事实】**

**决定性是在 `:49` 的兜底**，但**根因前置是 `sourceKey` 变成了 `'other'`**：

- 若 `sourceKey` 是 **`'picacg'`**（真实源）：`:44` `readerReadingIsComic('picacg')=true` → **`:44` 直接 `return false`**，尊重全局 → 本条根本不会单页。
- 若 `sourceKey` 是 **`'other'`**（本条实际值）：命中 `:49` 兜底 → 单页。
- 若 `sourceKey` 是 **空 `''`**：`key=''`，`:44` 假、`:45` 假、`:48` 假 → 同样落 `:49` → 单页（与 41 §8-6 记录的「老数据 `sourceKey` 为空按兜底仍单页」同源，`41:504`）。

所以「为什么被判单页」= **`:49` 兜底句 + `sourceKey` 退化成 `'other'`** 两个条件同时成立。

---

## 5. 根因归属（任务 4）

**两个缺陷同时存在，需分开写清：**

### ① 设计问题：判据把「无章节 / 未识别来源」归入默认单页

【事实】`:49` 的语义是「没有 ≥2 话就默认单页」。它对「单话远程库、无源图片收藏」是既有产品意图（41 §3.4 明确保留），但同一句也把**未知来源（`'other'`/空）**一并吞进单页。这正是用户说的「默认降级」——判据没有「未知来源不降级」的分支。

### ② 通用契约缺陷（更根本）：venera/自定义下载条目在阅读数据里丢失真实 `sourceKey`

【事实】venera 导入**写对了** json：`sourceKey='picacg'`、`sourceName='picacg'`、`comicId` 齐全（`venera_import_staging.dart:145,217-229`）。问题出在**回读成阅读数据**这一步：`LocalLibraryComicItem` 不保存 `sourceKey`（`local_library.dart:325-349`），`createLocalReadingData` 用它唯一的 `DownloadType` 反推（`local_library.dart:504`），而 `CustomDownloadedItem.type` 恒为 `other`（`download_model.dart:1162`）→ 真实 `'picacg'` 被压成 `'other'`。

【事实・决定性证据】同一条目：已下载页显示 **`'picacg'`**（走 `CustomDownloadedItem.sourceDisplayName`），阅读器却拿到 **`'other'`**（走 `DownloadType` 映射）——**同一数据两条路径不一致**，证明不是「venera 没写对 sourceKey」，而是「本地库 → 阅读数据的这条通用转换把 sourceKey 丢了」。

【结论・归属】应以 **②为主根因、①为触发条件**。②不限于 venera：任何以 `CustomDownloadedItem` 落库的 `local_download::` 条目（Komiic / copy_manga / `custom_*` / 单话下载）都会同样把 `sourceKey` 压成 `'other'`（见 §6）。①决定「压成 `'other'` 之后会怎样」——正好落到单页兜底。

【重要限定】`:42` 的 `comicType != other` 与 `:44` 的漫画集合都无法挽回，因为阅读数据的 `comicType` 同样来自 `DownloadType.other`（`download_model.dart:31-33`）。所以「判据只看 `sourceKey`」的既有设计（`reading_type.dart:24-28` 注释）在 venera 条目上**失效**——它假设上游能给出真实 `sourceKey`，而本地库这条链路给不出。

---

## 6. 影响面（任务 5）

【事实】判定只看四个入参：`comicType`（=`comicTypeForDownloadType(type)`）、`sourceKey`（=`sourceKeyForDownloadType(type)`）、`hasEp`、`eps`。`type` 由条目类型决定。

| 条目形态 | `type` → `comicType` / `sourceKey` | `hasEp` | 是否被单页降级 | 依据 |
|---|---|---|---|---|
| **venera 导入 · 单目录（覆盖，如本条 picacg）** | `other` → `other` / `'other'` | false | **中招** | §2、§4 |
| **venera 导入 · 单目录（未覆盖）** | `other` → `other` / `'other'`（json `sourceKey='venera_import'` 同样被丢，`venera_import_staging.dart:218`） | false | **中招** | 同上 |
| **venera 导入 · 多目录/多话（若 `episodeFiles>1` 或 chapters>1）** | `other` → `other` / `'other'` | true（eps>1） | **不中招**（`:49` false） | 【推断】取决于扫描是否给 `episodeFiles>1` |
| **其它 `local_download::` CustomDownloadedItem（Komiic / copy_manga / `custom_*` / pixiv），单话** | `other` → `other` / `'other'` | false | **中招**【推断】 | `download_model.dart:1162`、`local_library.dart:504`；构造见 `online_download_manager.dart:1807-1823,1838-1853` |
| **上类但多话** | `other` → `other` / `'other'` | true（eps>1） | 不中招 | `:49` false |
| **具名源 `DownloadedComic`（picacg 24hex）/ `DownloadedGallery` / `DownloadedJmComic` 等** | 非 `other` | — | 不中招（`:42` return false） | `download_model.dart:12-34` |
| **本地图集 / 本地压缩包 `local_album`** | `favorite` → `other` / `'local_album'` | — | 不中招（`:48` false） | `download_model.dart:100-101`；41 §10 |
| **远程库条目** | 视数据源 | 多话→不中；单话/无 eps→中 | 部分 | `41:125,461-462` |
| **图片收藏（无源 `sourceKey=''`）** | `''` | 单话 | 中（已知残余） | `41:504` |

**已下载页里会命中（显示 `-缺`）的来源标形态**：只要 venera 标记表 `covered=1` 即加 `-缺`，与阅读器是否降级无关；因此「已下载页显示 `xxx-缺`」的条目**全部**属于「venera 导入且被覆盖」，而它们（单话形态）**绝大多数**会中招。

【未确认】「普通已下载 Komiic/copy 单话条目是否真在本地库以 `CustomDownloadedItem` 形态出现并被单页降级」——代码路径上应当中招，但可能被别的入口（如非本地库阅读）绕开；需真机按「已下载 → Komiic 单话 → 全局设 5」复现确认。多话 Komiic 不受影响（`41` 的 Komiic 用例即多话）。

---

## 7. 「能不能全部都可以保存」的方案评估（任务 6，只列方向）

> 共同目标：让 venera 导入条目尊重用户全局 `settings[9]`；用户原话倾向「全部都能保存」。

### 方案 a：取消所有「按来源默认单页」派生（`readerSessionPageModeFor` 恒返回 `null`）

- 收益：最彻底，所有来源（Pixiv / 远程单话 / 无源图片收藏 / venera / other / local_album）全部尊重全局，完全兑现用户「全部都能保存」。用户切单页也能存。
- 风险：推翻 41 号多处既有裁决（Pixiv 单页、远程单话、无源图片收藏）；Pixiv 单页体验被改（41 §8-10 明确「Pixiv 会话内手动切换仍持久化到全局」是既有行为，方向 a 会让默认也变）；回归面最大，需改大量测试与文档。
- 涉及文件：`lib/pages/reader/reading_type.dart`（`:35-71` 整块退化为 return null，或阅读器不再调用）、`lib/pages/reader/comic_reading_page.dart:211-226`。
- 与 41 §10 冲突：**严重冲突**（§10 只摘了 `local_album`，明确否决「只留 Pixiv、其余全尊重全局」的彻底方案，见 `41:671,639`）。

### 方案 b：只保留 Pixiv 强制单页，其余全部尊重全局

- 收益：覆盖 venera / `other` / 远程单话 / 图片收藏；对「默认降级」质疑给出干净答案；保留 Pixiv 既有单页。
- 风险：推翻 41 §3.4「远程库单话/图集、无源图片收藏保留单页」的裁决；改动 `:35-50` 判定结构（删除 `:49` 兜底与 `:44/:45/:48` 部分早退逻辑），测试与文档需较大同步。
- 涉及文件：`reading_type.dart:35-50`；`docs/架构/reader.md` §十二（`:114-115`）。
- 与 41 §10 冲突：**冲突**——`41:639` 明确记录用户 2026-12-05 选方向 A、**未选**「只留 Pixiv」的方向 b；采纳 b 需用户重新裁定。

### 方案 c：修 venera 导入，让阅读数据带上正确 `sourceKey`

- 收益：最贴合「导入缺陷」根因；改后 venera 条目的 `sourceKey='picacg'` → `:44` 早退 → 尊重全局；同时修好已下载页与阅读器不一致；不改变其它来源策略。
- 风险：`LocalLibraryComicItem` 需新增 `sourceKey` 字段并在扫描时透传 json `sourceKey`（`local_library_scan.dart:413-441`、`local_library.dart:300-349,504`），改动跨「扫描 → 条目 → 阅读数据」三层，回归面中等；只修 venera，**不修**「无源图片收藏 / 单话其它 Custom 条目」；`sourceKey` 为空的老数据仍单页。
- 涉及文件：`lib/foundation/local_library.dart`、`lib/foundation/local_library_scan.dart`、（复用）`download_model.dart`。
- 与 41 §10 冲突：**不冲突**，是并行补强。

### 方案 d：判据加兜底——`sourceKey` 为空或 `'other'` 时 `return false`（unknown 不降级）

- 收益：最小改动，直接消掉用户感知的「默认降级」；venera（`'other'`）、老数据（`''`）、图片收藏无源全部转为尊重全局；不碰 Pixiv、不动多话判断。
- 风险：会把「单话远程库 / 无源图片收藏」等也一并放行（它们多为 `'other'`/空），实际等于部分走向方案 b 的效果；语义上「unknown 不降级」是新裁决，需确认产品意图；`sourceKey` 合法但不在漫画集合的其它来源（如未来新源）也会被放行。
- 涉及文件：`reading_type.dart:43-49`（在 `:44` 后或 `:49` 前加 `'other'/''` 早退）。
- 与 41 §10 冲突：**轻微冲突**——`41:504` 把「`sourceKey` 为空按兜底单页」列为已知残余，方案 d 会推翻该残余的处置（改为不降级）；与 §10 方向 A 本身可并存。

**评估结论（供决策，不代选）**：若只求「venera 别降级且保留其它既有默认」→ **c**；若求「彻底不再默认降级」→ **b**；若求「最小改动止血」→ **d**；**a** 违背 41 既有裁决最多，除非用户明确要「全部都能保存」到连 Pixiv 单页都不要。

---

## 8. 既有测试与文档影响（任务 7）

【事实】测试文件：`test/reader_page_mode_persistence_test.dart`。

| 方案 | 会失效的用例（`文件:行号` + 断言） |
|---|---|
| **a（恒 null）** | `:149-182`「Pixiv 恒单页」中 `:158-169` 断言全局 `'3'/'4'/'5'/'6'` → `'1'`（变 null，失效）；`:286-304` 构造用例断言 `logic.readingMethod == leftToRight`（失效）；`:244-251`「无 eps 远程库单页」断言 `isTrue`（失效）；`:266-282` Komiic 用例断言与全局一致（本就 null，仍过） |
| **b（仅 Pixiv）** | `:244-251`「无 eps 的远程库单页」断言 `readerSourcePrefersSinglePage(...) isTrue`（应变 false，失效）；`:235-243` 多话远程库仍 false→null（过）；`:184-197`、`:199-233` `local_album` 仍 null（过）；Pixiv 组（`:149-182`）过 |
| **d（`''`/`'other'` 早退 false）** | 测试文件内**无**以 `sourceKey:''` 或 `'other'` 为入参的用例（仅有 `'pixiv'`/`'remote_library'`/`'local_album'`/`'komiic'`/`'copy_manga'`/`'custom_x'`），故现有用例**不失效**；但 **41 计划 §7.2 的验收条 `41:464`**「`sourceKey=''`、`hasEp=true`、`eps={'1':'EP 1'}` → 单页倾向 `true`」被推翻（属计划验收条，非测试文件）。建议新增 `sourceKey='other'`/`''` 用例固化新意图 |

【事实】文档：
- `docs/架构/reader.md` §十二（`:104-117`）：需改 **`:114`「判别口径」**（补/改 `other`/空早退）与 **`:115`「保留单页默认的来源」**（若 b/d/a，需删「远程库单话/图集 / 无源图片收藏」等）。
- 41 计划 §10：若采纳 **b/a**，需在 41 追加新章（§11）显式推翻 §10「方向 A 未选只留 Pixiv」的前提（`41:639`）；若采纳 **c/d**，与 §10 兼容，仅需在 §11 说明与 §8-6（`41:504`）的残余处置关系。

---

## 9. 落点建议（任务 8）

【建议】**追加到 41 号计划（同主题「阅读模式持久化」）作为 §11，不另开新计划。**

理由：
1. `AGENTS.md`「编号 = 主题，不是批次」——本问题是 41 主题「阅读器阅读模式设置持久化」的直接延续（同一函数 `readerSourcePrefersSinglePage`、同一派生链 `readerSessionPageModeFor`），应同文档追加章节，不新开编号。
2. 41 已有 §10「本地图集」同型先例：同样是「按来源默认单页」判据对某一类条目误降级，采用「追加章节 + 冲突表」的方式处理；本主题应沿用同一体例。
3. 与 §10 一样，本章若要执行，也必须**显式记录与既有裁决（Pixiv/远程单话/无源图片收藏保留单页、§10 方向 A）的冲突**，用冲突表而不是改写原文（保持行号稳定，调研文档按行号引用 41）。
4. 本调研（09）作为「大型专题调研」放在 `docs/调研/阅读器设置/`，符合 `AGENTS.md`「大型调研 → `docs/调研/` 下专题文件夹」。

【未确认】用户是否愿意接受「连 Pixiv 也不再有默认单页」（决定 a/b 之争）；以及方案 c 的透传改动是否触发 `LocalLibraryComicItem` 序列化（`toJson` `local_library.dart:442-467`）的兼容问题——本次未实测。

---

## 10. 一句话根因与修复落点（便于回写）

【事实】venera 导入条目的阅读数据 `sourceKey` 被本地库按 `DownloadType.other` 压成 `'other'`（`local_library.dart:504` + `download_model.dart:1162,102-103`），而判据 `reading_type.dart:44` 只认漫画源集合、认不出 `'other'`，最终落到 `:49` 的「无 ≥2 话即单页」兜底返回 `true`，`readerSessionPageModeFor` 据此派生 `'1'`（`reading_type.dart:71`）。

【方向】优先考虑方案 **c（透传真实 `sourceKey`，让 `:44` 早退生效）** 或 **d（unknown 不降级）**；若用户坚持「全部都能保存」，则评估 **b** 并重新裁定 41 既有默认集；**a** 与 41 §10 冲突最大。
