/// Android 端磁力下载引擎：桥接原生 libtorrent4j 的**进程内 BT 会话**。
///
/// ## 形态
///
/// ```text
/// Dart(AndroidMagnetEngine) ──MethodChannel──> MagnetRuntime（Android 进程级单例）
///        │  start/pause/resume/cancel/status          │
///        └──────── 每 1s 拉取 status 快照 ◀────────────┘
/// ```
///
/// BT 会话、io 线程与前台服务都在原生 `MagnetRuntime` 单例里，不挂在 Activity
/// 上（Activity 重建、前后台切换都不影响正在下载的种子）。Dart 侧只做命令下发
/// 与快照轮询，不新增 EventChannel —— 这与 81 计划 §9 的取舍一致：轮询只需一个
/// `status` 方法读原生缓存，Activity 重建后重新 `start()`（原生幂等复用）即可接上。
///
/// ## 语义要点（79 §4.4 / 81 §4）
///
/// - [start] **总是**先调原生 `start`（由原生判定「运行中复用 / 暂停恢复 /
///   终态重建」），本地只负责把同一 `taskId` 映射到**同一条**快照流；
/// - 终态（completed / cancelled / error）发最后一帧后立即关闭流并移出轮询；
/// - [cancel] 只释放引擎资源，**不删除磁盘文件**（临时目录清理由 83 负责）；
/// - [dispose] 仅测试/显式清理使用，调用后 [start] 抛 [StateError]。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'magnet_engine.dart';

/// 磁力引擎桥接层的统一传输函数：`(method, arguments) -> 原生返回值`。
///
/// 与 `DownloadNoticeTransport`（`lib/tools/download_notification_controller.dart`）
/// 同构：生产走 [MethodChannel]，测试注入 fake 后完全不依赖 Android 宿主与网络。
typedef MagnetEngineTransport = Future<Object?> Function(
  String method,
  Map<String, Object?>? arguments,
);

/// 引擎启动/校验失败，[message] 为可直接展示的中文原因。
class MagnetEngineException implements Exception {
  const MagnetEngineException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 原生状态字符串 → 六态枚举。未知值按 [MagnetEngineState.error] 处理。
///
/// 只在 [magnetSnapshotFromNative] 内使用；单独暴露是为了让映射契约
/// （六态名称与 81 Kotlin 侧逐字一致）能被纯函数单测锁住。
MagnetEngineState magnetStateFromNative(String value) {
  switch (value) {
    case 'idle':
      return MagnetEngineState.idle;
    case 'downloading':
      return MagnetEngineState.downloading;
    case 'paused':
      return MagnetEngineState.paused;
    case 'completed':
      return MagnetEngineState.completed;
    case 'error':
      return MagnetEngineState.error;
    case 'cancelled':
      return MagnetEngineState.cancelled;
    default:
      return MagnetEngineState.error;
  }
}

/// 原生 `status` 返回的合法状态名（与 Kotlin `MagnetRuntime` 逐字一致）。
const Set<String> _knownNativeStates = <String>{
  'idle',
  'downloading',
  'paused',
  'completed',
  'error',
  'cancelled',
};

/// 把原生 `status` map 映射成不可变快照（纯函数，可脱离平台单测）。
///
/// [status] 除原生字段（`state / totalBytes / receivedBytes / uploadedBytes /
/// downloadSpeed / uploadSpeed / connectedPeers / errorMessage`）外，**必须带
/// `taskId`**：原生 `status` 协议只以参数区分任务，返回体不含 taskId，调用方
/// 从任务上下文补进来再调用本函数。map 无效（缺 taskId）时返回 `null`，
/// 调用方应跳过这一拍，而不是伪造一个空快照。
///
/// 未知状态值 → [MagnetEngineState.error]，`errorMessage` 固定为
/// `未知的磁力状态: <原值>`（不复用原生可能为空的 errorMessage）。
MagnetEngineSnapshot? magnetSnapshotFromNative(Map<Object?, Object?> status) {
  final taskId = status['taskId']?.toString();
  if (taskId == null || taskId.isEmpty) {
    return null;
  }
  final rawState = status['state']?.toString() ?? '';
  final state = magnetStateFromNative(rawState);
  String? errorMessage;
  if (state == MagnetEngineState.error) {
    if (!_knownNativeStates.contains(rawState)) {
      errorMessage = '未知的磁力状态: $rawState';
    } else {
      final nativeMessage = status['errorMessage']?.toString();
      errorMessage = nativeMessage == null || nativeMessage.isEmpty
          ? '磁力任务出错'
          : nativeMessage;
    }
  }
  return MagnetEngineSnapshot(
    taskId: taskId,
    state: state,
    totalBytes: _intValue(status['totalBytes']),
    receivedBytes: _intValue(status['receivedBytes']),
    uploadedBytes: _intValue(status['uploadedBytes']),
    downloadSpeed: _intValue(status['downloadSpeed']),
    uploadSpeed: _intValue(status['uploadSpeed']),
    connectedPeers: _intValue(status['connectedPeers']),
    errorMessage: errorMessage,
  );
}

/// 宽松解析原生数值字段：int/double/String 都接受，坏值按 0。
///
/// MethodChannel 的 StandardMessageCodec 在 Android 上给 int，但单测会直接传
/// 注入 map；宽松解析让纯函数对两种来源都稳定，不因类型细节抛错。
int _intValue(Object? value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value.trim()) ?? 0;
  }
  return 0;
}

/// 把任意 `Map<Object?, Object?>`（MethodChannel 的运行时形态）转成
/// `Map<String, Object?>`；不是 Map 时返回 null。
Map<String, Object?>? _asStringKeyedMap(Object? value) {
  if (value is! Map) {
    return null;
  }
  return <String, Object?>{
    for (final entry in value.entries) entry.key.toString(): entry.value,
  };
}

/// 注册 libtorrent4j（MIT）与底层 libtorrent（BSD-3-Clause）的开源许可条目。
///
/// **调用点**：[AndroidMagnetEngine] 构造时调用一次（static 标记防重复）。
/// 当前仓库还没有「设置 → 关于 → 开源许可」入口，条目先进 [LicenseRegistry]，
/// 等 UI 落点接入 `showLicensePage` 后即可展示。完整许可全文同时留档在
/// `third_party/libtorrent4j/LICENSE.md`（随仓库分发）。
void registerMagnetLicenseNotice() {
  if (AndroidMagnetEngine._licenseRegistered) {
    return;
  }
  AndroidMagnetEngine._licenseRegistered = true;
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
      <String>['libtorrent4j'],
      _libtorrent4jLicenseText,
    );
    yield const LicenseEntryWithLineBreaks(
      <String>['libtorrent'],
      _libtorrentLicenseText,
    );
  });
}

/// Android [MagnetEngine] 实现：MethodChannel 桥接 + 1s 状态轮询。
class AndroidMagnetEngine implements MagnetEngine {
  AndroidMagnetEngine({
    MagnetEngineTransport? transport,
    bool Function()? platformProbe,
    this.interval = const Duration(seconds: 1),
  })  : _transport = transport ?? _invoke,
        _platformProbe = platformProbe ?? (() => Platform.isAndroid) {
    registerMagnetLicenseNotice();
  }

  /// 与原生 `MagnetRuntime.CHANNEL` 逐字一致的通道名（任一侧改动都会让
  /// 测试 `defaultChannel` 断言变红）。
  static const String defaultChannel = 'shiki.picakeep/magnet_engine';

  static const MethodChannel _channel = MethodChannel(defaultChannel);

  static Future<Object?> _invoke(
    String method,
    Map<String, Object?>? arguments,
  ) =>
      _channel.invokeMethod<Object?>(method, arguments);

  /// 快照轮询间隔（默认 1s，与 83 的测速计时器同频）；测试可注入短/长间隔。
  final Duration interval;

  final MagnetEngineTransport _transport;
  final bool Function() _platformProbe;

  /// 最近一次 [isAvailable] 失败/不可用的原因（中文）；成功时为 null。
  ///
  /// 供 83 在磁力入口禁用时展示具体原因（接口没有 reason 字段，故走本属性）。
  String? lastUnavailableReason;

  /// 活动任务；终态帧发出后即从本表移除（不再轮询）。
  final Map<String, _AndroidMagnetTask> _tasks = <String, _AndroidMagnetTask>{};

  /// 许可注册幂等标记（[registerMagnetLicenseNotice] 只在首次构造时真正注册）。
  static bool _licenseRegistered = false;

  Timer? _timer;
  bool _disposed = false;
  bool _polling = false;

  @override
  Future<bool> isAvailable() async {
    if (_disposed) {
      lastUnavailableReason = '磁力引擎已释放';
      return false;
    }
    if (!_platformProbe()) {
      // 能力查询不应让 UI 崩：非 Android 直接 false，且不触碰原生通道。
      lastUnavailableReason = '非 Android 平台';
      return false;
    }
    try {
      final result = _asStringKeyedMap(await _transport('isAvailable', null));
      if (result == null) {
        lastUnavailableReason = '磁力引擎返回了无效的可用性结果';
        return false;
      }
      final available = result['available'] == true;
      final reason = result['reason']?.toString();
      lastUnavailableReason = available
          ? null
          : (reason == null || reason.isEmpty ? '磁力引擎不可用' : reason);
      return available;
    } catch (error) {
      lastUnavailableReason = error.toString();
      return false;
    }
  }

  @override
  Future<Stream<MagnetEngineSnapshot>> start(MagnetTaskSpec spec) async {
    if (_disposed) {
      throw StateError('磁力引擎已释放，无法再启动任务');
    }
    final result =
        _asStringKeyedMap(await _transport('start', <String, Object?>{
      'taskId': spec.taskId,
      'downloadDirectory': spec.downloadDirectory,
      'magnetUri': spec.magnetUri,
      'expectedInfoHash': spec.expectedInfoHash,
      'stopSeedingAfterComplete': spec.stopSeedingAfterComplete,
      // 契约：null 时不传该键；非 null 时原样传 Uint8List（StandardMessageCodec
      // 会把它编成 byte[]，Kotlin 侧按 ByteArray 读取）。
      if (spec.torrentBytes != null) 'torrentBytes': spec.torrentBytes,
    }));
    if (result == null || result['ok'] != true) {
      final error = result?['error']?.toString();
      throw MagnetEngineException(
        error == null || error.isEmpty ? '启动磁力任务失败' : error,
      );
    }

    final existing = _tasks[spec.taskId];
    if (existing != null && !existing.closed) {
      _ensureTimer();
      if (!existing.needsNewStream) {
        // 运行中重复 start：返回同一流（幂等契约）。
        return existing.stream;
      }
      // 暂停/中断后恢复：上一次订阅已被取消，而单订阅 Stream 不能再 listen。
      // 换一条新流并重新拉首帧；原生任务本身不重建。
      existing.resetForRelisten();
      await _pollTask(existing);
      return existing.stream;
    }

    final task = _AndroidMagnetTask(spec);
    _tasks[spec.taskId] = task;
    _ensureTimer();
    // 立即拉一次 status 作为首帧（不等第一个 1s tick）。
    await _pollTask(task);
    return task.stream;
  }

  @override
  Future<void> pause(String taskId) async {
    if (_disposed) {
      return;
    }
    // 未知任务由原生 no-op；这里不按本地任务表短路，否则 Activity 重建后
    // Dart 侧任务表为空时无法暂停原生仍在跑的任务。
    await _transport('pause', <String, Object?>{'taskId': taskId});
  }

  @override
  Future<void> resume(String taskId) async {
    if (_disposed) {
      return;
    }
    await _transport('resume', <String, Object?>{'taskId': taskId});
  }

  @override
  Future<void> cancel(String taskId) async {
    final task = _tasks[taskId];
    try {
      if (!_disposed) {
        await _transport('cancel', <String, Object?>{'taskId': taskId});
      }
    } finally {
      // 无论原生取消是否成功，本地流都必须进入终态并关闭，避免调用方悬挂。
      if (task != null && !task.closed) {
        final last = task.last;
        _emitTerminal(
          task,
          MagnetEngineSnapshot(
            taskId: taskId,
            state: MagnetEngineState.cancelled,
            totalBytes: last?.totalBytes ?? 0,
            receivedBytes: last?.receivedBytes ?? 0,
            uploadedBytes: last?.uploadedBytes ?? 0,
            downloadSpeed: 0,
            uploadSpeed: 0,
            connectedPeers: last?.connectedPeers ?? 0,
          ),
        );
      }
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    final tasks = _tasks.values.toList(growable: false);
    _tasks.clear();
    for (final task in tasks) {
      if (task.closed) {
        continue;
      }
      task.closed = true;
      if (!task.controller.isClosed) {
        // 不 await：单订阅 controller 没有监听者时 close 的 Future 不会完成。
        unawaited(task.controller.close());
      }
    }
    try {
      await _transport('dispose', null);
    } catch (_) {
      // 原生会话可能已经随进程结束；dispose 是尽力清理，不把异常抛给调用方。
    }
  }

  /// 立即轮询一次所有活动任务（测试用；生产由 [interval] 定时器驱动）。
  @visibleForTesting
  Future<void> pollNow() async {
    if (_disposed || _polling) {
      return;
    }
    _polling = true;
    try {
      final tasks =
          _tasks.values.where((task) => !task.closed).toList(growable: false);
      for (final task in tasks) {
        await _pollTask(task);
      }
      _stopTimerIfIdle();
    } finally {
      _polling = false;
    }
  }

  Future<void> _pollTask(_AndroidMagnetTask task) async {
    if (task.closed || _disposed) {
      return;
    }
    Map<String, Object?>? status;
    try {
      status = _asStringKeyedMap(
        await _transport(
            'status', <String, Object?>{'taskId': task.spec.taskId}),
      );
      task.consecutiveFailures = 0;
    } catch (error) {
      task.consecutiveFailures += 1;
      // 单次 IPC 抖动不等于任务失败；连续 5 次才转 error（与 Windows 引擎同口径）。
      if (task.consecutiveFailures >= 5) {
        final last = task.last;
        _emitTerminal(
          task,
          MagnetEngineSnapshot(
            taskId: task.spec.taskId,
            state: MagnetEngineState.error,
            totalBytes: last?.totalBytes ?? 0,
            receivedBytes: last?.receivedBytes ?? 0,
            uploadedBytes: last?.uploadedBytes ?? 0,
            downloadSpeed: 0,
            uploadSpeed: 0,
            connectedPeers: last?.connectedPeers ?? 0,
            errorMessage: '无法查询磁力任务状态：$error',
          ),
        );
      }
      return;
    }
    if (status == null) {
      // 原生对未知任务可能回 null（如 Activity 重建后旧任务已不存在）：
      // 跳过本拍，等调用方重新 start 或下一个 tick。
      return;
    }
    final snapshot = magnetSnapshotFromNative(<String, Object?>{
      ...status,
      'taskId': task.spec.taskId,
    });
    if (snapshot == null) {
      return;
    }
    if (snapshot.state == MagnetEngineState.completed ||
        snapshot.state == MagnetEngineState.cancelled ||
        snapshot.state == MagnetEngineState.error) {
      _emitTerminal(task, snapshot);
      return;
    }
    task.last = snapshot;
    if (!task.controller.isClosed) {
      task.controller.add(snapshot);
    }
  }

  /// 发一帧终态快照、关闭流并从轮询表移除。
  ///
  /// 不 await `close()`：单订阅 controller 在无监听者时 done future 永不完成，
  /// await 会把轮询/取消流程卡死（83 取消订阅后仍可能走到这里）。
  void _emitTerminal(_AndroidMagnetTask task, MagnetEngineSnapshot snapshot) {
    if (task.closed) {
      return;
    }
    task.closed = true;
    task.last = snapshot;
    if (!task.controller.isClosed) {
      task.controller.add(snapshot);
      unawaited(task.controller.close());
    }
    _tasks.remove(task.spec.taskId);
    _stopTimerIfIdle();
  }

  void _ensureTimer() {
    if (_disposed) {
      return;
    }
    _timer ??= Timer.periodic(interval, (_) => unawaited(pollNow()));
  }

  void _stopTimerIfIdle() {
    if (_tasks.values.every((task) => task.closed)) {
      _timer?.cancel();
      _timer = null;
    }
  }
}

/// 单个任务的 Dart 侧状态。
class _AndroidMagnetTask {
  _AndroidMagnetTask(this.spec) {
    _attachController();
  }

  final MagnetTaskSpec spec;

  late StreamController<MagnetEngineSnapshot> controller;

  /// 缓存 `controller.stream` 对象：Dart 的 `stream` getter 每次返回新的包装
  /// 对象，[AndroidMagnetEngine.start] 的「同一 taskId 返回同一 Stream」契约
  /// 必须靠缓存对象本身来满足（`identical` 断言）。
  late Stream<MagnetEngineSnapshot> stream;

  /// 单订阅 Stream 被 listen 后一旦取消（暂停/中断），就不能再次 listen。
  /// 记录「曾经有监听者」与「当前是否仍在监听」，恢复时据此换新流。
  bool _everListened = false;
  bool _listening = false;

  bool get needsNewStream => _everListened && !_listening;

  MagnetEngineSnapshot? last;
  bool closed = false;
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

// ---------------------------------------------------------------------------
// 许可文本
// ---------------------------------------------------------------------------

/// libtorrent4j 上游 `LICENSE.md`（tag `v2.1.0-35`，原文含两段 MIT：
/// Alden Torres 与 FrostWire, LLC.）。完整同一文本留档在
/// `third_party/libtorrent4j/LICENSE.md`。
const String _libtorrent4jLicenseText = '''
libtorrent4j 2.1.0-35
MIT License

Copyright (c) 2018-2023 Alden Torres

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

------------------------------------------------------------------------------

The MIT License
===============

Copyright (C) 2016 FrostWire, LLC.

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject
to the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
''';

/// 底层 libtorrent 的 BSD-3-Clause 文本（`RC_2_0` LICENSE 主体；libtorrent4j
/// 的 android-arm64 制品内 `lib/arm64-v8a/libtorrent4j.so` 由该库构建）。
const String _libtorrentLicenseText = '''
libtorrent
BSD-3-Clause License

Copyright (c) 2003-2020, Arvid Norberg
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

    * Redistributions of source code must retain the above copyright
      notice, this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above copyright
      notice, this list of conditions and the following disclaimer in
      the documentation and/or other materials provided with the distribution.
    * Neither the name of the author nor the names of its
      contributors may be used to endorse or promote products derived
      from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE
LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
''';
