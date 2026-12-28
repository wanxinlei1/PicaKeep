/// 迁移后台通知控制器（079 P1-2）。
///
/// ## 为什么不能复用下载那套
///
/// `DownloadRuntime` 是**单槽位 + 固定 id 9528 + 固定通道**，而
/// `OnlineDownloadManager._notify()` 每次队列变化（含空队列 → `state=empty`
/// → native `cancel`）都会写同一个槽位。把迁移塞进去会和下载互相取消/覆盖。
/// 所以这里**照抄模式**（1s 节流 / 30s 心跳 / 串行 IPC / 冷启动守卫），
/// 但通道、id（9529）、服务全部独立。
///
/// ## 三个必须记住的状态机约束
///
/// 1. **冷启动守卫**：`attach()` 时把 `_wasRunning` 初始化成"当前是否在跑"，
///    **不置 true**；首次回调只在 `isRunning == true` 时发布。否则 App 重启后
///    会把上一轮残留的 `stage=='done'` 当成"刚完成"推一条通知。
/// 2. **心跳独立于进度**：`scanning` 可能几分钟没有 report，watchdog 只认
///    心跳。心跳只重发最后一帧，**不重读** `controller.progress`（否则会把旧
///    快照当成新进度，时间戳被误更新）。
/// 3. **终态立即发**（绕过节流），且不再改回运行态。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart'
    show kPixivLegacyMigrationTaskKind;
import 'package:picakeep/foundation/pixiv_library.dart'
    show kPixivBatchMigrationTaskKind;
import 'package:picakeep/foundation/pixiv_library_locations.dart'
    show kPixivRootMoveTaskKind;
import 'package:picakeep/tools/android_foreground_service.dart';

/// 通知要表达的状态（与 Kotlin 侧 `state` 字符串一一对应）。
enum MigrationNoticeState { idle, running, finished, failed }

/// 一次通知的完整投影（纯数据，可单测）。
@immutable
class MigrationNoticeSnapshot {
  const MigrationNoticeSnapshot({
    required this.state,
    required this.title,
    this.percent = 0,
    this.indeterminate = false,
    this.detail = '',
    this.stage = '',
  });

  final MigrationNoticeState state;
  final String title;

  /// 0..100。
  final int percent;

  /// `displayFraction == null`（总量未知）。
  final bool indeterminate;

  final String detail;

  /// 任务阶段（只用于 [transitionKey]，不进通知内容）。
  final String stage;

  /// 阶段切换/终态变化时它会变 —— 变了就绕过节流立即发。
  ///
  /// **刻意不含 `percent`**：百分比每次上报都会变，把它算进 key 等于取消节流
  /// （"1 秒内 3 次 report 只发 1 次"就永远不成立）。
  String get transitionKey =>
      '${state.name}|$title|$stage|$indeterminate';

  Map<String, Object?> toMap() => <String, Object?>{
        'state': state.name,
        'title': title,
        'percent': percent,
        'indeterminate': indeterminate,
        'detail': detail,
      };

  @override
  String toString() =>
      'MigrationNoticeSnapshot(${state.name} $title $percent%'
      '${indeterminate ? ' ?' : ''} $detail)';
}

/// `kind` → 通知标题（与 `migration_task_panel.dart` 的面板文案同源）。
String migrationNoticeTitle(String kind) => switch (kind) {
      kPixivLegacyMigrationTaskKind => '正在归位 Pixiv 旧内容',
      kPixivRootMoveTaskKind => '正在迁移 Pixiv 下载根',
      kPixivBatchMigrationTaskKind => '正在处理 Pixiv 文件操作',
      kDownloadMigrationTaskKind => '正在转移下载目录',
      _ => '正在迁移',
    };

/// 把任务壳的进度映射成一条通知（纯函数，可单测）。
///
/// `detail` 规则：一行、空格分隔、不用换行 —— 通知栏折叠态只有一行。
///
/// [terminalDetail] 是终态的补充说明（MF-3）：
/// - 完成时是 `completionCaveatBrief`（如"旧目录仍保留 download.db（3 行）…"），
///   拼在"迁移完成，点按查看结果"之后；
/// - 没完成时是中止原因（如"空间不足已中止：需要 10.5 MiB，目标只剩 5.0 MiB"），
///   **整句替换**默认的"迁移失败"文案，绝不能再出现"迁移完成"。
MigrationNoticeSnapshot buildMigrationNotice({
  required String kind,
  required MigrationProgress? progress,
  required bool running,
  Object? error,
  String? terminalDetail,
}) {
  final title = migrationNoticeTitle(kind);
  final stage = progress?.stage;
  if (stage == 'done') {
    return MigrationNoticeSnapshot(
      state: MigrationNoticeState.finished,
      title: title,
      percent: 100,
      detail: terminalDetail == null
          ? '迁移完成，点按查看结果'
          : '迁移完成，点按查看结果；$terminalDetail',
      stage: 'done',
    );
  }
  if (stage == 'failed' || (!running && error != null)) {
    return MigrationNoticeSnapshot(
      state: MigrationNoticeState.failed,
      title: title,
      detail: terminalDetail ?? '迁移失败，点按查看详情',
      stage: stage ?? 'failed',
    );
  }
  if (progress == null) {
    return MigrationNoticeSnapshot(
      state: running ? MigrationNoticeState.running : MigrationNoticeState.idle,
      title: title,
      indeterminate: true,
      detail: running ? '正在准备…' : '',
      stage: '',
    );
  }
  final fraction = progress.displayFraction;
  final indeterminate = fraction == null;
  final parts = <String>[];
  final stageLabel = _stageLabel(progress.stage);
  if (stageLabel.isNotEmpty) parts.add(stageLabel);
  if (progress.total > 0) {
    // 单位跟链路声明走：M4（下载目录迁移）的 total 是**文件数**（引擎已统一到
    // 文件口径），写「个文件」；其余链路的 total 是条目/阶段，仍写「项」。
    final unit = progress.unit == MigrationUnit.files ? '个文件' : '项';
    parts.add('${progress.completed}/${progress.total} $unit');
  }
  final speed = progress.bytesPerSecond;
  if (speed != null && speed > 0) {
    parts.add('${_formatBytes(speed.round())}/s');
  }
  final eta = progress.eta;
  if (eta != null) {
    parts.add(_formatEta(eta));
  }
  if (progress.currentEntry.isNotEmpty) {
    parts.add(progress.currentEntry);
  }
  return MigrationNoticeSnapshot(
    state: running ? MigrationNoticeState.running : MigrationNoticeState.idle,
    title: title,
    percent: indeterminate ? 0 : (fraction * 100).round(),
    indeterminate: indeterminate,
    detail: parts.join(' · '),
    stage: progress.stage,
  );
}

/// 阶段名（M1/M2/M3/M4 的 stage 字符串口径不一致，这里只做展示）。
String _stageLabel(String stage) => switch (stage) {
      'start' || 'preparing' => '正在准备',
      'scanning' => '正在统计大小',
      'copy' || 'copying' => '正在复制',
      'moving' || 'batch' || 'transfer' || 'resuming' => '正在处理文件',
      'cleaning' || 'cleaningUp' => '正在清理旧目录',
      'published' => '正在发布',
      _ => '正在迁移',
    };

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = <String>['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  final text = value >= 100 ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
  return '$text ${units[index]}';
}

String _formatEta(Duration eta) {
  if (eta <= Duration.zero) return '即将完成';
  final seconds = eta.inSeconds;
  if (seconds < 60) return '剩余约 $seconds 秒';
  final minutes = seconds ~/ 60;
  final rest = seconds % 60;
  if (minutes < 60) {
    return rest == 0 ? '剩余约 $minutes 分' : '剩余约 $minutes 分 $rest 秒';
  }
  final hours = minutes ~/ 60;
  return '剩余约 $hours 小时 ${minutes % 60} 分';
}

typedef MigrationNoticeTransport = Future<Object?> Function(
    String method, Map<String, Object?>? arguments);

/// 迁移通知的唯一入口：串行 IPC、1s 节流、30s 心跳、终态直发。
class MigrationNotificationController {
  MigrationNotificationController({
    MigrationNoticeTransport? transport,
    bool? enabled,
    this.progressInterval = const Duration(seconds: 1),
    this.heartbeat = const Duration(seconds: 30),
  })  : _enabled = enabled ?? Platform.isAndroid,
        _transport = transport ?? _invoke;

  static final instance = MigrationNotificationController();

  static const channel =
      MethodChannel('shiki.picakeep/migration_notification');

  static Future<Object?> _invoke(
          String method, Map<String, Object?>? arguments) =>
      channel.invokeMethod<Object?>(method, arguments);

  final MigrationNoticeTransport _transport;
  final bool _enabled;
  final Duration progressInterval;
  final Duration heartbeat;

  /// 权限提示文案；`null` = 不显示。**同步 getter**，对话框直接读，不 await。
  String? _notice;
  String? get notice => _notice;

  bool _noticeDecided = false;
  Future<bool>? _noticeInFlight;

  final ValueNotifier<int> routeVersion = ValueNotifier<int>(0);
  String? _pendingRoute;
  bool get hasPendingRoute => _pendingRoute != null;

  bool _attached = false;
  bool _wasRunning = false;
  Timer? _timer;
  Timer? _heartbeatTimer;
  MigrationNoticeSnapshot? _pending;
  MigrationNoticeSnapshot? _lastRequested;
  Future<void> _tail = Future<void>.value();

  @visibleForTesting
  Future<void> get idle => _tail;

  /// 幂等接线：监听任务壳，`_wasRunning` 取当前真实状态（**不置 true**）。
  void attach() {
    if (!_enabled || _attached) return;
    _attached = true;
    final controller = MigrationTaskController.instance;
    _wasRunning = controller.isRunning;
    controller.addListener(_onTaskChanged);
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    MigrationTaskController.instance.removeListener(_onTaskChanged);
    _timer?.cancel();
    _timer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _pending = null;
  }

  void _onTaskChanged() {
    if (!_enabled) return;
    final controller = MigrationTaskController.instance;
    final running = controller.isRunning;
    final wasRunning = _wasRunning;
    _wasRunning = running;
    // 冷启动守卫：没在跑就什么都不发（避免把上一轮 `stage=='done'` 当新完成）。
    if (!running && !wasRunning) return;
    final current = controller.current;
    final kind = current?.kind ??
        (_lastRequested == null ? '' : _lastKind ?? '');
    if (current != null) _lastKind = current.kind;
    final snapshot = buildMigrationNotice(
      kind: kind,
      progress: controller.progress,
      running: running,
      error: controller.error,
      // MF-3：终态的一句话（完成时是保留意见，中止时是真实原因）。
      terminalDetail: controller.terminalDetail,
    );
    _publish(snapshot, immediate: !running);
  }

  String? _lastKind;

  void _publish(MigrationNoticeSnapshot snapshot, {required bool immediate}) {
    if (!_enabled) return;
    final isRunning = snapshot.state == MigrationNoticeState.running;
    if (isRunning) {
      _heartbeatTimer ??= Timer.periodic(heartbeat, (_) {
        // 心跳只重发最后一帧，**不重读** controller.progress。
        final last = _lastRequested;
        if (last == null || last.state != MigrationNoticeState.running) return;
        _pending = last;
        _flush();
      });
    } else {
      _heartbeatTimer?.cancel();
      _heartbeatTimer = null;
    }
    final transition =
        _lastRequested?.transitionKey != snapshot.transitionKey;
    _lastRequested = snapshot;
    _pending = snapshot;
    if (immediate || transition) {
      _timer?.cancel();
      _timer = null;
      _flush();
    } else {
      _timer ??= Timer(progressInterval, () {
        _timer = null;
        _flush();
      });
    }
  }

  void _flush() {
    final snapshot = _pending;
    _pending = null;
    if (snapshot == null) return;
    final method = switch (snapshot.state) {
      MigrationNoticeState.idle => 'cancel',
      MigrationNoticeState.running => 'update',
      MigrationNoticeState.finished || MigrationNoticeState.failed => 'finish',
    };
    _tail = _tail.then((_) async {
      try {
        await _transport(method, snapshot.toMap());
      } catch (error) {
        // 失败降级：只记一条 warning，迁移继续；不重试、不阻塞、不弹 UI。
        debugPrint('迁移通知 IPC 失败（已忽略）：$error');
      }
    });
  }

  /// 申请/读取一次通知权限并缓存 [notice]。
  ///
  /// 单一入口：迁移相关代码里**只有这里**调
  /// `requestNotificationPermission`。`_noticeDecided` 短路，同一次迁移只决定
  /// 一次；3 秒内没结果就放弃显示（宁可没有提示，也不要中途插入一行）。
  Future<bool> ensureNotificationNotice() async {
    if (!_enabled) return true;
    if (_noticeDecided) return _notice == null;
    final inFlight = _noticeInFlight;
    if (inFlight != null) return inFlight;
    final future = _decideNotice();
    _noticeInFlight = future;
    try {
      return await future;
    } finally {
      _noticeInFlight = null;
    }
  }

  Future<bool> _decideNotice() async {
    // 079 复查 must-fix 3：**"未决定"不等于"被关闭"**。
    //
    // 旧实现在超时/异常时把 `enabled` 置 false → 直接写"通知已关闭…"，但用户
    // 可能只是慢了一拍（权限弹窗还开着）。那种误报会在下一次重建时插进一行
    // 假提示，且 `_noticeDecided` 已置真、永远改不回来。
    // 现在三态：明确授权 → null；明确未授权 → 提示；超时/异常/读不到 → null
    // （不提示、也不再重试，符合"宁可没有提示也不要中途插入一行"）。
    bool? decided;
    try {
      final granted = await AndroidForegroundServiceController.instance
          .requestNotificationPermission()
          .timeout(const Duration(seconds: 3));
      decided = granted;
      if (granted) {
        final status = await _transport('status', null);
        if (status is Map && status['notificationsEnabled'] is bool) {
          // 13+ 授权过、后来在系统设置里关掉：`areNotificationsEnabled()` 为
          // false —— 这正是要覆盖的场景，不能只看"权限已授予"。
          decided = status['notificationsEnabled'] as bool;
        }
      }
    } catch (_) {
      // 超时 / 通道不可用 / 并发 `busy`：未决定，不提示。
      decided = null;
    }
    _noticeDecided = true;
    _notice = decided == false ? '通知已关闭，后台运行时看不到进度' : null;
    return decided ?? true;
  }

  Future<void> foregrounded() async {
    if (!_enabled) return;
    try {
      await _transport('foregrounded', null);
    } catch (_) {}
    await pullRoute();
  }

  Future<void> pullRoute() async {
    if (!_enabled) return;
    try {
      final route = await _transport('getInitialIntent', null);
      if (route is String && route.isNotEmpty) {
        _pendingRoute = route;
        routeVersion.value++;
      }
    } catch (_) {}
  }

  /// 取走路由；`ready == false` 时**返回 null 且不清 payload**。
  String? takeRoute({required bool ready}) {
    if (!ready) return null;
    final route = _pendingRoute;
    _pendingRoute = null;
    return route;
  }
}
