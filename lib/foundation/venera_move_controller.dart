// 「搬一条」控制器（89 §15.7 / §15.10 T5）：app 级单例，页面只订阅。
//
// 职责：
// - 解析两个根（venera 暂存根：`venera_import_staging_root` 偏好；
//   本应用下载根：`resolvedDownloadRoot(configured: settings[22])`）；
// - 跑 `VeneraMoveEngine.moveAll` / `moveById`，把进度与结果暴露给 UI；
// - 取消：置停止标志（引擎在条目边界停，已搬的保留）；
// - 续跑提示：把「未完成 / 失败条目 id」持久化到 SharedPreferences
//   （`venera_move_pending`），启动 / 进页时 `refreshPending()` 查 `hasPending`。
//
// 不卡主线程：引擎的复制走 `runFastCopy` 后台 isolate，其余 IO 均为异步；
// 控制器只做状态转发，`notifyListeners()` 由引擎节流后的进度驱动（100ms）。
//
// ⚠️ 不自动启动：是否「启动时自动续跑 / 进页提示」由 UI 层（T6/T7）决定，
// 本控制器只提供 `hasPending` 与 `start()`。`start()` 总是重跑幂等（不依赖
// pending 清单），pending 只是提示。

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:picakeep/foundation/app.dart' show App;
import 'package:picakeep/foundation/download_root.dart' show resolvedDownloadRoot;
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/venera_import_marker.dart'
    show readVeneraStagingRoot;
import 'package:picakeep/foundation/venera_move.dart';
import 'package:picakeep/foundation/venera_move_pending.dart';

import '../base.dart' show appdata;

/// 搬迁控制器状态。
enum VeneraMoveStatus {
  /// 还没跑过（或已清除结果）。
  idle,

  /// 正在搬。
  running,

  /// 本轮结束（可能含失败 / 跳过；看 [VeneraMoveController.result]）。
  done,

  /// 被 `cancel()` 提前停止（已搬的保留，未搬的仍在源）。
  cancelled,

  /// 启动 / 运行失败（配置缺失、引擎抛异常等）；看 [VeneraMoveController.errorMessage]。
  error,
}

/// 引擎工厂（测试注入假引擎 / 自定义根用）。
typedef VeneraMoveEngineFactory = VeneraMoveEngine Function(
  String stagingRoot,
  String targetRoot,
);

/// 「搬一条」控制器（app 级单例：[VeneraMoveController.instance]）。
class VeneraMoveController extends ChangeNotifier {
  VeneraMoveController({
    VeneraMoveEngineFactory? engineFactory,
    Future<String?> Function()? stagingRootLoader,
    Future<String> Function()? targetRootLoader,
    this.onDataChanged,
    int progressIntervalMs = 100,
  })  : _engineFactory = engineFactory ??
            ((s, t) => VeneraMoveEngine(
                  stagingRoot: s,
                  targetRoot: t,
                  progressIntervalMs: progressIntervalMs,
                )),
        _stagingRootLoader = stagingRootLoader ?? readVeneraStagingRoot,
        _targetRootLoader = targetRootLoader ?? _defaultTargetRootLoader;

  /// app 级单例：进度页 / 已匹配页 / 引导页都订阅它（不重复 new）。
  static final VeneraMoveController instance = VeneraMoveController();

  static Future<String> _defaultTargetRootLoader() =>
      resolvedDownloadRoot(configured: appdata.settings[22]);

  final VeneraMoveEngineFactory _engineFactory;
  final Future<String?> Function() _stagingRootLoader;
  final Future<String> Function() _targetRootLoader;

  /// 有文件 / 下载行真正搬进本应用下载目录后的数据变更通知（缺省走
  /// [App.notifyLocalDataChanged]：让下载页 / 本地库 / 首页 / 徽标看到新条目）。
  ///
  /// 可注入（测试里不碰 App 级监听）。通知只是刷新显示：失败不能把已经成功的
  /// 搬迁标成失败。**离页继续**时页面已 dispose，所以通知必须由控制器（而非
  /// 进度页）在结束 / 单条成功时发出。
  final VoidCallback? onDataChanged;

  VeneraMoveStatus _status = VeneraMoveStatus.idle;
  VeneraMoveProgress? _progress;
  VeneraMoveResult? _lastResult;
  String? _errorMessage;
  VeneraMovePending? _pending;
  bool _cancelRequested = false;
  bool _singleMoveRunning = false;

  /// 当前状态。
  VeneraMoveStatus get status => _status;

  /// 是否正在跑批量搬迁。
  bool get isRunning => _status == VeneraMoveStatus.running;

  /// 是否已请求取消但引擎还没在条目边界停下（UI 可显示「正在取消…」）。
  bool get isCancelling =>
      _status == VeneraMoveStatus.running && _cancelRequested;

  /// 最近一帧进度（未开始 / 刚启动读取配置时为 null）。
  VeneraMoveProgress? get progress => _progress;

  /// 最近一轮批量结果（`start()` 返回后可用；`cancelled` 时也保留已处理部分）。
  VeneraMoveResult? get result => _lastResult;

  /// 启动 / 运行失败原因（`error` 状态）。
  String? get errorMessage => _errorMessage;

  /// 最近读到的续跑记录（`refreshPending()` / 跑完后更新）。
  VeneraMovePending? get pending => _pending;

  /// 是否有未完成 / 失败的条目（进入页面 / 启动时用来提示「继续上次未完成的搬迁」）。
  bool get hasPending => _pending != null && _pending!.pendingIds.isNotEmpty;

  /// 是否有搬迁在进行（批量或单条「搬这一条」）。
  bool get isBusy =>
      _status == VeneraMoveStatus.running || _singleMoveRunning;

  /// 有文件 / 下载行真正搬进本应用下载目录后发出数据变更通知（见 [onDataChanged]）。
  void _notifyDataChanged() {
    try {
      if (onDataChanged != null) {
        onDataChanged!();
      } else {
        App.notifyLocalDataChanged();
      }
    } catch (_) {
      // 通知只是刷新显示；失败不能把已经完成的搬迁标成失败。
    }
  }

  /// 只读探测：当前可搬清单（「全部搬到本应用下载目录」是否可用、行内「搬这一条」
  /// 是否显示只看它）。
  ///
  /// 不改变状态机、不写任何东西。根解析与 [start] 同源；未配置 / 引擎构造失败 /
  /// 读取失败返回空清单（不抛）。
  Future<List<VeneraMoveEntry>> listMovableEntries({
    String? stagingRoot,
    String? targetRoot,
  }) async {
    try {
      final sRoot = (stagingRoot ?? await _stagingRootLoader())?.trim() ?? '';
      final tRoot = (targetRoot ?? await _targetRootLoader()).trim();
      if (sRoot.isEmpty || tRoot.isEmpty) return const <VeneraMoveEntry>[];
      return await _engineFactory(sRoot, tRoot).listMovableEntries();
    } catch (_) {
      return const <VeneraMoveEntry>[];
    }
  }

  /// 读持久化的续跑记录，刷新 [pending] / [hasPending]。
  ///
  /// 运行中不覆盖内存态（避免把本轮刚写的 pending 读旧）；返回刷新后的
  /// `hasPending`。
  Future<bool> refreshPending() async {
    if (_status == VeneraMoveStatus.running) return hasPending;
    final loaded = await loadVeneraMovePending();
    if (loaded == null) {
      if (_pending != null) {
        _pending = null;
        notifyListeners();
      }
      return false;
    }
    _pending = loaded;
    notifyListeners();
    return hasPending;
  }

  /// 放弃续跑提示：清掉持久化的 pending（不删任何文件）。
  Future<void> clearPending() async {
    if (isRunning) return;
    _pending = null;
    await saveVeneraMovePending(null);
    notifyListeners();
  }

  /// 开始批量搬迁（全部待搬条目）。
  ///
  /// [stagingRoot] / [targetRoot] 不传时按当前配置解析（[refreshPending] 同源）。
  /// 已在运行 / 单条搬迁中 → 直接返回上一轮结果（不重入）。
  /// 返回结果；启动配置错误 / 引擎异常时 `status` 变为 [VeneraMoveStatus.error]
  /// 并返回空结果。
  Future<VeneraMoveResult> start({
    String? stagingRoot,
    String? targetRoot,
  }) async {
    if (isBusy) {
      return _lastResult ??
          const VeneraMoveResult(entries: [], totalEntries: 0);
    }
    _cancelRequested = false;
    _errorMessage = null;
    _lastResult = null;
    _progress = null;
    _status = VeneraMoveStatus.running;
    notifyListeners();

    final String sRoot;
    final String tRoot;
    try {
      sRoot = (stagingRoot ?? await _stagingRootLoader())?.trim() ?? '';
      tRoot = (targetRoot ?? await _targetRootLoader()).trim();
    } catch (e) {
      return _failStart('读取下载目录配置失败：$e');
    }
    if (sRoot.isEmpty) {
      return _failStart('尚未选择 venera 下载目录（暂存根），无法搬迁');
    }
    if (tRoot.isEmpty) {
      return _failStart('无法确定本应用下载目录，无法搬迁');
    }

    final VeneraMoveEngine engine;
    try {
      engine = _engineFactory(sRoot, tRoot);
    } on ArgumentError catch (e) {
      return _failStart(e.message?.toString() ?? '$e');
    } catch (e) {
      return _failStart('初始化搬迁失败：$e');
    }

    try {
      final entries = await engine.listMovableEntries();
      var pending = VeneraMovePending(
        stagingRoot: sRoot,
        targetRoot: tRoot,
        pendingIds: entries.map((entry) => entry.id).toList(growable: false),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      _pending = pending.isEmpty ? null : pending;
      await saveVeneraMovePending(_pending);
      notifyListeners();

      final result = await engine.moveAll(
        onProgress: (progress) {
          _progress = progress;
          notifyListeners();
        },
        shouldStop: () => _cancelRequested,
      );
      _lastResult = result;
      _progress = VeneraMoveProgress(
        totalEntries: result.totalEntries,
        doneEntries: result.entries.length,
        movedEntries: result.moved,
        skippedEntries: result.skipped,
        failedEntries: result.failed,
        currentEntry:
            result.entries.isEmpty ? '' : result.entries.last.name,
        entryIndex: result.entries.length,
      );

      // 收尾 pending：失败条目 + 取消时还没处理的条目都要留着（可续跑）。
      // 已搬 / 已跳过的从 pending 里销账（跳过的不再自动重试，留给用户处理）。
      final failedIds = result.failedIds;
      final pendingIds = <String>[
        ...failedIds,
        ...result.remainingIds,
      ];
      pending = VeneraMovePending(
        stagingRoot: sRoot,
        targetRoot: tRoot,
        pendingIds: List<String>.unmodifiable(pendingIds),
        failedIds: List<String>.unmodifiable(failedIds),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      _pending = pending.isEmpty ? null : pending;
      await saveVeneraMovePending(_pending);
      _status = result.stopped
          ? VeneraMoveStatus.cancelled
          : VeneraMoveStatus.done;
      notifyListeners();
      if (result.moved > 0) _notifyDataChanged();
      LogManager.addLog(
        LogLevel.info,
        'VeneraMove',
        '批量搬迁结束：搬 ${result.moved} / 跳过 ${result.skipped} / '
            '失败 ${result.failed}（共 ${result.totalEntries}）'
            '${result.stopped ? '，已取消' : ''}',
      );
      return result;
    } catch (e) {
      _errorMessage = '搬迁失败：$e';
      _status = VeneraMoveStatus.error;
      // 已写入的 pending 保留（内存态若已有则不动；若还没读到则读回）。
      try {
        _pending ??= await loadVeneraMovePending();
      } catch (_) {
        // pending 读失败不影响错误状态上报。
      }
      LogManager.addLog(
        LogLevel.error,
        'VeneraMove',
        '批量搬迁异常：$e',
      );
      notifyListeners();
      return _lastResult ??
          const VeneraMoveResult(entries: [], totalEntries: 0);
    }
  }

  /// 取消正在进行的批量搬迁：置停止标志；引擎在当前条目做完后停。
  void cancel() {
    if (_status != VeneraMoveStatus.running) return;
    if (_cancelRequested) return;
    _cancelRequested = true;
    notifyListeners();
  }

  /// 单条「搬这一条」：不进批量进度，只在结束时返回结果。
  ///
  /// 批量搬迁进行中 → 返回 failed（不并发写同一批库 / 文件）。
  /// 成功 / 跳过时若该 id 曾在 pending 里，顺带销账并落盘。
  Future<VeneraMoveEntryResult> moveOne(
    String id, {
    String? stagingRoot,
    String? targetRoot,
  }) async {
    final trimmed = id.trim();
    if (trimmed.isEmpty) {
      return const VeneraMoveEntryResult(
        id: '',
        name: '',
        status: VeneraMoveEntryStatus.failed,
        reason: '条目 id 为空',
      );
    }
    if (isBusy) {
      return VeneraMoveEntryResult(
        id: trimmed,
        name: trimmed,
        status: VeneraMoveEntryStatus.failed,
        reason: '已有搬迁任务进行中，请稍后再试',
      );
    }
    _singleMoveRunning = true;
    try {
      final String sRoot;
      final String tRoot;
      try {
        sRoot = (stagingRoot ?? await _stagingRootLoader())?.trim() ?? '';
        tRoot = (targetRoot ?? await _targetRootLoader()).trim();
      } catch (e) {
        return VeneraMoveEntryResult(
          id: trimmed,
          name: trimmed,
          status: VeneraMoveEntryStatus.failed,
          reason: '读取下载目录配置失败：$e',
        );
      }
      if (sRoot.isEmpty) {
        return VeneraMoveEntryResult(
          id: trimmed,
          name: trimmed,
          status: VeneraMoveEntryStatus.failed,
          reason: '尚未选择 venera 下载目录（暂存根）',
        );
      }
      if (tRoot.isEmpty) {
        return VeneraMoveEntryResult(
          id: trimmed,
          name: trimmed,
          status: VeneraMoveEntryStatus.failed,
          reason: '无法确定本应用下载目录',
        );
      }

      final VeneraMoveEntryResult result;
      try {
        final engine = _engineFactory(sRoot, tRoot);
        result = await engine.moveById(trimmed);
      } catch (e) {
        return VeneraMoveEntryResult(
          id: trimmed,
          name: trimmed,
          status: VeneraMoveEntryStatus.failed,
          reason: '搬迁失败：$e',
        );
      }

      if (result.moved) _notifyDataChanged();
      if (!result.failed) {
        await _settlePendingId(trimmed);
      }
      return result;
    } finally {
      _singleMoveRunning = false;
    }
  }

  /// 单条已搬 / 已跳过：从 pending 里销账（若当初有这条记录）。
  Future<void> _settlePendingId(String id) async {
    var current = _pending;
    current ??= await loadVeneraMovePending();
    if (current == null || !current.pendingIds.contains(id)) {
      if (_pending != null && current == null) {
        _pending = null;
        notifyListeners();
      }
      return;
    }
    final updated = current.copyWith(
      pendingIds: current.pendingIds
          .where((entry) => entry != id)
          .toList(growable: false),
      failedIds:
          current.failedIds.where((entry) => entry != id).toList(growable: false),
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _pending = updated.isEmpty ? null : updated;
    await saveVeneraMovePending(_pending);
    notifyListeners();
  }

  VeneraMoveResult _failStart(String message) {
    _errorMessage = message;
    _status = VeneraMoveStatus.error;
    notifyListeners();
    LogManager.addLog(LogLevel.warning, 'VeneraMove', message);
    return const VeneraMoveResult(entries: [], totalEntries: 0);
  }
}
