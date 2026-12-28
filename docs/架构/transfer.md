# 架构 · 复制与迁移（下载目录搬家）

> 现状快照（2026-11-02，后台执行与切根事务）。历史报告里的行号和阶段耗时不代表当前实现；定位以符号名为准。下文历史行号尚未全部重测。

## 何时读我

要动 `foundation/download_directory_migration.dart`、`download_migration_controller.dart`、`migration_fast_copy.dart`、`copy_kernel.dart`、`file_copy_progress.dart`、`download_media_visibility.dart`，或在判断"能不能只做文件复制 / 能不能在这台机上搬 16 GB / **为什么比 MT 慢**"时读这份。

## 职责

把"当前下载根"里除控制文件外的条目搬到新根，同时守住三样东西：**内容**、**活动库 `download.db`**、**生效配置 `settings[22]`**。
边界：只管漫画下载根。Pixiv 根搬家是另一条链（`foundation/pixiv_download_migration.dart`、`foundation/pixiv_library_locations.dart`），只共用任务壳 `foundation/migration_task.dart`。

## 结构

正常下载目录迁移的顺序是：

```text
冻结新下载调度 → 等启动队列加载、在飞写入与入队持久化排空 → 关闭活动库
  → 后台预扫/空间检查 → seed 与只读库校验 → 写目标 .nomedia
  → 后台 isolate：四个异步 worker 按父目录分散复制，至少 50 ms 一次进度
  → 后台逐条目重新核对源/目标 → 写回成功 → 再查停止信号 → 清理源
  → 保留切根 pending → activateTarget 写设置并重开新库
  → 更新暂停任务的 chapterRoot → 释放写入屏障 → 清 pending
```

UI isolate 保留偏好、平台通道、活动库生命周期和少量进度处理。`runFastCopy` 默认用独立 isolate 扫描、建目录、复制；扫描清单整包传递。后台预扫按目录 `listSync`，逐文件只取一次大小，保留预算检查、空目录与链接拒绝。复制默认使用 `readInto`，按 128 KiB 写；`readIntoBuffer: false` 可对照 TwinTrack 直接使用 `read` 返回块的路径。异步 `readInto` 仍会分配 IO 服务回包并额外复制进缓冲，但真机本轮 readInto 49.86 s、read 52.76 s，未证明改读取 API 能提速，默认保留。取消用控制消息，等待在飞文件关闭后返回，不 kill isolate。非新鲜目标的 staging 复制也在后台；诊断闭包、IOOverrides 等测试 seam 明确保留本地执行，不能当作后台覆盖。

`migration_background_io.dart` 将预扫、目录统计、删源复核及只读 SQLite probe/integrity 放到 worker；连接只在 worker 内开关。`migration_metadata_reader.dart` 隔离设置面板的 M1/M3 查询并合并在飞查询，不缓存完成结果。`directory_size_reader.dart` 隔离换根后本地库重扫的整树尺寸统计。

文件队列由 `migration_fast_copy_queue.dart` 派发：优先选没有在飞文件的父目录；剩余父目录都忙时选在飞数最少的目录，始终有文件就继续派发。单 worker 保留原顺序。默认 `spreadDirectories: true`，旧平铺队列可显式传 false 对照；诊断根据 `FastCopyResult.directoriesSpread` 的实际值输出 `queue=parent/flat`，不能由默认配置推断执行事实。

切根完成后的页面刷新也属于这条性能链。`MePage` 的下载计数与丢失下载候选使用 `DownloadManager.getAllAsync`：worker 独立打开只读库、读取回收站隐藏索引，整批根目录只枚举一次，再处理缺失目录、别名与去重。主 isolate 构造模型按 8 ms 时间预算让出事件循环，切根或同路径关库重开后丢弃旧结果。`MePageDownloadCountLoader` 合并在飞计数并补读最新来源。2026-11-02 真机 ANR 的主线程栈为 `__getdents64 → readdir`，对应旧 `getAll` 逐条缺失记录重新枚举根目录；Accessibility 消息只是在队列里等待，不能当作该 9 秒阻塞的归因。

写入屏障由正常启动注册，`OnlineDownloadManager.acquireDownloadMigration` 先等待队列加载，再暂停/排空。真实下载库 lifecycle 还实现可选 `DownloadManagerMigrationSuspension`：先阻止新的普通 `init/getAllAsync`，排空在飞初始化和后台只读连接，再关闭活动库；迁移内部通过受控 lifecycle 重开，结束后先唤醒普通读取，再释放下载队列，避免页面的延时计数在迁移中途重开旧库。失败或取消重开当前根、释放屏障，不重定向任务。任务保持暂停，由用户手动恢复。成功激活前 pending 不销账；激活返回 false、抛错或最后重开失败，都保留续跑入口。设置与任务面板续跑均通过 `activateTarget` 在屏障内切根。


| 文件 | 行数 | 职责 |
|---|---|---|
| `foundation/download_directory_migration.dart` | 7,000 | 引擎：整目录 rename、逐条目复制/搬移、空间预检（move 的回退闸 + copy 的容量闸）、崩溃自愈 marker、结果对象 |
| `foundation/download_migration_controller.dart` | 1,387 | 编排：双闸、入口空间预检、读源库、seed 目标库、重开活动库、进度单调化、pending 持久化 |
| `foundation/migration_fast_copy.dart` | 1,040 | 文件级快路径（目标全新时）：一次扫描摊平源树 + 4 worker（`:24`） |
| `foundation/copy_kernel.dart` | 492 | 单文件复制内核：512 KiB 读（`:31`）/ 128 KiB 写（`:38`）/ 长度双判 |
| `foundation/file_copy_progress.dart` | 1,021 | 进度聚合、构建开关（fsync/fstat/sendfile/切片）、`syncCopiedDataToDisk` |
| `foundation/migration_task.dart` | 1,070 | 任务壳：统一进度、检查点、M4 只读 adapter |
| `foundation/download_media_visibility.dart` | 369 | `.nomedia` 的写/删 + MediaStore 批量通知（`scanFiles`/`forgetPaths`） |
| `foundation/migration_checkpoints.dart` | 114 | 启动期注册续跑检查点（`main.dart:172`） |

生产入口两条，另有 `startCopy`（不同语义：不删源、只复制）：

```text
设置页「迁移下载目录」 / 任务面板「继续」
  → controller.start(from, to, activateTarget: ...)
     → downloadMigrationAcquireWriteBarrier → 暂停/排空写入 → 关库
     → scanDownloadMigrationSource → checkCopyMigrationSpace
     → seedDownloadDatabase → 复制前 hideRoot
     → migrateDownloadEntries → runFastCopy（默认后台）或后台 staging
     → 后台复核 → sync 成功 → 停止检查 → 清源 → databaseSettled
     → activateTarget → 重开库 → 更新暂停队列 → 释放屏障 → 清 pending

设置页「复制到本应用」
  → controller.startCopy → copyDirectoryContents（不删源、不切设置）
     → 空间闸 → hideRoot → runFastCopy（默认后台）或后台 staging
```

## 契约

1. 单实例：`_running` + `_preparing` 双闸，并发 `start()` 返回 null（`download_migration_controller.dart:736`）。
2. seed 先行：目标库缺失/落后时从源库复制（源库保留），失败返回 null 且 pending 不销账（`download_migration_controller.dart:941`；`download_directory_migration.dart:2068`）。
3. 搬完才切：controller 与引擎都不写 `settings[22]`，由调用方在 `databaseSettled` 为真后写（`migration_task.dart:1021-1033`；`download.dart:174`）。
4. 结果对象 `DownloadMigrationResult`（`download_directory_migration.dart:1835`）；`databaseSettled` 只认 `ok`/`notApplicable`（`:1905`）。
5. pending：`from/to + failedEntries + cleanupPending + databasePending`，键 `download_migration_pending`（`download_migration_controller.dart:282`），条目只存 basename、上限 1 万（`:21-22`）。
6. 三态收尾 `empty`/`pending`/`unknown`，`unknown` 不得当空（`download_directory_migration.dart:1814`）。
7. 暂存命名 `.__picakeep_partial__` / `.pk_partial_`，本地库扫描会排除（`download_directory_migration.dart:625`；`local_library_scan.dart:26`）。
8. **收尾判定是两维的**：`(downloadEntriesState, downloadSourceDatabaseRetention)`。`empty` 只表示"条目搬完了"——`download.db` 被刻意排除在待迁移内容外（T9），copy 模式永不搬、永不删它。引擎把事实写进 `sourceDatabaseRetained` / `sourceDatabaseRows` / `completionCaveat`（`:1915`），并在内容已搬完时打一条 warning。**但绝不阻断** `databaseSettled`：把留存当失败会让 `settings[22]` 永远切不过去。

## 铁律

**T1** copy 模式下复制阶段只要有失败或未完成，**一个源条目都不删**：`readyToClean` 只收"全部文件都成功"的条目（`download_directory_migration.dart:4487` 声明、`:4580`/`:4645`/`:4747` 三处只收完整条目），删源只遍历它（`:4825`）。违反＝"旧的那份没了、新的还不全"。
**T2** `truncate(size)` 之后必须 `setPosition(0)`（`copy_kernel.dart:336`/`:338`），否则从末尾续写、目标 2×size 而逻辑写入量仍是 size。
**T3** 成功判据双判：`writtenBytes >= knownSize` **且**长度匹配（`copy_kernel.dart:169`、`:177`、`:187`）。只判长度会被预分配骗过；只判写入量抓不到指针错位。
**T4** fsync 默认关（`file_copy_progress.dart:111`），所以**删源之前必须** `syncCopiedDataToDisk()`（`download_directory_migration.dart:4934`）。失败返回 false 必须保留源。快路径不逐文件 fsync，即便旧内核的 fsync 开关开启也强制收尾 sync；不能据开关假定已经落盘。
**T5** 整目录 rename 的准入：move 模式、非嵌套、源非空、无 retry/cleanup 集合、有 lifecycle、**活动库开在源根**（`lifecycleRoot == from`）、有 settings 写通道；任一不满足即 abort 并回退逐条目（`download_directory_migration.dart:2611-2642`）。
**T6** marker 先写后动：步骤 2/3/4/5 开始前写 `download_migration_whole_rename`，读点固定在 `DownloadManager.init()` 最前（`download_directory_migration.dart:66`；`download.dart:254`）。顺序反了会在错根上建库、覆盖崩溃现场。
**T7** 目标根只允许"空 / 只含 `.nomedia` / `download.db*`"（`download_directory_migration.dart:2647`、`:4267`），否则退回逐条目。
**T8** `hideRoot()` 只写 `.nomedia`，**绝不**删 MediaStore 索引；`forgetRoot()` 只在源根内容确认已不在后调（`download_media_visibility.dart:186`、`:305`）。真机事故：提前调它删掉了刚 seed 的 `to/download.db`。
**T9** `download.db` 不是作品条目：条目列表排除它，`-wal/-shm/-journal/.part` 与 `.bak-*` 同样排除（`download_directory_migration.dart:3613-3633`、`:137-153`）。另有第四条排除：通往目标的那条路径（`:3632`，目标在源内部时防自嵌套）。
**T10** 所有路径删源前都必须独立复核源/目标；复制期清单不能授权递归删源，后台复核结束后还要重新检查停止信号。续跑只在安全时清理：删源前统一跑 `_verifyCopied` 独立复核，不匹配就记失败并保留源；`cleanupEntries` 非空时快路径直接放弃。
**T11 · 预检零副作用** 空间预检判"不行"时，目标里必须**一个字节都没多出来**——没有目录、没有 `download.db`、没有 `.nomedia`、没有 `.bak-*`。所以任何"写目标"的动作（`ensureRoot` / `applyRoot` / seed / `target.create` / `_cleanupPartialArtifacts`）都不许排在闸门之前。两个入口各守一次：controller `:818`、引擎 `:3788-3807`、`copyDirectoryContents` `:5047-5065`。**被违反过一次**：原实现闸门在 seed 之后，等于没有预检，而错误文案还写着"源与目标都保持原样"。
**T12 · `.nomedia` 早于一切内容创建** 目标根的第一个**内容条目**落地之前标记就必须在——MediaScanner 看到 `.nomedia` 会跳过整棵子树（`download_directory_migration.dart:21-30`），晚写等于从第一个文件起就在扫。落点只能是"空间闸门通过之后、首个内容条目之前"这个窗口：`startCopy` 用 `beforeCopy` 钩子（`download_directory_migration.dart:5068-5069`，controller `download_migration_controller.dart:611`），`start()` 在 runner 之前（`:1049` 附近），Pixiv 写进 staging（`pixiv_library_locations.dart:376`/`:408`）。**不能写到调用方更前面**（闸门在 `copyDirectoryContents` 内部，提前写会先建目录 ⇒ 破 T11）；**复制期只能用 `hideRoot` 不能用 `applyRoot`**（可见模式下 `applyRoot` 会删标记 + `scanRoot`，等于把半成品送进相册）。
**T13 · `total` 是文件数，条目口径字段不许改名** 进度用 `DownloadMigrationProgress.total` / `completed` = **文件数**（四条路径一致：逐条目 copy/move、整目录 rename、`copyDirectoryContents`）；而 `DownloadMigrationResult.movedEntries` / `skippedEntries`、`FastCopyResult.completedEntries` 仍是**条目数**，名字里的 `entries` 一个都没改。两套并存是**有意**的：条目口径喂续跑集合、清理复核与"已转移 N 项数据"文案（`app_settings.dart:3028` 的"项"是故意留的）。想"统一"前先问这数字给谁用——改一边会立刻红。

## 性能事实

### 2026-11-02 本轮有效结论

同一台 22127RK46C / Android 14，独立 **profile** 台架、targetSdk 36、All Files 已授权，源固定为 **5,773 文件 / 1,519,955,577 字节**。所有目标均新建，复制前有 `.nomedia`，源只读；下表只计复制窗口，不含校验和删除。台架直接调用生产 `runFastCopy`，不是 shell/原生复制替身。

| 同 APK 对照 | 复制墙钟 | 目标 open 累计 |
|---|---:|---:|
| 原平铺队列、4 worker、read | 49.172 s | 165.958 s |
| 父目录分散队列、4 worker、read | 24.784 s | 66.085 s |
| 父目录分散队列、8 worker、read | 23.002 s | 150.002 s |

4 worker 分散派发减少 **49.6%** 复制墙钟，主要变化是目标文件创建的等待；读写调用数仍为 6,915 / 14,341。8 worker 本轮只再快 1.78 s，未证明稳定优势，生产维持 4。最终以**不传 worker/读 API/队列覆盖参数**的生产默认复测两轮：**25.798 / 27.511 s**，均完整；第二轮 5,773 个文件逐相对路径全量 MD5 与源完全一致（manifest MD5 `1f4db385dd1ff00db304f2d4d500dc22`）。

未证实的改动也要保留边界：单独改 readInto→read 的对照为 49.864→52.764 s，无收益，默认仍 readInto。生产预扫旧 stream / 新 worker 同步枚举的热态 ABBA 为 640 / 671 / 682 / 664 ms，两边均 108 顶层条目、精确总字节一致；不能把用户早先 4.2 s 与这组热态值相减宣称扫描提速。首次独立同步 manifest 1.582 s，也不是同口径冷态 A/B。

原始数据与台架说明保存在 `build/transfer_probe/RUN.md`、`schedule_results.jsonl`、`defaults_results.jsonl`。台架仅清自己的副本；本轮真实应用 profile 已覆盖安装、保留数据，冷启动立即点击设置可正常进入，542 行记录由后台加载为 536 可见 / 540 可解析 / 2 失败，未再观察到旧的 9 秒目录枚举 ANR。完整迁移 UI 未再次搬动用户数据；切根及失败窗口由真实 manager 的事务/读取屏障回归覆盖。

### 较早测量背景（队列策略修改前）

**这台机（22127RK46C / Android 14，`/storage/emulated` 是 `/dev/fuse`）上，「新建一个文件」本身很贵：13.5 ms/文件，sdcardfs 只要 0.18 ms；但并发不会给它加价——同一目录内多线程只是排队。**

口径先说清：下表第 1 行是**排队后的观测值**，不是单次成本。同目录建 1,000 个空文件，1 / 2 / 4 / 8 线程的**总耗时恒定 13.1–13.8 s**，只有单次 `open` 的延迟随线程数上移（p50 11.2 → 25.9 → 51.9 → 108.2 ms）——那是队列变长，不是单价变高。

| 测量 | 值 |
|---|---|
| 建目标文件 `open(O_CREAT)`，**排队后的观测值** | 1 worker **2.02 ms** → 4 worker **25.9–40.3 ms**（两遍）。⚠️ 这是同一目录里 4 个 worker 挤在一起**等出来**的延迟，**不是单次真实成本**（`2.02 ms` 这条本身也复现不出来，见下） |
| 同目录 1,000 个 create 的**总耗时** | 1 / 2 / 4 / 8 线程 = **13.53 / 13.55 / 13.15 / 13.78 s**（恒定 ⇒ 并发没换来吞吐，也没损失吞吐） |
| 跨目录（每线程一个目录）总耗时 | 2 / 4 / 8 线程 = **8.35 / 6.53 / 3.94 s**（≈ 120 / 153 / 254 文件/s）⇒ **跨目录才真并行** |
| 单次 create 的**真实单价** | FUSE **13.5 ms/文件** vs 备用机 sdcardfs **0.180 ms/文件** = **约 72×**（13.5÷0.18 直算 ≈75×，报告取 72×）。同机 ext4（`/data/local/tmp`）**0.088 ms**；覆盖已存在文件只要 **1.15 ms** ⇒ 贵的是「**新建**」 |
| 同代码跨机 copy 段 | 备用机（K30i / Android 10 / **sdcardfs**）**18 s** vs 主力机（**FUSE**）**39.6 s** |
| 4 worker 两遍墙钟 | 80.2 s vs 47.2 s（**1.70× 漂移**，跨过了 1 worker 的 45.1 s） |

- 结论：**代码本身没问题，成本在 FUSE 上新建 inode（MediaProvider 在每次 create 上收的过路费）。并发既不加价、也不增吞吐——同一目录内并发建文件约等于串行，跨目录才真并行。** Dart 侧在途 IO 实测 `p_io = 3.99` ⇒ 4 个 worker 确实各自在飞一个 IO，分派没问题；是它们**落在同一个目录**里才换不到吞吐。
- **此前为什么误判成「12× 加价」**：把 `openOut` 的**平均等待时间**当成了**单次成本**。4 个 worker 同目录时，单次 `open` 的计时里含排队时间，观测值自然随并发数上移；但**总耗时没变**，说明没有额外成本，只是同一个目录的 create 被串行化了。判据：**单价涨、总量不变 ⇒ 排队；单价涨、总量也涨 ⇒ 真加价。** 另一个干扰项是 `2.02 ms` 这个 1 worker 读数——复现不出来（1 线程新建实测 10–13.5 ms），更像「打开已存在文件」（1.15 ms）的口径。
- **对后来者的行动指引**：**同目录内多开 worker 无收益**（1→4→8 线程总耗时不动），别把「加 worker 数」当提速手段。要并行，必须让 worker **落在不同目录**：先按目录分组再分发，或按顶层条目分片；现在的 `next++` 是全局队列，4 个 worker 容易挤同一目录（`migration_fast_copy.dart:772`）。跨目录 8 线程 **3.94 s ≈ 254 文件/s** 是这台机的上限参考。
- 推论：**这台机的绝对秒数不可跨时刻比较**（1.70× 漂移）；跨机对照必须同代码同数据集。
- 出处：`docs/迁移交接/40-测量-真机基线-修复前.md` §0.2（create 系数表）、§0.4（排队 vs 加价的判定）；`docs/迁移交接/43-测量-有效并发与UI链成本.md`（主力机台架原始 `PROBE` 行、`p_io=3.99`）；`docs/迁移交接/34-执行-统口径与改红用例.md:11`（39.6 s 跨机对照的引用口径）。
- 已经排除的方向：**媒体扫描与 `create` 速度无关**。`scanFile` 默认配置下一次都不调，`applyRoot` 全部调用点都在复制循环之外，复制引擎全文无 `invokeMethod` / `MethodChannel` / `contentResolver`。

## 迁移业务面

**结论先说：只做文件复制不够。** `cp -r from/ to/` 能搬走文件（连 `download.db` 一起），但会漏掉五件事：

1. **切换生效根**：不写 `settings[22]` → 应用仍读旧根（`download.dart:174`）；写了但库没到位 → 新根开到不完整记录。
2. **活动库 inode**：`DownloadManager` 还握着旧 `download.db` 的句柄，必须 `dispose()` 再 `init()`（`download.dart:254-265`、`download_migration_controller.dart:967`）。
3. **相册隔离**：目标根没有 `.nomedia` → 系统会把几万张图全部索引（见 T12）。
4. **崩溃自愈**：整目录 rename 中途被杀只能靠 marker 判断进度（T6）。
5. **续跑状态**：哪些条目失败、哪些"已复制未清理"，只存在 pending 记录里（`download_migration_controller.dart:23-57`）。

### 三个 .db 里的路径怎么处理

- **`download.db`：不需要改任何行。** `directory` 列存相对目录名，绝对路径由 `_comicPath()` 现拼（`download.dart:288`、`:793-801`）；`size` 是 MiB 估算，与根无关。它在本链里只做两件事：seed 到目标、整目录 rename 时随目录搬走；行数是"库是否到位"的唯一判据。
- **`history.db` / `local_favorite.db`：迁移链完全不读不改。** 历史键用角色前缀（`history.dart:47-48`），不含绝对路径，换根后仍能命中；两者都挂在 managed data root 下（`history.dart:306`、`local_favorites.dart:560`），由 `getManagedDataRoots()`（`local_data_source.dart:64`）决定，与服务端配置有关。⚠️ 唯一风险：若 `from` 取的是**包含这两个库的父目录**，它们会被当普通条目搬走而应用仍从 managed root 打开 —— 两端同根时"搬完"就等于历史/收藏失联。`from` 实际取哪一层**未在真机确认**。

### .nomedia / 相册

- 下载根默认不可见：`download_root_media_visible` 默认 false（`download_media_visibility.dart:36`、`:89`）。
- `applyRoot` 是"按开关决定"的唯一入口：关 → `hideRoot` 只写 `.nomedia`（`:186`）；开 → `showRoot` 删标记 + `scanRoot`（`:211`）。**复制期间一律用 `hideRoot`**，终态才用 `applyRoot`（T12）。
- 允许相册时删标记后必须主动 `scanFiles`，一次最多 500 个文件（`download_media_visibility.dart:50`）。
- 迁移结束对源根调 `forgetRoot`，原生侧还会按 `File.exists()` 过滤（`:305`、`MigrationMediaScanner.kt:169-176`）。

### 缩略图

封面缩略图在 `<dataPath>/local_library_cache/covers/thumbs`，文件名 = hash(`coverPath|size|mtime|算法`)（`cover_thumbnail_cache.dart:1398`）。换根后 `coverPath` 变 → 键变 → 旧缩略图成孤儿并按需重生成：**不需要迁移**，但首次进列表会有一轮重生成 IO（未实测）。

### 权限与空间预检

- **move 模式**：`DownloadMigrationSpaceCheck`（`download_directory_migration.dart:923`）按 `directory` 去重后递归数文件，×1.05 + 256 MiB 余量，对目标或最近存在的祖先跑 `df -k`。探不到空间 ⇒ 禁止"rename 失败后回退复制"。
- **copy 模式**：`checkCopyMigrationSpace`（`:1191`）判"整份副本放不放得下"，**在复制开始之前**执行。`required = 预扫真实字节 × 1.05`，**不叠加** 256 MiB（那是给库 `size` 估算兜底的粗余量）。预扫未知（超 8 s 预算 / 某条目读失败）时退回库估算并叠加余量。空间不足或探不到 ⇒ **抛 `DownloadMigrationException`，目标里一个文件都不写**（T11）。move 模式不跑这条（整根 rename 不吃空间）。
- 目标在别的 App 目录 / SD 卡时，读写可能走特权通道（Shizuku / Root，`privileged_storage_access_flutter.dart:102`、`:240`）；`download.dart:235-241` 先探权限，不可用直接抛 `download_path_permission_denied`。

## 已知坑

1. **同一目录内多开 worker 没有吞吐收益**：同目录建 1,000 个文件，1 / 2 / 4 / 8 线程总耗时恒定 **13.1–13.8 s**，只有单次 `open` 的 p50 从 11 ms 涨到 108 ms（排队）。`25.9–40.3 ms` 是**排队后的观测值，不是单次成本**。**提速别先想"多开 worker"；要并行必须让 worker 落在不同目录**（跨目录 8 线程 3.94 s ≈ 254 文件/s），或先按目录分组再分发。见 §性能事实。（旧写法「并发 `create` 反向加价 12×」已作废；`copy_kernel.dart` 建目标文件那段注释已于同日同步改正。）
2. **`_scan` / `scanUs` 是命名陷阱**：`migration_fast_copy.dart:494` 的 `_scan` 与 `FastCopyProbe.scanUs` 是**目录树遍历**计时，**不是媒体扫描**。看到复制日志里的 `scan=` 就往媒体扫描上查，是这一轮已经走错过的方向。
3. **MediaProvider 会自己排空，约 90 秒**：实测待索引比例 `78.1% → 100% → 84.3% → 0%`，约 90 s 归零。所以"上一轮积压拖慢下一轮"**只在两轮间隔 < 90 s 时成立**，不是无界漂移；测性能要么间隔够久，要么显式记录上一轮结束时间。
4. **这台机用默认 copy 模式搬不完 16 GB**：待搬 16 GB / 仅 2.8 GB 可用 → copy 峰值要双份。现在**开始复制之前**就会被拒（报错里两个数字都给）。唯一能搬完的是 move 模式的整目录 rename（同盘不吃额外空间）。
5. 续跑会关掉快路径：`cleanupEntries` 非空即 `return false`（`download_directory_migration.dart:4426`），4 路文件级并发退化成"按顶层条目"的条目级并发，每条目还要整树 stat 复核。
6. 注释与代码不一致**一处**：`download_migration_controller.dart:959` 说 rename 要求活动库在 `to`，实际要求 `from`（`download_directory_migration.dart:2632-2635`）。（原先还有一处——`file_copy_progress.dart:313` 写"120：默认改回 0"，而常量是 `1`——2026-11-02 已把注释同步成「120 一度改回 0、`6af0187` 起现行是 1」。但 FUSE 上 sendfile 实测慢 5 倍、缺同会话 A/B，**默认值本身仍可疑**，见 `docs/迁移交接/16-分析-可迁移优化方向.md`。）
7. 关/开活动库是全局副作用：整目录 rename 会 `dispose()` → `rename` → `init()`，窗口期内读下载库的 UI 会看到空列表。
8. 提前写 `settings[22]` 会让活动库在新根开到不完整记录——写入必须是最后一步（`migration_task.dart:1021-1033`）。
9. 失败/待清理集合只存 basename（`download_migration_controller.dart:21-22`），绝对路径会随 SD 卡 UUID / 挂载点漂移。

## 测试布局

- 迁移专用测试 30 余个，集中在 `test/` 根：`download_directory_migration_test.dart`、`download_migration_controller_database_gate_test.dart`、`download_directory_whole_rename_test.dart`、`download_migration_copy_safety_test.dart`、`file_copy_progress_test.dart`、`copy_kernel_test.dart`、`download_migration_controller_test.dart`、`migration_fast_copy_test.dart`、`migration_task_test.dart`、`migration_checkpoints_test.dart`、`move_mode_safety_acceptance_test.dart`、`migration_fast_copy_plan_reuse_test.dart`（预扫复用：stat 计数 / 行为等价 / 清单完整性闸门）、`download_migration_copy_space_and_retention_test.dart`（copy 空间闸 + 源库留存 + 闸门拒绝时目标零新建）、`download_migration_nomedia_timing_test.dart`（`.nomedia` 中间态取样 + 三条回滚）、`pixiv_download_migration_test.dart`。
- 跑单个：`flutter test test/download_migration_copy_safety_test.dart`。
- 全局前置 `test/flutter_test_config.dart` 把任务壳的进度合并置 0，保证同步断言。
- Windows 专用 `test/support/windows_rename_lock.dart` 用 `CreateFileW` 持住不放共享删除的句柄来模拟"目录被占用"；这类用例不能与其它用例共用临时目录，**建议 `--concurrency=1`**。
- 真机验证只用 debug/profile，且**不要**为了腾空间 `adb uninstall`——会清掉真实库。
