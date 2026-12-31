# 架构 · Pixiv 下载根合并

> 初次核实于 2026-12-27，2026-12-31 补充 Windows 跨进程验证。**本次核实范围**：读取了 126 新增的 14 个 lib（10 个 `foundation/pixiv_library_merge*.dart` + 4 个 `pages/settings/pixiv_library_merge_*.dart`）、被它接入的启动/写入口/设置页/历史/屏障代码，以及 8 个新测试与最终 M5、G4 记录；没有做真机、真实用户迁移与全模块审计。未验边界与遗留见文末。

## 何时读我

改设置页「合并到已有 Pixiv 库…」的预检、执行、恢复、停止、报告、残留查看/导出时；改 Pixiv 根写入、启动顺序，或给队列/历史/封面/回收站/导出/Venera/server 新增写入口时。旧的 M2「空目录整根搬迁」与 M1「把旧的 Pixiv 下载搬过来」是独立入口、语义不变，不要把合并状态机套到它们上。

## 先看 6 条

1. **三条链路独立**：合并入口不复用 M2/M1 高层流程，不向 `pixiv_operations` 写 kind；状态在独立 journal/report。
2. **保留优先**：重复、同 ID 异内容/异形态、同名不同 ID 冲突、无法安全导入的项一律留源根原路径，不移动、不删、不写目标登记；只有不重复且可安全导入的完整作品才 move。
3. **提交顺序固定**：staging 复制/校验 → 独占发布 → 目标 DB 登记 → 封面登记并读回 → 源隔离/删源。全部项成功（无 failed/unprocessed、封面均读回、历史已提交、无自有 staging/probe/quarantine）才 `history → cutover → alias → release`。
4. **启动屏障不可省**：GUI 与 headless 都在 `App.init()` 后、任何 settings/roots/cover/queue 访问前调用 `PixivLibraryMergeGate.installAtStartup()`；未安装 provider 即 fail-closed，journal 存在（含损坏）保守阻断，不自动 resume。
5. **历史只按精确本地 Pixiv 复合 target 全串重映射**；屏障串行化，切根成功后才登记进程内旧→新 alias，alias 传递解析到最终 target 并保留到进程结束。
6. **只读与放弃边界**：预检、残留页只读；导出只复制到源/目标根外；`targetWritesStarted == false` 且无 probe/staging 才可放弃，进入目标写入后只有显式停止/保留现场/恢复，不自动回滚。

## 职责与结构

| 位置 | 职责 |
|---|---|
| `foundation/pixiv_library_merge.dart` | 高层编排、公开入口、状态机、cutover：`preflightPixivLibraryMerge` / `startPixivLibraryMerge` / `resumePixivLibraryMerge` / `requestPixivLibraryMergeStop` / `abandonPixivLibraryMergeBeforeTargetWrite` / 报告与 journal 读取 |
| `…_models.dart` | 纯模型/枚举（`MergeItemState`、`MergeItemStage`、`MergePhase`、`MergeReport`、`MergeRetainedItem` 等）；不做 IO |
| `…_content.dart`、`…_worker.dart` | 目录/ZIP/单图 manifest、ZIP 安全解析、整文件/条目哈希、流式复制与校验 |
| `…_store.dart` | 独立存储布局、journal/report/manifest 读写、只读 SQLite 检查、目标登记/新文件夹/源行删除/隔离清理原语 |
| `…_space.dart` | 空间估算 |
| `…_gate.dart` | `PixivLibraryMergeGate` 启动屏障、根写租约、merge-owner capability、队列 fence 接口、写入口 helper |
| `…_history_barrier.dart` | `HistoryWriteBarrier`、`HistoryTargetAliasRegistry` |
| `…_history.dart` | history 备份、精确重映射与失败恢复（调用方须在屏障 writer 内调用） |
| `…_residue.dart` | 从报告 `retainedItems` 实时只读核对、目录列表与复制导出 |
| `pages/settings/pixiv_library_merge_page.dart` | 设置入口页面：只读预检、确认、进度、返回后台、显式停止/恢复、`PixivLibraryMergeRecoveryHost` |
| `…_report_page.dart`、`…_residue_page.dart`、`…_directory_picker.dart` | 持久报告页、残留查看/导出页、目录选择回调 |

### 持久化位置

`<App.dataPath>/pixiv_library_merge/`：

- `journal.json`（+ `.part`；schemaVersion 1）：进行中/未完成合并；成功后归档到 `archive/`。
- `reports/<mergeId>.json`（schemaVersion 2）：持久报告，含 `retainedItems`。
- `manifests/<mergeId>/<itemKeyHash>.json`：完整内容 manifest。
- `history-backups/<mergeId>/…`：按 attempt 唯一命名的历史备份。
- `archive/<mergeId>-journal*.json`：成功后的 journal 归档副本。

合并自有临时对象：目标夹下 `.pixiv_merge_staging_<mergeId>/<itemKeyHash>`、源夹下 `.pixiv_merge_removed_<mergeId>/<workId>`、源/目标根下 `.pixiv_merge_probe_<mergeId>`（完整 marker `picakeep-merge-probe:<mergeId>:<side>`）。清理只认自身记录/内容证据；外部内容不删不改。不要复用 `pixiv_root_move.json`，也不要往 `pixiv_operations` 加 kind。

### 入口与生命周期

- UI：`pages/settings/download_settings.dart` →「合并到已有 Pixiv 库…」→ `PixivLibraryMergePage`；有 journal 时出现「继续未完成的 Pixiv 库合并」（只进页，不自动恢复）；「查看 Pixiv 库合并报告」→ `PixivLibraryMergeReportPage`。合并返回后设置页刷新当前根并重扫本地库。
- 启动：`main.dart` 的 `_initializeApplication()`（GUI）与 `_runHeadlessServer()` 都在 `App.init()` 后立即 `PixivLibraryMergeGate.installAtStartup()`、`ensurePixivLibraryMergeResumeHandlerRegistered()`（只读 journal、注册 checkpoint/恢复 handler，不自动 resume）。`migration_checkpoints.dart` 注册 `PixivLibraryMergeCheckpoint`。`onboarding_page.dart` 的 `_startupMainHome()` 仅在启动快照有 pending/corrupt 时用 `PixivLibraryMergeRecoveryHost` 包住 `MainPage`（在锁与引导之后）。
- 状态机阶段：`prepared → probing → folders → items → history → cutover → reporting → completed`，失败/停止为 `failed`/`stopped`；单项阶段见 `MergeItemStage`（`stagingCopying`…`sourceCleaned`）。`MergeItemState` 为 `move/success/duplicate/conflict/failed/unprocessed`。

## 核心契约

- **全部成功才切根**：所有计划项为 success/duplicate/conflict，无 failed/unprocessed；所有 success 封面 `registered` 且读回；无自有 staging/probe/quarantine；history 已提交且切根成功。否则停在可续跑状态，当前根仍是源根，已成功项不回滚。
- **切根**：`applyPixivMergeRootCutover` 校验 gate 租约、根/库身份与 redirect 后，一次原子写 `pixiv_library_locations.json`：roots 去源加目标、只删源相关 redirect（绝不新增 from→to redirect）、追加 `residualRoots`；随后回调写 `settings[146]`（`pixivDownloadDirSettingIndex`，不是旧布局 152）。切根成功且 journal `cutoverDone` 后登记 alias 再释放历史屏障。
- **源根退出**：源根进入 `residualRoots` 后，`pixivRelocationSourceRoots()` 过滤它，roots/扫描/本地库列表不再展示；应用内残留页可只读查看并导出。仅用户显式 `rememberPixivLibrary` 才除名（合并活跃/有 journal 时被拒）。不主动删源根元数据、非 Pixiv 行或未知文件。
- **路径安全 / Android 默认源根 alias（2026-12-27 修复）**：只读预检的 `validatePixivMergeRoots` 对「当前 App 的默认源根」只留一个窄例外：仅当 `isSource` 且输入等于词法或 canonical 的 `<App.dataPath>/download_pixiv`、真实路径精确等于 `canonicalDefault` 时，才允许 `App.dataPath` 祖先链 / `App.dataPath` 自身的链接或联接段（如 Android `/data/user/0`）；`download_pixiv` 自身、自定义源、target、其它 app alias、dataPath 不可解析仍一律拒绝。路径比较统一 canonical，显示/journal 保留词法路径；不得把该例外扩到 target 或任意源。
- **历史**：只按 `local_download::pixiv_folder::<lib>::<folder>::pixiv<id>` 精确全串匹配；不按 `type` 筛选；`readEpisode` 取并集，`ep/page/maxPage/type` 取最近阅读主行（不取数值最大；首末页 0 合法），`time` 最新；主/副库分别事务，备份按 attempt 唯一、可复用；冲突/未处理旧 target 记入报告并拒绝旧写/删（`HistoryWriteBlocked`）；`image_favorites` 只读审计、不盲改。
- **历史写屏障**：状态 `idle/armed/writerHeld/draining`。idle 放行普通进度写；arm 后在飞普通写/init 入 FIFO 等完成；writer 持有或残留 journal 仍拒绝普通写；merge 历史阶段用专用连接、不能重入公共写入口；普通 `HistoryManager.init()` 在屏障生效时等待/复用活动句柄，不重开/DDL/reconcile；冷启动 pending 走只读惰性 init（不等待合并）。`HistoryTargetAliasRegistry` 进程内 old→new，传递解析，16 跳上限、环/冲突拒绝，保留到进程结束。
- **写闸门/队列**：`PixivLibraryMergeGate.ensureWritersAllowed(path, operation:)`；provider 未安装 fail-closed；hold 仅挡相关根/路径/任务，无关 Pixiv 根与普通下载照常。队列 fence 由 `OnlineDownloadManager` 实现：同步 admission → 查相关 activeRun/未完成任务 → 在途 tail 正常收尾 → 同步临界升级 hold；不 pauseAll、不 saveQueue、不改任务状态。merge 写用 `PixivLibraryMergeBarrier.runExclusive(lease, …)` + 根 `PixivLibrary.exclusiveAsMergeOwner`（owner capability 只对本次 source/target、hold 期间有效）。
- **发布与恢复**：先 `File.create(exclusive:true)` 声明发布（`publishClaimed`）再写/读回校验；之后失败为 `failed/publishIncomplete`，不自动重写/删除/覆盖 final，只有恢复时 final manifest 完整等于源期望才认已发布，否则停住、保留源/staging，报告给人工处置步骤。目录形态才 rename（外部竞态有界）。
- **停止/放弃/恢复**：请求停止置 `stopRequested`，仅当前项完成后不再开始下一项；进入 history/cutover/reporting 后不再接受停止。只有 `targetWritesStarted==false` 且无自有 probe/staging/目标写入记录时可放弃（只清自有 journal/.part）；越窗后只有显式停止/恢复，无自动回滚。`resumePixivLibraryMerge` 只在显式调用；journal 缺失 noop、损坏/不支持版本抛错且保留文件。
- **残留与报告**：报告 `MergeReport.retainedItems` 逐项含 duplicate/conflict/failed/unprocessed/nonPixivRow/unknownEntry 与两侧路径/存在性/原因。残留服务实时 lstat（不跟链接）核对报告项，可列目录（每层最多 2000 项）；导出只在用户选定目录（真实路径必须已存在可写且位于源/目标根之外）创建唯一会话目录并独占创建文件，不删源/不移动/不覆盖；拒绝/不可用时不创建任何东西。导出是复制，不把残留设回第二库。

## 改这里要连带看

- 计划与待办：`docs/计划/round-01/126-计划-Pixiv下载根合并.md`（语义、验收；§17–23）、`交接待办.md` §六十五（167–169、171 未闭环；170 已闭环，见 126 §22）、[00-总览](00-总览.md)（索引/槽位）。
- 写入口：`foundation/download.dart`、`pixiv_library.dart`、`pixiv_library_locations.dart`、`pixiv_download_root.dart`、`pixiv_download_migration.dart`、`online_download_manager.dart`（fence）、`history.dart`、`local_library*.dart`、`cover_cache.dart`、`local_library_cover_owners.dart`、`image_pipeline/derived_image_store.dart`、`trash_delete.dart`、`trash_restore.dart`、`download_export/download_export_core.dart`、4 个 Venera 写入文件、`server/server_app*.dart`、`main.dart`/`base.dart`/`migration_checkpoints.dart`。改 gate/guard 语义要全局核对，不能只补一个入口。
- 页面：`pages/settings/download_settings.dart`（入口与返回后刷新）、`onboarding/onboarding_page.dart`（RecoveryHost）、`pages/history_page.dart`、`pages/reader/comic_reading_page.dart`、`pages/image_favorites.dart`（`HistoryWriteBlocked` 提示）。

## 铁律与已知坑

- 不要把合并做成 M2 的变体（M2 要求目标空、成功后删源）；不要往 `pixiv_operations` 写未知 kind；不要复用 `pixiv_root_move.json`。
- 不要用 `File.rename` 覆盖 final；不要在 `publishIncomplete` 后自动重写/删除/覆盖 final；不要自动回滚已成功项。
- 不要在只读预检里建目录/写 journal/探针/调 `PixivLibrary.initialize`/`openDownloads`/`effectivePixivDownloadRoot`（后者读真实 appdata）；测试必须注入临时 `options.dataPath` 等。
- 不要跳过启动 gate，不要让 locations/M2 的 provider 覆盖 merge 屏障；不要绕过 `ensureWritersAllowed` 新开写入口；不要在 hold/journal 时放开相关根。
- 不要按 type/前缀猜历史 target，不取数值最大，不建缺失副库；不要在 pending/held 时让 `HistoryManager.init()` 做 DDL/reconcile/重开；不要在 merge owner 内重入公共写；不要只解析单跳 alias 或假设它跨 journal/进程保留。
- 不要暂停全部队列、改任务状态、写队列文件冻结；不要把共享队列中的无关任务当相关。
- 不要删除/改写来源不明或被外部替换的 probe/quarantine/目录内容；pending 空文件与完整 marker 才算自有证据，`state=created` 内容不是 marker 时不信任。
- 不要把残留设回扫描源，不要导出到源/目标根内或跟随链接，不要用报告旧字段代替实时 lstat。
- 设置槽当前 Pixiv 根是 **146**（`pixivDownloadDirSettingIndex`），不是 152；不要新增/重排 settings 槽或依赖。
- **合并页进度刷新（2026-12-27 真机反馈修复）**：合并运行期间，`_onTaskChanged` 对合并 kind 的**每一条**任务通知都必须 `setState` 重建，不能只在首次观察、`_running == false` 或终态才刷新（否则页面冻结在 begin 快照，系统通知却正常到 7/7）。保留首次 observed 的 `_reloadStorage()`、结束切终态；`dispose` 只 `removeListener`，不得 stop/取消后台任务。已加 G10 真实 `MigrationTaskController` + 生产 `PixivLibraryMergeControllerObservation` 用例（不用 fake observation），覆盖 preparing → items 1/7 → 3/7 → history 7/7 与重进 2/7 → 3/7 → 7/7、无 setState-after-dispose。
- **切根失败时**：位置登记可以先于设置提交。默认路径用 `settingsCommit.commitPatch` 只提交下载根槽，落盘及镜像写入成功后才发布。若替换设置文件失败，当前根仍指向源，保留 journal 与写屏障，必须显式恢复。Windows 临时库验证见 126 §19；Windows 测试收尾关闭封面账本见 126 §22。
- **切根强制发布（2026-12-30 审查边界修复）**：本进程若留着上次「改下载目录但保存失败」的 `pendingSnapshotDelta[146]`（或提交期间 live 又被本地改过），默认路径 `commitPatch` 要传 `forcePublishSlots: {146}`：落盘成功后以本次 target 强制发布 live 并丢弃旧的 146 pending，避免 `_publishMerged` 跳过发布导致切根校验失败（同进程恢复会卡在「磁盘已是 target、live 仍是旧值」）。该参数只能包含本次 patch 的槽；其他槽的本地保护不变。见 126 §21。
- **未验边界（不能当成已通过）**：真机/平台（Android scoped storage、SAF 选择器、写探针、私有根残留查看/导出、后台中断；Windows 大小写、保留名、路径选择、强杀恢复）、真实用户迁移、真实 OS 强杀（仅 crash hook 模拟）、真实 `df` 空间探测均未验证；2026-12-27 Android 真机反馈的默认源根 `/data/user/0` 误拦已修复并通过核心 G4 复审，但需重新构建安装后在真机复测默认根预检计数与合并，真机仍未闭环；2026-12-27 第二轮真机反馈的合并页进度不刷新也已修（F `_onTaskChanged` 每条通知 setState），仍需重新构建安装后真机复测实时阶段/计数/字节/进度条与重进观察。G4 非阻塞 should-fix 仍留：history 清空/批量删除被拒缺 widget 级提示测试、Android 私有根残留缺专项夹具、报告目标侧按钮文案、server `ImageFavoriteManager` add/delete 未映射 `HistoryWriteBlocked`、新 regression 缺 M2/M1 成功路径直接用例、probe pending 半写 marker 前缀保守停；见《交接待办》第 167–169、171 项。

## 测试布局

下表记录 [#9](https://github.com/cliallo-shiki/PicaKeep/pull/9) 的 Windows 隔离回归，共 8 个测试文件、223 项通过。预检、执行、恢复和界面测试使用 `test/support/merge_temp_directory.dart` 解析临时目录的真实路径。显式创建的链接仍受原有检查约束。

| 文件 | 条数 | 重点 |
|---|---:|---|
| `test/pixiv_library_merge_content_test.dart` | 30 | manifest/ZIP 安全/worker 复制校验 |
| `test/pixiv_library_merge_preflight_test.dart` | 52 | store/journal/report/只读 SQLite/登记清理原语/空间/预检；2026-12-27 Android 默认源根 alias 3 条 |
| `test/pixiv_library_merge_gate_test.dart` | 33 | 启动屏障、租约、队列 fence、历史屏障、alias |
| `test/pixiv_library_merge_execute_test.dart` | 10 | 完整合并、冲突矩阵、发布安全、停止与恢复、默认设置写入失败 |
| `test/pixiv_library_merge_recovery_test.dart` | 19 | crash hook 注入各阶段中断/恢复、停止/放弃、篡改重验 |
| `test/pixiv_library_merge_history_test.dart` | 27 | 精确重映射、主副库、备份复用、alias、init 互等 |
| `test/pixiv_library_merge_ui_test.dart` | 34 | 入口/预检/确认/进度/停止/报告/残留/导出/Host；G10 真实任务壳进度刷新 2 条 |
| `test/pixiv_library_merge_regression_test.dart` | 18 | 既有写入口冻结期拒绝/跳过/放行 |

- 全部夹具用系统临时目录/临时 DB/假数据，不触碰真实 `App.dataPath`。崩溃由 `debugPixivLibraryMergeStageHook` 模拟。
- 另用三个独立进程验证设置保存失败后的恢复。第二次启动仍以源目录为准并阻止写入，显式恢复后第三次启动读到目标目录。三个进程均正常退出，完整客户端恢复页面与系统强制终止仍待复核，见 126 号计划 §23。
- §21 新增旧待提交设置冲突用例，执行、协调器和工作流三个文件合跑 68 项。它与上表有重叠，不能相加。[#14](https://github.com/cliallo-shiki/PicaKeep/pull/14) 的测试目录清理属于另一组旧回归，结果见 §22。
- G10（UI 32→34）用真实 `MigrationTaskController` + 默认生产 observation 驱动页面（不用 fake observation）：覆盖每条 report 重建与重进运行中观察。
- `test/flutter_test_config.dart` 集中安装 `PixivLibraryMergeGate.installTestAllowGuard()`（只让既有单测根写照旧，merge/journal 判断仍生效）；`test/pixiv_library_maintenance_test.dart`、`test/pixiv_root_recovery_test.dart` 的 null 写入路径显式安装/恢复 allow guard。
- 修复前最终 M5 旧回归：11 个必跑中 9 个 exit 0（共 172 通过），2 个 exit 1 为上述 Windows teardown 环境失败；可选 `onboarding_page_test` 26、`pixiv_folders_page_test` 7 通过。修复前静态逐文件 64 个 0 issue。证据：`D:\temp\pixiv_merge_verify\m5-final-summary.md`（及同前缀 TSV/日志）。2026-12-27 alias 修复后另复跑 preflight 52、execute 9、recovery 19、gate 33、history 27 全 exit 0，修复 lib 与 preflight/execute/recovery 逐文件 analyze 0 issue（`android-link-*.log`）；UI 进度修复后复跑 UI 34 + execute 9 全 exit 0，page 与 UI 测试两文件 analyze 0 issue（`ui-progress-*.log`）；全量 M5 未重跑。2026-12-30：原 2 个 Windows teardown 清理失败已修（三个测试收尾先 `await closeCoverLifecycleFixture()`），复测 `download_directory_visibility_test` 51（另 13 跳过）、`download_migration_write_lock_test` 8、`pixiv_download_target_queue_test` 1 通过且 exit 0，见 126 §22；合并专题 8 文件 223 项与其余旧回归本轮未重跑。后续补测项见 `交接待办.md` §六十五。
