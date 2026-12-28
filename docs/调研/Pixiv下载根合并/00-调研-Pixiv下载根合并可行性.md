# 00 调研 · Pixiv 下载根合并可行性

> 状态：**已完成（参考稿、非执行；已整合独立验证与文档审阅意见，供参考）**
> 涵盖：回答「现有『迁移下载根』能否把 Pixiv 两个已有下载根的库合并」，梳理现状根因、数据身份、合并语义与冲突矩阵、推荐路线及若实现前的 P0 设计前置；不涉及代码改动，也不构成执行授权。
> 日期：2026-12-26
> 来源：三个只读调研子代理的取证、三个未参与调研的独立验证子代理的审查，以及本文撰写者对关键代码的抽读复核（抽读清单见 §10）。
> 关联：`lib/foundation/pixiv_library_locations.dart`（M2 整根迁移）、`lib/foundation/pixiv_download_migration.dart`（M1 旧内容归位）、`lib/foundation/pixiv_library.dart`、`lib/foundation/local_library_scan.dart`、`lib/foundation/history.dart`、`lib/pages/settings/download_settings.dart`、`docs/调研/` 既有专题。
> 边界：本文为**参考稿（调研结论快照）**，全部为**静态代码抽读 + 独立验证裁决**，不是已实现/已执行/已通过实现验收的证据；未运行测试、构建或真实迁移，未操作真实设备/数据库。文中【事实】以代码为准；【建议】是调研推荐，非计划；【未确认】需后续验证或由产品决策。

## 1. 结论摘要

1. **现状不支持合并。** 当前「迁移下载根」（M2，`relocatePixivLibrary`）在目标目录存在且非空时直接抛 `StateError('目标目录已有内容，请选择空目录；不会覆盖或合并现有库')`（`pixiv_library_locations.dart:195-197`）。用户截图正对应这一预检失败：目标已有任何条目（含隐藏文件、空壳 Pixiv 结构、`.nomedia` 等）都被整体拒绝，**不存在「把源库并入已有目标库」的链路**。
2. **「2%」是初始显示值，不是实际进度。** 失败弹窗的 `_value` 初始为 0.02（`download_settings.dart:1492`），预检失败时还没进入 copy 阶段，失败帧回落到该值。弹窗固定提示「迁移日志与两边资料都已保留，可稍后重试或继续」对这次预检失败**不准确**：该分支在写 journal 之前就抛错，设置页/文件夹页也没有可接续该次失败的「继续迁移」入口；错误态只有「重试」「关闭」，重试仍撞同一非空检查。
3. **预检失败不是「毫无写盘」。** 入口已调用统一写目的地守卫 `ensureWritableDownloadDestination`（`download_settings.dart:646`；非 Android 直接返回 true、不写探针；Android 空串路径也直接返回 true；其余 Android 路径才经权限门禁并可能执行 `probeWritableDirectory` 写/删 `.picakeep_write_probe_*`，`internal_directory_browser.dart:658`、`:727-749`、`:807`）。此外还有旧根的 `library.initialize()`（可能补建表/补行，`pixiv_library.dart:242-259`）与 `rememberPixivLibrary(previous)`（会写 roots，`pixiv_library_locations.dart:107-126`；`download_settings.dart:673-681`）。准确说法是：**入口已调用统一守卫（Android 非空路径可能写/删探针，非 Android 不写）；未切换下载根、未写 settings、未写迁移 journal、未拷贝/删除下载内容**。
4. **旧内容归位（M1）≠ 合并整根。** `migratePixivDownloadEntries`（`pixiv_download_migration.dart:900`）只搬旧根里的 Pixiv 条目，文件层是移动/删除源；数据库层可对目标 `download` 表已有行做 `insert or ignore` 合并并保留 `.bak`（`:396-409`、`:427-440`），但文件判等只用大小/文件数/总字节（`:494-537`）；同名不匹配时把旧目标隔离为 `*.conflict_*` 再搬入源（`:692-708`），**不是内容合并**。入口文案「同名条目会跳过，不会覆盖」（`download_settings.dart:994-997`）与上述隔离重搬行为不完全一致。
5. **真正合并必须解决身份问题。** 不同根各有随机 `libraryId` 和独立子文件夹 `download.db`；合并入已有目标库后，源作品若改用目标 `libraryId`/`folderId`，本地阅读历史的复合 target（`local_download::pixiv_folder::{libraryId}::{folderId}::pixiv{id}`）不会命中。**合并提交流程必须把 `history.db` 旧复合 target 重映射为新 target（或明确告知用户进度不继承，推荐继承并作为前置设计）**。
6. **只切换设置或只拷文件会造成「双根并存」。** `pixivLibraryRoots(current)` 会返回当前根 + 全部已登记 roots（`pixiv_library_locations.dart:128-132`），`rememberPixivLibrary` 只追加不去除（`:123-125`）；若合并后不处理 roots，源根仍参与扫描，可能重复展示/计数。
7. **结论强度：可行，但属于全新能力，需独立设计。** 建议保留 M2「空目录整根搬迁」行为与安全不变量不动，另建 `mergePixivLibrary` 类独立入口、独立预检、统一写闸门/排他锁、专用内容哈希与冲突判定、专用 journal/报告/恢复、专用切换；先持久化合并意图再复制发布（见 §6）。

## 2. 现象与根因（截图 2% / 迁移失败）

### 2.1 预检拒绝的条件与时机【事实】

`relocatePixivLibrary`（`pixiv_library_locations.dart:178`）在 `PixivLibrary(from).exclusive(...)` 内依次：有未完成根迁移 journal → 拒绝（`:187`）；pending 文件操作 / `hasActiveWrites` / 子 folder 有待处理下载（`:188-194`）→ 拒绝；**`Directory(to).existsSync() && Directory(to).listSync().isNotEmpty` → 抛「目标目录已有内容，请选择空目录；不会覆盖或合并现有库」**（`:195-197`）。该检查发生在 `_saveRootJournal`（`:206`）与 `MigrationTaskController.begin`（`:210`）之前，因此本次失败没有 journal、没有任务记录，也无法走「继续迁移」。

成功流程要求目标为空且目标与源快照一致、目标 `libraryId` 与源相同：`snapshotOf(from, includeDigest:false)`（`:376-387`）→ 复制 staging → `snapshotMatches`（`:445`）→ 发布 rename（`:450-455`）→ cleaning 阶段先 `_validateTargetLibraryIdentity`（`:479`；实现 `:563-569`）并 `matchesSnapshot`（`:483`）→ `removeSnapshot` 删源（`:494`）→ cleaned 阶段切换 roots/redirects（`:519-529`）、trash `relocatePaths(from,to)`（`:548`）、封面根 rebind（`:549`）、`relocateJournalPaths(from,to)`（`:553`）→ journal 删除（`:556`）。即：**现有 M2 是「空目标整根搬迁 + 删源 + 切换」，没有合并路径。**

### 2.2 进度与失败态【事实】

`PixivRootMoveDialogState` 的 `_value` 初值 0.02（`download_settings.dart:1492`）；失败时 build 用本地 `_value` 作为 `overallFraction`（`:1619-1632`），因为任务 `begin` 尚未发生，失败帧仍显示 2% 与「迁移失败」（`:1627`）。错误态固定附加「迁移日志与两边资料都已保留，可稍后重试或继续。」（`:1666-1668`），按钮为「重试」「关闭」（`:1674-1683`）；`_retry` 重置为 0.02 并 `_run(useTask:false)`（`:1594-1602`），对这次失败仍会再次撞上非空检查。

### 2.3 哪些发生了、哪些没有【事实】

| 已发生 | 未发生 |
|---|---|
| 入口已调用统一写目的地守卫 `ensureWritableDownloadDestination`（`download_settings.dart:646`；非 Android 不写探针，Android 非空路径可能写/删 `.picakeep_write_probe_*`，`internal_directory_browser.dart:658`、`:727-749`、`:807`） | 切换下载根（`settings[146]` 未写） |
| 旧根 `library.initialize()`（可能建表/补行，`pixiv_library.dart:242-259`；调用 `download_settings.dart:680`） | 写迁移 journal（`pixiv_root_move.json` 未生成） |
| `rememberPixivLibrary(previous)` 追加 roots（`download_settings.dart:681`；`pixiv_library_locations.dart:107-126`） | 拷贝/删除任何下载作品内容 |
| 迁移前对非 Pixiv 共用根等的前置检查 | 目标库登记、历史重映射、封面 scope 变更 |

因此不能把这次失败概括为「绝对没有任何写盘」；但可以明确「没有动作品内容、没有切换根」。

## 3. 数据模型与身份【事实】

- **根 `download.db`** 包含：`download`（`id TEXT PRIMARY KEY, title, subtitle, time, directory, size, json`，`pixiv_library.dart:140-142`）、`pixiv_library`（单行随机 UUID，`:247`、`:254-255`）、`pixiv_folders`（root folder 固定 `id='root'`，`:249`、`:258`）、`pixiv_operations`（`:251`）。
- **子文件夹**各有独立 `download.db`，带 `pixiv_folder_identity(library_id, folder_id)`（`:323-367`、`:1113-1121`）。作品下载 id 为 `pixiv{illustId}`（`online_download_manager.dart:286`、`pixiv_reading_data.dart:39`），`json.comicId` 为裸 illustId。
- **身份冲突**：`rememberPixivLibrary` 会拒绝「两个不同目录拥有同一 libraryId」（`pixiv_library_locations.dart:118-119`），所以不能把源根整库副本直接注册为目标根，也不能原样复制子库 identity；合并入目标库时，若新建 folder，必须用目标 `libraryId` + 新随机 `folderId` 写 identity（`pixiv_library.dart:365-367`）。
- **作品形态**：目录（旧/关打包）、多图 zip（`<baseName>.zip`）、单图。`snapshotOf` 对目录逐文件算 sha256，对 zip 只对整个 zip 文件算摘要、不展开内部（`pixiv_snapshot_scan_worker.dart:116-140`）；M1 的 `_entityMatches` 只比长度/文件数/总字节（`pixiv_download_migration.dart:494-537`）；M2 快照传 `includeDigest:false`（`pixiv_library_locations.dart:376-387`），只有文件集/大小可作判据。
- **本地复合 target**：扫描生成 `local_download::${source.id}::$rawId`（`local_library_scan.dart:389`、`:521`、`:635`、`:795`），其中 `source.id` 对 Pixiv 为 `pixiv_folder::$libraryId::$folderId`（`pixiv_library.dart:72`、`local_library_scan.dart:179`）；`rawId` 即 `pixiv{illustId}`。本地库阅读前会调用 `ensureHistoryBeforeRead`（`lib/pages/download_page.dart:135`、`lib/pages/local_library_page.dart:2234`、`:2291`）；`lib/tools/read_history_helper.dart:155-173` 的 target 取自 `localCoverReferenceForItem(comic)`；`lib/foundation/cover_local_owners.dart:32-36` 仅对 `isLocal` 身份返回 `local_work::...`，否则返回 `item.id`。Pixiv 本地条目经 `downloadedCoverIdentity`（`cover_local_owners.dart:221-248`，先查 `sourceRowJson` 记录，再走 `CoverIdentity.fromSource`）与 `CoverIdentity.fromSource('pixiv', …)`（`cover_identity.dart:38-102`，`pixiv` 分支 `:83-84`，构造为 `isLocal=false`，见 `:101`）判定为非 local 身份，因此 `localCoverReferenceForItem` 返回 `item.id` 这个复合 target。阅读器用 `HistoryManager().findSync(readingData.id)` 精确查 target（`lib/pages/reader/comic_reading_page.dart:201`、`history.dart:724-737`，SQL 为 `where target == ?`，见 `:425-436`）。
- **在线/本地收藏的 Pixiv target**：在线 Pixiv 的 history target 是裸 illustId——`PixivReadingData.id` 返回 `comic.id`（`pixiv_reading_data.dart:34`；`:39` 是带前缀的 `downloadId`），`pixiv_comic_page_v2.dart:205-207` 以 `target: data.id` 写入历史。本地收藏通常也由 `_stripKnownPrefix` 剥前缀得到裸 illustId（`local_favorites.dart:494-501`），但 `localCoverReferenceForItem(comic)` 以 `local_work::` 开头时会替换 target（`:517-518`），此类引用不应被误改。
- **合并对历史的影响【推断，来自独立验证裁决】**：合并入已有目标库后 `id` 变为目标 `libraryId/folderId` 下的复合值，旧 `history.db` 行仍指向源身份 → 不会命中。因此合并提交流程必须定义旧复合 target → 新复合 target 的重映射（保留 title/time/进度字段；覆盖主库及可能副库；处理新 target 已有记录的冲突；不误改在线裸 id 与本地收藏 target（含 `local_work::` 引用）），或明确告知用户阅读进度不继承；本文推荐继承并作为前置设计。`history.image_favorites`（`history.dart:401-410`）等其它按 target 引用的表是否也需重映射**未核实**。

## 4. 合并语义与冲突矩阵（建议，非已实现）

**合并定义【建议】**：以目标库为基底，源根在磁盘上**只读保留、不删源**；只导入源根中「已完成 `download` 行 + 实体完整可读」的 Pixiv 作品；目标既有作品、未知文件、非 Pixiv 行全部保留；不做相似内容去重、不覆盖、不选「更高清/更新版本」，不自动迁移队列目标。

**等价判据【建议】**：同作品 ID + 同形态 + 同相对文件集 + 大小 + 逐文件内容哈希。zip 必须展开到条目逐条校验，并处理加密/损坏/重名/zip-slip/超大解压；目录与 zip 视为不同形态。M1 的长度/数量/总字节判据不能复用为合并内容等价判据。

| 场景 | 建议策略 | 写入目标登记 |
|---|---|---|
| 同 ID、同形态、同内容（逐文件哈希一致） | 识别为重复，跳过 | 否 |
| 同 ID、异内容/异形态/尺寸/语言/版本 | 判为冲突报告，保留双方，不覆盖 | 否 |
| 同名不同 ID | 目标名保留；源按不覆盖命名或报告 | 视命名方案确定 |
| 目标独有 / 源独有且完整 | 目标独有保留；源独有导入 | 源独有导入 |
| 目标已有非 Pixiv 行 / 未知文件 | 保留，不判冲突、不清理 | 不动 |
| 未完成 download、失败行、未完成 `pixiv_operations`、活跃 lease、取消但可恢复的队列任务、暂存 `.pixiv_download_*` / `.pixiv_pending_*`、回收站与已删除条目 | 不自动导入，冻结并提示用户处理 | 否 |

**补充【事实】**：M1 在数据库层可「合并」目标独有行（`insert or ignore`，源版本优先，保留 `.bak`，`pixiv_download_migration.dart:396-440`），但实体层不匹配时会隔离旧目标为 `*.conflict_*` 再搬入源（`:692-708`），并在成功后删除源（`:575-639`）。M1 不能直接作为整根合并实现。

## 5. 双根、切换与写闸门（建议，非已实现）

- **根集合/切换**：`pixivLibraryRoots(current)` 返回 `{current, ...roots}`（`pixiv_library_locations.dart:128-132`），`rememberPixivLibrary` 只追加（`:123-125`）。合并后若仅改 `settings[146]`（`pixiv_download_naming.dart:30`）而不处理 roots，源根仍被扫描；`_buildSources`（`local_library_scan.dart:143`）对每根每 folder 添加独立 source，独立验证指出扫描不做按 `rawId` 去重、`_aliasIndex`（`:1387`）后扫描覆盖。**建议**：专用切换流程明确当前根；源根若作为可回退的磁盘副本保留，必须退出应用扫描/roots 或按作品去重并定唯一权威副本；不要用解析到目标的 redirect 冒充保留源根。
- **写闸门**：M2 现有检查（pending、leases、未完成 Pixiv 任务，`pixiv_library_locations.dart:188-194`）不覆盖所有写者——普通下载写库入口 `_upsertDownloadRecord`（`online_download_manager.dart:5194-5250`）直接经 `_openDownloadDb`（`:5252-5253`）调用 `PixivLibrary.openDownloads(rootPath)`（`pixiv_library.dart:202-213`，仅打开/设 PRAGMA/建 schema，未加 `exclusive`）写 `download` 表，未见 `PixivLibrary.exclusive` 包裹（该入口在普通与 Pixiv 下载分支均被调用，如 `:3119`、`:3881`；**该断言来自独立验证与局部抽读，本文未穷举全部写者/调用路径**）；`hasPixivFolderTasks` 会跳过已取消任务（`online_download_manager.dart:1946-1951`），但取消且可恢复进度的任务仍会持久化到 `download_queue.json`（`:4562`、`:4576-4581`、`:4701-4704`），`download_queue.json` 位于在线下载根（`_queueFilePath` 拼路径，`:4561-4563`；`_saveQueueNow` 使用 `_defaultOnlineDownloadRoot()`，`:4570-4573`、`:5148-5151`；默认普通根为 `<数据目录>/download`，见 `download_root.dart:5-12`）；当 Pixiv 使用独立默认根 `download_pixiv`（`pixiv_download_root.dart:31-47`）时不在 Pixiv 根内，但根共用/重合时同目录（`effectiveDownloadRootsFrom` 允许三个根重合，`online_download_manager.dart:5175-5192`），必须纳入冻结与排他锁范围；任务保存 `pixivTarget`（`:1906`）。**建议**：合并需要统一写闸门——暂停/排空普通与 Pixiv 队列（含 paused/error/cancelled-but-recoverable）、阻止新入队、检查根迁移与旧归位/维护、暂停扫描和封面维护、对源与目标同时排他锁；视范围拒绝与普通漫画根共用或加单独行级锁。保留源根时不得改写源 roots/redirects/trash/封面 scope；源根运行任务不应继续写，需用户先处理或重写 target（并处理 id 变化）。
- **封面与回收站**：目标新作品需 `registerDownloadedCover` / 同步目标根 owner scope；封面账本在 `App.dataPath/cover_lifecycle`，scope 按根路径哈希；保留源根时不要 retire 源 scope 或改源回收站路径；`LocalTrashStore.relocatePaths` 与封面 rebind（`pixiv_library_locations.dart:548-549`）只在真正移动/删除源时做。

## 6. 推荐路线与 P0 前置（调研建议，不是执行计划）

**保留现有 M2「空目录整根搬迁」行为与安全不变量不动；新增独立「合并到已有 Pixiv 库」入口**，包含独立预检、排他锁/写闸门、专用内容哈希、专用 journal/报告/恢复、专用切换。M2/M1 高层流程不能复用：M2 要求目标全等并删源、M1 会移动并删源。

若决定实现，必须先补的设计（P0，均来自独立验证裁决，本文未实现）：

1. **根切换与身份/历史**：明确当前根与 roots 归属、源根扫描退出/去重、folder 映射（新 folder 需目标 libraryId + 新 folderId identity、同名 folder 处理）以及 `history.db` 复合 target 重映射与冲突策略（§3、§5）。
2. **完整写闸门与队列处置**：覆盖普通/Pixiv 队列含 paused/error/cancelled-but-recoverable、新入队、扫描/封面维护、旧归位/根迁移；双根排他锁（§5）。
3. **先持久化合并意图/恢复日志**（含源/目标、libraryId、folder 映射、行数据、形态、快照/哈希、op、状态机），再复制/发布。正确顺序为：journal → 复制 → 校验 → 发布（不覆盖既有目标）→ 目标 SQLite 事务插入行 → 提交/通知/封面登记/历史重映射/切根 → 写最终报告。每步幂等可重跑、崩溃恢复落在条目/文件边界、取消不回滚已成功内容、不删已有目标。`transfer` 的 prepared 日志/staging/事务局部内核可借鉴，但不能直接承担跨库合并编排；**不要复用 `pixiv_root_move.json`**，也不要把新 kind 直接塞进 `pixiv_operations`：该表是 M2 操作日志，压缩与恢复只识别既有 kind（`transfer`/`batch`/`create`/`rename`/`keep`/`remove`/`restore`，`pixiv_library_maintenance.dart:166-177`）；遇到未知 kind 的 complete 行会在删除任何记录之前返回 `unrecognized-completion`（`:69-100`），未完成操作也不会被压缩；新 kind 的真实风险是使维护中止、恢复逻辑不认识，而不是被压缩掉。维护只留最近 100 条摘要（`:19`、`:95-109`），故合并专用报告应独立持久化，不能依赖该表留存合并报告。
4. **哈希/冲突/folder 映射规则**：§4 的同 ID + 同形态 + 逐文件哈希（zip 展开校验、防 zip-slip/加密/损坏/重名/超大解压），不自动去重/覆盖/选优；处理 folder 身份与同名冲突。
5. **入口与高层流程完全分离**：独立预检（目标既有库、空间、身份、写闸门）、专用流程与专用恢复，不复用 M2/M1 高层编排。

**独立验证补充项【建议】**：空间预检、取消语义与报告、`.nomedia`/暂存文件保护、测试矩阵（同 ID 同内容/异内容、异形态、同名不同 ID、zip 展开、崩溃恢复、取消、并发写闸门、roots 切换、历史重映射等）。

**MVP 建议（需用户确认，未实现）**：只导入目标 root（最兼容，目标 `folderId` 为 `root`，但会丢源自定义文件夹分组；若保留分组，必须在目标库 `createFolder` 新建 `folderId` + 目标 `libraryId` identity，并处理同名 folder 与历史 target 映射）；目标为基底，源磁盘根保留但退出应用扫描/当前根；报告明确显示成功/跳过/冲突/失败/未处理。**待用户拍板**：合并后是否切换当前根、源根保留形态、是否保留文件夹分组、历史进度继承策略、冲突 UI 展示。

## 7. 独立验证记录

三个独立验证子代理（未参与调研）**均给出「需修复」而非无条件通过**：

- **flow 验证**：迁移机制本身正确，但 B/D 绝对化措辞需修正（入口前置副作用）、M1 文案/行为范围需精确、M2 目标非空拒绝缺自动化测试、`to` 为同名普通文件时预检只查 `Directory(to)` 不会拦截（已确认为静态风险，§8）。
- **data 验证**：裁决了历史复合 target 与双根扫描事实，并指出封面 owner、写闸门、zip 展开哈希、journal 顺序、folder/身份冲突等 must-fix。
- **plan 验证**：指出 5 个 P0 设计缺口（根切换/身份、完整写闸门、先持久化意图、哈希/冲突/folder 映射规则、入口/高层流程完全分离），并补充空间预检、取消/报告、`.nomedia`/暂存保护、测试矩阵。

综合裁决：现有代码**不能**直接承担合并（且截图场景不是合并失败而是空目标预检失败）；「支持合并」需要新增能力与上述 P0 设计。本文已按独立验证裁决与后续文档审阅意见修订绝对化措辞（本文为参考稿，非已实现、非已执行、非已通过实现验收）；修订后进入新一轮独立复审。

## 8. 未确认项与附带发现

**未确认项**
- `history.image_favorites` 等其它按 target 引用的表是否存复合 target、是否需要重映射：未核实。
- 普通下载器写根内 DB 的完整写者清单、取消可恢复队列与 `pixivTarget` 重写的全部分支：来自独立验证/调研子代理及本次局部抽读（本次补读了 `_upsertDownloadRecord`/`_openDownloadDb`，`online_download_manager.dart:5194-5253`，及 `_runPixivTask` 写库点 `:3881`；另读 `hasPixivFolderTasks` 与 `_saveQueue`/`_shouldPersist`，`:1946-1951`、`:4576-4581`、`:4701-4704`），本文未穷举全部写者与分支。
- 双根扫描「无按 rawId 去重、`_aliasIndex` 后扫描覆盖」具体实现细节：来自独立验证，本文抽读了 `_buildSources` 入口与 `_aliasIndex` 赋值行（`local_library_scan.dart:143`、`:1387`），未逐行重读循环。
- zip 解压安全的完整边界（加密、重名、zip-slip、超大解压）与具体限额：设计未定，需实现前确认。
- 合并冲突报告/UI 的呈现方式与文案；源根保留后是否允许用户一键清理；保存空间预检阈值。

**附带发现（不在本次范围，仅记录）**
- **已确认的静态风险（本次未修复，待实现或测试处理）**：`to` 为同名普通文件时，`_validateRootMove`（`pixiv_library_locations.dart:158-176`）只拒绝链接/路径包含等；`:195-197` 只检查 `Directory(to).existsSync() && Directory(to).listSync().isNotEmpty`，而 `Directory(to).existsSync()` 对同名普通文件为 false，故不会被该预检挡住，会继续写 journal/复制，并在发布阶段 `Directory(temp).rename(to)`（`:448-455`）失败。
- 设置槽位漂移：实际 Pixiv 根设置槽为 146（`pixiv_download_naming.dart:30`），但 `docs/架构/00-总览.md:148` 与 `:189` 仍写 `settings[152]`。
- `online_download_manager.dart:3836-3837` 传 `zipEnabled: true`，而同文件 `:3828` 注释与 `pixiv_download_naming.dart:41-42` 表明多图打包默认关；字面不一致已确认，是否构成实际缺陷未进一步核实。
- 测试现状：已有 M2 恢复/进度与 M1 合并隔离测试，但 M2 目标非空拒绝可能无自动化测试（本次在 `test/` 检索「目标目录已有内容」「不会覆盖或合并」未命中专门断言，不能排除其它形式覆盖）。

## 9. 关键证据索引

| 主题 | 位置 | 要点 |
|---|---|---|
| M2 非空拒绝与写 journal 顺序 | `pixiv_library_locations.dart:195-197`、`:206`、`:210` | 目标非空即抛；journal/任务在其后 |
| M2 成功流程 | `pixiv_library_locations.dart:376-455`、`:479-556`、`:563-569` | 空目标、快照全等、身份校验、删源、切换 roots/trash/封面/路径 |
| roots 只追加、同 libraryId 拒绝 | `pixiv_library_locations.dart:118-132` | 双根并存风险 |
| 弹窗 2% 与失败态文案 | `download_settings.dart:1492`、`:1594-1602`、`:1627`、`:1649`、`:1666-1668`、`:1674-1683` | 初始 0.02、重试/关闭按钮、固定提示 |
| 入口前置副作用 | `download_settings.dart:646`、`:673-681`；`internal_directory_browser.dart:658`、`:727-749`、`:807` | 统一守卫（非 Android 不写探针；Android 非空路径才可能写/删）、initialize、remember |
| 旧归位文案与实现 | `download_settings.dart:994-997`、`:1034`；`pixiv_download_migration.dart:396-409`、`:494-537`、`:692-708` | 仅搬 Pixiv；db 层 insert or ignore；判等弱；冲突隔离 |
| 数据模型 | `pixiv_library.dart:140-142`、`:242-259`、`:323-367`、`:72` | download/pixiv_library/pixiv_folders/pixiv_operations；独立子 folder identity |
| 快照/zip 摘要 | `pixiv_snapshot_scan_worker.dart:116-140`；`pixiv_library_locations.dart:376-387` | 只摘要整个 zip 文件；整根迁移 size-only |
| 复合历史 target | `local_library_scan.dart:179`、`:389`；`history.dart:425-436`、`:724-737`；`comic_reading_page.dart:201`；`read_history_helper.dart:155-173`；`cover_local_owners.dart:32-36` | 本地库阅读写入复合 target 并精确查询；换身份则断 |
| 在线/收藏裸 target | `pixiv_reading_data.dart:34`、`:39`；`pixiv_comic_page_v2.dart:205-207`；`local_favorites.dart:494-501`、`:517-518` | 在线 history 为裸 illustId（`:39` 是带前缀 `downloadId`）；本地收藏通常剥前缀，`local_work::` 引用例外 |
| 队列/写闸门 | `online_download_manager.dart:1946-1951`、`:4561-4563`、`:4570-4581`、`:4701-4704`、`:5194-5253`；`pixiv_download_root.dart:31-47`；`download_root.dart:5-12` | 已取消但可恢复仍持久化；`pixivTarget`；队列在在线下载根，根可重合；`_upsertDownloadRecord` 直接写库 |
| 设置槽 146 | `pixiv_download_naming.dart:30` | 与总览文档 `:148`/`:189` 的 152 不一致 |
| 操作摘要保留/维护压缩 | `pixiv_library_maintenance.dart:19`、`:69-100`、`:166-177` | 最近 100 条上限；仅既有 kind 可压缩，未知 complete 返回 `unrecognized-completion`；未完成不压缩 |

## 10. 文档与测试附注（方法与本次核对范围）

- 本文由文档撰写子代理根据既有调研与独立验证结论汇总，并亲自抽读以下代码位置核对：`pixiv_library_locations.dart:1-330,331-570`；`pixiv_download_migration.dart:1-260,280-490,490-640` 及若干 grep；`download_settings.dart:640-769,975-1059,1450-1689`；`download_settings.dart` 的 grep（694 附近、1034、1492、1666 等）；`pixiv_download_naming.dart:1-50`；`online_download_manager.dart:1935-1974,3820-3854` 及 grep；`pixiv_library.dart:40-259,1280-1434` 及 grep；`pixiv_snapshot_scan_worker.dart:1-148`；`history.dart:370-449` 及 grep；`local_library_scan.dart` 的 grep（`:143`、`:179`、`:389`、`:1387` 等）；`docs/架构/00-总览.md:140-208`；`pixiv_library_maintenance.dart` 的 grep（`:19` 等）。本次修订又抽读核对：`pixiv_library_maintenance.dart:1-220`；`online_download_manager.dart:1890-1959,2120-2179,2630-2699,3060-3139,3760-3899,4550-4629,4690-4719,5140-5269`；`pixiv_download_root.dart:1-80`；`download_root.dart:1-92`；`pixiv_library.dart:200-279`；`pixiv_library_locations.dart:100-229,370-479`；`internal_directory_browser.dart:640-839`；`local_favorites.dart:470-549`；`pixiv_reading_data.dart:1-70`；`pixiv_comic_page_v2.dart:180-239`；`cover_identity.dart:1-120`；`cover_local_owners.dart:1-80,210-269`；`read_history_helper.dart:110-174`；`download_page.dart:110-159`；`local_library_page.dart:2200-2319`；`comic_reading_page.dart:185-224`；`history.dart:50-169,215-284,415-464,700-779`。
- 未运行测试、构建或迁移；未操作真实设备/数据库；本文撰写任务仅新增本文档，未改任何既有文档、源码、测试、配置或依赖；工作树中的其它改动非本文作者所为。
- 参考型结论快照：若后续实现改变预检/身份/roots 逻辑，应重新核对本文事实标注；本文不进入执行/待执行流程，也不构成实现授权。
