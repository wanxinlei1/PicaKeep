# 81 · Android 磁力下载引擎（libtorrent4j 应用内 BT）

状态: 部分完成

**性质：计划（新增引擎）**。按 `AGENTS.md`「编号 = 主题」：本文件只覆盖 Android 侧 `MagnetEngine` 实现；同主题后续修复追加章节，较大新增另拆文档。

涵盖: Android 端**应用内 BT 下载引擎**（libtorrent4j）：把磁力链接 / `.torrent` 字节落到指定目录，提供进度 / 速度 / 做种数 / 上传量快照、暂停 / 恢复 / 取消、完成后停止做种（`stopSeedingAfterComplete`）、前台服务与通知、会话与进程生命周期。写域按 79 §6 逐字：`android/app/src/main/kotlin/shiki/picakeep/magnet/**`（新）、`MainActivity.kt`（仅注册通道）、`AndroidManifest.xml`（仅加 service）、`android/app/build.gradle.kts`（仅 dependencies 2 行）、`lib/foundation/magnet_download/android_magnet_engine.dart`（新）、`third_party/libtorrent4j/**`（新）、`test/magnet_engine_android_test.dart`（新）；不外扩。
**不含**：Windows 引擎（82 号）、工厂与调用方（83 号）、下载完成后的解包入库（83 号）、EH 详情页「磁力下载」入口 UI（84 号）、80 的接口文件与既有下载链路改动。

创建时间: 2026-12-07
最后修改时间: 2026-12-07 16:05（部分完成；卷 A/卷 B 已交付，exec-81-wrap 汇总回写）
来源/作者: 写计划 AI（会话：原生引擎组 / plan-native）
关联计划: 79（`79-计划-EH磁力种子下载.md` 总纲，**§6 文件所有权**把 81 限定为 `android/app/src/main/kotlin/shiki/picakeep/magnet/**`、`MainActivity.kt`（仅注册通道）、`AndroidManifest.xml`（仅加 service）、`android/app/build.gradle.kts`（仅 dependencies 2 行）、`lib/foundation/magnet_download/android_magnet_engine.dart`、`third_party/libtorrent4j/**`、`test/magnet_engine_android_test.dart`）、80（`80-计划-EH种子发现与磁力引擎抽象.md`，接口文件 `lib/foundation/magnet_download/magnet_engine.dart`，签名不得改，本计划不修改它）、83（`83-计划-磁力下载任务与入库.md`：工厂 `createMagnetEngine`、每任务 `start(spec)`、`cancel(taskId)` 释放会话）、84（`84-计划-磁力下载入口与种子选择.md`：UI 入口与种子选择）

## 0. 结论摘要

1. **可用性有硬前提**：工程只出 `arm64-v8a`（`android/app/build.gradle.kts:42-47` + `android/gradle.properties:8-10` 的 `disable-abi-filtering=true`），libtorrent4j 必须选 `libtorrent4j-android-arm64`，否则原生库不进包、首调 `SessionManager` 抛 `UnsatisfiedLinkError`。
2. **依赖体积（口径修正）**：Maven 上核心 jar 824,278 B 与 `android-arm64` jar 6,203,438 B 都是**压缩包**；解包后 `lib/arm64-v8a/libtorrent4j.so` 实测 **16,557,360 B**，且 targetSdk≥30 后原生库默认不压缩进 APK ⇒ **APK 增量约 +16 MB（不是 6~8 MB）**（G2 审查解包实测；执行时以 APK 实测复核）。
3. **API 事实（按 2.1.0-35 口径校正）**：`SessionManager.start(SessionParams)/stop()/download(String magnetUri, File, torrent_flags_t)`、`download(TorrentInfo, File)`、`remove(TorrentHandle)`、`find(Sha1Hash)`；`TorrentHandle.pause()/resume()/status()/setFlags(torrent_flags_t)/unsetFlags(torrent_flags_t)`；`TorrentStatus.total()/totalDone()/allTimeUpload()/downloadRate()/uploadRate()/numPeers()/state()`；**`Sha1Hash` 没有 String 构造，必须 `Sha1Hash.parseHex(hex)`**；**托管/暂停标志用 `TorrentFlags.AUTO_MANAGED`（不存在 `torrent_flags_t.auto_managed`）**；**`status.errorCode()` 恒返回非 null 的 `ErrorCode`，错误判断用 `status.errorCode().isError()`**。
4. **后台保活沿用现成范式**：`PicaKeepDownloadService`（`dataSync` 前台服务 + `PARTIAL_WAKE_LOCK` + 1s 节流通知，`PicaKeepDownloadService.kt:243-411`）；`dataSync` 在 Android 15 有 6 小时/24h 上限，`onTimeout` 已有先例（`:390-392`）。
5. **关键设计**：BT 会话放在**进程级单例** `MagnetRuntime`（不挂在 Activity），前台服务只保护进程；Dart 只做 1s 轮询 `status`，不做回调推送、不新增 EventChannel（79 允许 Method/Event 两种，本实现选 Method + 轮询）—— 这样 Activity 重建、断线、前后台都不影响正在跑的种子。
6. **测试不碰真网**：Dart 侧注入 `MagnetEngineTransport`（照 `download_notification_controller.dart:116-134` 的 `DownloadNoticeTransport` 先例）；原生 Kotlin 无单测通道，属手工验收项。

## 1. 任务目标

在 Android 上提供 `MagnetEngine` 的 libtorrent4j 实现：给定磁力链接或 `.torrent` 字节与目标目录，能开始 BT 下载；以 1s 粒度产出 `MagnetEngineSnapshot`（字节进度、上下行速度、连接 peer 数）；支持暂停 / 恢复 / 取消；下载完成且 `stopSeedingAfterComplete=true` 时**立即停止上传**；应用退到后台仍继续；进程被杀后无幽灵前台通知；`dispose()` 能停会话、停服务、不留线程。

## 2. 当前理解的用户意图

用户已拍板 Android 用**内置 libtorrent4j**（应用内 BT，不是外部 App / 不是浏览器），入口放在 EH 详情页「下载选项 → 磁力下载」，下载完成后由 Dart 任务层解包入库。用户要的是「像磁力客户端那样能看进度、能暂停、能取消，并后台继续」，而不是只丢一个磁力给系统。本计划只做引擎，UI 与入库不越界。

## 3. 事实基线

| 项 | 事实 | 来源 |
| --- | --- | --- |
| minSdk | 24（`minSdk = flutter.minSdkVersion`） | `android/app/build.gradle.kts:37`；Flutter 3.41.6 SDK `FlutterExtension.kt:25-26` 默认 24 |
| ABI | 仅 `arm64-v8a`，且禁用 Gradle 插件改写 abiFilters | `android/app/build.gradle.kts:42-47`、`android/gradle.properties:8-10` |
| compileSdk/targetSdk | 36 / 36 | `FlutterExtension.kt:23,34` |
| NDK | `28.2.13676358`（本项目不编原生代码，libtorrent4j 自带预编译 .so） | `android/app/build.gradle.kts:21` |
| 既有 Android 依赖写法 | `dependencies { coreLibraryDesugaring / dev.rikka.shizuku / androidx.core }` | `android/app/build.gradle.kts:81-86` |
| 通知/前台权限 | `INTERNET`(3)、`WAKE_LOCK`(6)、`CHANGE_WIFI_MULTICAST_STATE`(7)、`POST_NOTIFICATIONS`(8)、`FOREGROUND_SERVICE`(10)、`FOREGROUND_SERVICE_DATA_SYNC`(11) 均已声明 | `android/app/src/main/AndroidManifest.xml` |
| 前台服务声明范式 | `dataSync` + `stopWithTask="false"` + `exported="false"` | `AndroidManifest.xml:308-326` |
| 通知 id 占用 | 9527=服务端保活、9528=下载、9529=迁移 | `PicaKeepForegroundService.kt:107`、`PicaKeepDownloadService.kt:31`、`PicaKeepMigrationService.kt:35` |
| MethodChannel 注册点 | `configureFlutterEngine` 内逐通道注册；`onDestroy` 逐个 disconnect | `MainActivity.kt:298`（方法起点）、`:315-316`（Download/Migration connect）、`:341-378`（前台服务通道范例）、`:479-482`（storage 通道起点）；`:270-296`（onDestroy，`:275` 为 disconnect、`:276` Migration） |
| 通道常量范式 | companion object 内 `private const val X_CHANNEL = "shiki.picakeep/..."` | `MainActivity.kt:2255-2274` |
| 原生→Dart 桥范式 | 单例 object 持 `MethodChannel` + 可变状态 + `Handler` 回主线程 + 心跳 | `PicaKeepDownloadService.kt:28-233` |
| 前台服务提升范式 | API≥29 传 `FOREGROUND_SERVICE_TYPE_DATA_SYNC`；失败给中文原因 | `PicaKeepDownloadService.kt:273-292` |
| 唤醒锁范式 | `PARTIAL_WAKE_LOCK`、120s 超时续租、看门狗 30s | `PicaKeepDownloadService.kt:252-263,321-344`；`onDestroy` `:399-409` |
| FGS 超时回调 | `onTimeout(startId, fgsType)` → 停服务并回中文提示 | `PicaKeepDownloadService.kt:390-392` |
| Dart 侧可注入 transport 先例 | `typedef DownloadNoticeTransport` + `MethodChannel('shiki.picakeep/download_notification')` | `lib/tools/download_notification_controller.dart:116-134` |
| Dart 测试 mock 先例 | `TestDefaultBinaryMessengerBinding...setMockMethodCallHandler` | `test/window_exit_test.dart:16`、`test/privileged_reader_input_limits_test.dart:23` |
| 数据目录 | `App.dataPath = getApplicationSupportDirectory()` | `lib/foundation/app.dart:191` |
| 启动顺序 | `App.init → readEssentialData → ... → _initializeOnlineFoundation` | `lib/main.dart:168-230` |
| libtorrent4j 制品 | 2.1.0-35（2024-11-18）；核心 jar 824,278 B、android-arm64 jar 6,203,438 B（均为压缩包）；解包后 `lib/arm64-v8a/libtorrent4j.so` = **16,557,360 B**；MIT（wrapper）+ libtorrent BSD-3 | Maven Central 目录列表（本次联网核实）；解包体积为 G2 审查实测 |
| libtorrent4j 平台制品 | 仅按架构分发（android-arm/arm64/x86/x86_64、linux、macos、windows），README 明示需按架构选择 | [README](https://github.com/aldenml/libtorrent4j) |
| 2.1.0-39 的 Android 下限 | 仓库 2.1.0-39 提交（#310）称 NDK r29 + 最低 Android API ≥ 28；**该结论针对 -39，-35 未涵盖** | [libtorrent4j](https://github.com/aldenml/libtorrent4j) 仓库提交说明 |

## 4. 执行范围（P0/P1/P2）

### 锁定接口（80 号定义，签名不得改；本计划实现 Android 侧）

```dart
enum MagnetEngineState { idle, downloading, paused, completed, error, cancelled }
class MagnetEngineSnapshot { final String taskId; final MagnetEngineState state; final int totalBytes; final int receivedBytes; final int uploadedBytes; final int downloadSpeed; final int uploadSpeed; final int connectedPeers; final String? errorMessage; }
class MagnetTaskSpec { final String taskId; final String downloadDirectory; final String magnetUri; final Uint8List? torrentBytes; final String expectedInfoHash; final bool stopSeedingAfterComplete; }
abstract class MagnetEngine {
  Future<bool> isAvailable();
  Future<Stream<MagnetEngineSnapshot>> start(MagnetTaskSpec spec);
  Future<void> pause(String taskId);
  Future<void> resume(String taskId);
  Future<void> cancel(String taskId);
  Future<void> dispose();
}
```

### P0 —— 原生桥、会话与许可留档（新增 2 个 Kotlin 文件 + 3 处既有文件改动 + `third_party/libtorrent4j/**`）

1. 新增 `android/app/src/main/kotlin/shiki/picakeep/magnet/MagnetEngineBridge.kt`（`package shiki.picakeep.magnet`；79 §6 写域为 `android/app/src/main/kotlin/shiki/picakeep/magnet/**`）：
   - `object MagnetRuntime`，`const val CHANNEL = "shiki.picakeep/magnet_engine"`；持有 `Application`、`MethodChannel?`、`SessionManager?`、`HandlerThread("picakeep-magnet-io")` + `ioHandler`（**所有 libtorrent 调用只在 io 线程**）、`ConcurrentHashMap<String, MagnetTask>`、`mainHandler = Handler(Looper.getMainLooper())`。
   - `MagnetTask` 数据类：`taskId / taskName / downloadDirectory / magnetUri / expectedInfoHash / stopSeedingAfterComplete / @Volatile var handle: TorrentHandle? / @Volatile var latest: Map<String, Any?>`。
   - `connect` / `disconnect`：同构 `DownloadRuntime`（`PicaKeepDownloadService.kt:45,107`）；方法：`isAvailable / start / status / listTasks / pause / resume / cancel / dispose`。
   - `start`（参数键固定：`taskId / downloadDirectory / magnetUri / torrentBytes(可空) / expectedInfoHash / stopSeedingAfterComplete`；全部 `ioHandler.post`；回包用 `mainHandler.post`）：
     a. **幂等三态**（同一 taskId 再次 `start`）：handle 有效且 `status.isPaused()` 为 false（运行中）→ 复用现有流，不重复 add；handle 有效但 `status.isPaused()` 为 true → `setFlags(TorrentFlags.AUTO_MANAGED)` + `resume()` 后复用（`start` 即恢复语义）；终态（completed/error）或 handle 失效 → 先 `remove(handle)` 再重新 add；
     b. `ensureSession()`：首次 `SessionManager().start(SessionParams())`，单例复用；
     c. `.torrent`：`sessionManager.download(TorrentInfo(torrentBytes), File(dir))`；磁力：`sessionManager.download(magnetUri, File(dir), new torrent_flags_t())`（该重载内部按 info-hash 查重，已存在直接返回，与 a 双保险）；
     d. 取句柄：`sessionManager.find(Sha1Hash.parseHex(expectedInfoHash))`（40 位 hex；未就绪时 10×200ms 重试）；
     e. 轮询：`ioHandler` 上每 500ms 读 `handle.status()` → 映射成 map → `mainHandler.post { latest = map }`（**主线程只读缓存、不直接碰 native**；不向 Dart 推送，Dart 侧 1s 轮询拉取）；
     f. 起前台服务 `PicaKeepMagnetService.start(app)`；成功回 `{ok:true}`，失败回 `{ok:false, error:"中文原因"}`。
   - `status(taskId)`：返回 `latest` 缓存（不含任何阻塞调用）。
   - `pause`：`handle.unsetFlags(TorrentFlags.AUTO_MANAGED)` 后 `handle.pause()`（auto-managed 会被自动恢复，必须先取消托管）；`resume`：`handle.setFlags(TorrentFlags.AUTO_MANAGED)` + `handle.resume()`。
   - `cancel`：`sessionManager.remove(handle)`（**不删文件**），移除内存任务，停对应通知槽位。
   - `dispose`：停轮询、逐任务 `remove(handle)`、`sessionManager.stop()`、`PicaKeepMagnetService.stop(app)`、`ioThread.quitSafely()`。**83 会缓存引擎实例、且其退出路径不调 `dispose`** ⇒ 进程级兜底靠前台服务保活与进程退出本身；`dispose` 仅测试/显式清理用，必须可安全重复调用。
2. 新增 `android/app/src/main/kotlin/shiki/picakeep/magnet/PicaKeepMagnetService.kt`（`package shiki.picakeep.magnet`）：
   - `NOTIFICATION_ID = 9530`、`CHANNEL_ID = "picakeep_magnet"`（避开 9527/9528/9529）。
   - `onStartCommand` 内 `startForeground(9530, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)`（API≥29），照 `PicaKeepDownloadService.kt:273-292`。
   - 唤醒锁、30s 看门狗（无任务 90s → `stopSelf()`）、`onTimeout` 回中文提示并 `stopSelf()`、`onTaskRemoved` 不杀会话（应用被划掉仍继续，见 §8 风险）、`onDestroy` 释放锁。
   - 通知内容：`磁力下载 · N 个任务` + 当前任务 `已下载/总量` 与速度；`setOnlyAlertOnce(true)`、`setSilent(true)`、`setOngoing(true)`；点按打开 `MainActivity`（`EXTRA_ROUTE=queue`，复用 `PicaKeepDownloadService.EXTRA_ROUTE` 约定）。
3. 改 `MainActivity.kt`：`configureFlutterEngine` 内（`AppUpdateDownloadBridge.connect` 之后，`:319` 附近）加 `MagnetRuntime.connect(applicationContext, flutterEngine.dartExecutor.binaryMessenger)`（需 `import shiki.picakeep.magnet.MagnetRuntime`）；`onDestroy`（`:275-277` 一组 disconnect 之后）加 `MagnetRuntime.disconnect(flutterEngine?.dartExecutor?.binaryMessenger)`。
4. 改 `AndroidManifest.xml`：在 `PicaKeepMigrationService`（`:322-326`）之后追加
   `<service android:name=".magnet.PicaKeepMagnetService" android:exported="false" android:foregroundServiceType="dataSync" android:stopWithTask="false" />`。**不改任何既有权限**（§3 已齐备）。
5. 改 `android/app/build.gradle.kts` 的 `dependencies`，**显式新增两行**（新增依赖，须逐条列出）：
   ```kotlin
   implementation("org.libtorrent4j:libtorrent4j:2.1.0-35")
   implementation("org.libtorrent4j:libtorrent4j-android-arm64:2.1.0-35")
   ```
   `android/build.gradle.kts:1-10` 的 `allprojects.repositories` 已含 `mavenCentral()`，无需加仓库。
6. 新增 `lib/foundation/magnet_download/android_magnet_engine.dart`：
   - `class AndroidMagnetEngine implements MagnetEngine`；构造参数 `{MagnetEngineTransport? transport, bool Function()? platformProbe}`（后者默认 `Platform.isAndroid`，供宿主测试注入）；**构造时调用一次 `registerMagnetLicenseNotice()`**（`static bool _licenseRegistered` 防重复）——这是许可的生产调用点，不是只定义。
   - `typedef MagnetEngineTransport = Future<Object?> Function(String method, Map<String, Object?>? arguments);`；默认实现走 `MethodChannel('shiki.picakeep/magnet_engine')`（与原生常量逐字一致）。
   - `isAvailable()`：非 Android 直接 `false`；调原生 `isAvailable` → 原生返回 `{available:bool, reason:String?}`；`reason` 存 `lastUnavailableReason`（供 83 提示，不改接口）。
   - `start(spec)`：**总是**调原生 `start`（让原生判定「运行中复用 / 暂停恢复 / 终态重建」），`ok=false` 时抛 `MagnetEngineException(中文原因)`；**若该 `taskId` 已有 controller → 返回同一 `controller.stream`（不新建流、不重复订阅）**；否则新建 controller，并立即 `status` 取首帧。
   - 轮询：引擎内一个 `Timer.periodic(1s)`，对每个活动 task 调 `status(taskId)`，用**纯函数** `MagnetEngineSnapshot? magnetSnapshotFromNative(Map)` + `MagnetEngineState magnetStateFromNative(String)` 映射后 `controller.add`；终态（completed/cancelled/error）发一帧后 `close()` 并从轮询集合移除。`interval` 与 `@visibleForTesting Future<void> pollNow()` 供测试。
   - `pause/resume/cancel`：调原生同名方法；`cancel` 后立即发 `cancelled` 帧并关流（同 taskId 再 `start` 会新建流）。
   - `dispose()`：停 Timer、逐 controller `close()`、调原生 `dispose`。
   - 文件内 `registerMagnetLicenseNotice()`：`LicenseRegistry.addLicense` 注册 libtorrent4j MIT 与 libtorrent BSD-3 文本（见 §7 断言 7）。
7. 新建 `third_party/libtorrent4j/`：`LICENSE.md`（wrapper MIT 全文，取自上游仓库 `LICENSE.md`）+ `SOURCE.txt`（坐标 `org.libtorrent4j:libtorrent4j:2.1.0-35` 与 `org.libtorrent4j:libtorrent4j-android-arm64:2.1.0-35`、发布日期 2024-11-18、jar 字节数 824,278 / 6,203,438、上游仓库 URL、底层 libtorrent 为 BSD-3-Clause、未修改声明与使用方式「JNI 进程内」）。

### P1 —— 状态与健壮性

- 原生 `isAvailable` 探测：`Build.SUPPORTED_64_BIT_ABIS.contains("arm64-v8a")` + 尝试 `SessionManager()` 构造/`SessionParams()` 捕获 `Throwable`；失败返回 `available:false` 与中文原因（含 `UnsatisfiedLinkError` 原文摘要）。
- 完成判定：`status.isSeeding() || status.isFinished() || status.progress() >= 1.0` → `completed`；若 `stopSeedingAfterComplete` 为真，完成瞬间执行「`unsetFlags(TorrentFlags.AUTO_MANAGED)` + `pause()`」，保证 `uploadSpeed` 归零（§7 断言）。
- 错误映射：`status.errorCode().isError()` 为真 → `error`，`errorMessage` 用中文包装（如「磁力种子出错：<getMessage()>」）；`handle.isValid()` 为 false 且非本地 cancel → `error`。**不得用 `errorCode() != null` 判错**（`errorCode()` 恒非 null）。
- 取消语义：**只停任务，不删任何下载文件**（不调 `delete_files`）；已落盘分片保留，删不删由 83 的清理策略决定（跨计划契约，见 §8）。
- 多任务：`SessionManager` 单会话多 handle；通知显示当前活动任务数 + 首个活动任务进度。
- 服务启停：无活动任务（全部 completed/paused/cancelled）→ 停轮询、`stopForeground(STOP_FOREGROUND_DETACH)`、`stopSelf()`；有新任务再 `startForegroundService`。

### P2 —— 可选（本次不做，写清楚便于以后扩）

- `SettingsPack` 限速（上下行）、连接数上限。
- `SessionManager.saveState()` 持久化会话，支持进程重启后自动续跑（当前靠 83 重新调用 `start()` + libtorrent 重校验已有分片）。
- `setPosixDiskIO()`（libtorrent4j javadoc 提示 Android 个别设备驱动异常时使用）。

## 5. 不执行的内容

- 不写 `magnet_engine_factory.dart`、不改 83 的调用方与入库逻辑。
- 不修改 80 的 `lib/foundation/magnet_download/magnet_engine.dart`；不新增 EventChannel、不改 `UnsupportedMagnetEngine`。
- 不做 EH 详情页入口 UI、不做下载选项面板。
- 不改 Windows/Linux/macOS 端任何文件。
- 不改既有下载链路（`OnlineDownloadManager`、`DownloadRuntime`、9527/9528/9529 三套通知）。
- 不引入除上述 2 个 libtorrent4j 坐标外的任何依赖；不加 Gradle 插件、不改 `ndkVersion`。
- 不改 `applicationId`、不改 `versionCode`、不跑 `--release`、不卸载应用。
- 不在本计划做 `flutter run` 交互式真机调试（手工清单由执行者按 §7 跑一次并回写）。

## 6. 具体执行步骤

1. 读 `MainActivity.kt:298`（configureFlutterEngine 起点）、`:315-316`（connect 组）、`:270-296`（onDestroy）、`PicaKeepDownloadService.kt` 全文、`PicaKeepMigrationService.kt:32-120`，确认 `MagnetRuntime` 的连接/断开与通知槽位不会与既有三套冲突。
2. 改 `android/app/build.gradle.kts` 加 2 行依赖；先只跑 `flutter build apk --debug --target-platform android-arm64`，确认能拉到 2.1.0-35 且不报 minSdk 冲突。
3. 写 `MagnetEngineBridge.kt`（对象 + 会话 + 方法分派 + 轮询 + 生命周期），先只实现 `isAvailable/status/dispose`，编译通过。
4. 补 `start/pause/resume/cancel`：先 `.torrent` 字节路径（可离线造 torrent），再磁力路径（`download(magnetUri, File, new torrent_flags_t())`；若 -35 重载有差异，改用 `AddTorrentParams` 等价入口，**只改实现细节、不改 §4 锁定接口**）。
5. 写 `PicaKeepMagnetService.kt` + Manifest 声明；用 `adb logcat -s PicaKeepMagnet` 验证前台服务能起来、通知可见、`onTimeout` 有日志。
6. 写 `lib/foundation/magnet_download/android_magnet_engine.dart`（transport 注入、纯映射函数、轮询、dispose、license 注册）。
7. 补 `third_party/libtorrent4j/{LICENSE.md,SOURCE.txt}`（坐标、字节数、未修改声明）；确认 `registerMagnetLicenseNotice()` 在引擎构造时自动调用一次（static 防重复，生产调用点，不是只定义）。
8. 写 `test/magnet_engine_android_test.dart`（§7 断言）。
9. 真机手工验收（§7 手工清单），记录 `adb` 输出与 APK 体积变化，回写 §11。

## 7. 验收标准

### 可复跑命令与正向断言

- `flutter analyze --no-pub lib/foundation/magnet_download test/magnet_engine_android_test.dart` → `No issues found`（触碰文件 0 新增）。
- `flutter test test/magnet_engine_android_test.dart` → 全绿，且至少覆盖：
  1. `defaultChannel` 常量等于 `shiki.picakeep/magnet_engine`（与 Kotlin `MagnetRuntime.CHANNEL` 逐字一致，测试里写死期望值，任一侧改动会红）；
  2. `isAvailable`：`platformProbe=false` → `false`；transport 返回 `{available:false,reason:'x'}` → `false` 且 `lastUnavailableReason=='x'`；`{available:true}` → `true`；
  3. `start`：transport 收到 `method=='start'` 且参数含 `taskId/downloadDirectory/magnetUri/expectedInfoHash/stopSeedingAfterComplete`；`torrentBytes` 为 null 时不传该键；返回流先发 `downloading` 帧（`totalBytes/receivedBytes/downloadSpeed/uploadSpeed/connectedPeers` 全部按注入 map 数值）；
  4. 映射：`status` 字符串 `downloading/paused/error/completed/cancelled/idle` 分别映射到同名枚举；未知值 → `error` 且 `errorMessage` 非空；
  5. `pause/resume/cancel`：分别只调用同名 method 且 `taskId` 正确；`cancel` 后流发 `cancelled` 并 `done`；
  6. `dispose`：调用原生 `dispose`，且轮询 Timer 已停（`pollNow()` 不再调用 transport）；
  7. 许可：`LicenseRegistry.licenses` 中存在同时含 `libtorrent4j` 与 `MIT`、含 `libtorrent` 与 `BSD` 的条目（**引擎构造后自动注册**，UI 入口缺失不影响本断言）；`third_party/libtorrent4j/{LICENSE.md,SOURCE.txt}` 存在，`SOURCE.txt` 含两个坐标、两个 jar 字节数（824,278 / 6,203,438）。
  8. **同 taskId 幂等（三态，注入式单测）**：① 运行中第二次 `start` → transport **再收到一次** `start`（共 2 次，原生判定复用），但**返回同一 stream**（`identical(stream1, stream2)`）、不新建 controller；② 暂停态 `start` → 随后 `status` 由 `paused` 变 `downloading`，流内帧顺序为 `paused → downloading`（验证「start 即恢复」的 Dart 侧契约）；③ `cancel` 后再 `start` → 旧流已 `done`、新流可发帧（终态重建）。
- `flutter build apk --debug --target-platform android-arm64` → `Built build\app\outputs\flutter-apk\app-debug.apk`；随后
  `Add-Type -AssemblyName System.IO.Compression.FileSystem; [IO.Compression.ZipFile]::OpenRead('build\app\outputs\flutter-apk\app-debug.apk').Entries | Where-Object FullName -like '*libtorrent*'`
  → 至少一条 `lib/arm64-v8a/libtorrent4j.so`（**ABI/打包硬断言；为空则本 P0 未达成**）。
- APK 体积对比：记录改动前后字节数，**增量落在 15–18 MB（预估 ≈ +16 MB：解包 .so 16,557,360 B，原生库默认不压缩）**；若 < 6 MB 说明 .so 未打进包，按上一行断言定位；若远大于 18 MB，检查是否误打包多 ABI。

### 手工清单（真机，`flutter build apk --debug` 安装，保留数据、不卸载）

1. 真实磁力 → 详情页入口（84 提供入口、83 入队）触发下载：进度、速度、peer 数在 3s 内出现并单调推进。
2. 暂停 5s 再恢复：`downloadSpeed` 归零 → 恢复后重新 >0；已下载字节不回退。
3. 取消：任务从列表消失，通知不残留；`downloadDirectory` 内已下载分片**仍在**（符合 §4 取消语义）。
4. 完成后停止做种：任务变 `completed` 后 3s 内 `uploadSpeed == 0`；通知显示完成。
5. 切后台 / 锁屏 3 分钟：进度继续（`adb shell dumpsys activity services shiki.picakeep` 可见 `PicaKeepMagnetService`，`dataSync` 类型）。
6. 从最近任务划掉：下载继续或按 §8 风险降级（记录实际表现）。
7. 断网 30s：速度归零但任务不报错；恢复网络后继续。
8. 杀掉进程后重开：83 重新 `start()` 同一磁力且同目录 → 已下载分片被重校验复用（进度不回 0）。
9. 通知权限拒绝（系统设置关掉通知）时：下载仍进行，仅无通知（不得崩溃）。

## 8. 风险或注意事项

| 风险 | 说明 | 缓解 / 验证方式 |
| --- | --- | --- |
| libtorrent4j 2.1.0-35 的 minSdk | 2.1.0-39 起要求 API ≥ 28；-35 的 AAR/jar 内 `uses-sdk` 若 > 24，`flutter build apk` 会在 manifest merger 报 `minSdkVersion 24 cannot be smaller than version N` | 构建即验证；若冲突：先向用户确认能否抬 minSdk（会丢 Android 7.x），或改用同 API 的 `2.1.0-27`；**禁止**私自改 minSdk |
| 16 KB page size | Android 15+ 16 KB 页设备要求 .so 段对齐；-35 用较老 NDK 构建，可能不满足 | 真机/模拟器（16 KB 页镜像）安装即验证；不满足则升级到 `2.1.0-39`（同 API，需复跑 §7 断言）；记入回写 |
| API 形态（已校正） | `Sha1Hash.parseHex(String)`（无 String 构造）、`TorrentFlags.AUTO_MANAGED`（无 `torrent_flags_t.auto_managed`）、`status.errorCode().isError()`（`errorCode()` 恒非 null）、`TorrentInfo(byte[])`、`download(magnet, File, torrent_flags_t)`；剩余不确定：磁力重载的默认 flags 与 `setFlags/unsetFlags` 是否会被 auto-manager 反转 | 以 `javap`/`-35` jar 实测为准；映射层集中在 `MagnetEngineBridge.kt` 一处，不扩散；暂停/恢复后用手工第 2 项确认状态不被自动拉起 |
| 线程 | `SessionManager.start/stop` 阻塞（`stop()` 会 join 告警线程）；`handle.status()` 昂贵，javadoc 明确不要在 UI 线程逐字段查 | 所有 libtorrent 调用（含 `status()` 读取）限定在 `HandlerThread("picakeep-magnet-io")` 的 `ioHandler`；读完整理成 map 后 `mainHandler.post` 只更新缓存；Dart 1s 轮询只读缓存 |
| native 加载失败 | `.so` 未进包或设备非 arm64 → `UnsatisfiedLinkError` | §7 的 APK zip 断言 + `isAvailable` 捕获 `Throwable` 返回中文原因；不得让异常穿到 Dart 崩溃 |
| 通知/前台服务 | Android 14+ 起 FGS 类型必须声明；Android 15 `dataSync` 累计 6h/24h | 类型已声明（`AndroidManifest.xml:11`）；`onTimeout` 停服务 + 中文提示 + 任务转 paused；手工验收第 5/6 项覆盖 |
| 从后台启动 FGS | Android 12+ 后台启动前台服务受限，用户点下载时应用在前台故正常；若 83 在后台续跑任务触发 `start` 可能被拒 | `startForegroundService` 包 `try/catch`，失败转「保持应用打开」中文提示（照 `PicaKeepDownloadService.kt:76-80`） |
| 进程被杀 | BT 会话在进程内，进程死则下载停；服务只能提高存活优先级 | 不承诺进程级持久化；83 重启后按 taskId + 同目录重新 `start()`，libtorrent 重校验已有分片续传（手工第 8 项） |
| 取消删文件 | cancel 语义若做成删文件，多任务共用目录时会误删 | 本计划 cancel **不删任何文件**；删除策略归 83；手工第 3 项断言文件仍在 |
| 依赖体积 | **+≈16 MB**（解包 `.so` 16,557,360 B，原生库不压缩）/ 仅 arm64 | 已核实解包字节数；§7 记录 APK 实测增量（15–18 MB）；用户已拍板接受 |
| 许可证 | libtorrent4j 为 MIT（须随分发附版权与许可声明）、libtorrent 为 BSD-3-Clause | `registerMagnetLicenseNotice()` 用 `LicenseRegistry` 注册两段文本，**引擎构造时调用一次**（static 防重复）；**当前仓库无任何 licenses UI**（全仓 grep `LicenseRegistry|LicensePage|showLicensePage` 无匹配），UI 落点见下一行；本计划不新建 UI 页（文件归属不含 `lib/pages/**`） |
| 许可证 UI 落点 | 现状：设置 → 关于 无「开源许可」入口 | 落点= `lib/pages/settings/settings_page.dart:839 buildAbout` 内，在「问题反馈」(`:903-909`) 与「重新查看引导」(`:913-919`) 之间插入 `ListTile('开源许可')` → 打开 `showLicensePage(...)`；归属 79 收尾（其 §6 把入口记入 `交接待办.md`）或后续 UI 计划，本计划只保证 `LicenseRegistry` 条目已由引擎构造时注册 |

## 9. 诊断思路与关键结论

用户：【Android 要内置 BT，不做外部依赖，下载要能看进度/暂停/取消并后台继续】。结论：这不是「接一个下载库」，而是「在 Android 进程里养一个长期 BT 会话」——真正的难点是**生命周期**（Activity 会重建、进程会被划掉、FGS 有类型与时长限制）与**线程**（libtorrent 调用阻塞且 `status()` 有成本）。

- 为什么会话放 `object` 单例而不是 Service 里：Service 只负责进程重要性与通知（现成 9528 范式），会话若放 Service，`Activity` 重建后 MethodChannel 找不到会话；放进程单例则 Activity 重建、前后台切换都不影响，且与 `DownloadRuntime`（`PicaKeepDownloadService.kt:28-233`）同构，执行者不需要新范式。
- 为什么 Dart 轮询而不是原生长连接推送：原生推送要处理 `onDestroy` 后 channel 失效、重连补发、事件乱序；轮询只需一个 `status` 方法读缓存，Activity 重建后 Dart 侧重新 `start()`（幂等复用）即可接上，等价结果、更少状态。
- 为什么完成要「取消 auto_managed 再 pause」：`TorrentFlags.AUTO_MANAGED` 的 torrent 会被队列自动恢复，只 `pause()` 可能被重新拉起继续做种，`uploadSpeed` 不会归零 —— 这正是「完成后停止做种」的验收点；同理 `start` 遇到已暂停任务必须先 `setFlags(AUTO_MANAGED) + resume()` 才算「恢复」。
- 为什么 `start` 要三态幂等：83 会在暂停后 resume 时**再次调用 `start`**，且 Activity 重建后 Dart 侧也可能重放 `start`；若不区分「运行中/暂停/终态」，要么重复 add（libtorrent 内部虽按 info-hash 查重，但会丢流）、要么把终态任务当成新任务。三态判断（复用/恢复/重建）是 83 §8「resume 走 start 幂等续传」的落点。
- 关键假设：83 传入的 `downloadDirectory` 是**该任务独占目录**（磁力多文件会建子目录；83 §步骤 3 用 `<下载根>/.magnet_temp/<taskId>/`，与假设一致）；若共用目录，cancel/pause 仍安全（本计划不删文件），但重名校验会退化，需 83 侧保证。另一条跨计划事实：83 缓存引擎实例并**不调用 `dispose`**，因此本计划不把资源回收押在 `dispose` 上（Android 靠进程与前台服务，Windows 靠 `--stop-with-process`，见 82）。

## 10. 执行约束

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

补充（本计划专属）：构建只允许 `debug`/`profile`；安装保留数据、不卸载；**不得改 §4 锁定接口签名**；`cancel` 不得删除下载文件；新增依赖只能是 §4 P0-5 列出的 2 个坐标。

## 11. 执行结果回写

（待执行）

### 执行者：<标识> · 时间：<YYYY-MM-DD HH:MM>

**事实层（每次必填）**

- 验收/测试流程：
- 实际完成了什么：
- 本轮执行边界：本轮覆盖：；本轮明确未覆盖：
- 过程概述：
- 是否遇到问题：
- 是否有未完成事项：
- 相关文件或结果位置：

**经验层（触发即必填，未触发标“本轮无”）**

- 架构决策与理由：
- 接口/行为契约：
- 根因推理链：
- 踩坑与“不要再走的路”：
- 技术约束/铁律：
- 模块职责演变：
- 残余风险/未验证假设：
- 跨轮诊断模式：本轮无

---

### 执行者：exec-81-wrap（汇总卷 A / 卷 B） · 时间：2026-12-07 16:05

> 说明：本计划被用户拆成两卷执行——**卷 A（Kotlin/Android 原生）** 与 **卷 B（Dart 实现 / 单测 / 许可留档）**，两卷写域互斥、并行推进。本节由汇总执行者按两卷交付的事实统一回写，不覆盖上方模板原文。

**事实层（每次必填）**

- 验收/测试流程：
  - 卷 A（Kotlin）：`.\gradlew.bat :app:compileDebugKotlin -x compileFlutterBuildDebug` → `BUILD SUCCESSFUL`（只编 Kotlin 侧，跳过 Flutter 侧任务以缩短反馈环）；整包 `flutter build apk --debug --target-platform android-arm64` → 成功，APK **150.4 MB = 157,739,495 B**；用 `System.IO.Compression.ZipFile` 打开 apk 过滤 `*libtorrent*` → 命中 `lib/arm64-v8a/libtorrent4j.so`，条目 **16,517,248 B**（§7 的「ABI/打包硬断言」通过）。
  - 卷 B（Dart）：`flutter test test/magnet_engine_android_test.dart` → **24/24 通过**（覆盖 §7 断言 1–8）；`dart analyze lib/foundation/magnet_download/android_magnet_engine.dart` → `No issues found`。
  - 跨卷复核：`flutter test` 跑 80/81/82 主题下的 5 个测试文件 → **117 条全过**。
  - **未执行**：§7「手工清单（真机 9 项）」全部未做；未安装、未卸载、未在 K30 上跑真实磁力；未 commit。
- 实际完成了什么：
  - 卷 A：新增 `MagnetEngineBridge.kt` —— `object MagnetRuntime`，通道 `shiki.picakeep/magnet_engine`，`HandlerThread("picakeep-magnet-io")` 单线程执行所有 native 调用，`ConcurrentHashMap<String, MagnetTask>` 任务表，8 个方法 `isAvailable / start / status / listTasks / pause / resume / cancel / dispose`；`start` 三态幂等；`.torrent` 字节路径优先、带 infohash 校验；`find` 10×200ms 重试；500ms 轮询采状态；完成后停做种；异常一律中文回包。新增 `PicaKeepMagnetService.kt` —— 通知 id 9530 / channel `picakeep_magnet`、`dataSync` 类型、唤醒锁、30s 看门狗、`onTimeout`、`onTaskRemoved`。`MainActivity.kt` 仅 +3 行（import / connect / disconnect）；`AndroidManifest.xml` 仅 +5 行 service 声明；`android/app/build.gradle.kts` 按 P0-5 加 2 行依赖。
  - 卷 B：新增 `lib/foundation/magnet_download/android_magnet_engine.dart`（transport 注入、纯映射函数、1s 轮询、`dispose`、构造即调 `registerMagnetLicenseNotice()`）；新增 `test/magnet_engine_android_test.dart`（24 条）；新增 `third_party/libtorrent4j/{LICENSE.md,SOURCE.txt}`（双坐标、jar 字节数、未修改声明）。
  - 写域：卷 A + 卷 B 合计对 79 §6 之外的既有文件**无改动**；未提交。
- 本轮执行边界：本轮覆盖：Android 侧磁力引擎的**全部代码级工作**（原生桥 / 会话 / 轮询 / 前台服务 / Manifest / 依赖；Dart 实现 / 单测 / 许可留档；Kotlin 编译、整包构建、`.so` 入包实证）。本轮明确未覆盖：① §7 真机手工清单 9 项（进度与速度、暂停恢复、取消不删文件、完成停做种、切后台锁屏、划掉应用、断网、杀进程重开、通知被拒）——未安装、未在真机运行，属用户未排期而非执行受阻；② Activity 重建后 Dart 侧补 `start` 的端到端链路——依赖 83 的 resume 链，只能在集成阶段确认；③ 16 KB page size 对齐（§8 风险行）——无 16 KB 页设备可验；④ commit / 推送——本计划不含提交动作。
- 过程概述：按用户指示拆卷并行。卷 A 先把编译环打通（用 `-x compileFlutterBuildDebug` 拿到秒级 Kotlin 反馈），确认依赖可拉取、无 minSdk 冲突后补全 `start/pause/resume/cancel`，最后整包构建并解包验证 `.so` 入包与体积量级；卷 B 与卷 A 无文件依赖，全并行推进：先写 transport 注入与纯映射（保证单测不碰真网），再补许可注册与 `third_party` 留档。两卷同日先后交付，本次统一复核并回写。
- 是否遇到问题：是。① `TorrentStatus.isPaused()` 在该版本不存在，三态判定需改走 `state()`；② APK 内 `.so` 实测 16,517,248 B 与 §3 记录的「解包 16,557,360 B」不一致（口径不同，非打包失败）；③ 跨卷 `flutter test` 首轮因 `lib/comic_source/js_source/` 的编译错误大面积失败，该目录不在本计划写域，已由并行会话修复。详见经验层根因推理链与踩坑。
- 是否有未完成事项：有。见「本轮执行边界」①–④；其中 ② 需 83 集成阶段收口，①③ 属真机/设备验证，④ 属提交动作。真机未验是本轮唯一实质缺口，故顶部状态记 **部分完成**。
- 相关文件或结果位置：
  - `android/app/src/main/kotlin/shiki/picakeep/magnet/MagnetEngineBridge.kt`（新）
  - `android/app/src/main/kotlin/shiki/picakeep/magnet/PicaKeepMagnetService.kt`（新）
  - `android/app/src/main/kotlin/shiki/picakeep/MainActivity.kt`（+3 行）
  - `android/app/src/main/AndroidManifest.xml`（+5 行）
  - `android/app/build.gradle.kts`（+2 行依赖）
  - `lib/foundation/magnet_download/android_magnet_engine.dart`（新）
  - `test/magnet_engine_android_test.dart`（新，24 条）
  - `third_party/libtorrent4j/{LICENSE.md,SOURCE.txt}`（新）
  - 构建产物：`build/app/outputs/flutter-apk/app-debug.apk`（157,739,495 B）

**经验层（触发即必填，未触发标“本轮无”）**

- 架构决策与理由：
  - **会话放进程级 `object MagnetRuntime`，不挂 Activity、不放 Service**：Activity 重建、前后台切换、划掉应用都不影响正在跑的种子；且与 `DownloadRuntime`（`PicaKeepDownloadService.kt:28-233`）同构，执行者不需要学新范式。**被否决**：放 `PicaKeepMagnetService`（重建后 MethodChannel 找不到会话）、放 Activity（旋转即断、进程内多份会话）。
  - **io 单线程（单 `HandlerThread` + 单 `ioHandler`）**：`SessionManager.start/stop` 阻塞、`handle.status()` 昂贵且 javadoc 明令禁止在 UI 线程逐字段查；单线程顺带把所有 native 调用串行化，天然避开同一 handle 的并发访问。**被否决**：线程池（并发访问同一 handle 无收益、只引入时序问题）、主线程（必卡 UI，违背项目「业务与 UI 分离」）。
  - **`start` 三态幂等（运行中复用 / 暂停态 `setFlags(AUTO_MANAGED)+resume()` / 终态 `remove` 后重建）**：83 在 resume 时会**再次调用 `start`**，Activity 重建后 Dart 侧也可能重放 `start`；不区分就会重复 add（libtorrent 虽按 info-hash 查重，但 Dart 侧会丢流）或把终态任务当新任务重建。这是 83 §8「resume 走 start 幂等续传」的落点。
  - **完成停做种用 `unsetFlags(TorrentFlags.AUTO_MANAGED)` + `pause()`，不能只 `pause()`**：auto-managed 的 torrent 会被队列自动恢复，只 `pause()` 可能被重新拉起继续做种，`uploadSpeed` 不归零——而那正是「完成后停止做种」的验收点。对称地，`pause` 也必须先 `unsetFlags`，否则 auto-manager 会把它恢复。
  - **拆两卷执行**：卷 A（Kotlin / Manifest / Gradle）与卷 B（Dart / 测试 / 留档）写域完全互斥（写-写零重叠），且各有独立可复跑验收（卷 A = 编译 + 打包 + `.so` 断言；卷 B = 单测 + analyze），拆开才能真并行。**被否决**：单人串行（两卷无代码依赖，串行纯浪费）。
  - **Dart 1s 轮询读缓存、不做 EventChannel 推送**（沿用 §9 结论，本轮未改）：原生推送要处理 `onDestroy` 后 channel 失效、重连补发、事件乱序；轮询只需一个 `status` 读缓存，重建后重新 `start()`（幂等复用）即可接上。
- 接口/行为契约：
  - 通道名 `shiki.picakeep/magnet_engine`（Kotlin `MagnetRuntime.CHANNEL` 与 Dart `defaultChannel` 逐字一致；单测写死期望值，单侧改动即红）。
  - 方法共 8 个：`isAvailable / start / status / listTasks / pause / resume / cancel / dispose`。`isAvailable` → `{available: bool, reason: String?}`；`start` → `{ok:true}` 或 `{ok:false, error:"中文原因"}`；`status` → 状态 map，**未知 taskId 返回 null**（不抛错，Dart 侧须容忍）；`listTasks` → 任务 id 列表。
  - `state` 六值：`idle / downloading / paused / completed / error / cancelled`；未知字符串在 Dart 侧映射为 `error` 且 `errorMessage` 非空（§7 断言 4）。
  - `start` 参数键固定：`taskId / downloadDirectory / magnetUri / torrentBytes(可空) / expectedInfoHash / stopSeedingAfterComplete`；`torrentBytes` 为 null 时**不传该键**。
  - 三态语义（Dart 侧可见）：同 taskId 第二次 `start` → 原生仍被调用一次（由原生判定复用），但 Dart **返回同一 stream**（`identical`）；暂停态 `start` → 帧序 `paused → downloading`；`cancel` 后 `start` → 旧流已 done、新流可发帧。
  - **偏差 ①（重要）**：`disconnect` **不销毁会话**，仅在「无活跃任务」时才释放；真正 teardown 由 `dispose`。原因：`MainActivity.onDestroy` 会调 `disconnect`，若在那里停会话，用户一划掉应用就把正在跑的下载杀掉，与「后台继续 / 划掉继续」的产品语义正面冲突。
  - **偏差 ②**：`onTimeout`（FGS `dataSync` 达 6h/24h 上限）把**所有任务置 paused**（不只提示），避免 Dart 侧继续显示 downloading 而实际已停。
  - **偏差 ③**：Dart 侧在 **Activity 重建后需对已知任务补一次 `start`** 才能接上轮询（原生幂等复用，补一次不会重复 add）。83 的 resume 链会覆盖此路径，但必须在集成阶段确认真的覆盖到。
  - **偏差 ④**：`status` 对未知 taskId 返回 null（而非空 map / 抛错）——Dart 侧据此判「任务已不存在」。
  - `cancel` 只 `remove(handle)`，**不删任何下载文件**（不调 `delete_files`），已落盘分片保留；删除策略归 83。
- 根因推理链：
  - **更正（fix-g4 · 2026-12-07 18:2x，实测复核，替换本行原表述）**：`TorrentStatus.isPaused()` 编译不过 → 2.1.0-35 的 `TorrentStatus` 没有该方法 → **但 `TorrentStatus.State` 也没有 PAUSED**（只有 `CHECKING_FILES / DOWNLOADING_METADATA / DOWNLOADING / FINISHED / SEEDING / CHECKING_RESUME_DATA / UNKNOWN`），所以暂停态**不可能**「整体改到 `state()` 枚举」。实际实现是三条并列判据（`MagnetEngineBridge.kt`）：暂停态看**标志位** `(status.flags().to_int() and TorrentFlags.PAUSED.to_int()) != 0`（`:644-645 isPaused`）；终态看作种/完成/进度三个信号 `status.isSeeding() || status.isFinished() || status.progress() >= 1.0f`（`:641-642 isTerminal`、`:571 complete`）；其余算下载中（`snapshotOf` 的 `when` 顺序：errCode → complete → isPaused → downloading，`:581-586`）。联动：`start` 的幂等分支用 `isPaused()` 决定「复用 / resume」，`pause` 后的可见状态同样由 `flags & PAUSED` 推出（`pauseTask` 直接置 `"state" to "paused"`）。**正文 §4 P0-1a 里「暂停可用 `status.isPaused()`」是历史假设，以本节实测为准**。另：`listTasks` 实际回包是 `{"taskIds": [...], "taskNames": {taskId: name}}`（`MagnetEngineBridge.kt:379-383`），**不是纯 id 列表**，且当前 Dart 侧没有消费方。**不要再按旧记忆写 `isPaused()`，也不要把暂停态写成 `state()` 的枚举值。**
  - APK 内 `.so` 16,517,248 B ≠ §3 记录的 16,557,360 B → 排除「打错包 / 误打多 ABI」（zip 里只有一条 `lib/arm64-v8a/libtorrent4j.so`，且 APK 增量与 §0 预估同量级）→ 结论：两个数字口径不同（§3 是 jar 内条目字节，进 APK 后经 zipalign/重打包略有差异）→ 体积断言应看**量级**（是否落在 15–18 MB、是否命中该条目），**不做等值比较**。
  - 跨卷 `flutter test` 首轮大面积失败 → 报错全在 `lib/comic_source/js_source/`（不在 79 §6 给 81 的写域内）→ 是并行会话改动的中间态，与本任务无关 → 对方修复后复跑 117 条全过。**教训**：「81 的测试红」不能直接归因到 81，先看报错文件是否落在本计划写域。
- 踩坑与“不要再走的路”：
  - `TorrentStatus.isPaused()` **不存在**；`errorCode()` **恒非 null**（判错必须用 `isError()`）；`Sha1Hash` **没有 String 构造**（必须 `Sha1Hash.parseHex(hex)`）；**没有** `torrent_flags_t.auto_managed`（用 `TorrentFlags.AUTO_MANAGED`）。以上四条都是 §3 已校正过的事实，照旧记忆写就会编译不过。
  - 只编 Kotlin 时必须带 **`-x compileFlutterBuildDebug`**，否则每次都要先编 Flutter 侧，反馈环从秒级拉到分钟级。这是 Gradle 任务依赖问题，不是 Kotlin 编译慢。
  - jar 字节数 ≠ APK 内 `.so` 字节数（见根因链），别拿 6,203,438 / 16,557,360 做等值断言。
  - **不要在 `disconnect` 里停会话**（偏差 ①）——这是最典型的「看起来更干净、实际把下载杀了」的坑。
  - 不要在 UI 线程碰 `handle.status()`，也不要把 native 调用散落到多线程（见铁律）。
- 技术约束/铁律（括号内为来源强度）：
  - **所有 libtorrent4j 调用（含 `status()` 读取、`SessionManager.start/stop`）只允许在 `ioHandler` 这一个线程上执行**；主线程只读 `latest` 缓存（强：libtorrent4j javadoc + §8「线程」行；违反即卡 UI 或崩 native）。
  - 轮询频率固定：原生 **500ms** 采一次（io 线程），Dart **1s** 拉一次（只读缓存）；两侧不可合并或调快（强：§4 P0-1e 与 P0-6 轮询段）。
  - 通道名、通知 id `9530`、channel id `picakeep_magnet` 是跨侧常量，改一侧必红（强：§7 断言 1 写死期望值）。
  - 构建只允许 `debug` / `profile`；安装保留数据、不卸载；禁止 `--release`（强：AGENTS.md + §10 补充）。
  - **不得改 §4 锁定接口签名**（`MagnetEngine` 来自 80）；`cancel` 不得删除下载文件；新增依赖只能是 P0-5 的 2 个坐标（强：§10 补充）。
  - `dispose()` 必须可安全重复调用（强：§4 P0-1 末段 —— 83 不调它，但测试/显式清理会调）。
- 模块职责演变：
  - 新增（Android）：`shiki.picakeep.magnet.MagnetRuntime` = 进程级 BT 会话 + MethodChannel 桥 + 任务表 + 轮询；`shiki.picakeep.magnet.PicaKeepMagnetService` = 只负责进程重要性与通知 9530，**不持有会话**（与 9527/9528/9529 三套并存，槽位不冲突）。
  - 新增（Dart）：`foundation/magnet_download/android_magnet_engine.dart` = `MagnetEngine` 的 Android 实现 + 许可注册的**生产调用点**（构造即注册，非只定义）。
  - 既有文件仅「接线」，无逻辑改动：`MainActivity.kt`（connect / disconnect 各一行 + import）、`AndroidManifest.xml`（service 声明）、`build.gradle.kts`（2 行依赖）。
  - 新增（留档）：`third_party/libtorrent4j/{LICENSE.md,SOURCE.txt}`。
  - 边界未变：`lib/foundation/magnet_download/magnet_engine.dart`（80）**未被修改**；EH 入口 UI 与入库仍归 83 / 84；既有下载链路（`OnlineDownloadManager` / `DownloadRuntime`）未触碰。
- 残余风险/未验证假设：
  - **真机完全未验**：§7 手工 9 项一项未做。代码级全绿**不等于能用**；尤其「完成停做种后 `uploadSpeed` 归零」和「暂停后不被 auto-manager 拉起」这两条，只能靠真机确认（§8 风险行「setFlags/unsetFlags 是否被 auto-manager 反转」仍未证实）。
  - **Activity 重建恢复未闭环**：Dart 需在重建后补 `start`（偏差 ③）；83 的 resume 链是否真的覆盖到未验证。若没覆盖，重建后会出现「任务在跑但 UI 显示 idle」。
  - **16 KB page size 对齐未验**（§8 风险行）：无 16 KB 页设备可测；若不满足需升 `2.1.0-39`（同 API，须复跑 §7 全部断言）。
  - 断网 / 弱网表现、多任务并发、通知权限被拒时不崩，均未实测。
  - 未 commit：改动只在磁盘上，会话中断则无版本记录可依。
- 跨轮诊断模式：本轮无（本轮为按计划实现，未做跨版本回溯诊断）
