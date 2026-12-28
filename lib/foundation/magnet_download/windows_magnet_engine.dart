/// Windows 桌面端的**应用内 BT 下载引擎**：aria2 1.37.0 独立进程 sidecar。
///
/// ## 形态
///
/// ```text
/// PicaKeep(Dart) ──Process.start──> aria2c.exe（独立进程，127.0.0.1 随机端口）
///        │                                ▲
///        └──── HTTP JSON-RPC ─────────────┘
/// ```
///
/// aria2 是从官方 release 解出的原样二进制（`third_party/aria2/aria2c.exe`），
/// 随 assets 打包、**首次运行时释放**到 `<App.dataPath>/magnet/aria2c.exe`，
/// 释放后按 `SOURCE.txt` 里记录的 SHA256 复核。它不链接进本程序、不在本进程内
/// 加载 —— 这是 GPLv2"聚合分发"合规的前提（详见 `third_party/aria2/SOURCE.txt`）。
///
/// ## 三个不会报错但会毁体验的点（82 计划 §9）
///
/// 1. **进程生命周期**：Flutter 关窗即进程退出，Dart 没有保证会跑到清理代码。
///    因此生产不依赖 [dispose]，而是给 aria2 传 `--stop-with-process=<dart pid>`：
///    官方实现用 `OpenProcess(SYNCHRONIZE) + WaitForSingleObject` 每秒探测父进程，
///    父进程一死就自杀。若该选项让 aria2 启动即退，启动逻辑会**去掉它重试一次**
///    （见 [_startProcess]），并保留启动时状态文件清理作为降级路径。
/// 2. **完成语义**：aria2 的 `status` 在 BT 做种阶段仍是 `active`，用
///    `status == 'complete'` 判定会永远等不到。完成必须用
///    `completedLength == totalLength`，然后按需主动 `pause` 才是"停止做种"。
/// 3. **可恢复性**：`.aria2` 控制文件与文件名必须稳定，所以启动参数显式
///    `--auto-file-renaming=false`；取消**不删除磁盘文件**（清理归 83）。
///
/// ## 状态映射
///
/// 快照由纯函数 [magnetSnapshotFromAria2] 从 aria2 的 `tellStatus` 结果映射，
/// 不依赖网络/进程，可单测。优先级：本地取消 → `removed` → `error` →
/// infoHash 不符 → 完成（字节相等）→ `paused` → `active/waiting` → 其余 error。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'aria2_client.dart';
import 'magnet_engine.dart';

/// 应用数据目录（Windows = `%APPDATA%\<company>\<product>`）。
///
/// 直接用 `path_provider` 而不是 `App.dataPath`：`foundation/app.dart` 会
/// 经 `base.dart` 把整个应用依赖图（UI / 网络 / 漫画源）拉进引擎的编译图，
/// 既放大编译面，也让引擎无法被单独单测。两者取值来源相同
/// （`getApplicationSupportDirectory()`，见 `app.dart:191`），语义等价。
Future<String> _resolveAppDataPath() async {
  final directory = await getApplicationSupportDirectory();
  return directory.path;
}

/// 引擎日志输出回调：`(标题, 正文)`。
///
/// **不直接依赖 `foundation/log.dart`**：它会经 `log_file_service.dart` →
/// `app.dart` → `base.dart` 把整个应用依赖图（UI / 网络 / 漫画源）拉进引擎，
/// 使引擎无法被单独单测。默认走 `debugPrint`；83 集成时可注入
/// `Log.info` / `Log.warning` 把引擎日志并入应用日志文件。
typedef Aria2LogWriter = void Function(String title, String message);

void _defaultAria2LogWriter(String title, String message) {
  debugPrint('[$title] $message');
}

/// 二进制释放/校验失败（中文 message 可直接展示）。
class Aria2BinaryException implements Exception {
  const Aria2BinaryException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 随包 aria2 二进制的描述。
class Aria2Binary {
  const Aria2Binary({required this.exePath, required this.version});

  /// 已释放到应用数据目录的可执行文件路径。
  final String exePath;

  /// `aria2c.exe --version` 输出的版本号（如 `1.37.0`）。
  final String version;
}

/// 把随包 `third_party/aria2/aria2c.exe` 释放到应用数据目录并校验。
///
/// **全部外部依赖可注入**：单测用 fake `assetLoader` / `versionRunner` 在临时
/// 目录里跑，不调用 `rootBundle`、不依赖真实 asset、不真正执行 exe。
class Aria2BinaryProvider {
  Aria2BinaryProvider({
    Future<ByteData> Function(String key)? assetLoader,
    String? dataPathOverride,
    Future<ProcessResult> Function(String executable, List<String> arguments)?
        versionRunner,
  })  : _assetLoader = assetLoader ?? rootBundle.load,
        _dataPathOverride = dataPathOverride,
        _versionRunner = versionRunner ?? Process.run;

  /// assets 里的目录前缀（与 `pubspec.yaml` 的 `flutter: assets:` 声明一致）。
  static const String assetPrefix = 'third_party/aria2/';

  static const String exeAssetKey = '${assetPrefix}aria2c.exe';
  static const String sourceAssetKey = '${assetPrefix}SOURCE.txt';

  static const String expectedVersion = '1.37.0';

  final Future<ByteData> Function(String key) _assetLoader;
  final String? _dataPathOverride;
  final Future<ProcessResult> Function(String, List<String>) _versionRunner;

  /// 目标 exe 路径：`<dataPath>/magnet/aria2c.exe`。
  Future<String> resolveExePath() async {
    final dataPath = _dataPathOverride ?? await _resolveAppDataPath();
    return p.join(dataPath, 'magnet', 'aria2c.exe');
  }

  /// 确保二进制已就绪并返回其描述。
  ///
  /// 步骤：读 `SOURCE.txt` 取期望 SHA256/字节数 → 缺失或大小不符时从 assets
  /// 释放（先写 `.tmp` 再 rename，避免半截文件）→ 复核 SHA256 → `--version`
  /// 校验版本。任何一步失败抛 [Aria2BinaryException]（中文）。
  Future<Aria2Binary> ensure() async {
    final sourceBytes = await _loadAsset(sourceAssetKey);
    final sourceText = utf8.decode(sourceBytes);
    final expectedSha = _field(sourceText, 'aria2c.exe SHA256');
    final expectedSize =
        int.tryParse(_field(sourceText, 'aria2c.exe 字节数') ?? '') ?? 0;
    if (expectedSha == null || expectedSha.isEmpty) {
      throw const Aria2BinaryException('磁力引擎清单缺少 SHA256，无法校验 aria2c.exe');
    }

    final exe = File(await resolveExePath());
    final needsExtract = !await exe.exists() ||
        (expectedSize > 0 && await exe.length() != expectedSize);
    if (needsExtract) {
      await _extract(exe);
    }

    final actualSha = sha256.convert(await exe.readAsBytes()).toString();
    if (actualSha.toUpperCase() != expectedSha.trim().toUpperCase()) {
      throw Aria2BinaryException(
        '磁力引擎文件校验失败：aria2c.exe 的 SHA256 与清单不一致'
        '（期望 $expectedSha，实际 $actualSha）',
      );
    }

    final version = await _probeVersion(exe.path);
    return Aria2Binary(exePath: exe.path, version: version);
  }

  Future<void> _extract(File exe) async {
    final bytes = await _loadAsset(exeAssetKey);
    await exe.parent.create(recursive: true);
    final tmp = File('${exe.path}.tmp');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      if (await exe.exists()) {
        await exe.delete();
      }
      await tmp.rename(exe.path);
    } catch (e) {
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      throw Aria2BinaryException('释放磁力引擎文件失败：$e');
    }
  }

  Future<String> _probeVersion(String path) async {
    final ProcessResult result;
    try {
      result = await _versionRunner(
        path,
        const <String>['--version'],
      ).timeout(const Duration(seconds: 5));
    } on TimeoutException {
      throw const Aria2BinaryException('磁力引擎版本检测超时');
    } catch (e) {
      throw Aria2BinaryException('无法执行磁力引擎文件：$e');
    }
    final output = '${result.stdout}\n${result.stderr}';
    final match = RegExp(r'aria2 version ([0-9]+\.[0-9]+\.[0-9]+)')
        .firstMatch(output);
    if (match == null || !output.contains('aria2 version $expectedVersion')) {
      throw Aria2BinaryException(
        '磁力引擎版本不符：期望 aria2 version $expectedVersion，'
        '实际输出 ${_firstLine(output)}',
      );
    }
    return match.group(1)!;
  }

  Future<Uint8List> _loadAsset(String key) async {
    try {
      final data = await _assetLoader(key);
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (e) {
      throw Aria2BinaryException('读取随包文件失败（$key）：$e');
    }
  }

  /// 从 `SOURCE.txt` 里取 `字段: 值` 的一行。
  static String? _field(String source, String name) {
    for (final line in const LineSplitter().convert(source)) {
      final index = line.indexOf(':');
      if (index <= 0) {
        continue;
      }
      if (line.substring(0, index).trim() == name) {
        return line.substring(index + 1).trim();
      }
    }
    return null;
  }

  static String _firstLine(String text) {
    for (final line in const LineSplitter().convert(text)) {
      if (line.trim().isNotEmpty) {
        return line.trim();
      }
    }
    return '(无输出)';
  }
}

/// 注册 aria2 的开源许可条目（GPLv2 要求随分发提供许可文本）。
///
/// **调用点**：[WindowsMagnetEngine] 构造时调用一次（幂等）。当前仓库还没有
/// "设置 → 关于 → 开源许可" UI，条目先注册进 [LicenseRegistry]，等集成阶段
/// 把 `showLicensePage` 入口接上即可展示。
void registerAria2LicenseNotice() {
  if (Aria2LicenseNotice._registered) {
    return;
  }
  Aria2LicenseNotice._registered = true;
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(<String>['aria2'], _aria2LicenseText);
  });
}

/// 许可注册的幂等标记（公开类只为让 [registerAria2LicenseNotice] 可被测试复位）。
class Aria2LicenseNotice {
  Aria2LicenseNotice._();

  static bool _registered = false;

  /// 仅测试用：允许重新注册（生产不调用）。
  @visibleForTesting
  static void resetForTest() => _registered = false;

  /// 是否已注册。
  static bool get registered => _registered;
}

const String _aria2LicenseText = '''
aria2 1.37.0
GNU General Public License version 2 or later (GPL-2.0-or-later)

aria2 以独立进程方式随本应用分发（sidecar），未链接进 PicaKeep，
也未在本应用进程内加载。完整许可文本见 third_party/aria2/COPYING，
OpenSSL 链接例外见 third_party/aria2/LICENSE.OpenSSL。

对应源码（tag release-1.37.0）：
https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0.tar.xz

依据 GPLv2 §3(b)，自本软件分发之日起三年内，任何第三方均可向本项目仓库
Issues 提出书面请求，获得与本二进制严格对应的完整源码。
''';

/// 从 aria2 `tellStatus` 结果映射出引擎快照（纯函数，可脱离网络单测）。
///
/// 状态优先级（82 计划 §4）：
/// 1. `cancelled`（本地已取消 / aria2 报 `removed`）
/// 2. `error`（aria2 报 `error`，错误码翻译成中文）
/// 3. `error`（`expectedInfoHash` 与 aria2 原生 `infoHash` 不一致）
/// 4. `completed`（`totalBytes > 0 && receivedBytes >= totalBytes`——**不能**用
///    `status == 'complete'`，做种阶段 aria2 仍报 `active`）
/// 5. `paused`
/// 6. `downloading`（`active` / `waiting`）
/// 7. 其余按 `error`（未知状态显式暴露，不静默当成功）
MagnetEngineSnapshot magnetSnapshotFromAria2({
  required String taskId,
  required Map<String, Object?> status,
  required MagnetTaskSpec spec,
  bool cancelled = false,
}) {
  final totalBytes = aria2Int(status['totalLength']);
  final receivedBytes = aria2Int(status['completedLength']);
  final uploadedBytes = aria2Int(status['uploadLength']);
  final downloadSpeed = aria2Int(status['downloadSpeed']);
  final uploadSpeed = aria2Int(status['uploadSpeed']);
  final connectedPeers = aria2Int(status['connections']);
  final rawState = status['status']?.toString() ?? '';
  final errorCode = aria2Int(status['errorCode']);
  final rawError = status['errorMessage']?.toString();
  final infoHash = status['infoHash']?.toString().toLowerCase() ?? '';
  final expectedHash = spec.expectedInfoHash.trim().toLowerCase();

  MagnetEngineState state;
  String? errorMessage;

  if (cancelled || rawState == 'removed') {
    state = MagnetEngineState.cancelled;
  } else if (rawState == 'error') {
    state = MagnetEngineState.error;
    errorMessage = aria2ErrorMessage(errorCode, rawError);
  } else if (expectedHash.isNotEmpty &&
      infoHash.isNotEmpty &&
      infoHash != expectedHash) {
    state = MagnetEngineState.error;
    errorMessage = '磁力 infoHash 与预期不符';
  } else if (totalBytes > 0 && receivedBytes >= totalBytes) {
    state = MagnetEngineState.completed;
  } else if (rawState == 'paused') {
    state = MagnetEngineState.paused;
  } else if (rawState == 'active' || rawState == 'waiting') {
    state = MagnetEngineState.downloading;
  } else {
    state = MagnetEngineState.error;
    errorMessage = '磁力引擎返回了未知状态：$rawState';
  }

  return MagnetEngineSnapshot(
    taskId: taskId,
    state: state,
    totalBytes: totalBytes,
    receivedBytes: receivedBytes,
    uploadedBytes: uploadedBytes,
    downloadSpeed: state == MagnetEngineState.completed ? 0 : downloadSpeed,
    uploadSpeed: uploadSpeed,
    connectedPeers: connectedPeers,
    errorMessage: state == MagnetEngineState.error ? errorMessage : null,
  );
}

/// Windows 平台 [MagnetEngine] 实现：管理 aria2 进程、RPC 会话与任务轮询。
class WindowsMagnetEngine implements MagnetEngine {
  WindowsMagnetEngine({
    Aria2Transport? transport,
    Aria2BinaryProvider? binaryProvider,
    bool Function()? platformProbe,
    Aria2LogWriter? logWriter,
    this.pollInterval = const Duration(seconds: 1),
  })  : _transportOverride = transport,
        _binaryProvider = binaryProvider ?? Aria2BinaryProvider(),
        _platformProbe = platformProbe ?? (() => Platform.isWindows),
        _logWriter = logWriter ?? _defaultAria2LogWriter {
    registerAria2LicenseNotice();
  }

  /// 快照轮询间隔（默认 1s，与 83 的测速计时器同频）。
  final Duration pollInterval;

  final Aria2Transport? _transportOverride;
  final Aria2BinaryProvider _binaryProvider;
  final bool Function() _platformProbe;
  final Aria2LogWriter _logWriter;

  /// 最近一次 [isAvailable] 失败的原因（中文）；成功或未调用时为 null。
  String? lastUnavailableReason;

  final Map<String, _Aria2Task> _tasks = <String, _Aria2Task>{};
  final List<String> _processLogTail = <String>[];

  Aria2Client? _client;
  Aria2Binary? _binary;
  Process? _process;
  Future<Aria2Client>? _starting;
  Timer? _timer;
  bool? _available;
  bool _disposed = false;
  bool _polling = false;

  /// 惰性解析的应用数据目录（只在真实进程路径下需要；单测注入 transport 时为 null）。
  String? _resolvedDataPath;

  String get _magnetDir => p.join(_resolvedDataPath ?? '', 'magnet');

  String get _statePath => p.join(_magnetDir, 'aria2.state.json');

  @override
  Future<bool> isAvailable() async {
    if (_disposed) {
      lastUnavailableReason = '磁力引擎已释放';
      return false;
    }
    if (!_platformProbe()) {
      lastUnavailableReason = '非 Windows 平台';
      return false;
    }
    if (_available == true) {
      return true;
    }
    try {
      _binary = await _binaryProvider.ensure();
      // 生产路径还要做一次真实握手；单测注入 transport 时跳过进程启动。
      if (_transportOverride == null) {
        await _ensureProcess();
      }
      _available = true;
      lastUnavailableReason = null;
      return true;
    } catch (e) {
      lastUnavailableReason = _describe(e);
      _logWarning('不可用：$lastUnavailableReason');
      return false;
    }
  }

  @override
  Future<Stream<MagnetEngineSnapshot>> start(MagnetTaskSpec spec) async {
    if (_disposed) {
      throw StateError('磁力引擎已释放，无法再启动任务');
    }
    _validateSpec(spec);
    final client = await _ensureProcess();

    final existing = _tasks[spec.taskId];
    if (existing != null) {
      if (!existing.closed) {
        final state = existing.last?.state ?? MagnetEngineState.idle;
        if (state == MagnetEngineState.paused) {
          // 同一 taskId 已暂停：恢复而不是重复 add（79 §4.4）。
          await client.unpause(existing.gid);
        }
        _ensureTimer();
        if (!existing.needsNewStream) {
          // 运行中重复 start：返回同一流（幂等契约）。
          return existing.stream;
        }
        // 暂停/中断后恢复：上一次订阅已被取消，单订阅 Stream 不能再 listen。
        // 换一条新流并重新拉首帧；aria2 任务本身不重建。
        existing.resetForRelisten();
        await pollNow();
        return existing.stream;
      }
      // 终态任务：清掉 aria2 侧结果记录后重新添加，旧流由 _emitTerminal 关闭。
      await _removeDownloadResultBestEffort(client, existing.gid);
      _tasks.remove(spec.taskId);
    }

    final directory = Directory(spec.downloadDirectory);
    try {
      await directory.create(recursive: true);
    } catch (e) {
      throw Aria2BinaryException('无法写入下载目录：${spec.downloadDirectory}（$e）');
    }

    final options = <String, String>{'dir': spec.downloadDirectory};
    final String gid;
    final torrentBytes = spec.torrentBytes;
    if (torrentBytes != null) {
      // torrentBytes 优先于 magnetUri（自带完整 tracker 列表）。
      gid = await client.addTorrent(torrentBytes, options);
    } else {
      gid = await client.addMagnet(spec.magnetUri, options);
    }

    final task = _Aria2Task(
      spec: spec,
      gid: gid,
    );
    _tasks[spec.taskId] = task;
    _ensureTimer();
    await pollNow();
    return task.stream;
  }

  @override
  Future<void> pause(String taskId) async {
    final task = _tasks[taskId];
    if (task == null || task.closed) {
      return;
    }
    final client = _client;
    if (client == null) {
      return;
    }
    await client.pause(task.gid);
    final last = task.last;
    if (last != null && !task.controller.isClosed) {
      final paused = MagnetEngineSnapshot(
        taskId: last.taskId,
        state: MagnetEngineState.paused,
        totalBytes: last.totalBytes,
        receivedBytes: last.receivedBytes,
        uploadedBytes: last.uploadedBytes,
        downloadSpeed: 0,
        uploadSpeed: 0,
        connectedPeers: last.connectedPeers,
      );
      task.last = paused;
      task.controller.add(paused);
    }
  }

  @override
  Future<void> resume(String taskId) async {
    final task = _tasks[taskId];
    if (task == null || task.closed) {
      return;
    }
    final client = _client;
    if (client == null) {
      return;
    }
    await client.unpause(task.gid);
  }

  @override
  Future<void> cancel(String taskId) async {
    final task = _tasks[taskId];
    if (task == null) {
      return;
    }
    final client = _client;
    if (client != null) {
      try {
        await client.remove(task.gid);
      } catch (e) {
        _logInfo('取消任务 ${task.spec.taskId} 时 remove 失败：$e');
      }
      try {
        await client.removeDownloadResult(task.gid);
      } catch (e) {
        // 结果记录可能已被 aria2 清理，属正常。
        _logInfo('清理任务 ${task.spec.taskId} 的结果记录失败：$e');
      }
      // 给 aria2 100ms 关闭文件句柄（83 随后会删 .magnet_temp/<taskId>）。
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await _emitTerminal(task, MagnetEngineState.cancelled, null);
    _tasks.remove(taskId);
    _stopTimerIfIdle();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _stopTimer();
    final tasks = _tasks.values.toList();
    _tasks.clear();
    final client = _client;
    for (final task in tasks) {
      if (task.closed) {
        continue;
      }
      try {
        await client?.pause(task.gid);
      } catch (_) {}
    }
    try {
      await client?.shutdown();
    } catch (_) {}
    final process = _process;
    if (process != null) {
      try {
        await process.exitCode.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        try {
          Process.killPid(process.pid, ProcessSignal.sigterm);
        } catch (_) {}
      }
    }
    for (final task in tasks) {
      if (!task.controller.isClosed) {
        unawaited(task.controller.close());
      }
    }
    client?.close();
    _client = null;
    _process = null;
    await _deleteStateFile();
  }

  /// 立即轮询一次所有活动任务（测试用；生产由 1s 定时器驱动）。
  @visibleForTesting
  Future<void> pollNow() async {
    if (_disposed || _polling) {
      return;
    }
    _polling = true;
    try {
      final active = _tasks.values.where((task) => !task.closed).toList();
      for (final task in active) {
        await _pollTask(task);
      }
      _stopTimerIfIdle();
    } finally {
      _polling = false;
    }
  }

  // ---------------------------------------------------------------------------
  // 任务轮询与状态映射
  // ---------------------------------------------------------------------------

  Future<void> _pollTask(_Aria2Task task) async {
    if (task.closed || _disposed) {
      return;
    }
    final client = _client;
    if (client == null) {
      return;
    }

    final Map<String, Object?> status;
    try {
      status = await client.tellStatus(task.gid);
      task.consecutiveFailures = 0;
    } catch (e) {
      task.consecutiveFailures += 1;
      _logWarning(
        '查询任务 ${task.spec.taskId} 状态失败'
        '（第 ${task.consecutiveFailures} 次）：$e',
      );
      if (task.consecutiveFailures >= 5) {
        await _emitTerminal(
          task,
          MagnetEngineState.error,
          '无法查询磁力任务状态',
        );
      }
      return;
    }

    final snapshot = magnetSnapshotFromAria2(
      taskId: task.spec.taskId,
      status: status,
      spec: task.spec,
    );

    if (snapshot.state == MagnetEngineState.completed) {
      if (task.spec.stopSeedingAfterComplete && !task.seedPauseSent) {
        task.seedPauseSent = true;
        try {
          // 完成即停做种：主动 pause 一次（不是 remove），文件与控制文件都保留。
          await client.pause(task.gid);
        } catch (e) {
          _logWarning('停止做种失败（任务 ${task.spec.taskId}）：$e');
        }
      }
      await _emitTerminal(
        task,
        MagnetEngineState.completed,
        null,
        snapshot: snapshot,
      );
      return;
    }

    if (snapshot.state == MagnetEngineState.error ||
        snapshot.state == MagnetEngineState.cancelled) {
      await _emitTerminal(
        task,
        snapshot.state,
        snapshot.errorMessage,
        snapshot: snapshot,
      );
      return;
    }

    task.last = snapshot;
    if (!task.controller.isClosed) {
      task.controller.add(snapshot);
    }
  }

  Future<void> _emitTerminal(
    _Aria2Task task,
    MagnetEngineState state,
    String? errorMessage, {
    MagnetEngineSnapshot? snapshot,
  }) async {
    if (task.closed) {
      return;
    }
    task.closed = true;
    final last = task.last;
    final finalSnapshot = snapshot ??
        MagnetEngineSnapshot(
          taskId: task.spec.taskId,
          state: state,
          totalBytes: last?.totalBytes ?? 0,
          receivedBytes: last?.receivedBytes ?? 0,
          uploadedBytes: last?.uploadedBytes ?? 0,
          downloadSpeed: 0,
          uploadSpeed: 0,
          connectedPeers: last?.connectedPeers ?? 0,
          errorMessage: errorMessage ?? last?.errorMessage,
        );
    task.last = finalSnapshot;
    if (!task.controller.isClosed) {
      task.controller.add(finalSnapshot);
      // 不 await close：没有监听者时单订阅 controller 的 done future 不会完成，
      // await 会把轮询/取消流程卡死（83 取消订阅后仍可能走到这里）。
      unawaited(task.controller.close());
    }
  }

  Future<void> _failAllTasks(String message) async {
    for (final task in _tasks.values.toList()) {
      if (task.closed) {
        continue;
      }
      await _emitTerminal(task, MagnetEngineState.error, message);
    }
    _stopTimer();
  }

  Future<void> _removeDownloadResultBestEffort(
    Aria2Client client,
    String gid,
  ) async {
    try {
      await client.removeDownloadResult(gid);
    } catch (e) {
      _logInfo('清理已完成任务的结果记录失败：$e');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  // ---------------------------------------------------------------------------
  // 进程与 RPC 会话生命周期
  // ---------------------------------------------------------------------------

  Future<Aria2Client> _ensureProcess() {
    final existing = _client;
    if (existing != null) {
      return Future<Aria2Client>.value(existing);
    }
    final injected = _transportOverride;
    if (injected != null) {
      // 单测：完全不启动真实进程，也不碰 assets。
      final client = Aria2Client(port: 0, secret: 'injected', transport: injected);
      _client = client;
      return Future<Aria2Client>.value(client);
    }
    final pending = _starting;
    if (pending != null) {
      return pending;
    }
    final future = _startProcess();
    _starting = future;
    return future.whenComplete(() {
      if (identical(_starting, future)) {
        _starting = null;
      }
    });
  }

  Future<Aria2Client> _startProcess() async {
    _resolvedDataPath ??= await _resolveAppDataPath();
    _binary ??= await _binaryProvider.ensure();
    await Directory(_magnetDir).create(recursive: true);
    await Directory(p.join(_magnetDir, 'downloads')).create(recursive: true);
    await _truncateLogFile();
    await _cleanupStaleState();

    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      // 第一次带 --stop-with-process（父进程死了 aria2 自杀）；
      // 若该选项在当前环境不可用导致启动即退，去掉它重试一次（82 §8 降级）。
      final useStopWithProcess = attempt == 0;
      final port = await _pickPort();
      final secret = _randomSecret();
      _processLogTail.clear();

      final Process process;
      try {
        process = await Process.start(
          _binary!.exePath,
          _buildArguments(
            port: port,
            secret: secret,
            useStopWithProcess: useStopWithProcess,
          ),
          workingDirectory: _magnetDir,
          runInShell: false,
        );
      } catch (e) {
        lastError = e;
        continue;
      }
      _process = process;
      _captureProcessOutput(process);
      unawaited(process.exitCode.then((code) => _handleProcessExit(process, code)));

      final client = Aria2Client(port: port, secret: secret);
      final ready = await _waitReady(client);
      if (ready) {
        _client = client;
        await _writeStateFile(pid: process.pid, port: port, secret: secret);
        _logInfo('aria2 已就绪（127.0.0.1:$port）');
        return client;
      }

      client.close();
      lastError = const Aria2RpcException(-5, 'aria2 RPC 握手失败');
      await _terminateProcess(process);
      if (identical(_process, process)) {
        _process = null;
      }
      if (useStopWithProcess) {
        _logWarning(
          '带 --stop-with-process 启动失败，去掉该参数重试（${_lastLogLine()}）',
        );
      }
    }

    throw Aria2RpcException(
      -5,
      '无法启动 aria2 服务（127.0.0.1）：${lastError ?? '未知原因'}'
      '${_lastLogLine().isEmpty ? '' : '\n${_lastLogLine()}'}'
      '\n请允许 PicaKeep 通过 Windows 防火墙，或检查杀毒软件是否拦截 aria2c.exe',
    );
  }

  List<String> _buildArguments({
    required int port,
    required String secret,
    required bool useStopWithProcess,
  }) {
    return <String>[
      '--no-conf',
      '--enable-rpc',
      '--rpc-listen-all=false',
      '--rpc-listen-port=$port',
      '--rpc-secret=$secret',
      '--dir=${p.join(_magnetDir, 'downloads')}',
      // 不自动停做种：完成判定由引擎按字节相等做，再按需要主动 pause。
      '--seed-ratio=0',
      '--continue=true',
      // 固定文件名，重加同种子才能续传而不是产生 name.1 的第二份下载。
      '--auto-file-renaming=false',
      '--bt-save-metadata=true',
      '--dht-file-path=${p.join(_magnetDir, 'dht.dat')}',
      '--summary-interval=0',
      '--console-log-level=warn',
      '--log=${p.join(_magnetDir, 'aria2.log')}',
      '--log-level=notice',
      '--max-concurrent-downloads=5',
      if (useStopWithProcess) '--stop-with-process=$pid',
    ];
  }

  Future<bool> _waitReady(Aria2Client client) async {
    for (var i = 0; i < 50; i++) {
      if (_process == null) {
        return false;
      }
      try {
        final info = await client.getVersionInfo();
        final features = info['enabledFeatures'];
        final list = features is List
            ? features.map((e) => e.toString()).toList()
            : const <String>[];
        if (!list.contains('BitTorrent')) {
          throw const Aria2BinaryException('该 aria2 构建不支持 BitTorrent');
        }
        return true;
      } on Aria2RpcException {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    return false;
  }

  Future<void> _cleanupStaleState() async {
    final file = File(_statePath);
    if (!await file.exists()) {
      return;
    }
    Map<String, Object?>? state;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) {
        state = <String, Object?>{
          for (final entry in decoded.entries) entry.key.toString(): entry.value,
        };
      }
    } catch (_) {
      state = null;
    }
    if (state == null) {
      await _deleteStateFile();
      return;
    }
    final stalePid = aria2Int(state['pid']);
    final stalePort = aria2Int(state['port']);
    final staleSecret = state['secret']?.toString() ?? '';
    if (stalePid <= 0) {
      await _deleteStateFile();
      return;
    }
    if (stalePort > 0 && staleSecret.isNotEmpty) {
      final probe = Aria2Client(port: stalePort, secret: staleSecret);
      try {
        await probe.getVersion().timeout(const Duration(seconds: 3));
        await probe.shutdown();
        _logInfo('已关闭上次残留的 aria2（pid=$stalePid）');
        await Future<void>.delayed(const Duration(seconds: 1));
        probe.close();
        await _deleteStateFile();
        return;
      } catch (_) {
        probe.close();
      }
    }
    try {
      Process.killPid(stalePid, ProcessSignal.sigterm);
      _logInfo('已终止上次残留的 aria2 进程（pid=$stalePid）');
    } catch (_) {}
    await _deleteStateFile();
  }

  Future<int> _pickPort() async {
    Object? lastError;
    for (var i = 0; i < 3; i++) {
      try {
        final socket =
            await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = socket.port;
        await socket.close();
        return port;
      } catch (e) {
        lastError = e;
      }
    }
    throw Aria2RpcException(-6, '无法分配本地 RPC 端口：$lastError');
  }

  String _randomSecret() {
    final random = Random.secure();
    return List<int>.generate(16, (_) => random.nextInt(256))
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  void _captureProcessOutput(Process process) {
    void collect(List<int> data) {
      final text = utf8.decode(data, allowMalformed: true);
      for (final line in text.split(RegExp(r'\r?\n'))) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) {
          continue;
        }
        _processLogTail.add(trimmed);
        if (_processLogTail.length > 20) {
          _processLogTail.removeAt(0);
        }
      }
    }

    process.stdout.listen(collect, onError: (_) {});
    process.stderr.listen(collect, onError: (_) {});
  }

  void _handleProcessExit(Process process, int code) {
    if (!identical(_process, process)) {
      return;
    }
    _process = null;
    _client = null;
    _stopTimer();
    unawaited(_deleteStateFile());
    if (_disposed) {
      return;
    }
    _logWarning('aria2 意外退出（code=$code）');
    unawaited(_failAllTasks('磁力引擎已退出（code=$code）'));
  }

  Future<void> _terminateProcess(Process process) async {
    try {
      process.kill(ProcessSignal.sigterm);
    } catch (_) {}
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      try {
        Process.killPid(process.pid, ProcessSignal.sigterm);
      } catch (_) {}
    }
  }

  Future<void> _writeStateFile({
    required int pid,
    required int port,
    required String secret,
  }) async {
    try {
      final target = File(_statePath);
      await target.parent.create(recursive: true);
      final tmp = File('${target.path}.tmp');
      await tmp.writeAsString(
        jsonEncode(<String, Object?>{
          'pid': pid,
          'port': port,
          'secret': secret,
        }),
        flush: true,
      );
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
    } catch (e) {
      _logWarning('写入 aria2 状态文件失败：$e');
    }
  }

  Future<void> _deleteStateFile() async {
    if (_resolvedDataPath == null) {
      return;
    }
    try {
      final file = File(_statePath);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  Future<void> _truncateLogFile() async {
    if (_resolvedDataPath == null) {
      return;
    }
    try {
      final file = File(p.join(_magnetDir, 'aria2.log'));
      if (await file.exists()) {
        await file.writeAsBytes(const <int>[]);
      }
    } catch (_) {}
  }

  String _lastLogLine() =>
      _processLogTail.isEmpty ? '' : _processLogTail.last;

  void _ensureTimer() {
    if (_disposed) {
      return;
    }
    _timer ??= Timer.periodic(pollInterval, (_) {
      unawaited(pollNow());
    });
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _stopTimerIfIdle() {
    if (_tasks.values.every((task) => task.closed)) {
      _stopTimer();
    }
  }

  void _validateSpec(MagnetTaskSpec spec) {
    if (spec.taskId.trim().isEmpty) {
      throw ArgumentError('磁力任务缺少 taskId');
    }
    if (spec.downloadDirectory.trim().isEmpty) {
      throw ArgumentError('磁力任务缺少下载目录');
    }
    if (spec.torrentBytes == null && spec.magnetUri.trim().isEmpty) {
      throw ArgumentError('磁力任务缺少 torrent 字节与磁力链接');
    }
  }

  String _describe(Object error) {
    if (error is Aria2BinaryException) {
      return error.message;
    }
    if (error is Aria2RpcException) {
      return error.message;
    }
    return error.toString();
  }

  void _logInfo(String message) => _logWriter('磁力引擎', message);

  void _logWarning(String message) => _logWriter('磁力引擎（警告）', message);
}

/// 单个任务的引擎侧状态。
class _Aria2Task {
  _Aria2Task({
    required this.spec,
    required this.gid,
  }) {
    _attachController();
  }

  final MagnetTaskSpec spec;
  final String gid;

  late StreamController<MagnetEngineSnapshot> controller;
  late Stream<MagnetEngineSnapshot> stream;

  /// 单订阅 Stream 被 listen 后一旦取消（暂停/中断），就不能再次 listen。
  bool _everListened = false;
  bool _listening = false;

  bool get needsNewStream => _everListened && !_listening;

  MagnetEngineSnapshot? last;
  bool closed = false;
  bool seedPauseSent = false;
  int consecutiveFailures = 0;

  void _attachController() {
    controller = StreamController<MagnetEngineSnapshot>(
      onListen: () {
        _everListened = true;
        _listening = true;
      },
      onCancel: () {
        _listening = false;
      },
    );
    stream = controller.stream;
  }

  void resetForRelisten() {
    if (!controller.isClosed) {
      // 无监听者时单订阅 controller 的 close future 不会完成，故不 await。
      unawaited(controller.close());
    }
    _everListened = false;
    _listening = false;
    _attachController();
  }
}
