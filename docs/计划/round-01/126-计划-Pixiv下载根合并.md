状态: 部分完成
类型: 计划
创建时间: 2026-12-26 17:31
最后修改时间: 2026-12-31
来源/作者: 写计划子代理（merge-plan-writer）；计划修订子代理（plan-fix、plan-fix-2、plan-fix-3）
关联计划: 无。依赖事实来源：`docs/调研/Pixiv下载根合并/00-调研-Pixiv下载根合并可行性.md`（参考稿，非执行；本计划不修改它）
编号说明: round-01 当前最大编号 125（文件 `125-计划-AI下载支持pixiv与komiic.md`）；最大号+1 = 126，写入前确认 126 未被占用。目录内 100 等三位数是历史编号，不改变取号规则；不复用断号。
涵盖: Pixiv 专属下载根「合并到已有 Pixiv 库」新入口：只读预检与用户确认、内容等价判定与冲突矩阵、完整作品复制/校验/发布/目标登记/安全删源、文件夹映射、源根退出扫描与残余保留、应用内只读残留查看与导出、本地阅读进度继承与写屏障、统一写闸门与启动级持久屏障、独立 journal 与持久报告、后台任务与显式停止、崩溃恢复、UI 与测试验收。
状态说明: §19–22 记录切换目录、待提交设置冲突与 Windows 测试清理。§23 补充正常退出后的跨进程恢复。完整客户端、系统中断及其他待验项见交接第 167–169、171 条。
修订记录: 2026-12-26 18:44 计划修订子代理按 G2 初审两方向意见修订：精确历史 target、发布不覆盖边界、备份重试、切根 redirects/副本、写入口封闭清单、队列 fence、后台任务、历史写屏障、Android 残留取用、逐项保留报告与可复跑静态检查；状态仍为草稿待复审。2026-12-26 19:35 计划修订子代理（plan-fix-2）按 G2 第二次复审做定向修订（修订二版）：T-M2 `publishClaimed` 后 final 写入/读回失败闭环为 `failed/publishIncomplete` 与人工处置；S4 GUI/headless 共用启动安装 + `test/flutter_test_config.dart` 集中测试 allow guard；P-M1 队列 fence 改两阶段栅栏（admission→activeRun/tail 检查→同步临界升级 hold，不扰动在飞写者）；历史写屏障补切根时 alias 注册/进程内保留/旧页面写合并语义并修正 API 名；P-M3 导出目的地 canonical 校验并拒绝源/目标根内；T-M5/P-M2 将 `HistoryManager.init` 等纳入写入口、等待/复用与专用连接；并修正 type 来源、放弃边界、空间公式、测试矩阵去重等；状态仍为草稿待定向复审。2026-12-26 20:07 计划修订子代理（plan-fix-3）按最后一轮小修请求修订（修订三版）：S4 旧测试（pixiv_library_maintenance_test / pixiv_root_recovery_test）集中 guard 覆盖不到的 null 写入改为显式 allow guard 安装/恢复 + 全量 grep；冷启动 pending journal 的 `HistoryManager.init()` 改无等待只读/惰性路径、resume 只等屏障前已开始且不依赖合并完成的普通 init（防互等）；P-M1 hold 队列写拒绝改为路径/任务/条目相关性守卫（`_saveQueueNow` 不整体拒、无关任务保存/入队成功）；S1 历史删除 UI 改为实例调用；S2 alias 解析传递到最终 target（A→B→C）带环/深度保护；状态仍为草稿待定向复审。 G2 通过记录: 2026-12-26 20:18 G2 独立审计划已通过（plan-recheck-tech 与 plan-recheck-product 两位复审均通过、可进入 G3）；用户已授权实施；状态置 `待执行`，等待执行子代理按计划开工（开工时执行者按约束改为 `执行中`）。

# 126 · Pixiv 下载根合并（合并到已有 Pixiv 库）

## 0. 结论摘要（先读）

1. **新增能力，不改旧入口语义**：保留 M2「空目录整根搬迁」（`relocatePixivLibrary`，目标必须空、成功后删源、切根；`pixiv_library_locations.dart:178-226, 195-197`）与 M1「旧内容归位」（`migratePixivDownloadEntries`，`pixiv_download_migration.dart:900-1200`）；新增独立「合并到已有 Pixiv 库」入口、预检、执行、恢复与报告。
2. **合并后的结果（用户拍板）**：合并结束后**切换当前 Pixiv 根到目标根**；源根中**同 ID 同内容重复项**、**同 ID 异内容/异形态冲突项**、**同名不同 ID 冲突项**以及无法安全导入的项**一律留在源根原路径，不移动、不删除、不写入目标登记**；只有「不重复且可安全导入的完整作品」才执行：复制到目标→逐项校验→不覆盖发布→目标 DB 事务登记→目标封面登记成功并读回→随后按安全顺序删除源作品。源根退出应用扫描、roots/库列表，不作为第二套库展示；磁盘保留重复/冲突项及源根/源文件夹元数据，报告逐项列出保留项；应用内提供只读查看与导出到用户选定目录（不删源、不覆盖导出目标）。
3. **文件夹分组保留**：只对含「可迁移作品」的源文件夹在目标库新建分组（目标 `libraryId` + 新 UUID `folderId` + `pixiv_folder_identity`），重名加后缀；源 root 映射到目标 root；只含重复/冲突的源文件夹不建空目标夹；不复制源库 DB/identity，不改目标默认夹/既有排序。
4. **历史进度继承**：`history.db` 主库及可能副库中，**唯一按精确旧/新复合 target 全串**筛选与聚合，不设 `type` 门槛（真实本地扫描经 `ensureHistoryBeforeRead` 创建的本地复合行 type 为 `other(6)` 或 `sourceKey.hashCode`；type 8 来自在线 Pixiv 裸 illustId，不是本地复合行来源）；重复项映射到目标既有条目，迁移项映射到新目标条目；冲突项不映射、不误绑；按实际写入语义合并：`readEpisode` 是累计已读集合取并集，`ep/page/maxPage/type` 取最近阅读位置主行（不按数值取最大、不倒退为 0 的完成态），`time` 取最新，主行 type 原样保留。先做可复用的一致性备份，再按库事务提交；切根提交时登记进程内旧→新 target alias 后才释放写屏障，alias 保留到进程结束，旧页面继续写也解析到最终 target（alias 链传递解析）并按并集合并。在线裸 `illustId`、本地收藏 target、非目标行只读不动；未映射/孤立行保留并报告。
5. **安全与可恢复**：独立 journal（`App.dataPath/pixiv_library_merge/journal.json`）与独立持久报告；不复用 `pixiv_root_move.json`，不向 `pixiv_operations` 写新 kind（该表维护仅识别既有 kind，未知 complete 会使维护返回 `unrecognized-completion`，`pixiv_library_maintenance.dart:166-177, 69-100`）。GUI 与 headless 两个启动入口在 `App.init()` 后、任何根/配置读写前统一调用启动安装（安装 fail-closed 持久写屏障、加载 journal 状态、注册合并 checkpoint；不自动 resume）；统一写闸门按 §10.4 封闭清单覆盖下载、队列、扫描、封面、历史（含 `HistoryManager.init()` 等自动初始化/搬移入口）、导出、回收站、旧归位/迁移/维护。文件发布用独占创建（`publishClaimed` 后 final 写入/读回失败为 `failed/publishIncomplete`，只有恢复复核 manifest 完整等于期望时才可认已发布，否则停住、保留源并报告路径与人工处置步骤）、目录发布如实标注外部竞态边界；封面登记失败即项失败并阻止切根；历史阶段用写屏障串行化，切根提交时登记进程内旧→新 target alias 后才释放并保留到进程结束。失败不回滚已成功迁移；可续跑、幂等，绝不先删源后登记，也不把中断残留误判成用户重复。
7. **可观察与后台运行**：报告 `retainedItems[]` 逐项列出源/目标的重复、冲突、非 Pixiv 行与未知项，报告页/完成页可进入只读残留查看与导出；返回键只收起页面、合并在后台继续，只有显式「停止合并」在安全条目边界停止且不自动回滚/不自动继续。
6. **交付必须经 G2**：本计划状态为草稿，G2 通过前不得执行；执行完成后必须走 G4 独立审执行；真机/真实用户迁移未授权、未实施，只能如实标 `部分完成` 或在用户明确授权并完成验证后另按门禁收口。

## 1. 任务目标与用户已定产品语义

### 1.1 目标

在不改变 M2「空目录整根搬迁」和 M1「旧内容归位」行为的前提下，提供一个可预检、可确认、可恢复、可持久查看报告的「合并到已有 Pixiv 库」能力，把当前 Pixiv 专属下载根中**不重复且可安全导入的完整作品**并入已存在的目标 Pixiv 库，继承源文件夹分组与本地阅读进度，并让源根残留项按用户接受的语义退出应用展示。

### 1.2 用户已拍板语义（逐条作为不可改写的验收硬约束）

以下语义已由用户最终定稿，实现不得改回调研稿中的旧候选语义（例如“源根保留并继续扫描/保留为第二库”“自动覆盖/选版本”“相似内容去重”）：

1. 合并完成后**当前 Pixiv 根切换为目标根**（`settings[pixivDownloadDirSettingIndex]`，实际槽位 `146`，见 `pixiv_download_naming.dart:30`）。原有「空目录整根搬迁」入口与行为整体保持不变（目标必须空、成功后删源、切 roots/redirects、封面/回收站重定位）；新增独立的「合并到已有 Pixiv 库」入口/模式，不使用 M2 的高层流程。
2. 源根处理：目标库中**已有同内容的重复项留在源根原路径**，不移动、不删除；**不重复且可安全导入的完整作品迁移到目标根**（先复制、校验、提交目标登记，成功后按安全顺序删除源里的该作品，完成“移过去”）；**冲突/无法自动合并的项也留在源根原路径**，不移动、不删除。合并完成后**源根退出应用扫描范围、roots/库列表**，不作为第二套库展示；磁盘保留重复/冲突项及必要的源根元数据/库信息（便于回退或人工取用）；报告给出原路径与原因。重复/冲突项不在应用库中展示是用户已接受语义。
3. 保留源文件夹分组：在目标库中为有迁移作品的源文件夹建立对应分组/文件夹，使用目标库 `libraryId` + 新 `folderId`/identity（不得复制源 identity/DB）；重名文件夹加后缀/不混合；root 与排序映射须明确；若某源文件夹只有重复/冲突项，不新建空目标文件夹；源文件夹分组变成目标库内分组、不丢。
4. 继承本地阅读进度：把 `history.db` 中源库的旧本地复合 target 映射到新目标库对应 target（重复项映射到目标已存在条目，迁移项映射到新建目标 folder/条目；主库及可能副库均处理）；保留更完整记录，明确定义新 target 已有历史时的冲突策略；先备份、事务化、可恢复；不误改在线裸 illustId、本地收藏 target（含 `local_work::` 例外）；不把冲突项进度误绑到目标已有同 ID 的不同版本；未映射/孤立行保留并说明。
5. 冲突处理与展示：同 ID 同内容才去重；同 ID 不同内容/不同形态（目录/zip/单图）、同名不同 ID 等冲突一律不覆盖、不自动选版本；冲突/重复留源根原路径，不写入目标登记；合并结束后展示报告，列出成功/跳过（重复）/冲突/失败/未处理及原因、源路径、目标路径；报告可持久查看（不是短提示一闪而过）。线上/本地收藏在线历史等只读不动。
6. 其他已定规则：与源/目标根、Pixiv 队列或当前合并相关且未完成的任务（含 paused/error/cancelled 可恢复）、未完成 `pixiv_operations`、活跃 lease、暂存 `.pixiv_download_*`/`.pixiv_pending_*`、回收站/已删除条目不自动合并，先冻结并提示用户处理；不自动迁移队列 target；不做相似内容去重；不自动删除源根中的重复/冲突；不合并普通下载根/其他来源（只处理 Pixiv 专属根）；目标既有作品、未知文件、非 Pixiv 行全部保留。不相干且不共享根/队列的普通下载任务可继续运行。
7. **合并报告与残留取用（本次修订拍板）**：报告不能只给数量，必须逐项列出源/目标的重复、冲突、未处理/失败、源/目标非 Pixiv 行与未知文件（含路径/存在性/原因/状态）；应用内提供只读「查看源根保留项」及将选中项/全部保留项复制导出到用户选择目录的能力。Android 默认根位于应用私有目录，必须让用户能在应用内列目录并导出，不能只给路径/复制路径。
8. **后台与停止（本次修订拍板）**：返回/离开合并页只收起页面，合并继续；返回不触发停止。仅显式「停止合并」在当前作品完成后生效，不自动回滚已成功项，不自动继续；停止/失败后页面可重进查看并显式恢复。只在任何目标侧持久写入之前（含创建 probe/staging 之前，`targetWritesStarted==false`）允许安全放弃；创建任何 staging/probe 均已越窗，此后只有显式停止/保留现场/恢复，不提供自动回滚（细节与人工处置见 §11.8）。

### 1.3 对用户的影响与诚实告知（UI、报告、文档必须一致）

- 合并成功后，成功迁移的原件从源根删除（目标副本经校验且目标登记/封面登记成功后才删）；重复/冲突/无法验证的原件仍在源根磁盘原路径，但**源根不再被扫描，也不在下载根/下载文件夹/本地库列表出现，不会作为第二套库展示**。这些残留项**不能从应用本地库直接打开**；旧本地历史若指向冲突项，该行保留但不改写、不绑定新目标条目，因此可能打不开或指向失效的旧复合路径，这是已接受语义；报告逐项列出原路径。成功迁移/重复项的旧本地 target→新 target alias 在切根提交时登记并保留到本进程结束，旧页面继续写/删时解析到新 target，不产生旧 target 孤儿行。
- **取用不丢失**：文件仍在磁盘、身份/文件夹库元数据保留；报告页/完成页的「查看源根保留项」进入应用内只读残留页，可查看目录/文件清单、复制路径，并把选中项或全部保留项**复制导出**到用户指定的可访问目录（Android 私有默认根也由应用自身可读后导出）。导出不删源、不移动源、不覆盖导出目标同名内容（唯一会话目录 + 独占创建）；导出目录先 canonicalize（必须已存在可访问），等于/位于源根或目标根内（含子目录、嵌套、经符号链接进入）一律拒绝并提示另选，拒绝/不可用时不创建任何导出目录/文件/manifest、零写入；仅两个根之外的可访问目录可导出，目标可写检查先于创建会话目录；失败保留源并报告。该入口不把残留设为可重新扫描的第二库。系统打开目录/分享不是必需能力，不新增依赖/平台 API。
- 文件仍在磁盘、身份/文件夹库元数据保留，便于人工取用或回退；本计划不提供“一键恢复已迁移项到源根”或“自动清理源残留”的按钮（删除已成功迁移的源项不可逆，绝不自动回滚）。
- 只有全部计划项均归入「成功/重复/冲突」，且无 `failed`/`unprocessed`、所有成功项封面登记成功并读回、无自有 staging/probe/quarantine 残留、history 阶段已提交且切根提交成功后才切根；若出现失败或未处理，合并停在可续跑状态，**当前根仍是源根**，已成功项仍留在目标（不可回滚、不回删）。发布前阶段失败（源读/staging 复制校验/目标 DB/封面/备份等）在解决空间/权限后可再次恢复按 journal 自动重试完成；**`publishClaimed` 后 final 写入/读回失败的 `failed/publishIncomplete` 例外**：不自动重写/删除/覆盖该 final，只有恢复复核 final manifest 完整等于源期望时才可认作已发布，否则停止并保留源/staging、不登记、不切根，报告列出该 final/staging 路径与人工处置步骤（保留或人工移走半成品），必须等用户/维护方处理掉半成品后再次显式恢复才可能完成。封面登记失败即使目标 DB 行已提交也算该项 `failed`、源不删、不切根、报告 `targetCoverStatus=failed`，恢复只重试封面登记，不重复插入行。报告/界面明示“部分完成，可继续合并”（`publishIncomplete` 同时明示人工处置步骤）；已迁移项在完成切根前不保证能在当前根下打开。
- 目标中既有作品、未知文件、非 Pixiv 行全部保留；不覆盖、不自动选“更新版本/更高清/更完整版本”，不做相似内容去重；源根中非 Pixiv 行/未知文件同样不删除、不合并，只留在源根并**逐项**写入报告“保留项/未移动项”分组（汇总文案：源根保留的重复/冲突/非 Pixiv/未知项 N 项，仍在原路径，不在应用库展示；目标既有保留项不动）。目标未知项可按 folder 折叠但展开能看到具体路径。
- 运行中返回/离开页面只收起页面，合并由任务壳/合并服务在后台继续，页面重新进入可监听同一任务；返回时确认只有一个「返回后台继续」动作，绝不弹「停止并保留进度」或调用停止。只有显式「停止合并」才在安全条目边界停止：当前作品完成完整提交循环后不再开始下一件，不执行后续 history/cutover，保留 journal，不自动回滚、不自动继续；恢复需用户再次显式操作。在任何目标侧持久写入之前（含创建 probe/staging 之前，`targetWritesStarted==false`）可安全放弃；一旦创建 probe/staging 或发生其它目标写入，不提供自动回滚/放弃/不删源/不删目标，只能显式停止/保留现场/恢复（§11.8）。

### 1.4 规模目标

全面但可执行：预计新增 13 个源码/页面文件、修改约 27 个既有 `lib` 文件、新增 8 个测试文件，并修改 1 个既有测试支持文件 `test/flutter_test_config.dart`（集中测试 allow guard；详见 §4.2/§4.3；执行时逐文件 analyze 的清单以 §4.3 为准）；本计划修订三版后为 1059 行（可用 `(Get-Content).Count` 复核）；安全与 must-fix 覆盖优先于最小改动，不遗漏已列验收。

## 2. 事实基线（本次实际读取，文件:行号）

> 以下为本计划撰写时实测抽读的事实；“未确认/需验证”只用于尚未知的技术细节，不用于替代用户已定语义或技术选择。

| 事实 | 证据（实际读取位置） | 对方案的影响 |
|---|---|---|
| M2 空目标整根搬迁存在，目标只要 `Directory(to).existsSync() && listSync().isNotEmpty` 即抛错，且预检后才写 journal/任务 | `pixiv_library_locations.dart:178-226`（`:195-197` 非空拒绝，`:198-206` journal 在检查后，`:210` 任务 begin）；`:474-556`（复制→发布→删源→切 roots/trash/封面） | 不能把“目标非空合并”塞进 M2；必须另入口、另 journal、另预检 |
| M2 路径校验拒绝等于/位于 `App.dataPath` 之内、相互嵌套、链接根 | `pixiv_library_locations.dart:158-176`（`:162-167`） | 默认 Pixiv 根 `<App.dataPath>/download_pixiv` 位于 `App.dataPath` 内（`pixiv_download_root.dart:37-47`）；合并**不能照搬**该校验，必须用独立 `_validateMergeRoots`（§5.3）；不改 M2 自身行为 |
| M2 成功切换写 `redirects[from] = to`、移除 roots 里的 from | `pixiv_library_locations.dart:519-529` | 合并禁止照搬“源根 redirect 到目标”；必须明确源根退出且不建立 from→to |
| roots/redirects 存储、`rememberPixivLibrary` 只追加 roots 并拒绝不同目录同 libraryId | `pixiv_library_locations.dart:78-132`（`:118-119`、`:123-125`） | 合并需独立 cutover；保留目标既有 identity；不复制源库 |
| 根集合 `pixivLibraryRoots(current)` 合并 current + 全部 roots；扫描按 `pixivLibraryRoots(effectivePixivDownloadRoot())` 读取所有 Pixiv folder source | `pixiv_library_locations.dart:128-132`；`local_library_scan.dart:143-185`（`:174-185`）；`download_snapshot_reader.dart:9-13` | 源根必须移出 roots，否则仍被扫描显示；与 M1 候选根也需隔离（见下） |
| M1 `pixivRelocationSourceRoots` 包含默认 `<App.dataPath>/download`、`<App.dataPath>/download_pixiv`、`settings[22]`，并排除当前根；该函数实际位于 `pixiv_download_root.dart:87-99` | `pixiv_download_root.dart:55-64, 87-99`；locations 负责 locations JSON 的读写（`pixiv_library_locations.dart:78-132`） | 合并后源根若仍在此集合，M1 检测/续跑会把它当“旧内容”重新搬入当前库，源根会复活；由 **`pixiv_download_root.dart:87-99` 读取 locations 的 residual 并通过 `isResidualPixivRoot` 过滤**（§8.4），不是 locations 过滤 |
| 根库 schema：`download(id TEXT PRIMARY KEY, title, subtitle, time, directory, size, json)`；`pixiv_library(id)`；`pixiv_folders(id,name,path,position,is_default,state)`；`pixiv_operations(id,kind,payload,stage,error)`；活动路径唯一索引 | `pixiv_library.dart:139-142, 242-259`（schema/初始化）；`:140-142` download；`:242-259` 根表；`:249` root 行；`:253` 路径唯一索引 | 目标登记要按这些既有表和 PK 语义写；同 folder 内同 ID 不能两行 |
| 子文件夹各自 `download.db`，含 `pixiv_folder_identity(library_id, folder_id)`；`PixivFolder.sourceId = 'pixiv_folder::$libraryId::$id'` | `pixiv_library.dart:58-75, 315-339, 344-381`（`:365-367` identity 写入）；`local_library_scan.dart:179`（source.id） | 新建目标文件夹必须写入目标 libraryId + 新 folderId identity；不能复制源子库 |
| `PixivLibrary.openDownloads(path)` 打开即确保创建 `download` 表；`initialize()` 会建全部根表/补齐根 UUID/root 行；`registered` 只检查文件存在 + `pixiv_folders` 表 | `pixiv_library.dart:176-178, 202-213, 242-262` | **只读预检不能调用 `openDownloads`/`initialize`/`rememberPixivLibrary`**，否则会写盘；必须另用只读 sqlite3 连接校验 |
| 根级写屏障 `rootWriteBlocked`、`_checkRootWritable`、`exclusive`、内存 lease；`hasActiveWrites` 按 `$root::` 前缀 | `pixiv_library.dart:112-139, 225-240, 414-431` | 合并可注册持久屏障 + 根 exclusive 锁；新租约在屏障下被拒 |
| 维护只保留最近 100 条 complete 摘要；只认 `transfer/batch/create/rename/keep/remove/restore` 七种 kind，未知 kind 的 complete 行返回 `unrecognized-completion`，未完成不压缩 | `pixiv_library_maintenance.dart:19, 49-110, 166-177`（`:72-79` 检查 stage，`:84-86` 未知 kind，`:95-109` 超过 100 删除） | 不复用 `pixiv_operations` 承载合并状态/报告；独立 merge journal + 独立报告文件 |
| 现有 `PixivLibrary.transfer` 可用于 folder 内移动，但不满足合并语义（`mergeForFolderRemoval`、目标存在时异常/跳过、快照 size-only）；不能作为 merge 高层 | `pixiv_library.dart:548-579`（`:564-577`）；`:1263-1288`（journal 路径重写） | 只复用底层原语（事务、rename、清理、snapshot 思路），高层自建 |
| 快照扫描：递归列举文件，拒绝链接/缺失；文件逐文件 sha256；zip 只当普通文件整体哈希、不展开；默认 `includeDigest` 参数可开 | `pixiv_snapshot_scan_worker.dart:102-148`（`:107-111` 链接/缺失，`:116-125` 文件哈希，`:127-140` zip 不展开）；M2 调用 `includeDigest:false`（`pixiv_library_locations.dart:376-388`） | 合并不能直接用 M2 的 size-only 快照，也不能用整 zip 文件哈希代表内部内容；需独立内容 manifest/zip 安全解析 |
| M1 归位：只搬旧根 Pixiv 行；判等仅类型/文件数/总字节/文件长度；目标同名不匹配先隔离 `*.conflict_*` 再搬源；目标 DB 整文件复制并 `insert or ignore` 旧行、保留 `.bak`；成功后再删源行；`_rowIsPixiv` 共用 `isPixivDownloadedItem`/`isPixivDownloadId` | `pixiv_download_migration.dart:158-171, 396-409, 427-455, 508-537, 701-718, 1087-1097, 1157-1184` | M1 是“旧根归位”且会覆盖式隔离搬入/移动，**不可作为合并**；可复用的只有 `isPixivDownloadedItem`/`parseDownloadedItemRecordJson`/Windows rename 重试/文件清理等底层原语 |
| 产物形态：目录、多图 zip（`kPixivArchiveExtension='.zip'`）、单图（图片扩展名 `.jpg/.jpeg/.png/.webp`，无扩展回退 `.jpg`） | `pixiv_artifact.dart:20-29, 38-52, 58-80, 251-265`；`pixiv_download_naming.dart:61` | 内容判定按物理形态；目录 vs zip vs 单图不同形态即冲突；只支持这四类图片扩展作为单图 |
| 归档读取服务 `getIndex` 会经过缓存并只保留图片条目（隐藏条目会被过滤），缓存命中条目 size 填 0；现有 `isValidArchiveEntryPath` 仅检查 `/`、`..`、空段、控制字符 | `archive_reading_service.dart:28-92`（`:51-62` 构造缓存结果）；`archive_models.dart:148-160`；`dart_zip_backend.dart:78-89`（`isHiddenArchiveEntry` 过滤，来自 grep） | 合并的全量内容 manifest 不能用过滤后的 `getIndex`；需合并专用原始条目解析/流式哈希（§6.2） |
| 下载任务：`pixivTarget` 保存落库根/libraryId/folderId；取消但可恢复进度会写 `download_queue.json`；队列保存路径默认在线下载根；队列文件含 `target`/`page`/`paused`/`error`/`cancelled`；`hasPixivFolderTasks` 忽略 cancelled 但 `_shouldPersist` 保留可恢复 cancelled | `online_download_manager.dart:549-590, 4561-4704, 1946-1951`（grep） | 相关未完成任务按目标根/libraryId/folder、根内临时输出、共用根/影响源目标来判定（**不能仅因共享全局 `download_queue.json` 就判相关**）；阻塞需覆盖 paused/error/cancelled；不自动 pause/save/改 target；不相干普通任务可继续 |
| Pixiv 下载写库直接 `_openDownloadDb`→`PixivLibrary.openDownloads`，再 `insert or replace into download` 并 `registerDownloadedCover`，未走 `PixivLibrary.exclusive`；队列/任务也有直接写 | `online_download_manager.dart:5194-5253`（`:5201`/`:5203`/`:5239`/`:5243`/`:5252`）；`:3714-3920`（`:3750` lease、`:3752-3754` `.pixiv_download_`、`:3881` upsert、`:3916` saveQueue） | 仅靠 `PixivLibrary.exclusive` 拦不住所有写者；必须在 §10.4 的封闭清单（`_upsertDownloadRecord`、队列保存、入队/调度等）加闸门 |
| 队列写闸/迁移锁已有 M4：`acquireDownloadMigration` 暂停并等待 activeRun、保存队列；`_downloadMigrationLocked` 在多个入口检查；释放时 committed 会重写 `chapterRoot` | `online_download_manager.dart:78-90, 890-945, 824-825, 1293/1362/1383/1634-1636/1838-1840/1875-1890/2104`（grep 定位），`main.dart:172-176` | 不能直接复用 M4 lease 的 `committed` 重写语义；新增独立 merge fence 采用**两阶段栅栏**（§10.1）：admission 标志只阻断相关新入队/控制/调度，不阻断既有已准入写者的写盘/保存队列，不阻断无关普通任务；入口同步检查相关 activeRun/未完成任务，若有立即中止且无副作用；只有已在途队列加载/队列尾写/普通保存才等待正常收尾（期间不启用写拒绝）；tail 收尾后在同一同步临界段重检并原子升级 hold（才启用队列/记录/封面/扫描写拒绝并创建 journal/lease）；**不调用 pauseAll、不写/暂停队列、不改任务状态/target**；相关性按根/libraryId/folder/根内临时输出/共用根判定，不能仅因共享全局 `download_queue.json` 判相关 |
| 任务收尾与入队会写队列并改任务状态：`_runPixivTask` 收尾 `_upsertDownloadRecord`（`:3881`）后 `finally` 调 `_saveQueue()`（`:3916`），catch 在 `:3906-3909` 把异常写入 `task.error`（非 paused/cancelled/waiting）；入队 `_enqueueChapters` 在 `:1700-1719` 保存队列失败会回滚 `chapterIndexes`/移除新任务并 rethrow；`_saveQueue` 经 `_queueSaveTail` 串行（`:4559-4568`） | `online_download_manager.dart:1700-1719, 3881, 3906-3918, 4559-4568` | 若 fence 在 tail 阶段启用写拒绝，或等到 activeRun 完成，会把在飞写者的保存失败转成 `task.error`/回滚：必须两阶段；tail 阶段允许既有写者正常写盘/保存队列，hold 只在同步临界升级后才生效；命中相关任务/activeRun 立即无副作用中止 |
| 本地扫描：每个 Pixiv folder 生成一个 `LocalLibrarySource`，source id 为 `folder.sourceId`；行 item id = `local_download::${source.id}::$rawId` | `local_library_scan.dart:174-185, 389, 456, 521, 635, 795` | 复合 target 形如 `local_download::pixiv_folder::<libraryId>::<folderId>::pixiv<illustId>`（构成自 `PixivFolder.sourceId` + rawId，`pixiv_library.dart:58-75`） |
| 历史库：主库 `getManagedDataRoots().first` 的 `history.db`，可能有副库（`roots.length > 1`）；表 `history(target PRIMARY KEY,title,subtitle,cover,time,type,ep,page,max_page,readEpisode)` 及 `image_favorites`；`find` 按 target 精确查询；`migrateLegacyTarget` 仅新 target 不存在时迁移并删除旧行；`getAll` 合并同 target 只按较新 time；`HistoryManager.init()` 会重开主/副库（建表/ALTER `_configureDatabase`、搬移/删除行 `_reconcileManagedHistoryStorage`）并 `dispose()` 旧句柄 | `history.dart:317-360, 374-411, 447-464, 506-548, 550-575, 577-632, 724-737, 786-809`；自动初始化调用方 `cover_startup.dart:62`、`pages/settings/app_settings.dart:245`、`server/managed_data_root_resolver.dart:270` | 合并需独立批量历史重映射与合并规则；旧 `migrateLegacyTarget` 不符合“新 target 已有记录时保留更完整”的要求；主/副库都要处理；`init()` 在 merge journal pending 或 barrier armed/held 时必须等待/复用、不得重开/释放活动句柄或建表/ALTER/搬移删行；merge 使用自持专用连接（§10.5） |
| 本地 Pixiv 扫描历史行的 `type` 实际为 `other(6)` 或 `sourceKey.hashCode`，不是 8、也不是稳定身份；type 8 来自在线 Pixiv 裸 illustId（`pixiv_comic_page_v2.dart:205-212` 以裸 `data.id` 写 `HistoryType.pixiv`；`read_history_helper.dart:37-39` 的 `DownloadType.pixiv→HistoryType.pixiv` 只命中在线裸 target 路径） | `lib/tools/read_history_helper.dart:11-47, 126-173`；`download_model.dart:158-245, 474`（Pixiv 下载是 `CustomDownloadedItem`，`type => DownloadType.other`，`sourceKey='pixiv'`）；`local_library_static.dart:56-64`；`local_library_scan.dart:405-436`；`pixiv_comic_page_v2.dart:205-212` | 历史筛选**只能精确匹配旧复合 target 全串**，不能加 `type == HistoryType.pixiv(8)`；真实本地夹具覆盖 type 6 与 `sourceKey.hashCode`；另造 type 8 复合行只作历史兼容种子；type 取主行原值，不强制改写为 8 |
| 阅读写入语义：`readEpisode` 是累计已读集合（读取加载期间 `history?.readEpisode.add(logic.order)`，落盘为完整集合），`ep/page` 是当前阅读位置；遇到第一页或最后一页会把 `ep/page` 置 0，所以数值最大不代表更靠后/更晚 | `comic_reading_page.dart:288-317, 438`；`history.dart:206-221, 634-654`；`saveReadHistory` 每次写当前 time | 并集 `readEpisode` 正确；`ep/page/maxPage` 必须取同一“最近阅读位置主行”，不可按数值取最大或混用其他行；type 取同一主行 |
| 历史写入口：`addHistory` 仅在无记录时插入、已有只记更新时间；`saveReadHistory` 更新当前进度；`migrateLegacyTarget` 为新 target 不存在时迁移并删旧；`remove/removeMany/clearHistory` 同步删除主副库；`readDataFromJson` 同步遍历且 `addHistory` 未 await；`ensureForLocalRead` 是阅读前入口；`HistoryManager()` 工厂取单例（`cache`/`HistoryManager.create()`，`databases` getter 在实例上；不存在 `HistoryManager.instance`） | `history.dart:271-315, 550-575, 577-632, 634-654, 656-667, 675-722`；`lib/tools/read_history_helper.dart:126-173`；`comic_reading_page.dart:317, 438` | 引入 `HistoryWriteBarrier`：普通异步写入口先等待、取得许可后解析进程内 `HistoryTargetAliasRegistry`（切根提交时登记并保留到进程结束），旧 target 重定向 newTarget；旧页 `saveReadHistory` 按 §9.2 语义与当前 newTarget 并集合并（`readEpisode=存储∪本次`、`ep/page/maxPage/time` 用较新写入），不得整值覆盖丢已读；同步删除在 merge/journal 存在时拒绝并提示，合并完成后有 alias 也解析到 newTarget；`migrateLegacyTarget` 保留签名、`ensureForLocalRead`/`ensureHistoryBeforeRead` 走 async guarded 包装；merge 用自持专用连接/不受公共锁与 `init()` 重开影响的 SQL 原语避免重入死锁 |
| 任务壳与启动：`MigrationTaskController.begin/run`、`handle.report/finish/fail` 由单例 ChangeNotifier 持有 future，页面离开不取消；GUI 启动 `main.dart:168-194`：`App.init → downloadMigrationAcquireWriteBarrier → appdata.readEssentialData → registerMigrationCheckpoints → checkDownloadPathOnStartup → initializeCoverLifecycle → _initializeOnlineFoundation`；**headless `--server` 分支 `_runHeadlessServer`（`main.dart:73-90`）也执行 `App.init → readEssentialData → initializeCoverLifecycle → _initializeOnlineFoundation`，但未安装任何 merge 屏障** | `migration_task.dart:322-335, 456-507, 770-811`；`main.dart:73-90, 168-204`；`migration_checkpoints.dart:23-38` | 合并用 `begin` + 服务自有后台 Future，页面只监听不持有任务；`run` 的自动 `finish(true)` 不适合部分完成，改用显式 finish(completed:false)/fail；GUI 与 headless 必须在 `await App.init()` 后、任何 `readEssentialData`/cover/foundation/根读写/UI 前共用调用 `PixivLibraryMergeGate.installAtStartup()`（加载 journal 状态、注册合并 checkpoint、安装 fail-closed 屏障；不自动 resume），不依赖懒配置；既有 M1/M2/M3 checkpoint 的 `registerMigrationCheckpoints()` 仍按其文档在 `readEssentialData` 后调用 |
| 本地阅读写入：按 `localCoverReferenceForItem(comic)` 生成 target；仅 `isLocal`（`local_work::`）时替换，否则返回 `item.id`（Pixiv 本地条目为复合 target）；下载条目封面身份 `downloadedCoverIdentity` / `CoverIdentity.fromSource('pixiv')` 不是 local | `read_history_helper.dart:155-173`；`cover_local_owners.dart:26-36, 221`（grep），`:352`；`cover_identity.dart:38-105`（grep） | 历史映射仅改写精确复合 target；不得扫裸 illustId/`local_work::` |
| 本地收藏：Pixiv 下载条目收藏 target 默认剥前缀成裸 illustId；仅 `localCoverReferenceForItem` 返回 `local_work::` 时覆盖 | `local_favorites.dart:494-526` | 本地收藏 DB 只读不动；不得把收藏 target 一并改写 |
| 在线 Pixiv 阅读数据 id = 裸 illustId；本地下载 id = `pixiv<id>` | `pixiv_reading_data.dart:30-42`；`pixiv_library_scan.dart:357,389` | 在线阅读历史/收藏裸 ID 绝不参与映射 |
| 封面 owner：根 scope 由数据库路径哈希（`coverOwnerDatabaseScope`）；下载提交时 `registerDownloadedCover` 返回 `Future<void>` 且内部吞异常仅 warning，`isLocalCoverSourceRegistered` 可回读；根迁移通过 `rebindVerifiedCoverRoot` 重绑并 retire 从 scope；cover sync 枚举 roots + trash | `cover_owner_bindings.dart:20-24`；`local_library_cover_owners.dart:6-49, 68-131, 211-231, 233-294`；`pixiv_library_locations.dart:548-549` | 合并不得调用 `_rebindDownloadRootCovers`/`relocatePaths`/retire 源 scope；现有 void `registerDownloadedCover` 不能回传失败，必须新增返回结果的内部登记入口 + 登记后读回核验；失败即项 failed、源不删、不切根，源封面 owner/回收站保持原样 |
| 启动时写屏障：`PixivLibrary.rootWriteBlocked` 默认 null，`_checkRootWritable` 在 null 时不拦住；locations 只在 `_read/relocate/resume` 调 `_configureWriteBarrier` 设置 M2 判断 | `pixiv_library.dart:129-137, 225-240`；`pixiv_library_locations.dart:80-82, 136-149, 180, 312` | 仅靠懒配置会 fail-open：必须在 `App.init` 后无条件安装合成屏障；`_checkRootWritable` 变为 provider 未安装即拒绝（生产 fail-closed），既有测试大多由 `test/flutter_test_config.dart::testExecutable` 集中安装显式测试 allow guard；**但显式把 provider 置 null 的旧测试（至少 `pixiv_library_maintenance_test.dart:23/30/373`、`pixiv_root_recovery_test.dart:70`）会覆盖根 guard，必须按 §13.2 H 改为显式 allow guard 的安装/恢复（不再 null，不泄漏 null）**；专项 `pixiv_library_merge_gate_test.dart` 保留清空/reset provider→exclusive/写被拒、finally 恢复用例；locations 的后续配置必须保留 merge 判断 |
| 文件 API：`File.rename` 在 POSIX 可覆盖已有普通文件；`Directory.rename` 在 POSIX 可替换已有空目录；`File.create(exclusive:true)` 可在不覆盖的前提下独占创建空文件（执行时先核实所用 SDK API） | Dart IO 语义（执行前用本机 SDK/小夹具再验证）；现有发布为 staging→final rename 的 M2 代码 `pixiv_library_locations.dart:451`，仅作反例 | 文件形态不能沿用 rename 发布：先独占创建 final，再写入 staging 字节，失败不删外部对象、不删源、不登记；目录形态保留预检+rename，诚实声明 POSIX 外部空目录竞态不在原子保证内；不新增依赖/原生原语 |
| 回收站 `LocalTrashStore.relocatePaths` 会重写 `local_trash.db` 全路径；只应在验证物理移动后调用 | `local_trash_store.dart:189-211`；M2 调用点 `pixiv_library_locations.dart:548` | 合并禁止改源/目标 trash；回收站存在引用源/目标根条目时预检阻塞，先由用户处理 |
| 设置入口与文案：`_applyPixivRoot` 先统一写守卫、再任务壳检查、下载任务检查、`initialize`+`remember`、M2 迁移、切 settings；入口有「转移到新目录」「把旧的 Pixiv 下载搬过来」；M2 对话框错误固定提示“迁移日志与两边资料都已保留…”；`_value` 初值 0.02 | `download_settings.dart:640-739, 741-859, 873-958, 969-1061, 1450-1490, 1492, 1524-1527, 1594-1603, 1619-1632, 1666-1668, 1675-1683` | 新入口与 M2/M1 分开；新页面不复用 M2 对话框；M2 固定提示在无 journal 的预检失败时误导，本计划 P1 做最小文案条件修正并加回归；新页面绝不显示假 2% |
| 写探针与权限：`probeWritableDirectory` 写/读/删 `.picakeep_write_probe_*`，失败且目录新建时尝试删空目录；`ensureWritableDownloadDestination` 仅 Android 且非应用私有路径执行探针，非 Android 直接 true 不写 | `internal_directory_browser.dart:651-694, 727-816` | 合并预检必须“只读”；写探针只能在持锁后受控执行并清理；探针文件不得被当成未知文件/作品，失败要记入 journal 与报告，不得污染目标库 |
| 压缩依赖：项目已声明 `archive: ^4.0.9`；没有新增依赖需求 | `pubspec.yaml:75`（版本见 `:25`） | 合并 ZIP 校验复用现有 `archive` 包/底层读取能力，不新增依赖 |
| 已有空间探测先例：`df -k` 解析 + `debugMigrationSpaceProbe` 注入；Android 以外/拿不到时未知 | `download_directory_migration.dart:1091-1180` | 合并做“所需字节精确估算 + 平台可用空间 best-effort 探测（未知则警告并允许，写入遇 ENOSPC 安全失败）”；不把未知当充足 |
| 现有测试：已有 `pixiv_root_recovery_test.dart`、`pixiv_root_move_progress_test.dart`、`pixiv_download_migration_test.dart`、`pixiv_library_test.dart`、`pixiv_root_move_progress_test.dart` 等 M1/M2/M3 测试；检索现有 test 未见 M2“目标非空拒绝”的专门断言 | 实测读取/检索 `test/pixiv_root_recovery_test.dart`、`test/pixiv_root_move_progress_test.dart`、`test/pixiv_download_migration_test.dart` 等测试名；调研报告同项 | 本计划必须补 M2 空目录入口回归（含目标非空拒绝）并扩新合并测试；不因无旧测而减弱约束 |

## 3. 诊断思路与关键结论

### 3.1 为什么不能复用 M2 / M1 的高层流程

- **M2「空目录整根搬迁」**的前提与合并不兼容：目标目录非空立即抛错（`pixiv_library_locations.dart:195-197`）；流程把整个源根当一个相同 `libraryId` 的副本，复制全快照、发布整根、等快照一致后**删整源根**（`:376-455, 474-556`），并写 `redirects[from]=to`、把源 trash/封面 owner 重绑到新根（`:519-556`）。合并必须：目标已有独立 `libraryId`/库结构，允许目标非空，按作品判定去重/冲突，部分项保留源根，源根退出而不是 redirect，不应删整源根或改源 trash/封面。因此高层必须完全分离。
- **M1「旧内容归位」**只处理旧根的 Pixiv 行，文件判等是文件长度/文件数/总字节（`pixiv_download_migration.dart:508-537`），目标同名不匹配时把目标隔离后**搬入源**（`:1087-1097`），并以整库复制/删除源行收口（`:396-409, 1157-1184`）。这与“不覆盖、冲突留源、内容逐条哈希、文件夹分组/历史映射”冲突。只能复用其纯判据 `isPixivDownloadedItem`/`isPixivDownloadId`、解析函数与 Windows rename 重试/清理原语。
- **M1/M2 的高层入口还会误碰用户语义**：M1 续跑/检测会再次发现源根残留（`pixiv_download_root.dart:87-99`）；若合并后不处理，源根即使不在 roots，也会被“把旧的 Pixiv 下载搬过来”重新搬入。方案见 §8.4 `residualRoots`。
- **M2 的路径校验不可照搬**：`:162-167` 拒绝 `App.dataPath` 内的根，而默认 Pixiv 根就在其中（`pixiv_download_root.dart:37-47`）。合并必须独立设计路径校验（§5.3），M2 原样不动；这是“相关不等于相同”的典型坑，需在计划中记录不顺手修 M2。

### 3.2 为什么采用独立 journal 与独立报告

1. `pixiv_operations` 是根内文件夹操作日志：维护只认 7 种既有 kind，未知 complete 行使整个根维护返回 `unrecognized-completion`（`pixiv_library_maintenance.dart:69-100, 166-177`），并把完整摘要裁剪到最近 100 条（`:19, 95-109`）。把合并包装成新 kind 会破坏既有维护/恢复语义，也无法长期保存合并报告。
2. `pixiv_root_move.json` 属于 M2：其写屏障、恢复入口、`_finishRelocation` 只懂 M2 阶段且最终会删整源（`pixiv_library_locations.dart:134-149, 339-557`），不能借用。
3. 合并是跨多个路径/多个数据库/多阶段且可部分成功的流程：需要自己的 `mergeId`、计划指纹、每项状态、阶段提交点、历史备份信息、cutover 信息；独立文件（`App.dataPath/pixiv_library_merge/`）使“先持久化计划/意图再复制发布”可实现，报告独立于任务壳、不随 100 条上限消失，重启后仍可查看。
4. 不新增 `pixiv_operations` 表结构/新 kind、不复用旧 journal 路径；在 `pixiv_library_locations.dart` 既有屏障函数中扩展读取 merge journal（仅扩展屏障判断，不改 M2 流程）。

### 3.3 安全“移动”的提交点设计（核心）

- **提交顺序**：持久化计划/意图 → 复制到目标根内 merge 专属 staging（写入并关闭）→ 独立读回 staging 校验完整 manifest（目录逐文件 sha256；zip 逐内部条目解压后 sha256 并校验整 zip 副本）→ 不覆盖发布（文件：确认不存在后 `create(exclusive:true)` 独占创建 final，再写入 staging 字节、flush、读回校验，绝不 rename 覆盖；目录：确认不存在后 rename，外部 POSIX 空目录竞态单列限制）→ 目标库 `download` 表事务 `INSERT`（非 `OR REPLACE`）并校验行已写入 → 为目标条目登记封面 owner（目标根 scope）并**读回确认登记成功** → 再执行源侧安全清理。
- **为什么这样定提交点**：
  - 目标 DB 行提交是“目标已成活”的权威提交点；在此之前崩溃，目标可能只有 staging/已发布但未登记的实体（由 journal 记录归属）；恢复按 journal 识别为“我们自己尚未登记完的迁移”，继续登记/发布，**绝不把它当用户重复而跳过、绝不误删**。发布前阶段故障（源读/staging 复制校验/目标 DB/封面/备份等）在解决空间/权限后可再次恢复按 journal 自动重试完成；**`publishClaimed` 后 final 写入/读回失败（含 ENOSPC/IO）为 `failed/publishIncomplete`**：不自动重写/删除/覆盖该 final、不登记成功、不切根、源保留、保留 staging 与现场，报告列出 final/staging 路径与人工处置步骤；只有恢复复核该 final 的 manifest 完整等于源期望（文件形态同时整文件 sha256）时才可认作已发布继续登记，否则恢复停止并拒绝自动成功，必须等用户/维护方处理掉该半成品（保留或人工移走）后再次显式恢复才可能完成（§8.2/§11.3/§11.8）。
  - 只有目标行已提交、目标实体校验与源 manifest 一致、**封面 owner 登记并读回成功**后，才允许动源（重命名到 merge 专属隔离名→删源 DB 行→删除隔离实体）。绝不先删源行或源文件再复制/登记。封面登记失败不回滚目标行、不删源、不切根，可仅重试封面登记；后续正常 cover sync 不是成功依据。
  - 源清理使用同文件夹内 rename（同卷原子）到 `.pixiv_merge_removed_<mergeId>/<workId>` 作为可恢复的“撤销原路径可见性”步骤；随后删除源 `download` 行与隔离实体。崩溃时恢复由 journal 定位并继续，不需要重新复制；不会出现半删作品冒充完整源项。
  - 成功后按项推进，后续项失败/中断不回滚已提交项；journal 记录已提交项，续跑幂等跳过。

### 3.4 被否决的方案（与原因）

| 否决方案 | 否决原因 |
|---|---|
| 直接改 M2 允许非空目标“合并” | 破坏 M2「目标必须空、成功后删源、切根」契约与测试；M2 整根快照/身份/redirect 模型不适配目标独立 identity；用户要求旧入口行为不变 |
| 复用 M1 `migratePixivDownloadEntries` 作为合并 | 判等仅长度/数量/总字节，会漏判同大小异内容；目标冲突先隔离再搬源=覆盖式；删源行依赖整库复制；无文件夹分组/历史重映射/完整报告 |
| 用 `pixiv_operations` 新 kind 存合并状态 | 未知 kind 使维护返回 `unrecognized-completion`，未完成行阻止压缩，100 条上限无法持久报告 |
| 复用/扩展 `pixiv_root_move.json` | M2 恢复/屏障只认 M2 阶段与字段，最终删整源；混合会互相误续跑 |
| 在 `settings[146]` 写 `redirects[source]=target`、源根仍 roots（“只切设置”） | 源根仍可能被 `pixivRelocationSourceRoots`/扫描/旧路径解析；用户语义要求源根退出扫描与 roots，不冒充保留源根；redirect 会隐藏源残留问题 |
| 先删源再复制/登记，或失败自动回滚已成功项 | 数据丢失风险；已迁移项回滚需重新复制且可能与新目标文件冲突；用户明确成功项真正移动、失败不回滚 |
| 把 zip 文件整体哈希当内容等价 | 同内容不同压缩参数/时间戳哈希不同会误判冲突；不同内容也可能哈希不同（尚可）但无法验证 zip-slip/加密/损坏/重名/超大解压，不能证明目标可读；必须展开逐条校验 |
| 同 ID 任意一个目标版本相同就去重/选版本 | 目标同 ID 有多版本或源不同形态时易误绑历史/丢版本；一律冲突留源，不自动选版本 |
| 目标重名文件自动改名导入 | 用户要求同名不同 ID 等冲突不覆盖、不自动选版本、留源；仅文件夹重名可后缀 |
| 重绑源封面 owner/调用 `LocalTrashStore.relocatePaths(from,to)` | 源根残留磁盘未搬；重绑会让残留封面/回收站错误映射，且用户要求源残留原样保留 |
| 自动化“相似内容去重”、跨普通下载根合并 | 用户明确排除；会擅自删除/改写非 Pixiv 或其他来源数据 |
| 自动迁移队列 target | 未完成任务必须先由用户处理；`pixivTarget` 需用户重新选择/重试，不静默改库 |
| 用 `getIndex` 过滤后的 zip 条目做内容哈希 | `getIndex` 会过滤隐藏条目、缓存条目 size=0（`archive_reading_service.dart:47-62`，`dart_zip_backend.dart:81-82`），不能代表完整内容；需要合并专用无过滤校验 |
| 复用 M4 `acquireDownloadMigration` 并 `committed:true` 释放 | 它会重写队列 `chapterRoot` 到新根（`online_download_manager.dart:930-940`），属于自动迁移队列目标，用户禁止；新建独立 merge fence |

### 3.5 源根退出后的 M1 回归风险（必须纳入设计）

合并后当前根为目标，但源根若位于 `pixivRelocationSourceRoots` 的候选（如源根是默认 `<App.dataPath>/download_pixiv`，目标为用户自定义路径），M1 的 `PixivLegacyMigrationCheckpoint.hasPending` 和设置页 `_detectLegacyEntries` 仍会数到源根残留（重复/冲突项），诱导用户“把旧的 Pixiv 下载搬过来”，源根重新进入当前库，违反“源根退出、不作为第二套库”。因此 cutover 必须在 `pixiv_library_locations.json` 增加 `residualRoots`（持久残留根名单）；**`pixiv_library_locations.dart` 只提供 locations 的读写/查询 helper，实际过滤在 `pixiv_download_root.dart:87-99` 的 `pixivRelocationSourceRoots()`**（读取 `isResidualRoot` 或等价 helper，按规范化绝对路径/真实路径比较剔除）。仅当用户之后显式把该路径重新登记为库根（`rememberPixivLibrary` 作 destination）才将它移出残留名单。此规则同样适用于 M1 检测 UI、M1 续跑、roots 清理（§8.4、§10）。

## 4. 执行范围、优先级与不执行内容

### 4.1 范围与优先级（P0 必须全部通过 G4；P1 随同计划一并完成但不阻塞核心链路；P2 明确延后并登记）

**P0（用户可见完整闭环；必须自动化和 G4 审查）**：

- P0-A 只读内核：新增合并模型、内容 manifest/等价、ZIP 安全校验、计划/预检分类（冲突矩阵）、只读报告 schema、独立 journal/报告存储、根切换方案与残留根过滤。冻结字段名/reason 码/指纹，任何后续阶段不得默默改。
- P0-B 写闸门：启动级 fail-closed 持久屏障（GUI 与 headless 两入口共用 `installAtStartup()`）、§10.4 全部既有写入口（含 `HistoryManager.init()` 等自动初始化/搬移入口）的拒绝/等待接入、在线队列**两阶段** fence（admission→相关 activeRun/未完成任务检查→在途 tail 正常收尾→同步临界升级 hold；hold 写拒绝门按路径/任务/条目相关性限定，`_saveQueueNow` 不整体拒；无 pauseAll/无主动队列写入/不改任务状态）、`HistoryWriteBarrier` 与 `HistoryTargetAliasRegistry`、扫描/封面屏障、持久 journal guards、集中测试 allow guard；写入口清单与测试一起合入，不接受“执行时再枚举”。
- P0-C 安全提交与恢复：按项复制→校验→独占发布/目录检查发布→目标事务登记→封面严格登记+读回→源隔离/删行/清理；幂等状态机、停止/恢复、放弃边界（仅 `targetWritesStarted==false`，probe/staging 创建前）、切根（提交时登记进程内旧→新 target alias 后才释放历史 writer）、主/副历史重映射（可复用备份、精确 target、主行规则）、`failed/publishIncomplete` 半成品人工处置与恢复复核（manifest 完整等于期望才认已发布，否则停止不自动重写/删除/覆盖）。
- P0-D 文件夹映射：目标新 identity、确定性清洗/240 字节预算/10000 上限、重名后缀、排序/默认夹不变、不建空夹；目标文件夹/行/identity 创建与恢复。
- P0-E 用户可见闭环：新入口页面（目标选择、只读预检、确认、进度、结果、边界提示）、后台任务与重进观察、显式停止、启动恢复提示、独立报告页与逐项 `retainedItems`、只读残留页/导出（Android 默认私有根也可用）、设置入口常驻；M2/M1 入口不受影响。
- 测试矩阵与验收命令（含基线对比、真实 type 来源夹具、写入口封闭测试（含 init/alias/旧页写）、崩溃/停止/后台/导出/目的地拒绝/ENOSPC 发布前后分型）；文档回写只在执行完成后。

**P1（应在同一实现周期收口；若受平台/真机影响可标部分完成但需回写）**：

- 条目边界「停止合并」的交互文案/细节打磨（停止/恢复/后台/放弃边界属 P0，见 §11.4、§11.8）。
- M2 对话框错误提示无 journal 时不再显示“日志与两边资料都已保留，可继续”的最小文案修复与测试（`download_settings.dart:1666-1668`）。
- 报告筛选/复制路径/长列表友好性；大库进度细节。
- `history.image_favorites` 只读审计记录与专项待办登记（不擅自改写，见 §9.5）。

**P2（明确延后，不在本计划验收）**：

- 自动“回退/恢复已成功迁移项到源根”工具、自动清理源根重复/冲突残留工具、用户确认的残留删除向导。
- 相似内容去重、跨普通下载根/其他来源合并、自动迁移队列 target、释放/解压 zip 重新打包、云同步。
- 新增原生平台通道以精确查询可用空间（复用现有 Dart/df 可行性，未知时告警并安全失败；不做新原生 API）。

### 4.2 新增文件（均为“新增”，符号名是执行时必须落地的设计；不改公开既有签名）

| 新文件（相对 `lib/` 或 `test/`） | 职责 / 关键符号 | 优先级 |
|---|---|---|
| `lib/foundation/pixiv_library_merge_models.dart` | 纯模型与常量：`kPixivLibraryMergeTaskKind`、`MergeItemState`（move/duplicate/conflict/failed/unprocessed）、`MergeReasonCode`、`MergePlan`/`MergeItemPlan`/`MergeFolderPlan`、`MergeReport`、`MergeTargetMap`、manifest 摘要对象（仅数据，无 IO）；`isPixivDownloadedItem` 复用 import，不重复实现判据 | P0 |
| `lib/foundation/pixiv_library_merge_content.dart` | `PixivForm`/`PixivEntityManifest`、`buildEntityManifest(path)`（目录/zip/单图），目录相对路径+字节数+sha256+空目录集合；zip 原始中央目录解析、逐条流式解压哈希、zip-slip/加密/损坏/重名/大小限制校验；纯比较 `manifestsEqual`；只读，不跟随链接、不写盘、不解压到磁盘；带明确可测试限额常量 | P0 |
| `lib/foundation/pixiv_library_merge_worker.dart` | isolate 边界：扫描/hash/copy/verify（`copyMergeEntity`、`verifyMergeEntity`）；复用 `copy_kernel.dart` 的文件复制内核与 `retryWindowsRename`；进度回调仅回传字节/路径；不访问 DB/不读源路径以外的状态 | P0 |
| `lib/foundation/pixiv_library_merge_store.dart` | `MergeJournalStore`：`App.dataPath/pixiv_library_merge/` 下读写 `journal.json`、manifest 文件、备份/报告、归档；原子写 `.part`+flush+rename；只读预检用 `sqlite3.open(mode: readOnly)` 校验根/子库/行（绝不调用 `PixivLibrary.openDownloads/initialize`）；目标登记/源清理专用 SQLite 事务原语（INSERT 不 REPLACE、同事务校验、保留源 root/folder 元数据） | P0 |
| `lib/foundation/pixiv_library_merge_gate.dart` | `PixivLibraryMergeGate` 单例/租约、`PixivLibraryMergeBarrier` 读写屏障（writer=merge 独占；reader=扫描/封面同步）、同步 `ensureWritersAllowed(path)`（拒绝）/异步 `waitUntilWritersAllowed(path)`（等待）、`isPixivLibraryMergeActive()`/`isPixivLibraryMergeBlocked(path)`、持久 journal `guards` 的启动安装 `installAtStartup()`（**GUI `_initializeApplication` 与 headless `_runHeadlessServer` 在 `await App.init()` 后、任何 `readEssentialData`/cover/foundation/根读写/UI 前都无条件调用**；加载 journal 状态 `startupPending/corrupt`、注册 `PixivLibraryMergeCheckpoint`、安装 fail-closed 屏障；损坏时保守阻断；不自动 resume、不读改 settings/roots）与损坏时 fail-closed；在线队列专用 fence 接口调用 `OnlineDownloadManager` 新增的原语；不改变 M4 lease | P0 |
| `lib/foundation/pixiv_library_merge_history_barrier.dart` | `HistoryWriteBarrier`（非重入排他 writer、已入队异步写等待；`runAsyncWrite` 先等待再解析 alias，旧 target 命中 alias→最终 newTarget；`remove/removeMany/clearHistory` 在活跃 merge/journal 时拒绝，完成后按 alias 解析）**与 `HistoryTargetAliasRegistry`**（进程内 oldTarget→newTarget 表：切根提交时登记本次 move/duplicate 映射，冲突/未处理不登记；合并完成后保留到本进程结束，重启后旧页面不存在不恢复；解析**沿 alias 链传递到最终 target**（A→B→C），带 visited 环检测与最大深度上限（如 16），禁止单跳解析；遇环/超深拒绝写入并报可读失败）；merge 内部 `runAsMergeOwner` 不经过公共 await 锁，不调用可能重入的公共写方法；详见 §10.5 | P0 |
| `lib/foundation/pixiv_library_merge_history.dart` | `applyPixivMergeHistory`：主/副库按 attempt 唯一命名的 `VACUUM INTO` 一致快照（写入 fileName/size/sha256/backupComplete；恢复时校验匹配复用，不重复同名备份）、按精确 target 分组、按实际语义合并、逐库事务、校验；**只等在屏障取得前已开始且自身不依赖合并完成的普通在飞 `HistoryManager.init()` 完成后取 writer（不等待冷启动 pending 的只读/惰性路径，§10.5 e），并使用自持专用连接/稳定句柄（`getManagedDataRoots` 路径）读写，不依赖可被 `init()` 重开/释放的 `HistoryManager` 旧句柄，resume 重新打开专用连接**；不改 `local_favorites`、`local_trash`、`image_favorites`；带只读 `image_favorites` 审计计数；journal/report 镜像 `aliasMappings` 只供追踪/测试 | P0 |
| `lib/foundation/pixiv_library_merge.dart` | 高层编排：`preflightPixivLibraryMerge(...)`（只读计划）、`startPixivLibraryMerge(...)`（由任务壳持有后台 future，不由页面持有）、`resumePixivLibraryMerge()`、`requestPixivLibraryMergeStop()`、`abandonPixivLibraryMergeBeforeTargetWrite()`（仅 `targetWritesStarted==false`，即创建任何 probe/staging/目标持久写入之前）、`hasPendingPixivLibraryMerge`、`readPixivLibraryMergeReports()`/`readPixivLibraryMergeReport(mergeId)`；文件夹映射创建、cutover（locations/residualRoots/settings 注入；settings 写并复核、journal `cutoverDone` 后先注册 `HistoryTargetAliasRegistry` 再释放 `HistoryWriteBarrier`）、状态机、异常/恢复、`publishIncomplete` 停止与人工处置报告、report/retainedItems 写盘；不自动开始/resume | P0 |
| `lib/foundation/pixiv_library_merge_space.dart` | `MergeSpaceEstimate`、`estimatePixivMergeSpace(estimatedRequired, targetRoot, {probe})`：所需字节仅计 move 项源实字节（`estimatedRequired = moveBytes + max(64 MiB, ceil(moveBytes*5%))`，只基于 `moveBytes` 计算一次，单位 bytes）；Android/Linux 走 `df -k` 可用空间 best-effort 解析（KiB→bytes；未知=-1），桌面/未知时告警不阻止（安全失败依赖写入期 ENOSPC 处理）；测试注入 probe | P0 |
| `lib/pages/settings/pixiv_library_merge_page.dart` | 合并页面与状态（选目标、预检摘要、确认、进度、显式停止、失败/部分完成、完成摘要、报告/残留入口、后台与重进观察）；返回只收页面并唯一确认「返回后台继续」，不触发停止；`MigrationTaskController` 只监听、不持有任务；注入 `MergeRunner`/`preflight` 便于 widget 测试；不复制 M2 弹窗结构 | P0 |
| `lib/pages/settings/pixiv_library_merge_report_page.dart` | 持久报告列表与详情页（状态/保留项筛选、源/目标路径、原因、统计、复制路径、空态、安全退出/人工处置说明）；「查看源根保留项」入口；从 settings 入口/完成摘要进入，不依赖 SnackBar | P0 |
| `lib/foundation/pixiv_library_merge_residue.dart` | `PixivLibraryMergeResidueService`：从持久报告读取 `retainedItems`，校验路径在报告登记源/目标根内、lstat/可读/大小/存在性；只读列目录/文件清单（不跟随链接）；选中/全部保留项的复制导出：用户所选导出目录先 canonicalize（必须已存在/可访问，失败即失败），等于/位于 `sourceRoot` 或 `targetRoot` 内（含子目录/嵌套/经符号链接进入）一律拒绝且**不创建任何导出目录/文件/manifest**，提示另选；仅两根之外可访问目录允许；目标可写校验在创建会话目录前完成；创建唯一新会话目录、逐项复制、独占创建文件、失败保留源并返回逐项结果；绝不删除/移动源、不改源/目标根、不覆盖目标、不新增依赖或平台 API | P0 |
| `lib/pages/settings/pixiv_library_merge_residue_page.dart` | 应用内残留页：按 side/reason/folder 列保留项（路径/原因/存在/大小），只读查看目录/文件清单、复制路径；选导出目录时拒绝等于/位于源根或目标根内（含子目录、符号链接）并提示另选、不建任何目录/文件；导出选中项或全部保留项，显示每个成功/失败及目标路径；Android 私有默认根同样可列/导出；不注册为第二库 | P0 |

测试新增（预计 8 个文件，名称见 §13.2；全部新用例并入这 8 个文件，不省略覆盖）：`test/pixiv_library_merge_content_test.dart`、`test/pixiv_library_merge_preflight_test.dart`、`test/pixiv_library_merge_gate_test.dart`、`test/pixiv_library_merge_execute_test.dart`、`test/pixiv_library_merge_recovery_test.dart`、`test/pixiv_library_merge_history_test.dart`、`test/pixiv_library_merge_ui_test.dart`、`test/pixiv_library_merge_regression_test.dart`。另修改既有测试支持文件 `test/flutter_test_config.dart`（在 `testExecutable` 中集中安装显式测试 allow guard；见 §4.3/§13.2 H）。

### 4.3 修改既有文件（最小、职责明确；不改旧入口行为语义）

| 文件 | 修改点（必须限定） | 优先级 |
|---|---|---|
| `lib/foundation/pixiv_library_locations.dart` | ① `_configureWriteBarrier` 的 M2 判断与 merge 持久判断**组合**，不得覆盖启动安装的 merge 判断；locations 仅提供 `isResidualPixivRoot`/读取写入 helper，不负责 `pixivRelocationSourceRoots` 过滤；② 新增 `applyPixivMergeRootCutover(...)`/`redirectsSnapshot()` 等 locations 原子写/读函数（写 `roots/redirects/residualRoots`，不写 `from→to` redirect；不静默删除指向目标的别名）；③ `rememberPixivLibrary` 在 merge active/journal 时拒绝，只有用户显式登记 destination 才移除同名 residual；④ `relocatePixivLibrary`/`resumePixivRootMove` 入口在任何写前检查 merge 并拒绝；**不改 M2 流程、空目录/删源/redirects 语义、阶段/文案函数** | P0 |
| `lib/foundation/pixiv_library.dart` | ① `_checkRootWritable`：`rootWriteBlocked` 未安装即抛错（生产 fail-closed，不能把 null 当允许）；② `exclusive` 的 `allowRootMigration` 只绕过 M2 屏障，**不能绕过 merge 屏障**；merge 内部改用不可伪造的 merge-owner 能力/内部路径，M2/维护传 `allowRootMigration:true` 仍会被 merge 拒；③ 保留现有 transfer/createFolder/rename/removeFolder 等流程；不写新 `pixiv_operations` kind；新增仅 merge 需要的只读 helper | P0 |
| `lib/foundation/online_download_manager.dart` | ① 新 `acquirePixivLibraryMergeFence()` 按**两阶段栅栏**（§10.1）：**入口同步设 admission 标志**只阻断相关新入队/新控制/相关调度（不阻断既有已准入写者的写盘/保存队列，不阻断无关普通任务）；同步检查当前相关 `_activeRun`/在飞快照：已有相关 activeRun 或相关未完成任务（含 paused/error/cancelled）→立即中止，不改任务状态/不 pause/不等待其完成、fence 自身无副作用；仅当只有已在途队列加载/队列尾写/普通保存 → 等待这些 tail 正常收尾（期间允许正常写盘/保存，不启用 hold-state 写拒绝）；tail 收尾后在**一个同步临界段（不得 await）**重检相关未完成任务/activeRun/enqueue/save 在飞：无则原子升级 hold（此时才启用按 §10.4 的路径/任务/条目相关性限定的拒绝门：**`_saveQueueNow` 按相关任务队列条目差异守卫、不整体拒**；写记录/`_openDownloadDb` 写路径/封面/扫描仅根/路径/相关任务命中拒绝；才创建 journal/lease），发现相关任务则回滚 admission 中止、不改任务/队列；**不调用 pauseAll、不改任务状态、不写队列、不 saveQueue**；释放仅清自有状态、不改 task/target；② 新任务/控制/调度按目标根/libraryId/folder、根内临时输出、共用根/影响源目标判定相关性（**不能仅因共享全局 `download_queue.json` 判相关**），相关者拒绝，不相干普通下载可继续；③ `_saveQueueNow`（仅相关任务条目/相关状态变化时拒；无关队列保存放行）、`_upsertDownloadRecord`（`:5194-5253`）/`_openDownloadDb` 写路径/`fixDirectoryNames`（按根/路径/任务相关性拒，根外无关放行）、`acquireDownloadMigration`、所有 §10.4 列出的入口接 gate；读打开允许；④ 不改 M4 `committed` 重写逻辑、不改任何 task 的 `pixivTarget`/`chapterRoot` | P0 |
| `lib/foundation/local_library_scan.dart` | `_refreshInternal`/`rescan`/`_buildSources`/`_scanDownloadSource` 等：active writer 时通过 `PixivLibraryMergeBarrier.runShared` 让位；journal 存在（含 stopped/失败）时不发布源/目标的部分结果，跳过被合并 roots，其他来源继续；切根且 journal 删除后只扫目标一个库；不改其他来源扫描；本地扫描本身不写用户库 | P0 |
| `lib/foundation/local_library_cover_owners.dart` | ① 新增 `registerDownloadedCoverForMerge(...)` 返回 `LocalCoverRegistrationResult`（成功/失败原因），先执行登记再用 `isLocalCoverSourceRegistered` 等现有读取核验；保留旧 void `registerDownloadedCover` 兼容其他调用；② 公共 `synchronizeCoverOwners`/`synchronizeTrashCoverOwners`/`registerDownloadedCover`/`rebindVerifiedCoverRoot`/`preserveDownloadRootCovers`/`_rebindDownloadRootCovers`/`_retireConfiguredCoverRoots` 对源/目标 scope 拒绝或跳过（不删、不 retire、不改 owner），不相干 scope 照常；③ merge 用内部 merge-owner 路径登记目标，不得触发源 scope 变更；切根删 journal 后才恢复同步；不调用 `relocateLocalCoverIdentities` | P0 |
| `lib/foundation/history.dart` | ① **封闭写入口全量纳入**：`addHistory`、`saveReadHistory`、`ensureForLocalRead`（静态 `History.ensureForLocalRead` 经 `migrateLegacyTarget`/`addHistory`）、`migrateLegacyTarget`、`readDataFromJson`、`remove`、`removeMany`、`clearHistory`，以及 `HistoryManager.init()`（重开主/副库后 `dispose` 旧句柄）、`_configureDatabase`（建表/ALTER）、`_reconcileManagedHistoryStorage`（搬移/删除行）、`dispose()`；② 普通异步写入口一律先 `await HistoryWriteBarrier.runAsyncWrite` 取得许可后按 `HistoryTargetAliasRegistry` 解析到最终 target：命中 alias→写最终 newTarget（传递解析；不得 INSERT/UPDATE 旧 target 孤儿），未命中且属被合并源旧复合 target（冲突/未处理）→拒绝/不写旧 target，非映射 target 原行为；旧 target `saveReadHistory` 延迟重放按 §9.2 与当前 newTarget 合并（`readEpisode=存储∪本次`、`ep/page/maxPage/time` 用较新写入、title/cover/type 保留/按主行规则）；`addHistory`/`ensureForLocalRead` 带旧 target 解析 alias，newTarget 已存在不覆盖/不丢进度（按合并规则补齐，旧页新进度走 save），不存在以 newTarget 插入；旧同步 `migrateLegacyTarget` 保留签名但 merge/journal 活跃时拒绝，公共写入用 async guarded 包装；③ `remove`/`removeMany`/`clearHistory` 在 merge/journal 存在时抛 `HistoryWriteBlocked` 不删任何行；合并完成后有 alias 的删除/导入/批量写也先解析到 newTarget，避免删/写旧孤儿；④ `init` 必须用**显式状态**区分两条路径：**冷启动 pending（merge journal pending/未完成，且本管理器尚无已初始化连接、普通 init 未开始）** → 走**无等待只读/惰性建立路径**：不等待 barrier/合并结束，不写库、不建表/ALTER、不跑 `_reconcileManagedHistoryStorage`，只打开/懒建稳定只读句柄供 `find/getAll` 读取并快速返回（不创建不存在的库文件）；**已有普通 init 在飞或已初始化状态且 merge writer 持锁** → 等待/复用该状态，不重开/不释放活动主副库句柄、不建表/ALTER/搬移删行（绝不并发 dispose；绝不以合并完成为前提阻塞）；冷启动只读态在 barrier idle 后由后续 `init()` 或 merge-owner 退出时升级为可写，仅作读取；merge 历史阶段只等在屏障取得前已开始且自身不依赖合并完成的普通在飞 init 后取 writer，用自持专用连接读写（§10.5）；`cover_startup.dart:62`、`app_settings.dart:245`、`managed_data_root_resolver.dart:270` 调用点无需改；⑤ 不改 `find` 查询、schema、其他历史行为；不把 type 当筛选条件；batch remap 使用内部原语见 §9；测试可经 `HistoryManager()` 工厂/`databases` 或 `withDatabasesForTesting` | P0 |
| `lib/foundation/migration_checkpoints.dart` | `PixivLibraryMergeCheckpoint`（`hasPending` 只读 journal 文件/可解析状态；`resume` 仅由用户显式触发并调用 `resumePixivLibraryMerge`；不自动恢复）由 `PixivLibraryMergeGate.installAtStartup()` 在启动早期无条件注册（GUI/headless 两入口、`readEssentialData` 之前）；`registerMigrationCheckpoints()` 仍可按既有约束在 `readEssentialData` 后调用并幂等注册同样实现（`registerCheckpoint` 按 kind 覆盖），不改已有三个 checkpoint 行为 | P0 |
| `lib/pages/settings/download_settings.dart` | ① Pixiv 下载目录设置区新增独立入口 tile「合并到已有 Pixiv 库…」与「Pixiv 库合并报告」/「继续未完成的合并」入口，打开新页面；② `_applyPixivRoot` 等设置写入入口在任何写探针/写入前检查 merge gate 并拒绝；③ M2 对话框错误态按 `hasPendingPixivRootMove` 条件化（P1 文案）；④ 回页面后刷新当前根显示/本地库 | P0（M2 文案 P1） |
| `lib/foundation/pixiv_download_root.dart` | **实际过滤点**：`pixivRelocationSourceRoots()` 读取 locations 的 `isResidualPixivRoot`（或等价 helper）按规范化/真实路径过滤 residualRoots，M1 检测/续跑/设置页因共用而不再数源残留；不改默认值/生效值逻辑 | P0 |
| `lib/main.dart` | **两个生产入口共用启动安装**：`_initializeApplication()`（GUI，`main.dart:168-204`）与 `_runHeadlessServer()`（`--server`/headless，`main.dart:73-90`）在各自的 `await App.init(...)` 之后、任何 `appdata.readEssentialData()`/`initializeCoverLifecycle`/`_initializeOnlineFoundation`/`checkDownloadPathOnStartup`/根读写/UI 之前**无条件**调用同一个 `PixivLibraryMergeGate.installAtStartup()`（可命名为等价共用 helper；含加载 merge journal 状态、注册 `PixivLibraryMergeCheckpoint`、安装持久 fail-closed 写屏障/恢复提示数据、损坏时 fail-closed）；不自动 resume；保持现有 M4 barrier 设置；不把 fail-closed 依赖懒 `_configureWriteBarrier` | P0 |
| `test/flutter_test_config.dart` | 在 `testExecutable` 中集中安装**显式测试 allow guard**（等价 `PixivLibraryMergeGate.installTestAllowGuard()`/测试 provider：`rootWriteBlocked = (_) => false` 允许既有根写，绝不安装到生产）；集中 guard 可覆盖绝大多数既有测试（如直接 `PixivLibrary.initialize()` 的 `local_library_cover_resize_test.dart:78-80`、`download_background_queue_test.dart:41-49`、`download_enqueue_receipt_test.dart:139-140`、`pixiv_folders_page_test.dart:60-63`），但**不能覆盖显式把 provider 置 null 的旧测试**（`pixiv_library_maintenance_test.dart`、`pixiv_root_recovery_test.dart`，详见下一行与 §13.2 H）；专项 `pixiv_library_merge_gate_test.dart` 保留清空/reset provider→exclusive/写被拒、finally 恢复的用例；保留 `debugUiCoalesceMsOverride=0`；与 `HistoryManager.init()`/merge barrier 测试不冲突 | P0 |
| `test/pixiv_library_maintenance_test.dart`、`test/pixiv_root_recovery_test.dart` | **小幅回归修改（仅 guard 用法，不改业务断言）**：不再用 `PixivLibrary.rootWriteBlocked = null` 表示“放行”；改为安装/恢复显式 allow guard。维护测试 setUp :23、tearDown :30、用例 :373 的 `= null` 改为 `PixivLibraryMergeGate.installTestAllowGuard()` 等显式 allow guard 安装/恢复；:371 的临时 `= (_) => true` 保留并用 try/finally 恢复 allow（不是 null）；断言临时阻断仍返回 `deferredReason='root-migration'`、tearDown 后 provider 为 allow 非 null（不泄漏）。root_recovery 的 tearDownAll :70 `= null` 改为恢复/重装集中 guard（或显式 allow guard），不改 M1/M2 业务断言。执行前在 `test/` 全量 grep `rootWriteBlocked\s*=\s*null`，对所有同类旧测试同样处理（至少这两份）；两份测试与 config 由 §4.4 C 独占修改并纳入回归验收 | P0 |
| `lib/pages/onboarding/onboarding_page.dart` | `startupHome()` 在通过应用锁与引导后的 `MainPage` 外包一层 `PixivLibraryMergeRecoveryHost`（可同文件新增 widget/或由合并页导出）：有可解析未完成 journal 时显示醒目恢复提示（查看报告/继续合并/稍后处理）与入口；journal 损坏时只提示诊断/保留目录，不删；不得抢在 Auth/Onboarding 前，不自动恢复 | P0 |
| `lib/foundation/download.dart` | ① `_DownloadDb._addToDb`、`upsertDbRecordOnly`、`_deleteFromDb` 三个 SQL 写核（原 :999/:572/:1074）先经 gate；② `DownloadManager.delete`/`deletePermanentlyByIds`/`deleteEpisode`/`deleteDbRecordOnly`/`upsertDbRecordOnly` 等公共入口在任何文件/DB 副作用前拒绝源/目标根相关写；③ `_persistDownloadRootSetting` 写设置前拒绝 merge 活跃；不改旧下载语义 | P0 |
| `lib/foundation/trash_delete.dart` | `TrashManager.deleteItem`、`forceDeletePermanently`、`permanentlyDeleteTrashItem`、`updateSourceDbRowMetadata` 及 `_removeSourceDbRecord`/`_mutateSourceDbFile` 写前检查：记录/来源/目标落在源或目标根（或 merge journal）→ 拒绝并提示，不删源/目标行与文件；不相干本地库项照常；不调 trash relocate | P0 |
| `lib/foundation/trash_restore.dart` | `restoreLocalItem`、`_restoreStoredLocalItem`、`_restoreSourceDbRecord` 在恢复写文件/DB 前按 `sourceDbPath`/原路径/恢复目录检查；命中源/目标根拒绝并保留回收站记录；其他恢复照常 | P0 |
| `lib/foundation/download_export/download_export_core.dart` | `DownloadExportService.exportAndDeliver`（含 `_exportManifest`/`_exportZip` 前）先检查 `DownloadExportRequest.source` 的文件/根路径与交付目标：读取源/目标根内资料或向其中交付时拒绝，不开始导出；不相关导出不受影响；导出内部临时文件仅在允许的位置写 | P0 |
| `lib/foundation/local_library_static.dart` | `_rescanManagedDownloadSource` 的 `insert or replace into download` 及旧根补录写前检查；merge active/journal 命中该根→跳过/拒绝，不写库；不让后台补录在冻结期复活源根 | P0 |
| `lib/foundation/local_library_manager_settings.dart` | `setConfiguredLocalComicPaths`/`addConfiguredLocalComicPath`/`removeConfiguredLocalComicPath`/`setCollectionShellEnabledForLocalComicPath`/`invalidateNoCoverSentinels` 写设置/缓存前：路径涉及源/目标根或移除会 retire 其 scope → 拒绝；不相关配置可写；不调用源 scope retire | P0 |
| `lib/foundation/local_library.dart` | 源/目标相关缓存/封面派生入口 `_LocalLibrarySourceCache.save`、`_writeDatabaseSnapshot`、`_persistManagedDownloadCoverPath`、`_stageCover` 等写入前检查；冻结期不写/不发布其缓存，读取可继续；切根后重新扫描；不将缓存当权威库、不改用户源/目标文件 | P0 |
| `lib/foundation/cover_cache.dart` | 仅对解析到 merge 源/目标 owner scope 的 `prepareLocalDerivative`、`prepareLocalDerivativePublisher`、`preserveBeforeDelete`、`_deleteEntity` 等写缓存/保护动作加 scope 门；冻结期跳过写/删，不退休/不改 owner，其他 scope 照常；merge 自有登记/校验经内部 token；不改封面缓存格式 | P0 |
| `lib/foundation/image_pipeline/derived_image_store.dart` | `DerivedImageStore.put`、`clear`、`scheduleMaintenance` 在路径/索引归属源/目标根或全局清理会碰其派生图时跳过，不删权威源/目标资料；其他路径照常；切根后再可重建 | P0 |
| `lib/foundation/venera_import_staging.dart` | `VeneraImportStaging.build`（会写根 `download.db`/marks）先检查根；命中 merge 源/目标根拒绝；不写 `insert or replace`/标记表 | P0 |
| `lib/foundation/venera_match_writer.dart` | `VeneraMatchWriter.writeDownload`（内部 `_writeDownloadOnce` 的 `UPDATE download`）写前检查 root；命中源/目标根拒绝/返回 failure，不更新 json；其他根照常 | P0 |
| `lib/foundation/venera_move.dart` | `VeneraMoveEngine.moveById`/`moveEntry`/`moveAll`（移动文件并改 download/marks 表）在预扫描/移动前按源/目标/根拒绝命中；不移动、不删行；其他根照常 | P0 |
| `lib/server/server_app_util.dart` | `_deleteManagedDownloadDbRow`（直接 `DELETE FROM download`）及调用它的本地服务入口在打开 DB 前检查 root；命中源/目标根拒绝；本地服务其他管理动作遵循同一 gate | P0 |
| `lib/foundation/pixiv_download_migration.dart` | `migratePixivDownloadEntries` 入口与 `PixivLegacyMigrationCheckpoint.resume`（经它）在任何写前检查 merge active/journal 并拒绝；不改 M1 判等/搬入/删源逻辑 | P0 |
| `lib/pages/history_page.dart`、`lib/base.dart` | 历史清空/批量删除 UI 调用（`HistoryManager().clearHistory()`、`HistoryManager().removeMany(toRemove)` 等实例调用；实际签名是实例方法，`HistoryManager` 无常量/静态同名入口）与 `appdata.history.clearHistory()`（既有实例字段）等基础导入路径捕获 `HistoryWriteBlocked` 并给用户提示（说明合并进行中，删除被拒绝）；不静默吞、不绕过 barrier；正常状态原行为不变 | P0 |
| `lib/AGENTS.md` 之类文档（执行完成后，不是现在） | 文档回写见 §14.3；本计划文件本身只在回写区追加 | 执行时 |

禁止改动（执行不得越界）：M2 `relocatePixivLibrary`/`_finishRelocation` 的核心分支与 `pixiv_root_move.json` 格式语义；M1 `migratePixivDownloadEntries` 的搬入/判等/删源逻辑（如需加 merge active 预检拒绝，仅入口最小检查）；`pixiv_operations` 既有 schema/kind/维护压缩；`local_favorites.dart`、`local_trash_store.dart` 的现有语义（只读与预检，不重写）；`pubspec.yaml`/`pubspec.lock` 依赖；构建/CI/发布配置；已执行计划与调研报告；用户真实数据/数据库（除非用户明确授权真机/真实迁移）。

### 4.4 文件所有权矩阵（并行约束）

| 文件/模块 | 唯一写者（阶段/代理） | 只读依赖/读取者 | 依赖顺序 |
|---|---|---|---|
| models + content + worker（3 个新文件） | 执行子代理 A（数据/内容） | merge 高层/测试只读 | P0-A 开始；先冻结模型、reason 码与 manifest 格式 |
| store + journal/report 存储（`pixiv_library_merge_store.dart`） | 执行子代理 B（存储/恢复） | A 的模型只读 | P0-A 读模型冻结后；先落只读预检/报告 schema；P0-C 接写事务 |
| gate + history barrier + 启动/根屏障（新 `pixiv_library_merge_gate.dart`（含共用 `installAtStartup()`）、`pixiv_library_merge_history_barrier.dart`；`pixiv_library_locations.dart`、`pixiv_library.dart`、`pixiv_download_root.dart`、`main.dart`（GUI+headless 两入口）、`migration_checkpoints.dart`、`pixiv_download_migration.dart`、`test/flutter_test_config.dart`（集中测试 allow guard）、`test/pixiv_library_maintenance_test.dart`、`test/pixiv_root_recovery_test.dart`（仅 guard 回归小改）） | 执行子代理 C（并发/启动/根，barrier 契约与 E 联审） | B 的 journal store 只读；A 的 kind/model 只读 | P0-B 第一步冻结 gate API；启动安装、fail-closed、locations 组合、历史 barrier 接口先合入；`flutter_test_config.dart` 及上述两份旧测试 guard 改动由 C 独占修改 |
| 既有写入口批量适配（`online_download_manager.dart` 队列 fence/任务控制；`download.dart`、`trash_delete.dart`、`trash_restore.dart`、`download_export_core.dart`、`local_library_static.dart`、`local_library_manager_settings.dart`、`local_library.dart`、`local_library_scan.dart`、`local_library_cover_owners.dart`、`cover_cache.dart`、`image_pipeline/derived_image_store.dart`、`venera_import_staging.dart`、`venera_match_writer.dart`、`venera_move.dart`、`server_app_util.dart`） | 执行子代理 G（写入口适配，按文件独占；C 只审 queue/根守卫契约） | C 的 gate API/空实现冻结后只读；A/B 只读 | P0-B；与 C 的启动/根文件不同文件可并行；每个文件 tester 随同 |
| merge 高层编排 + 文件夹/cutover/状态机/停止与放弃（`pixiv_library_merge.dart` + 文件夹映射 helper） | 执行子代理 D | A/B/C/G 已冻结契约只读 | P0-C，依赖 A、B、C、G 的写入契约与门禁完成；不得边写边改共享契约 |
| history remap（新 `pixiv_library_merge_history.dart` + `history.dart`（含 `init`/`_configureDatabase`/`_reconcileManagedHistoryStorage` 屏障/复用改造、全部写入口别名解析、专用连接约定）、`history_page.dart`、`base.dart`） | 执行子代理 E | D 的 mapping 模型/ C 的 barrier 契约（`HistoryTargetAliasRegistry` 接口）只读 | P0-C 与 D 可并行（文件不重叠），但 barrier 与 alias registry 契约必须先于/同时于 remap 合入；D 只调用已冻结入口；`history.dart` 修改范围含 init 等 §10.4 新增行 |
| UI、设置、启动提示与残留导出（`pixiv_library_merge_page.dart`、`pixiv_library_merge_report_page.dart`、`pixiv_library_merge_residue.dart`、`pixiv_library_merge_residue_page.dart`、`download_settings.dart`、`onboarding_page.dart`） | 执行子代理 F | 全部公共契约只读 | P0-E；P0-D 后半可并行；启动提示需 C 的 checkpoint 安装契约 |
| 各测试文件（含既有测试支持 `test/flutter_test_config.dart` 与两份旧测试 guard 回归 `test/pixiv_library_maintenance_test.dart`、`test/pixiv_root_recovery_test.dart`：C 独占集中 allow guard/小改，其它人不改） | 对应实现写者或独立测试写者（不同人持有不同文件；不得同文件并行写） | 实现只读 | 每个里程碑随实现提交单文件测试；最终 P0-E 后串行跑集成/回归/recovery 矩阵 |

- **同一文件同一时间只允许一个写者**；若并行，先串行冻结 `models` 与 journal schema/API，再分派。测试仅可使用隔离临时目录与假数据，不写真实 `App.dataPath` 用户数据；测试全局单例清理（参考现有 `setUp/tearDown`）。
- 任何跨文件契约变更先回写本计划/回写区并重跑受影响测试；禁止在实现阶段顺手改 M1/M2/压缩核心。

### 4.5 明确不执行的内容

不执行真实用户库合并、不操作真实设备/数据库、不提交/发布/构建 release、不新增依赖、不做自动回滚已成功项、不自动清理源残留、不合并普通下载根/其他来源、不做相似内容去重、不迁移队列 target、不改 public API 的既有签名/默认值/构建配置（仅允许列出的新增符号和必要入口守卫）、不改调研报告/既有计划/架构/待办（除非执行阶段收尾的文档回写，当前写计划任务禁止）。

## 5. 入口、预检与路径安全

### 5.1 新入口与旧入口的区分

- **旧 M2**：`download_settings.dart:640-739`（`_applyPixivRoot(configured, migrate)`）+ `PixivRootMoveDialog`：用户选择新目录，可勾选「转移到新目录」→ `relocatePixivLibrary`，目标必须空（`:195-197`），成功后删源并移 roots/redirects/trash/封面；不改任何文字/行为（仅 P1 修正错误提示条件）。旧 M1：「把旧的 Pixiv 下载搬过来」`_migrateLegacyEntries`（`:969-1061`）走 `migratePixivDownloadEntries`，保持原样；其“把旧根 Pixiv 内容搬到当前根”可能与合并目标 path 重叠时由新合并预检视为候选根/目标状态处理（见 §5.4/§8.4）。
- **新入口**：在 `download_settings.dart` 的 Pixiv 下载目录设置项下、M1/M2 tile 旁新增 `ListTile`：
  - `title: '合并到已有 Pixiv 库…'`，subtitle 显示源根 `effectivePixivDownloadRoot()` 并提示“把可安全导入的作品移入另一个已有 Pixiv 库；重复与冲突留在源位置”；`onTap` push 新页面 `PixivLibraryMergePage`（不用 M2 的 `showDialog` 助手作为主流程）。
  - 当 `hasPendingPixivLibraryMerge` 为真：显示「继续未完成的 Pixiv 库合并」入口（打开同一页的恢复态，展示 journal/report 进度）；显示「查看 Pixiv 库合并报告」入口（打开报告页，始终可见，即使没有报告显示空态）；这两个入口独立于 M2 续跑入口（M2 仅看 `hasPendingPixivRootMove`，`download_settings.dart:844-857`）。
  - 不让新入口出现在普通下载目录/文件夹页以免与「转移到新目录」混淆；在 Pixiv 专属目录设置内并列命名清晰区分“转移到新目录（空目录整根搬迁）”与“合并到已有库（重复/冲突留源）”。
- 选择目标：页面显示只读源根；目标通过现有目录选择/内置浏览器模式选取（复用 `download_settings.dart:755-772` 的 `browseDownloadDirectory` / `openInternalDirectoryBrowser` 调用方式——Android 内置浏览器，桌面回退系统选择器；不新增平台通道），并在页面列出 `pixivLibraryRoots(effectivePixivDownloadRoot())` 中除源外已登记且合法的 Pixiv 库作为快捷项。目标可不在 roots（允许选择一个磁盘上的合法已有库；但需通过 §5.2 合法性校验）。
- **Android 与 Windows 差异如实**：仅使用现有路径字符串读写/Dart IO 与既有权限门禁；预检只做只读目录/DB/权限状态核对，**不调用写探针**；真实写权限在 journal+gate 建立后由自有探针确认，失败报告并保留源（§5.6）。不支持 SAF/URI 的目录路径返回“不可用”并在预检失败，不声称能处理平台未开放路径；Windows 按大小写不敏感路径比较、保留名/非法名校验；重命名仅用于合法目录发布，文件发布用独占创建，不新增原生 API。

### 5.2 源/目标合法性（只读校验）

- 源 = `resolvePixivLibraryRoot(effectivePixivDownloadRoot())` 的规范绝对路径；必须 `PixivLibrary(source).registered`（`download.db` 存在且 `pixiv_folders` 表存在，`pixiv_library.dart:176-178`），且只读校验：
  1. 根 `download.db` 可用 `sqlite3.open(readOnly)` 打开，存在 `download/pixiv_library/pixiv_folders`（以及 `pixiv_operations` 表如存在可读）；
  2. `pixiv_library` 恰好 1 行且 `id` 非空；
  3. `pixiv_folders` 有且仅有 1 条 active root 行 `id='root', path='.', state='active'`；活动非 root 行路径通过 `PixivLibrary.validateSegment`（`pixiv_library.dart:180-200`）且不重复；
  4. 每个活动非 root folder：目录存在、`download.db` 存在且可读、`pixiv_folder_identity` 恰好一行且 `library_id == 根 libraryId`、`folder_id == 行 id`（与 `folder(id)`/`createFolder` 口径一致，`pixiv_library.dart:315-339, 364-367`）。任一项不满足：源库视为无效/损坏，**拒绝整个合并**（不得修改/修复）。
  5. `PixivLibrary.pending()` 必须为空（`pixiv_library.dart:534-546`）；`trashedFolders()` 为空且不存在 `.pixiv_folder_trash` 残留条目（见 §5.4）。
- 目标必须是**已有的合法 Pixiv 库根**，不能是空普通目录（空目录/未初始化目录用 M2）：可以包含 0 条作品，但根 `download.db` 必须已存在且通过上述 1–4 校验（`registered`）；可非空、可比源多作品。若目标不存在/普通空目录/没有 `pixiv_folders` 表或没有 `download` 表 → 拒绝，提示“请选择已有 Pixiv 库；空目录请使用「转移到新目录」”。目标库结构损坏、子 folder 身份不匹配、目标有未完成 `pixiv_operations` → 拒绝。
- 目标已有作品可多于源、包含未知文件、非 Pixiv 行：合法且保留，不因这些拒绝（除非与具体拟迁移项构成 §6.4 冲突或不稳定环境）。
- SQLite 只读校验全程 `OpenMode.readOnly`；不得调用 `openDownloads`/`initialize`/`rememberPixivLibrary`。只有当确认开始写入并已成功获得 gate 后，才写 journal 并进入写阶段。

### 5.3 路径安全（新增 `validatePixivMergeRoots`，不照搬 M2 `_validateRootMove`）

对合并的源 `from` 与目标 `to` 全部先规范化、存在性检查：

1. 必须是绝对路径、非空、无 NUL；`from`、`to` 必须存在且为目录（`FileSystemEntity.typeSync(..., followLinks:false)==directory`，根目录不能是普通文件/链接）。
2. 拒绝根路径本身或从文件系统根到根的任一路径段为符号链接/联接（Android/Linux/Windows 用 `FileSystemEntity.resolveSymbolicLinksSync()` 得到真实路径 `realFrom/realTo`；若解析失败拒绝）；后续比较用真实路径；Windows 比较统一小写。不得通过链接别名把嵌套藏起来。
3. 拒绝 `realFrom == realTo`；拒绝 `p.isWithin(realFrom, realTo)`（目标在源内）与 `p.isWithin(realTo, realFrom)`（源在目标内）；拒绝任一是文件系统根/盘符根或两者的父级关系（任何 `p.equals(p.root(realX), realX)` 都拒绝）。
4. `App.dataPath` 规则（**明确、非循环、无“或真实 Pixiv 位置”白名单**）：
   - 设 `D = 规范化真实 App.dataPath`，`realX` 已解析到真实目录。拒绝 `realX == D`；拒绝 `realX` 是 `D` 的**祖先**（`p.isWithin(realX, D)` 为真 → 其可能覆盖整个应用数据）。
   - 若 `realX` 位于 `D` 内：**唯一允许** `realX == canonical(<App.dataPath>/download_pixiv)`（默认 Pixiv 根）。`D` 内其它全部路径一律拒绝，包括 `D/download`、旧普通根、合并/历史备份目录、`history.db`/`settings`/`cover_lifecycle` 所在目录，以及“注册在 locations 中的根”“当前 settings[146] 指向的根”“M1 候选根”等其它名字的 Pixiv 根——不得因自称 Pixiv 位置而放行。
   - 若 `realX` 不在 `D` 内：允许（仍须通过第 1–3、5 条等全部校验）；用户自定义绝对路径只能放这类位置。
   - 这是对现有 M2 校验（`:158-176`）的独立修正：M2 不顺手改，但合并必须让默认 `<App.dataPath>/download_pixiv` 作为合法源/目标工作；测试同时锁定 M2 原行为与新规则。若当前自定义根位于 `App.dataPath` 内且不是默认根 → 预检阻塞，提示用户改到外部路径或默认根，不擅自搬迁。
5. 普通下载根/其他来源规则：计算当前普通下载目录（`settings[22]` 的生效/规范化路径；默认 `<App.dataPath>/download`，以现有 `download_root.dart`/`effectiveDownloadRootsFrom` 来源为准）和旧普通根 `<App.dataPath>/download`（`pixiv_download_root.dart:63-64`）的集合；若 `realFrom` 或 `realTo` 等于、包含或位于任一普通根内（或普通根位于其内）→ 拒绝（提示“只合并独立的 Pixiv 专属下载根，不合并普通下载根/共用目录”）。即使用户的普通下载根当前设置为某个看似空的目录也不放宽。
6. 应用数据已知文件（如 `settings` 文件、`history.db`、`local_trash.db`、`cover_lifecycle`、合并状态目录）不得被当作库根或包含在任一库根内；唯一在 `App.dataPath` 内放行的默认根只能是 `download_pixiv` 自身，且不得把它与其它管理目录合并/嵌套。拒绝目标与源根包含/被包含任一应用管理文件/目录（通过上述白名单 + 祖先检查实现，测试覆盖）。
7. 所有源/目标活动 folder 的解析后物理路径必须分别位于各自根内且不是链接；`pixiv_folders.path` 必须为安全单段/`.`；任何作品 `row.directory` 须由 `PixivRecord.path` 规则解析为文件夹的直属子项（`pixiv_library.dart:84-99`），否则该项不可处理/冲突，不做路径穿越。发布/隔离/清理路径必须经 containment 检查（`p.isWithin(root, candidate)` 且目标不是根）后才允许 IO。
8. 预检路径错误时禁止任何写操作（包括写 probe、journal、roots/settings）；错误消息列出具体不安全路径及原因。

### 5.4 根级阻塞/冻结条件（预检发现则**拒绝整个合并**并提示处理；不是仅跳过该项）

以下任一存在则 UI 展示阻塞清单并可复制路径，不允许确认开始/不写盘。确认后持锁时会**再次完整预检**，仍阻塞则释放锁并提示：

1. 已存在未完成的 M2 根迁移（`hasPendingPixivRootMove`）、任何会改根/队列的迁移任务（`MigrationTaskController.instance.isRunning` 中的 M1/M2/M3/M4/合并；它们使用同一根/队列/任务壳，属相关冲突），或 M4 下载根迁移锁（`OnlineDownloadManager.isDownloadMigrationLocked`，`online_download_manager.dart:824-825`）。不相干且不共享根/队列的普通下载任务不属于本项，不因它阻塞合并。
2. 已有未完成合并 journal（`hasPendingPixivLibraryMerge`；仅通过恢复/继续入口进入，不允许新建第二条）；若 journal 不可解析，阻塞并提示保留诊断路径，不能盲删。
3. **相关**未完成下载任务：`OnlineDownloadManager.instance.tasks` 中存在 `!completed` 且与本合并相关的任务（active、paused、error、cancelled 都阻塞；含取消但可恢复 `hasRecoverableProgress`，`online_download_manager.dart:576-590`），或 `download_queue.json`（`:4561-4563`）中有相关未完成残留。**相关**的确定规则：按任务的目标根/libraryId/folder、`pixivTarget`、`chapterRoot`/落盘路径/解析出的根、根内临时输出，或共用根/会改动影响源或目标的库/队列状态判定为相关（等于、包含、位于、被包含或共享同一根内写目标）；**不能仅因共享全局 `download_queue.json` 就判相关**；无法可靠解析目标时保守按相关。排队/加载中的普通任务若确定根/库/folder/临时输出与源/目标/Pixiv 下载根完全不相交，可继续运行，不误阻塞。加载/等尾在 gate 内严格进行且不改文件；**不自动恢复、不自动清理、不自动 pause、不自动改 target**；UI 列出需要用户处理的**相关任务数量、标题、状态与进入下载列表的指引**，用户自行等待完成/取消/清理后重新预检。**预检或 fence 拒绝本身不写队列**；若存在无关任务在飞，其正常保存可改动队列文件，不视为本合并写入；仅静止夹具（无外部写者/无关任务）断言拒绝前后队列字节一致。
4. 源/目标根或活动子 folder 中存在未完成 `pixiv_operations`（`PixivLibrary.pending()` 非空，`pixiv_library.dart:534-546`）；或存在活跃 lease/活跃写入（`hasActiveWrites`，`:131, 414-431`）；或任一活动 folder 有 pending 下载（`PixivLibrary.hasPendingDownloads` 回调，`:122, 422-431`）。
5. 源/目标根及其活动 folder 内存在暂存/部分产物：任何位于 root 或子 folder 内、名称以 `.pixiv_download_` 或 `.pixiv_pending_` 开头的文件/目录（递归扫描，不跟随链接）；存在 `.pixiv_folder_trash` 目录、`trashedFolders()` 非空、或 `pixiv_operations` 存在 `trashed`/回收站操作；存在无 journal 归属的 `.pixiv_merge_*` 残留（视为阻塞而不删除，列路径）。
6. 回收站/已删除条目：`local_trash.db`（`App.dataPath/local_trash.db`，`local_trash_store.dart:172`）任一有效记录路径字段（`original_path`/`trashed_path`/`source_db_path`/`snapshot_json` 内路径，实际列名以 `local_trash_store.dart:206-208, 360-395` 为准）等于或位于源/目标根内 → 提示先处理回收站（恢复/清理由用户操作）后重试；只读检查，绝不调用 `relocatePaths`。源/目标根内的 `.nomedia` 不阻塞（合法库标记）。
7. 目标/源中有被删除/回收站标记（Pixiv folder 的 inactive/trashed 状态、`state != 'active'` 行若存在）→ 视为需要用户处理：拒绝整个合并（不自动合并已删除条目，也不改 inactive 行）。
8. 源/目标根只读可访问性与磁盘空间：见 §5.6。预检不调用写探针，无法只读预判写权限时不作为“可写”宣称，也不以写探针判阻塞；读权限不足/根不可读则拒绝。空间不足（已知可用 < 估算所需）拒绝并提示；无法查询时显示警告不阻塞（见 §5.6）。真实写权限只在 journal+gate 后由自有前缀探针验证。
9. 源/目标任一非法/结构损坏（§5.2）或路径不安全（§5.3）→ 拒绝。
   - 说明：单条作品损坏/无法验证（如某个 zip 损坏/加密、某目录有链接）不属于根级阻塞：应判为该作品 `conflict`（无法自动合并）并留源，其他作品可继续；根不可读/结构坏则整体拒绝。
10. 源与目标（不同目录）根 `pixiv_library.id` 相同 → 根级阻塞：这是同库身份的两个目录，不能当两个独立库合并；`rememberPixivLibrary` 已拒绝同 libraryId 不同目录（`pixiv_library_locations.dart:118-119`）。提示用户先处理副本/迁移，不自动修复。
11. 目标解析与 redirects：必须 `resolvePixivLibraryRoot(canonicalTarget) == canonicalTarget`，且 `canonicalTarget` **不作为 `redirects` 的 key**（不管值指向哪里；解析链指向别处同样阻塞）。若不满足，预检直接阻塞并提示先处理 redirect；不得写入 settings 后才发现生效根不是 X。另：按“删除源相关项后”的预期 roots/redirects 状态检查，除 `canonicalTarget` 自身这条以外，**不得有任何其它 roots/redirect 条目（异目录/别名/前导链接）解析指向目标、或带有目标 libraryId**（读取各 roots 的只读库身份；源自身待删除项不算）。命中则阻塞并提示，不静默删除其它副本/redirect。cutover 在锁内重新验证这两类条件。
12. 目标目录若有 0 条作品但根 `download.db/pixiv_folders/download` schema 完整、libraryId 正常 → 是合法目标，不因此阻塞；根级阻塞不因“目标为空库”放宽为普通空目录可用。

### 5.5 只读预检清单 / 计划（Plan）与用户确认

- **只读预检**（`preflightPixivLibraryMerge({required String from, required String to})`）不产生任何持续写盘（不建目录、不写 journal/roots/settings/DB、不运行写探针）。它读取：
  1. 源/目标合法性（§5.2）与路径安全（§5.3）；
  2. 根级阻塞（§5.4）；
  3. 源活动 folders（按 `position,id`）与 `PixivRow`（全部行，包括非 Pixiv/未知；仅 Pixiv 行进候选）；
  4. 目标活动 folders 与全部行（Pixiv 与其它行）；目标未知磁盘项集合（每个活动 folder 直属/递归名称）；源/目标非 Pixiv 行与顶层未知项逐项生成 `retainedItems` 草案（规则/字段见 §11.5）；
  5. 对每个源 Pixiv 行：按 `parseDownloadedItemRecordJson`（`download_model.dart`，现有）与 `isPixivDownloadedItem`/`isPixivDownloadId`（`pixiv_download_migration.dart:158-171` 同口径）解析；校验 id 是 `pixiv<illustId>`；解析实体路径并生成 manifest（§6）；任何解析/IO/形态/ZIP 校验失败记为该项 `conflict`（原因码）或 `unprocessed`（计划未列入动作），不抛整次预检失败；
  6. 目标候选实体的 manifest（只为可能匹配的 ID/同名路径计算，避免全库无谓读取；同 ID 候选与目标映射文件夹同名路径必须校验；目标未知文件另列不计入源项）；
  7. 生成 `MergePlanDraft`：
     - `folders`：每个源活动 folder 的映射（root→root；有 move 的非 root→新目标 folder 草案，名/后缀/排序；无 move 的不建）
      - `items`：每个源 Pixiv 行的状态：`move` / `duplicate` / `conflict` / `unprocessed`（含原因、源路径、拟目标 folder/目标路径/映射 target；失败由执行期产生 `failed`）；分组所有源行分类；`retainedItems` 逐项列出源/目标保留非 Pixiv 行、未知项与重复/冲突项（UI 可先折叠、不可只剩计数）
     - `historyMappings`：move/duplicate 项的 `oldTarget→newTarget`（只针对旧复合 target 形式）
     - `summary`：可迁移数、重复数、冲突数、未处理/待冻结数、总可迁字节（move 实字节）；`blockers`（根级）；`fingerprint`（规范 JSON 的 sha256：源/目标根规范路径、libraryIds、folder 映射 name/source order、按 itemKey 排序后的分类/源行关键字段/目标路径/预期 manifest 摘要哈希/原因码；不含时间戳/ mergeId/UI 文案）
  8. UI 展示预检摘要：源路径、目标路径、计数、可迁移字节估算、必需空间提示、可展开的阻塞项（零时显示“无阻塞项”；相关未完成任务列数量/状态及处理指引）、冲突/重复样例与完整列表滚动、“保留项/未移动项”分组（按 side/reason/folder，可展开到具体路径）、关于“源根退出、重复/冲突留源不展示、可在应用内查看/导出”的影响说明；**阻塞项 >0 或存在预检致命错误时确认按钮禁用**；合法且无阻塞才显示「开始合并」。
- **确认到开始之间的一致性**：用户点开始 → 获取统一 gate（**先同步设 admission 标志拦截相关新入队/新合并/相关控制/调度**，并按 §10.1 两阶段 fence 检查相关 activeRun/未完成任务：命中即回滚 admission 中止，不改任务状态/不写队列；等待仅在途 tail 收尾后于同步临界段重检并原子升级 hold；拒绝并发）→ 在 gate 锁内再次只读预检并重算 `fingerprint`；若与用户确认展示的指纹不一致或出现阻塞，**不做任何写入**，释放 gate，提示“库状态已变化，请重新预检”；仅当一致时：创建 `mergeId`/稳定 folderId、先持久化含 `guards` 的 journal（`phase='prepared'`，写操作开始前），随后将 `targetWritesStarted=true` 持久化后才执行写探针（probe 创建即越出放弃窗口）、文件夹创建/复制等。此步骤防止确认后新入队/扫描/外部变化造成的 TOCTOU。
- 预检的展示数据可来自 `MergePlanDraft`；确认后持久 journal 中的实际计划包含新 UUID folderId、wipe/staging 路径与每项动作，之后所有执行/恢复只以 journal 为准；UI 显示报告的同一来源避免二次分叉。

### 5.6 空间估算、权限与写探针

- **所需字节估算（精确可复算，单位统一 bytes）**：bootstrap/manifest 阶段对每个 `move` 项的源实体计算实际复制字节：目录=所有文件字节和（空目录/目录项 0）；zip=整 zip 文件字节长（复制的是整个 zip；内部解压峰值另计但只流式校验，不落地解压）；单图=文件长度。先得 `moveBytes = Σ moveItem.bytes`（字节，整数；duplicate/conflict/unprocessed 不计入需要写入的字节）。安全余量**只基于 `moveBytes` 计算一次**：`safetyMargin = max(kMergeSpaceFixedMarginBytes, ceil(moveBytes * kMergeSpaceRatio))`，其中 `kMergeSpaceFixedMarginBytes = 64 MiB (= 64*1024*1024 bytes)`、`kMergeSpaceRatio = 0.05`（明确常量可测，仅展示/决策用，不写入源/目标）；`estimatedRequired = moveBytes + safetyMargin`（唯一比较基准；**无自引用**，不再用含余量的结果再算余量或再加一次余量）。计划文档/报告保存 `moveBytes`、`safetyMargin`、`estimatedRequired`、`copiedBytes` 供复算。
- **可用空间查询（单位 bytes）**：新增 `estimatePixivMergeSpace` 采用与现有 `download_directory_migration.dart:1091-1180` 相同的 `df -k` 思路（仅 Android/Linux 尝试；Windows 不运行 `df`）；解析 `Available`（KiB→bytes = KiB×1024，统一换算为 bytes 后再比较），目标根若存在取目标根路径，否则取最近存在祖先。探针结果：
   - 已知且 `availableBytes < estimatedRequired` → **阻塞/拒绝**，提示目标卷空间不足，不开始写；
   - 已知且充足 → 显示可用/需要；
   - 未知（Windows/命令不可用/解析失败）→ 显示“需要约 X MiB；无法查询目标卷可用空间，请自行确认”，**不作为根级阻塞**（不把未知当充足）；执行期 `ENOSPC`/复制失败按位置分型：**发布前**（源读/staging 复制校验/目标 DB/封面/备份等）失败解决空间/权限后可再次恢复按 journal 自动重试完成；**`publishClaimed` 后 final 写入/读回失败**为 `failed/publishIncomplete`，只有恢复复核 final manifest 完整等于源期望时才认已发布，否则停止、保留源/staging、不自动重写/删除/覆盖 final、不登记、不切根，报告列出该路径与人工处置步骤，等用户/维护方处理半成品后再恢复；恢复/清理不丢数据。
   - 不新增平台通道；测试通过注入 probe 验证已知不足/充足/未知三分支与 ENOSPC 失败处理（IO 错误注入）。
- **权限/写探针**：
  - 合并流程的预检与 UI 开始前**绝不**调用 `ensureWritableDownloadDestination`/`probeWritableDirectory`（二者可能写 `.picakeep_write_probe_*`/创建目录，`internal_directory_browser.dart:651-694, 727-816`）；预检只做只读目录/DB/权限状态核对，不申请写权限、不写探针。合并核心的唯一写验证在 gate 锁内、journal 建立后执行：执行 probe 前必须先持久化 `targetWritesStarted=true`（创建 probe/staging 均属于目标侧持久写入、已越出放弃窗口）；写探针路径固定为 `root/.pixiv_merge_probe_<mergeId>`（每个源、目标各一），用 `File.create(exclusive:true)` + `writeAsString('picakeep', flush:true)`→回读等值→删除→确认不存在；若不能独占创建/回读/清理，记录 journal `probeFailed` 并中止（不进入复制/发布），报告失败原因并保持源不动；残留探针属于本 merge 所有，恢复时按 journal 清理；若清理失败，报告列路径并停止。写探针**只能**在 gate + journal 存在后执行，预检阶段不执行；探测后读取的清单/未知文件判定要忽略 `journal.ownedProbes` 中文件名的存在（不被误当未知文件/同名占位）。Android 无权限/共享存储失败的提示用现有权限 gate 文案，不臆造新能力。
  - 源/目标根之外（父目录）不写探针；目标根必须已存在（已有库）。目标就是所选库根（即使作为别的库子目录，也只按其绝对根处理），不使用其子文件夹作为独立探针根。

## 6. 内容判定、冲突矩阵与归档安全

### 6.1 形态与 manifest（逐字节可比较，纯函数可测）

- 每个候选源行解析到实体路径：
  - 行 `directory` 为相对名（`PixivRecord.path` 规则要求直接子项，`pixiv_library.dart:84-99`）；绝对路径必须位于所在 folder 下；否则该行 `conflict`（`reason=pathInvalid`），绝不按越界路径读写。
  - 实体经 `FileSystemEntity.type(path, followLinks:false)`：
    - 目录 → `form=directory`；
    - 普通文件且 basename（小写）以 `.zip` 结尾 → `form=zip`；
    - 普通文件且扩展名属于 `.jpg/.jpeg/.png/.webp`（与 `pixiv_artifact.dart:251-265` 的图片口径一致；单图产物回退 `.jpg`，`:71-78`）→ `form=singleImage`；
    - 链接、missing、其它扩展普通文件、FIFO/socket 等 → `form=unknown` → `conflict`（`reason=formUnsupported`/`entityMissing`），留源。
  - 目录含任意 `Link`（递归，`followLinks:false`）→ `conflict`（`reason=containsLink`），不跟随链接、不进入链接目录。
- **目录 manifest**（`form=directory`）：递归遍历非链接实体，收集：
  - 每个普通文件的相对路径（统一 `/` 分隔；拒绝路径包含 `..`/绝对路径；相对路径以 UTF-8 编码）、文件字节长度、文件内容字节的 sha256；读取时逐文件流式（大文件分块，不一次读入内存）。
  - 目录相对路径集合（含空目录；规范化排序）；目录不含链接；不跟随隐藏规则（隐藏文件/目录也参与内容哈希，与全量内容一致）。
  - 空目录/额外空目录、文件 mtime、权限位、UNIX mode 不参与内容等价（mtime 不参与，测试锁定）；文件相对路径集合+每文件长度+sha256+目录集合是全部判据。空文件（0 字节）可校验，`sha256` 为空内容值即可。**规则冻结：manifest 至少有一个普通文件；整个目录没有任何文件（即使有空子目录）判 `conflict`（`emptyDirectory`）**，不视为完整空目录形态；测试锁定。
- **单图 manifest**（`form=singleImage`）：文件长度+整体 sha256；不含 mtime/文件名以外的元数据。文件名必须与源 `directory` 一致（保留原名，不能改名，否则同名规则/用户路径改变）。
- **zip manifest**（`form=zip`）：见 §6.2；记录整 zip 文件长度+sha256 与条目列表（相对路径、解压后长度、逐条解压字节 sha256、是否目录）。比较时以规范化、排序后的（路径→长度/sha256）与目录集合为准；zip 的压缩算法、压缩后大小、时间戳、属性、注释、条目顺序不参与等价（可复测：同内容不同压缩参数/metadata 的 zip 应判同内容）；但整 zip 文件字节在复制校验时必须完整一致校验（复制的是源 zip 原件，不重新打包），复制后校验目标 zip 的整文件 sha256 = 源 + 内部逐条 manifest = 源。
- **等价规则**：`sameContent(a,b) = a.form == b.form && canonicalManifestDigest(a) == canonicalManifestDigest(b)`；再加 `sameEntryList` 明示文件集/大小/sha256/目录集合全等。不同 form 一律不等（目录 vs zip、zip vs 单图、单图 vs 目录均冲突或形态不同，不得互认）。大小或 sha256 任一不同即不等；大小相同但内容不同（sha256 不同）必须判不等（测试锁定）；mtime 不同、大小相同且内容相同必须判等（测试锁定）。`canonicalManifestDigest` 是对排序后的 manifest 字段规范 JSON 的 sha256；manifest 完整内容保存在 journal 的单条 manifest 文件（`manifests/<mergeId>/<itemKeyHash>.json`），journal item 只存其摘要与路径，避免 journal 过大。

### 6.2 ZIP 安全校验与展开哈希（独立于过滤后的阅读索引）

- 不使用 `ArchiveReadingService.getIndex` 作为等价来源（它过滤隐藏条目且缓存条目 size=0，`archive_reading_service.dart:47-62`，`dart_zip_backend.dart:81-82`）；不把整 zip 文件哈希当作内部内容比较。
- 新增 `pixiv_library_merge_content.dart` 的 ZIP 校验器，使用现有 `package:archive`（`pubspec.yaml:75`；与 `pixiv_artifact.dart:13` 同依赖）或现有归档后端的底层原始条目读取能力，**必须返回全部条目（含隐藏条目），不做阅读层过滤**；若现有后端只能给过滤结果，则新增合并专用原始解析（同一 `archive` 依赖，不改归档读取服务行为）。在 isolate 中执行，主 isolate 只收摘要/进度。
- 逐条处理（不落地解压任何条目文件；仅流式解码 hash，拒绝超大条目超过限额时先于耗尽前失败）：
  1. 打开 zip 校验中央目录/结构完整；截断、坏 CRC、无法解码、ZIP 加密标志（bit0/general purpose flag）或 AES 加密（extra 0x9901）→ `conflict`（`zipEncrypted`/`zipCorrupt`），留源；不尝试密码、不调用 `tryUnlock`。
  2. 多卷/分卷 zip 不支持 → 冲突；zip64 若解析库支持则正常读取（记录限制测试），不支持 → 安全失败为冲突，不崩溃。
  3. 条目路径安全（zip-slip）：拒绝空路径/绝对路径（`/`、盘符 `C:`/UNC、反斜杠 `\` 一律非法）、任一段为 `..`/`.` 或空段（除末尾目录 `/` 的合法目录条目）、控制字符（0x00-0x1F/0x7F）、长度 > 2048 bytes、嵌套深度 > 64、或规范化后重复（含 Windows 大小写不敏感的纯大小写冲突：任何两个条目路径 casefold 后相同即冲突 `zipDuplicateEntry`）；不进行任何解压到磁盘的动作，故不会写到 zip 外；仍拒绝上述路径，防止未来被当文件路径使用。符号链接/特殊 Unix 条目（由外部属性表示）→ 冲突（`zipUnsupportedEntry`）；普通目录条目和普通文件条目允许。
  4. 条目数量上限 100,000；单条解压字节上限 8 GiB；全部条目解压总字节上限 32 GiB；超过任一 → 冲突（`zipTooLarge`/`zipTooManyEntries`），不继续读取全部内容；空 zip 或零文件条目 → 冲突（`zipEmpty`）。上述为显式常量（`kMergeZipMaxEntries` 等），记在实现与测试中，不做配置项。
  5. 每个文件条目按中央目录顺序/唯一路径流式解压并计算 sha256 与解压字节数；与声明不符/CRC 错误/IO 失败 → 冲突（`zipCorrupt`/`zipReadFailed`）；目录条目加入目录集合（0 字节）。隐藏/点文件条目同样纳入 manifest；`__MACOSX` 等不自动剔除（保留内容全等语义）。
  6. manifest 写入 `form=zip`、整 zip 文件 size/sha256（用于复制校验）、全部条目（path,size,sha256,isDirectory）与排序后的 canonical digest；数量/大小限制在扫描前/流式过程中执行，避免内存爆炸。
- 其它实体（目录）扫描同样流式（不一次读完大文件）；读取错误/权限错误 → 该条 `conflict`（`entityUnreadable`）或执行期 `failed`；不截断为部分 manifest。

### 6.3 身份判定与源/目标同 ID 去重（精确规则）

工作 ID 定义：源/目标 `download` 行的 `id`（Pixiv 为 `pixiv<illustId>`；`_rowIsPixiv` 口径 `pixiv_download_migration.dart:158-171`：优先 `parseDownloadedItemRecordJson`+`isPixivDownloadedItem`，解析失败退回 `isPixivDownloadId`）。仅有 Pixiv 行走合并判定；非 Pixiv 行/未知文件一律不动，仅计数保留。**目标候选范围 = 目标根全部活动 folder 的 `download` 行与磁盘实体**（同 ID 可在多个 folder 有副本）：

1. **源内按 workId 全局归组**：先对所有源活动 folder 的 Pixiv 行按 `id` 归组：
   - 同组内所有行 form + manifest 完全相同 → 该 ID 选择一个**规范源代表**：按源 folder 顺序（root 优先；其余按 `position,id`）、行 id/rowid 最小者；其余同组行判 `duplicate`（同内容重复，保留源原路径不删；其历史旧 target 若映射则一并指向规范代表导入/既有的新 target）。源文件夹若只含这些重复副本不建新目标夹。
   - 同组内存在任一不同 form 或 manifest 不同、或任一行无法解析/校验（冲突）→ **该 ID 所有源行判 `conflict`**（原因 `sourceIdVarianceConflict` 或具体原因），全部留源，不导入、不写入目标、不映射历史；避免任选版本。
2. **与目标同 ID 判定**（对每个待定的源代表 ID）：收集目标全根所有同 ID 的 Pixiv 行及其实体 manifest：
   - 目标同 ID 行中存在任一行无法解析/缺失实体/不同形态/内容不同，或目标存在多个不同 manifest 版本 → **源该项判 `conflict`**（`targetSameIdDifferentContent`/`targetSameIdMultipleVersions`/`targetRowBroken`），留源，不覆盖、不写目标、不映射；即使另有目标版本与源相同也不导入/不误绑。
   - 目标同 ID 所有行均可读、form+manifest 与源代表完全相同 → **源该项判 `duplicate`**（`reason=duplicateInTarget`）：不写目标/不移动/不删源；`history` 映射到目标既有 id 的规范条目。**规范条目冻结规则**：① 目标 root folder 中若有同 ID 条目则取其中（同 root 不可能多 ID 行，按 PK）；② 否则在所有含该 ID 的目标 active folder 中按 `(position, id)` 升序取第一个；不按源映射同名偏好、不按遍历顺序。报告明确记录所选 `targetFolderId`/目标行 id 与 `targetPath`（目标实体绝对路径）；源文件夹只有重复项则不建目标夹。
   - 目标无同 ID 行 → 进入同 folder 名称占位冲突检查（第 3 步），通过则 `move` 候选。
3. **目标同名占位/冲突**（针对每个 move 候选，映射到目标目标 folder）：
   - 目标 folder 内最终发布路径（`<targetFolderDir>/<源 basename>`）已存在任何实体（未知文件/目录/文件/非 Pixiv 行指向的实体）→ 不覆盖、不重命名导入，判 `conflict`（`targetNameOccupied`），留源；
   - 目标目标 folder 内存在不同 ID 的行（Pixiv 或非 Pixiv）其 `directory`/解析路径等于该最终名（同作品名不同 ID、非 Pixiv 同名等）→ `conflict`（`targetSameNameDifferentId`），留源；
   - 目标 folder 内同一 ID 行已存在但不同内容/形态 → 已在第 2 步判 conflict（缺实体也冲突）；不在目标登记里“补缺/修复”。
   - 目标 folder 内不同目录名/其它目录树包含相同名称的嵌套项不视为占位（发布只看直属目标路径）；目标未知/非 Pixiv 行本身始终保留，不删除/不移动。
    - 源根内不同 ID 同名（同一源 root 或同一源 folder）：源根仍退出扫描，不自动改名。**同一次预检中，若同一目标 folder 的拟发布直属名对应多个不同 ID（两个及以上 move 候选）→ 该名下全部候选都判 `conflict`（`sameNameDifferentIdInPlan`）**；不以源行顺序先到先得，不任选。若同名同 ID 已被第 1 步归组为一个代表，不适用。同名但不同形态同 ID 已由第 2 步判冲突。若最终目标直属名仅被一个候选占用且与目标既有占位冲突，按前一条 `targetNameOccupied`/`targetSameNameDifferentId` 处理。
4. **目标已有同 ID 但 form 相同、manifest 相同** 的重复选择不新建 folder；源文件夹全为重复项则无目标新 folder。
5. **目标多副本同 ID 同内容**：判 duplicate，映射时选目标既有规范条目（folder 优先级同第 2 步：目标 root 优先，其次 position/id），不删除目标多余副本（保留目标既有，不去重目标）；报告目标路径指向所映射的条目。
6. **源内无任何可处理/待保留 Pixiv 行**（源库没有任何 `_rowIsPixiv` 行）：拒绝并提示“源库没有 Pixiv 作品可合并”，不切根、不写盘；若源只有重复/冲突（至少一条 Pixiv 行）则允许完成合并（0 个 move，仍可建映射/切根/报告“成功 0、重复 X、冲突 Y”）；不新建空目标文件夹。
7. 所有 manifest/hashes 只对预检候选按需计算；目标非候选未知文件不读取内容、不改动；报告“目标保留未知/非 Pixiv”必须由目录枚举/行分类生成具体 `retainedItems`（含路径/存在性），不能只给数量。
8. 任何异常（权限/IO/损坏）优先保守：不能证明等价的项不是 duplicate，不移动；按 `conflict` 或执行期 `failed` 留源并报告，绝不覆盖/删源。

### 6.4 冲突/重复矩阵（完整，测试须逐项正向断言）

| # | 情形（源 vs 目标） | 判定 | 目标动作 / 目标登记 | 源动作 / 历史 |
|---|---|---|---|---|
| 1 | 目标全根同 ID 所有行均 form+manifest 相同且可读 | `duplicate`（跳过） | 不写目标、不新建目标夹；映射到目标既有条目（root 优先→position/id） | 源项保留原路径；`history` 旧 target→该目标已有 target；不删源 |
| 2 | 目标无同 ID；源 ID 唯一或无差异多源；目标映射 folder 最终路径空、无其它占位 | `move` | 复制→校验→不覆盖发布（文件独占创建；目录先检查再 rename）→目标 `download` INSERT 事务登记→目标封面严格登记并读回成功 | 三项均成功后才安全删除源该作品行/entity；`history` 旧 target→新目标 target；封面失败→项 `failed`、源保留、不切根、`targetCoverStatus=failed` |
| 3 | 同 ID、目标内容/形态不同；目标多版本；目标行/实体损坏或缺失 | `conflict` | 不写目标、不改目标既有 | 留源原路径；不映射历史（不误绑） |
| 4 | 同 ID 同形态、大小相同但字节 sha256 不同 | `conflict`（不能因大小相等判重复） | 同上 | 同上 |
| 5 | 同 ID 同内容但源多份中有任一份不同（形态/内容/损坏） | 全部 `conflict`（`sourceIdVarianceConflict`） | 不写目标 | 全部源行留源；不映射 |
| 6 | 源同 ID 多份完全同内容、目标无该 ID | 一份规范代表 `move`，其余 `duplicate`（同内容重复，留源；若其所在源夹仅此则不为它建目标夹） | 只导入代表一份 | 代表按 §8；重复项留源、历史映射到代表的新 target |
| 7 | 同名不同 ID（目标既有同 ID/名占位、或同批两候选拟同名不同 ID） | `conflict`（`targetSameNameDifferentId`/`sameNameDifferentIdInPlan`/`targetNameOccupied`） | 不覆盖；目标既有保留 | 留源；不映射 |
| 8 | 目标同 ID 存在但目标无实体/实体缺失；或目标同名未知文件 | `conflict`（`targetRowBroken`/`targetNameOccupied`） | 不修复/不覆盖/不动未知文件 | 留源；不映射 |
| 9 | 源/目标目录或 zip 内含链接/危险条目/损坏/加密/超大/重复条目/zip-slip 名 | `conflict`（对应 reason；留源；不导入） | 不动目标 | 留源；不映射 |
| 10 | 源形态目录 vs 目标 zip（或单图等任意跨形态） | `conflict`（`formMismatch`） | 同上 | 同上 |
| 11 | 源行是未知扩展/空目录/非法路径/解析失败/实体缺失 | `conflict` 或 `unprocessed`（计划不处理）；原因明确 | 不动目标 | 留源；不映射；报告路径 |
| 12 | 目标独有作品、目标未知文件、目标非 Pixiv 行、源非 Pixiv/未知文件 | 不参与判定，全部保留 | 不移动/不删除/不覆盖 | 源保留在源根；报告 `retainedItems` 逐项列路径/原因/存在性，汇总只作计数（不写入目标） |
| 13 | 根级阻塞（§5.4：未完成任务/队列/lease/pending op/暂存/回收站/M2/活跃迁移等） | 预检拒绝整次合并，不进入矩阵执行 | 不写 | 不删；提示处理后再试 |
| 14 | 同内容不同 mtime、同内容不同压缩参数/时间戳的 zip | 判相同内容（mtime/metadata 不参与）；同 ID 目标则 `duplicate`，否则 `move` | 同 #1/#2 | 同 #1/#2 |
| 15 | 源 ZIP 内部条目路径仅大小写不同或含 `\`/`..`/绝对路径/重复条目 | `conflict`（`zipUnsafeEntry`/`zipDuplicateEntry`），绝不导入 | 不动 | 留源 |
| 16 | 源目录存在空目录差异、额外文件、目录集合不同 | `conflict`（manifest 不等，不能判重复） | 不动 | 留源 |
| 17 | 单图源文件 vs 同 ID 目标目录/zip，或扩展不是 `.jpg/.jpeg/.png/.webp` | `conflict`（`formMismatch`/`formUnsupported`） | 不动 | 留源 |
| 18 | 目标同 ID 命中多个 folder，其中一个与源映射 folder 相同、其余同内容 | duplicate；映射目标规范条目不新建 source folder；优先级记录在案 | 不写 | 留源；历史映射到所选规范目标条目 |
| 19 | 目标同 ID 只有一个活动 folder 为 inactive/trash 或其他非 active 状态 | 根级阻塞（回收站/已删除条目先处理，§5.4） | 不写 | 留源 |
| 20 | 目标行已提交、目标封面登记失败/读回不存在 | `failed`（`targetCoverStatus=failed`），不是成功/不是仅 warning | 不回滚行、不再 INSERT；恢复只重试封面登记/读回，已成功不重复 | 源不删、不切根；报告路径/原因，恢复成功后才继续源清理 |

### 6.5 目标登记行字段与安全性

- 成功 `move` 写入目标 folder 的 `download` 表使用源行值：`id/title/subtitle/time/size/json` 原样；`directory` 改为目标该文件夹的**相对名**（取 `p.basename(sourcePath)`，既与写入侧 `_upsertDownloadRecord` 口径一致，`online_download_manager.dart:3881-3888`，也确保换根可解析，`PixivRecord.path` 规则 `pixiv_library.dart:84-99`）；若源行 `json` 含指向源根的绝对路径字段，预检须识别并判该行 `conflict`（不擅自重写未知 JSON 语义）；若仅标准 metadata/无路径字段，保留原 JSON 字节。
- 目标登记使用 `INSERT INTO download(id,title,subtitle,time,directory,size,json) VALUES(...)`（绝不 `INSERT OR REPLACE`/`ON CONFLICT`）；事务内先检查同 ID 不存在、插入后 `SELECT` 校验已存在且字段一致，再 `COMMIT`；失败 `ROLLBACK` 并记 `failed`，目标实体已发布时保留为 journal 所有权，不删源。目标 DB 不在 “BEGIN” 外使用（`sqlite3` 自动事务需要注意显式 `BEGIN IMMEDIATE`/`COMMIT`）。
- 目标行写入后调用新增的 `LocalLibraryManager().registerDownloadedCoverForMerge(item, rootPath: targetFolder.path, directory: finalName)`（内部共享 `local_library_cover_owners.dart:9-49` 的解析逻辑但返回结果，不再吞异常）登记目标根封面 owner；登记后必须用 `isLocalCoverSourceRegistered`/现有读取核对确认目标 owner 已可回读。内部走 merge-owner 路径（不触发源 scope 变更、不调用 `_rebindDownloadRootCovers`/`relocateLocalCoverIdentities`/`retire`）。**失败不撤销已提交行，但项为 `failed`、`targetCoverStatus=failed`、源不删、不切根**；恢复/重试只重试该项封面登记和读回，不重复 INSERT、不重建已存在的目标行；成功后才继续源清理。旧 void `registerDownloadedCover` 继续服务其他调用方，不用于 merge 的成功判据；测试验证目标新条目 owner 已登记、读回成功、源封面 scope 不被 retire。

## 7. 文件夹映射（目标库分组）

- **源 folder 遍历顺序**：`PixivLibrary(source).folders()` 按 `position,id`（`pixiv_library.dart:283`），root 固定最先。
- **映射规则**：
  1. 源 `root` folder（`id='root'`）→ 目标 `root` folder（`id='root'`，目标既有名称/identity/默认状态不改）；不新建。
  2. 源非 root folder 仅当其中包含至少一个最终分类为 `move` 的源代表条目时，才在目标库建立新 folder；若只有 `duplicate/conflict/unprocessed`（含源多份同内容中非代表副本）→ 不建空目标文件夹。
  3. 新 folder 的 `libraryId` = 目标根 `pixiv_library.id`（**不是源 libraryId**）；`folderId` = 新 UUID v4；名称/路径（`pixiv_folders.name` 与 `path` 同值，`createFolder` 行为 `pixiv_library.dart:344-381`）冻结为以下**确定性、无“或”**算法（P0 预检与执行共用同一纯函数/同一快照）：
     1. **基础清洗**：取源 folder `name.trim()`；把非法字符 `[<>:"/\\|?*\x00-\x1f]` 逐个替换为 `_`；去掉首尾空白与首尾 `.`；若结果为空、`.` 或 `..` → 基础名固定为 `合并导入`。若基础名是 Windows 保留名（`CON/PRN/AUX/NUL/COM1…9/LPT1…9`，可带扩展名的同口径）或 `validateSegment` 保留 DB 名（`download.db`、`download.db-wal`、`download.db-shm`、`download_queue.json`，大小写不敏感）→ 在末尾追加 `_`（例如 `CON_`、`download.db_`），再次检查空/首尾点。
     2. **后缀**：第 1 次尝试固定 `（合并）`；第 N 次（N=2…10000）固定 `（合并 N）`（中文全角括号、半角空格）。后缀完整保留，不得截断；`suffixBytes = utf8.encode(suffix).length`，`budget = 240 - suffixBytes`。
     3. **按 Unicode 码点安全截断 base**：按 `runes`（完整 Unicode 码点，不拆 UTF-16 代理对/不切半个字符）从左累积基础名，直到再加入下一个码点会使 UTF-8 字节数超过 `budget` 为止；随后只删除截断末尾的空格/点。若截断后为空 → 用 `合并导入` 重新裁剪到 `budget`（回退名短；不得丢后缀）。若结果 `<基础名> + suffix` 不能通过 `PixivLibrary.validateSegment`（`pixiv_library.dart:180-200` 的 240 UTF-8 字节上限/首尾点/非法字符/保留名等）→ 预检根级阻塞，不进入执行。
     4. **逐个尝试**：第 i 次候选 = `裁剪后的 base + suffix(i)`，必须同时满足：① `validateSegment(candidate)` 抛错则视为不合法（不通过则根级阻塞，不能改用另一策略）；② 目标所有 active folder 名中无 `name.toLowerCase() == candidate.toLowerCase()`（统一大小写不敏感以兼容 Windows，**不**对 NFC/NFD 做 Unicode 归一假设）；③ `<targetFolderDir>/<candidate>` 经 `FileSystemEntity.typeSync(..., followLinks:false)` 为 `notFound`（实际文件系统决定；若文件系统把 NFC/NFD 别名当同一路径，则 typeSync 会显示已占用并加后缀；若不别名，两个拼写各自合法）。候选均在同一个目标根直属目录检查，不检查嵌套项。
     5. 依次尝试到第一个满足的候选；**上限 10000 次**。第 10000 次仍占用/不合法 → 整次预检 **根级阻塞**（blocker 标明源文件夹/尝试名范围），不是该项 failed 后继续，也不建夹、不导入；执行若在锁内发现持久计划中的唯一名被外来内容占用/计划指纹变化 → 停止且不改名、不覆盖。
     6. 落选候选仅用于计算，不落盘；选定的 `name/path`、逐次 suffix/target 状态摘要进入 `folders` 与 fingerprint。执行/恢复永远使用 journal 已存名称，不重新洗名/改名。`NFC`（如 `cafe\u0301` 与预组合）与 `NFD` 的测试用例分别覆盖：不假设等价；实际文件系统别名导致同路径则按占用加后缀，否则各自用原拼写（均在 240 字节/validate 内）。
  4. **排序/默认**：不改目标 root/既有 folder 的 `position`、`is_default`；新 folder 按源 folder 顺序依次 append（target 现有 active folder 的最大 `position`+1 递增写入 `pixiv_folders.position`）；`is_default=0`、`state='active'`；`pixiv_folders.path UNIQUE WHERE state='active'`（`pixiv_library.dart:253`）必须满足。若源 `is_default` folder 非 root，merge 后成为普通目标 folder（不改目标默认夹）；目标默认夹不被源“默认”覆盖。
  5. **目标默认夹/源默认语义**：源默认夹只代表源默认位置，不改变目标默认夹；源 root 的条目并入目标 root；源自定义默认夹条目并入其新建对应夹。UI/报告列出此映射，不静默混合。
  6. 不复制源 root `download.db`、不复制源 folder DB/identity、不复制源 `pixiv_operations`；目标只增加新 folder 行/目录/`download.db` 与 `pixiv_folder_identity`。
- **新建 folder 的落盘顺序（由 merge store 专用事务原语完成，不写 `pixiv_operations`）**：
  1. journal 已记录 `folders` 映射（含新 folderId/name/path/position、状态 `planned`）。
  2. 前置校验：目标根目录内该目录名 `notFound`；否则进入后缀/失败（映射在持久后不变，恢复时不改名）。
  3. `Directory(targetRoot/name).create()`（目标根必须可写）；创建子 `download.db`，建表 `pixiv_folder_identity(library_id TEXT, folder_id TEXT)` 并插入（目标 libraryId、新 folderId）；按 `PixivLibrary.openDownloads` 的 schema 建 `download` 表（与 `pixiv_library.dart:140-142, 202-213` 一致，可复用 `openDownloads(path)` 仅在此写阶段）。
  4. 目标根 `download.db` 事务 `BEGIN IMMEDIATE`：INSERT `pixiv_folders(id,name,path,position,is_default=0)`（state 默认 active；不写 pivot 已存在行）；`COMMIT`；校验 `PixivLibrary(target).folder(folderId)` 可读且 identity 正确；journal 记录 `created`。
  5. 恢复：若 journal 已记录 mapping 但目标目录/DB/行只完成部分：按状态检查，不删除目标既有内容；全空/仅自己创建的 DB 且无行→可完成或清理空目录（仅本 mapping 所有）；若发现未知内容/异 identity→停止该 merge（失败），不覆盖、不删除未知内容；恢复后重试同一 folderId，不重新生成 UUID。目标子夹创建失败不阻断其他已建夹但本次不切根，报告失败；在修复后继续可续。
- 子 folder 创建后，目标 file owner scope 以 `targetFolder.path` 作为数据库位置（`coverOwnerDatabaseScope` 依据 `download.db` 路径），封面注册使用实际 folder 路径，不写源 database。

## 8. 迁移移动、提交点与源根保留/退出

### 8.1 每项状态机（队列式，journal 记录；所有状态转换先记意图再执行，恢复可重入）

对每个 `move` 项（以 `<sourceFolderId>|<workId>` 为 itemKey）：

```
movePlanned → stagingCopying → stagingCopied → stagingVerified
  → publishIntended → [仅文件形态: publishClaimed] → published
  → targetRegisterIntended → targetRegistered
  → coverRegisterIntended → coverRegistered
  → sourceQuarantineIntended → sourceQuarantined
  → sourceRowDeleteIntended → sourceRowDeleted
  → sourceCleanupIntended → sourceCleaned (success)
```

- `duplicate` / `conflict` / `unprocessed` 项无文件写动作，仅保存分类/原因/路径/目标映射快照；恢复时重验（若目标状态变化导致分类不再成立且尚未处理，停止并提示重新预检，绝不沿用旧 duplicate/conflict 误操作）。
- `failed` 为执行期错误标记（`failedReason`、`retryable`）；失败项不删除源、不回滚已目标提交；**发布前阶段失败**（源读/staging 复制校验/目标 DB/封面/备份等）在解决空间/权限后可续跑自动重试完成（清理自有 staging/发布未登记错误前先校验，详见 §11）；**`publishClaimed` 后 final 写入/读回失败的 `failed/publishIncomplete`** 只能按 §8.2-3 / §11.3 / §11.8：恢复复核 final manifest 完整等于源期望才可认已发布；否则停止，不自动重写/删除/覆盖该 final、不登记、不切根、源保留、报告列路径与人工处置步骤，必须等用户/维护方处理该半成品后再次显式恢复才可能完成；该失败立即停止本次执行收尾（不再继续发布其它项）。
- 每个意图阶段写 journal（原子替换 + flush）；测试 seam `debugPixivLibraryMergeAfterStage`（`@visibleForTesting`，或注入 hook）在每个提交点后抛错/杀进程模型（重建服务实例模拟重启）。生产不启用。
- journal 同时保存每项源行完整快照（`id/title/subtitle/time/directory/size/json`）、源绝对路径、预期 manifest 摘要+manifest 文件、目标 folder/path/预期目标绝对路径、源旧/新 history target、字节数；目标 row 只在 `targetRegistered` 后存在；`targetWritesStarted` 在创建任何目标侧持久对象**之前**置真并持久化，**包括 probe、staging、目标文件夹、目标文件/目录发布、目标 DB 行、封面登记**（以及源隔离/删行/改名意图）；即创建任何 staging/probe 均已越出放弃窗口。`targetWritesStarted==false` 是安全放弃资格与禁止自动回滚的唯一边界。恢复按 stage + 文件系统/DB 实际状态对账（§11.3）。

### 8.2 复制 → 校验 → 发布 → 目标登记 → 源清理（精确顺序）

1. **staging 复制**：
   - 目标目标文件夹（root 或新/既有 folder）下创建 staging 目录 `.pixiv_merge_staging_<mergeId>/<itemKeyHash>/`（`<itemKeyHash>` 为 sha256 前 16+hex；与 `.pixiv_download_*`、`.pixiv_pending_*`、M2 staging 名不冲突；仅归本 merge 所有，预检期间视为 unknown → 阻塞；执行中由 gate/journal 管理）。不在目标根根目录顶层创建 staging（避免影响根扫描/用户看到），只在目标目标文件夹内；若目标文件夹是 root，则在目标根下。
   - 按源 form 复制：目录递归复制所有普通文件与目录结构（不跟随链接），保持相对路径与字节内容；单图直接复制；zip 直接复制整个 zip 原文件（不重新打包）。复用 `copy_kernel.dart` 的复制内核/worker；不复制文件 mtime 作为等价判据、但保留合理字节复制（mtime 不参与判定，允许不同）。调用方不得在复制中写 DB；每块写入后 flush/close（copy kernel 语义），异常即标 failed 并保留源。
   - 进度通过 worker 回调到任务壳/UI（字节单调，`processedBytes`/`totalBytes` 用源 manifest 真实合计；不报假值）。
2. **校验 staging**：
   - 新构造 manifest 扫描 staging（独立重新读取，不是复用内存缓冲）：compare `sameContent(sourceManifest, stagingManifest)` 必须为 true；zip 还要校验复制后的整 zip 文件 sha256 与源一致（整文件字节未被改写）且 staging zip 的每内部条目哈希一致（重新解析 staging）；目录逐文件 sha256、目录集合、文件数/总字节与源 manifest 全等；单图 sha256 全等。
   - 校验失败：记 `failed`（`stagingVerifyFailed`）；清理仅本项 staging（只清理 journal 记录的自有路径），源不动；继续或按策略报告失败项（不切根）。
   - 校验通过后记录 `stagingVerified`；保留 manifest 文件。
3. **发布（不覆盖；按形态区分）**：
   - 在 gate 锁内再次确认目标最终绝对路径 `targetFinalPath = targetFolderDir/目标相对名` 仍不存在（`typeSync(..., followLinks:false)==notFound`）；若出现任何内容→ `conflict`（`targetNameOccupiedAtPublish`）；保留源与 staging，不覆盖、不删外部对象。
   - **普通文件形态（zip 或单图）**：先写 journal `publishIntended`（记录 staging、final、itemKey、targetFolderId、预期 manifest 摘要）；用 `File(targetFinalPath).create(exclusive:true)`（或经本机 SDK 验证等价的 O_EXCL 独占创建）创建 final；失败＝冲突/失败，**不删外部文件、不删源、不登记**，保留 staging。成功后 journal `publishClaimed`；从 staging 读取字节、对**这批已独占创建的文件**写满、flush、关闭，再独立读回 manifest/sha256 与源期望全等（zip 同时整文件哈希+内部条目）→ journal `published`。**绝不用 File.rename 发布文件**。若 **`publishClaimed` 后**写入或读回失败（含 ENOSPC/IO）：项 `failed`、`failedReason='publishIncomplete'`，**不登记成功、不删源、不切根、不自动重写/删除/覆盖该 final**，保留 staging 与现场并立即停止本次执行收尾；报告列出 `final`/`staging` 绝对路径与人工处置步骤（保留或人工移走该半成品）。恢复只有复核该 final 的 manifest 完整等于源期望（文件形态同时整文件 sha256 相等）时才可认作已发布并继续登记；否则恢复停止并拒绝自动成功，必须等用户/维护方处理掉该半成品后再次显式恢复才可能完成（§11.3/§11.8）。若 `create(exclusive:true)` 成功但还没来得及记 `publishClaimed` 就崩溃，恢复不得猜它是外部空文件并删除；manifest 完整匹配才可认作本项已发布，其余保守失败且不自动清理。不新增依赖/原生原语，执行前核实当前 SDK 的 `File.create(exclusive:true)`。
   - **目录形态**：先写 `publishIntended`；在目标路径确认不存在后执行 `retryWindowsRename(() => Directory(staging).rename(targetFinalPath))`（ staging 与 final 同目标 folder、同卷）。Windows 对已存在目标会失败；外部已存在非空目录/普通文件时 POSIX rename 也失败。**已知限制**：POSIX 的 `Directory.rename` 可替换一个已存在空目录，Dart 无原子 no-replace 原语；外部/手工在检查后创建同名空目录的竞态不在原子不覆盖保证内。应用内 gate 保证无内部竞态；发布前/后校验并在发现冲突/异常（manifest 不符、rename 异常、目标不完整）时停止、保留源、不登记成功、报告。绝不把该 rename 当作成功“清理”任何外部对象。成功后 journal `published`。目标发布后不再回改内容。
   - **崩溃恢复**：已发布判定一律要求 final 的 manifest 完整等于源计划；对文件还要核对该形态的整文件哈希。若 `publishIntended` 且 staging 消失、final 完整匹配 → 视为已发布继续；若 final 存在但 manifest 不匹配、半成品、来源不明（包括外部同名占位/POSIX 空目录竞态）→ 失败/冲突，不覆盖、不删除、不登记、保留源；staging 尚在且 final 不存在可重试发布；若 final 与 staging 都不见 → 在源未删前提下重做复制。**`publishClaimed` 后 final 写入/读回失败（`failed/publishIncomplete`）的恢复**：只有 final manifest（文件形态含整文件 sha256）完整等于源期望 → 认作已发布并继续后续登记；否则保持停止/失败并拒绝自动成功，不重写/删除/覆盖该 final、不登记、不切根、源保留，报告列出该路径与人工处置步骤；用户/维护方处理（保留或人工移走半成品）后再次显式恢复才可能完成。`publishClaimed` 前后自有的半成品都不能自动覆盖/删除，也不能算成功。
4. **目标 DB 登记**：
   - journal `targetRegisterIntended` → 在目标 folder 的 `download.db` 事务内（`BEGIN IMMEDIATE`）再次确认 `download` 表无同 ID 行且最终实体仍匹配源 manifest（`lstat` + 已校验；不重读全部字节也可，但要求发布后目标未被外部改动的核对；如担心，事务前校验 manifest 一次），`INSERT INTO download`（字段 §6.5），`SELECT` 断言 `count=1` 且字段匹配；`COMMIT`；journal `targetRegistered`（含 `targetRowDigest`）。若插入因 PK/IO/DB 错误失败 → `ROLLBACK`，记 failure/conflict；已发布实体由 journal 标记 `publishedUnregistered`，不删源、不删除目标实体（恢复可尝试登记或按失败保留并报告；不得删源行）。
   - 崩溃恢复：stage 在 `targetRegisterIntended`/`published` 且目标行已存在且 equals 预期（id/json/directory 等）→ 视为已登记继续；目标行存在但内容不匹配/别的来源 → 冲突（不覆盖）；目标行不存在但 final 实体匹配 → 重试 INSERT；final 实体不匹配 → 失败/冲突，不删源。
   - cover 登记（P0 硬门）：成功行提交后 journal `coverRegisterIntended` → 调 `registerDownloadedCoverForMerge`（§6.5，目标根封面 owner），再读回确认登记成功 → journal `coverRegistered`；`targetCoverStatus` 记 `registered|failed|pending`。失败（含找不到可登记封面、读回不存在）→ 项 `failed`、`targetCoverStatus=failed`，**不删源、不切根**；目标行/DB 行已提交不回滚。恢复只重试封面登记/读回，成功后进入源清理，绝不重复 INSERT。不得把 warning/后续同步当成功依据。
5. **源清理（仅在 targetRegistered、目标行/实体复核成功且 coverRegistered 之后）**：
   - `sourceQuarantineIntended`：记录源绝对路径 + 隔离路径 `sourceFolderDir/.pixiv_merge_removed_<mergeId>/<workId>`（目标源根内、同卷；若此源目录不存在则创建 merge 自有隐藏目录；源根/源 folder 若只读→此步失败）；在 source gate 锁下重新计算/核对源实体 manifest == 源计划 manifest（若源被外部改变/缺失 → 不删除，记 `failed`/`sourceChanged`，保留源；目标已提交副本仍存在，报告明确；该失败阻止切根）；`retryWindowsRename` 把源实体改名到隔离路径；journal `sourceQuarantined`。改名成功即源原路径不再有该作品；这是可恢复的中间态（不直接删除）。
   - `sourceRowDeleteIntended`：在源 folder 的 `download.db` 事务中按 `id=? AND json=? AND directory=? AND (size/title)`（匹配计划快照的关键列；SQLite 简化按 `id` + 影响行数核对 snapshot 字段）`DELETE FROM download WHERE id=?`，并核对影响行数=1；`COMMIT`；journal `sourceRowDeleted`。若源行已不存在（可能恢复后重复删/外部删）→ 不删源隔离实体直到核对 journal 预期；若行内容已变化 → 不删行；源原路径仍不存在且隔离实体 manifest 仍等于计划、可无覆盖 rename 回原路径时，执行一次改名恢复源原路径并标 `failed/sourceChanged`；否则保持隔离路径、不覆盖任何现存对象，报告两个路径并失败。两种结果都不切根。
   - `sourceCleanupIntended`：递归删除隔离目录内该作品实体（仅删除隔离路径下的已知实体；禁止跟随链接；失败/部分删除保留隔离路径并 `failed/cleanupPending`，可续跑删除，不影响已登记目标；**绝不删除源根其他文件/目录/DB/未知项**）；删除完成后清理空隔离目录（只删本 merge 自己的 `.pixiv_merge_removed_<mergeId>` 若为空；绝不递归删源根）；journal `sourceCleaned`（项状态 `success`）。源 folder `download.db`、根 `download.db`、`pixiv_folder_identity`、源 `pixiv_library`、`pixiv_folders` 元数据**保留**（包含空目录/空库身份），不删源 folder/根。
   - 成功后源 `download` 表不再有该行、源原路径不再有该实体；源根 `pixiv_operations`/未知文件/重复冲突行不动；源 `.nomedia`/`local_trash.db`/封面 scope 不动。
   - 最终报告 `sourcePath` 记录源原路径、`retained`=false 对成功项（报告可注明已迁移删除）；`targetPath` 记录最终绝对路径；若源清理有 `cleanupPending` 则状态不算成功、阻止切根。
6. **项失败隔离**：单条失败（复制/校验/发布冲突/DB失败/封面登记或读回失败/sourceChanged）使该条进入 failed/conflict，继续尝试其他条（除非 gate/根级致命错误如 journal 写失败、目标 DB 不可用、磁盘满连续/根不可写 → 立即停止收尾并写 part report）；**其中 `publishClaimed` 后 final 写入/读回失败（`failed/publishIncomplete`）必须立即停止本次执行收尾**（不继续发布其它项、不登记该项、不删源、不切根），保留 journal 与 final/staging 现场、写部分报告，列出该路径与人工处置步骤；最终只要有 `failed`/`unprocessed` 或未完成项（含 cover failed、publishIncomplete），不进入 history/cutover，报告 `phase='stopped'`/`partial`，journal 保留，供恢复或用户处理。

### 8.3 源根保留/清理边界（不得越界）

- **成功项**：只删除 §8.2 第 5 步列出的源行、源实体（通过隔离 rename→删），并删除空的 merge 自有隔离/staging 目录；不删源根其余任何东西，不删源根 DB。
- **重复/冲突/unprocessed/未处理项**：源行与实体完整保留；源 DB 记录/文件原样；目标绝不新增它们的行/文件/文件夹-only 空夹；报告列原路径与原因；其旧历史行保留（不映射、不登记 alias；切根后本进程内对这些旧 target 的写不落旧行/孤儿，见 §10.5）。
- **源根必要元数据保留**：源根 `download.db`（`pixiv_library`、`pixiv_folders`、`download` 剩余行、`pixiv_operations` 既有行）、每个源文件夹 `download.db`（含 `pixiv_folder_identity` 和剩余行）、文件夹目录结构、`.nomedia`、未知/非 Pixiv 文件、`local_trash.db` 内容、封面 owner scope 均不删除/不改写（除了成功项删除行/实体与清理本 merge 自己产生的空目录/隔离目录）。源根其余空文件夹（仅因成功项清空）保留。
- 源根不自动 `trash.relocatePaths`、不自动 `rebindVerifiedCoverRoot`、不调用 `removeFolder`/`deleteFolder`、不调用 `PixivLibraryMaintenance` 的清理；源根退出仅靠 roots/residualRoots/settings 与扫描/崩溃闸门，不靠删除磁盘。
- 用户如何在应用内找到残留/人工取用：报告页每条冲突/重复/unprocessed/失败及 `retainedItems` 逐项显示 `sourcePath`（文件/目录在源根内原绝对路径）、`targetPath`（重复项指向目标已有路径；未知/非 Pixiv 为空；冲突项如无则 null/“—”）、原因与存在性；报告保留并在设置入口一直可查；完成摘要固定写“源根保留的重复/冲突/非 Pixiv/未知项 N 项，仍在原路径，不在应用库展示；目标既有保留项不动”。**「查看源根保留项」进入应用内只读残留页**：列目录/文件清单、复制路径，可选中项或全部保留项复制导出到用户选定可访问目录（§11.7；所选目录必须 canonical 解析后在源根/目标根之外，根内/子目录/经链接进根内一律拒绝且不创建任何导出目录/文件/manifest）；导出不删源、不改源、不覆盖导出目标；Android 私有默认根同样从应用内列表并导出。不提供 OS 打开目录承诺或自动分享依赖（可选功能不得成为验收前置）。

### 8.4 根切换（cutover）精确顺序与 residualRoots

仅在：所有项已收敛为 `success/duplicate/conflict`（无 `failed/unprocessed/staging/publishedUnregistered/sourceQuarantine pending`，且所有成功项源清理完成；**所有成功项均已 `coverRegistered` 并读回成功**；无任何 merge 自有 staging/probe/quarantine 残留）后，且 gate 仍持有、history 阶段已提交（§9）并验证通过、`HistoryWriteBarrier` writer 仍持有（直到切根提交并登记 alias 后才释放）时执行：

1. **重新验证**：源仍为当前有效根（`resolvePixivLibraryRoot(effectivePixivDownloadRoot())` 等于计划 source；若用户在合并中途改设置/别处改了 settings 则停止，不切根）；目标库 identity/根/子 folder 一致；所有成功项目标行/实体/封面 owner 可用（轻量 verify，封面读回成功）；无未处理项；M2/M4/M1 未改变 settings/locations。再次确认 §5.4-11：`resolvePixivLibraryRoot(canonicalTarget)==canonicalTarget`、`canonicalTarget` 不是 redirects 的 key，按拟删除源项的预期 roots/redirects 不存在其它指向目标/携带目标 libraryId 的别名条目，且源/目标 libraryId 不相同。失败 → 报告 partial，journal 保留，不切。
2. **journal** `cutoverIntended`（含源、目标、target libraryId、计划 roots 新值/redirects/ residualRoots 预期摘要）。
3. **写 `pixiv_library_locations.json`（原子写）**：
   - 读取当前 locations；`rootsNew` = 现有 roots（规范化）去掉 resolver 指向源根的条目，保证只保留一条规范等于 `canonicalTarget` 的根（若不存在则加入；**只允许 canonicalTarget 自身**携带目标 libraryId）；**保留**其它不相干库根/用户自定义 roots。若发现目标之外路径或同库身份副本，回到预检阻塞/停止，不删除它。
   - `redirectsNew`：仅删除 `key` 规范/解析等于源根、或值解析等于源根的源相关条目（绝不新增 `from→to`）；**不静默删除目标别名/`redirects[target]`**：锁内断言 `canonicalTarget` 非 key、`resolvePixivLibraryRoot(canonicalTarget)==canonicalTarget`，且删除源相关项后无其它 redirect key/value 指向目标；存在即停止/不写，保留现场并报告。保留其它不相干 redirect（若保留项原链经过被删源项，按规范化展开值保留其它映射；不引入新循环）；源根不能由任何旧 redirect 解析到。
   - 新增 `residualRoots`（若不存在则初始化为空）：加入源根规范路径（去重；不改其它已有 residual）。若源根之前已在 residual 内，幂等保留。
   - 一次原子写 locations（`.part`→rename，权限/失败则 journal 停留 cutover，不写 settings；恢复重试）。
   - **在 `pixiv_download_root.dart::pixivRelocationSourceRoots()` 中过滤**：由 locations 提供 `isResidualPixivRoot` 读取 helper；候选根按规范/真实路径比较，等于/位于 `residualRoots` 条目的候选剔除；`PixivLegacyMigrationCheckpoint.hasPending` 与下载设置 `_detectLegacyEntries` 因共用此实现自动不再数源残留；源根不会出现在“把旧的 Pixiv 下载搬过来”。locations 不用再做重复过滤。
   - journal `cutoverLocationsWritten`（记录写后 locations 摘要，便于恢复比对）。
4. **写 settings[146]**（通过注入的 `applySettings(targetRoot)`，生产实现 `appdata.settings[pixivDownloadDirSettingIndex] = normalizedTarget; await appdata.updateSettings()`）：必须在 locations 写成功之后；`normalizedTarget` 为规范路径（可保留用户路径格式，但比较规范化）；`updateSettings` 失败 → 写 report partial、journal 停 `cutoverSettingsPending`，不删 journal，不重试无限循环；恢复 `resumePixivLibraryMerge` 看到 locations 已切且 settings 仍源，重写 settings；恢复时若 settings 已是目标且 locations 已切 → 标记完成。
   - 顺序选择理由：先 locations 后 settings 与 M2 的“先 roots 后 settings”同向（避免 settings 先指目标但 roots 未清导致重复/遗漏）；中间崩溃时 journal 的持久屏障隐藏两库并阻断写/扫描，重启可续；如果先写 settings 失败留 locations 未切更易导致 current=目标却 roots 仍含源、扫描双库。故固定该顺序。
5. **journal `cutoverSettingsWritten`**：重新读取有效根等于目标、`resolvePixivLibraryRoot(canonicalTarget)==canonicalTarget`、locations 无源根 root/redirect、roots 中仅 canonicalTarget 对应目标 libraryId、residualRoots 含源、settings[146]=目标；然后 journal `cutoverDone`。
5b. **切根提交：alias 登记 → 释放历史 writer**：settings[146] 写成功并复核、journal `cutoverDone` 后，merge 在释放 `HistoryWriteBarrier` 之前调用 `HistoryTargetAliasRegistry.registerAll(historyMappings)`：对本次全部 move 项（旧复合 target→新目标 folder 的 target）与 duplicate 项（旧复合 target→目标既有规范条目 target，含同 ID 多源重复项各自的旧 target→同一 newTarget）登记 old→new，**冲突/未处理/unmapped 不登记**；登记幂等并核对 key 无缺漏，失败/缺项则不释放 writer、不删 journal（保持 partial/停止并报告）。登记完成后才调用 `HistoryWriteBarrier.releaseAfterCutoverAndDrain()`（§10.5：处理排队旧 target 写并解析 alias）。该 alias 表**保留到本进程结束**；重启后旧页面不存在、不重建也不从 journal 恢复可写；报告/journal 的 `history.aliasMappings` 仅作追踪/测试镜像。 **别名单跳不够**：`HistoryTargetAliasRegistry.resolve` 沿 alias 链传递到最终 target（A→B→C），带 visited 环检测/深度上限（如 16）保护；连续第二次合并（B 被映射到 C）时旧页写 A 经 A→B→C 解析到 C，不重绑旧 alias 也不落到 A/B，不复活 A/B 孤儿；遇环/超深拒绝写入并报告可读失败。
6. 不调用 `LocalTrashStore.relocatePaths`、不调用 `rebindVerifiedCoverRoot`、不调用 `relocateJournalPaths`、不写源 `.nomedia`/`applyRoot`/`forgetRoot`；不迁移源 trash/封面 owner；不改源 `pixiv_operations` payload。目标既有 `.nomedia`/媒体可见性保持现状；不修改媒体扫描根标记。
7. 切根后：触发正常刷新（`App.notifyLocalDataChanged`/页面刷新/rescan 本地库；通过现有路径，不新增全局事件）。删除 active journal 只在写完最终报告并移入归档后；删除后持久屏障解除；源根已不在 roots/residual 过滤保护中（用户显式重新选择可作为新库）。当前 `settings[146]` 指向目标；设置页显示目标路径（`effectivePixivDownloadRoot` 读取）并刷新 tile。
8. `residualRoots` 持久化在 locations JSON 中（不另建文件）；`resolvePixivLibraryRoot` 不读该名单（只读 redirects），所以不改变路径解析；`rememberPixivLibrary` 在 merge 活跃/journal 存在时拒绝，只有用户之后显式把路径登记为库根时才移除同名 residual；`pixivRelocationSourceRoots` 与 `pixivLibraryRoots` 的 roots 清理由 cutover 完成：roots 不含源根；目标仅 canonicalTarget 自身加入（若不存在），不迁移/不接管任何目标别名或同 libraryId 副本。`HistoryTargetAliasRegistry` 不随 journal 删除/切根清空，保留到本进程结束（重启后旧页面不存在）；测试覆盖 M1 `hasPending` 不再发现源残留、设置页不提示旧根可搬、roots 列表无源根、alias 在进程内持续可解析。

### 8.5 封面 / 回收站 / 其他关联数据

- **目标封面**：每个成功项在目标 DB 行提交后 `registerDownloadedCoverForMerge`（目标根）并读回成功，才进入 `coverRegistered` 与源清理；按目标根封面 scope 关联；不改变源封面 owner scope；不 retire 源 scope（`_rebindDownloadRootCovers` 会 retire，因此绝不调用，`local_library_cover_owners.dart:211-231`）；目标既有作品封面不动；切根后正常 cover sync（目标 root 正常扫描）。封面登记/读回失败即项 `failed`、`targetCoverStatus=failed`、源不删、不切根；行已提交不回滚，只重试登记，不留 warning 成功口径。
- **回收站 / 已删除**：源/目标 `local_trash.db` 不修改、不读写 `relocatePaths`；预检若发现任一有效记录路径引用源/目标根或活动 folder → 阻塞等用户自己处理；`LocalTrashStore` 表结构不动。Pixiv folder 的回收站操作/`pixiv_folder_trash`/inactive folder 同样阻塞而非自动恢复。
- **媒体可见性**：中心 `.nomedia` 与 `DownloadMediaVisibility` 不修改（源/目标当前标记保持）；不为合并新增扫描/媒体通知；新目标 folder 在目标根下，天然沿用目标根的隐藏语义（若目标根有 `.nomedia`）；不调用 `applyRoot/forgetRoot/hideRoot/showRoot`。
- **其它数据**：历史仅按 §9 精确映射（由 `HistoryWriteBarrier` 串行化）；本地收藏/阅读器其他数据只读；`local_favorites`、`favorite` 目标不修改；下载队列/任务不迁移 target，也不被 gate 暂停/写队列；相关任务在预检先处理，gate 只阻断新入队/相关控制；本地库搜索/统计读取目标根正常后的数据；源根退出后其残留不出现在库列表/计数；导出/统计不再数源根残留，且导出在合并活跃时被 guard 拒绝（§10.4）。`image_favorites` 不修改，只读审计（§9.5）。
- **不自动改** `pixiv_operations`、`pixiv_download_naming` 模板/默认位置/设置等；不开新的设置槽位（仅使用现有 `settings[146]`）。

## 9. 本地阅读进度继承（`history.db`）

### 9.1 精确映射对象与旧/新 target 格式

- 旧 target 仅本地复合形式：`local_download::pixiv_folder::<sourceLibraryId>::<sourceFolderId>::<workId>`（由 `local_library_scan.dart:389` 的 `local_download::${source.id}::$rawId` 与 `PixivFolder.sourceId = 'pixiv_folder::$libraryId::$id'` 构成，`pixiv_library.dart:58-75`；`workId` 是 `pixiv<illustId>`）。新 target 为 `local_download::pixiv_folder::<targetLibraryId>::<targetFolderId>::<workId>`。
- 映射条目来源：仅最终分类为 `move` 的项（旧 target→新目标 folder 的 target）与 `duplicate` 项（旧 target→目标既有条目的 folder/target，由 §6.3 规范条目决定）；源同 ID 多个同内容重复项各自的旧 folder target 也映射到同一规范目标条目（其旧行/进度保留）。这些映射在切根提交时登记进进程内 `HistoryTargetAliasRegistry`（保留到本进程结束，§8.4-5b/§10.5）；之后旧 target 的异步写、保存、删除、导入都先解析 alias 到 `newTarget`。
- **不映射**：所有 `conflict` 项（旧复合记录原样保留，不改写不误绑；可能因源根退出而打不开旧本地路径，用户已接受并被告知；不登记 alias，切根后本进程内对这些旧 target 的写不落旧行/孤儿，写被拒绝并给可读失败）；`unprocessed`/`failed` 项（不误绑、不登记 alias；若之后续跑成功，下一轮历史阶段重新按最新状态映射）；任何非精确匹配旧 target 的行（`local_download::` 其它来源订、旧 `current_download` 等）都保留不动。
- **永不触碰**：在线裸 illustId（`history` target 不以 `local_download::pixiv_folder::` 开头，如 `pixiv_reading_data.dart:34` 的 `comic.id`）；`local_work::...` 本地作品引用；本地收藏表（`local_favorites.dart` 的 target 是裸 illustId 或 `local_work::`，`local_favorites.dart:494-518`，独立数据库 `local_favorite.db`/组库不打开写入）；在线收藏/在线历史其它表；`image_favorites`（见 §9.5）；`local_trash`。

### 9.2 精确 target 聚合与字段合并规则（确定性、幂等、可测）

**唯一筛选条件**：`target` 与本次映射的 `oldTarget` 或 `newTarget` **全串精确相等**；不检查 `type`、不按前缀猜。主库与副库都参与。真实本地扫描经 `ensureHistoryBeforeRead` 产生的本地复合行 type 为 `other(6)` 或 `sourceKey.hashCode`（§2）；type 8 只来自在线 Pixiv 裸 illustId（不属于本映射对象），所以 `type == HistoryType.pixiv(8)` 既不充分也不必要；禁止用它筛选、禁止把结果 type 强制改为 8。非本次映射 target 的任何行（其它 type/裸 illustId/local_work/local_download 别的来源）完全不改。

先按 `newTarget` 分组所有映射（同一 work 的多个旧 target 可能都指向它），一次性收集该组所有 `oldTarget` 行 + 已存在的 `newTarget` 行（来自主/副库），不得按映射逐条顺序应用导致结果依赖顺序。主键 `(target)` 保证每库每 target 至多一行，但跨库可重复。若某组**没有任何 oldTarget 行**（只有目标行或全无）：整组不动；若只有 oldTarget 行、没有 newTarget 行，仍按下述规则选主行并生成唯一新行。

1. **候选与主行**：候选 = 该组所有 oldTarget 行 + 所有既有 newTarget 行（所有实际存在的主/副库；同库不得重复）。选出一个“最近阅读位置主行”，顺序完全确定：
   1. `time` 最大（读取数据库原值；`saveReadHistory`/`addHistory` 均会更新 time，最近一次阅读/打开的记录最大）；
   2. 并列：`readEpisode.length` 最大（已读集合更完整）；
   3. 并列：`maxPage != null` 优先；
   4. 并列：`title/subtitle/cover` 非空字段数量多者优先；
   5. 并列：主库优先于副库；同一库内不会同 target 两行；再以 `target` 字符串稳定排序（仅兜底）。
   **不得用 `ep`/`page` 数值大小决定“较新”**：阅读器在第一页/最后一页会合法地把 ep/page 置 0（`comic_reading_page.dart:293-305`），0 可能是最新完成态，不是倒退；较新但 page 更小的主行也必须赢。
2. **进度字段（整组同源，不混行）**：`ep`、`page`、`maxPage` **原样取自主行**。`maxPage` 取主行值，不跨行取最大（不同记录可能是不同章节页数，取最大会制造错误总页数/进度跳跃）；主行为 null 就保留 null。旧行即使 page 更大也不覆盖较新主行；最新主行为 0 也保留 0。
3. **`readEpisode`**：取组内所有候选集合的**并集**。依据：`History.readEpisode` 是累计已读章节集合；阅读器加载时 `history?.readEpisode.add(logic.order)` 后每次 `saveReadHistory` 写完整集合（`comic_reading_page.dart:438`、`history.dart:634-647`），不是单次/区间；并集不丢已读章节且幂等。解析按 `History.fromRow`（`,` 分隔、空串为空集，`history.dart:206-221`）；非法整数/不可读行→历史阶段失败，不悄悄吞掉。落盘排序升序后 `join(',')`，空集为空串。
4. **`type`**：结果取主行原 `type.value`（正常本地行是 6 或 `sourceKey.hashCode`；若命中历史兼容种子/既有 newTarget 行，也可能是 8 或其它自定义 hash），**不改写为 8**。同 target 在主/副库或不同旧行出现不同 type 是允许的；只按 target 聚合，结果主行 type 唯一，其它非目标行 type 不触碰，不记 `historyTargetAnomaly`。若既有 newTarget 行的 type 非 8，同样按普通候选处理，不跳过、不判非 Pixiv。
5. **`time`**：结果 = 所有候选 `time` 的最大值；按第 1 步主行即具有最大 time，因此等于主行 time（不倒退最近活动）。不使用 `DateTime.now()` 造时间。
6. **title/subtitle/cover**：以主行为准；仅当主行为空串/缺失时，按第 1 步同一顺序取第一个非空值补全（只补元数据，不参与 ep/page/maxPage/type）。`target = newTarget`。其他字段（`type/ep/page/maxPage`）不做“空值补全”。
7. **写回**：从各候选所在库删除全部 oldTarget 行；最终仅在**主库**保存一条 newTarget 行；副库中该组 newTarget 重复行在确认主库已提交后删除（§9.3）。已有目标行若无 oldTarget 不动；存在 oldTarget 时合并结果写主库。若目标行有异常/解析失败或主库写入失败→该组不部分改，历史阶段失败、不切根（事务回滚/可重试）。
8. **幂等**：成功一次后旧 oldTarget 全部不存在，只剩主库一条 newTarget；再次应用该映射（或崩溃后重做）因无 oldTarget 行而整组不动，结果字节一致。即使重复运行在“主库已提交、副库未处理”的恢复窗口，重算时把主库 newTarget 与副库 oldTarget/重复行全量收集，按同一主行规则收敛为同一条（顺序无关）。`readEpisode` 并集不增；`ep/page/maxPage/type` 不再漂移。
9. **与其它表无关**：不读取/不写入 `local_favorites`、`image_favorites`、`local_trash`、非 history 表；`image_favorites` 只读审计。`addHistory`、`saveReadHistory`、`ensureForLocalRead`/`ensureHistoryBeforeRead`、`migrateLegacyTarget`、`readDataFromJson`、`remove`/`removeMany`/`clearHistory` 及 `HistoryManager.init()`（含 `_configureDatabase`/`_reconcileManagedHistoryStorage`）的并发与重定向由 §10.5 的 `HistoryWriteBarrier`/`HistoryTargetAliasRegistry` 处理（完整写入口封闭清单见 §10.4），不在此处靠 type 推断。

**选择理由（冻结）**：`readEpisode` 的真实语义是累计已读集合→并集正确；`ep/page/maxPage/type` 必须来自同一条“最近阅读位置主行”才不把“旧但已读章节多”的记录与“新但页码更后”的记录混成跳跃进度；`time` 最大与主行一致；type 原样保留兼容真实本地行。该规则完整、可复跑、无“按情况选”。

### 9.3 备份、主/副库事务与恢复

- **前置**：历史操作仅在 items 全部收敛、所有成功项源清理完成且 gate 持有后、切根前执行；历史库路径来自 `getManagedDataRoots()`（主=roots.first；副=roots[1] 的 `managedDataFilePath(root,'history.db')`，`history.dart:319-344`），不猜路径。**只等“在屏障取得前已开始、且自身不依赖合并完成”的普通在飞 `HistoryManager.init()` 完成**（不是所有 init；冷启动 pending 的无等待只读/惰性路径不等——见 §10.5），再由 merge 自有历史阶段用**自持专用 SQLite 连接/稳定句柄**打开实际存在的主/副 `history.db`（直接读写这两个文件，不依赖会被后续 `init()` 重开/`dispose()` 或冷启动只读句柄替换的 `HistoryManager` 旧句柄；`resumePixivLibraryMerge` 重新打开自己的专用连接，不依赖旧句柄；不等待任何以合并完成为前提的 init 路径）。实际 API 说明：`HistoryManager` 是工厂类，存在 `HistoryManager()` 工厂+cache、实例 getter `databases`（`history.dart:271-315`）与测试用 `HistoryManager.withDatabasesForTesting`；**不存在 `HistoryManager.instance`**，merge 不调用该不存在的 API；测试/读取可用 `HistoryManager()`/`withDatabasesForTesting`。**进入 history 阶段时先 `HistoryWriteBarrier.arm` 并 `acquireMergeWriter`（等待已入队普通异步写完成，阻止新写/拒绝删除），从备份前一直持有到 history 映射 + 切根提交成功并登记 alias 后才释放**（§8.4-5b）；详细顺序见 §10.5。merge 自己的事务使用内部 SQL 原语，不调用会再次等 barrier 的公共 `addHistory`/`saveReadHistory`，避免死锁。
- **先备份（失败不继续；不重复同名备份）**：对每个**实际存在**的 history DB（主库、副库）用一致性快照 `VACUUM INTO '<backupDir>/history-<key>-r<attempt>.db'`。`key` 由 `getManagedDataRoots()` 的稳定位置派生（`primary`、`secondary-1`、…）；`attempt` 从 1 开始递增，**每次选择不存在的文件名，永不覆盖旧备份/不重复同名**（SQL 字符串路径转义；不同库独立文件）。备份前对连接做 `PRAGMA wal_checkpoint(FULL)`（若 WAL）或按 sqlite3 支持方式确保包含最新提交。先写 journal `history.backups` 的 attempt 意图记录（`dbKey/fileName/attempt/backupComplete=false`）；`VACUUM INTO` 成功后关闭并只读打开备份校验 `PRAGMA integrity_check` 可读、表/schema 与源一致，再计算文件大小与 sha256，**全部成功后才写 `backupComplete=true`、`size`、`sha256`、`sourceDbPath`、`createdAt`** 并记录 `history.activeBackupByDbKey`。若 `VACUUM INTO`/校验/哈希失败 → 该次 `backupComplete=false`、停止历史阶段并写报告，**不做任何 history 写入**，旧备份不删。备份放 `App.dataPath/pixiv_library_merge/history-backups/<mergeId>/`，不自动删除；报告给出恢复位置说明（人工）。
- **恢复/重试时复用备份**：按 `history.activeBackupByDbKey`/`history.backups` 逐个检查：若某条 `backupComplete=true` 的文件仍存在、`size` 与 `sha256` 重新计算均匹配且备份可只读打开 → **直接复用、跳过该库的 `VACUUM INTO`**（记录 `reusedBackupFile`，不生成新同名文件）。缺失、大小/哈希不匹配、`backupComplete=false`、无法读取 → 在**新的 attempt 唯一文件名**（递增 attempt 或 UUID，选择不存在的路径）另存完整备份，旧文件与旧 journal 条目保留，绝不覆盖/删除；若无法写入新备份 → 停止历史阶段、不做任何 history 写入、不切根。备份成功但主库提交前崩溃的恢复即走本段：原备份仍有效 → 复用后继续主库事务，不重复备份失败。恢复重试前不清任何备份。
- **写入事务（按库分阶段，不伪称跨库原子）**：
  1. journal `historyIntended`（映射表、备份摘要、每库步骤状态）。
  2. **主库事务**：`BEGIN IMMEDIATE`；对每个映射执行 §9.2 合并的 upsert（`INSERT INTO history(target,title,subtitle,cover,time,type,ep,page,readEpisode,max_page) VALUES(?,...) ON CONFLICT(target) DO UPDATE SET ...`）；删除主库中 oldTarget 行；`COMMIT`；journal `historyPrimaryApplied`（校验行数/摘要）。崩溃在事务未提交 SQLite 自动回滚；提交后崩溃由恢复幂等重做。
  3. **副库事务**（若副库存在）：删除映射涉及的旧 oldTarget 行；删除与主库重复的 newTarget 行（主库已提交才执行）；`COMMIT`；journal `historySecondaryApplied`。若副库 DB 不在（原本不存在）直接标 skipped；不创建副库。
  4. **校验/收敛**：按映射重读主/副库：主库 newTarget 存在、字段等于预期合并结果；副库无 oldTarget/newTarget 行；不行则按当前数据从备份恢复方案人工/重试（不静默继续切根）；journal `historyDone`。
   - 跨库不是单事务；中断时：主库可能已提交而副库未处理 → 恢复重读合并规则幂等重做（候选含主库已合并 newTarget 与副库旧行；并集/最近主行规则在幂等后一致，见 §9.2-8）；副库已删但 journal 未记 → 重读无副库旧行、主库 newTarget 与预期一致→标完成。绝不先删副库源行而主库目标未提交：只有确认主库已提交后才处理副库删除。
- 任何历史阶段失败：写入/更新部分报告 `partial`，journal 保留，**不切根**（当前仍源根；已成功迁移项留在目标不回滚）；恢复 `resumePixivLibraryMerge` 从 history 阶段继续（新进程按 §10.5 只等在屏障取得前已开始且不依赖合并完成的普通 init，不等待冷启动 pending 的只读/惰性路径；始终重新打开自己的专用可写连接，复用有效备份，缺失/不匹配才新 attempt）；若无法完成，备份在 journal 指向位置可供人工恢复；重试前不清任何备份。**HistoryWriteBarrier 的 writer 只在 history 全部校验通过且 cutover 提交成功（settings 写入并复核、journal `cutoverDone`）后，先注册 `HistoryTargetAliasRegistry` 再释放**（释放时按 §10.5 处理排队旧 target 写）；失败/停止时保留 journal 与 barrier 阻断普通历史写，普通非相关用户在被讨论的安全恢复流程完成前等待，不允许绕过。
- 非目标表/行只读：`image_favorites` 不写（§9.5）；其它历史 types 不动；本地收藏 DB 不打开写。

### 9.4 未映射 / 孤立 / 冲突行保留与报告

- 旧复合 target 行若不在 `historyMappings`（冲突项、未处理项、源非 Pixiv 行、找不到的旧 target）：**原样保留**在原 DB，不删除、不改写，不误改到目标条目、不登记 alias；报告 `history` 段列出 `unmappedOldTargets`（target、原因/状态）计数，并在 UI 说明这些旧本地阅读记录未继承、可能无法打开，原路径/原因见合并报告。切根后本进程内对被合并源的未映射旧 target 的写/删被拒绝并按可读失败提示，不落旧行/孤儿（§10.5）；原行保持不动。
- 目标已有新复合 target 行但无对应源行：不动（不删目标既有记录）。
- 源行存在但对应项最终 failed/unprocessed：原样保留，不迁移；若之后续跑成功（再进入 history 阶段）重新按映射处理。
- 孤立行/其他来源类型：不统计为错误、不删除；报告计数。历史备份位置、DB 主/副数量、每类计数与耗时写入报告；不把 `history.db` 全库改写。

### 9.5 `image_favorites` 与其它表验证项（P1 审计，不盲改）

- `history.image_favorites` 现有 schema 为 `(id,title,cover,ep,page,other, PRIMARY KEY(id,ep,page))`（`history.dart:400-410`）；其 `id` 是否可能存 Pixiv 本地复合 target，本次调研未核实、本计划不假定。
- P0：**不修改** `image_favorites`（只读，不作历史映射写入对象）；执行阶段新增只读审计：在备份前后统计 `image_favorites` 中 `id` 等于任一 oldTarget / newTarget 的行数，写入报告 `imageFavoritesAudit`；全库历史测试断言该表字节/行不变；若自动化或实际数据发现确实保存本地复合 target（需验证），不得在 P0 偷改：登记 `交接待办.md` 风险/后续项与专项修复计划（同主题小新增按规范走新计划/回写），保留旧表不受损。该验证项在回写区明确「未发现/发现 N 行/是否扩展」。
- 其他关联表（如 `history` 的其它目标形态、online 收藏、`local_favorite_groups`）不在本计划写入范围，自动化测试确认映射执行后这些 DB/表哈希/行不变；新发现按同样方式登记。

## 10. 写闸门与并发安全

### 10.1 Gate 组成与生命周期

新增 `PixivLibraryMergeGate`（`pixiv_library_merge_gate.dart`）：

- **内存态**：单实例，`isHeld`/`lease`；在任何 `await` 前同步置位，阻断相关新入队/新迁移/新合并；同一时刻仅一个 merge（M4 锁同样拒绝并发）。拒绝/等待必须按路径或任务相关性判定（§10.4），不能误伤不相干普通下载。
- **持久态**：`journal.json` 存在即“合并未完成”，即使进程重启/内存锁丢失也生效（启动注册 checkpoint + `hasPendingPixivLibraryMerge` 读文件存在性）。journal 带 `guards`（见 §11.1）；损坏/不可读时对**所有 Pixiv 根写操作**保守阻塞并提示人工处理（不删 journal），不声明对无关普通下载根的原子拦截。`hasPendingPixivRootMove`/M2 等原有屏障必须与 merge 判断**合取**，不是互相覆盖。
- **启动安装（P0，解除 S4；GUI 与 headless 共用）**：`PixivLibraryMergeGate.installAtStartup()` 在**两个生产入口**的 `await App.init(...)` 之后、任何 `appdata.readEssentialData()`/`initializeCoverLifecycle`/`_initializeOnlineFoundation`/`checkDownloadPathOnStartup`/根读写/UI 之前无条件调用：① GUI `main.dart::_initializeApplication()`（`main.dart:168-204`）；② headless `--server` 分支 `main.dart::_runHeadlessServer()`（`main.dart:73-90`，同样 `App.init → readEssentialData → initializeCoverLifecycle → _initializeOnlineFoundation`，不能漏）。它只读 `App.dataPath/pixiv_library_merge/journal.json`（不存在也安装），设置 `PixivLibrary.rootWriteBlocked` 组合判断并记录 `startupPending/corrupt`；**无条件注册 `PixivLibraryMergeCheckpoint`**（`hasPending` 只读 journal，不依赖 settings，不自动 resume）；`registerMigrationCheckpoints()` 中既有 M1/M2/M3 checkpoint 的注册仍按原约束在 `appdata.readEssentialData()` 后调用（其 hasPending 依赖 effective root/settings），不改变其时机/行为；合并 checkpoint 由启动安装先注册，`registerMigrationCheckpoints()` 可幂等重复注册同 kind。`_checkRootWritable` 在 `rootWriteBlocked == null`（生产未安装）时直接抛“Pixiv 根写屏障未安装，拒绝写入”，**默认 fail-closed**；既有单测大多由 `test/flutter_test_config.dart::testExecutable` **集中安装显式测试 allow guard**（等价测试 provider 允许既有根写；生产代码绝不安装 allow-all）；**但显式把 provider 置 null 的旧测试（至少 `pixiv_library_maintenance_test.dart:23/30/373`、`pixiv_root_recovery_test.dart:70`）会覆盖集中 guard，须按 §13.2 H 改为显式 allow guard 的安装/恢复（不再用 null、不泄漏 null）；执行前 grep `rootWriteBlocked\s*=\s*null` 找全同类旧测试**；专项 `pixiv_library_merge_gate_test.dart` 保留故意清空/reset provider → `exclusive`/写被拒、`finally` 恢复 allow guard（非 null）的用例，验证“未安装即拒”。locations 的 `_configureWriteBarrier()` 后续调用必须调用同一组合器（M2 判断 + merge 判断），不能把启动安装的 merge 判断覆盖掉。
- **`acquirePixivLibraryMergeLease({from,to,resuming:false})` 顺序**：
  1. 若已有 lease/相关迁移任务/M2 journal/M4 锁 → 拒绝（不能并发）；若 `resuming`，先校验存在合法 merge journal 且计划目标/源与传入一致；新建时要求无 merge journal。`MigrationTaskController.instance` 的相关任务判定见 §5.4/§10.2。
  2. **先同步装 admission 拦截**：在任意 `await` 前设置 merge active + **admission 标志**（只阻断相关新入队/新控制/相关调度/新合并；**不阻断既有已准入写者的写盘/保存队列，不阻断无关普通任务**；返回租约持有自身 token）；此后相关新 enqueue/新合并/新控制被拒。还没有写 journal 时失败要释放该 admission 标志；不能先 await 再装标志。
  3. **在线队列 fence（P-M1，两阶段栅栏、无 pause/no-save）**：调用 `OnlineDownloadManager.instance.acquirePixivLibraryMergeFence()`，按两阶段执行。**(i) admission 阶段**：入口同步确定相关性并置 admission 标志（只阻断相关新入队/新控制/相关调度），同步检查当前相关 `_activeRun` 与相关未完成任务快照 —— 若已有相关 `_activeRun` 或相关未完成任务（`!completed`，含 active/paused/error/cancelled 可恢复）→ **立即中止**，只清本 fence 自有 admission 标志，不改任务状态、不 pause、不等待其完成、fence 自身无副作用；若没有上述任务，仅有在途队列加载、`_chapterEnqueueTail`、`_queueSaveTail`/队列尾写、普通保存需要收尾 → **等待这些 tail 正常收尾，期间允许既有写者正常写盘/保存队列，不启用 hold-state 写拒绝**（`_runPixivTask` finally 的 `_saveQueue()`、`_enqueueChapters` 的 `_saveQueue(requireSuccess:true)` 都须正常完成，不得因 fence 拒绝被打成 `task.error` 或回滚）。**(ii) 升级阶段**：tail 收尾后，在**一个同步临界段（其间不得 await）**重检相关未完成任务/相关 `_activeRun`/相关 enqueue/save 在飞：无则原子升级到 hold 状态（此时才启用**按路径/任务/条目相关性限定**的拒绝门：`_upsertDownloadRecord`/`_openDownloadDb` 写路径/目录改名/封面/扫描等只对命中源/目标根（含子路径）或相关任务的入口拒绝，根外/无关普通任务照常；**`_saveQueueNow` 不整体拒绝**——全局在线队列串行写必须允许无关任务正常保存，仅当写会改变相关任务的队列条目或相关状态时拒绝：对序列化队列中相关任务条目与 hold 锁定快照做差异校验，byte/状态有差异即拒，无关条目变化允许；admission/hold 下相关任务已被禁止操作，其条目应保持锁定快照；才创建 journal/lease）；若重检发现相关任务 → 回滚 admission 标志中止，不改任务/队列。**不调用 `pauseAll`，不调用 `_saveQueue`/`_saveQueueNow`，不改任何任务 `paused/completed/cancelled`，不写 queue 文件、不 saveQueue**。**释放只清自有状态**（admission/hold/lease），不调用 `pauseAll`/`saveQueue`、不改任务状态/target；无关普通任务继续运行。若队列加载/解析失败 → 中止并报告，绝不破坏/重写 queue 文件。**“成功时队列文件字节与任务状态与 entry 前完全一致”仅在静止夹具（无外部写者/无关在飞任务）验证**；存在无关任务完成/保存时 queue 文件可能被其正常改写，不承诺全局字节不变（只断言 fence 自身未写队列）。
  4. **Scan/Cover barrier writer**：`PixivLibraryMergeBarrier.runExclusive` 等待进行中的扫描/封面同步 reader 完成并阻止新 reader（reader 等待 writer 释放；journal 存在但无活跃 writer（已停止）时 reader 跳过被合并 roots，不发布部分结果）；merge 内部显式封面登记使用 merge-owner 路径，不经过会自等待的公共 reader。保证预检/复制期间源/目标文件不被扫描器/封面维护并发读写（读结果不陈旧，封面 owner 不抢写）。
  5. **根锁**：固定顺序 source → target，用 merge-owner 能力调用根 exclusive（`maintainAfter:false`）；`allowRootMigration:true` **只绕过 M2 屏障，不绕过 merge 屏障**；merge-owner 能力只对本次 source/target + gate lease 有效，不能外借，不允许其他调用通过传 `allowRootMigration:true` 进入。其他 `PixivLibrary.exclusive` 操作（folder mutations/维护/lease）一律被 merge 拒或按既有等待机制处理。覆盖 `PixivLibrary` 内部 folder 操作/租约维护；非 exclusive 写者由 §10.4 封闭清单拦截。
  6. **锁内权威重检**：只读预检 + 指纹比较（§5.5）；发现阻塞/差异→释放本次内存/tail/根锁，**不写 journal、不写 queue、不 pause 任务**。
  7. 新建 merge：生成 `mergeId`/folderId 等，原子写 `journal.json`（`phase=prepared`，含 `guards`/`targetWritesStarted=false`/history barrier 信息）；**journal 落盘后、执行 probe 前先持久化 `targetWritesStarted=true`**（创建 probe/staging 即属于目标侧持久写入，已越出放弃窗口），随后执行 probe（§5.6）；probe 失败只停止/更新 report 并保留 journal（`canAbandon=false`，不再可放弃；修复空间/权限后显式恢复），不能自动删 journal/回滚。成功进入 folders/items。若崩溃在 journal 建立后、probe 前：`targetWritesStarted==false` 且无 probe/staging（见 §11.8 放弃窗口）；probe 开始后则越窗。journal 持久存在时重启由持久屏障接管；恢复入口重新 acquire（`resuming:true`），不自动运行。
- **释放/降级**：
   - 成功完成：写最终报告/归档；cutover 提交成功并登记 `HistoryTargetAliasRegistry` 后，按 §10.5 在 history+cutover 完成后释放 `HistoryWriteBarrier`（drains 已排队旧 target 写，让已排队写按 alias 生效）→ 删除 active journal（先删再放锁，避免窗口）→ 释放根锁/barrier writer/fence/内存标志。**不调用 resume/pauseAll，不写队列，不改任务状态**；成功前已完成的任务保持原样，相关未完成任务在预检就被拒。若之后用户新发任务由正常入口处理。
   - 失败/停止：保留 journal（若已写入）；释放本次根锁/scan writer/fence/内存标志（fence 释放只清自有 admission/hold 状态，不写队列、不改任务状态/target，不调用 pauseAll/saveQueue），但持久 barrier 由 journal 继续阻塞。成功项不回滚、源/目标不自动删除。历史阶段已进入且失败时 barrier writer/队列保留到恢复完成（§10.5），普通非相关写入按 barrier 规则等待；停止若在 history 开始前则不 arm，历史阶段进入后不再接受停止打断；已停止不自动继续。
   - 崩溃/强杀：内存锁消失；journal 仍使启动组合屏障、下载/队列写入口、扫描/封面、历史删除/写入/初始化（`HistoryManager.init()` 等待/复用不重开活动句柄）、M1/M2/M4 入口等按 §10.4 拒绝/等待/跳过；启动 checkpoint + `startupHome` 恢复提示显示，用户可查看报告/显式继续。不得在 journal 残留时允许正常写入/扫描污染；不自动 resume。
- **持久屏障接入点**（全部必须做，测试逐个伪造断言）：
  - `pixiv_library_locations.dart`：屏障组合只加不减，详见上；`relocatePixivLibrary`/`resumePixivRootMove`/`rememberPixivLibrary` 入口拒绝；`applyPixivMergeRootCutover` 仅 merge 核心 token 调用；`pixivRelocationSourceRoots` 过滤由 `pixiv_download_root.dart` 执行，locations 仅提供 helper。
  - `pixiv_library.dart`：fail-closed provider + merge-owner 能力与 `allowRootMigration` 分离（§4.3）；维护也必须经 merge 屏障（传 allow 也不能绕）。
  - `pixiv_library_maintenance.dart`：既有 `rootWriteBlocked` 阻断维护，返回 deferred；无需新 kind；补测试确认合并期间维护推迟（不动现有枚举/reason）。
  - M1/M2/M4 入口：`migratePixivDownloadEntries`、`PixivLegacyMigrationCheckpoint.resume`、`relocatePixivLibrary`、`resumePixivRootMove`、`acquireDownloadMigration`、`rememberPixivLibrary` 全部在任何副作用前拒绝；M1/M2 pending 检测保持自己的工作，residual 仅滤 M1 候选。
  - **所有其它权威写入口以 §10.4 的封闭清单为准（不是“执行时再枚举”）**。扫描/封面/历史（含 `HistoryManager.init()`、`_configureDatabase`、`_reconcileManagedHistoryStorage` 及自动初始化/恢复调用方）/队列/回收站/导出/Venera/本地服务等按表中符号逐个接入并测试；未列入但实际发现的同类入口在执行前先补计划并复审，不得静默绕过。
  - 外部进程/用户手动改文件：非本应用可控制；通过复制前/源隔离前/发布前 manifest/内容哈希重校验和独占创建失败检测。文件形态不会被 `File.rename` 覆盖；目录形态外部创建非空目录/文件会让 rename 失败。**POSIX 外部把目标路径在检查后创建为空目录的竞态可被 Dart `Directory.rename` 替换，属已知限制**（§15）；不声称对所有外部对象提供原子不覆盖保证。应用内用户/任务写入通过 gate 与清单无内部竞态。

### 10.2 队列、根迁移与并发 UI

- 合并不自动迁移队列目标；**仅与源/目标根、libraryId/folder、根内临时输出或共用根/影响源目标的队列状态相关的未完成任务**（含 paused/error/cancelled，cancelled 需保留可恢复标志的也包含）预检阻塞等用户处理；不相干普通下载任务（目标根/libraryId/folder/根内临时输出完全不相交、不共用根、不影响源/目标资料）可继续。**不能仅因共享全局 `download_queue.json` 判相关**。`download_queue.json` 不写新 target；不调用 M4 重新指向逻辑。
- 合并 start 的 queue fence 按 §10.1 **两阶段**执行：admission 只阻断相关新入队/控制/调度；入口同步发现相关 activeRun/未完成任务即无副作用中止（不 pause、不改状态、不等待其完成）；只有已在途加载/队列尾写/普通保存才等待正常收尾（不启用 hold 写拒绝）；tail 后在同步临界段重检并原子升级 hold；**不触碰任何任务状态、不暂停、不写/保存队列**，释放只清自有状态、无关普通任务继续。不是 M4 的 pause-all/save 逻辑。测试注入并发入队必须发生在 entry 前/同步拦截窗口，验证中止回滚无副作用：**静止夹具**下任务状态集合与 queue 文件字节逐一相等；有无关任务在飞时只断言 fence 未写队列、相关任务未被改成 error/paused，不承诺全局字节不变。hold 后 `_saveQueueNow` 仍允许无关任务正常保存队列（逐相关条目守卫，不 blanket 拒），仅相关条目/根内写被拒；无关新任务可继续入队。
- 合并期间用户打开下载页：相关新入队/继续/重试/暂停恢复/取消/移除/清空等会改任务状态或队列文件的入口由 `_pixivLibraryMergeLocked`/gate 拒绝并提示“Pixiv 库正在合并，请先完成或停止合并”；**由应用自己拒绝，不调用 pauseAll，不禁用无关普通任务**。执行完成/停止释放后恢复原控制，不自动 resume。
- M2/M1 入口在 merge active/journal 时拒绝并提示；M2/M1 各自 `pending` 检测保持自己的工作，合并的 `residualRoots` 只影响 M1 候选列表，不删 M1 journal/文件。
- 当前根在合并中途（journal 存在）的显示：`effectivePixivDownloadRoot()` 仍读到源根（直到 cutover 写 settings），但扫描被跳过、写被阻断；UI 设置页/合并页显示“合并未完成，当前源根待切换”；恢复完成后显示目标根。cutover 后 settings 已写、journal 尚存短暂窗口保持阻塞，直到 journal 删除再正常扫描。

### 10.3 Android 写探针与权限（防污染）

- 预检阶段及合并页开始前绝不调用 `ensureWritableDownloadDestination` 或 `probeWritableDirectory`（它们可能写盘/创建目录，`internal_directory_browser.dart:651-694, 727-816`）——只读预检只读文件/DB/权限状态，不申请写权限/不写探针。真实写权限只能由 gate 锁内、journal 建立后统一执行 `.pixiv_merge_probe_<mergeId>` 验证；**执行 probe 前必须先持久化 `targetWritesStarted=true`**（创建 probe 即属于目标侧持久写入，已越出放弃窗口）；探针用独占创建自有文件，不覆盖任何已有对象。不新增平台代码，失败提示复用现有权限 gate 文案。
- 探针文件属于本 merge 的 `ownedProbes`（journal 记录绝对路径）；预检无探针，执行/恢复读取目标清单时排除 journal 已拥有的探针；不在目标 DB 写任何行；探测失败/清理失败报告并阻止发布（清理失败时留下路径，标为 ownedResidual 而非成功）。probe 创建后 `canAbandon=false`；恢复/停止路径可清理 journal 可证归属的 probe 本身，但不得改变目标既有内容（不是放弃窗口的清理）。
- 结束后成功/失败报告均列出仍残留的 merge 自有探针/staging/隔离路径（若有），不把它们误标为成功；恢复只清理 journal 可证归属的自有对象。未知 `.picakeep_write_probe_*` 是既有其他功能产物，不视为 merge 所有（不删）。

### 10.4 写入口封闭清单（P0-B；以本轮 grep 的实际符号为准）

统一接口：`PixivLibraryMergeGate.ensureWritersAllowed(path, {operation})` 同步抛出 `PixivLibraryMergeBlocked`（`R`=拒绝）；`waitUntilWritersAllowed(path)` 返回 Future（`W`=等待）；`S`=跳过/不发布缓存（不是成功）；`B`=仅本次 merge-owner token 允许穿越（外部调用无法传）。所有判断按规范绝对路径 `p.equals/p.isWithin` 且 Windows 大小写折叠；`guards` 从 journal 持久读取。**下表列出本轮核对的既有权威写入口（含历史 `init`/初始化写表/搬移删行等全部已知入口），全部要改并测试，不接受执行阶段再枚举。** 执行时若发现表外新入口，必须先补入本计划并 G2 复审后才能执行；不再使用“历史写入口全部已列”之类的笼统封闭声明（以本表具体符号为准）。

| 文件:符号/入口 | 守卫点 | 行为 | 测试（§13.2 对应组） |
|---|---|---|---|
| `pixiv_library.dart::_checkRootWritable`、`exclusive`、`createFolder`/`rename`/`transfer`/`createBatch`/`resume`/`removeFolder`/`restoreFolder` | 每个写操作进入 exclusive 前；provider null fail-closed；merge 判断不受 `allowRootMigration` 绕过 | R（仅 merge token B） | C-未安装/直接 exclusive、C-维护 allow 仍拒 |
| `pixiv_folders_page.dart` 的创建/改名/删除/转移调用（`library.createFolder`/`rename`/`removeFolder`/`_runTransfers` 的 `transfer`） | 经上述 `PixivLibrary.exclusive` 统一拦截，不新增文件写 | R（错误提示，不产生部分目录/行） | C-页面入口 |
| `pixiv_library_locations.dart::relocatePixivLibrary`/`resumePixivRootMove`/`rememberPixivLibrary`；`applyPixivMergeRootCutover` | 入口在任何写前；cutover 只允许 merge token | R（cutover B） | C-M2/M1/M4 拒绝、D-cutover 权限 |
| `pixiv_download_migration.dart::migratePixivDownloadEntries`、`PixivLegacyMigrationCheckpoint.resume` | 入口与所有写入前 | R | C-M1 入口 |
| `pixiv_library_maintenance.dart::PixivLibraryMaintenance.maintain`（经 `PixivLibrary.exclusive` + 既有 rootWriteBlocked） | 入口 | R/deferred（不压缩、不写） | C-维护 deferred |
| `download.dart::_DownloadDb._addToDb`（:999）、`upsertDbRecordOnly`（:572）、`_deleteFromDb`（:1074）；`DownloadManager.delete`/`deletePermanentlyByIds`/`deleteEpisode`/`deleteDbRecordOnly`/`upsertDbRecordOnly`；`_persistDownloadRootSetting` | 三个 SQL 写核与公共入口副作用前；设置写入前 | R | C-download 入口、D-ENOSPC |
| `trash_delete.dart::deleteItem`/`forceDeletePermanently`/`permanentlyDeleteTrashItem`/`updateSourceDbRowMetadata`，及内部 `_removeSourceDbRecord`/`_mutateSourceDbFile` | 解析到来源/目标路径后、写文件/DB/回收站前 | R（回收站记录也不新增/不改） | C-trash 删除、C-回收站清空 |
| `trash_restore.dart::restoreLocalItem`/`_restoreStoredLocalItem`/`_restoreSourceDbRecord` | 写文件/DB/删除回收站记录前 | R（回收站记录保留） | C-trash 恢复 |
| `local_library_page.dart::_deleteSelectedItems`/`_runDeleteOperation`、`local_comic_detail_page.dart` 删除/章节删除、`download_page.dart::deleteEpisode`、`download_page_logic_actions.dart` 删除 | 调用链最终经 `TrashManager.deleteItem`/`DownloadManager.deleteEpisode`；页面不自行绕过 | R（同一错误反馈，不删） | C-页面删除链 |
| `download_export/download_export_core.dart::DownloadExportService.exportAndDeliver`（及 `_exportManifest`/`_exportZip`） | 写导出临时/交付文件前按 source 文件/根与 sink 目标检查 | R（命中源/目标根） | C-导出拒绝 |
| `local_library_static.dart::_rescanManagedDownloadSource`（`insert or replace into download`） | 写 download 行前 | R/S（不补录） | C-扫描补录 |
| `local_library_manager_settings.dart::setConfiguredLocalComicPaths`/`addConfiguredLocalComicPath`/`removeConfiguredLocalComicPath`/`setCollectionShellEnabledForLocalComicPath`/`invalidateNoCoverSentinels` | 写 settings/retire scope/清缓存前 | R（涉及源/目标 scope） | C-本地库设置 |
| `local_library.dart::_LocalLibrarySourceCache.save`、`_writeDatabaseSnapshot`、`_persistManagedDownloadCoverPath`、`_stageCover` | 写入/发布源/目标相关缓存前 | S（冻结期不写/不发布，读取可继续） | C-缓存/封面 |
| `local_library_cover_owners.dart::synchronizeCoverOwners`/`_synchronizeCoverOwners`/`synchronizeTrashCoverOwners`/`registerDownloadedCover`/`rebindVerifiedCoverRoot`/`preserveDownloadRootCovers`/`_retireConfiguredCoverRoots` | 公共入口按 owner scope 检查；merge 登记走新 `registerDownloadedCoverForMerge`（B） | S/R（不 retire、不改源 owner）；内部 B | C-封面登记失败/读回、D-cover |
| `cover_cache.dart::prepareLocalDerivative`/`prepareLocalDerivativePublisher`/`preserveBeforeDelete`/`_deleteEntity` | 仅 owner scope 归属源/目标时检查；其他 scope 放行 | S（不写/不删缓存）；内部 B | C-封面缓存 |
| `image_pipeline/derived_image_store.dart::put`/`clear`/`scheduleMaintenance` | 路径/索引归属源/目标或全局清理会碰它们时 | S（不删派生图，权威源不动） | C-派生图 |
| `local_library_scan.dart::_refreshInternal`/`rescan`/`_buildSources`/`_scanDownloadSource` | 扫描发布前；writer 时等待、stopped 时跳过被合并 roots | W/S（不发布部分结果） | C-扫描 barrier |
| `online_download_manager.dart::_enqueueChapters`/`_enqueueSingleGallery`/`_enqueuePixiv`/`_enqueueJs` 及 public `enqueue*`；`_scheduleNext`/`_runTask` | 新入队/调度前按任务根/类型相关性；已排队未完成任务预检先拒绝 | R（相关）；无关普通任务放行 | C-入队/调度、C-无关任务 |
| `online_download_manager.dart::pauseAll`/`pauseOne`/`pauseSource`/`resumeOne`/`resumeAll`/`cancel`/`cancelAll`/`removeAll`/`retry`/`clearFinished`/`moveToFront` | 控制操作会改任务状态/队列文件时按是否影响相关任务；`pauseAll` 等由应用拒绝而非被调用 | R（相关任务；应用绝不主动 pause） | C-fence 无 pause/save |
| `online_download_manager.dart::_saveQueueNow`/`_saveQueue`/`_queueSaveTail`；`_upsertDownloadRecord`；`_openDownloadDb` 的写路径；`fixDirectoryNames`；`acquireDownloadMigration`；`acquirePixivLibraryMergeFence` | hold 拒绝门按路径/任务/条目相关性限定：**`_saveQueueNow` 不整体拒绝**（全局串行队列写允许无关任务保存；只当写会改动相关任务队列条目/相关状态时拒绝，可比较待写条目与 hold 锁定快照，相关条目须保持 byte/状态不变）；`_upsertDownloadRecord`/`_openDownloadDb` 写路径/目录改名仅命中源/目标根（含子路径）或相关任务时拒，根外/无关正常；fence 两阶段见 §10.1：admission 阶段不拒既有写者，tail 期间允许正常写盘/保存，同步临界内升级 hold；重检命中相关任务→回滚 admission 中止 | 相关条目 R（逐条守卫）；无关队列保存/根外写放行；fence：admission 阻断相关新入队/控制/调度、tail W 后同步升级/中止；**无 pause、无主动 saveQueue、不改任务状态** | C-两阶段 fence、C-并发入队/activeRun 中止、C-hold 无关任务保存/入队成功、C-相关条目 byte 不变、D-fixDirectoryNames |
| `history.dart::addHistory`/`saveReadHistory`/`ensureForLocalRead`（及 async guarded `migrateLegacyTarget` 包装）、`readDataFromJson`、`ensureHistoryBeforeRead`（经前者） | §10.5 barrier：普通异步写等待；取得许可后沿 alias 链解析 `HistoryTargetAliasRegistry` 到最终 target（A→B→C；带环/深度保护）；旧页 save 按并集合并；非映射保持；非 alias 的源旧 target 拒绝不写旧孤儿 | W（不丢）；删除 R | C-H 队列写重映射、F-history |
| `history.dart::remove`/`removeMany`/`clearHistory`；`history_page.dart` 清空/批量删除；`base.dart::appdata.history.clearHistory()` | 同步删除方法内检查；merge/journal 存在→拒绝；合并完成后有 alias 也解析到 newTarget 再删（避免删旧孤儿）；UI 捕获 `HistoryWriteBlocked` 并提示 | R（异常 + 用户提示，绝不删行） | C-H 删除拒绝、G-UI 提示 |
| `history.dart::HistoryManager.init`（`history.dart:317-360`）/`_configureDatabase`（`:374-411`）/`_reconcileManagedHistoryStorage`（`:506-548`）及自动初始化调用方 `cover_startup.dart:62`、`pages/settings/app_settings.dart:245`、`server/managed_data_root_resolver.dart:270`、headless/warm 入口 `main.dart:90,266-269,286-292` | **显式状态分支**：**冷启动 pending（merge journal pending/未完成，且本管理器尚无已初始化连接、普通 init 未开始）** → 无等待只读/惰性建立路径（只读句柄供读取、快速返回；不等待合并/barrier、不写库、不建表/ALTER/reconcile；不创建不存在的库文件）；**已有普通 init 在飞或已初始化状态且 merge writer 持锁** → 等待/复用该状态，不重开/不释放活动主副库句柄、不建表/ALTER/搬移删除行（绝不并发 dispose）；merge 历史阶段只等在屏障取得前已开始且不依赖合并完成的普通在飞 init 后取 writer，用自持专用连接；resume 不依赖可被 init 替换的旧句柄；冷启动只读态在 barrier idle 后升级可写（不阻塞 resume） | 冷启动 pending：R（读取，不写/不 DDL/reconcile，不等待合并）；普通在飞/已初始化：W（等待/复用，不写/不 dispose）；merge 历史阶段 B（自有连接） | F-init 冷启动互等、F-init 等待/复用、F-专用连接恢复、C-新 guard 与 init 兼容 |
| `venera_import_staging.dart::VeneraImportStaging.build`（写 download/marks） | 根写前 | R（命中源/目标根） | C-Venera |
| `venera_match_writer.dart::VeneraMatchWriter.writeDownload`（`_writeDownloadOnce` UPDATE） | 写前 | R（返回 failure） | C-Venera |
| `venera_move.dart::VeneraMoveEngine.moveById`/`moveEntry`/`moveAll` | 扫描/移动/删行前 | R | C-Venera |
| `server_app_util.dart::_deleteManagedDownloadDbRow`（DELETE） | 打开 DB/删除前 | R | C-本地服务 |

**说明**：`pixiv_folders_page`、`local_library_page`、`local_comic_detail_page`、`download_page`、`download_page_logic_actions` 不新增自己的写逻辑；它们必须经上表底层入口，因此无需修改页面也能被门禁。若某个实际调用链未经过表中符号，执行前必须先补计划并复审，不能假定已拦截。`LocalTrashStore` 内部低层 `_save` 只在已经过 `TrashManager` 的入口路径调用，不作为独立公开入口；不得绕过它直接改 trash。

### 10.5 `HistoryWriteBarrier`（P-M2 具体方案）

新增 `pixiv_library_merge_history_barrier.dart`，包含 `HistoryWriteBarrier`（单例、可注入测试实例）与进程内 `HistoryTargetAliasRegistry`（oldTarget→newTarget）：

- **状态**：`idle` →（进入 history 阶段前）`armed` → `writerHeld` → `draining` → `idle`。`armed` 前普通历史异步写照常执行（历史阶段稍后取得 writer 时先等它们完成再备份）；`armed` 后所有普通异步写排队等待、同步删除类在任何 merge active/journal 存在期间直接拒绝。进入 history 阶段时先等**在屏障取得前已开始且自身不依赖合并完成**的普通在飞 `HistoryManager.init()` 完成（**不等待冷启动 pending 的只读/惰性路径**，§10.5 e），再在备份前调用 `arm(mergeId, oldToNewMappings, blockedOldTargets)`，再 `acquireMergeWriter()`：等待已进入的普通写结束，取得唯一 writer；**writer 一直持有到 cutover 提交成功（settings 写并复核、journal `cutoverDone`）并完成 alias 登记之后**（不是到 history 事务提交就放）。
- **alias 注册与生命周期**：切根提交时（§8.4-5b）由 merge 在释放 `HistoryWriteBarrier` 之前登记本次 `historyMappings` 的 move 与 duplicate 项 `oldTarget→newTarget`（迁移项与重复项都登记；同 ID 多源重复项各自的旧 target 都→同一规范 newTarget；冲突/未处理/unmapped 不登记）；登记幂等、核对无缺漏，失败/缺项不释放 writer、不删 journal。该表**在合并完成后继续保留到本进程结束**（重启后旧页面不存在，不重建、不从 journal 恢复旧页面可写）；journal/report 可保存镜像 `history.aliasMappings` 供追踪/测试，不作为重启恢复旧页面的依据。**解析必须传递**：沿 alias 链迭代到无后续 alias 的最终 target（A→B→C→…），带 visited 集合环检测与最大链长（如 16）保护；仅单跳解析不够；两轮连续合并下旧页 A 写最终落 C；遇环/超深不写旧 target 并报可读失败。
- **普通异步写（b）**：`addHistory`、`saveReadHistory`、`ensureForLocalRead`、`ensureHistoryBeforeRead`（经前者）、`migrateLegacyTarget` 的公共异步包装、`readDataFromJson` 调用的 `addHistory` 一律先 `await HistoryWriteBarrier.runAsyncWrite(target, body)`：merge 不活跃时沿用原行为；`armed/writerHeld/draining` 时入 FIFO 等待、不丢弃。取得许可后先按 `HistoryTargetAliasRegistry` 解析到最终 target（传递，A→B→C）：命中 alias → 对最终 newTarget 执行对应写，**不得 INSERT/UPDATE 旧 target 孤儿**；未命中且属于被合并源的旧复合 target（冲突/未处理等）→ 不落旧 target，返回可读失败/不执行该写并提示；非本次映射的 target（其它库/其它来源/在线裸 illustId/local_work 等）原样不碰。`readDataFromJson` 仍同步遍历并调用 `addHistory`（该 Future 进入同一 barrier）；`migrateLegacyTarget` 保留原同步签名，直接调用时若 merge/journal 活跃则抛 `HistoryWriteBlocked`，`ensureForLocalRead` 改走新的 async guarded 包装等待。
- **旧页面写/延迟重放合并语义（c）**：`draining`/释放后在 merge-owner 串行执行排队写；旧 target 的 `saveReadHistory`（含切根前旧页已排队、切根后旧页继续 save）解析到最终 `newTarget`（传递 alias 链）后，在当前存储该最终 newTarget 行上按 §9.2 合并：`readEpisode = 现有 newTarget 的 readEpisode ∪ 这次旧页写入的集合`（不得减少已存并集、不得整值覆盖丢已读章节），`ep/page/maxPage/time` 取这次较新阅读位置/时间（`time` 为本次写入时间，`ep/page/maxPage` 用传入 `History` 的新值，不被旧存储值回退），`title/subtitle/cover/type` 保留既有主行（缺失才补写值）不回退已读章节。`newTarget` 已存在时 `addHistory`/`ensureForLocalRead`/`ensureHistoryBeforeRead` 不覆盖、不丢既有进度，按 §9.2 合并规则补齐（`readEpisode` 取并集；新阅读进度由随后的 `saveReadHistory` 走上述并集重定向）；`newTarget` 不存在时以 `newTarget` 插入（旧 target 不产生行）；`migrateLegacyTarget` 直接调用或经包装也先解析 alias，不改写/不新增旧 target 行。**`saveReadHistory` 不得用旧页面内存集合整值覆盖新库并集**（否则丢已读章节）。
- **删除/导入/批处理（d）**：`remove`、`removeMany`、`clearHistory` 的同步方法先 `ensureDeletesAllowed()`；merge active 或 journal 存在（含停止/失败/待恢复）抛 `HistoryWriteBlocked`（消息：合并进行中，阅读历史的删除/清空暂不可用，请完成或恢复合并），不删任何行。合并完成后若 `HistoryTargetAliasRegistry` 有 alias，`remove`/`removeMany` 的每个 target 也先解析到最终 target 再删 `newTarget`（避免删旧孤儿）；`clearHistory` 清空各库行为不变；导入/批处理（`readDataFromJson` 同步调用 `addHistory` 及任何批量写）在合并完成后也按 alias 解析后写最终 newTarget，不写旧孤儿。调用方 `history_page.dart` 的清空/批量删除与 `base.dart` 的导入/清空捕获 `HistoryWriteBlocked` 并弹明确提示；即使绕过 UI 直接调用也拒绝。其它非历史删除（收藏等）不在此 barrier 范围，保持原行为。
- **init 与专用连接（e，T-M5/P-M2；冷启动互等修正）**：`HistoryManager.init()`（`history.dart:317-348`，含 `_configureDatabase` 建表/ALTER 与 `_reconcileManagedHistoryStorage` 搬移/删除行）必须用**显式状态**区分两条路径，不能都用“等待合并结束/屏障”分支：**(A) 冷启动 pending**：merge journal pending/未完成，且本管理器尚无已初始化连接、普通 init 未开始（典型：`main.dart:90` headless `unawaited(restoreCoverLifecycle())`、`main.dart:266-269,286-292` 定时 `_warmStartupManagers` → `cover_startup.dart:53-62` → `HistoryManager().init()`，`app_settings.dart:245` 刷新同样）→ 走**无等待只读/惰性建立路径**：不等待合并/屏障完成（合并未完成不是 init 返回的前置），不写库、不建表/ALTER、不跑 `_reconcileManagedHistoryStorage`；只打开稳定只读连接（`OpenMode.readOnly`；主/副库仅对实际存在者）或懒建只读句柄供 `find/getAll` 读取，然后快速返回；记录显式冷启动只读态；不存在的库文件不创建、不写盘。**(B) 已有普通 init 在飞或已初始化状态**：普通 init 只在“在屏障取得前已经开始、且自身不依赖合并完成”时由 merge 历史阶段等待其完成；已初始化状态直接复用；merge writer 持锁或 barrier armed/held 时 `init()` 不重开/不释放活动主副库句柄、不建表/ALTER/搬移删除行、绝不并发 dispose，也不以合并完成为前提阻塞。**升级与释放**：冷启动只读态在 merge 完成/barrier idle 后由后续 `init()` 或 merge-owner 退出时升级为正常可写句柄；`draining` 阶段排队写若遇冷启动只读态，必须经 merge-owner 自有的可写专用连接/升级后的句柄落盘（不得写只读句柄）；**resume 始终使用自己专用连接，不依赖可被 init 替换的旧句柄，也不等待冷启动只读/惰性路径**。锁顺序固定 Gate → HistoryBarrier → History init；历史方法不反向获取 Gate；`init()` 等 barrier 期间不持历史数据库锁；`runAsyncWrite` 不持锁等待业务 body。测试用超时（非互等）断言：冷启动 pending + 后台 init 在飞 + 用户 resume，resume 完成、init 后可读历史、未写历史、不 dispose 活动句柄、无死锁（§13.2 F）。
- **不重入/不死锁**：merge 内部只用**自有专用连接**执行专用 SQL 事务，不调用 `addHistory`/`saveReadHistory`/`ensureForLocalRead`/`remove` 等会再次取 barrier 的方法；不触发 cover 同步回调（`_synchronizeCoverOwners`）直到退出 writer。锁顺序固定 Gate → HistoryBarrier → History init，历史方法不反向获取 Gate。
- **失败/停止**：history 阶段失败或用户停止（仅 items 边界可停；进入 history 后不再接受停止打断）→ 保留 writer/armed，队列写不丢失、删除仍拒绝，直到显式 `resumePixivLibraryMerge` 完成并释放；不自动恢复。进入 history 前的停止/失败不 arm；journal 仍存在时删除类仍拒绝（由 Gate/journal 判断）。成功时在 cutover 验证通过、**alias 登记后**由 merge 调用 `releaseAfterCutoverAndDrain()`，按上段处理排队写，再进入 idle；之后正常历史写入（新写/删除按 alias 解析到 newTarget）。
- **与封面/读取**：历史阶段合并事务用 SQLite `BEGIN IMMEDIATE`，同步读取 `find/getAll` 可继续读到事务前/后一致快照（不阻塞）；不为读加 await barrier。历史写完成后相关封面同步属于后续普通操作，要经 cover gate，merge 自身不调用可能改源 scope 的同步。

## 11. Journal、幂等、崩溃恢复、停止与报告

### 11.1 存储布局（独立目录，不新建 DB 文件）

```
<App.dataPath>/pixiv_library_merge/
  journal.json                                  # 仅活动/未完成合并：atomic replace (.part+rename)
  manifests/<mergeId>/<itemKeyHash>.json        # 每个候选的 manifest（只读扫描产物/计划证据）
  history-backups/<mergeId>/history-primary-r1.db ...  # 每次 attempt 唯一名；旧备份不覆盖
  reports/<mergeId>.json                        # 最终或部分报告（持久，完成/停止/失败均保留）
  exceptions/<mergeId>.log|json                 # 可选诊断摘要（不替代 reports）
  archive/<mergeId>-journal.json                # 成功后归档的活动 journal（便于审计；不再阻塞写）
```

- `journal.json` 顶层字段（`schemaVersion:1`）：`mergeId`, `schemaVersion`, `createdAt`, `updatedAt`, `phase`（`prepared|probing|folders|items|history|cutover|reporting|stopped|completed`）, `sourceRoot`, `targetRoot`, `sourceLibraryId`, `targetLibraryId`, `planFingerprint`, `targetOriginalRoots`/`locations` 快照摘要，`guards`（`mergeId/sourceRoot/targetRoot/active/phase/targetWritesStarted/historyBarrierArmed` 等持久判断字段；启动及每次入口只信 journal + 内存有效 lease，不信 UI）、`targetWritesStarted`: bool，`folders[]`（srcFolderId,name→targetFolderId,name,position,isNew,state、`createdByMerge`）, `items[]`（itemKey, workId,title,form,classification（move/duplicate/conflict/unprocessed）→执行态（planned/stagingCopying/stagingCopied/stagingVerified/publishIntended/publishClaimed/published/targetRegisterIntended/targetRegistered/coverRegisterIntended/coverRegistered/sourceQuarantineIntended/sourceQuarantined/sourceRowDeleteIntended/sourceRowDeleted/sourceCleanupIntended/sourceCleaned/failed/blocked）, reason, sourcePath, sourceRow snapshot, manifestDigest/manifestFile, targetFolderId,targetPath,bytes, history mapping, coverStatus（pending/failed/registered）, coverFailure, timestamps,error，targetSideEffect flags）, `history`（`backups[]` 每项 `dbKey/attempt/fileName/sourceDbPath/size/sha256/backupComplete/createdAt/validatedAt`，`activeBackupByDbKey`，`mappings`（按 newTarget 分组），`aliasMappings`（cutover 登记到进程内 `HistoryTargetAliasRegistry` 的 oldTarget→newTarget 镜像，仅追踪/测试，不用于重启恢复旧页面），`blockedOldTargets`，`perDb states`，`applied counts`，`anomalies`，`imageFavoritesAudit`，`barrierReleased`），`cutover`（locationsDigest/settingsApplied）、`ownedPaths`（staging/probe/quarantine/removed/created folder paths）、`stopRequested`, `partial`: bool, `reportPath`, `lastError`.
- 原子写：写同目录 `<file>.part`→`flush:true`→`rename`（Windows 使用 `retryWindowsRename`）；写失败视为致命（原地不更新不继续关键阶段）；不把 `journal.json` 写成半 JSON（读失败则保守屏障 + 提示）；`manifests`/report 也原子写。
- 报告以 JSON 为源（UI 可本地化展示），不依赖 `pixiv_operations` 或 SnackBar；保留多久不自动清理（用户手动可删除）；每次 merge 一份 `reports/<mergeId>.json`，部分失败报告可在恢复中原子更新同一文件（带 `updatedAt`，不删旧尝试摘要；最终覆盖为含全部记录的最终报告）。
- 运行日志：通过既有 `LogManager.addLog` 以 `PixivLibraryMerge` tag 记关键阶段/错误（不含用户文件内容/隐私路径之外的敏感信息；路径可记用于定位）；诊断导出任选不新增依赖。

### 11.2 幂等与恢复原则

- 恢复入口 `resumePixivLibraryMerge()`：只读加载 `journal.json`（不存在→返回无操作；只在用户显式点「继续合并」调用，启动/checkpoint 不自动调用）；重新获取 gate（`resuming:true`，先同步装 admission 拦截，按 §10.1 两阶段 fence（入口发现相关 activeRun/未完成任务即中止；只在途加载/tail 正常收尾后同步重检升级 hold）；校验无相关任务、barrier writer、根锁；**只等在屏障取得前已开始且自身不依赖合并完成的普通在飞 `HistoryManager.init()` 完成，不等待冷启动 pending 只读/惰性路径**）；重新校验源/目标/路径/屏障（若环境变化导致无法安全继续：不破坏，写部分报告/停止）；按 journal `phase` 与每项 `state` 对账实际文件系统/DB（§11.3）；只执行未完成/需重做的意图；已完成项不得重做副本/覆盖/重复删；历史阶段重新打开自持专用连接并使用/登记 alias（仅在切根提交时）。若备份已有有效完成记录（fileName 存在、size/sha256 匹配、可读）复用，不重做同名 VACUUM。
- 任何状态推进前先持久化 intent；每个副作用后持久化结果。崩溃后“intent 已记录但结果不明”由恢复检查实际状态决定：已达成→补记结果；未达成→若安全可重试则重试（发布前阶段失败在空间/权限修复后可按 journal 自动重试完成）；不满足预期（如目标出现外来内容、manifest 变化）→停止该阶段并写 conflict/failed 报告，**不覆盖、不删除外来内容、不删源**。**`publishClaimed` 后 final 写入/读回失败的 `failed/publishIncomplete`**：只接受 final manifest 完整等于源期望才认已发布并继续登记，否则停止、不自动重写/删除/覆盖该 final、不登记、不切根，报告列路径与人工处置步骤；必须等用户/维护方处理该半成品后再次显式恢复才可能完成。
- 恢复时对 `conflict/duplicate/unprocessed`（尚未动过）的项不能盲目沿用旧分类：目标/源若与计划快照不符，则重新只读预检；若分类/指纹变化 → 停止恢复，保留源，提示重新预检/处理；已执行/已提交的 move 项保持不倒退（不因重新分类删除目标或回滚源）。
- 源/目标 DB 的每次写都有事务或幂等条件；恢复不会用 `INSERT OR REPLACE` 覆盖或修复现有 DB；不覆盖/不删除他人改动/目标未知文件。
- 崩溃后仍存在 journal：应用启动只安装屏障/注册 checkpoint/显示恢复提示（§10.1、§12），不自动开始预处理、不自动 resume、不改任务/队列/源/目标；用户点继续或查看报告后再走显式恢复。

### 11.3 崩溃/中断恢复矩阵（测试逐阶段注入）

| 中断/崩溃点 | 重新进入时磁盘/DB 状态 | 恢复动作（不得越界） |
|---|---|---|
| 预检后、journal 写入前 / 写 journal 中 | probe 仅在 journal 后；无 journal；无内容写 | 全部重新开始；不修改任何内容；若原子 `.part` 存在清理仅 `.part` 自有文件（失败不阻塞） |
| journal `prepared` 后、probe 前/中 | journal 存在；执行 probe 前 `targetWritesStarted=true` 已持久化；可能有 `.pixiv_merge_probe_<mergeId>` 残留 | 识别 ownedProbes，清理并重新 probe（只清 journal 记录的 probe 本身、不改目标既有内容）；不把残留当未知；probe 失败则报告失败并保持源完整（不属于 move 失败）；probe/staging 已创建即越出放弃窗口，只能停止/恢复，不进入放弃 |
| 文件夹创建：`folders.planned`→目录/子DB/根行部分写入 | journal 有 mapping；目标可能目录/identity/row 部分存在 | 按 mapping 完成剩余或验证已完成；不删除未知内容/不换 UUID/不改名；异 identity/外来内容→停止失败 |
| 复制前/复制中（staging 残缺） | 源完整；staging 不完整/部分文件 | 删除仅本项 staging 后重做复制；源不动；不发布不完整 staging |
| staging 完整→校验前/中 | staging 完整或部分；目标 final 不存在 | 重新校验 staging manifest；通过进入发布；不通过清 staging 重做或 failed；源不动 |
| 文件发布：`publishIntended` 后、独占 create 前/中 | staging 完整，final 不存在 | 重新验证 final 不存在与 manifest 后 `create(exclusive:true)`；创建失败→conflict，不删外部/源 |
| 文件发布：独占 create 后、`publishClaimed` 前 | final 可能是本 merge 的空/部分文件或外部文件 | **不能证明归属就不删不改**；manifest 完整==源才认已发布；空/部分/不明→failed/publishIncomplete、保留源/staging、报告列 final/staging 路径与人工处置步骤；不登记、不覆盖/不删除/不重写；必须等人工保留或移走后再恢复，恢复也只在 manifest 完整==源时认已发布 |
| 文件发布：`publishClaimed` 后、写满/读回前/读回失败（含 ENOSPC/IO） | final 半成品；staging 在 | **failed/publishIncomplete**；不登记、不删源、不切根、不自动重写/删除/覆盖该 final，保留 staging 与现场；恢复只有 final manifest 完整==源期望（文件形态含整文件 sha256）才认已发布并继续登记；否则停止并拒绝自动成功，报告列 final/staging 路径与人工处置步骤；必须等用户/维护方处理（保留或人工移走半成品）后再次显式恢复才可能完成 |
| 文件/目录发布：full 读回成功、journal `published` 前 | final 完整==源，无目标行 | 依据 `publishIntended`（文件按 shape 查 manifest）+ manifest==源 → 认定已发布继续目标登记；不把它当重复/未知；不删源 |
| 目录发布：`publishIntended` 后、rename 前 | staging 完整，final 不存在 | 重新验证 final 不存在与 manifest 后执行 Directory rename（仅目录）；文件不适用 |
| 目录 rename 后、journal `published` 前 | staging 消失、final 完整、无目标行 | manifest==源→已发布继续；否则 stop/conflict，不删；外部空目录竞态若已替换则无源可恢复，报告说明（已知限制） |
| final 存在但内容不符/来源不明（非本次发布） | 外来占用/未知半成品 | 不覆盖、不删除、不登记；标 conflict/failed，留源，保留 staging/报告并列出路径与人工处置步骤；用户处置 |
| 目标登记 intent 后、INSERT commit 前/事务回滚 | final 完整但无目标行 | 重试 INSERT（再次确认无同 ID/最终路径匹配）；不重复发布 |
| INSERT commit 后、journal `targetRegistered` 前 | final 完整 + 目标行存在且字段匹配 | 按 `targetRegisterIntended`/`published` + 行匹配确认已登记，继续源清理；不重复插入 |
| 目标行存在但字段不匹配/他源写入 | 目标被外部/别流程改 | conflict/失败，不覆盖、不删源、不改目标 |
| cover 登记失败/中断 | 目标行存在、cover owner 未登记/读回失败 | **项 failed、targetCoverStatus=failed**；不回滚目标行、不删源、不切根；只重试严格登记+读回，成功才进入源清理 |
| 源隔离 intent 后、rename 前 | 源原路径仍完整 | 重验 manifest；执行 rename；若源已变→failed/sourceChanged，不删 |
| rename 后、journal `sourceQuarantined` 前 | 源原路径无，隔离路径有完整实体 | 依据 intent + 隔离路径 manifest==计划 → 继续删源行/清理；恢复原路径不存在；不重做复制；不把源原路径缺失当冲突而留源永久（journal 归属） |
| 源行 DELETE commit 前/后 | 源行可能仍在/已无；隔离实体在 | 行仍存在→重试匹配删除（若行内容变则不删，报告失败）；已无→按 intent 继续清理隔离；不重插源行 |
| 隔离删除中（部分删除） | 隔离目录部分内容；源行已删；目标完整 | 继续只删隔离路径自有内容；失败 cleanupPending 保留路径，报告，不切根；源根其他不动 |
| history backup 失败/中断 | 无 history 写入；可能 `backupComplete=false` 或旧备份 | 检查已有 backup 记录：存在且 size/sha256 匹配+可读→复用并跳过 VACUUM；缺失/不匹配/不完整→新 attempt 唯一名另存（绝不覆盖旧）；无法写→停止、零 history 写入、不切根。备份成功但主库提交前崩溃即走复用分支 |
| history 主库事务未提交（崩溃） | SQLite 自动回滚；源/目标行原样 | 重做主库事务；备份保留 |
| history 主库已提交、副库未处理/中断 | 主库 newTarget 已合并；副库旧行/重复行仍在 | 按 newTarget 分组幂等重算（§9.2-8）；主库 upsert 同值；处理副库删除；验证；复用有效备份；不切根直到完成 |
| history 副库提交后、journal 未记/少记 | 源旧行已删、副库重复已清、主库目标在 | 重读校验已达成→标记完成；不重复删除/不报缺失异常；可切根 |
| cutover locations 写入中（原子 rename 未成） | 原 locations 仍有效 | 重新写 locations（基于原值幂等）；再次验证 redirects/roots 别名条件 |
| locations 已写、settings 未写/写失败 | roots 去源、residual含源；settings 仍源；journal 存在 | 恢复验证 locations 已切→写 settings[146]=目标；不重复改 roots；失败写 partial 报告、不删 journal |
| settings 已写、journal `cutoverDone` 未记 | settings=目标、locations已切 | 恢复验证一致→标 cutoverDone→**登记 `HistoryTargetAliasRegistry`（move/duplicate 映射）后才释放 HistoryWriteBarrier**→完成报告/归档；不重复写 settings（幂等可写同值）；alias 保留到进程结束 |
| 最终报告写失败/写中崩溃 | 内容已完成、可能无 report 或 `.part` | 恢复生成/重写自有报告后删除 journal；报告写失败不删除 journal；崩溃保护继续 |
| 放弃前置条件后崩溃/误触发 | `targetWritesStarted==false` 且尚无 probe/staging/目标文件夹/目标内容/目标行/源变更（仅 journal 与自有 `.part` 可能在 App.dataPath） | 只允许一次用户确认的安全放弃：只清自有 journal/`.part` 与内存 gate（**不承诺清理 staging，窗口内不存在 staging/probe**）；任何 probe/staging 创建或目标持久写入发生→`canAbandon=false`，不允许放弃、不调用该路径，只能显式停止/保留现场/恢复；测试覆盖；恢复需清 probe 时只清 journal 记录的 probe 本身、不改目标既有内容 |
| active journal 损坏/不可读 | 无法知道状态 | 不删源不删目标不覆盖；持久屏障保守阻断所有 Pixiv 根写/扫描；UI 提示保留 `.pixiv_library_merge` 供人工/诊断，不自动清理 |
| 成功后 journal 删除后崩溃 | reports 持久、archive journal 可查 | 正常启动扫描目标根；无源根 roots/residual；无残留 staging/probe/quarantine；报告可打开 |

- 崩溃注入 seam：`@visibleForTesting` 的 `debugMergeStageHook` 在每个阶段/意图/提交点后抛出或调用测试 `Process.kill` 等价；恢复测试每次重建内存 gate/store/manager（模拟进程重启）并从 journal 继续，断言源/目标数据库行、文件 manifest、history、roots/settings、报告与“不误判”条件。
- 幂等：对已完成成功项重复 `resume` / 误调用（journal 不存在时）应拒绝或无操作；同一 merge 的恢复不得新增目标第二行/重复文件/重复映射/重复删除源；恢复完成后 journal 归档，`hasPendingPixivLibraryMerge=false`，截断/删除旧 active journal 后不阻塞。

### 11.4 后台任务、显式停止、重试（条目边界；不做中途硬杀）

- **后台持有与接线**：新增常量 `kPixivLibraryMergeTaskKind = 'pixiv_library_merge'`。`startPixivLibraryMerge` 由合并服务调用 `MigrationTaskController.instance.begin(kind: kPixivLibraryMergeTaskKind, source: journal.sourceRoot, target: journal.targetRoot, total: moveCount, unit: MigrationUnit.items)`，服务自身保存 `_activeMergeFuture`（不让页面持有/await；页面关闭不取消）；然后服务执行编排。进度用 `handle.report(stage: <phase>, completed: ..., total: moveCount, currentEntry: <workId/title>, unit: items, processedBytes: ..., totalBytes: ...)`，只报真实完成数/字节；阶段包括 `preparing/folders/items/verifying/publishing/history/cutover/reporting/stopped` 等。正常成功 `handle.finish(completed: true, detail: ...)`；`stopped/partial` 用 `handle.finish(completed:false, failures:[...], detail:...)`（**不用 `run` 的自动 `finish(true)`**，否则部分完成会被壳说成成功）；无法恢复的异常在写部分报告/保留 journal 后 `handle.fail(error)` 并由服务捕获，不产生未处理异步错误。`MigrationTaskController` 是单例 ChangeNotifier；页面 `initState` 加 listener/AnimatedBuilder、`dispose` 只移除 listener，不 `stop`/不 dispose 控制器、不取消 future。重进时若 `controller.current?.kind == kPixivLibraryMergeTaskKind` 绑定同一 handle 的 `progress/current` 继续观察；否则读 journal/report（停止或完成态）。不新增第二个任务壳/全局事件。
- **返回/离开**：返回键、AppBar 返回、切到别的页面只收起页面，合并后台继续；不得在 dispose/路由 pop 中调用 `requestPixivLibraryMergeStop`、取消 token 或改任务状态。运行中返回先弹单一明确动作的提示（`「返回后台继续」`，无“停止并保留进度”/“停止”按钮），确认后仅导航 pop；文案说明“合并会在后台继续，可从设置→Pixiv 库合并重新进入；要停止请用合并页的『停止合并』”。未运行时返回无需确认。测试断言返回不调用 stop、任务 future 仍 pending、重进可看到进度。
- **停止语义（只有显式按钮）**：页面提供「停止合并」按钮，调用 `requestPixivLibraryMergeStop(mergeId)`；服务将 `stopRequested=true` 原子写入 journal 后返回。仅服务在**条目安全边界**读取：当前正在执行的作品**完成完整提交循环**（复制→校验→发布→登记→封面严格登记/读回→源清理；若该项本身失败，则收敛为 failed/conflict）后，不再启动下一个未开始条目，也不开始 history/cutover；不是立即中断复制/DB 事务。停止请求只影响尚未开始项，UI 在运行中显示“当前作品完成后停止”，正在执行项显示“正在完成当前作品…”，多个快速点击幂等。若已进入 history/cutover（说明已无未开始项），不再接受停止打断，按钮禁用/提示“正在收尾，不能中途停止”，由用户等待完成。
- **停止后的状态**：未开始项标 `unprocessed`（reason=`stoppedByUser`）；不为未开始项再建文件夹（已建目标文件夹保留、不改名不删，报告说明未使用/空夹；不为它继续导入）；不执行 history 与不切根；写部分报告（`partial=true`, `phase='stopped'`, `stopRequested=true`），保留 journal 与已有成功项（**不回滚、不删源、不删目标**），释放本次根锁/内存 writer/fence 但**持久屏障仍由 journal 阻塞**；当前根仍源根。界面固定说明“已停止；已完成项保留在目标，未处理项仍在源；不会自动回滚，也不会自动继续；页面可重新进入查看，显式点继续后才恢复”。停止后不自动继续；用户之后通过设置/恢复入口显式 `resumePixivLibraryMerge`（同 mergeId，清除 stopRequested 后从 journal 状态继续，未开始项重新按计划处理；不会重做已完成项）。**不提供强制立即取消/进程外 kill/自动回滚**；系统强杀/断电按 §11.3 恢复。
- **重试/继续**：进入失败/部分完成/停止后，页面提供「重试/继续」只通过 `resumePixivLibraryMerge`（同一 mergeId/journal）；不新建第二个 merge 绕过失败；恢复重新校验/获取 gate，按 journal 状态续跑失败/未开始项（重做前确保 staging/目标无外来内容，若原分类失效按 §11.2 处理）。封面失败只重试封面登记/读回，不重复 INSERT；**发布前阶段失败**（源读/staging 复制校验/目标 DB/封面/备份等）在解决空间/权限后可自动重试完成；**`publishClaimed` 后 final 写入/读回失败的 `failed/publishIncomplete` 不能通过重试绕过人工处置**：恢复复核 final manifest 完整等于源期望才可认已发布，否则继续拒绝自动成功，须用户/维护方按报告处理（保留或人工移走半成品）后再次显式恢复；不覆盖/删除/重写不可证对象。用户可关闭页面离开，之后从设置/启动提示/报告入口继续。安全放弃只按 §11.8 的严格前置条件执行，不把“继续/重试”与放弃混用。

### 11.5 报告内容、持久化与查看

- **持久报告**（`reports/<mergeId>.json`，`schemaVersion:2`）至少包含：
  - 摘要：`mergeId`、`schemaVersion`、`generatedAt`、`updatedAt`、`partial`、`phase`、源根、目标根、最终当前根（成功时为 target；部分/停止时当前仍是源并注明目标位置）、`appVersion`（用已有 `package_info_plus` 的 `PackageInfo.fromPlatform()` 的 version/build 读取，读取失败写 `unknown`，不伪造；不新增依赖）、计数（`move/success`、`duplicate`、`conflict`、`failed`、`unprocessed`、合计；分类计数彼此独立）、复制/迁移字节、耗时、`stopRequested`、`targetWritesStarted`、已创建目标文件夹映射、`retainedCounts`（按 side×kind 计数与按 retainedKey 去重总数）、`moveBytes/safetyMargin/estimatedRequired/copiedBytes`；
  - `items[]`：每个候选/处理项：`itemKey`、workId、title、`status`（`success`/`duplicate`/`conflict`/`failed`/`unprocessed`）、稳定原因码与中文说明、源根/folder/name/原绝对路径、目标根/folder/name/目标绝对路径（不知道时 null；duplicate 目标既有路径；conflict 如有拟目标路径则显示）、源是否保留（duplicate/conflict/failed/unprocessed=true、success=false）、字节、耗时、`targetCoverStatus`（pending/failed/registered）、history 映射状态（mapped/skipped/不适用/原因）。`items[]` 不替代逐项保留清单。**`failed` 项若为 `failedReason='publishIncomplete'` 还须含 `finalPath`、`stagingPath` 与人工处置步骤文本**（保留或人工移走半成品；不自动删/覆盖/重写 final；恢复只有 final manifest 完整等于源期望才可认已发布）；
  - **`retainedItems[]`（P-M4，必须逐项、不是只给数量）**：报告统一保留索引，每项是以下字段的 JSON 对象：`retainedKey`（去重键）、`side`（`source`/`target`）、`kind`（`duplicate`/`conflict`/`failed`/`unprocessed`/`nonPixivRow`/`unknownEntry`）、`status` 固定为 `retained`、`reason`（原因码）、`rowId`/`workId`/`title`（非行项可为 null）、`folderId`/`folder`（活动 folder，root 为 `root`）、`sourcePath`/`targetPath`（绝对路径或 null）、`sourceExists`/`targetExists`（true/false/null）、`sourceAccessible`/`targetAccessible`（报告生成时实测存在且可读/可列；不是缓存假设）、`isDirectory`（可判定时）、`bytes`（可判定时）、`exportable`（源侧可读实体=true，目标侧 false）。任何保留项原因/状态/路径变化时必须更新本项。
    - **源非 Pixiv `download` 行**：逐行列 `rowId=download.id`、title、folder/folderId、`sourcePath`（按该行解析的实际/期望绝对路径）、`sourceExists`、`sourceAccessible`；`reason='sourceNonPixivRowRetained'`、`kind='nonPixivRow'`、`status='retained'`、`targetPath=null`。即使实体缺失也要列出期望路径与 exists=false。
    - **源未知顶层项**：每个源 active folder 的直属顶层文件/目录中，未被任何源 Pixiv 或非 Pixiv `download` 行引用的项逐项列；`kind='unknownEntry'`、`reason='sourceUnknownEntryRetained'`、`status='retained'`、`targetPath=null`，`folder/folderId`、`sourcePath`、`sourceExists`、`sourceAccessible`、`isDirectory/bytes`。不把已由已知行引用的作品目录内部文件展开为 unknown；已引用顶层目录不再作为未知项。排除/不列应用管理文件：`download.db`、`download.db-wal`、`download.db-shm`、`.nomedia`、`download_queue.json` 及本 merge 自有 `.pixiv_merge_*`（后者在 `ownedResidualPaths` 单独列）；被这些文件引用的其他名字不自动排除。若这些被排除项需要报告，另放 managed 审计，不混入 retainedItems/计数。
    - **目标既有非 Pixiv 行**：`side='target'`、`kind='nonPixivRow'`、`reason='targetNonPixivRowRetained'`、`targetPath` 为其实际/期望绝对路径、`targetExists/targetAccessible`、`folder/folderId`、rowId/title；`sourcePath=null`。不修改它。
    - **目标未知顶层项**：同样按 folder 逐顶层文件/目录列 `side='target'`、`kind='unknownEntry'`、`reason='targetUnknownEntryRetained'`、具体 `targetPath`、exists/accessible、folder/folderId；不把已知行目录内部文件列 unknown；排除集合同上。可很多，JSON 仍平面逐条，UI 可按 folder 折叠但展开能看到具体路径。`sourcePath=null`。
    - **源重复/冲突/失败/未处理（含 stoppedByUser）**：`side='source'`、`kind` 对应分类或状态、`reason` 沿用 items 的稳定原因码（如 `duplicateInTarget`、`targetSameIdDifferentContent`、`sourceIdVarianceConflict`、`formMismatch`、`zipCorrupt`、`targetCoverRegistrationFailed`、`stoppedByUser`、`publishIncomplete` 等，不另造同义码；新码必须回写复审）。逐项列 `sourcePath`、`targetPath`（duplicate 指向目标既有实体；冲突/未处理如已选拟目标则填它，否则 null）、exists/accessible；失败项也列在源保留项，便于查看/导出。重复/冲突的 `items[]` 与 `retainedItems[]` 通过 `itemKey`/`retainedKey` 关联，摘要统计只用 retainedItems 去重后计数，不能把同一项算两次。
    - **计数/文案**：`retainedCounts.source` 包含 duplicate/conflict/failed/unprocessed/nonPixivRow/unknownEntry，`target` 包含 nonPixivRow/unknownEntry（可另加 target works 审计，不进总保留数）；`retainedTotal = distinct retainedKey`。完成摘要固定展示“源根保留的重复/冲突/非 Pixiv/未知项 N 项，仍在原路径，不在应用库展示；目标既有保留项不动”，N 取源侧 retainedItems 去重总数并可在下方按 kind 拆分（含 failed/unprocessed 时单独注明）。
  - `history`：备份列表（每项 fileName/size/sha256/backupComplete/dbKey/attempt/是否复用）、主/副库应用状态、映射数量、`aliasMappings`（切根时登记的 old→new 镜像，仅追踪/测试）、主行选择统计（time/readEpisode/type）、未映射/孤立 oldTargets、anomalies、`imageFavoritesAudit` 计数/结论；
  - `blockers`（若因恢复期环境变化停止）、`errors`（阶段/错误文本）、`ownedResidualPaths`（属于合并的 staging/probe/quarantine 若有；不计入 retainedItems，成功时不应有）、`managedFilesExcluded`（审计用，可选）。
- **持久化**：成功/部分停止/失败都在 `App.dataPath/pixiv_library_merge/reports/` 原子写入 JSON；成功后 journal 归档但报告永久保留；应用重启/页面关闭后仍可读；设置入口「查看 Pixiv 库合并报告」常驻。提供 `readPixivLibraryMergeReports()` 枚举文件按时间倒序，损坏报告文件显示“报告损坏”条目不崩溃、不删除；报告文件不做 100 条裁剪；用户可手动删除（不提供自动清理）。
- **展示**：新报告页/合并结果页新增“保留项/未移动项”分组，可按 side、reason、folder/路径筛选；每项显示 title/workId/rowId、side、kind、reason、status、源/目标具体路径、`exists/accessible` 状态，路径可复制；使用 `SelectableText`/复制按钮（不新增平台依赖），长路径换行/滚动不溢出，不依赖 Snackbar。目标未知项多时按 folder 折叠，展开显示具体路径。分组底部固定摘要文案见上（N 与计数同源）。**`failedReason='publishIncomplete'` 的项在报告/合并页显示 final/staging 路径与人工处置步骤**（保留或人工移走该半成品；不自动删除/覆盖/重写；恢复须复核 manifest 完整等于源期望）。每项提供“查看/导出”入口打开 §11.7 残留页（源侧可查看/导出；目标侧只读展示，不改目标）。报告/合并页均保留「查看源根保留项」入口，不能只留路径/数量。报告是后端事实源渲染，不与 UI 另算口径。
- M2 旧提示修正（P1）：`download_settings.dart:1666-1668` 改为按 `hasPendingPixivRootMove` 条件显示；无 journal 的预检失败不显示“日志与两边资料都已保留”，只显示 `$error`；有 journal 保留“可重试/继续”（M2 `resume` 入口已存在）；测试覆盖预检拒绝与迁移中失败两种态文案与按钮。不改 M2 成功/继续流程。

### 11.6 日志与诊断

- 以 `PixivLibraryMerge` 为 tag 记录：start（mergeId/源/目标/计划计数/bytes）、各阶段起止、每项状态转移概要（成功/重复/冲突/失败原因码与路径摘要）、history 备份/逐库结果、cutover 写 locations/settings、report path；错误记录阶段/异常类型/路径；避免把整库行/用户数据全文/敏感内容写入日志；诊断需要时报告含完整项证据。测试可 stub LogManager；不把日志当报告替代。

### 11.7 应用内只读残留查看与导出（P-M3，P0）

- **入口/页面**：报告页/完成摘要（含部分失败）有「查看源根保留项」入口，打开 `PixivLibraryMergeResiduePage`；设置/报告列表常驻可进入同一 merge 的残留。报告每项 `sourceAccessible` 是生成时实测；残留页每次打开/刷新用 `PixivLibraryMergeResidueService` **实时**核对存在/可读，不以旧报告为真相。源侧保留项都列出（重复/冲突/failed/unprocessed/非 Pixiv 行/未知项），目标侧保留项在报告里只读展示（导出仅源侧，目标资料不移动/不改）。
- **服务边界**（`pixiv_library_merge_residue.dart`）：只读打开报告 JSON（损坏/缺失有明确空态，不删报告），从报告取 `sourceRoot/targetRoot/retainedItems`。所有浏览/导出路径必须 canonical 后满足 `p.isWithin(recordedRoot, path) || p.equals(recordedRoot,path)` 且路径在报告对应侧；越界/未知根/篡改的路径标 `invalidReportPath` 并不浏览、不导出。lstat `followLinks:false`；目录只列直属项，遇到链接只显示“链接，不跟随”不进入；逐项标注 `exists/readable/isDirectory/bytes/error`。不把残留重新登记 roots、不调用 `rememberPixivLibrary`/扫描、不把它作为第二库。
- **只读查看**：应用内列出保留条目/目录/文件清单（名称、相对路径、类型、大小、存在/可读、原因）；不提供写入源或自动打开/清理源。Android 默认 `<App.dataPath>/download_pixiv` 为应用自身可读目录，必须能列目录和文件清单（测试用临时 root 模拟；真机未验另记）。
- **导出目的地校验（先于任何写）**：用户选定导出目录后，服务必须对所选目录 canonicalize（必须已存在且为可访问目录；用 `resolveSymbolicLinksSync`/等价真实路径解析，失败/不存在/不可读→失败）；再拒绝：等于或位于 `sourceRoot` 或 `targetRoot` 之内（含直接子目录、任意嵌套、以及父路径解析后经符号链接进入根内的路径；比较按真实路径 + Windows 大小写折叠）。被拒绝时**不得创建任何导出目录/文件/manifest**，提示用户另选；仅当所选目录真实路径在两个根之外且可访问/可写才允许导出（两根的父目录/兄弟目录可用，因为它们不在根内）。目标可写检查必须在创建会话目录之前完成（创建/写入失败→整次失败、不留会话目录残留，记录原因）。导出不改源/目标根。
- **导出（用户显式操作）**：用现有目录选择器/内置浏览器 API 让用户选一个**可访问的目录**；不新增依赖/平台 API，Android 不自称支持 SAF URI。通过上述目的地校验后，服务在所选目录下创建**全新的唯一会话目录** `pixiv_merge_residue_<mergeId>_<序号或 UUID>`（候选已存在就换名；只建新目录，不向既有目录覆盖/合并写入；不能创建/不可写→整个导出失败，记录原因）。把选中项或“全部源侧保留项”复制到该会话目录，保留相对源根的目录层级；仅源侧（目标保留项不导出）。每个目标文件用 `File.create(exclusive:true)`（或等价独占）创建后写入、flush、关闭并读回大小/sha256（等于源）；任何目标路径已存在/独占失败/写入失败/读回失败→该项失败并报告，**不覆盖、不删源、不把失败当成功**，继续其它项或停止均可但必须逐项结果。若选中项存在父子重叠（如重复项与同一路径）按规范路径去重，只复制一次，报告映射。
- **不改源/不删源/可追溯**：导出只读源文件，不调用 rename/delete/移走源；复制前后可核对源 manifest 未变；**不修改源/目标根**。会话目录内写 `export_manifest.json`（mergeId、时间、选中项/全部、源根、目的地 canonical 实测路径与校验结果、逐项结果/原因/目标相对路径、目标可写校验结果；写入失败在 UI/日志报告，不吞）；这些结果仅作导出记录，不改变合并报告成功/保留状态。可用已有分享能力作为可选后续，不成为 P0 前置，不新增依赖。
- **权限失败**：所选目录位于源/目标根内（含 canonical/符号链接解析后）→ 拒绝且零写入（不创建任何目录/文件/manifest），提示另选；目标目录不可创建/不可写/无权限/空间不足/Android 选择器未给出可访问路径 → 明确失败、逐项或整批报告、保留源；不创建半成功假报告；不因导出失败触发扫描/删源/合并重试。选择器不可用路径不得用猜测路径替代。
- **测试**：报告保留项逐项显示；打开残留页列源/目标条目；Android 默认根仍能列目录（临时夹具模拟 App.dataPath/download_pixiv，真机另记）；选目录导出选中/全部后内容与 sha256 等于源、源文件/行哈希不变；导出不会覆盖目标已有同名文件（新会话 + 独占创建；外部在会话内先创建同名→该项失败、外部文件不变）；**目的地：选 sourceRoot/targetRoot/其直接子目录或嵌套目录/指向根内（或根内子目录）的符号链接 → 失败，且不创建任何导出目录/文件/manifest，源/目标树与哈希不变；选两个根之外的合法目录（父/兄弟目录）→ 成功复制、不删源/不改源/不覆盖目标；目标不可写 → 失败且无残留；报告标注路径可访问性（sourceAccessible 实时刷新与实际一致）**；目标不可写/创建失败返回失败原因且源不变；缺文件/不可读/链接/越界路径有明确错误；target 侧不可导出；导出不登记库/不改 roots；报告 `sourceAccessible` 与实际不符时实时刷新。

### 11.8 安全放弃（S10）与人工处置

- **允许放弃的唯一窗口**：只允许在**任何目标侧持久写入之前**，且 `journal.targetWritesStarted == false`、磁盘上不存在本 merge 创建的任何 probe/staging/目标文件夹/目标实体/目标 DB 行/封面登记/源变更。**创建任何 probe 或 staging 均先置 `targetWritesStarted=true` 并持久化（属于目标侧持久写入）**，所以允许放弃的窗口在 probe/staging 创建之前；窗口内只可能有 `App.dataPath` 下的 journal 及其 `.part` 文件，不得有目标文件夹/目标内容/目标行/源变更（以持久标志 + 只读快照复核为准）。界面只在 `canAbandon=true` 显示「放弃此次合并（仅清理自有临时文件）」；**任何 probe/staging/目标写入后不提供放弃按钮/API 成功路径**，不能自动回滚、不删源、不删目标，只能显式停止/保留现场/恢复。放弃窗口不承诺清理 staging（窗口内不存在 staging）。
- **放弃动作**（用户二次确认后）：重新读取 journal 并验证上述条件（不凭 UI 标志）；仅删除位于 `App.dataPath` 的自有 journal（active）与自有 `.part` 文件，并清内存 gate/锁；不承诺清理 staging（窗口内不存在 staging/probe），不触碰任何目标既有/新建对象与源。清理成功→清 journal（active）→清内存 gate/锁；不写报告成功、不发成功通知；回到预检前，源/目标库内容与用户可见数据不变。清理失败→保留 journal/gate，报告失败与残留，不把放弃标成功。若 journal 记录了 `ownedProbes` 或磁盘发现 probe/占位，则 `canAbandon=false`（不进入放弃）；此类自有 probe 的清理只发生在显式恢复/维护路径，且只清 journal 可证归属的 probe 本身、绝不改变目标既有内容（§10.3）。不存在“自动放弃”定时/异常路径；误触发必须被 precondition 拒绝。
- **一旦开始目标持久化写入（含 probe/staging 创建）**：安全退出只有“显式停止（当前项边界）/保留 journal / 事后显式恢复”；不提供自动回滚、不删已成功项、不把未开始源项删掉。停止后的报告 `partial/stopped`、journal 保留，恢复入口可用。用户明确要求放弃且已越窗时，只能按人工处置；不能通过 UI 按钮伪装。
- **人工处置书面步骤**（报告页/帮助/错误详情提供）：①先保留现场并导出/复制诊断报告、记录 journal 报告路径、源根/目标根、`ownedResidualPaths`、history 备份路径与 `targetCoverStatus`；②不要手工删 `pixiv_library_merge/journal.json`，删除会解除持久屏障并可能使部分迁移被误判/漏恢复；除非用户明确接受风险并在备份后再操作；③不要手工删/搬源根或目标根未知项、不要清目标行来“回滚”，已成功目标不回滚；④历史备份只当**备份副本**使用：先复制为单独只读文件，查看/校验其内容，不直接覆盖正在使用的 `history.db`（主/副），如确需人工恢复必须另存当前库并让用户确认，不自动执行；⑤诊断导出/查看源根残留用 §11.7 只读页，不把源根重新加入 roots；⑥危险动作/数据修复另立计划并向用户确认；⑦**对 `failedReason='publishIncomplete'`（`publishClaimed` 后 final 写入/读回失败）**：报告/UI 列出 final 绝对路径、staging 目录、itemKey 与原因；用户/维护方先保留现场，或人工**保留/移走**该半成品（绝不由应用自动删除、覆盖、重写或清空 final）；人工处理后再次显式恢复。恢复仅在 final manifest 完整等于源期望（文件形态含整文件 sha256）时认作已发布并继续登记；否则继续停住并提示，源保留、不切根、不登记成功。
- **测试**：`targetWritesStarted==false` 且 probe/staging/目标目录/目标内容/目标行/源变更都没有（仅 journal/.part 可能在 App.dataPath）时 `canAbandon=true`，放弃只清 journal/.part/gate、源/目标既有字节不变；probe 或 staging 创建后（即使尚未发布）`canAbandon=false`、UI 无按钮、直接调用 API 被拒；目标目录/发布/登记/封面任一发生后同样拒绝，绝不自动删源/删目标；恢复路径只清 journal 记录的 probe 本身、不改目标既有内容；放弃/误调用幂等或拒绝；人工步骤（含 publishIncomplete 保留/移走半成品）在报告/帮助中可见。

## 12. UI / 产品交互（入口、确认、进度、报告）

- **页面结构（新 `PixivLibraryMergePage`）**：`Scaffold` + AppBar“合并到已有 Pixiv 库”（Android/Windows 一致布局适配现有设置页风格/主题/字号；不新造设计体系）；首屏区：
  1. 源卡：当前 Pixiv 根路径（只读）、库 ID 短显示/作品/文件夹计数（预检得到）；说明源根将退出应用显示；若有待恢复 journal 改为恢复态顶部提示（读取 journal/report 进度与停止原因），不自动启动/恢复。
  2. 目标选择：快捷列出其他已登记 Pixiv 库 + “选择其他目录…”按钮（复用 `browseDownloadDirectory`/`openInternalDirectoryBrowser` 现有模式）；选后显示目标合法性/校验中/错误；不允许选源/嵌套/普通根/非法库。
  3. 预检摘要（按钮“重新预检”）：状态加载/成功/阻塞/不合法；成功显示可迁移/重复/冲突/未处理计数、需写入字节估算、可用空间（已知则显示剩余/需要；未知显示需用户自行确认提示）、目标保留项统计、折叠清单（可滚动）；阻塞列表 + 处理指引；相关未完成任务的处理指引须列数量/标题/状态并说明本流程不会自动暂停/取消/改写任务或队列（由用户自行处理，重新预检；开始被拒时任务状态与队列不变）；合并期间只阻断相关任务/相关根写，无关普通任务照常运行并正常保存队列（不整体拒绝 `_saveQueueNow`）；冲突/重复与可迁移预览条目。
  4. “开始合并”按钮：仅在合法且无阻塞且预检成功时启用；点击二次确认 dialog（明确说明“不重复的完整作品会从源根移动到目标库（复制校验、目标登记、封面登记成功后删除源中原件）；重复/冲突/非 Pixiv/未知项留在源根原路径且不再在应用中展示，可在报告/残留页查看导出；完成后当前 Pixiv 下载根切换为目标库；此操作不可自动回滚；返回页面不会停止合并”）；确认后进入执行状态。确认 dialog 展示当前/目标路径与计数，不用 SnackBar 代替；开始后由服务取得任务壳，页面不持有/不取消任务。
  5. 执行态：显示阶段名（预检确认→创建目标文件夹→复制校验→历史进度→切换根→报告）、当前作品、已完成/总数、复制字节/总字节、各状态累计（成功/重复/冲突/失败/未处理）；避免固定初值假进度（未开始显示不确定态/阶段而非固定 2%）；“停止合并（当前作品完成后）”按钮可用并显示固定说明“当前作品完成后停止；不会自动回滚已成功项；页面可重新进入查看/继续；停止后不自动继续”；运行中返回/AppBar 返回只弹单一「返回后台继续」确认（文案说明合并后台继续、可从设置重新进入；**绝不出现“停止并保留进度”/停止动作**），确认只 pop 页面；dispose/返回不得调用 `requestPixivLibraryMergeStop`。`MigrationTaskController` 只监听（listener 移除只停监听），后台 Future 由服务持有；离开再进入若同 kind 任务在跑绑定同一 `handle/progress` 观察，不在跑则读 journal/report（停止/完成态）。
  6. 结束态：成功→摘要（成功/重复/冲突/未处理/失败计数、当前根目标路径、固定文案“源根保留的重复/冲突/非 Pixiv/未知项 N 项，仍在原路径，不在应用库展示；目标既有保留项不动”、报告按钮/「查看源根保留项」/返回设置）；失败/部分→错误原因、已完成项仍保留目标但不回滚的说明、当前根仍源根（若未切）、未处理/失败项列表入口、「继续合并」/「查看报告」/「查看源根保留项」；**若失败项为 `failedReason='publishIncomplete'`，显示 final/staging 路径与人工处置步骤（保留或人工移走半成品；不自动删/覆盖/重写；恢复须等 manifest 完整等于源期望），不以“继续”暗示能自动成功**；报告入口永久可达。停止后同一页显示 stopped/partial 与显式继续按钮；不自动重进/自动恢复。
- **报告页**：独立持久入口（设置页 tile + 合并完成摘要链接 + 部分失败页）；报告列表（时间、源→目标、计数徽标、partial/成功、打开）；详情顶部摘要、状态筛选 chips（全部/成功/重复/冲突/失败/未处理）和“保留项/未移动项”分组（可按 side/reason/folder/路径筛选）；条目卡片含 title/workId/rowId、状态原因、源路径/目标路径、exists/accessible 标记、复制按钮、查看/导出入口；目标未知项可按 folder 折叠但展开显示每个具体路径；可滚动、窄屏与大字号不溢出；加载/损坏文件有明确空态/error 不崩溃；未生成报告时显示空态说明。报告分组底部固定摘要同完成页，数据来自 `retainedItems` 与摘要同源。
- **残留页**：从报告页/完成页/每项「查看/导出」进入 `PixivLibraryMergeResiduePage`；实时列源侧（及目标侧只读）保留项，显示原因/存在/可读/大小/路径；查看目录/文件清单；选择用户可访问导出目录时先 canonicalize 并按 §11.7 拒绝等于/位于源根或目标根内（含子目录/符号链接）且不建任何目录/文件/manifest、提示另选；通过后导出选中/全部源侧保留项到两根之外的全新唯一会话目录，逐项显示成功/失败/目标路径；不删源、不改源、不覆盖目标、失败保留源。Android 默认私有根在应用内列出并可导出到用户所选目录；目标不可写时明确报错。不是第二库入口，不提供重新扫描源根。
- **设置入口**（`download_settings.dart` Pixiv 专属目录区）：新增 tile 位于旧的两个 tile 附近但文案独立明确，不改变原「Pixiv 专属下载目录」「把旧的 Pixiv 下载搬过来」「下载根迁移未完成」行为位置含义；待恢复 merge 时显示明显“继续未完成的 Pixiv 库合并”；报告入口一直在；合并成功后设置页当前路径取自 `effectivePixivDownloadRoot` 自动更新（`setState`/回页刷新），旧源根不再显示为当前；用户点「合并到已有 Pixiv 库」时源根自动为当前根。
- **启动恢复提示（P0）**：`startupHome()` 通过应用锁/引导后，有可解析 pending journal 时用 `PixivLibraryMergeRecoveryHost` 显示醒目提示（非仅设置页 tile）：说明“Pixiv 库合并未完成，源/目标根写与扫描已冻结以保护数据”；按钮「查看报告」「继续合并」（显式调用 resume）、「稍后处理」（回主页，提示仍在设置入口/报告可找回）；不自动 resume/不自动写探针。journal 损坏时提示保留目录并给诊断入口，不能删除。启动安装/检查点注册在任何 UI 前完成（§10.1）；真机/冷启动行为按 G4 测试/回写记录。
- **任务接线（P-M2）**：页面只监听 `MigrationTaskController.instance`；开始走 `startPixivLibraryMerge`（内部 `begin`，见 §11.4）；`dispose` 只 removeListener；重新进入绑定 `controller.current` 同 kind 任务；成功/部分/失败由服务调用 `finish(completed:true/false)` 或 `fail`，页面不自动 finish；不调用 `run` 的自动成功收尾。显式停止只调 `requestPixivLibraryMergeStop`，不直接改任务状态；未完成/停止任务由 journal 持久，不因页面销毁消失。widget 测试覆盖：返回只收页不调 stop；显式停止在条目边界生效；后台继续/重进观察；新任务不被错误 resume。
- **M2/M1 UI 回归**：不改变 M2 对话框、重试/后台运行、入口「转移到新目录」；M2 对话框错误提示条件化在 P1 最小改动并更新既有 `pixiv_root_move_progress_test` 期望（如涉及）及新增用例；M1 入口不变。
- **真实平台**：Android/Windows 使用同一页面与 Dart IO；路径选择器差异沿用现有 `browseDownloadDirectory` 分支（Android 内置、桌面回退系统选择器）；不冒充 Android SAF 支持；小屏/横屏/大字号布局测试仅覆盖无溢出与命中，不把 widget 测试当真实观感（真机视觉/系统选择器项留到用户授权真机验证）。

## 13. 测试与验收

### 13.1 验收标准（可观察、可复跑）

- 功能：一个隔离夹具中的已有非空目标库，经合并后可观察：仅 move 项复制到目标并登记（文件独占创建，目录检查后 rename 并记录外部限制）、目标重复/冲突不变、成功项封面严格登记并读回、文件夹映射正确（目标 libraryId 新 folderId 身份）、历史精确 target/主副库/真实 type/合并规则正确且可复用备份、源成功项删除且重复/冲突保留原路径、源退出 roots/扫描/库列表/M1 候选、settings[146]=目标、持久报告/retainedItems 列全部分类/具体路径/原因、残留页可只读查看/导出且不删源不覆盖。
- 行为：启动早期（GUI/headless 两入口共用）安装 fail-closed 持久屏障/注册 checkpoint/提示、probe/staging 创建前可安全放弃（创建后 `canAbandon=false`）、任何目标写入后不自动回滚、后台继续与显式停止、返回不停止、写入口清单（含 `HistoryManager.init`）全部命中拒绝/等待、HistoryWriteBarrier 不丢排队写且删除拒绝、旧页写经 alias 重定向并按并集合并、两阶段 fence 不扰动在飞写者（无 pauseAll/无队列改写；静止夹具才断言队列字节不变）、`publishIncomplete` 不自动成功且需人工处置、报告/残留/导出目的地拒绝根内且在 Android 默认私有根可用；真机未验如实记录。
- 任何不满足矩阵预计分类、误覆盖/误删/误绑、先删源后登记、崩溃后无法恢复/重复源被误判、未完成任务的根被写、未确认/未授权写盘、假绿测试，均判未通过。
- 所有测试只使用隔离临时目录夹具与假平台注入；不依赖真实用户数据/设备；原有 M1/M2/M3/M4 测试回归通过（至少定向集合，最终全量已存在测试由执行阶段按实际环境跑并记录数字）。

### 13.2 新增测试文件与用例（每个要求至少包含列出的正向断言；名称可微调但行为必须覆盖）

**A. `test/pixiv_library_merge_content_test.dart`**
- `目录 manifest：同相对路径/大小/sha256 相同；mtime 不同仍相等；同大小不同字节不相等；额外文件/少文件/空目录差异不相等`
- `目录含链接（根链接/内部文件链接/子目录链接）拒绝；空目录/无文件判 conflict；路径规范不含 ../绝对路径`
- `zip 展开逐条哈希：同内容不同压缩参数/时间戳/压缩顺序判相等；整 zip 字节不同但内部内容等价可识别；条目内容变化/条目缺失/目录集合变化判不等`
- `zip 安全：加密（传统 bit0 / AES）、损坏 CRC/截断、空 zip、重复路径、大小写仅差、../、绝对路径、反斜杠、盘符、NUL/控制字符、符号链接条目、超条目数/单条大小/总量上限 均判 conflict 且不产生解压文件`
- `形态矩阵：目录 vs zip、zip vs 单图、单图 vs 目录、不支持扩展 均不相等/冲突；单图 sha256 正向`
- `边界：隐藏条目参与 zip/目录 manifest；zip 内 `__MACOSX` 不自动剔除；限额常量边界（恰好/超过 1）`

**B. `test/pixiv_library_merge_preflight_test.dart`**
- `源/目标均合法（目标非空且比源多作品；另目标为合法但 0 作品的已有库）：预检成功；所有只读不写断言：快照目录哈希/DB 文件字节/roots/settings/journal 均未变化（含不创建目标空目录/不调用 initialize/不调用写探针）；较大夹具规模（如 ≥500 行/多个 folder、混合 zip/目录/单图）只读预算内完成且不写`
- `目标为普通空目录/未注册库/缺根表/子 folder identity 不匹配/源未注册/源无 Pixiv 行 拒绝且文案正确`
- `路径安全：同路径、嵌套双向、符号链接/别名、盘符根、App.dataPath 自身/祖先拒绝；App.dataPath 内仅 default download_pixiv 允许；App.dataPath/download、其它内部目录（即使 current/registered）、普通根共用、settings[22] 共用拒绝；Windows 路径大小写/规范化比较；M2 原路径规则仍按旧测试工作`
- `根级阻塞逐项：有 M2 journal、运行中迁移、M4 锁、**相关**未完成任务（active/paused/error/cancelled；无关普通任务不阻塞）、队列相关未处理项、源/目标相同 libraryId（异目录）、target 是 redirects key 或 resolver 指向别处、其它 roots/redirects 指向 target/携带 target libraryId、pending pixiv_operations、活跃 lease/hasActiveWrites、pixiv pending 下载、.pixiv_download_* 与 .pixiv_pending_* 暂存（含子目录）、.pixiv_folder_trash/trashedFolders、local_trash 引用源或目标根、未知 .pixiv_merge 残留、读权限不足 全部拒绝且无写盘；阻塞消除后预检成功`
- `矩阵分类：move；duplicate（目标同 ID 同 manifest/form，含目标多副本根优先→position/id 规则）；同 ID 异内容/异形态/同大小异 sha；目标多版本；目标 ID 缺失实体 / 损坏；同名不同 ID（目标已有占位与同批两候选）；同内容不同 mtime；同 ID 源多份全同→一 move 其余 duplicate；源多份有异→全部 conflict；目录额外空目录→conflict；合法目标未知文件/非 Pixiv 行保留且不阻塞（不碰撞时）`
- `文件夹映射：源 root→target root；只含有 move 的源 folder 建新夹；只有 duplicate/conflict 的源夹不建；后缀（合并）/（合并 2）…；**NFC/NFD（如 café 与 cafe+U+0301）按实际文件系统判断**、大小写碰撞、CON/PRN/AUX/NUL/COM1/LPT1、download.db/queue 保留名、240 UTF-8 字节边界（后缀完整，base 按 runes 截断）、空 base 回退“合并导入”、连续占用到 10000 耗尽→根级阻塞；目标默认夹/已有排序不变、新夹 append、目标夹默认位置不覆盖`
- `空间与只读权限：move 项字节精确合计（重复/冲突不计）；已知不足→阻塞、充足→通过、未知→警告不阻塞；预检不调用写探针/ensureWritable；确认后锁内重检指纹变化→不写盘中止；源只读可读可预检，真实写权限失败在 gate/journal 后 probe 报告`
- `保留项逐项：源非 Pixiv 行（row id/title/folder/sourcePath/exists）、源顶层未知文件/目录、目标非 Pixiv 行、目标顶层未知项；未引用内部文件不误报 unknown；download.db*/.nomedia/download_queue.json 等 excluded；targetPath 在目标侧；具体路径/原因/状态存在断言`

**C. `test/pixiv_library_merge_gate_test.dart`**（C 组去重合并，保留原两组全部覆盖）
- `未安装/集中 guard：无 locations 读取、未调用 ensureWritersAllowed 路径的 _checkRootWritable/exclusive 默认拒绝（provider null fail-closed）；test/flutter_test_config.dart::testExecutable 集中安装显式 allow guard，直接 PixivLibrary.initialize() 的旧测试（如 local_library_cover_resize_test、download_background_queue_test、download_enqueue_receipt_test、pixiv_folders_page_test）由集中 guard 覆盖；**显式把 provider 置 null 的旧测试（至少 pixiv_library_maintenance_test.dart:23/30/373、pixiv_root_recovery_test.dart:70）无法由集中 guard 覆盖，须按 H 组改为显式 allow guard（临时拒绝在 finally/tearDown 恢复 allow，不泄漏 null），执行前 grep rootWriteBlocked\s*=\s*null 找全同类**；专项本文件另用清空/reset provider → exclusive/写被拒、finally 恢复 allow guard（非 null）的用例验证“未安装即拒”；启动安装后 journal 存在时组合屏障生效（M2+merge 都不丢）；locations 调用不覆盖 merge 判断`
- `启动：无 journal 也安装屏障（GUI/headless 两入口共用 installAtStartup；headless 入口覆盖）；journal 存在时 main 初始化早期（readEssentialData/cover/foundation 前）阻塞、合并 checkpoint 注册/启动提示数据可读（不自动 resume）；journal 损坏保守阻断全 Pixiv 根写、扫描跳过、错误提示、不删除 journal/用户文件；已迁移 settings/roots 但 journal 未删的恢复后重扫正确`
- `相关未完成任务（active/paused/error/cancelled-recoverable/cancelled）与相关队列文件项预检/开始拒绝；无关普通任务可继续（按根/libraryId/folder/根内临时输出/共用根判定，不因共享全局 download_queue.json 误判相关）；预检 UI/模型给出任务数/状态/处理指引；队列任务 target/chapterRoot 在拒绝/成功后均未改写`
- `两阶段 fence：admission 只阻断相关新入队/控制/调度，不阻断既有已准入写者的写盘/保存队列与无关普通任务；入口同步发现相关 activeRun/未完成任务→立即中止、任务不被 fence 改成 error/paused、队列无 fence 写入、无等待其完成；仅已在途队列加载/队列尾写/普通保存时等 tail 正常收尾（tail 中 _saveQueue 可正常写、不触发 hold 写拒绝），随后同步临界段重检并原子升级 hold；新相关入队/控制被同步拒；重检命中相关任务→回滚 admission 中止、不改任务/队列；release 只清自有状态、不调用 pauseAll/_saveQueue/saveQueue、无自动 resume；静止夹具（无外部写者/无关在飞任务）成功路径 queue 文件字节逐一不变，有无关任务在飞只断言 fence 未写队列`
- `持有（hold）gate：相关新入队/调度/继续/重试/取消/移除/清空被拒；无关普通任务不被误拒；**hold 期间一个无关 activeRun（如 JM/其它根）可完成并正常保存队列（_saveQueueNow 不 blanket 拒；写仅含无关任务条目允许）；新无关任务可入队成功；写会改变相关任务条目/相关状态时 _saveQueueNow 拒绝，相关任务条目 byte 保持 hold 锁定快照不变；直接 _upsertDownloadRecord/_openDownloadDb 写路径/目录改名/fixDirectoryNames 仅根内或相关命中拒绝、根外允许；release 后任务保持原 paused/running/completed 而非被暂停/非自动 resume；无 pauseAll、无主动 saveQueue、不改任务状态`**
- `扫描/封面同步屏障：持锁期间 runShared 等待、不发布；完成后扫描只产生目标一个库 source；源/目标被合并期间不扫描；journal stopped 时跳过但不读半结果`
- `M2 relocate/resume、M1 migrate/resume、M4 acquireDownloadMigration、rememberPixivLibrary、其他 merge 在 merge active/journal 存在时拒绝；allowRootMigration 不能绕 merge；并发新 merge 拒绝；维护在 journal 存在/active 时 deferred 且不压缩`
- `rootWriteBlocked 拒绝写源/目标；保存队列/pending op 写不进；持久 guards 使无内存锁重启后仍阻挡；lease acquire/rootWriteBlocked 对源/目标拒绝`
- `封闭写入口逐项：download.dart 三个 SQL 写核/公共删除；TrashManager delete/restore/permanently/update metadata；local_library_static._rescanManagedDownloadSource；local_library_manager_settings 全部写设置；local_library.dart 缓存；cover_cache/derived store；download_export；venera_import_staging/match_writer/move；server_app_util；history.dart 全部写入口含 init/_configureDatabase/_reconcileManagedHistoryStorage（另 F 组专测）；均在命中时拒绝/跳过、不删不改客户资料；无关作用域照常`
- `HistoryWriteBarrier：arm 前普通写可入、arm 后 FIFO 不丢；备份前等入队写；旧 target 排队 add/save/migrate 在 cutover/alias 登记后写 newTarget、不产生旧 target 孤儿行；非映射/冲突拒绝；remove/removeMany/clearHistory 在 merge/journal 时抛 HistoryWriteBlocked 不删；UI 提示；两次并发写与 merge 不互等死锁（超时断言）；init 在 barrier 持有/在飞时被等待/复用（F 组详测）`
- `External：发布前后与手动文件冲突安全失败（文件独占创建失败/外部不变/源保留）；目录外部非空或普通文件 rename 失败（外部不变/源保留）；POSIX 外部空目录竞态如实单列已知限制、不写成通过；外部进程不改写应用状态`
- `崩溃/重启模拟：无内存锁时新建 gate/manager，journal 存在仍阻挡以上入口，直到恢复完成删除 journal`

**D. `test/pixiv_library_merge_execute_test.dart`**
- `正向完整合并（非空目标）：move 项目标文件/DB 行（directory=相对名、json 保留）、封面 owner 登记目标 scope 且读回、源成功项原路径消失、目标无重复 ID/无覆盖；重复/冲突项源文件与源 DB 行完全保留且目标无新增；目标既有非 Pixiv 行/未知文件原封不动`
- `目标新文件夹：id 为新 UUID、libraryId=目标 libraryId、子库 pixiv_folder_identity 精确匹配、name/path 后缀、is_default=0、position append；源 folder 未复制 DB/identity/pixiv_operations；目标默认夹/旧排序未变`
- `源根清理边界：仅成功项删除；空源 folder/根 DB/identity/未知文件/.nomedia/pixiv_operations/回收站保持不变；不上调/不调用 trash/cover rebind`
- `cutover：locations roots 去源加目标、无 from→to redirect、residualRoots 含源、settings[146]=目标（注入验证）、effectivePixivDownloadRoot=目标、roots 无源；pixivLibraryRoots 只回目标；M1 hasPending/设置页检测不再发现源残留（由 pixiv_download_root.dart 过滤）；源相关 redirect 被清且不相干保留；target 非 redirect key/不是别名；异常副本/同 ID 预检阻塞；`pixivRelocationSourceRoots` 不再包源`
- `并发失败隔离：单条 copy/verify/DB 失败记 failed 且继续其他项；存在 failed/unprocessed 时不切根/settings/locations 不变/当前根仍源；全冲突/全重复（至少一条 Pixiv 行）允许完成：不建空夹、切根、报告计数正确；无任何 Pixiv 行拒绝`
- `文件形态发布（T-M2）：先检查后外部创建同名文件→File.create(exclusive:true) 失败/冲突，外部文件字节不变、源保留、不登记；最终读回校验；publishClaimed 后写中失败（ENOSPC 注入）→ failed/publishIncomplete、不登记成功、不删源/不明对象、不切根、不自动重写/删除/覆盖 final、报告列 final/staging 路径与人工处置步骤；再次恢复仍拒绝自动成功（直到人工处理或 final manifest 完整等于源期望）；测试不得走 File.rename 覆盖文件`
- `目录形态发布（T-M2）：外部创建同名非空目录/普通文件→rename 失败，外部内容不变、源保留；外部空目录竞态单列为已知限制，不把它纳入原子保证验收；目录 rename 成功后读回 manifest`
- `ZIP/单图 move 全链路：zip 原件字节复制、目标 zip 哈希与内部条目校验通过、源删除；单图同；目录含空子目录（合法先有文件）保持；所有形态覆盖成功后的封面/源顺序`
- `封面严格（S6）：registerDownloadedCoverForMerge 失败/读回不存在→item failed、targetCoverStatus=failed、行不回滚但源不删、不切根；恢复只重试封面后成功并继续源清理，无重复 INSERT；旧 void registerDownloadedCover 的吞异常不用于判成功`
- `文件夹/来源条件：外部同名（NFC/NFD/大小写）在锁内出现→停止不加后缀不覆盖；源/目标同 libraryId 预检拒绝；目标 0 作品合法可完成；Windows 路径大小写`
- `ENOSPC/只读（S6）分型：①发布前（源读、staging 复制/校验、目标 DB、封面登记、history 备份/提交）注入 ENOSPC/只读 → failed/阶段停止，源保留（已提交目标不回滚）、不切根、报告原因；解决空间/权限后再次恢复可自动重试完成；②publishClaimed 后 final 写入/读回注入 ENOSPC → failed/publishIncomplete，重试恢复仍拒绝自动成功并报告 final 路径/人工处置步骤（保留或人工移走半成品）；仅恢复复核 final manifest 完整等于源期望才认已发布继续；不得笼统写“重试恢复可完成”`
- `Android 写探针模拟：journal 记录 probe 路径，不进入目标 download/未知文件；probe 失败/清理失败中止且不留发布；非本 merge 的 .picakeep_write_probe 不误删`
- `放弃边界（S10）：targetWritesStarted==false 且 probe/staging/目标目录/目标内容/目标行/源变更均不存在时 canAbandon 可用，放弃只清 journal/.part/gate（不承诺清理 staging）；创建任一 probe/staging 后（即使未发布）canAbandon=false，任何目录创建/发布/DB/封面写入后同样 false，UI 无按钮、直接 API 拒绝，绝不自动删源/目标；恢复只清 journal 记录的 probe 本身、不改目标既有内容；清理失败保留 journal`

**E. `test/pixiv_library_merge_recovery_test.dart`**
- 覆盖 §11.3 表每个状态注入崩溃/抛错（`debugMergeStageHook` + 重建 store/gate/manager 模拟重启）：复制前/复制中、staging 校验前；文件发布前 intent、独占 create 后/claim 前、写入中/读回前、published 记录前；目录发布 intent、rename 前后；发布前外来占位冲突；目标登记 intent/commit 前后；封面登记/读回中断；源隔离 intent/rename 后/记录前、源行删除前后、隔离删中；文件夹创建各步；history 备份/主库 commit/副库 commit/记录前；locations/settings/report 写前后；**`publishClaimed` 后 final 写入/读回注入 ENOSPC/IO 错误 → 重启后仍 failed/publishIncomplete、拒绝自动成功、报告 final 路径与人工处置步骤；人工移走半成品后再次恢复→重新复制/发布可完成；若 final manifest 已完整等于源→恢复认已发布继续登记**。
- `发布崩溃后绝不把“已发布源项”当重复留源：final manifest==源时继续登记/源清理；文件半成品/外部同名/目录未知占用不覆盖不删除、failed/conflict、留源；publishClaimed 后 final 写入/读回失败→failed/publishIncomplete：恢复只认 manifest 完整等于源为已发布，否则停住不重写/不删除/不覆盖、不登记、不切根、源保留，报告路径与人工处置步骤；publishClaimed 不确定不删外部`
- `备份重试（T-M3）：备份成功、主库提交前崩溃→恢复发现 fileName/size/sha256/backupComplete 匹配→复用该备份、跳过同名 VACUUM INTO、继续成功；旧备份缺失/大小或哈希不匹配/不完整→新 attempt 唯一文件名另存、旧文件保留；备份目录不可写→停止 history、零 history 写入；重复 resume 不再生成同 attempt`
- `历史主/副崩溃；cover 失败中断；停止/恢复；两次恢复幂等：已提交目标行/文件不被重复/丢失；未提交半成品清理仅自有路径；源完整除非目标已提交+清理完成；journal 删除后 hasPending=false 且报告可读；损坏 journal 不删除不写；启动后需显式继续，不自动恢复`
- `并发（两阶段 fence）：并发入队/相关 activeRun/未完成任务在 fence 窗口→立即中止且任务不被 fence 改成 error/paused、队列无 fence 写入（静止夹具下 queue 文件字节不变；无关任务在飞只断言 fence 未写队列）；只在途加载/队列尾写/普通保存时 tail 正常收尾后可升级 hold；无关普通任务继续；后台任务页面销毁仍继续；重进同一任务观察；停止只在条目边界、不自动续跑；pack/失败收尾写报告保留 journal`
- `用户外部改动安全：发布前目标出现同名外来文件→冲突不覆盖；复制后源文件被改→不删源、failed/sourceChanged、不切根；源行被改→不删行/报告异常；目标行被改→不覆盖/停止；外部目录空竞态按已知限制记录不冒充自动防替换`

**F. `test/pixiv_library_merge_history_test.dart`**
- `真实 type 夹具（T-M1）：用真实 ensureHistoryBeforeRead + 本地扫描产生 Pixiv 本地复合 target，覆盖 type other(6) 与 sourceKey.hashCode（Pixiv 下载为 CustomDownloadedItem，type=other，sourceKey='pixiv'）；另造 type 8 复合行只作历史兼容种子（type 8 实际来自在线 Pixiv 裸 target，不是真实本地扫描产出）；精确 oldTarget/newTarget 行被映射，type 保留，其它 type/target 行不改`
- `主库映射：move oldTarget→newTarget 行写入主库并删旧行；duplicate oldTarget→目标既有 target；冲突/未映射/孤立行原样保留；重复运行无变化`
- `副库：旧行/目标行在副库时迁移到主库/合并后副库删旧及重复，主库最终一条；副库不存在不创建；主副库同 target 不同 type→只按 target 聚合，主行 type 保留；事务故障回滚不丢旧行`
- `合并规则（S8）：旧但 readEpisode 更多、较新但当前页更后→ep/page/maxPage 取较新主行（不取数值最大、不混行）；readEpisode 取累计并集；time 取最新；较新主行为 0 的合法完成态不倒退；type 取主行；主行并列按 time→readEpisode 长度→maxPage 非空→非空 metadata→主库优先的确定性；title/cover 只补空；再执行结果字节不变；同输入不同映射顺序一致`
- `重新核对阅读语义测试依据：readEpisode 累计 add/save、ep/page 首末页置 0（可用真实 reader 触发或同等写入路径）；测试断言符合真实数据，不把旧“maxPage 最大/主行优先更多已读”谬误固化`
- `不误改：在线裸 illustId（含 type 8 target=裸 id）、local_work::、local_download::别的来源、current_download::、非目标 type、本地收藏库/表、local_trash 全部行哈希/字节不变`
- `备份（T-M3）：成功备份写 fileName/size/sha256/backupComplete；备份成功主库未提交崩溃→复用；缺失/不匹配→新 attempt，旧备份保留；备份失败/不可写→无任何 history 行写入且阻止切根；备份可独立只读打开`
- `并发屏障：历史阶段进入后 addHistory/saveReadHistory/ensureForLocalRead 等待，release 后旧 target 写重定向 newTarget；删除 remove/removeMany/clearHistory 被拒；排队的 add/save 不丢且顺序不产生旧孤儿；非相关正常执行`
- `旧页面写（S8 定向）：切根后旧页继续 saveReadHistory（target=oldTarget）→ 写 newTarget、更新最新 ep/page、旧 target 无新行/无孤儿；目标读取更多 readEpisode + 排队 save 后并集不丢；同旧 target 多来源（add/ensure/migrate/save）并集不丢、ep/page/maxPage/time 取较新写入、title/cover/type 保留主行；addHistory/ensureForLocalRead 对已存在 newTarget 不覆盖进度；新 target 不存在时以 newTarget 插入`
- `alias 生命周期：切根提交后注册（move+duplicate，冲突/未处理不登记），释放 barrier 后仍保留到进程结束（同进程新写/删按 alias 解析）；remove/removeMany 合并完成后按 alias 删除 newTarget 不删旧孤儿；merge/journal 活跃时 remove/removeMany/clearHistory 被拒；**连续两轮合并：第一轮 A→B、第二轮 B→C（同进程，A/B 旧页仍打开）；A 的 saveReadHistory/add/remove 经传递解析落 C，不复活 A/B 孤儿行；alias 表可保留 A→B、B→C；环 A→B→A 或超过最大深度的异常输入拒绝写入并报告，不无限递归**`
- `init（T-M5/P-M2 + 冷启动互等）：①merge barrier 持有期间调用 HistoryManager.init() 复用已初始化状态/等待在屏障前已开始的普通 init，无写、无 dispose 活动句柄；②merge 开始前在飞普通 init 会被等待完成再取 writer；③**冷启动 pending journal（无已初始化连接）+ 后台 warm-start init 在飞 + 用户显式 resume：以超时（如 10s）断言非互等、resume 完成；冷启动 init 走无等待只读/惰性路径快速返回、不做 DDL/ALTER/reconcile、不写 history（文件/行快照哈希不变）；init 后可用 find/getAll 读历史；不 dispose 活动句柄；resume 只用自己专用连接**；④pending journal 下打开设置/恢复（app_settings.dart:245、cover_startup.dart:53-62 路径、managed_data_root_resolver.dart:270）不破坏/不使用已 dispose 句柄；⑤merge 历史阶段用自有专用可写连接（init 后仍可读写，draining 排队写不落只读句柄）；⑥test/flutter_test_config.dart 新 guard 与 init 兼容`
- `异常：目标已有 newTarget 自定义 type 时按普通目标行合并（不再按非 8 跳过）；解析/写入异常失败回滚不覆盖；image_favorites 存在 old/new target id 只审计不变；HistoryWriteBarrier 重入/死锁超时测试`

**G. `test/pixiv_library_merge_ui_test.dart`**
- `设置页新入口文案/位置与旧「转移到新目录」「把旧的 Pixiv 下载搬过来」不同；旧 M2/M1 入口不变；待恢复/报告/残留入口常驻显示；启动恢复提示（可解析 journal、损坏 journal）不自动 resume、不挡应用锁/引导、退出后仍可从设置进入`
- `选目标→只读预检：展示源/目标、可迁移/重复/冲突/未处理计数、相关未完成任务数量/状态/指引、阻塞项与指引；有阻塞时开始按钮禁用；非法路径提示；预检不写盘（用注入假 preflight 断言未调用 runner）、不调用写探针`
- `确认对话框包含移动/保留/切根/不可回滚/不在库中展示/返回不停止关键信息；取消不启动；确认后调用 runner`
- `进度态（P-M2）：不出现初始虚假 2%；报告当前项/计数/字节；停止按钮文案表明当前作品完成后停止；运行中返回只确认「返回后台继续」且不调用 stop；页面 dispose 不取消任务；重进可绑定同一 controller/任务观察；显式停止仅条目边界生效、停止后不自动继续`
- `结束态：成功显示当前根=目标、报告/残留入口、固定摘要“源根保留的重复/冲突/非 Pixiv/未知项 N 项，仍在原路径，不在应用库展示；目标既有保留项不动”；部分完成显示失败/未处理、当前根仍源、继续合并/报告/残留入口；publishIncomplete 显示 final/staging 路径与人工处置步骤（保留或人工移走半成品），不显示自动成功承诺`
- `报告页/逐项保留（P-M4）：从持久 JSON 渲染成功/重复/冲突/失败/未处理及 retainedItems；源非 Pixiv 行/未知项/目标非 Pixiv 行/目标未知项具体路径、side、reason、status、exists/accessible 可见；目标未知项按 folder 折叠可展开到具体路径；筛选/复制按钮可点；关闭重开/重建后仍可读；空/损坏报告不崩溃`
- `残留页（P-M3）：列表、目录/文件只读查看、路径复制；导出选中/全部成功且逐项成功/失败；Android 默认根可列可导出；目标不可写明确失败并保留源；导出不覆盖；**选导出目录为 sourceRoot/targetRoot/其子目录/指向根内的符号链接→失败且不创建任何导出目录/文件/manifest、提示另选；选根外父/兄弟目录→成功；目标不可写→失败无残留**；报告每项 sourceAccessible 实时刷新；`查看源根保留项` 从完成页/报告/每项可达`
- `放弃（S10）：targetWritesStarted==false 且 probe/staging/目标写入均不存在时按钮/确认可用，确认只清 journal/.part/gate（不承诺清理 staging）；probe/staging/目录/发布/DB/封面任一创建后不出现按钮且直接请求失败；停止/恢复/失败态不误出现自动回滚按钮`
- `M2 对话框：无 journal 的预检失败不显示“日志与两边资料都已保留”；存在 journal 的失败仍显示可重试/继续（更新/新增用例）`
- `窄屏/大字号（至少 320 宽 / textScaler 1.3~2.0）无溢出，关键按钮可命中；不依赖 SnackBar；历史删除被拒时给可读提示`

**H. `test/pixiv_library_merge_regression_test.dart`**
- `M2 空目录迁移成功仍：目标必须空（目标已有任一文件/隐藏文件/空壳拒绝）；成功后删源、写 roots/redirects、trash/cover 重定位、settings 切换；M2 路径校验行为未变`
- `M1 归位仍按旧行为（现有测试回归）；合并后 residualRoots 使 M1 检测不把源残留当待归位（过滤由 pixiv_download_root.dart），显式重选源（remember）才移出 residual；remember 在 merge 活跃时拒绝`
- `既有测试 guard 回归（fail-closed）：集中 test/flutter_test_config.dart::testExecutable 安装显式 allow guard 可覆盖绝大多数旧测试（如直接 PixivLibrary.initialize() 的 local_library_cover_resize_test.dart:78-80、download_background_queue_test.dart:41-49、download_enqueue_receipt_test.dart:139-140、pixiv_folders_page_test.dart:60-63，以及 pixiv_library_test、pixiv_root_move_progress_test、pixiv_download_migration_test、pixiv_folder_cover_integration_test、pixiv_download_dir_tile_resume_test、pixiv_download_target_queue_test、download_migration_write_lock_test、local_library_scan_migration_artifacts_test、migration_checkpoints_test 等）；**但显式置 null 会覆盖集中 guard，不能靠集中配置“无需改任何旧测试即可全绿”**：`test/pixiv_library_maintenance_test.dart`（:23/:30/:373 置 null、:371 临时 true）与 `test/pixiv_root_recovery_test.dart`（:70 tearDownAll 置 null）必须小幅回归修改为显式 allow guard 的安装/恢复；临时拒绝在 finally/tearDown 恢复 allow 而非 null；tearDownAll 恢复/重装集中 guard；断言维护临时阻断仍生效（root-migration deferred）、tearDown 后 provider 为 allow 非 null（不泄漏）；执行前 grep `rootWriteBlocked\s*=\s*null`（test/ 全量）找全所有同类旧测试并同样处理（至少这两份）；两份旧测试与 config 纳入 §4.4 C 所有权与回归验收；专项 pixiv_library_merge_gate_test.dart 保留清空/reset provider→拒绝、finally 恢复 allow guard（非 null）用例，验证未安装即拒；生产不安装 allow-all`
- `未迁移/目标 0 作品/Windows 大小写/真实旧 type 夹具/大夹具规模/导出目标不可写/后台停止恢复 等场景跨回归覆盖；不把真机未验当通过`

### 13.3 回归与命令（执行阶段运行；写计划阶段不执行任何测试/构建）

- **命令形态（只读实测的 --help）**：`dart analyze --help` 为 `dart analyze [arguments] [<directory>]`，每条命令只接**一个**目录或文件；`flutter analyze --help` 为 `flutter analyze [arguments]`，不接受路径位置参数。Windows PowerShell 不展开通配符。因此不得写“`dart analyze <多个路径>`”“`dart analyze test/*.dart`”或给 `flutter analyze` 传路径；一次只传一个文件，循环逐文件调用。
- **逐文件测试（一次一个路径）**：执行前先落 8 个新测试文件，然后对每个测试**单独调用**（含回归的每个文件）。示例：
  ```powershell
  $log = 'D:\temp\pixiv_merge_verify'; New-Item -ItemType Directory -Force $log | Out-Null
  $tests = @(
    'test/pixiv_library_merge_content_test.dart',
    'test/pixiv_library_merge_preflight_test.dart',
    'test/pixiv_library_merge_gate_test.dart',
    'test/pixiv_library_merge_execute_test.dart',
    'test/pixiv_library_merge_recovery_test.dart',
    'test/pixiv_library_merge_history_test.dart',
    'test/pixiv_library_merge_ui_test.dart',
    'test/pixiv_library_merge_regression_test.dart'
  )
  foreach ($f in $tests) {
    $name = [IO.Path]::GetFileNameWithoutExtension($f)
    & flutter test --concurrency=1 $f *> "$log\test-$name.log"
    "test`t$f`t$LASTEXITCODE" | Add-Content "$log\results.tsv"
  }
  ```
  回归逐文件执行同一循环，路径为 `test/pixiv_library_test.dart`、`test/pixiv_root_recovery_test.dart`、`test/pixiv_root_move_progress_test.dart`、`test/pixiv_download_migration_test.dart`、`test/pixiv_library_maintenance_test.dart`、`test/pixiv_folder_cover_integration_test.dart`、`test/pixiv_download_dir_tile_resume_test.dart`、`test/pixiv_download_target_queue_test.dart`、`test/download_migration_write_lock_test.dart`、`test/local_library_scan_migration_artifacts_test.dart`、`test/migration_checkpoints_test.dart`；每个文件一条 `flutter test` 命令、记录退出码/日志，不用通配符或一次多路径。其中 `pixiv_library_maintenance_test.dart` 与 `pixiv_root_recovery_test.dart` 须先按 §13.2 H 做 guard 小改（显式 allow guard 安装/恢复，不再 `= null`）再跑回归，不得以集中配置“即可全绿”跳过。Windows 测试使用 `--concurrency=1`（现有测试说明 `docs/架构/00-总览.md:184`），此参数不是路径数组。
- **lib 静态检查（P-M5 逐文件 + 基线）**：对 §4.2 每个新 `lib` 文件与 §4.3 每个被修改的 `lib` 文件，**改动前**用 `dart analyze <该单文件>` 记录基线退出码/原始 issue；改动后再用同一命令逐个调用，并逐文件记录差异。新文件要求 0 issue；既有文件要求**该文件 0 个新增 issue**（基线已有 issue 不消失不算新增，但必须原样记录；全局总数不可跨基线混比）。示例：
  ```powershell
  $libFiles = @('lib/foundation/pixiv_library_merge_models.dart', 'lib/foundation/history.dart', 'lib/foundation/online_download_manager.dart') # 实际执行时列出全部触碰文件
  foreach ($f in $libFiles) {
    $name = ($f -replace '[\\/:]', '_')
    & dart analyze $f *> "$log\analyze-after-$name.log"
    "analyze-after`t$f`t$LASTEXITCODE" | Add-Content "$log\results.tsv"
  }
  ```
  基线同循环、`analyze-before-*` 日志；每个既有文件逐文件 diff 输出 issue 集合，新增 issue 数必须为 0。新增文件无基线，必须输出无 issue。不把 `dart analyze` 后接数组/多个路径/通配符；`--fatal-infos` 等既有项目配置如适用须两轮沿用同一命令。
- **测试文件静态分析**：测试文件不逐文件跑 `flutter analyze <路径>`（该命令不接受路径）；选项 A（本计划冻结）：对整包执行 `flutter analyze --no-pub` 一次（改动前、改动后各一次），保存完整原始输出/退出码，**按触碰测试文件的路径逐行过滤**比较该文件的 issue，要求每个触碰测试文件 0 个新增 issue，并记录基线。不要将整包原有 issue 数为 0 作为前提，也不拿整包总数跨基线混比。备选逐文件 `dart analyze <单个测试文件>` 仅当当前环境无 `dart:ui`/flutter_test 误报；若有，按同文件基线排除并注明为环境噪音，不能把噪音误报为代码问题。两种口径不得混写成一次 analyze 多文件。
- **基线/回写证据**：每个命令记录文件、命令原文（单路径）、改动前/后退出码、原始输出日志、逐文件 issue 差异；回归及新增每条命令退出码必须为 0（基线 issue 使退出码非 0 时同时记录“无新增”比对，不被误写为全 0）。执行阶段必须把这些日志/摘要写入 §17 回写；“未运行/未授权/真机未验”按实写，不得假绿。静态分析中的已知基线问题不得通过删断言/加 ignore 掩盖。
- 测试必须先对旧实现/错误实现可红：新增测试在实现前先落可失败断言（或注入旧/缺失行为验证红），不得只断言 widget/text 存在；UI 断言几何/可点击性/滚动不溢出；文件/DB/历史断言用独立读取核对。
- **禁止**：`flutter build ... --release`、任何 release 安装辅助、`adb uninstall`/删除用户数据、真实用户目录迁移/真实设备测试（除非用户明确授权并满足 AGENTS 安装约束）；本计划当前不运行这些命令；仅列验收方法供执行/验收阶段使用。
- 构建/真机（如后续用户明确授权并需要上机）：只允许 `flutter build apk --debug|--profile` / `flutter build windows --debug|--profile`；装机前确认 APK 存在、明确设备 ID、先读设备型号为 K30 系列（项目 `交接待办.md:6` 的装机约束）、保留用户数据不卸载。真机项：Android scoped storage 选择目标目录/权限失败提示、写探针清理及不被扫描、真实大库复制时 UI 流畅度/后台中断恢复；Windows 大小写/保留名/重命名重试/路径选择器、真实大库中断恢复；两项均未做时执行回写必须标“未验证/真机未做”，计划状态按 G4/G5 规则不得写已完成全部。真实用户数据迁移必须另行获得用户明确授权，测试只用隔离夹具。

## 14. 执行阶段、依赖顺序与文档回写

### 14.1 执行顺序（G2 通过后才开工）

> 本计划保持单份文件；执行按以下里程碑串行合入（同一时点每个文件只有 §4.4 的唯一写者；并行仅限不重叠文件）。每个里程碑是合入/验收点（非 git 强制提交），未接受该点验收不得开始依赖它的高层编排。

1. **M0 开工前置（G2 后）**：确认审核人/日期、将顶部状态改为 `待执行`，执行者开工时改 `执行中`；确认 worktree；**记录全部触碰 lib 文件改动前 `dart analyze <单文件>` 基线**（§13.3）、测试整包 `flutter analyze --no-pub` 基线；冻结模型/reason/报告/journal schema 与 gate/history barrier API（A/B/C/E 联审）。验收：基线/命令/环境可查、接口契约同行评审、未写用户数据。
2. **M1 只读内核**（§4.1 P0-A，A/B）：models/content/worker、只读预检（含 T-M1 真实 type 夹具、T-M4 redirect/副本阻塞、S2/S3/S7）、内容 manifest/ZIP、报告/preflight schema（含 `retainedItems`）；写 A/B 测试并红绿。验收：A/B 组测试通过、新文件 analyze 0、预检零写盘。**合入点**：纯函数/只读计划冻结。
3. **M2 写闸门与启动**（§4.1 P0-B，C 主 + G 写入口适配，文件不重叠）：gate（含 GUI/headless 共用的 `installAtStartup()`）、`HistoryWriteBarrier` + `HistoryTargetAliasRegistry`、`HistoryManager.init` 等待/复用改造、启动 fail-closed/checkpoint/提示数据、locations/pixiv_library/download_root、**两阶段 queue fence**（admission→activeRun/未完成检查→在途 tail 正常收尾→同步临界升级 hold；无 pauseAll/无 saveQueue/不改任务状态）、§10.4 全部入口（含历史 init/搬移）拒绝/等待/跳过与 closed 测试、`test/flutter_test_config.dart` 集中测试 allow guard；A/B 契约只读。验收：C 组与写入口拒绝/并发/后台/历史 barrier/init 测试、M1/M2/M4 原有回归、分析 0 新增。**合入点**：所有进入 M3 前的门禁已生效。
4. **M3 执行/恢复**（§4.1 P0-C，D 主 + E remap，不重叠）：高层共享状态机、文件夹映射（S3 确定性）、staging→校验→文件独占/目录 rename 发布→目标 DB→封面严格登记读回→源清理；`publishClaimed` 后 final 写入/读回失败→`failed/publishIncomplete`（不自动重写/删/覆盖；仅 manifest 完整等于源期望才认已发布；人工处置半成品后恢复）；history 精确 target/主行/备份复用/barrier、切根提交时 alias 注册与旧页写并集合并；停止/重试/安全放弃（仅 probe/staging 创建前）；cutover T-M4、residual 过滤（S1）；D/E 测试及 recovery/ENOSPC 分型/外部冲突矩阵。验收：D/E 测试与集成恢复测试红转绿、禁止提前切根、N=0 空目标合法、历史重试幂等、publishIncomplete 重试不假成功。**合入点**：真实台账可恢复，再开 UI 暴露。
5. **M4 文件与用户可见闭环**（§4.1 P0-D/P0-E，D/F）：目标新 identity/排序/不建空夹（随 M3 已冻结契约），合并页、报告页（retainedItems）、残留页/导出（P-M3）、启动恢复 Host、设置/进度/返回/停止接线、M2 提示 P1；UI/widget 测试；F 文件独占。验收：G 组 UI/残留/后台/导出测试、窄屏/大字号、无 Snackbar 依赖。**合入点**：页面可达报告/残留。
6. **M5 验收收口**：A–H 全部新测试逐文件复跑；回归逐文件；§13.3 逐文件 `dart analyze` 对照 M0 基线（新文件 0、既有 0 新增）；触碰测试整包 analyze 对照基线；复跑 §13.1 与 §1.2/§13.1 逐条；更新 §14.3 文档并追加 §17 事实/经验层（未验如实）。**最终**：G4 独立审执行通过才可标 `已完成`；否则 `部分完成`/退回修复；真机未验不冒称。

### 14.2 回写/验收门禁

- 本计划当前状态为 `草稿（修订三版；待 G2 定向复审，未授权执行）`；本任务不把状态改为 `待执行`；G2 通过由主代理更新状态（记录在计划回写/任务书），执行者开工前置 `执行中`。
- 执行中如发现与计划事实冲突（例如某文件当前行号/符号变化、实现路径不可行），停止并向用户/主代理说明，不擅自扩大范围；允许在回写区记录并另开修订/修复流程，不修改本计划原文（除顶部状态/最后修改时间与 §17 回写）。
- 失败/部分完成另开修复计划；本计划只追加回写。当前未完成任何实现/测试。

### 14.3 执行完成后应更新的文档（执行阶段权限；当前写计划任务不做）

- 执行阶段若契约/现状改变：在 `docs/架构/00-总览.md` 模块/数据流/已知坑中补充合并模块、写闸门不变量/已知限制与测试布局，并纠正过时的 Pixiv 设置槽 `152` 为 `146`（现状 `docs/架构/00-总览.md:148,189` 错；`pixiv_download_naming.dart:30` 为 146）；按 AGENTS 若无模块页可新建简短 `docs/架构/pixiv-library.md`（只写当前契约/坑/测试布局，写明本次核实范围）并在总览索引；不复制整篇旧资料。回写必须包含 §13.3 的逐文件基线 issue/改动后差异、命令原文/退出码/日志位置和未运行项。
- 未完成/真机未验项写入 `交接待办.md`（仅还未闭环的；成功后移出已完成；每条带要做什么/为何未完成/如何验证）；`image_favorites` 审计结论（若发现需跟进）登记。
- 本计划回写区追加事实/经验层；不修改调研报告（参考稿保留其适用状态，若实现与原调研事实不符，在本计划回写并考虑另建修正调研文档）；不批量搬迁旧文档；不改已执行计划。
- 若新增真实设备验证项：保留具体步骤/结果/未做原因；未做不得宣称已验证。

## 15. 风险与注意事项（重点）

1. **数据安全优先级**：M2/M1/M4 的旧行为与测试必须零回归；任何覆盖目标已有数据/提前删源/把中断残留当重复/封面未确认就删源/启动漏装屏障的路径都是阻塞级。应用内保证绝不主动覆盖目标已有内容；外部目录空目录竞态单列（见第 8 条）。
2. **`pixiv_operations` 维护陷阱**：不要在根 DB 写未知 kind/复用表；维护会返回 `unrecognized-completion` 并中断压缩（`pixiv_library_maintenance.dart:69-100, 166-177`）；所有合并状态放独立 journal。
3. **M1 复活源根**：`pixivRelocationSourceRoots` 在 `pixiv_download_root.dart:87-99` 中读取 locations 的 residual 过滤（不是 locations 过滤）；`rememberPixivLibrary` 仅在 merge 非活跃/用户显式登记时移出；否则 M1 的“把旧的 Pixiv 下载搬过来”会重新取用源根残项（`pixiv_download_migration.dart:900-1233`）。
4. **App.dataPath/默认根与 M2 校验冲突**：合并路径校验不得照搬 `pixiv_library_locations.dart:162-167`；独立规则只允许 `App.dataPath` 内**唯一**的 `<App.dataPath>/download_pixiv` 默认根，拒绝 `App.dataPath` 自身/祖先、`App.dataPath/download`、其它内部目录（即使自称 registered/current/真实 Pixiv 位置）/普通根共用；外部用户路径仍按全部安全条件；不顺手改 M2。
5. **历史主/副库非跨库原子**：备份按 attempt 唯一名、fileName/size/sha256/backupComplete 记录；恢复先复用有效备份（成功备份但提交前崩溃不得重复同名 VACUUM），缺失/不匹配才新名另存、永不覆盖；主后副+幂等规则；同 target 不同 type 只按 target 聚合且 type 取主行；`readEpisode` 并集、`ep/page/maxPage` 取最近主行（首末页置 0 合法，不得取最大）；`image_favorites` 不确定不盲改只审计；history 从备份前持 writer 到 cutover 提交成功（settings 写并复核、journal `cutoverDone`）并登记 `HistoryTargetAliasRegistry` 后才释放，alias 保留到本进程结束；旧页 save 经 alias 写 newTarget 并按 §9.2 合并（`readEpisode=存储∪本次`、`ep/page/maxPage/time` 用较新写入、不得整值覆盖丢已读）；删除/导入在 merge 活跃时拒绝、完成后有 alias 也解析到 newTarget；alias 解析传递到最终 target（A→B→C）并带环/深度保护，两轮连续合并旧页写最终 target 不复活旧孤儿；冷启动 pending 的 `init()` 走无等待只读/惰性路径（不写、不 DDL/reconcile、不等合并），resume 只等在屏障取得前已开始且不依赖合并完成的普通 init，避免互等；`HistoryManager.init()` 在 pending journal 或 barrier armed/held 时等待/复用、不重开/释放活动句柄、不建表/ALTER/搬移删行（冷启动只读分支除外，§10.5 e），merge 用自持专用连接；旧冲突行保留需 UI 文案/报告。
6. **ZIP 安全/资源**：不调用过滤后的 getIndex，不整 zip 哈希代替内部哈希，不落地解压；zip-slip/加密/损坏/重名/zip bomb 限额；`archive` 依赖现有不新增；大文件流式哈希避免 OOM；压缩包路径名字体/编码边界由字节/规范化处理，安全失败优先。
7. **Android scoped storage/写探针/残留取用**：预检不调用 `ensureWritableDownloadDestination`/probe（会写且可能建目录），只读权限状态；probe 仅持锁+journal 后（创建前先持久化 `targetWritesStarted=true`，probe 创建即越出放弃窗口），专属前缀独占创建/清理/记录；`ensureWritableDownloadDestination` 非 Android 不探针（`internal_directory_browser.dart:734-736`），权限文案有限；不能臆造 SAF/URI/新平台 API。默认 `<App.dataPath>/download_pixiv` 位于私有目录，必须通过应用内残留页/导出到用户可选目录取用；导出目的地 canonicalize 后拒绝等于/位于源根或目标根内（含子目录/符号链接），拒绝/不可用不创建任何导出目录/文件/manifest、零写入，仅允许两根之外可访问目录；导出不删源/不改源/不覆盖/目标不可写明确失败。真机项未验如实记录。
8. **Windows 文件系统与发布语义**：大小写不敏感比较（路径/同名后/重名 ZIP 条目）、保留名/非法字符/240 UTF-8 字节（后缀完整按码点截断）、`retryWindowsRename` 仅用于目录发布。**文件形态绝不 rename 覆盖**：先 `File.create(exclusive:true)` 独占创建 final，再写 staging 字节、flush、读回核验；失败保留源、不删外部、不登记。目录形态先检查再 rename，Windows 对已存在目标失败；**POSIX 外部/手工在检查后创建同名空目录的竞态可能被 `Directory.rename` 替换，Dart 无原子 no-replace 原语，属已知限制，验收不承诺原子防替换**；非空目录/普通文件竞态 rename 失败、外部不变/源保留。应用内 gate 无内部竞态、绝不主动覆盖目标已有内容。不假设 NFC/NFD 等价，按真实文件系统占用与大小写比较加后缀。
9. **磁盘满/ENOSPC/IO 错误与备份**：逐点注入 ENOSPC/只读失败并按位置分型：**发布前**（源读、staging 复制/校验、目标 DB、封面登记、history 备份/主/副提交）失败→failed/阶段停止，已提交目标不回滚、源不删除非全成功；解决空间/权限后再次恢复可自动重试完成；**`publishClaimed` 后 final 写入/读回失败**→`failed/publishIncomplete`，只有恢复复核 final manifest 完整等于源期望才认已发布，否则停止、保留源/staging、不自动重写/删除/覆盖该 final、不登记、不切根，报告列路径与人工处置步骤（保留或人工移走半成品），须人工处理后再恢复才可能完成；不得笼统承诺“重试恢复可完成”。所需空间 `estimatedRequired = moveBytes + max(64 MiB, ceil(moveBytes*5%))` 只基于 move 字节一次计算；未知可用空间不当作充足；清除自有 staging/quarantine 只限可证明归属，不影响源/目标其它内容；history 备份失败/无法写新名绝不动 history；备份成功/主库提交前崩溃复用有效备份，不得重复同名 VACUUM。
10. **外部/并发改动**：本应用内 gate 与 §10.4 封闭清单覆盖在线队列、扫描、封面、历史（含 `HistoryManager.init()`）、下载/回收站/导出/本地库/Venera/服务写入口与 M1/M2/M4/维护；队列 fence 为两阶段栅栏（admission→相关 activeRun/未完成检查→在途 tail 正常收尾→同步临界升级 hold），不暂停、不写队列、不改任务状态，释放只清自有状态，无关普通任务继续；相关性不因共享全局 `download_queue.json` 误判；队列字节恒等只在静止夹具（无外部写者/无关在飞任务）验证，有无关任务时只断言 fence 未写队列；hold 拒绝门按路径/任务/条目相关性限定：`_saveQueueNow` 不整体拒绝（无关任务正常保存/入队成功，仅拒绝会改相关任务条目/相关状态的写；相关任务条目保持 hold 锁定快照 byte 不变）；`_upsertDownloadRecord`/`_openDownloadDb` 写路径/目录改名仅根/路径/相关任务命中拒绝、根外无关放行；但用户文件管理器/其他进程修改不可控——每步前 manifest/哈希重校验，文件独占创建、目录竞态限制如上，检测冲突/异常即停止、保留源、不登记；不声称拦截所有外部进程/原子防目录替换。
11. **UI 误导演示**：不沿用 M2 固定 2% 初始值和“日志与两边资料都已保留可继续”的无条件文案；新页面明确“重复/冲突留源且不在库中显示/可能打不开旧历史/不自动回滚/源根退出”；返回仅收页不停止（唯一“返回后台继续”），停止只在显式按钮/条目边界且不自动继续；报告/保留项逐项/残留导出入口持久可达，不依赖 Snackbar；封面失败不算成功；`failedReason='publishIncomplete'` 显示 final/staging 路径与人工处置步骤（保留或人工移走半成品；不自动删除/覆盖/重写），不承诺自动恢复成功。
12. **范围控制**：不新增依赖、不改公共签名/默认值/构建配置；只新增列出的文件与最小入口守卫；新增与修改代码遵循项目注释“必要、准确、同步”，复杂提交点注释说明原因；不将未验证标完成；若发现实现需要改公共 API/构建/依赖或数据模型（如历史/DB schema）→ 停下向用户/主代理确认并另立计划，不擅自扩展。

## 16. 执行约束

> 以下 B 区原文照抄自 `D:\Flutter_Projucts\Doc_skill\计划模式规范草案.md:310-325`，不改变语义；后附本项目执行约束。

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

**本项目执行约束（在 B 区原文之上追加，不改变原文语义）**：

- **状态/门禁**：状态机 `草稿 →（独立审计划 G2 通过后，由主代理/流程置）待执行 →（执行开工前，执行者置）执行中 → 部分完成 / 已完成 / 已废弃`。G2 未通过前禁止执行任何实现/测试/配置/迁移动作；`已完成` 仅限 G4 独立审执行通过且本计划所有验收项（含声明的真机项）完成；未做真机/未验假设时必须如实 `部分完成` 并在回写区与待办记录；当前任务（写计划子代理）不改状态为 `待执行`/`执行中`/`已完成`。
- **只允许 debug/profile 构建**：禁止运行或推荐 `flutter build ... --release`、任何 release 安装辅助、任何等价的发布构建；如需构建只允许 `flutter build apk --debug|--profile` 或 `flutter build windows --debug|--profile`（以及允许的 desktop debug/profile），且仅用户明确授权后执行。禁止 `adb uninstall`、未经确认路径的 `flutter install`、卸载/清除应用数据的操作；开机/装机前先确认 APK 存在、指定明确设备 ID、读设备型号（项目装机仅 K30 系列，见 `交接待办.md:6`），保留用户数据。
- **未经用户明确批准不执行真实用户迁移或真机验收**：本计划全部自动化测试用隔离临时目录/夹具与假数据（不指向真实 `App.dataPath` 用户库、真实设备、真实 `history.db`/`local_favorites`/垃圾箱）；不操作真实用户数据/数据库；真实设备验证/真实用户库合并在用户单独明确授权前只列为未验证项，不得用真实数据试跑；`release`、发布配置、安装、持久提交等同样按用户授权边界。
- **不改公共 API/默认值/构建配置/依赖**：不修改现有函数签名/默认值/序列化兼容格式/设置槽/构建配置/`pubspec.yaml`/`pubspec.lock`/CI/发布脚本；不新增/升级依赖。本计划允许的改动仅限新增文件与 §4.3 列明的最小入口守卫/新增符号；如实现过程中发现确需改公共 API、数据库 schema、默认值、构建配置或依赖，必须先停下向用户/主代理确认并把具体改动、风险、门禁列出，不得擅自改。
- **不改旧语义与既有文档**：不得改 M1/M2/M4 既有迁移语义、`pixiv_operations` 既有结构/kind/维护、本地收藏/回收站既有契约；不得修改调研报告、既有已执行计划、其它无关计划/架构/待办（执行阶段允许按 §14.3 同步本次相关文档与回写）。
- **不越界/保护工作树**：开工前确认当前 worktree 状态，不覆盖/删除别人改动；不得 `git checkout`/`git reset`/`git stash`/`git clean` 或任何会无差别丢弃工作树改动的命令；不操作真实设备/数据库；不提交/推送（除非用户明确要求）；不新增或修改公共文件以外的无关配置。
- **只追加回写/证据诚实**：只能改顶部状态、最后修改时间并按“执行者 + 时间”追加回写区，不覆盖原计划/旧回写；事实层每次必填、经验层按触发填（未触发写“本轮无”）；测试数字、复跑命令、验证范围与未验证项必须真实可追溯；不得假绿（断言必须正向、可失败、覆盖行为/几何/数据库/文件）；不把代码完成但未真机/未审 G4 写为全部完成。
- **安全边界**：不得删除/移动源根中任何不属于本 merge 成功项或尚未满足目标提交校验的文件；不得覆盖目标已有内容；不得在预检/只读阶段写盘；不得自动滚动回已成功项；不得调用源/目标回收站重定位/源封面 retire；不得把未知文件当迁移产物清理；遇到 journal 损坏/权限/空间/并发异常时保守停止并保留现场，向用户报告。

## 17. 执行结果回写

执行 AI 在完成本计划后，必须在此处写回执行结果，且不得删除或覆盖原计划内容。
若计划被多次执行或多轮反馈，每条结果需带“执行者 + 时间”分隔，依次追加，不覆盖既有记录。

### 执行者：<执行时填写> · 时间：<执行时填写>

**事实层（每次必填）**

- 验收/测试流程：
- 实际完成了什么：
- 本轮执行边界（明确“覆盖了什么”与“本轮明确未覆盖什么及原因”）：
- 大概执行过程：
- 是否遇到问题：
- 是否有未完成事项：
- 相关文件或结果位置：

**经验层（按触发条件填，未触发标“本轮无”）**

- 架构决策与理由：
- 接口/行为契约：
- 根因推理链：
- 踩坑与“不要再走的路”：
- 技术约束/铁律：
- 模块职责演变：
- 残余风险/未验证假设：

---

备注（写计划子代理初版；计划修订子代理 2026-12-26 完成第一次修订；计划修订子代理 plan-fix-2 2026-12-26 完成修订二版；计划修订子代理 plan-fix-3 2026-12-26 完成修订三版）：
- 本文件是本任务唯一写入的文件；未修改任何源码、测试、配置、依赖、调研报告、架构页、待办或其它计划。
- 当前未执行任何测试、构建、安装、真实迁移；状态为 `草稿（修订三版；待 G2 定向复审，未授权执行）`；G2 通过前不得执行。
- 本修订版（修订三版）仅做只读代码核对与文档修改；G2 最后一轮小修请求的 3 项 must-fix（M1–M3）与 S1/S2 已逐项回写，仍待定向复审；未验证真机/用户真实数据。

---

### 执行者：执行子代理（A/B/C/D/E/F/G/M5）· 主代理统筹 · 时间：2026-12-27 04:14

> 本段按「事实层 / 经验层」追加，不改写上方计划正文、B 区与旧模板；G4 独立审执行（未参与实现）的结论也仅记于本段。最终状态以当前工作树为准（HEAD `6780cd9` + 本轮未提交改动），证据在仓库外 `D:\temp\pixiv_merge_verify\`。

**事实层（本次回写）**

- **验收/测试流程**：
  - 最终 M5（2026-12-27 03:52–04:04，Flutter 3.41.6 / Dart 3.11.4，`PUB_CACHE=D:\DevCache\pub`）逐文件 `flutter test --concurrency=1 test/<单文件>`。汇总 `D:\temp\pixiv_merge_verify\m5-final-summary.md`、`m5-final-test-results.tsv`、`m5-final-analyze-results.tsv`，原始日志 `m5-final-*.log`。
  - 8 个新测试文件逐文件 exit 0，共 **217 通过 / 0 失败**：content 30、preflight 49、gate 33、execute 9、recovery 19、history 27、ui 32、regression 18。
  - 11 个必跑旧回归：9 个 exit 0（共 164 条通过；另 exit 1 的 write_lock 中 8 条通过，合计 172 条通过）：`pixiv_library_test` 33、`pixiv_root_recovery_test` 26、`pixiv_root_move_progress_test` 16、`pixiv_download_migration_test` 42、`pixiv_library_maintenance_test` 20、`pixiv_folder_cover_integration_test` 14、`pixiv_download_dir_tile_resume_test` 3、`local_library_scan_migration_artifacts_test` 3、`migration_checkpoints_test` 7。另 2 个文件 exit 1：`test/pixiv_download_target_queue_test.dart`（+0 -1，test 59:23 的 finally 删除系统临时目录抛 `PathAccessException errno=32`，无断言失败输出）、`test/download_migration_write_lock_test.dart`（+8 -1，tearDownAll 189:21 清理同签名）。两者在本轮及仓库外 HEAD `6780cd9` 副本复现同签名（`m5-head-baseline-*`、`g-baseline-*`），属基线既有 Windows 清理环境失败，非本次合并引入；2026-12-30 已修并复测通过（见 §22）。
  - 可选旧测试 `test/onboarding_page_test.dart` 26/0、`test/pixiv_folders_page_test.dart` 7/0，均 exit 0。此前 M5 另 26 个聚焦旧测试：22 个 exit 0；4 个为 HEAD 基线可复现失败（`download_background_queue`、`download_enqueue_receipt`、`reader_full_workflow_022` 为 Windows teardown 清理；`cover_owner_bindings` 为 HEAD 既有断言失败 +17 -1 line 462），不在本轮修复范围。
  - 静态：逐文件 `dart analyze <单文件>` 64 个（14 新 lib + 34 改 lib + 3 个 part 宿主 + 8 新测试 + 3 个改测/支持 + 2 个可选旧测试）全部 exit 0 / 0 issue / 0 新增。整包 `flutter analyze --no-pub` exit 1 / 2171（149 error / 41 warning / 1981 info），与 M0 基线逐条一致（新增 0、消失 0）；触碰 64 文件 0 issue。见 `m5-final-analyze-results.tsv`、`m5-final-flutter-analyze-stats.json`、`m5-final-flutter-analyze-touched.tsv`。
  - **未运行**：build、安装、真机/桌面实机、真实迁移、全量旧测试（最终 M5 只跑 8 新 + 11 必跑 + 2 可选 = 21 个文件）；未显式 `pub get`。无明确构建安装授权/真机，全部自动化用隔离夹具。
  - **G4 独立审执行（未参与实现）**：产品方向通过、可交付；复跑 UI 32、`onboarding_page_test` 26、`pixiv_folders_page_test` 7，未发现 M5 证据不实；核心方向初审 5 项 must-fix，修复后定向复审通过、可交付、无剩余 must-fix，独立复跑 execute 9 / recovery 19 / gate 33 / history 27 / regression 18 全通过。产品 G4 还确认 path 1.9.1 的 Windows 大小写折叠、退出/放弃/停止语义、M2 文案条件、Host 启动顺序、UI catch 等。G4 另有非阻塞 should-fix 与残余风险（见下）。
  - M5 终态工作树稳定性：开跑/结束 `git status` 逐行一致（76 行，含并行任务改动），71 个输入 SHA-256 无漂移；见 `m5-final-git-status-start.txt`/`end.txt`、`m5-final-input-hashes-start.tsv`/`end.tsv`。

- **实际完成了什么**：
  - 新增独立入口「合并到已有 Pixiv 库」：只读预检与用户确认 → gate 根级租约/根锁 → 目标侧 probe/staging → 复制/校验 → 独占发布 → 目标 DB 登记 → 封面严格登记并读回 → 源隔离 → 源行删除/清理 → 历史重映射 → 切根/alias → 持久报告归档；另含显式停止、显式恢复、安全放弃、journal 损坏保守阻断、应用内只读残留查看与导出。
  - 规模：新增 14 个 lib（10 个 `foundation/pixiv_library_merge*.dart` + 4 个 `pages/settings/pixiv_library_merge_*.dart`）、修改 34 个既有 lib、新增 8 个测试文件、修改 3 个测试/支持文件（`test/flutter_test_config.dart`、`test/pixiv_library_maintenance_test.dart`、`test/pixiv_root_recovery_test.dart`）。具体清单见 §4 与 `m5-merge-lib-files.txt`（48 个 merge lib）。
  - 用户语义已按 §1.2 落地：重复（同 ID 同内容）/同 ID 异内容或异形态/同名不同 ID 冲突/无法安全导入项一律留源根原路径，不移动、不删除、不写目标登记；只有不重复且可安全导入的完整作品迁移，且必须先复制/校验/发布/目标登记/封面登记成功并读回，之后才隔离并删源。全部成功（无 failed/unprocessed、全部 success 封面读回、无自有 staging/probe/quarantine、历史已提交且切根提交成功）才 `history → cutover → alias → release`；此前停在可续跑状态，当前根仍是源根，已成功项不回滚。切根后 `settings[146]` 指向目标根，源根进 `residualRoots` 并退出 roots/扫描/本地库列表；保留目标文件夹分组（新 `libraryId` + 新 `folderId`/identity，不为纯保留夹建空夹）；历史按本地 Pixiv 复合 target 全串精确重映射（主/副库，`readEpisode` 并集，最近阅读主行，type 取主行；A→B→C alias 传递；冲突旧 target 拒绝写/删）；M1/M2 独立入口语义不变；报告 `retainedItems` 逐项；残留页只读查看并复制导出到源/目标根外的可访问目录（不删源、不覆盖）；返回只收页、后台继续；只有显式「停止合并」在当前作品完成后生效且不自动续跑；仅 `targetWritesStarted==false` 且无 probe/staging/目标写入证据时允许放弃。
  - 写入安全：`PixivLibraryMergeGate.installAtStartup()` 在 GUI（`main.dart _initializeApplication`）与 headless（`_runHeadlessServer`）都是 `App.init()` 后、任何 settings/roots/cover/queue 读取前调用（只读 journal、注册 checkpoint 与显式恢复 handler、不自动 resume、未安装 provider 即 fail-closed）；队列 fence 为 admission → 相关 activeRun/未完成检查 → 在途 tail 正常收尾 → 同步临界升级 hold（不 pauseAll、不 saveQueue、不改任务状态，无关任务继续）；历史写屏障 + `HistoryTargetAliasRegistry`；`publishClaimed` 后 final 写入/读回失败进入 `failed/publishIncomplete`，不自动重写/删除/覆盖，仅恢复复核 final manifest 完整等于源期望才认已发布，否则保留现场并给人工处置步骤。
  - 文档：新建 `docs/架构/pixiv-library.md`；`docs/架构/00-总览.md` 修正 Pixiv 设置槽 `152→146`（两处）并补模块入口/写闸门/测试索引；`交接待办.md` 新增 §六十五 未闭环项；本回写只改顶部三个状态字段并追加本节。未修改代码/测试/配置/依赖/调研报告。

- **本轮执行边界（明确覆盖与未覆盖）**：
  - 覆盖：隔离临时目录/DB/假数据夹具；崩溃注入由 `debugPixivLibraryMergeStageHook` 抛 `PixivLibraryMergeSimulatedCrash` 模拟；M5 实跑 21 个测试文件与 64 个单文件 analyze；G4 产品/核心两方向独立审执行。
  - 未覆盖（未授权或未做，不能当成已验）：无 debug/profile 构建、安装、真机、桌面实机；Android scoped storage/SAF 选择器/权限失败、真实 `df` 空间探测、默认私有根残留查看/导出、真实写探针与后台中断；Windows 大小写不敏感/保留名/路径选择/真实重命名与恢复；真实 OS 强杀（仅 crash hook 模拟）；真实用户数据迁移；生产默认 `appdata.updateSettings()` 切根持久化/失败路径（隔离测试用 `applySettings` 注入，另有 SF2 临时落盘/恢复用例）；全量旧测试与其它并行任务改动。

- **大概执行过程**：
  - G2 通过（技术/产品复审）→ 用户授权实施 → 主代理把状态置执行中并拆文件所有权：A（models/content/worker）、B（store/space）、C（gate/history_barrier/启动根/guard）、D（merge/preflight/state machine/cutover）、E（history remap/history.dart/旁路）、F（UI/报告/残留）、G（写入口/队列 fence/server），主代理统筹。M0 基线 → M1 只读内核 → M2 写闸门/启动/历史屏障/队列 fence → M3 状态机/历史/切根 → M4 UI/报告/残留 → M5 整合复跑 → G4 两方向独立审 → 修复 5 项 must-fix → G4 core 定向复审通过 → M5 终态复跑（217/0、无新失败）。
  - **G4 core 初审 5 项 must-fix 均已修复并回归**：
    1. **目标预占同名有效 folder**：现 `ensureMergeTargetFolder` 的 conflict/failed 使对应 item `failed`（`targetRowRegisterFailed`，原因「目标新文件夹不可用」），不写 staging/目标登记/源行，不删源、不切根、`residualRoots` 为空；外来目录仍在时再次恢复仍零写入；移走占用后恢复成功。
    2. **切根前逐项重验**：对每个成功项在 history/cutover 前重验目标实体 manifest、目标登记行 digest、封面 owner 读回；外部篡改（实体文件追加、目标行改 title、删 `local_displays`）→ 项 `failed`、源保留、不进入 history/cutover、`residualRoots` 空、journal 保留；`coverRegistered` 后崩溃再篡改也必须在源清理前失败，修复后可恢复成功。
    3. **历史写屏障（active lease 的 admission/hold）**：`HistoryWriteBarrier` 具备 idle/armed/writerHeld/draining 状态；仅 idle 放行普通进度写，arm 后在飞普通写/init 入 FIFO 等待完成，writer 持有/残留 journal 仍拒绝普通写；普通 `HistoryManager.init()` 在屏障生效时等待/复用活动句柄、不重开/DDL/reconcile；冷启动 pending 走只读/惰性 init，不等待合并；writer 内不可重入公共写；alias 缺口不释放 writer。
    4. **源隔离容器 create→rename 窗口/失败恢复**：`_quarantineContainerContainsOnlyExpected` 校验容器内恰好只有预期项；create 后崩溃/rename 失败可恢复；外部内容不覆盖、不删除并报告；源行快照不一致回退隔离阶段不提前删行。
    5. **probe pending 空文件与外部替换**：`state=pending` 的空文件（create 成功、marker 未写前崩溃）按自有证据安全清理并恢复；`state=created` 但内容不是完整 marker（被改写/替换/清空）→ 不信任、不删、不发布并报告；修复后恢复成功。
    - 修复后计数：recovery 12→19、gate 30→33、history 27 稳定；G4 core 独立复跑 execute 9 / recovery 19 / gate 33 / history 27 / regression 18 全过。
  - 是否遇到问题：是（上述 5 项 must-fix、2 个旧回归环境失败（2026-12-30 已修，见 §22）与更早 26 个聚焦旧测试里的 4 个 HEAD 既有失败；均如实记录，无未处理的新失败）。G4 产品复跑未发现 M5 证据不实。

- **是否有未完成事项**：是（详见 `交接待办.md` §六十五，编号 167–169、171）：
  - 真机与平台验证（Android scoped storage/选择器/私有根残留查看导出/写探针/后台中断；Windows 大小写/保留名/路径选择/恢复）；仅在用户另行明确授权后使用允许的 debug/profile 构建，明确设备 ID、确认型号、保留数据，禁止 release/卸载；真实用户数据迁移另行授权。
  - 默认 `appdata.updateSettings()` 的真实持久化与失败路径未直接验证。
  - G4 非阻塞 should-fix 未修：history 清空/批量删除被拒的 widget 级提示测试缺（代码已有 catch）；Android 默认私有根残留列/导出缺专项夹具（真机未验）；报告页目标侧保留卡仍显示「查看/导出残留」（可改「查看残留」）；server 端 `ImageFavoriteManager` add/delete 未 catch `HistoryWriteBlocked` 映射可读错误；新 regression 缺 M2/M1 成功路径直接用例（旧回归覆盖）；probe pending 半写 marker 前缀会保守中止（安全但不自动恢复）。
  - 2 个旧回归 `pixiv_download_target_queue_test`、`download_migration_write_lock_test` 的 Windows teardown 环境失败（HEAD 同现，非本次引入；2026-12-30 已修，见 §22）。
  - 真机验证后按 G5 收口才能把计划状态从 `部分完成` 改为 `已完成`；当前 G4 通过事实保留。

- **相关文件或结果位置**：
  - 实现/测试清单：§4、`D:\temp\pixiv_merge_verify\m5-merge-lib-files.txt`（48 merge lib）、`m5-final-test-results.tsv`（21 行）、`m5-final-analyze-results.tsv`（64 行）。
  - 证据：`m5-final-summary.md`、`m5-summary.md`、`m5-head-baseline-results.tsv`、`m5-head-baseline-*.log`、`g-baseline-*.log`、`m5-final-analyze-*.log`、`m5-final-flutter-analyze.stdout.log`、`m5-final-git-status-start.txt`/`end.txt`、`m5-final-input-hashes-start.tsv`/`end.tsv`（71 项一致），全部在 `D:\temp\pixiv_merge_verify\`。
  - 文档：`docs/架构/pixiv-library.md`（新建）、`docs/架构/00-总览.md`、`交接待办.md` §六十五；调研快照未改。

**经验层（按触发条件填）**

- **架构决策与理由**：
  - 新增第三条独立链路，不把合并塞进 M2/M1 高层流程：M2 要求目标为空、成功后删源；M1 是旧内容归位。合并复用底层原语但独立预检/确认/状态机，才不改变旧语义，也才能实现「重复/冲突留源、只移动完整不重复项、失败可恢复不回滚」。
  - 独立 journal/report（`<App.dataPath>/pixiv_library_merge/`：`journal.json`（schemaVersion 1）、`reports/<mergeId>.json`（schemaVersion 2）、`manifests/`、`history-backups/`、`archive/`）：不复用 `pixiv_root_move.json`，不向 `pixiv_operations` 写新 kind（维护会返回 `unrecognized-completion` 并中断压缩）。
  - 启动级 fail-closed 屏障而非页面级判断：GUI 与 headless 均在 `App.init()` 后、任何 settings/roots/cover/queue 读取前 `installAtStartup()`，无条件安装 provider/checkpoint；provider 缺失拒绝写；journal 存在（含损坏/不支持版本）保守阻断已知 Pixiv 根、不自动恢复，不依赖用户是否打开合并页。
  - 队列两阶段 fence 而非 pauseAll/saveQueue：admission 先挡新相关操作，已准入的在飞写正常收尾，再做无 await 同步重检与 hold 升级；只按根/任务/条目相关性阻断，无关任务继续，不写队列文件、不改任务状态。
  - 根写串行化：merge 用 `PixivLibraryMergeBarrier.runExclusive(lease, …)`，再用 merge-owner capability 取源→目标根 `PixivLibrary.exclusiveAsMergeOwner`；普通根 exclusive 与写入口受 gate；只读预检不调 `PixivLibrary.initialize`/`openDownloads`/`effectivePixivDownloadRoot`。
  - 文件发布不 rename 覆盖：先 `File.create(exclusive:true)`（`publishClaimed`）再写、flush、读回核验；失败进入 `publishIncomplete` 等人工处置；目录形态才 rename（外部目录竞态有界，不承诺 POSIX 原子 no-replace）。
  - 历史用「屏障 + 专用连接 + 精确 target + 进程内 alias」：合并用自持 SQLite 连接，不走 `HistoryManager` 公共写方法；备份复用按 attempt 唯一名/哈希；alias 只在切根提交成功、journal `cutoverDone` 后登记，保留到进程结束，不随 journal 恢复；传递解析带 16 跳上限与环检测。
  - 残留与报告同源：导出只读 `MergeReport.retainedItems` 并实时 lstat（不跟随链接）核对；导出目标先 canonicalize + 必须已存在可写，位于源/目标根内（含子目录/符号链接）拒绝且零写入；只复制，不移动/不删源/不覆盖。
  - 已否决方案：复用 M2 入口；将合并写入 `pixiv_operations`；把残留做成第二套扫描库；相似内容去重/自动覆盖；文件 rename 覆盖发布；按数值最大合并历史；以 `type` 为筛选门槛；暂停全部队列；全量 `HistoryManager.init()` 取写权；把 pending probe 一律当自有删除。

- **接口/行为契约**：
  - `preflightPixivLibraryMerge({from,to,options})` 只读（不建目录/DB/journal/settings、不写 probe、不初始化 `PixivLibrary`）→ `PixivLibraryMergePreflight`（`plan`/`space`/`warnings`）；`startPixivLibraryMerge({from,to,expectedFingerprint,options})` 需预检指纹一致、锁内二次预检，不一致不写；`resumePixivLibraryMerge` 只在显式调用时运行（缺失 journal → noop，损坏 → 抛错且不删文件）；`requestPixivLibraryMergeStop` 在 history/cutover/reporting/completed 或 `itemsCompleted` 后返回 false；`abandonPixivLibraryMergeBeforeTargetWrite` 仅在 `targetWritesStarted==false` 且 `ownedPaths` 无相关记录、无自有 probe 文件时才清 journal/.part；`hasPendingPixivLibraryMerge` 只看 journal 文件是否存在；报告读取不抛（用 state 区分）。
  - `MergeItemState`：预检 `move`，执行后 `success`/`failed`；`duplicate`/`conflict`/`unprocessed` 留存；`retainedItems` 含 duplicate/conflict/failed/unprocessed/nonPixivRow/unknownEntry 与源/目标路径、存在性/原因/状态；`image_favorites` 仅只读审计、不盲改、不重映射。
  - 全部成功 = 所有计划项归入 success/duplicate/conflict、无 failed/unprocessed；每个 success 封面 `registered` 且读回成功；无自有 staging/probe/quarantine；history 已提交且切根提交成功（回调写 `settings[146]` 并复核；`applyPixivMergeRootCutover` 一次原子写 locations：roots 去源加目标、源相关 redirect 去中转/把保留项按原图展开为规范化最终目标（最终指向目标根则拒绝）、追加 `residualRoots`，绝不新增 from→to redirect）。
  - 源根：切根后 `settings[146]=target`，源根进 `residualRoots`；`effectivePixivDownloadRoot`/`pixivRelocationSourceRoots`（过滤残留）/roots/扫描/本地库不再列出；仅用户显式 `rememberPixivLibrary` 才除名（合并活跃/有 journal 时被拒）；重复/冲突旧 target 不映射、旧页面写/删被拒（`HistoryWriteBlocked`），旧行保留但可能失效属已接受语义；目标既有作品与未知项不动。
  - 写入口：`PixivLibraryMergeGate.ensureWritersAllowed(path, operation:)` 是权威 helper；provider 未安装即 fail-closed；合并期普通根的 exclusive 被拒、仅本次租约的 merge-owner capability（仅 source/target、仅 hold 期间有效）可写；普通异步历史写在 arm 后入 FIFO、release/drain 时按最终 alias 执行；冲突旧 target 的删写始终抛 `HistoryWriteBlocked`。启动安装、历史 init 与屏障、alias 缺口不释放等见上。
  - UI：设置 → Pixiv 专属下载目录区有「合并到已有 Pixiv 库…」、未完成时「继续未完成的 Pixiv 库合并」（显式进入，不自动恢复）、「查看 Pixiv 库合并报告」；返回只收页、唯一「返回后台继续」；`PixivLibraryMergeRecoveryHost` 仅在启动闸门快照有 pending/corrupt 时包住 `MainPage`（锁与引导之后，不自动 resume）；结果/保留项用持久页与卡片，不依赖 Snackbar。

- **根因推理链**：
  - G4 core 5 项（见事实层）共同根因：把「预检/首次写入成立」当成「提交时仍成立」，把「流程跑过」当成「证据仍可自证」。修法是每个可导致删源/切根的边界重新以磁盘/DB 读回复核，不能只信 journal 意图；自有对象只在内容/路径/状态能证明归属时清理，归属不明即停止留证。
  - 2 个旧回归失败：测试 finally/tearDownAll 删除 Windows 临时目录时 sqlite 句柄仍被占用 → `PathAccessException errno=32`，非业务断言；HEAD 副本复现同签名 → 属基线环境，不能改断言/ignore 掩盖，需另开环境/teardown 修复（2026-12-30 已修，见 §22）。
  - 历史 init 与屏障互等：普通 init 若在 writer held 时重开/等待自身会死锁；改为预登记在飞 init（arm 等待其完成），writer 持有后 init 复用活动句柄不重开，冷启动 pending 走只读惰性分支不等待，恢复用专用连接，从而解环。

- **踩坑与“不要再走的路”**：
  - 不要把合并当 M2 的变体（目标空/删源/切根语义不同，强行复用会改旧行为）；不要往 `pixiv_operations` 加 kind；不要按 `type` 过滤或按前缀猜历史 target。
  - 不要用数值规则合并最近阅读位置（`readEpisode` 并集、最近主行；首末页 0 合法）；不要建缺失副库。
  - 不要用 `File.rename` 覆盖 final；不要重写/删除 `publishIncomplete` 的 final；不要自动回滚已成功项。
  - 不要在 preflight 里调用写 API、探针或 `PixivLibrary.initialize`/`effectivePixivDownloadRoot`（后者读真实 appdata，测试不隔离会漏）。
  - 不要为「清干净」删除来源不明/被外部替换的 probe/quarantine/目录内容；只认完整 marker、pending 空文件等可证明归属的证据。
  - 不要让 `HistoryManager.init()` 在 pending/held 时做 DDL/迁移/重开；不要在 merge owner 内重入公共写；不要让 alias 只解析单跳，或假设它跨 journal/进程保留。
  - 不要暂停全部队列、写队列文件冻结或改任务状态；不要因共享 `download_queue.json` 把无关任务当相关。
  - 不要把残留设回可扫描第二库；不要导出到源/目标根内、不要跟随链接；不要用报告旧字段代替实时 lstat。
  - 不要用整包 analyze 非零或基线环境失败改测试/ignore 来假绿；不要给无设备/无真实迁移写「已完成」。

- **技术约束/铁律**：
  - [AGENTS.md] 本地构建只允许 debug/profile，禁 release/等价、禁 `adb uninstall`；装机只 K30 系列、明确设备 ID、先读型号、保留用户数据；真机/真实用户数据迁移需用户另行明确授权（本计划未获得）；不改 pubspec/依赖/公共签名/默认值/schema/settings 槽。
  - [计划 126 §1.2/§16] 用户拍板语义不得回退：重复/冲突留源不删不改；只有完整不重复项成功后才可删源；全部成功才 cutover；源根退出扫描/roots/库列表并进入 `residualRoots`；M1/M2 旧入口不变；`targetWritesStarted==false` 才可放弃；不自动恢复/续跑；归属不明即保守停止并报告。
  - [代码/测试] 启动先 `installAtStartup()` 再读业务（GUI/headless 同序）；一切写入口过 gate；`PixivLibrary.rootWriteBlocked` 不可被 locations/M2 放宽；journal 损坏/版本不支持时保留、不删、不写、阻断；residual 仅 `rememberPixivLibrary` 可显式移出。
  - [数据] 历史先备份再写、按 attempt 唯一名、不覆盖有效备份；`history.db` 主副库非跨库原子，靠幂等收敛；`image_favorites` 只审计不盲改；目标未知/非 Pixiv 行保留。
  - [文件系统] 大小写不敏感比较（路径/同名后/重名 ZIP 条目）、Windows 保留名/非法字符/240 UTF-8 字节；ZIP 不用整包哈希代替条目哈希、不解压落地、对 zip-slip/加密/损坏/重名/zip bomb 限额；空间余量 `moveBytes + max(64 MiB, ceil(moveBytes*5%))`，可用空间未知不当充足。

- **模块职责演变**：
  - 合并前：Pixiv 根由 `effectivePixivDownloadRoot`/`settings[146]` 与旧归位 M1、空目录整根搬迁 M2 管理。合并后新增独立入口/状态机/持久层；旧链路保留但与 merge 共用 gate（active lease/journal 时 M1/M2/remember 被拒且零写入）。
  - 写入口统一收口到 `PixivLibraryMergeGate`：`PixivLibrary` 根写/exclusive（merge-owner 能力）、`download.dart`、队列 fence、封面/owner、历史（barrier/init）、回收站、导出、本地库扫描/静态读、Venera 写入、server 写入口、派生图片存储；页面（history/reader/image_favorites）显示 `HistoryWriteBlocked` 可读提示（G4 指出个别入口仍有 should-fix）。
  - 启动：`main.dart` 两个入口在 `App.init()` 后立即安装 gate 与 checkpoint；`onboarding_page._startupMainHome` 在有 pending/corrupt 时用 `PixivLibraryMergeRecoveryHost` 包 `MainPage`（锁与引导之后，不自动恢复）；`migration_checkpoints.dart` 注册 `PixivLibraryMergeCheckpoint`。
  - 历史：`HistoryManager.init()` 由「随时可重开初始化」改为受 barrier 约束；`history.dart` 公共写/删/ensure 走 barrier + alias；merge 自身历史重映射用专用连接（`pixiv_library_merge_history.dart`）。
  - 文档：新增 `docs/架构/pixiv-library.md` 当前模块页；`00-总览.md` 修正 Pixiv 设置槽为 146（`pixivDownloadDirSettingIndex`；旧布局 152 只是历史迁移前槽，不再是当前槽）。

- **残余风险/未验证假设**：
  - 真机未验：Android scoped storage/SAF 选择器/权限失败/写探针、默认私有根残留查看与导出、真实后台中断/恢复；Windows 大小写折叠/保留名/路径选择与真实 rename 重试、大库复制性能/UI 流畅度/真实 OS 强杀（仅 crash hook 模拟）；`df` 真实可用空间探测；真实用户数据迁移须另行授权。
  - 生产 `appdata.updateSettings()` 真实持久化/失败路径未直接验证（隔离测试避免触碰全局；SF2 只覆盖注入 applySettings 的临时落盘/恢复）；`image_favorites` 只做只读审计、不承诺迁移。
  - `publishIncomplete` 后必须人工处理半成品（不自动恢复）；外部文件管理器/其他进程仍可绕过 gate 改磁盘（每次重验、失败保留源，但不承诺拦截所有外部进程/原子目录替换）。
  - 残留 should-fix 仍在（见未完成与待办）；2 个旧回归的 Windows teardown 失败已修（见 §22）；G4 通过不代表所有非阻塞项已修。未跑全量旧测试、未 build；G4 只说明当次代码/证据，不等于实机通过。

#### 真机反馈修复（Android 默认源根系统别名，2026-12-27 11:59）

- **真机反馈 / 问题**：用户在 Android 真机用新合并页选默认源根 `/data/user/0/shiki.picakeep/files/download_pixiv` 时被预检阻塞：`源根路径中存在链接/联接：/data/user/0`，预检各项计数全为 0。不是源库为空，是路径校验先失败、`emptyPlan` 导致展示全 0。
- **根因**：`validatePixivMergeRoots` 把 Android 默认数据目录前缀 `/data/user/0` 这个系统级别名当成任意危险链接；且 `allowedDefault` 对词法/canonical 的硬比在 `d != dReal` 时恒为假，默认源根本身也被误拒。
- **修复（D，窄例外）**：只改 `lib/foundation/pixiv_library_merge.dart` + `test/pixiv_library_merge_preflight_test.dart`。仅当 `isSource` 且输入等于词法或 canonical 的 `<App.dataPath>/download_pixiv`、`resolve` 后的真实路径精确等于 `canonicalDefault` 时，才允许 `App.dataPath` 祖先链 / `App.dataPath` 自身的链接或联接段（如 `/data/user/0`）；`download_pixiv` 自身、自定义源、target、其它 app alias、dataPath 不可解析仍拒绝；路径比较统一 canonical，显示/journal 继续保留词法路径。新增 `_pfCreateAlias`（Windows junction / POSIX Link）与 3 个用例：默认 alias 与 canonical 的完整 preflight（`items=1` / `summary>0` / 有 fingerprint）；自定义源 / 他 app / 默认根自身 link / dataPath 不可解析均拒；真实路径的 `sameRoot` / `nestedRoots` / `ordinaryRootShared` / `appDataPath` / target alias 仍拒。
- **验证**：D 实跑 preflight **52/52**、execute 9、recovery 19、gate 33、history 27 全 exit 0；修复 lib 与 preflight/execute/recovery 逐文件 analyze 0 issue；日志 `D:\temp\pixiv_merge_verify\android-link-*.log`。核心 G4 复审通过（独立复跑 preflight 52/52 + execute 9/9；无 must-fix；建议后续补 alias 源根完整执行 e2e / 真机复核）。
- **计数口径**：修复前 M5 的 8 个新测试合计 **217**（preflight 49）是当时结果；最新修复后新测试合计 **220**（preflight 52，其它 7 个文件不变）。全量 M5 未重跑，仅复跑上述相关集与安全复审相关集；旧 §17 数字保留为当时记录，勿当最新。
- **仍需真机**：本修复是代码/自动化/核心 G4 复审结论，**须重新构建（debug/profile；按 AGENTS 仅 K30 系列、明确设备 ID、保留数据，禁 release/卸载）并安装后真机复测**默认源根预检计数与合并（计数非 0，可进入确认/执行）；真实用户数据迁移另行授权。修复不等于真机验收通过，计划状态仍 `部分完成`。

#### 真机反馈修复（合并页进度不刷新，2026-12-27 12:22）

- **真机反馈 / 问题**：用户真机反馈合并开始后页面停在「正在准备 0/7 / 0 B 总量未知」不动，只有系统通知更新到 7/7。
- **根因**：`lib/pages/settings/pixiv_library_merge_page.dart` 的 `_onTaskChanged`（原约 309–338 行）在任务已 running + observed 时对每条 progress 通知直接 return、不再 `setState`；只首次 reload 渲染 begin 快照（stage=start、0 项、0 字节）。D 的真实进度上报与通知订阅同一 `MigrationTaskController.instance`，通知能到 7/7，属页面显示 bug，不是任务/锁/数据 bug。
- **修复（F）**：只改 `lib/pages/settings/pixiv_library_merge_page.dart` + `test/pixiv_library_merge_ui_test.dart`。合并 kind 每条通知 `setState(_running=true)`（现约 309–326 行），保留首次 observed 的 `_reloadStorage()` 与结束切终态；`dispose` 只 `removeListener`，不 stop、不取消后台任务。运行卡片实时刷新阶段/当前项/计数/字节/进度条。新增 G10 2 个用例（真实 `MigrationTaskController` + 生产 `PixivLibraryMergeControllerObservation`，不用 fake observation）：start Future 未完成时 preparing → items 1/7 → 3/7 → history 7/7 逐次刷新页面；重进运行中 2/7 → 3/7 → 7/7 继续刷新、无 setState-after-dispose。
- **验证**：`flutter test --concurrency=1 test/pixiv_library_merge_ui_test.dart` **+34 exit 0**；`flutter test --concurrency=1 test/pixiv_library_merge_execute_test.dart` **+9 exit 0**；两文件 `dart analyze` 0 issue；日志 `D:\temp\pixiv_merge_verify\ui-progress-*.log`。原独立复核者复审通过、无 must-fix。
- **计数口径**：最新新测试累计 **222**（UI 34、preflight 52，其余 6 个新测试文件不变：content 30 / gate 33 / execute 9 / recovery 19 / history 27 / regression 18）。全量 M5 未重跑，只复跑受影响 UI 34 + execute 9 与 analyze/复核；旧 §17 的 217/220 是历史记录，勿当最新。
- **仍需真机**：需重新构建安装（debug/profile；按 AGENTS 仅 K30 系列、明确设备 ID、保留数据，禁 release/卸载）后，真机复测合并运行中的实时阶段/计数/字节/进度条与重进观察；本修复不等于真机验收通过，计划状态仍 `部分完成`。

## 18. Windows 默认设置落盘与失败恢复（2026-12-28）

问题：第 168 条要求设置保存失败后仍使用源目录。已有用例注入了保存回调，无法回答默认路径在失败瞬间的状态。
方案：隔离 App 数据目录、临时 SQLite 和模拟偏好，保留默认 `appdata.updateSettings()`。分别测试正常写入、用目录占据设置文件位置、将临时设置文件设为只读。恢复文件可写后显式继续合并。
验收：正常完成后新建 Appdata 读回目标目录，原目录进入残留清单。两种故障均返回失败并保留恢复记录。只读对照直接读取磁盘，发现恢复前与预期不符。

| 时点 | 磁盘设置 | 内存设置 | 生效目录 | 待恢复 |
| --- | --- | --- | --- | --- |
| 合并前 | 源 | 源 | 源 | 否 |
| 只读写入失败 | 源 | 目标 | 目标 | 是 |
| 恢复可写后，尚未继续合并 | 源 | 目标 | 目标 | 是 |
| 显式继续完成 | 目标 | 目标 | 目标 | 否 |

`applyPixivMergeRootCutover` 先登记目标目录，`_applyCutoverSettings` 在等待保存前已经改写内存设置。当前只证实了这段不一致窗口，没有证据表明发生数据丢失。待核对待恢复期间的界面提示、写入屏障及进程重启行为。详见本机 `build/verification/windows-116/07-crosscheck.log`。

八个合并测试文件共 222 项通过。初次运行有 38 项失败，使用完整临时目录路径替代 Windows 短路径后，相关四个文件 114 项全部通过，短路径兼容性仍需关注。另有两个旧测试在删除临时库时报告文件占用。保留原全局测试配置并在删库前关闭封面账本的临时副本通过 9 项，原文件仍有清理错误。

## 19. 保存成功后才切换生效目录（2026-12-28）

问题：§18 的故障现场显示，提前修改内存设置会在提交失败时暴露目标根。
方案：默认切根用设置协调器的单槽补丁。保留原有目录登记顺序、恢复记录、写屏障和自定义回调。
验收：execute 10、recovery 19、gate 33、regression 18 项通过。另用 Windows 只读文件复测，失败时磁盘、内存和生效目录均为源，登记列表已写目标，待恢复为真。显式恢复后均为目标，记录清理，新建 Appdata 能读回目标。未模拟操作系统强杀。

## 20. 用 Windows 默认临时目录复验（2026-12-29）

问题：首轮 38 项失败与临时父目录使用 Windows 8.3 短名有关。正常合并夹具尚未运行到预期步骤，就因路径别名被拦截。
方案：`test/support/merge_temp_directory.dart` 在创建测试目录前解析系统临时目录的真实路径，保留用例在内部设置的链接、目录嵌套和别名。未放宽产品的路径检查。
验收：保留系统短名 TEMP 和 TMP，预检 52、执行 10、恢复 19、界面 34 项全部通过。首次启动测试时本地回环连接中断，未加载用例。仅为测试进程设置回环直连后跑完以上 115 项，见本地 `fix05-env.txt` 和 `fix05.log`。此结果不代表应用支持任意短名路径。

补充验证：内容校验 30 项、历史记录 27 项通过（fix06）。连同写入门禁 33 项和旧入口回归 18 项（fix01），本次切根修改后 8 个合并测试文件共 223 项通过。重复执行按文件取最后一次完整结果，临时只读实验单列。

## 21. 切根发布与旧 pending 冲突（2026-12-30，审查边界修复）

问题：同进程里先有一次「改 Pixiv 下载目录」保存失败，`pendingSnapshotDelta[146]` 留着旧值（界面回滚 live 到源根后仍不消失）。之后做合并切根，`_commitOrdinaryLocked` 落盘成功但 `_publishMerged` 因 `hasDifferentPendingValue` / `changedLocallyDuringCommit` 跳过 live[146]；`_runCutover` 的 configured 校验读到旧值报 `cutoverVerifyFailed`，同进程恢复又会因「磁盘已是 target、live 仍是旧值」卡住，需要重启。

方案：`SettingsCommitCoordinator.commitPatch` 新增可选 `forcePublishSlots`（只能含本次 changes 的槽）：普通补丁默认行为不变；合并切根以 `{pixivDownloadDirSettingIndex}` 调用，写盘成功后把该槽以 target 强制发布到 live、清掉对应 pending 并更新 baseline。`_publishMerged` 对其余槽的本地保护不变。

验收：`test/pixiv_library_merge_execute_test.dart` 新增「下载目录有一次保存失败留下的 pending 时，同进程合并切根仍成功并丢弃旧 pending」：用带 `beforeDiskReplace` 抛错的协调器制造保存失败，回滚 live 后跑合并；修复前 `success=false`（切根后配置仍源根，可恢复重试），修复后成功、live/磁盘/生效根均 target、旧 pending 不再被后续 updateSettings 写回。合并执行 + 协调器 + 工作流 3 文件 68 项通过。

## 22. Windows 测试收尾关闭封面账本（2026-12-30）

问题：`download_directory_visibility_test.dart`、`download_migration_write_lock_test.dart`、`pixiv_download_target_queue_test.dart` 在 Windows 上业务断言通过后，`finally`/`tearDownAll` 删除临时目录仍报 `PathAccessException errno=32`：封面账本 `CoverLifecycleStore` 的 SQLite 句柄未释放，临时库删不掉，进程以 exit 1 结束（原交接 170）。

方案：#14 在三个测试文件的收尾先 `await closeCoverLifecycleFixture()` 再删临时库；保留原有清理异常捕获、全部业务断言与平台跳过条件，不改应用代码、断言或 ignore。同步移除交接待办 170，并收窄 171 的遗留范围；架构页与 §17 的过时“未修”描述一并回写。

验收：2026-12-30 在 Windows 逐文件 `flutter test --no-pub --concurrency=1`：`download_directory_visibility_test.dart` +51 ~13 exit 0、`download_migration_write_lock_test.dart` +8 exit 0、`pixiv_download_target_queue_test.dart` +1 exit 0，三个文件均不再报文件占用。静态：三文件 `flutter analyze` 无问题。其余真机/遗留仍见交接 167–169、171，计划状态仍为 `部分完成`。

## 23. Windows 正常退出后的跨进程恢复（2026-12-31）

**问题**　§19 在同一进程中重新读取配置，尚不能证明下次启动会重新识别待恢复记录并拦截写入。

**方案**　核对 2026-12-29 的 Windows 隔离验证。以 `3be7fc0` 和 [#9](https://github.com/cliallo-shiki/PicaKeep/pull/9) 至 [#14](https://github.com/cliallo-shiki/PicaKeep/pull/14) 的提交组成测试副本。三个 Flutter 测试进程依次读写同一临时库，分别初始化偏好和队列夹具，执行启动时的写入保护逻辑。

**验收**　三个阶段均通过。

| 启动次序 | 操作 | 观察结果 |
|---|---|---|
| 第一次 | 将临时设置文件改为只读，触发保存失败，再恢复写权限 | 仍使用源目录，待恢复记录保留 |
| 第二次 | 冷启动后尝试写入，再显式继续 | 写入先被拦截。恢复成功后，生效目录和磁盘设置均指向目标 |
| 第三次 | 再次冷启动 | 读到目标目录，待恢复记录已清除，写入限制解除 |

这次验证覆盖正常退出和重启。12 月 30 日的冲突修复另有独立回归（§21），以上结果不能代替当前主线的系统强制终止、完整客户端恢复提示和 Android 文件权限检查。设备验证与剩余工作见交接第 167–169、171 项。
