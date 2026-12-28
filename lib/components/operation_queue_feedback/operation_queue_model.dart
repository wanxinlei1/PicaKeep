import 'dart:async';

import 'package:flutter/foundation.dart';

/// 操作任务队列中的一条任务状态。
///
/// 语义与页面业务无关：等待项一直保留到调用方 settle；完成项保留
/// [OperationQueueController.successRetention] 后自动退场；失败项常驻，
/// 只能由调用方显式关闭（页面取消选中/换源）或随页面销毁。
enum OperationQueueStatus { waiting, completed, failed }

/// 操作任务队列中的一条任务快照。
///
/// 任务由 [OperationQueueController] 统一分配 [id]，页面只读快照、不修改状态。
/// [targetKey] 是页面定位键（例如 `BatchDownloadSession` 的 session key），
/// 队列组件不解释它的含义；为 null 表示该任务不需要定位。
@immutable
class OperationQueueTask {
  const OperationQueueTask({
    required this.id,
    required this.text,
    required this.status,
    this.targetKey,
    this.detail,
    this.exiting = false,
    this.settledSequence,
  });

  /// 队列内唯一且单调递增的 id，用于稳定动画 key 与迟到任务失效判断。
  final int id;

  /// 单条文案（已脱敏、已截断），单条模式显示；多条模式只用于语义标签。
  final String text;

  final OperationQueueStatus status;

  /// 页面定位键；null 表示不提供跳转定位。
  final String? targetKey;

  /// 失败原因（已脱敏），只在点击后弹出的轻提示中展示，不进入胶囊正文。
  final String? detail;

  /// 退场动画期间仍保留在模型里；动画播完后控制器才真正删除。
  final bool exiting;

  /// 最近一次 settle 的顺序号；多条队列的「最近结果/最近错误」用它判定，
  /// 避免因列表插入顺序与结算顺序不同而取错。
  final int? settledSequence;

  bool get isWaiting => status == OperationQueueStatus.waiting;
  bool get isCompleted => status == OperationQueueStatus.completed;
  bool get isFailed => status == OperationQueueStatus.failed;

  OperationQueueTask copyWith({
    String? text,
    OperationQueueStatus? status,
    String? targetKey,
    String? detail,
    bool clearDetail = false,
    bool? exiting,
    int? settledSequence,
  }) {
    return OperationQueueTask(
      id: id,
      text: text ?? this.text,
      status: status ?? this.status,
      targetKey: targetKey ?? this.targetKey,
      detail: clearDetail ? null : detail ?? this.detail,
      exiting: exiting ?? this.exiting,
      settledSequence: settledSequence ?? this.settledSequence,
    );
  }
}

/// 统一的文案脱敏与截断。
///
/// 与既有 `operation_feedback.dart:134-140` 保持同一口径：先遮蔽
/// Bearer/Cookie/Authorization/password/token/csrf/apikey 等凭据，再截断到
/// 180 个字符（保留 177 字 + 省略号）。新增组件不得绕过这道处理，否则失败原因
/// 可能把请求头或口令带进可见 UI。
String sanitizeOperationQueueText(String value) {
  if (value.isEmpty) return value;
  final safe = value.replaceAll(
    RegExp(
      r'(?:Bearer\s+[\w.\-]+|(?:Cookie|Authorization|password|token|csrf|apikey)\s*[:=]\s*(?:Bearer\s+)?[^\s;,]+)',
      caseSensitive: false,
    ),
    '[已隐藏凭据]',
  );
  return safe.length > 180 ? '${safe.substring(0, 177)}…' : safe;
}

/// 操作任务队列的唯一数据源。
///
/// 设计规则（与 53 号计划 §7 A1 对齐）：
/// 1. [begin] 只追加等待项，不创建任何计时器；等待项永久保留直到调用方 settle；
/// 2. [complete]/[fail] 只允许从 waiting 转移一次；对 exiting、不存在或已结算的
///    id 静默忽略，防止迟到的异步结果复活已清空的通知；
/// 3. 完成项在 [successRetention] 后自动 [dismiss]，失败项不建计时器（常驻）；
/// 4. 任意条目可独立退场，不设「仅队首可退场」的阻塞；
/// 5. 控制器不提供 retry API：重试由业务侧「取消选中再重新选中」重新 [begin]；
/// 6. [dispose] 取消全部计时器，dispose 后的调用静默返回。
class OperationQueueController extends ChangeNotifier {
  OperationQueueController({
    Duration successRetention = const Duration(seconds: 2),
    this.exitDuration = const Duration(milliseconds: 240),
  }) : _successRetention = successRetention;

  /// 完成项的停留时长；到点后开始退场。
  ///
  /// 57 计划起由宿主按「操作队列通知」设置同步（见 [setSuccessRetention]）；
  /// 直接读属性得到当前生效值。
  Duration get successRetention => _successRetention;
  Duration _successRetention;

  /// 设置完成项停留时长（只影响之后开始的完成计时，不回溯已启动的计时器）。
  ///
  /// 不主动 notifyListeners：宿主通常在 build 期同步该值，触发通知会造成构建期
  /// setState；下一次 build 会读到最新值。
  void setSuccessRetention(Duration duration) {
    if (_disposed || duration <= Duration.zero) return;
    _successRetention = duration;
  }

  /// 退场动画时长；控制器在动画结束后才从模型删除任务。
  final Duration exitDuration;

  final List<OperationQueueTask> _tasks = <OperationQueueTask>[];
  final Map<int, Timer> _timers = <int, Timer>{};
  bool _disposed = false;
  bool _animationsDisabled = false;
  int _nextId = 0;
  int _settledSequence = 0;

  List<OperationQueueTask> get tasks =>
      List<OperationQueueTask>.unmodifiable(_tasks);

  bool get isEmpty => _tasks.isEmpty;
  int get length => _tasks.length;
  int get waitingCount => _tasks.where((task) => task.isWaiting).length;
  int get completedCount => _tasks.where((task) => task.isCompleted).length;
  int get failedCount => _tasks.where((task) => task.isFailed).length;

  /// 追加一条等待任务，返回队列内唯一 id。
  ///
  /// 文案在入库前统一脱敏与截断。空串允许，组件按普通文案处理。
  int begin({required String text, String? targetKey}) {
    final id = ++_nextId;
    if (_disposed) return id;
    _tasks.add(OperationQueueTask(
      id: id,
      text: sanitizeOperationQueueText(text),
      status: OperationQueueStatus.waiting,
      targetKey: targetKey,
    ));
    _notify();
    return id;
  }

  /// 等待 -> 完成。只允许一次；非等待项静默忽略。
  bool complete(int id, {String? text}) {
    final index = _indexOf(id);
    if (_disposed || index < 0) return false;
    final current = _tasks[index];
    if (!current.isWaiting || current.exiting) return false;

    _timers.remove(id)?.cancel();
    _tasks[index] = current.copyWith(
      text: text == null ? null : sanitizeOperationQueueText(text),
      status: OperationQueueStatus.completed,
      clearDetail: true,
      settledSequence: ++_settledSequence,
    );
    _notify();
    _scheduleSuccessDismiss(id);
    return true;
  }

  /// 等待 -> 失败。只允许一次；失败项常驻，不创建任何计时器。
  bool fail(int id, {String? text, String? detail}) {
    final index = _indexOf(id);
    if (_disposed || index < 0) return false;
    final current = _tasks[index];
    if (!current.isWaiting || current.exiting) return false;

    _timers.remove(id)?.cancel();
    _tasks[index] = current.copyWith(
      text: text == null ? null : sanitizeOperationQueueText(text),
      status: OperationQueueStatus.failed,
      detail: detail == null ? null : sanitizeOperationQueueText(detail),
      settledSequence: ++_settledSequence,
    );
    _notify();
    return true;
  }

  /// 开始单条退场；[exitDuration] 后从模型删除。
  ///
  /// 多条允许并行退场，不阻塞彼此。reducedMotion 下立即移除。
  bool dismiss(int id) {
    final index = _indexOf(id);
    if (_disposed || index < 0) return false;
    final current = _tasks[index];
    if (current.exiting) return false;

    _timers.remove(id)?.cancel();
    _tasks[index] = current.copyWith(exiting: true);
    _notify();

    if (_animationsDisabled) {
      _removeNow(id);
    } else {
      _timers[id] = Timer(exitDuration, () => _removeNow(id));
    }
    return true;
  }

  /// 清空全部任务：逐条进入 exiting，不瞬间清空。
  void dismissAll() {
    if (_disposed) return;
    final ids = <int>[];
    for (var i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      if (task.exiting) continue;
      _timers.remove(task.id)?.cancel();
      _tasks[i] = task.copyWith(exiting: true);
      ids.add(task.id);
    }
    if (ids.isEmpty) return;
    _notify();
    for (final id in ids) {
      if (_animationsDisabled) {
        _removeNow(id);
      } else {
        _timers[id] = Timer(exitDuration, () => _removeNow(id));
      }
    }
  }

  /// 返回任务当前状态；null 表示任务不存在（含退场后已删除）。
  /// exiting 期间仍返回原状态，桥接层据此继续持有 id。
  OperationQueueStatus? statusOf(int id) {
    final index = _indexOf(id);
    if (index < 0) return null;
    return _tasks[index].status;
  }

  /// 由宿主按 MediaQuery.disableAnimations 每次 build 同步。
  ///
  /// 本方法不主动 notifyListeners：它通常在 build 期间被调用，触发通知会造成
  /// 构建期 setState。宿主在同一次 build 中会读取最新 [tasks]，因此视觉一致；
  /// 若切换到关闭动画时有条目正在退场，则立即从模型删除。
  void setAnimationsDisabled(bool disabled) {
    if (_disposed || _animationsDisabled == disabled) return;
    _animationsDisabled = disabled;
    if (!disabled) return;
    final exiting =
        _tasks.where((task) => task.exiting).map((task) => task.id).toList();
    for (final id in exiting) {
      _timers.remove(id)?.cancel();
      _tasks.removeWhere((task) => task.id == id);
    }
  }

  void _scheduleSuccessDismiss(int id) {
    _timers[id] = Timer(successRetention, () {
      if (_disposed) return;
      dismiss(id);
    });
  }

  void _removeNow(int id) {
    if (_disposed) return;
    _timers.remove(id)?.cancel();
    final before = _tasks.length;
    _tasks.removeWhere((task) => task.id == id);
    if (_tasks.length != before) _notify();
  }

  int _indexOf(int id) {
    for (var i = 0; i < _tasks.length; i++) {
      if (_tasks[i].id == id) return i;
    }
    return -1;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _tasks.clear();
    super.dispose();
  }
}
