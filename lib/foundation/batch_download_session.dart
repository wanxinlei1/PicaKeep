import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/res.dart';

@immutable
class BatchDownloadEntry {
  const BatchDownloadEntry({
    required this.key,
    required this.title,
    required this.enqueue,
  });

  final String key;
  final String title;
  final Future<Res<bool>> Function() enqueue;
}

typedef BatchDownloadPlanPreparation = Future<BatchDownloadPlan?> Function(
  bool Function() isCurrent,
);

typedef BatchDownloadPlanSelection = Future<BatchDownloadEntry?> Function(
  BuildContext context,
  bool Function() isCurrent,
);

@immutable
class BatchDownloadPlan {
  const BatchDownloadPlan({
    required this.key,
    required this.title,
    required this.selectForEnqueue,
  });

  final String key;
  final String title;

  /// Runs only after the user presses Download. Multi-chapter plans may open
  /// their chapter picker here; a null result means that picker was canceled.
  final BatchDownloadPlanSelection selectForEnqueue;
}

enum BatchDownloadPreparationState { preparing, ready, skipped, failed }

/// 准备阶段即可判定的「跳过」（如本地收藏已下载）：**不是失败**。
///
/// [BatchDownloadSession] 捕获后把条目标为
/// [BatchDownloadPreparationState.skipped]：操作队列用 ✓ 完成态 + 文案
/// （默认 `已下载，跳过`）；`enqueueAll` 把它按「成功（existing 回执）」结算并
/// 移除会话条目，页面据此像正常成功一样清理选中态，不产生红色失败项。
class BatchDownloadPreparationSkip implements Exception {
  const BatchDownloadPreparationSkip(this.message);

  final String message;

  @override
  String toString() => message;
}

@immutable
class BatchDownloadSelection {
  const BatchDownloadSelection({
    required this.key,
    required this.title,
    required this.state,
    this.error,
    this.failureSummary,
    this.skipMessage,
  });

  final String key;
  final String title;
  final BatchDownloadPreparationState state;
  final String? error;

  /// 准备/提交失败时操作队列胶囊正文用的「短原因」（尽力带数字代号，如
  /// `403 未登录或站点验证失败`）；成功/未失败为 null。
  ///
  /// 完整错误文案仍在 [error] 里（点击轻提示展示），原始 error/stack 进日志。
  final String? failureSummary;

  /// 准备阶段跳过时的提示文案（如 `已下载，跳过`）；仅 skipped 状态有值。
  ///
  /// 操作队列的准备/提交胶囊正文用它（不是作品名），完成态 ✓ 退场。
  final String? skipMessage;
}

@immutable
class BatchDownloadResult {
  const BatchDownloadResult({required this.entry, required this.result});

  final BatchDownloadEntry entry;
  final Res<bool> result;

  bool get succeeded => !result.error && result.dataOrNull == true;

  DownloadEnqueueReceipt? get enqueueReceipt =>
      result.subData is DownloadEnqueueReceipt
          ? result.subData as DownloadEnqueueReceipt
          : null;

  /// A successful existing receipt is a no-op, not newly queued work.
  bool get alreadyPresent =>
      succeeded && enqueueReceipt?.status == DownloadEnqueueStatus.existing;

  /// Legacy successful callbacks without a receipt remain countable as enqueued.
  bool get wasEnqueued => succeeded && !alreadyPresent;
}

class _BatchDownloadItem {
  _BatchDownloadItem.entry(BatchDownloadEntry value, this.sessionGeneration)
      : key = value.key,
        title = value.title,
        entry = value,
        prepare = null,
        state = BatchDownloadPreparationState.ready;

  _BatchDownloadItem.plan({
    required this.key,
    required this.title,
    required this.prepare,
    required this.sessionGeneration,
  }) : state = BatchDownloadPreparationState.preparing;

  final String key;
  String title;
  BatchDownloadEntry? entry;
  BatchDownloadPlan? plan;
  final BatchDownloadPlanPreparation? prepare;
  final int sessionGeneration;
  BatchDownloadPreparationState state;
  String? error;
  String? failureSummary;
  String? skipMessage;
  int generation = 0;
  Completer<void>? preparationCompletion;
}

/// Page-scoped pending download intents. Items contain stable identity and
/// callbacks, never a card or a BuildContext.
class BatchDownloadSession extends ChangeNotifier {
  static const int preparationConcurrency = 2;

  final Map<String, _BatchDownloadItem> _items = {};
  final List<_BatchDownloadItem> _preparationQueue = [];
  bool _active = false;
  bool _submitting = false;
  bool _disposed = false;
  int _pendingSelections = 0;
  int _activePreparations = 0;
  int _generation = 0;

  bool get isActive => _active;
  bool get isSubmitting => _submitting;
  bool get isPreparing => _items.values
      .any((item) => item.state == BatchDownloadPreparationState.preparing);

  /// Retained for older callers that still open a picker during selection.
  bool get isResolvingSelection => _pendingSelections > 0;

  int get selectedCount => _items.length;
  List<BatchDownloadEntry> get entries => List<BatchDownloadEntry>.unmodifiable(
        _items.values.map((item) => item.entry).whereType<BatchDownloadEntry>(),
      );

  List<BatchDownloadSelection> get selections =>
      List<BatchDownloadSelection>.unmodifiable(_items.values.map(
        (item) => BatchDownloadSelection(
          key: item.key,
          title: item.title,
          state: item.state,
          error: item.error,
          failureSummary: item.failureSummary,
          skipMessage: item.skipMessage,
        ),
      ));

  bool contains(String key) => _items.containsKey(key);

  BatchDownloadPreparationState? preparationState(String key) =>
      _items[key]?.state;

  String? preparationError(String key) => _items[key]?.error;

  void begin() {
    if (_disposed || _active) return;
    _active = true;
    _generation++;
    notifyListeners();
  }

  /// Selects immediately, then prepares this work independently in the
  /// bounded background queue. Repeated keys are not prepared twice.
  bool select({
    required String key,
    required String title,
    required BatchDownloadPlanPreparation prepare,
  }) {
    if (_disposed || key.isEmpty || _items.containsKey(key)) return false;
    if (!_active) begin();
    final item = _BatchDownloadItem.plan(
      key: key,
      title: title,
      prepare: prepare,
      sessionGeneration: _generation,
    );
    _items[key] = item;
    _queuePreparation(item);
    notifyListeners();
    _pumpPreparations();
    return true;
  }

  /// Repeats only failed background preparation; it never opens a chapter
  /// picker or submits a download.
  bool retryPreparation(String key) {
    final item = _items[key];
    if (_disposed ||
        item == null ||
        item.prepare == null ||
        item.state != BatchDownloadPreparationState.failed ||
        _submitting) {
      return false;
    }
    item.state = BatchDownloadPreparationState.preparing;
    item.error = null;
    item.failureSummary = null;
    item.skipMessage = null;
    item.plan = null;
    item.generation++;
    _queuePreparation(item);
    notifyListeners();
    _pumpPreparations();
    return true;
  }

  bool stage(BatchDownloadEntry entry) {
    if (_disposed || entry.key.isEmpty) return false;
    if (!_active) begin();
    final previous = _items[entry.key];
    if (previous != null) _invalidate(previous);
    _items[entry.key] = _BatchDownloadItem.entry(entry, _generation);
    notifyListeners();
    return true;
  }

  bool remove(String key) {
    if (_disposed) return false;
    final item = _items.remove(key);
    if (item == null) return false;
    _invalidate(item);
    _prunePreparationQueue();
    if (_items.isEmpty && _pendingSelections == 0) {
      _active = false;
      _generation++;
    }
    notifyListeners();
    return true;
  }

  /// Compatibility path for existing single-work callers.
  Future<bool> stageAfterSelection({
    required String key,
    required Future<BatchDownloadEntry?> Function() select,
  }) async {
    if (_disposed || !_active || _submitting || _pendingSelections > 0) {
      return false;
    }
    final generation = _generation;
    _pendingSelections++;
    notifyListeners();
    try {
      final entry = await select();
      if (_disposed || !_active || _submitting || generation != _generation) {
        return false;
      }
      if (entry == null) {
        if (_items.remove(key) != null) notifyListeners();
        return false;
      }
      if (entry.key != key) return false;
      return stage(entry);
    } finally {
      if (!_disposed && generation == _generation) {
        _pendingSelections--;
        notifyListeners();
      }
    }
  }

  bool cancel() {
    if (_disposed) return false;
    for (final item in _items.values) {
      _invalidate(item);
    }
    _items.clear();
    _preparationQueue.clear();
    _active = false;
    _pendingSelections = 0;
    _generation++;
    notifyListeners();
    return true;
  }

  /// Waits for background preparation and processes the snapshot in selection
  /// order. A canceled chapter picker keeps its prepared plan for a later retry
  /// and does not prevent later selected works from continuing.
  Future<List<BatchDownloadResult>> enqueueAll({BuildContext? context}) async {
    if (_disposed || _submitting || _pendingSelections > 0 || _items.isEmpty) {
      return const [];
    }
    final pending = List<_BatchDownloadItem>.of(_items.values);
    _submitting = true;
    notifyListeners();
    final results = <BatchDownloadResult>[];
    try {
      for (final item in pending) {
        if (!_isItemCurrent(item)) continue;
        if (item.state == BatchDownloadPreparationState.preparing) {
          await item.preparationCompletion?.future;
        }
        if (!_isItemCurrent(item)) continue;
        if (item.state == BatchDownloadPreparationState.failed) {
          results.add(_failureResult(item, item.error ?? '作品信息准备失败'));
          continue;
        }
        if (item.state == BatchDownloadPreparationState.skipped) {
          // 124.25：已下载等跳过 = 成功结算（existing 回执），不选章、不入队；
          // 从会话移除后页面按 succeeded 清理选中态，操作队列以 ✓ 结束。
          const skipped = Res<bool>(
            true,
            subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing),
          );
          final entry = item.entry ??
              BatchDownloadEntry(
                key: item.key,
                title: item.title,
                enqueue: () async => skipped,
              );
          results.add(BatchDownloadResult(entry: entry, result: skipped));
          _items.remove(item.key);
          notifyListeners();
          continue;
        }

        var entry = item.entry;
        final plan = item.plan;
        if (plan != null) {
          if (context == null || !context.mounted) {
            results.add(_failureResult(item, '无法打开章节选择器'));
            continue;
          }
          try {
            entry = await plan.selectForEnqueue(
              context,
              () => _isItemCurrent(item),
            );
          } catch (error, stack) {
            if (_isItemCurrent(item)) {
              item.error = '章节选择失败：$error';
              item.failureSummary =
                  summarizeBatchDownloadFailure(error).text;
              LogManager.addLog(
                LogLevel.error,
                'BatchDownload',
                '批量下载章节选择失败 key=${item.key} title=${item.title}\n'
                    '$error\n$stack',
              );
              notifyListeners();
              results.add(_failureResult(item, item.error!));
            }
            continue;
          }
          if (!_isItemCurrent(item)) continue;
          if (entry == null) continue;
          if (entry.key != item.key) {
            item.error = '作品标识已变化，请重新选择';
            item.failureSummary =
                summarizeBatchDownloadFailure(item.error).text;
            LogManager.addLog(
              LogLevel.warning,
              'BatchDownload',
              '批量下载提交时作品标识已变化 key=${item.key} title=${item.title} '
                  'entryKey=${entry.key}',
            );
            results.add(_failureResult(item, item.error!));
            notifyListeners();
            continue;
          }
        }

        if (entry == null) continue;
        Res<bool> result;
        try {
          result = await entry.enqueue();
        } catch (error) {
          result = Res<bool>.error('加入下载队列失败：$error');
        }
        results.add(BatchDownloadResult(entry: entry, result: result));
        if (!_isItemCurrent(item)) continue;
        if (!result.error && result.dataOrNull == true) {
          _items.remove(item.key);
          notifyListeners();
        } else {
          item.error = result.errorMessageWithoutNull;
          item.failureSummary = summarizeBatchDownloadFailure(
            result.errorMessageWithoutNull,
            statusCode: result.statusCode,
            errorCode: result.errorCode,
          ).text;
          LogManager.addLog(
            LogLevel.error,
            'BatchDownload',
            '批量下载入队失败 key=${item.key} title=${item.title} '
                'statusCode=${result.statusCode ?? 'unknown'} '
                'errorCode=${result.errorCode?.name ?? 'unknown'}\n'
                '${item.error}',
          );
          notifyListeners();
        }
      }
    } finally {
      _submitting = false;
      if (_items.isEmpty && _pendingSelections == 0) {
        _active = false;
        _generation++;
      }
      if (!_disposed) notifyListeners();
    }
    return List<BatchDownloadResult>.unmodifiable(results);
  }

  void _queuePreparation(_BatchDownloadItem item) {
    item.preparationCompletion = Completer<void>();
    _preparationQueue.add(item);
  }

  void _pumpPreparations() {
    while (!_disposed &&
        _activePreparations < preparationConcurrency &&
        _preparationQueue.isNotEmpty) {
      final item = _preparationQueue.removeAt(0);
      if (!_isItemCurrent(item) ||
          item.state != BatchDownloadPreparationState.preparing) {
        _completePreparation(item);
        continue;
      }
      _activePreparations++;
      unawaited(_runPreparation(item));
    }
  }

  Future<void> _runPreparation(_BatchDownloadItem item) async {
    final generation = item.generation;
    final completion = item.preparationCompletion;
    bool isCurrent() => _isItemCurrent(item) && item.generation == generation;
    try {
      final plan = await item.prepare!(isCurrent);
      if (!isCurrent()) return;
      if (plan == null) throw StateError('无法准备该作品');
      if (plan.key != item.key) throw StateError('作品标识已变化');
      item.plan = plan;
      item.title = plan.title;
      item.state = BatchDownloadPreparationState.ready;
      item.error = null;
      item.failureSummary = null;
      item.skipMessage = null;
    } on BatchDownloadPreparationSkip catch (skip) {
      if (isCurrent()) {
        item.state = BatchDownloadPreparationState.skipped;
        item.error = null;
        item.failureSummary = null;
        item.skipMessage =
            skip.message.trim().isEmpty ? '已跳过' : skip.message.trim();
      }
    } catch (error, stack) {
      final current = isCurrent();
      if (current) {
        item.state = BatchDownloadPreparationState.failed;
        item.error = '读取作品信息失败：$error';
        final details =
            error is BatchDownloadFailureDetails ? error : null;
        final summary = summarizeBatchDownloadFailure(
          error,
          statusCode: details?.statusCode,
          errorCode: details?.errorCode,
        );
        item.failureSummary = summary.text;
        // 用户 2026-12-27：批量下载准备失败必须留日志（此前只有红色提示、日志
        // 里查不到）。完整 error + stack 给排查用；短原因另进操作队列正文。
        LogManager.addLog(
          LogLevel.error,
          'BatchDownload',
          '批量下载准备失败 key=${item.key} title=${item.title} '
              'statusCode=${summary.statusCode ?? 'unknown'} '
              'errorCode=${summary.errorCode?.name ?? 'unknown'} '
              'short=${summary.text}\n$error\n$stack',
        );
      } else {
        // 已取消/已过期：不影响用户，但留一条 warning 方便对照「明明失败了却
        // 没提示」的现场（不是当前条目，不会投影为常驻失败项）。
        LogManager.addLog(
          LogLevel.warning,
          'BatchDownload',
          '批量下载准备失败（已取消或已过期，忽略） key=${item.key} '
              'title=${item.title}\n$error\n$stack',
        );
      }
    } finally {
      _completePreparation(item, completion);
      _activePreparations--;
      if (!_disposed) notifyListeners();
      _prunePreparationQueue();
      _pumpPreparations();
    }
  }

  void _prunePreparationQueue() {
    final queued = _preparationQueue.toList();
    _preparationQueue.clear();
    for (final item in queued) {
      if (_isItemCurrent(item) &&
          item.state == BatchDownloadPreparationState.preparing) {
        _preparationQueue.add(item);
      } else {
        _completePreparation(item);
      }
    }
  }

  void _invalidate(_BatchDownloadItem item) {
    item.generation++;
    _completePreparation(item);
  }

  void _completePreparation(_BatchDownloadItem item,
      [Completer<void>? completion]) {
    final target = completion ?? item.preparationCompletion;
    if (target != null && !target.isCompleted) target.complete();
  }

  bool _isItemCurrent(_BatchDownloadItem item) =>
      !_disposed &&
      _active &&
      item.sessionGeneration == _generation &&
      identical(_items[item.key], item);

  BatchDownloadResult _failureResult(_BatchDownloadItem item, String error) {
    final entry = item.entry ??
        BatchDownloadEntry(
          key: item.key,
          title: item.title,
          enqueue: () async => Res<bool>.error(error),
        );
    return BatchDownloadResult(
      entry: entry,
      result: Res<bool>.error(error),
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final item in _items.values) {
      _invalidate(item);
    }
    _generation++;
    _active = false;
    _pendingSelections = 0;
    _items.clear();
    _preparationQueue.clear();
    super.dispose();
  }
}

// ============================================================
// 失败短原因归类（124.25）
// ============================================================

/// 批量下载失败短原因的截断上限（字符）。
const int batchDownloadFailureTextMaxLength = 40;

/// 批量下载准备/提交异常可选携带的结构化失败信息（如内置源 `Res.statusCode`）。
///
/// 页面层的跳过/失败异常实现本接口后，会话能把「403」这类数字代号保留到短原因
/// 与日志里（只从 error 文本里猜会丢 `statusCode`，`nhentaiChallenge` 文案本身
/// 不含数字）。
abstract interface class BatchDownloadFailureDetails {
  /// 已知 HTTP 状态码；未知为 null。
  int? get statusCode;

  /// 已知结构化业务错误码；未知为 null。
  ResErrorCode? get errorCode;
}

/// 一次失败短原因归类的产物。
@immutable
class BatchDownloadFailureSummary {
  const BatchDownloadFailureSummary({
    required this.text,
    this.statusCode,
    this.errorCode,
  });

  /// 操作队列胶囊正文用的短原因（尽量带数字代号，如 `403 未登录或站点验证失败`）。
  final String text;

  /// 归类时采用的 HTTP 状态码（结构化透传优先，其次从 error 文本解析）。
  final int? statusCode;

  /// 归类时采用的业务错误码（目前只透传，不参与文案）。
  final ResErrorCode? errorCode;
}

/// 把批量下载失败归成「简短原因（尽量带数字代号）」。
///
/// 用于操作队列失败项的正文（用户 2026-12-27：黑条不要再显示作品名，要短原因）。
/// 完整 error 仍留在 `BatchDownloadSelection.error` / 轻提示里；调用方另写日志。
///
/// 判定顺序（先确定性最高的）：
/// 1. **状态码**：显式 [statusCode] / [BatchDownloadFailureDetails.statusCode]
///    优先；否则从文本解析（`Invalid Status Code 403`、`HTTP 403`、
///    `status=403`、`状态码 403`、`403 未登录` 等）。有状态码一律 `数字 + 短因`：
///    403 → 未登录或站点验证失败，401 → 登录已失效，404 → 未找到，
///    429 → 请求过多，5xx → 服务器错误/服务不可用…
/// 2. **无状态码时按文本**：登录失效 → `登录已失效`；未登录/Cloudflare 人机验证
///    → `未登录或站点验证失败`；超时 → `网络超时`；Socket/连接失败 → `网络不可达`。
/// 3. **其它**：去掉 `读取作品信息失败：` / `Bad state: ` 等包装后截短；
///    不做无依据的状态码猜测（没有数字就不硬凑）。
BatchDownloadFailureSummary summarizeBatchDownloadFailure(
  Object? error, {
  int? statusCode,
  ResErrorCode? errorCode,
}) {
  final details = error is BatchDownloadFailureDetails ? error : null;
  final raw = _batchDownloadRawErrorText(error);
  final lower = raw.toLowerCase();
  final resolvedStatus = _asHttpErrorStatus(statusCode) ??
      _asHttpErrorStatus(details?.statusCode) ??
      extractBatchDownloadHttpStatus(raw);
  final resolvedCode = errorCode ?? details?.errorCode;

  final String text;
  if (resolvedStatus != null) {
    text = '$resolvedStatus ${_batchDownloadStatusReason(resolvedStatus)}';
  } else if (_batchDownloadLooksLoginExpired(lower)) {
    text = '登录已失效';
  } else if (_batchDownloadLooksLoginRequired(lower) ||
      _batchDownloadLooksSiteVerification(lower)) {
    text = '未登录或站点验证失败';
  } else if (_batchDownloadLooksTimeout(lower)) {
    text = '网络超时';
  } else if (_batchDownloadLooksNetworkUnreachable(lower)) {
    text = '网络不可达';
  } else {
    text = _shortBatchDownloadErrorText(raw);
  }
  return BatchDownloadFailureSummary(
    text: text,
    statusCode: resolvedStatus,
    errorCode: resolvedCode,
  );
}

/// 从错误文本里提取 HTTP 错误状态码（4xx/5xx）；提取不到返回 null。
///
/// 只认明确写法，**不**扫任意裸数字（避免把作品 id / 行号当状态码）。带中文短因
/// 的裸写法（如 `403 未登录`）要求数字位于句首/分隔符后且紧跟原因词，降低误判。
int? extractBatchDownloadHttpStatus(String raw) {
  if (raw.trim().isEmpty) return null;
  for (final pattern in _batchDownloadHttpStatusPatterns) {
    final match = pattern.firstMatch(raw);
    if (match == null) continue;
    final value = int.tryParse(match.group(1) ?? '');
    if (_asHttpErrorStatus(value) != null) return value;
  }
  return null;
}

final List<RegExp> _batchDownloadHttpStatusPatterns = <RegExp>[
  RegExp(r'Invalid Status Code[:\s]*([45]\d{2})\b', caseSensitive: false),
  RegExp(r'\bHTTP(?:\/\d(?:\.\d)?)?\s*[:=]?\s*([45]\d{2})\b',
      caseSensitive: false),
  RegExp(r'\bstatus(?:Code)?\s*[:=]?\s*([45]\d{2})\b', caseSensitive: false),
  RegExp(r'状态码\s*[:：=]?\s*([45]\d{2})\b'),
  RegExp(
    r'(?:^|[（(：:，,。；;\s])([45]\d{2})\s*(?=未登录|登录|未找到|请求过多|请求失败|请求无效|服务不可用|服务器错误|网关|禁止|无权限|限流|Forbidden|Unauthorized|Not Found|Too Many|Service|Internal|Bad Gateway)',
    caseSensitive: false,
  ),
  RegExp(r'^([45]\d{2})(?:\s|$)'),
];

int? _asHttpErrorStatus(int? value) {
  if (value == null || value < 400 || value > 599) return null;
  return value;
}

String _batchDownloadStatusReason(int status) {
  switch (status) {
    case 400:
      return '请求无效';
    case 401:
      return '登录已失效';
    case 403:
      return '未登录或站点验证失败';
    case 404:
      return '未找到';
    case 408:
      return '请求超时';
    case 413:
      return '请求过大';
    case 429:
      return '请求过多';
    case 500:
      return '服务器错误';
    case 502:
      return '网关错误';
    case 503:
      return '服务不可用';
    case 504:
      return '网关超时';
  }
  if (status >= 500) return '服务器错误';
  if (status >= 400) return '请求失败';
  return '响应异常';
}

bool _batchDownloadLooksLoginExpired(String lower) =>
    lower.contains('登录失效') ||
    lower.contains('登录已失效') ||
    lower.contains('登录过期') ||
    lower.contains('登录已过期') ||
    lower.contains('登录到期') ||
    lower.contains('登录已到期') ||
    lower.contains('重新登录') ||
    lower.contains('session expired') ||
    lower.contains('token expired') ||
    lower.contains('unauthorized');

bool _batchDownloadLooksLoginRequired(String lower) =>
    lower.contains('未登录') ||
    lower.contains('需要登录') ||
    lower.contains('请先登录') ||
    lower.contains('login required') ||
    lower.contains('loginrequired');

bool _batchDownloadLooksSiteVerification(String lower) =>
    lower.contains('人机验证') ||
    lower.contains('站点验证') ||
    lower.contains('cloudflare') ||
    lower.contains('challenge') ||
    lower.contains('access denied') ||
    lower.contains('forbidden');

bool _batchDownloadLooksTimeout(String lower) =>
    lower.contains('超时') ||
    lower.contains('timeout') ||
    lower.contains('timed out') ||
    lower.contains('took longer') ||
    lower.contains('deadline exceeded');

bool _batchDownloadLooksNetworkUnreachable(String lower) =>
    lower.contains('socketexception') ||
    lower.contains('dioexception') ||
    lower.contains('connection refused') ||
    lower.contains('connection reset') ||
    lower.contains('connection failed') ||
    lower.contains('connection closed') ||
    lower.contains('failed host lookup') ||
    lower.contains('network is unreachable') ||
    lower.contains('network unreachable') ||
    lower.contains('网络不可达') ||
    lower.contains('连接失败') ||
    lower.contains('连接被拒绝') ||
    lower.contains('连接被中断') ||
    lower.contains('网络请求失败') ||
    lower.contains('无法建立连接');

String _batchDownloadRawErrorText(Object? error) {
  if (error == null) return '';
  if (error is String) return error;
  return error.toString();
}

/// 去掉会话/来源层包装前缀后截短的兜底文案。
String _shortBatchDownloadErrorText(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return '操作失败';
  const prefixes = <String>[
    '读取作品信息失败：',
    '章节选择失败：',
    '加入下载队列失败：',
    'Bad state: ',
    'StateError: ',
    'Exception: ',
    'Error: ',
  ];
  var changed = true;
  while (changed) {
    changed = false;
    for (final prefix in prefixes) {
      if (text.startsWith(prefix)) {
        text = text.substring(prefix.length).trim();
        changed = true;
      }
    }
  }
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.isEmpty) return '操作失败';
  if (text.length <= batchDownloadFailureTextMaxLength) return text;
  return '${text.substring(0, batchDownloadFailureTextMaxLength - 1)}…';
}
