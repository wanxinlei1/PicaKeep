# 82 · Windows 磁力下载引擎（aria2 1.37.0 sidecar）

状态: 部分完成

**性质：计划（新增引擎）**。按 `AGENTS.md`「编号 = 主题」：本文件只覆盖 Windows 侧 `MagnetEngine` 实现；同主题后续修复追加章节，较大新增另拆文档。

涵盖: Windows 桌面端**应用内 BT 下载引擎**：把官方 `aria2c.exe` 1.37.0 作为**独立进程 sidecar** 随包分发（首次运行释放到应用数据目录），用 loopback JSON-RPC 驱动，把磁力 / `.torrent` 落到指定目录，产出进度 / 速度 / peer 数快照，支持暂停 / 恢复 / 取消、完成后停止做种、进程与端口生命周期、GPLv2 合规文件与许可条目。含 `lib/foundation/magnet_download/windows_magnet_engine.dart`、`aria2_client.dart`、`third_party/aria2/**`、`pubspec.yaml`(assets)、`test/magnet_engine_windows_test.dart`。
**不含**：Android 引擎（81 号）、工厂与调用方（83 号）、解包入库（83 号）、EH 详情页入口 UI（79/83 号）、Linux/macOS 端、runner C++ 改动。

创建时间: 2026-12-07
最后修改时间: 2026-12-07 15:38（执行者 exec-82 回写）
来源/作者: 写计划 AI（会话：原生引擎组 / plan-native）
关联计划: 79（`79-计划-EH磁力种子下载.md` 总纲，**§6 文件所有权**限定 82 为 `lib/foundation/magnet_download/windows_magnet_engine.dart`、`aria2_client.dart`、`third_party/aria2/**`（4 文件）、`pubspec.yaml` 的 `flutter: assets:` 4 行、`test/magnet_engine_windows_test.dart`）、80（`80-计划-EH种子发现与磁力引擎抽象.md`，接口文件 `lib/foundation/magnet_download/magnet_engine.dart`，签名不得改，本计划不修改它）、83（`83-计划-磁力下载任务与入库.md`：工厂按平台 new `WindowsMagnetEngine()`、每任务 `start(spec)` 用 `.magnet_temp/<taskId>/`、`cancel(taskId)` 不删盘且**退出路径不调 dispose**）、84（`84-计划-磁力下载入口与种子选择.md`：UI 入口与种子选择）

## 0. 结论摘要

1. **指定方案与制品已核实**：Windows 用 aria2 1.37.0 sidecar（GPLv2，独立进程聚合分发，**不链接进本程序**），不走 libtorrent4j（其 Windows 制品存在但用户已拍板 aria2）；`aria2-1.37.0-win-64bit-build1.zip` 2,475,379 B，官方下载 `https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0-win-64bit-build1.zip`，**GitHub API 的 `digest` 为 null ⇒ 官方未发布哈希**，SHA256 必须由执行者下载后自算并写进 `SOURCE.txt`。
2. **RPC 面已核实**（1.37.0 官方指南实请求/实响应）：`aria2.addUri / addTorrent(base64) / tellStatus / pause / unpause / remove / removeDownloadResult / getVersion / shutdown`；`tellStatus` 的 `status` 只有 `active|waiting|paused|error|complete|removed` 六种，**BT 做种阶段仍是 `active`** ⇒ 完成必须用 `completedLength == totalLength` 判定。
3. **孤儿进程有官方解法**：`--stop-with-process=<PID>`（1.37.0 支持；Windows 分支用 `OpenProcess(SYNCHRONIZE)+WaitForSingleObject` 每秒检查，父进程一死 aria2 自杀），源码见 `WatchProcessCommand.cc`。仍保留状态文件清理作为降级路径。
4. **无新 pub 依赖**：`crypto`（`pubspec.yaml:37`）算 SHA256、`path_provider`（`:43`）经 `App.dataPath`（`lib/foundation/app.dart:191`）定位数据目录，均已存在。
5. **合规落点**：`third_party/aria2/` 携带 `COPYING`（GPLv2 全文，官方 tag 内 18,092 B）+ `LICENSE.OpenSSL` + `SOURCE.txt`（版本/URL/SHA256/源码获取方式），并在引擎内注册 `LicenseRegistry` 条目；**当前仓库没有任何 licenses UI**（全仓 grep `LicenseRegistry|LicensePage|showLicensePage` 无匹配），UI 落点见 §8。

## 1. 任务目标

在 Windows 上提供 `MagnetEngine` 的 aria2 sidecar 实现：给定磁力或 `.torrent` 字节，能在指定目录开始 BT 下载并以 1s 粒度产出 `MagnetEngineSnapshot`；支持暂停 / 恢复 / 取消；完成且 `stopSeedingAfterComplete=true` 时停止做种；应用退出时 aria2 进程在数秒内退出，不留孤儿进程与占用端口；重启用同目录同磁力能续传。

## 2. 当前理解的用户意图

用户已拍板 Windows 用**内置 aria2 sidecar**（应用内 BT，用户无感，不需要另装 aria2）；入口与 Android 相同（EH 详情页「下载选项 → 磁力下载」），下载完成后由 Dart 任务层解包入库。用户要的是「开箱能下磁力、能看进度、能暂停取消、关掉应用不留后台僵尸」。

## 3. 事实基线

| 项 | 事实 | 来源 |
| --- | --- | --- |
| runner 与退出 | 标准 Flutter 模板，无任何自定义 MethodChannel（`OnCreate` 只 `RegisterPlugins`）；`SetQuitOnClose(true)`，关窗即进程退出，无 C++ 清理钩子 | `windows/runner/main.cpp:8-43`、`flutter_window.cpp:12-40`、`runner/CMakeLists.txt:9-17` |
| Dart 退出链路 | `quitWindowsApplication()` = `setPreventClose(false)` + `close()`，**不执行应用级清理**（可作 83 的挂载点，不属本计划文件） | `lib/tools/window_exit.dart:31-59` |
| 托盘关窗拦截 | `windowManager.setPreventClose(true)` + `onWindowClose` | `lib/components/window_frame.dart:686,699` |
| 数据目录 | `App.dataPath = getApplicationSupportDirectory()`（Windows = `%APPDATA%\<company>\<product>`） | `lib/foundation/app.dart:191` |
| 资产声明 | `flutter: assets:` 列表末尾到 `assets/js_source/` | `pubspec.yaml:120-133` |
| 已具备的可用依赖与目录约定 | `crypto`（SHA256）、`path_provider`、`path`；第三方二进制/许可放仓库内独立目录随 assets 打包（本计划新建 `third_party/aria2/`） | `pubspec.yaml:37,43,44` |
| aria2 版本 | 1.37.0，发布于 2023-11-15 | aria2.org 文档页（本次联网核实） |
| Windows 制品与哈希 | `aria2-1.37.0-win-64bit-build1.zip`，2,475,379 B；GitHub API `digest=null`（官方未发布 SHA256/签名资产） | GitHub Releases API `release-1.37.0` |
| GPL 文本与源码 | tag `release-1.37.0` 根目录 `COPYING` 18,092 B、`LICENSE.OpenSSL` 6,968 B、`AUTHORS` 1,231 B；源码 tarball `aria2-1.37.0.tar.xz` 1,705,256 B | GitHub contents/release API（`?ref=release-1.37.0`） |
| 许可 | aria2 = GPLv2 或更高；源码树根目录带 `LICENSE.OpenSSL`（GPL 链接例外要求保留 OpenSSL 许可文本，官方二进制如何链接未在本机核实）⇒ 保守做法是随包保留 | aria2.org 文档 + 源码文件头 |
| RPC 认证与作用域 | 第一个参数恒为 `"token:<secret>"`；`--rpc-listen-all` 默认 false（只听 loopback）；`--stop-with-process` 仅启动时生效 | aria2.org RPC 指南 / 选项参考 |
| RPC 方法 | `addUri(uris[], options?, position?)→gid`、`addTorrent(torrent base64, uris[]?, options?)→gid`、`tellStatus(gid, keys[])→object`、`pause/unpause/remove/removeDownloadResult/forceRemove(gid)`、`getVersion()`、`shutdown()` | aria2.org RPC 指南（1.37.0 实响应） |
| status 取值 | `active`（下载**或做种**）、`waiting`、`paused`、`error`、`complete`、`removed` | 同上 |
| 停止做种 | `--seed-time=0` 让下载完成后立即停做种；`--seed-ratio` 默认 1.0（到比率停）。本计划改用 `--seed-ratio=0`（不自动停）+ 引擎按任务主动 `pause`，以便 `stopSeedingAfterComplete=false` 时仍可继续做种 | aria2.org 文档（BT 章节） |
| 孤儿自净 | `--stop-with-process=<PID>`：Windows 用 `OpenProcess`+`WaitForSingleObject` 每秒探测，父进程消失即自杀；该选项仅启动时生效 | `src/WatchProcessCommand.cc`（本次读源码核实 `#ifdef _WIN32` 分支）；aria2.org 选项参考 |
| Windows 启动与报错 | `Process.start(exe, args)` 传参列表（无 shell 转义）；aria2 用 `CommandLineToArgvW` 取宽字符参数（中文/空格路径安全）；错误码 1 未知、6 网络、9 磁盘空间、26 坏 torrent、27 坏磁力、32 校验失败 | `src/main.cc`；aria2.org 退出码表 |

## 4. 执行范围（P0/P1/P2）

### 锁定接口（80 号定义，签名不得改；本计划实现 Windows 侧）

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

### P0 —— 随包二进制与许可（新增 4 个文件 + pubspec 4 行；Windows 侧无 Manifest/权限声明变更，不涉及 Android 权限模型）

1. 新建 `third_party/aria2/`：
   - `aria2c.exe`：从官方 zip 解出（执行者下载 → 解压 → 只取 `aria2c.exe`）。**不得改二进制、不得重打包、不得改名**。
   - `COPYING`：GPLv2 全文（取自 `https://raw.githubusercontent.com/aria2/aria2/release-1.37.0/COPYING`，18,092 B；sha1 为 `d159169d1050894d3ea3b98e1c965c4058208fe1`，可用 `git hash-object` 校验）。
   - `LICENSE.OpenSSL`：同 tag 根目录内容（官方 Windows 构建静态链接 OpenSSL）。
   - `SOURCE.txt`（新建，UTF-8）：`名称: aria2`、`版本: 1.37.0`、`官方制品: aria2-1.37.0-win-64bit-build1.zip (2,475,379 B)`、`下载地址: https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0-win-64bit-build1.zip`、`aria2c.exe SHA256: <执行时本地计算填入>`、`对应源码: aria2-1.37.0.tar.xz (1,705,256 B)`、`源码地址: https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0.tar.xz`、`源码 tag: release-1.37.0`、`许可证: GPL-2.0-or-later`、`书面要约: 依据 GPLv2 §3(b)，自本软件分发之日起三年内，任何第三方均可向本项目仓库 Issues（或 SOURCE.txt 所列联系邮箱）提出书面请求，获得与本二进制严格对应的完整源码；亦可直接从上述源码地址下载，内容与 tag 一致`、`修改说明: 未修改，原样分发`、`打包方式: 独立进程聚合分发，未链接进 PicaKeep`。
2. 改 `pubspec.yaml` 的 `flutter: assets:`（`:122-133` 区段）追加 4 行：
   ```yaml
       - third_party/aria2/aria2c.exe
       - third_party/aria2/COPYING
       - third_party/aria2/LICENSE.OpenSSL
       - third_party/aria2/SOURCE.txt
   ```

### P0 —— RPC 客户端（新增 `lib/foundation/magnet_download/aria2_client.dart`）

3. `class Aria2RpcException implements Exception { final int code; final String message; }`。
4. `typedef Aria2Transport = Future<Map<String, Object?>> Function(String method, List<Object?> params);`（测试注入口）。
5. `class Aria2Client`：`Aria2Client({required int port, required String secret, Aria2Transport? transport})`；方法：
   - `Future<String> addMagnet(String magnetUri, Map<String, String> options)` → `aria2.addUri([uri], options)`；返回 gid。
   - `Future<String> addTorrent(Uint8List bytes, Map<String, String> options)` → `aria2.addTorrent(base64Encode(bytes), [], options)`。
   - `Future<Map<String, Object?>> tellStatus(String gid)`，keys 固定为已核实字段：
     `['gid','status','totalLength','completedLength','uploadLength','downloadSpeed','uploadSpeed','connections','infoHash','errorCode','errorMessage','dir','files']`（`numSeeders/seeder/bittorrent` 未核实是否可安全出现在 keys 中，先不进固定列表，见 §8）。
   - `Future<void> pause/unpause/remove/removeDownloadResult(String gid)`、`Future<void> shutdown()`、`Future<String> getVersion()`。
   - `Aria2HttpTransport`（默认实现）：`HttpClient` POST `http://127.0.0.1:<port>/jsonrpc`，`Content-Type: application/json`，body `{"jsonrpc":"2.0","id":"<自增>","method":<m>,"params":["token:<secret>", ...params]}`；连接/响应超时 5s；`error` 字段非空 → `Aria2RpcException`；非 200/非法 JSON → 中文异常。
6. 纯函数（可单测，不依赖网络）：`int aria2Int(Object? v)`（`int.tryParse(v?.toString() ?? '') ?? 0`）、`String aria2ErrorMessage(int code, String? message)`（1/3/6/9/24/26/27/32 给中文，其余拼原 message）。

### P0 —— 引擎（新增 `lib/foundation/magnet_download/windows_magnet_engine.dart`）

7. `class Aria2Binary { final String exePath; final String version; }`；`class Aria2BinaryProvider`（**全部依赖可注入，单测不碰真实 asset**）：
   - 构造：`Aria2BinaryProvider({Future<ByteData> Function(String key)? assetLoader, String? dataPathOverride, Future<ProcessResult> Function(String exe, List<String> args)? versionRunner})`；生产默认分别为 `rootBundle.load`、`App.dataPath`、`Process.run`。
   - `Future<Aria2Binary> ensure()`：目标 `<dataPath>/magnet/aria2c.exe`；不存在或大小不符时用 `assetLoader('third_party/aria2/aria2c.exe')` 写入（先 `.tmp` 再 rename）；用 `crypto` 算 SHA256 与 `SOURCE.txt` 中解析出的值比对，不一致 → 中文异常「磁力引擎文件校验失败」；`versionRunner(exe, ['--version'])` 5s 超时，输出须含 `aria2 version 1.37.0`，否则「磁力引擎版本不符」。
   - 只有 Windows 才走 asset 释放；非 Windows 直接抛/返回不可用（由 engine 的 platformProbe 先短路）。
8. `class WindowsMagnetEngine implements MagnetEngine`：
   - 构造注入：`Aria2Transport? transport`、`Aria2BinaryProvider? binaryProvider`、`bool Function()? platformProbe`（默认 `Platform.isWindows`）、`Duration pollInterval = 1s`；`String? lastUnavailableReason`；`@visibleForTesting Future<void> pollNow()`；**构造时调用一次 `registerAria2LicenseNotice()`（`static bool _licenseRegistered` 防重复）——许可的生产调用点**。
   - `isAvailable()`：非 Windows → false（reason=「非 Windows 平台」）；binary ensure 失败 → false（reason 原文）；成功 → 缓存 `true` + 版本串。
   - `_ensureProcess()`（幂等，`_starting` 互斥）：
     a. **清理上次残留**：读 `<App.dataPath>/magnet/aria2.state.json`（`{pid,port,secret}`）；`pid` 缺失/非法直接删；若 `getVersion` 可达 → `shutdown()`；否则 `Process.killPid(pid, ProcessSignal.sigterm)`（Windows 下等价 TerminateProcess）；再删状态文件。
     b. **选端口**：`ServerSocket.bind(InternetAddress.loopbackIPv4, 0)` 取端口后 `close()`，最多重试 3 次；**只监听 loopback**。
     c. **密钥**：`Random.secure()` 32 hex。
     d. `Process.start(exe, args, workingDirectory: <magnetDir>, runInShell: false)`；stdout/stderr 都 `listen` 并只保留末 20 行（防管道满阻塞），供错误消息拼装。
     e. 参数（逐项，顺序无关）：
        ```
        --no-conf
        --enable-rpc
        --rpc-listen-all=false
        --rpc-listen-port=<port>
        --rpc-secret=<secret>
        --dir=<App.dataPath>/magnet/downloads
        --seed-ratio=0
        --continue=true
        --auto-file-renaming=false
        --bt-save-metadata=true
        --dht-file-path=<App.dataPath>/magnet/dht.dat
        --summary-interval=0
        --console-log-level=warn
        --log=<App.dataPath>/magnet/aria2.log
        --log-level=notice
        --max-concurrent-downloads=5
        --stop-with-process=<pid>
        ```
        `--no-conf` 防读用户 `%USERPROFILE%\.aria2\aria2.conf` 打乱参数；`--seed-ratio=0` 表示不自动停做种（由引擎判定后主动 pause）；`--auto-file-renaming=false` 保证重加同种子不产生 `.1` 后缀、能续传；`--stop-with-process=<dart pid>` 保证应用一死 aria2 自杀。
     f. 写 `aria2.state.json`；`getVersion` 轮询（200ms×50）就绪，其 `enabledFeatures` 必须含 `BitTorrent`（否则中文异常「该 aria2 构建不支持 BitTorrent」）；**首次失败则去掉 `--stop-with-process` 重试一次**（见 §8 风险降级），仍失败 → 中文异常（附 stderr 末行）。
   - `start(spec)`：`ensureProcess` 后**先查 `_tasks[taskId]` 三态**：① 存在且最近快照为非终态（`downloading`/`idle`）→ 复用现有 controller/流，**不再 add**；② 存在且为 `paused` → 只调 `unpause(gid)` 并复用（**不重复 add**）；③ 不存在 / 终态（completed/error/cancelled）/ gid 已被清理 → 尽力 `removeDownloadResult` 后重新 `addTorrent`/`addMagnet`。新任务 options 固定 `{'dir': spec.downloadDirectory}`（83 传 `<下载根>/.magnet_temp/<taskId>/`）；登记 `_Task(gid, spec, controller)`；立即 `pollNow()` 发首帧；按需起全局 1s `Timer.periodic`；返回 `controller.stream`。
   - 轮询：遍历活动任务 `tellStatus(gid)` → 纯函数 `MagnetEngineSnapshot magnetSnapshotFromAria2({required String taskId, required Map<String,Object?> status, required MagnetTaskSpec spec, bool cancelled=false})`：
     - `totalBytes=aria2Int(totalLength)`、`receivedBytes=aria2Int(completedLength)`、`uploadedBytes=aria2Int(uploadLength)`、`downloadSpeed/uploadSpeed=aria2Int(...)`、`connectedPeers=aria2Int(connections)`；
     - 状态优先级：本地已 cancel → `cancelled`；`status=='removed'` → `cancelled`；`status=='error'` → `error`（`errorMessage` 经 `aria2ErrorMessage`）；`totalBytes>0 && receivedBytes>=totalBytes` → `completed`；`status=='paused'` → `paused`；`active|waiting` → `downloading`；其余 → `error`；
     - `expectedInfoHash` 非空且 `infoHash` 不一致 → `error`（「磁力 infoHash 与预期不符」）。
   - 完成即停做种：首次映射到 `completed` 且 `spec.stopSeedingAfterComplete` → `client.pause(gid)` 一次（之后状态仍报 `completed`，`uploadSpeed` 归零）；`stopSeedingAfterComplete=false` 时不 pause（保持 `--seed-ratio=0` 做种），快照仍为 `completed` 但 `uploadSpeed>0` 可见。
   - `pause/resume/cancel`：分别 `pause/unpause`；cancel = `remove(gid)` + `removeDownloadResult(gid)`，发 `cancelled` 帧并关流，**不删任何下载文件**；`removeDownloadResult` 失败只记日志（记录可能已被清理）。
   - `dispose()`：**仅测试/显式清理用**（83 缓存引擎且退出路径不调用）——停 Timer → 逐活动任务 `pause`（尽力）→ `shutdown()` → `process.exitCode` 最多等 3s，超时 `killPid` → 删 `aria2.state.json` → 关所有 controller → 置空。**生产退出不依赖它**：进程级兜底是 `--stop-with-process=<dart pid>`（Windows `OpenProcess(SYNCHRONIZE)+WaitForSingleObject` 已核源码）。
   - 文件内 `registerAria2LicenseNotice()`：`LicenseRegistry.addLicense` 注册 aria2 GPLv2（短声明「aria2 1.37.0, GPL-2.0-or-later, 独立进程分发，完整文本见 third_party/aria2/COPYING」；构造时调用一次）。

### P1 —— 健壮性

- 状态文件原子写（`.tmp` → rename），损坏时忽略并删除。
- aria2 意外退出（`exitCode` 完成）：把所有活动任务置 `error`（中文「磁力引擎已退出（code=N）」），停 Timer，删状态文件；下次 `start` 自动重启。
- 端口被占/防火墙拦截：`getVersion` 超时 → 换端口重启一次；仍失败给中文提示（含「请允许 PicaKeep 通过 Windows 防火墙」）。
- 磁盘/目录：`errorCode==9` → 「磁盘空间不足」；`16/17` → 「无法写入下载目录」；`start` 前 `Directory(dir).create(recursive:true)` 并校验可写。
- 中文/空格路径：参数走 `Process.start` 列表，不拼命令行字符串；手工清单断言。
- 文件句柄：`remove/removeDownloadResult` 后等 100ms 让 aria2 关闭句柄（83 随后删 `.magnet_temp/<taskId>`）；引擎不代删目录，删除重试归 83。

### P2 —— 可选（本次不做）

- `--save-session` + `--input-file` 持久化队列（当前靠 83 重新 `start()` + `.aria2` 控制文件续传）。
- 限速（`changeGlobalOption` 的 `max-overall-*`）、WebSocket 通知替代轮询。
- 32 位 Windows / ARM64 Windows 制品（当前只随 x64）。

## 5. 不执行的内容

- 不写 `magnet_engine_factory.dart`、不改 83 的调用方与入库逻辑、不做 EH 入口 UI（84）。
- 不修改 80 的 `lib/foundation/magnet_download/magnet_engine.dart`；不改 `UnsupportedMagnetEngine`。
- 不改 `windows/runner/**`（不加 MethodChannel、不加 C++ 清理钩子），也不改桌面退出/窗口既有文件 `lib/tools/window_exit.dart`、`lib/components/window_frame.dart`（退出清理靠 `--stop-with-process`，不靠 Dart 钩子）。
- 不引入新的 pub 依赖；`pubspec.yaml` 只改 `flutter.assets` 段（声明 4 个第三方文件）。
- 不做 Linux/macOS 引擎；不为 aria2 打补丁/自编译。
- 不跑 `--release` 构建；不安装、不卸载。
- 不删除 `third_party/aria2/COPYING` 等合规文件（即使看起来「用不到」）。

## 6. 具体执行步骤

1. 下载官方 zip → 解压 → 只取 `aria2c.exe` 放 `third_party/aria2/`；同时取 `COPYING`、`LICENSE.OpenSSL`；本地算 `aria2c.exe` 的 SHA256 写进 `SOURCE.txt`；记录 zip 实际文件清单（`Expand-Archive` 后 `Get-ChildItem`）。
2. 改 `pubspec.yaml` 加 4 行 assets；`flutter pub get` 确认无报错。
3. 写 `aria2_client.dart`（异常 + transport + RPC 封装 + 纯映射辅助函数）。
4. 写 `windows_magnet_engine.dart`：先 `Aria2BinaryProvider`（释放+SHA256+`--version`），再进程管理（状态文件/端口/密钥/参数/健康检查），最后任务与轮询映射。
5. 写 `test/magnet_engine_windows_test.dart`（§7 断言）。
6. `flutter build windows --debug`，核对打包产物内 assets 与 exe 一致；单独手工跑一次 aria2 RPC（见 §7 手工第 0 项）。
7. 接 83 的入口后真机手工验收（§7 手工清单），记录 `tasklist` / `netstat` / 日志。
8. 回写 §11。

## 7. 验收标准

### 可复跑命令与正向断言

- `flutter analyze --no-pub lib/foundation/magnet_download test/magnet_engine_windows_test.dart` → `No issues found`（触碰文件 0 新增）。
- `flutter test test/magnet_engine_windows_test.dart` → 全绿，至少覆盖：
  1. **随包文件与 GPL 要约自检**：`File('third_party/aria2/aria2c.exe')` 存在、SHA256 等于 `SOURCE.txt` 解析值；`COPYING` 含 `GNU GENERAL PUBLIC LICENSE`/`Version 2`；`SOURCE.txt` 含「书面要约」「三年」、源码 tarball URL 与 tag；**`Aria2BinaryProvider.ensure()` 的释放流程用注入 fake `assetLoader`/`versionRunner` 在临时目录单测，不调用 `rootBundle`、不依赖真实 asset**；
  2. `tellStatus` 映射：`completedLength==totalLength` → `completed`；`status='paused'` → `paused`；`error` + `errorCode=9` → `error` 且 `errorMessage` 含「磁盘空间」；`removed` → `cancelled`；`waiting` → `downloading`；字段数值逐项等于 map 内字符串数；
  3. `start`：注入假 transport，`.torrent` 路径断言调用 `aria2.addTorrent` 且 base64 解码后等于输入字节；磁力路径断言 `aria2.addUri` 且 options 含 `dir`；
  4. 生命周期：`pause` → 只发 `aria2.pause`；`resume` → `aria2.unpause`；`cancel` → 先 `aria2.remove` 再 `aria2.removeDownloadResult`，流发 `cancelled` 后 `done`；`dispose` → 发 `aria2.shutdown`；
  5. `isAvailable`：`platformProbe=()=>false` → false；`platformProbe=()=>true` + `binaryProvider` 抛错 → false 且 `lastUnavailableReason` 非空；两者正常 → true；
  6. 完成停做种：`stopSeedingAfterComplete=true` 的完成帧之后，transport 收到过 `aria2.pause`；`=false` 时没有；
  7. 终态后 `pollNow()` 不再发 `tellStatus`（controller 已关闭）；
  8. **同 taskId 幂等（RPC 调用次数断言，磁力 spec）**：① 运行中连续 `start` 两次 → `addUri` 累计 1 次、`unpause` 0 次，第二次返回同一 stream；② paused 态 `start` → `addUri` 仍 1 次、`unpause` 1 次；③ 终态（completed）后 `start` → `removeDownloadResult` ≥1 次且 `addUri` 累计 2 次（重新 add，绝不出现同 taskId 第二条 add）。
- `flutter build windows --debug` → 成功；随后断言：
  `Get-Item 'build\windows\x64\runner\Debug\data\flutter_assets\third_party\aria2\aria2c.exe'` 存在，且其 SHA256 与 `third_party/aria2/aria2c.exe` 相同；记录 `aria2c.exe` 实际解压字节数（zip 为压缩后 2,475,379 B，exe 字节数以实测为准）与安装目录增量。

### 手工清单

0. **RPC 预检（不接 App）**：`third_party\aria2\aria2c.exe --no-conf --enable-rpc --rpc-listen-port=6801 --rpc-secret=test --dir=<临时目录>` 启动后
   `curl -s http://127.0.0.1:6801/jsonrpc -d '{"jsonrpc":"2.0","id":"1","method":"aria2.getVersion","params":["token:test"]}'` → `enabledFeatures` 含 `BitTorrent`、`version=1.37.0`；`aria2.shutdown` 能退出且端口释放。
1. 真磁力：进度 / 速度 / peer 数在 3s 内出现并推进（`tellStatus` 返回 `infoHash` 且 `connections>0`）；断网 30s 速度归零且不报错，恢复后继续。
2. 暂停 / 恢复 / 取消：暂停后速度 0；恢复后 >0；取消后任务消失、**下载文件与 `.aria2` 控制文件仍在**（本计划不删，清理归 83）。
3. 完成后停止做种：任务 `completed` 后 3s 内 `uploadSpeed==0`（`stopSeedingAfterComplete=true`）。
4. **关应用即收尾**：关窗后 `tasklist /FI "IMAGENAME eq aria2c.exe"` 在 3s 内无结果；`netstat -ano | findstr :<port>` 无监听；`aria2.state.json` 不存在。
5. 强杀应用（任务管理器结束进程）后：aria2 在 1–2s 内自行退出（`--stop-with-process` 生效）；若未退出，则下次启动时状态文件清理必须能收掉（见 §8 降级路径）。
6. 重启续传：重新 `start()` 同磁力同目录 → 进度不回 0（`.aria2` 控制文件 + 已下载分片被复用）。
7. 中文/空格目录：下载目录设为含中文与空格的路径，能正常下载落盘；坏磁力 → 快照 `error` 且中文提示（非英文原文直出）；只读目录 → 「无法写入下载目录」。

## 8. 风险或注意事项

| 风险 | 说明 | 缓解 / 验证方式 |
| --- | --- | --- |
| **GPLv2 合规** | aria2 为 GPLv2+。随包分发二进制 = 分发 GPL 程序：必须提供源码或**书面要约**，且不得让本应用被认为「链接」GPL 代码 | 只作**独立进程聚合分发**（不链接、不 import、不同进程内共存）；`third_party/aria2/` 带 `COPYING`+`LICENSE.OpenSSL`+`SOURCE.txt`（含**三年有效书面要约**、源码 tarball URL/tag、获取方式）；`LicenseRegistry` 注册条目（引擎构造时调用）；手工验收第 0 项能跑通即证明是独立进程 |
| 官方无哈希 | GitHub API `digest=null`，release 无 SHA256 资产 | `SOURCE.txt` 记录执行者本地计算的 SHA256 + 制品字节数；运行时对释放出的 exe 复算比对（§7 断言 1）；升级版本时必须重算并更新 |
| 孤儿进程与退出等待 | 应用被强杀时若无父进程监控，aria2 会继续占端口；`shutdown` 是异步的，需要时间 flush；**83 缓存引擎实例且退出路径不调 `dispose`**（其写域不含 `lib/tools/window_exit.dart`） | 主路径 `--stop-with-process=<dart pid>`（源码已核实 Windows 分支）为**进程级硬兜底**，不依赖 `dispose`；若该选项导致立即退出（`OpenProcess` 拿到空句柄时的失败方向），`_ensureProcess` **去掉该参数重试一次** 并记警告；另加启动时状态文件清理（P1）；`dispose` 里 `exitCode` 最多等 3s，超时 `killPid`（仅测试与显式关闭用）；手工第 4/5 项验证 |
| 端口/密钥 | RPC 端口写死会撞车；密钥缺失等于本机任何人可指挥下载 | 动态空闲端口 + 每次启动随机 32 hex；`--rpc-listen-all=false` 只听 loopback；状态文件只写自身目录；手工用 `netstat` 断言仅 `127.0.0.1` |
| 防火墙 | BT 需监听端口，Windows 防火墙可能弹窗或阻断入站 | 手工第 1 项验证出站可用（BT 主要靠出站+tracker/DHT）；若用户拒绝防火墙，仍能下载但 peer 数偏低，写进回写；不要求用户开端口 |
| `auto-file-renaming` | 默认 true，重加同种子会产生 `name.1` 导致「续传变新下载」 | 参数显式 `--auto-file-renaming=false`；手工第 6 项断言 |
| `.exe` 过资产管线 | Flutter 把 exe 当普通 asset 拷贝，杀软可能拦截首次释放 | 释放到应用数据目录（非临时目录）；校验 SHA256；失败给中文错误；手工第 4 项在装有杀软的机器上验证 |
| 长路径与隐私 | Windows 260 字符限制 + BT 多文件路径可能超长；`aria2.log` 含 URL/infoHash | 超长映射为「下载路径过长」中文提示，不静默失败；日志只写应用数据目录、启动时截断、引擎只记 gid 与状态不记磁力正文 |
| API 不确定点 | `--dht-file-path` 选项名、`tellStatus` 的 `bittorrent` 子字段、`seed-ratio=0` 的「永远做种」语义；`.aria2` 控制文件能否支撑 BT 续传 | `aria2c --help=#bittorrent` 与手工第 0/6 项实测；引擎只依赖 `status/totalLength/completedLength/uploadLength/downloadSpeed/uploadSpeed/connections/infoHash/errorCode`；即使 `--seed-ratio=0` 语义不符，完成判定与主动 `pause` 仍独立生效 |
| 许可证 UI 缺失 | 现状：设置 → 关于 无「开源许可」入口（全仓无 `LicensePage/showLicensePage/LicenseRegistry`） | 本计划注册 `LicenseRegistry` 条目（引擎构造时）；落点= `lib/pages/settings/settings_page.dart:839 buildAbout` 内「问题反馈」(`:903-909`) 与「重新查看引导」(`:913-919`) 之间插 `ListTile('开源许可')` → `showLicensePage`；归属 79 收尾（其 §6 记入 `交接待办.md`）或后续 UI 计划，本计划不新建 UI 页 |

## 9. 诊断思路与关键结论

用户：【Windows 直接内置 BT，用户不用另装 aria2；下载要能看进度、暂停取消，关掉应用别留后台】。结论：Windows 端没有可用的应用内 BT Dart 依赖，官方路线就是「带一个 aria2 二进制 + 用 RPC 当驱动」。真正要解决的不是「调 RPC」，而是**三件不会报错但会毁体验的事**：

1. **进程生命周期**：Flutter 关窗即进程退出，Dart 没有任何保证会跑到清理代码。因此**生产不依赖 `dispose()`**，必须让 aria2 自己监控父进程 —— `--stop-with-process` 是不写 C++ 也能拿到的硬保证（Windows 分支源码已核实）；`dispose()` 只用于测试/显式清理。
2. **完成语义**：aria2 的 `status` 在 BT 做种阶段仍是 `active`，用 `status=='complete'` 判定会永远等不到（因为 `--seed-ratio=0` 让它一直做种）。必须用 `completedLength==totalLength` 判定完成，再主动 `pause` 才是「停止做种」。
3. **可恢复性**：`.aria2` 控制文件与文件名必须稳定，任何「默认自动重命名」都会让续传变成第二份下载 —— 所以显式 `--auto-file-renaming=false`，且取消**不删文件**（删不删由持有任务记录的 83 决定）。

- 为什么不用 Windows MethodChannel/FFI：runner 是纯模板（`flutter_window.cpp:12-40` 只 `RegisterPlugins`），加通道要动 C++ 与工程文件，收益仅是少一次进程；而 GPL 合规要求 aria2 必须独立进程（聚合分发），进程方案同时满足合规与零 runner 改动。
- 关键假设：83 调用 `start()` 时传入的 `expectedInfoHash` 与磁力实际 infoHash 一致（不一致时快照报错而不是静默下载错种子）。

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

补充（本计划专属）：构建只允许 `debug`/`profile`；不得改 §4 锁定接口签名；`cancel` 不得删除下载文件；**不得移除 `third_party/aria2/` 下的 COPYING / LICENSE.OpenSSL / SOURCE.txt**；不得为省体积裁剪 aria2c.exe；不得把 aria2 变成链接库或在本进程内加载。

## 11. 执行结果回写

### 执行者：`exec-82` · 时间：2026-12-07 15:38

> 结论先行：**P0 全部达成、P1 全部达成**（41 条新测全绿、analyze 0 issue、Windows debug 构建成功、产物内 aria2c.exe SHA256 与仓库一致、真实 aria2 独立进程 RPC 预检通过）；**状态只能标 `部分完成`**，因为 §7 手工清单里的真实磁力下载/真机验收（§7 手工 1–7）属用户/集成阶段，本轮未做。

**事实层（每次必填）**

- 验收/测试流程（全部实跑，命令与结果）：
  1. `flutter test test/magnet_engine_windows_test.dart --reporter compact` ⇒ **All tests passed!，41 条**（覆盖计划 §7 的 1~8 全部断言：随包文件/GPL 自检 4 条、`Aria2BinaryProvider` 释放+SHA256+版本 5 条、`tellStatus` 映射 9 条、RPC 解析与纯函数 5 条、`start` 两条路径 3 条、生命周期 6 条、`isAvailable` 3 条、完成停做种/终态停轮询/幂等 6 条）。
  2. `dart analyze lib/foundation/magnet_download` ⇒ `No issues found!`（0 error / 0 warning / 0 info）。基线：本轮开工前同目录只有 `magnet_engine.dart`，同命令亦 `No issues found!` ⇒ 0 新增。
  3. `flutter build windows --debug` ⇒ **成功**（`Building Windows application... 44.7s`，`√ Built build\windows\x64\runner\Debug\picakeep.exe`）。仅 debug，未跑 release。
  4. 构建产物检查：`build\windows\x64\runner\Debug\data\flutter_assets\third_party\aria2\` 含 4 个文件（`aria2c.exe` 5,649,408 B / `COPYING` 18,092 B / `LICENSE.OpenSSL` 6,968 B / `SOURCE.txt` 2,020 B）；产物 `aria2c.exe` SHA256 = `BE2099C214F63A3CB4954B09A0BECD6E2E34660B886D4C898D260FEBFE9D70C2`，与仓库 `third_party/aria2/aria2c.exe` **完全一致**；对产物执行 `--version` ⇒ `aria2 version 1.37.0`。
  5. **真实 RPC 预检（计划 §7 手工第 0 项，本机实跑，不接 App、不联网）**：`third_party\aria2\aria2c.exe --no-conf --enable-rpc --rpc-listen-all=false --rpc-listen-port=6802 --rpc-secret=test --dir=<%TEMP%>` 启动后 POST `aria2.getVersion` ⇒ `version=1.37.0`、`enabledFeatures` 含 **BitTorrent**；POST `aria2.shutdown` ⇒ 进程 5s 内退出（exitCode=0）、6802 端口监听数 0、无残留 `aria2c` 进程。临时目录已删除。
  6. 写域检查：`git status --porcelain -- lib/foundation/magnet_download third_party pubspec.yaml test/magnet_engine_windows_test.dart` ⇒ 仅 `pubspec.yaml`(M)、`lib/foundation/magnet_download/`(??)、`third_party/`(??)、`test/magnet_engine_windows_test.dart`(??)。`git diff -- pubspec.yaml` 中本轮新增仅 `flutter: assets:` 的 **4 行**（`third_party/aria2/*`，无注释行、未动依赖段；该文件另有执行前既有的 `flutter_qjs`/`assets/js_source/` 未提交改动，非本轮产生）。未触碰 `android/`、`windows/`、manager、UI、80 接口文件。
  7. `aria2c.exe --version`（仓库内文件）⇒ `aria2 version 1.37.0`，`Enabled Features` 含 BitTorrent。
- 实际完成了什么：
  1. `third_party/aria2/` 4 文件：官方 `aria2-1.37.0-win-64bit-build1.zip`（**2,475,379 B**，SHA256 `67D015301EEF0B612191212D564C5BB0A14B5B9C4796B76454276A4D28D9B288`）下载解压；`aria2c.exe` 5,649,408 B / SHA256 `BE2099C2…FE9D70C2`；`COPYING` 18,092 B（sha1 `d159169d1050894d3ea3b98e1c965c4058208fe1`，与计划一致）；`LICENSE.OpenSSL` 6,968 B；新写 `SOURCE.txt`（版本/官方 URL/两层 SHA256/字节数/源码 tarball+tag/GPLv2 §3(b) 三年书面要约/未修改/独立进程分发）。
  2. `pubspec.yaml` 的 `flutter: assets:` 追加 4 行。
  3. `lib/foundation/magnet_download/aria2_client.dart`：`Aria2RpcException`、`Aria2Transport`（返回原始 JSON-RPC 响应）、`Aria2Client`（addUri/addTorrent/tellStatus/pause/unpause/remove/removeDownloadResult/shutdown/getVersion/getVersionInfo）、`Aria2HttpTransport`（HttpClient POST loopback、`token:<secret>`、5s 超时、非 200/非法 JSON 中文异常）、纯函数 `aria2Int`/`aria2ErrorMessage`/`aria2StatusKeys`。
  4. `lib/foundation/magnet_download/windows_magnet_engine.dart`：`Aria2Binary`/`Aria2BinaryProvider`（注入式 assetLoader/dataPathOverride/versionRunner；`.tmp`→rename 释放、SHA256 复核、`--version` 校验）、`registerAria2LicenseNotice()`（`LicenseRegistry` 幂等注册）、纯函数 `magnetSnapshotFromAria2`、`WindowsMagnetEngine`（进程/端口/随机密钥/状态文件原子写/残留清理/`getVersion` 就绪轮询含 BitTorrent 校验/失败去 `--stop-with-process` 重试一次/1s 轮询/start 三态幂等/pause·resume·cancel/dispose/意外退出处理）。启动参数与计划 §4 P0-7e 逐项一致。
  5. `test/magnet_engine_windows_test.dart` 41 条（fake transport + fake assetLoader/versionRunner，不联网、不依赖真实 asset、不启动真实进程）。
- 本轮执行边界：本轮覆盖 = **P0 全部 + P1 全部**（状态文件原子写、意外退出置 error、端口重试、磁盘/目录错误中文映射、中文/空格路径走 `Process.start` 参数列表、remove 后 100ms 句柄等待，均已实现）。本轮明确未覆盖 = ① §7 手工 1–7 真实磁力/真机验收（真实 BT 下载、peer 数、暂停恢复、关应用收尾、强杀父进程、重启续传、只读目录/坏磁力、防火墙/杀软），属用户/集成阶段；② §7 P2（session 持久化、限速、32 位/ARM64 制品）计划明确不做；③ 开源许可 UI 入口（`showLicensePage`，§8 表已定归属 79 收尾/集成阶段）。原因见"未完成事项"。
- 大概执行过程：读 82 全文 + 79 §4.2/§4.4/§6 + 80 + AGENTS.md → 状态改`执行中` → 下载官方 zip 并核对字节数/SHA256 → 解压只取 4 文件进 `third_party/aria2/`、本地复算并在 `--version` 确认 1.37.0 → 写 `SOURCE.txt` → pubspec 追加 4 行 + `flutter pub get` → 先写 `aria2_client.dart`（analyze 干净）→ 再写 `windows_magnet_engine.dart`（analyze 干净）→ 写测试并迭代修正（`_status` 命名、`same` 断言改为行为断言）→ 41 条全绿 → `flutter build windows --debug` 成功 → 产物 SHA256/`--version` 核对 → 真实 aria2 进程 RPC 预检 → 写域复核 → 回写。
- 是否遇到问题：**是，2 个，均未阻断**：
  1. **单测编译被外部并行 WIP 阻断**：`lib/comic_source/js_source/runtime_ops.dart:165/181` 引用 `decodeImageBytes`/`encodeImage`（该目录未跟踪、正被别的会话修改、非本计划写域），导致整工程编译失败。根因是本计划最初按 §4 用 `App.dataPath`，`lib/foundation/app.dart` 经 `lib/base.dart:14`（`comic_source_settings.dart`）把整个应用依赖图（含 js_source）拉进单测编译图。处理（经主代理 `lead` 明确授权）：① `windows_magnet_engine.dart` 改用 `package:path_provider` 的 `getApplicationSupportDirectory()`（与 `app.dart:191` 同一来源，语义等价）；② 引擎日志从 `foundation/log.dart` 的 `Log` 改为可注入 `Aria2LogWriter`（默认 `debugPrint`）——因为 `log_file_service.dart:8` 同样 import `app.dart`，只改路径仍会被日志依赖拉回整图。改完 41 条全绿；未修改外部 js_source 任何文件。
  2. Dart 的 `StreamController.stream` getter **不保证返回同一实例**（`_ControllerStream` 每次新建），"第二次 start 返回同一流"不能用 `same()` 断言；改为行为断言（第二个流仍能收到同一 taskId 的首帧 + RPC 调用次数不变）。
- 是否有未完成事项：**有，均为计划既定范围外或属用户/集成**：
  1. §7 手工清单 1–7（真实磁力下载/做种/暂停恢复/关应用收尾/强杀父进程/重启续传/坏磁力与只读目录/防火墙）**未做**：需要真实种子与真机网络环境，且按 79 §0.8"真机手工属用户，执行 AI 最高只能标部分完成"。可复跑的替代证据 = 上述 RPC 预检（真实独立进程 + RPC 握手/退出/端口释放）。
  2. `--stop-with-process=<dart pid>` 的**真实父进程强杀**场景未实测（源码 `WatchProcessCommand.cc` Windows 分支已核实，但本轮未做应用级验证）。
  3. 开源许可 UI 入口（`showLicensePage`）未建：§8 风险表已定归属（79 收尾/集成），本计划不新建 UI 页；`registerAria2LicenseNotice()` 已在引擎构造时调用，条目就绪。
  4. `test/_probe_write.dart` 为执行前既有未跟踪文件（本轮首次 `git status` 已存在），**非本轮创建**，按"只改授权文件"未删除。
- 相关文件或结果位置：`third_party/aria2/{aria2c.exe,COPYING,LICENSE.OpenSSL,SOURCE.txt}`、`pubspec.yaml`（`flutter: assets:` 4 行）、`lib/foundation/magnet_download/aria2_client.dart`、`lib/foundation/magnet_download/windows_magnet_engine.dart`、`test/magnet_engine_windows_test.dart`；构建产物 `build\windows\x64\runner\Debug\`；本回写区。

**经验层（触发即必填，未触发标"本轮无"）**

- 架构决策与理由（含被否决方案）：
  1. **aria2 作独立进程 sidecar，不链接**：GPLv2 要求分发二进制时提供源码/书面要约并避免被认定链接 GPL 代码；`Process.start` + loopback JSON-RPC 同时满足合规与"零 runner 改动"（`windows/` 一律未动）。被否决：FFI/MethodChannel 进程内加载（要改 runner 且违背 GPL 聚合分发前提）。
  2. **完成判定用字节相等而非 `status=='complete'`**：BT 做种阶段 aria2 仍报 `active`，用 `status=='complete'` 会永远等不到；`totalBytes>0 && receivedBytes>=totalBytes` 判 completed，再按 `stopSeedingAfterComplete` 主动 `pause`（不是 `--seed-time=0`、不是 remove）。被否决：`--seed-time=0`（会让 `stopSeedingAfterComplete=false` 无法继续做种）。
  3. **`--seed-ratio=0` + 引擎主动 pause**：保留"是否做种"的决策权在引擎（跟随 `MagnetTaskSpec.stopSeedingAfterComplete`），而不是交给 aria2 自动停。
  4. **`--auto-file-renaming=false` + `--no-conf` + `--continue=true`**：前者保证重加同种子续传而不是产生 `name.1`；`--no-conf` 防用户 `%USERPROFILE%\.aria2\aria2.conf` 打乱参数；后者复用已下分片。
  5. **传输层抽象返回"原始 JSON-RPC 响应"**（`{'result':...}` 或 `{'error':{...}}`）而不是直接返回业务结果：`addUri` 的结果是字符串、`tellStatus` 是对象，只有统一在 `_call` 里解 `result`/`error` 才能既支持任意返回类型又保留官方错误码；单测 fake 也因此能回放任意响应。
  6. **引擎不 import `foundation/log.dart` 与 `app.dart`**：这两个入口都会经 `base.dart` 把 UI/网络/漫画源整图拉进引擎编译图（详见"踩坑"），改为注入 `Aria2LogWriter` + `path_provider` 直取数据目录。**83 集成时应注入 `Log.info`/`Log.warning`**，把引擎日志并回应用日志。
- 接口/行为契约（本次实现锁定，供 83/集成使用）：
  - `Aria2Transport = Future<Map<String,Object?>> Function(String method, List<Object?> params)`：返回原始 JSON-RPC 响应；params 不含 `token:`（由 `Aria2HttpTransport` 加）。破坏后静默失效表现：假的 transport 若只返回 `{result}` 则错误码路径不生效、`Aria2RpcException.code` 恒 -4。
  - `WindowsMagnetEngine` 构造额外可选 `Aria2LogWriter? logWriter`（默认 `debugPrint`）；`lastUnavailableReason` 在 `isAvailable()` 失败时给中文原因。
  - `start(taskId)` 三态幂等：运行中→返回现有 controller 的流、**不 add 不 unpause**；暂停→只 `unpause` 一次；终态→`removeDownloadResult` 后重新 add（测试用 RPC 调用次数锁住：addUri 恒为 1/1/2）。
  - 终态（completed/error/cancelled）即关闭快照流，之后 `pollNow()` 不再 `tellStatus`；`stopSeedingAfterComplete=false` 时"做种中 uploadSpeed>0"只体现在完成那一帧（流随后关闭），后续不再上报。
  - `cancel` = `remove` → `removeDownloadResult` → 100ms 等候 → 发 cancelled 帧并关流，**不删任何下载文件**。
  - `dispose()` 仅测试/显式清理：停轮询→逐任务 pause→`shutdown`→等 exitCode 3s→超时 `killPid`→删状态文件→关流；生产退出依赖 `--stop-with-process`，不依赖它。
  - `Aria2BinaryProvider.ensure()` 目标路径 `<App 数据目录>/magnet/aria2c.exe`；期望 SHA256/字节数从随包 `SOURCE.txt` 解析（**运行时校验的是同一份清单**，清单被改则校验失败）。
- 根因推理链：单测编译失败 → 报错文件不在写域 → 追踪 import 图：`windows_magnet_engine.dart` → `../app.dart` → `../base.dart:14` → `foundation/comic_source_settings.dart` → … → `comic_source/js_source/runtime_ops.dart` → 结论"引擎不该依赖应用入口" → 去掉 `app.dart` 与 `log.dart` 两处依赖后单测恢复全绿，且引擎与 UI 层解耦更彻底。
- 踩坑与"不要再走的路"：
  1. **不要用 `same()` 断言 `StreamController.stream`**：Dart 每次 getter 返回新的 `_ControllerStream` 包装，`identical` 为 false；要验证"同一任务流"应断言 RPC 调用次数 + 第二个流能收到同一 taskId 的快照。
  2. **不要 `await` 单订阅 controller 的 `close()`**（在可能无监听者/已取消订阅时）：其 done future 可能永不完成，会把轮询/取消流程挂死；本实现统一 `unawaited(close())`，需要"流结束"的测试用 `toList()` 配合真实订阅。
  3. **不要把 `foundation/app.dart`/`foundation/log.dart` 引入底层引擎**：会经 `base.dart` 把整图（UI/网络/js_source）拖进引擎编译图，任何无关 WIP 编译错误都会让引擎单测无法编译；底层模块只依赖 `dart:` + 注入点。
  4. **`--stop-with-process=<dart pid>` 只在启动时生效**，重启用新 PID 必须重新传参；不要把 PID 写成固定值或持久化。
  5. PowerShell 里 `$null -eq @()` 为 False（空数组不等于 null），判断"端口是否还在监听"要用 `@(...).Count`（本轮预检脚本踩过）。
- 技术约束/铁律（标来源强度）：
  - 【来源：GPLv2 合规】`third_party/aria2/{COPYING,LICENSE.OpenSSL,SOURCE.txt}` 不得删除；aria2c.exe 不得裁剪/改名/重打包；不得把 aria2 链接进本进程。
  - 【来源：官方无哈希】`SOURCE.txt` 中的 SHA256 是执行者本地计算值；升级 aria2 版本必须重算并同步更新，否则运行时 `ensure()` 会报"磁力引擎文件校验失败"。
  - 【来源：实测】`aria2c.exe` 1.37.0 = 5,649,408 B、官方 zip = 2,475,379 B；`--version` 输出含 `aria2 version 1.37.0` 且 `Enabled Features` 含 BitTorrent；`getVersion` 的 `enabledFeatures` 同样含 BitTorrent（真实进程已验证）。
  - 【来源：82 §4】构建只允许 debug/profile；`cancel` 不得删下载文件；`dispose` 生产不调用。
  - 【来源：本轮踩坑】引擎不得 import `app.dart`/`log.dart`（编译面爆炸），数据目录走 `path_provider`，日志走注入。
- 模块职责演变：

  | 文件 | 原职责 | 本轮后职责 |
  |---|---|---|
  | `lib/foundation/magnet_download/windows_magnet_engine.dart`（新） | 不存在 | Windows `MagnetEngine` 实现：二进制释放/校验、aria2 进程与 RPC 会话生命周期、任务注册与 1s 快照轮询、状态映射、完成后停做种、许可注册 |
  | `lib/foundation/magnet_download/aria2_client.dart`（新） | 不存在 | aria2 JSON-RPC 协议层：传输抽象+HTTP 实现、方法封装、错误码中文翻译、宽松数值解析 |
  | `third_party/aria2/`（新） | 不存在 | 官方 aria2 1.37.0 x64 二进制 + GPL 合规文件（许可全文、OpenSSL 例外、来源与 SHA256 说明） |
  | `pubspec.yaml` | assets 到 `assets/js_source/` | 追加 `third_party/aria2/` 4 个 asset 声明（依赖段未动） |
  | `lib/foundation/magnet_download/magnet_engine.dart` | 80 定义的接口 | **未改**（签名零漂移） |

- 残余风险/未验证假设（前提 P｜不成立的后果｜验证方式）：
  - P｜`--stop-with-process` 在本机 Windows 上能在父进程被强杀后 1–2s 内让 aria2 自杀｜不成立后果：关应用/崩溃后残留 aria2c 占端口、下次启动只能靠状态文件清理兜底｜验证：§7 手工第 5 项（任务管理器强杀 PicaKeep 后看 `tasklist`）。
  - P｜`--dht-file-path` 选项名与 `--seed-ratio=0` 的"不自动停做种"语义如计划假设｜不成立后果：DHT 不落盘/完成后仍在做种（表现为 `stopSeedingAfterComplete=false` 时行为异常）｜验证：§7 手工第 0 项已部分覆盖（选项被接受、进程正常启动）；语义需真实下载验证。
  - P｜`getApplicationSupportDirectory()` 与 `App.dataPath` 在 Windows 上指向同一目录｜不成立后果：二进制释放目录与 83/其他模块读取的数据目录不一致｜验证：两者实现均为 `path_provider` 的 `getApplicationSupportDirectory()`（`app.dart:191`），且引擎内部只用同一个 `resolveExePath()`；集成阶段首次启动查看 `%APPDATA%` 下 `magnet/`。
  - P｜真实 BT swarm 可用、ehtracker 公网 tracker 不限制第三方客户端｜不成立后果：任务长期 `downloading` 且速度 0｜验证：§7 手工第 1 项（未做）。
  - P｜被杀软拦截 exe 首次释放｜不成立后果：`ensure()` 抛"释放磁力引擎文件失败"或"文件校验失败"｜验证：装有杀软的机器首次启动（未做）。
  - P｜长路径（Windows 260 限制）不触发｜不成立后果：解包/写入失败并提示不明｜验证：§7 手工第 7 项（未做）。
  - P｜`--stop-with-process` 首次尝试若"启动即退"能被降级重试覆盖｜不成立后果：两次都失败 → 中文异常含 stderr 末行与防火墙提示｜验证：代码路径已实现，真实环境未复现（本机首次尝试即成功）。
- 跨轮诊断模式（可选）：**"底层模块单测编译不过，先看 import 图而不是怀疑单测"**——本轮报错文件在别的写域，但根因是引擎依赖了应用入口（`app.dart`→`base.dart`）把整个编译图拉进编译；后续任何 foundation 层单测被无关 WIP 阻断时，优先检查该模块是否 import 了 `app.dart`/`log.dart`/`base.dart` 这类入口文件。

### 执行者：fix-g4 · 时间：2026-12-07 18:25（追加·G4 审查 should-fix 偏差登记）

- **偏差**：`start()` 未对 `expectedInfoHash` 做**前置**校验。79 §4.4 要求「infohash 不一致时 `start` 的 Future 报错且不产出任何快照」，实现在 `windows_magnet_engine.dart:421-471 start` 中只做了 `_disposed` 与 `_validateSpec(spec)`（仅形状检查），真正的 hash 比对发生在轮询期的快照映射里（快照 `state=error` + 中文原因）。
- **为什么这次不改**：要「前置」就必须在 `start` 里先要一个 infohash 才能比：`.torrent` 路径可以解析（但需要额外引入 torrent 解析依赖或在 `aria2_client` 里补元数据处理，超出本次修复的写域与「不新增依赖」约束）；magnet 路径在 aria2 完成元数据前**拿不到**真实 infohash（aria2 `addUri` 只返回 gid，`bt-metadata-only` 另开任务也无意义），要前置就得自己解析 magnet 或用 DHT 预取，成本远大于收益。当前实现的实际保障：83 只把 `.torrent`/magnet 交给引擎，且 83 侧对 `.torrent` 的哈希校验口径与 Android 同一份契约；Windows 侧 hash 不一致**必然**在首个轮询周期内以 `error` 快照暴露。
- **风险与残余**：① 不一致时用户会看到「下载已开始 → 秒级后报错」，而不是「点了就报错」；② 若 aria2 在 metadata 阶段无限等待（无 peer），任务会停在 downloading 而不是报错（与「无 peer 不算错」的契约一致，不算缺陷）；③ 未来若要严格前置，落点是给引擎加一个可注入的 torrent parser（`.torrent` 路径可完全前置；magnet 路径只能靠 aria2 metadata，需把契约改成「metadata 前不校验」）。
- **本次不改正文**：82 §4/§10 的锁定契约保持原样，本条仅登记偏差与选择。

