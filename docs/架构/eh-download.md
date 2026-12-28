# 架构 · EH 磁力下载（种子发现 → 应用内 BT → 解开入库）

> 核实日期：2026-12-07（`pubspec.yaml:25` = `1.13.0+21`）。范围：EH（E-Hentai / ExHentai）详情页「下载选项」里的**磁力下载**：`gdata` 种子发现 → 应用内 BT（Android libtorrent4j / Windows aria2 sidecar）→ 解开 → 平铺入库 → 已下载页可见。
> 只写**读代码看不出来**的契约、坑与判据；实现细节看代码，来龙去脉见 [79 总纲](../计划/round-01/79-计划-EH磁力种子下载.md) 与子计划 80~84 的回写区。
> **真机手工验收未做**（本文所有"已验证"都只到单元测试 / 构建 / 单机 RPC 预检一级）。

## 1. 何时读我

- 要改 `eh_torrent_network.dart` / `eh_torrent_models.dart`（种子发现与地址合成）；
- 要改 `foundation/magnet_download/`（引擎抽象、双端实现、解包、工厂）；
- 要动 EH 下载的 `downloadType` 语义、`.magnet_temp` 临时目录、或 `_runEhentaiMagnet` 执行体；
- 要改「下载选项」弹窗的磁力项或种子二级面板；
- 用户报「磁力下载点了没反应 / 卡在 0% / 下完读不出页 / 关掉应用还在做种」时。

## 2. 先看这 8 条

1. **磁力是 `downloadType = 3`**（`online_download_manager.dart:384-385` 注释、`:1583` 写入、`:4377` 读回）。`0` 逐页、`1/2` 归档语义**一个都没改**；`_runEhentaiTask` 的分支顺序必须是 `0` → `1||2` → `3` → `else throw`（`:2438`、`:2576`、`:2698`、`:2703`）。**把 `3` 落进归档 `else` 就会去读 `auth['archiveDownload']` 当 zip 下载。**
2. **站点不下发 magnet**：只用 `gdata` 拿 `hash/name/added/tsize/fsize`，地址由 `EhTorrentNetwork.torrentUrlFor` / `magnetUriFor` **合成**（`eh_torrent_network.dart:79`、`:92`），且这是唯一入口（三层白名单，同文件 `:1-27`）。**不要把 `gallerytorrents.php` 里的链接直接喂引擎**——那串含个人 passkey。
3. **`torrentBytes` 优先于 `magnetUri`**（`magnet_engine.dart:102-104`）。manager 每次运行先尝试下 `.torrent`，失败只记 warning 继续（`online_download_manager.dart:2769-2785`）。
4. **完成后才解开**：torrent 内容边界由元数据决定，未完成时 zip 必不完整。解包入口是 `importMagnetDownload`（`magnet_import.dart:112`），只认 `.jpg/.jpeg/.png/.webp` 四种页图（`download.dart:825-832 _isImageFile`、`:732-746 _countImagesInDir`）。
5. **临时目录是 `<下载根>/.magnet_temp/<taskId>/`**（`online_download_manager.dart:2751-2757`），点开头 + 同目录 `.nomedia`；**只有三处删**：入库成功、`MagnetImportCancelled`、取消/移除（`:2729-2731`）。暂停 / 等网络 / 引擎 error **一律保留**。
6. **进度口径固定 0-100**：字节段 `0..90`、解开 `91..99`、完成 `100`（`:2841-2846`、`:2891-2896`、`:2941`）；读回时 `downloadType==3` 的 `totalPages` 必须钉死 `100`（`:4380-4382`），否则重启后 `90/200` 只显示 45%。
7. **引擎 `cancel` 只释放会话、不删盘**（`magnet_engine.dart:178-180`）；"先让引擎释放再删目录"的唯一入口是 `_cancelMagnetTask`（`:3003`），**不要新写第二处删临时目录**。
8. **生产不调 `dispose()`**：Android 靠前台服务 + 进程生命周期，Windows 靠 `--stop-with-process=<dart pid>`（`windows_magnet_engine.dart:826-852`）。`dispose` 只给测试/显式清理。

## 3. 职责与边界

把「这个画廊能不能用磁力下、下哪个版本」变成一条与逐页/归档**同构**的下载任务：入同一个队列、用同一个 `taskId = getGalleryId(link)`、抢同一个"单任务在跑"的闸、最后写同一张 `download` 表、产出同款 `1.ext..N.ext`。

- **不含**：做种/分享率/限速管理；种子搜索页；`.picadata` 迁移；Linux / macOS / iOS 引擎（`UnsupportedMagnetEngine`）；P1 的 seeds/leechers 富化（`EhTorrentInfo.seeds` 恒 null，见 `eh_torrent_models.dart:112-115`）。
- **与归档的分工**：归档只认 zip 链接并自己解压；磁力必须自己判「散图 / zip」两种形态（79 §0.3 抽样 13 例：12 个 zip + 1 个散图目录）。

## 4. 分层与文件

| 层 | 文件 | 行数 | 职责（只列读代码不显然的） |
|---|---|---|---|
| 网络 | `lib/network/eh_network/eh_torrent_models.dart` | 240 | gdata 解析与**三态判据**；`EhTorrentInfo` 全字段不可变 |
| 网络 | `lib/network/eh_network/eh_torrent_network.dart` | 237 | 地址合成（唯一入口）+ `getGalleryTorrents` + `downloadTorrentFile` + 三层白名单 |
| 抽象 | `lib/foundation/magnet_download/magnet_engine.dart` | 229 | 纯 Dart `MagnetEngine` / `MagnetEngineSnapshot` / `MagnetTaskSpec` / `UnsupportedMagnetEngine` |
| 引擎 | `lib/foundation/magnet_download/android_magnet_engine.dart` | 579 | MethodChannel 桥 + 1s 轮询 + 许可注册（构造即注册） |
| 引擎 | `lib/foundation/magnet_download/windows_magnet_engine.dart` | 1,110 | aria2 进程/端口/密钥/状态文件 + `tellStatus` 轮询 + 许可注册 |
| 引擎 | `lib/foundation/magnet_download/aria2_client.dart` | 343 | JSON-RPC 协议层（传输抽象 + 错误码中文） |
| 工厂 | `lib/foundation/magnet_download/magnet_engine_factory.dart` | 53 | 平台分派 + Windows 日志注入 + `debugMagnetEngineFactory` 测试接缝 |
| 业务 | `lib/foundation/magnet_download/magnet_import.dart` | 491 | 解开（散图直接 / 无图找 zip / 自然序 / 两段式上限） |
| 业务 | `lib/foundation/online_download_manager.dart` | 5,952 | `enqueueEhentaiMagnet`、`_runEhentaiMagnet`、队列三字段、能力查询与缓存 |
| UI | `lib/pages/online_comic/eh_comic_page_v2.dart` | 919 | 「下载选项」第三项的五态状态机 + 确认分发 |
| UI | `lib/pages/online_comic/eh_magnet_seed_sheet.dart` | 289 | 多版本二级面板（纯展示 + 选择，无 IO） |
| 原生 | `android/app/src/main/kotlin/shiki/picakeep/magnet/MagnetEngineBridge.kt` | 690 | 进程级 `MagnetRuntime` 单例 + 8 方法 + io 单线程 |
| 原生 | `android/app/src/main/kotlin/shiki/picakeep/magnet/PicaKeepMagnetService.kt` | 352 | 通知 9530 / `dataSync` 前台服务 / 看门狗 |
| 许可 | `third_party/{aria2,libtorrent4j}/` | — | 二进制留档 + `COPYING` / `LICENSE.md` / `SOURCE.txt`（含 SHA256） |

依赖方向：`pages → foundation → network`；`magnet_engine.dart` 只依赖 `dart:`（`dart test` 可直接跑）。Android 侧 `MainActivity.kt:322` connect、`:278` disconnect，`AndroidManifest.xml:327-331` 声明 service。

## 5. 对外契约（改这里要同步的口径）

### 5.1 平台通道

`shiki.picakeep/magnet_engine`（Dart `AndroidMagnetEngine.defaultChannel`，`:190`；Kotlin `MagnetRuntime.CHANNEL`，`MagnetEngineBridge.kt:38`）。8 个方法：`isAvailable` / `start` / `status` / `listTasks` / `pause` / `resume` / `cancel` / `dispose`（`:206-218`）。

- `isAvailable` → `{available: bool, reason: String?}`；非 arm64 直接 false（`:226-232`）。
- `start` → `{ok: bool, error: String?}`；参数键 `taskId / downloadDirectory / magnetUri / torrentBytes(可空) / expectedInfoHash / stopSeedingAfterComplete`，`torrentBytes` 为 null 时**不传该键**（`android_magnet_engine.dart:256-265`）。
- `status` → 状态 map，**未知 taskId 返回 null**（`MagnetEngineBridge.kt:365-377`），Dart 侧跳过该拍（`:414-418`）。
- `listTasks` 实际回包是 `{"taskIds": [...], "taskNames": {...}}`（`:379-383`），**不是纯 id 列表**，当前 Dart 侧无消费方。
- `state` 六值 `idle/downloading/paused/completed/error/cancelled`；未知字符串在 Dart 侧映射成 `error` 且 `errorMessage` 非空（`android_magnet_engine.dart:56-73`、`:95-124`）。
- 原生采状态 **500ms**（`MagnetEngineBridge.kt:42`），Dart 拉取 **1s**（`android_magnet_engine.dart:182`）；两侧都是常量，别各自调快。

### 5.2 下载任务与队列

- 入队：`enqueueEhentaiMagnet(Gallery, EhTorrentInfo) → Future<Res<bool>>`（`online_download_manager.dart:1570`）。缺 hash / 缺画廊身份直接 `Res.error`，**不落队列**（`:1572-1579`）。
- 队列三字段 `magnetUri / torrentInfoHash / torrentName` **可空**，旧版本忽略；新版本读到 `downloadType==3` 但字段缺失 ⇒ `paused = true` + `error = '磁力任务缺少种子信息'`，**不删队列、不崩**（`:4389-4394`；执行体入口同样判空抛同文案 `StateError`，`:2742-2749`）。
- 能力查询：`magnetDownloadSupported()` 首次 `isAvailable()` 探活后**缓存**（`:651-656`）。UI 只消费这个 Future，**不要直接 `createMagnetEngine()`**——每次重建都会重复探活。缓存无失效点，装/删引擎需重启应用生效。
- 暂停/取消：统一停止钩子 `OnlineDownloadTask.onStopRequested({required bool cancelled})`（`:316-321`）→ 引擎 `pause` / `cancel`。运行期引擎实例挂在 `magnetEngineAttached`（`:323-329`），`_cancelMagnetTask` 在**第一次 await 之前同步快照**它（`:3004-3007`），否则收尾竞态会漏掉 cancel。
- 取消的时序陷阱：`cancel()` 是同步方法，执行体还没收尾，`_running` 已复位 ⇒ 调度器会把刚取消的任务再拉一轮。用 `pendingMagnetCancel` 置位（`:1041-1046`）+ 调度器跳过（`:1777-1780`）+ `_finishActiveTask` 里 `acceptForMagnetResume()` 消费（`:692-694`、`:493-499`）。**这三处少一处就会出现 `startCalls == 2`。**

### 5.3 解开与入库不变量

- **只认 4 种页图**（`magnet_import.dart:85-90`）；`.gif/.avif/.bmp` 跳过并记日志——落盘会让"导入成功但页数少 / 读不出"。
- **散图 / zip 分流**：递归扫到页图直接用；**一张都没有**才去找 `.zip`，多个 zip 按文件名自然序依次解到 `targetDir/.magnet_import_staging/<全局序号>.<ext>`（`:102-144`、`:285-350`）。
- **zip 条目只按序号落盘**，条目路径完全不参与（`:328`）⇒ 天然免疫 `../` 路径穿越。
- **两段式体积上限**：写盘前按 `entry.size` 预检（`debugCheckZipEntrySize`，`:383-403`）、写后按实际输出字节复查（`_checkLimits`，`:363-371`）；单文件 256 MiB / 合计 8 GiB（`:42`、`:45`）。**只做一段会被绕过**（小声明大输出 / 大声明写完才拦）。
- **`cover.*` 不算页**：`stem == 'cover'`（`:240`、`:321`）单独走封面，`.jpeg` 统一成 `.jpg`（`:176`）。**没有封面时** manager 用 `_downloadCover` 补画廊封面（`online_download_manager.dart:2908-2920`）。
- **自然序**（`\d+|\D+` 切段按数值比，`:464-491`）：**不要照抄归档分支的词法序**（10 会排在 2 前）。
- **写盘后自增**：序号在 `_writeEntry` 成功后才 `nextIndex++`（`:331-342`），超限/写失败不留空号；去重用完整相对路径（`a/1.jpg` 与 `b/1.jpg` 不互相覆盖，`:320`、`:449-455`）。
- **入库走既有路径**：`DownloadedGallery(pageCount)..directory = safeDirectory` → `_upsertDownloadRecord` → `ImageBackgroundNotifications.committed` → `App.notifyLocalDataChanged`（`:2923-2948`）。**不要另写一套入库。**
- 目录名 `_safeName(gallery.title)`（`:3970-3977`，240 字节上限）——**同标题画廊会撞目录，与归档行为一致，是已知风险不是 bug**（79 §8 风险 6）。

### 5.4 Windows 引擎的进程契约

- 二进制释放到 `<App 数据目录>/magnet/aria2c.exe`（`windows_magnet_engine.dart:120-124`），SHA256 从**随包的 `SOURCE.txt`** 解析（`:134-158`）；清单被改则校验失败 ⇒"磁力引擎文件校验失败"。
- 启动参数固定（`:831-851`）：`--no-conf`（防用户 `aria2.conf` 干扰）、`--rpc-listen-all=false` + 随机端口（`:924-938`）+ 随机 32 hex 密钥（`:940-945`）、`--seed-ratio=0` + 引擎主动 `pause` 停做种、`--continue=true` + `--auto-file-renaming=false`（续传而非 `name.1`）。
- 就绪判定要求 `getVersionInfo().enabledFeatures` 含 `BitTorrent`（`:854-874`）；`--stop-with-process` 启动失败会**去掉它重试一次**（`:768-816`）。
- 状态文件 `magnet/aria2.state.json`（`:390`），启动时清理残留（`:876-922`）；aria2 意外退出 ⇒ 全部任务置 `error`（`:966-979`）。
- **完成判定用字节相等**（`totalBytes > 0 && receivedBytes >= totalBytes`，`:323`），**不能用 `status == 'complete'`**——BT 做种阶段 aria2 仍报 `active`。

## 6. 铁律 / 已知坑

1. **`gdata` 的 `torrentcount > 0` 却解析不出任何合法种子 ⇒ 必须抛 `parse`**（`eh_torrent_models.dart:230-238`）。返回空列表会把"解析器坏了"伪装成"这个画廊没有种子"。条目带 `error`（非法 token）⇒ `invalidArgument`（`:192-199`）。
2. **`.torrent` 失效也是 HTTP 200**（实测 75 字节纯文本）⇒ `downloadTorrentFile` 用「首字节 `0x64` + 长度 ≥ 50 + 前 4KB 含 `announce`」三项判据，只看状态码会当成成功（`eh_torrent_network.dart:217-236`）。
3. **gdata 字段混型**：`torrentcount/added/tsize/fsize` 同一响应内可能字符串也可能整数 ⇒ 一律宽松解析（`eh_torrent_models.dart:147-158`），不要写严格类型断言。
4. **Android 暂停态不能用 `state()` 判**：`TorrentStatus.State` 没有 `PAUSED`，只能用标志位 `flags().to_int() and TorrentFlags.PAUSED`（`MagnetEngineBridge.kt:644-645`）；`isPaused()` 方法不存在、`errorCode()` 恒非 null（判错用 `isError()`）、`Sha1Hash` 没有 String 构造（用 `parseHex`）。
5. **所有 libtorrent4j 调用只在 `ioHandler` 单线程**（`MagnetEngineBridge.kt:489-501`），主线程只读 `latest` 缓存。违反即卡 UI 或崩 native。
6. **`disconnect` 不销毁会话**（`:111-118`）：只有"没有存活任务"时才整套释放；否则划掉应用会把正在跑的种子杀掉。真正的 teardown 是 `dispose`。
7. **停止做种必须 `unsetFlags(AUTO_MANAGED)` + `pause()`**（`:572-579`、`:405-417`）：只 `pause()` 会被 auto-manager 重新拉起继续上传。
8. **不要把 `foundation/app.dart` / `log.dart` 引进引擎**：会经 `base.dart` 把 UI/网络/漫画源整图拖进编译（82 §11 踩坑）。Windows 引擎走 `path_provider` + 注入 `Aria2LogWriter`（工厂里接 `Log.info`，`magnet_engine_factory.dart:46-49`）。
9. **不要 `await` 单订阅 `StreamController.close()`**：无监听者时 done future 永不完成（`windows_magnet_engine.dart:700-705`、`android_magnet_engine.dart:438-454`）。
10. **`InputFileStream` 必须 `finally` 关**（`magnet_import.dart:344-349`），否则 Windows 删临时目录失败。
11. **临时目录 `.magnet_temp` 必须点开头 + 同目录 `.nomedia`**（`online_download_manager.dart:2754-2757`），否则被 MediaScanner 收录进相册。它**不是**"已丢失下载"候选（那个扫描只从 `download.db` 记录按 `directory` 生成）。
12. **`magnetDownloadSupported()` 的缓存不会失效**；`status` 未知 taskId 返回 null 而非抛错；`disconnect` 不销毁会话——这三条都是有意设计（见 §5），改之前先读对应注释。

## 7. 改这里要连带看

- 改 `downloadType` 分支 → `online_download_manager.dart:384`、`:1583`、`:2438`、`:2576`、`:2698`、`:4377`、`:4380` 七处；**漏一处就是静默走错分支**。
- 改 `MagnetEngine` 接口 → 81/82 两个实现 + `UnsupportedMagnetEngine` + 工厂 + `test/magnet_engine_contract_test.dart`（14 条契约断言）。
- 改通道名 / 通知 id / channel id → Dart 与 Kotlin 两侧常量 + 单测写死的期望值（`9530` / `picakeep_magnet` / `shiki.picakeep/magnet_engine`）。
- 改页图扩展名 → 同时看 `download.dart:825-832`、`:732-746` 与 `reading_data.dart` 的页数口径（扩格式要另立主题）。
- 动临时目录 → `_runEhentaiMagnet` 的 `finally` + `_discardMagnetTemp` + `_cancelMagnetTask`（三处删除点）+ `_removeStalePageFiles`（`magnet_import.dart:405-415`，失败重试的残留清理）。
- 改 EH 详情页下载弹窗 → 0/1/2 的文案、顺序、`isDownloading` 去重提示**逐字不能动**（`test/eh_download_options_test.dart` 11 条锁着）。
- 架构总览：[00-总览.md](00-总览.md) §2 / §7 / §8 / §10；归档入库的读取侧契约见 [archive.md](archive.md) 与 [transfer.md](transfer.md)。

## 8. 测试布局

| 文件 | 条数 | 覆盖 |
|---|---:|---|
| `test/eh_torrent_models_test.dart` | 19 | gdata 解析三态、混型、坏条目跳过 |
| `test/eh_torrent_network_test.dart` | 19 | 地址合成、零 HTTP 的非法入参、bencode 头判据、200 错误页 |
| `test/magnet_engine_contract_test.dart` | 14 | 纯 Dart 接口契约（`dart test` 可直接跑） |
| `test/magnet_engine_android_test.dart` | 24 | 通道名、六态映射、三态幂等、轮询、许可注册 |
| `test/magnet_engine_windows_test.dart` | 41 | 二进制释放/校验、RPC 映射、进程与终态、停做种 |
| `test/magnet_engine_factory_test.dart` | 5 | 平台分派与测试接缝 |
| `test/eh_magnet_import_test.dart` | 11 | 自然序、散图/zip 分流、两段式上限、取消清理 |
| `test/eh_magnet_queue_test.dart` | 13 | 队列三字段往返、进度/测速、暂停保留、取消时序 |
| `test/eh_download_options_test.dart` | 11 | 弹窗五态与 0/1/2 逐字不动 |
| `test/eh_magnet_seed_sheet_test.dart` | 12 | 排序/格式化/语义标签 |
| **合计** | **169** | 全部为离线单测；**无真机、无真实 BT** |

跑法：`flutter test test/<file>`；**不要并行跑两个 `flutter test`**（`flutter pub get` 抢 pub 锁会在 `loading …` 阶段直接 `[E]`）。Windows 上建议 `--concurrency=1`（`test/support/windows_rename_lock.dart` 的既有约束）。
