import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../base.dart' show appdata;
import 'download_directory_migration.dart';
import 'file_copy_progress.dart';
import 'download_media_visibility.dart';
import 'log.dart';
import 'migration_fast_copy.dart';

typedef DownloadMigrationUnlock = Future<void> Function(bool committed);

/// Registered at startup; keeps the file engine independent of download queues.
Future<DownloadMigrationUnlock> Function(
    {required String from,
    required String to})? downloadMigrationAcquireWriteBarrier;

/// 仅在内容搬移、目标激活和数据库重开均已确认后重绑定封面位置。
Future<void> Function(String from, String to)? downloadMigrationOnVerifiedMove;

/// 一次尚未搬完的迁移。
///
/// 078 §P0-1：除 `from`/`to` 外，还持久化**失败项**与**已复制未清理项**。
/// 只记失败项会漏掉"上次已复制成功、源还没删"的条目（永久双份）；只记待清理项
/// 又会把失败项重新复制一遍。两者必须同时存。
///
/// 名字**只存 basename**：绝对路径会随 SD 卡 UUID/挂载点变化而失效，
/// 而且 SharedPreferences 也放不下整库路径。
class PendingDownloadMigration {
  const PendingDownloadMigration({
    required this.from,
    required this.to,
    this.failedEntries = const <String>[],
    this.cleanupPending = const <String>[],
    this.databasePending = false,
  });

  /// 旧下载目录（还有条目没搬走）。
  final String from;

  /// 新下载目录（已经在用）。
  final String to;

  /// 上次失败的条目 basename（下次优先重试）。
  final List<String> failedEntries;

  /// 上次已复制/已跳过、但尚未清理源目录的条目 basename（下次只清理）。
  final List<String> cleanupPending;

  /// 上次迁移结束时目标库没到位（088 步骤 7）。
  ///
  /// 只用于 UI 副标题提示「上次只搬了目录，下载记录还没到位」。真正决定是否
  /// 销账的是 `DownloadMigrationResult.databaseSettled`，不是这个字段。
  final bool databasePending;

  /// 记录 schema 版本：2 = 带 `failedEntries`/`cleanupPending`。
  ///
  /// 旧记录只有 `from`/`to`，`fromJson` 必须按空列表处理而不是丢记录 ——
  /// 丢记录等于用户再也不知道"还有一次迁移没做完"。
  ///
  /// 088 的 `databasePending` 是向后兼容的可选字段：旧记录缺省 false，
  /// 不升版本号，避免旧版本读到新记录时因 schema 不认识而丢整条记录。
  static const int schemaVersion = 2;

  Map<String, Object?> toJson() => <String, Object?>{
        'from': from,
        'to': to,
        'schema': schemaVersion,
        'failedEntries': failedEntries,
        'cleanupPending': cleanupPending,
        'databasePending': databasePending,
      };

  static PendingDownloadMigration? fromJson(Object? json) {
    if (json is! Map) {
      return null;
    }
    final from = json['from']?.toString().trim() ?? '';
    final to = json['to']?.toString().trim() ?? '';
    if (from.isEmpty || to.isEmpty) {
      return null;
    }
    final rawFailed = _sanitizeEntryNames(json['failedEntries']);
    final rawCleanup = _sanitizeEntryNames(json['cleanupPending']);
    // 088 收尾 P2-2：旧版本会把库闸门失败写成 `download.db` 持久化下来。
    // 读回时必须过滤，否则它会进入 `retryEntries`，让整目录快路径被
    // `abort('retry_pending')` 永久挡掉（只能退回逐条目慢路径）。
    final failedEntries = _withoutDownloadDatabase(rawFailed);
    final cleanupPending = _withoutDownloadDatabase(rawCleanup);
    // 过滤掉的名字不能把信息一起丢掉：旧 gate 只在"库没到位"时才写
    // `download.db`，所以这条记录本身就是库未到位的证据。把它转成
    // `databasePending`，否则「源空 + 目标缺库」时 tile 会因为
    // `databasePending == false` 而隐藏（任务面板虽可续跑，但用户看不到入口）。
    final hadDatabaseEntry = failedEntries.length != rawFailed.length ||
        cleanupPending.length != rawCleanup.length;
    return PendingDownloadMigration(
      from: from,
      to: to,
      failedEntries: failedEntries,
      cleanupPending: cleanupPending,
      // 旧记录没有这个字段：缺省 false，保持兼容，不丢记录。
      databasePending: json['databasePending'] == true || hadDatabaseEntry,
    );
  }

  PendingDownloadMigration copyWith({
    List<String>? failedEntries,
    List<String>? cleanupPending,
    bool? databasePending,
  }) =>
      PendingDownloadMigration(
        from: from,
        to: to,
        failedEntries: failedEntries ?? this.failedEntries,
        cleanupPending: cleanupPending ?? this.cleanupPending,
        databasePending: databasePending ?? this.databasePending,
      );
}

/// 条目名上限：防止异常记录把 SharedPreferences 撑爆。
///
/// 超过上限的条目下次走全量扫描 —— 只是慢，不会丢数据（078 R-P0-1d）。
const int kMaxPendingMigrationEntryNames = 10000;

/// 清洗持久化下来的条目名。
///
/// 拒绝空串、`.`、`..`、含 `/` 或 `\` 的名字：这些要么是坏数据，要么是路径
/// 穿越尝试。合法名字必须原样保留（作品名里可以有空格、冒号、中文）。
List<String> _sanitizeEntryNames(Object? raw) {
  if (raw is! List) {
    return const <String>[];
  }
  final result = <String>[];
  final seen = <String>{};
  for (final value in raw) {
    final name = value?.toString().trim() ?? '';
    if (name.isEmpty || name == '.' || name == '..') {
      continue;
    }
    if (name.contains('/') || name.contains('\\')) {
      continue;
    }
    if (!seen.add(name)) {
      continue;
    }
    result.add(name);
    if (result.length >= kMaxPendingMigrationEntryNames) {
      break;
    }
  }
  return result;
}

/// 去掉尾部分隔符并统一 `/`，用于比较 `settings[22]` 与迁移目标（088 P1-3）。
String _normalizedDownloadRoot(String path) {
  var normalized = path.trim().replaceAll('\\', '/');
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

/// 持久化 pending 时剔除非条目的 `download.db`（088 复查 P2-2）。
///
/// 旧版本会把库闸门失败写进 `failedEntries`；它一旦进入 `retryEntries`，
/// 整目录快路径就会在 `abort('retry_pending')` 处永久失效。库状态由
/// `databasePending` 承载，文件名集合只保留真正的作品条目。
List<String> _withoutDownloadDatabase(Iterable<String> names) => names
    .where((name) => name != kDownloadDatabaseFileName)
    .toList(growable: false);

/// 「落相册可见性」这一步对目标库的影响（088 收官修复的诊断）。
///
/// 真机事故现场：第一步 seed 把下载记录补进 `to/download.db`（`targetRows=5`），
/// 紧接着 `applyRoot(to)` 之后库就没了（`targetRows=null`），而日志里没有任何
/// 一处记录这个跨越 —— 只能靠下一条 gate 的"库未到位"反推。
///
/// 这组字段就是补上那个盲点：**同一处、紧挨着的两次测量**。事故复盘时先看
/// [beforeRows] 是不是非 null、[afterRows] 是不是 null，就能确定"库是在
/// 这一步之内消失的"，不用再从 gate 日志倒推。
class DownloadMediaGateProbe {
  DownloadMediaGateProbe();

  /// `applyRoot` **之前** `to/download.db` 的行数（null = 库不存在/读不了）。
  int? beforeRows;

  /// `applyRoot` **之后**同一位置的测量结果。
  int? afterRows;

  /// 本次是否因为这一步判定为"库被弄丢了"而中止（见 [lostTargetDatabase]）。
  bool blocked = false;

  void reset() {
    beforeRows = null;
    afterRows = null;
    blocked = false;
  }
}

/// 生产诊断实例：`DownloadMigrationController.start` 写、测试读。
final DownloadMediaGateProbe downloadMediaGateProbe = DownloadMediaGateProbe();

/// 测试用：把 applyRoot 前后的库测量清零（跨用例不清会读到上一条的断言）。
@visibleForTesting
void debugResetMediaGateProbe() => downloadMediaGateProbe.reset();

/// "落相册可见性"把目标库弄丢了吗？纯函数，便于单测直接覆盖边界。
///
/// 只在**之前读得到库**时才有判据：
/// - [beforeRows] 为 null：目标本来就没有库（首次迁移），这一步不可能"丢库"，
///   而且 `applyRoot` 本来就可能操作一个还没建的目录；
/// - [afterRows] 为 null：库从"能读到"变成"读不到/不存在"—— 有东西把它删了；
/// - `afterRows < beforeRows`：库还在但行数变少，同样是这一步动的。
///
/// 行数**变多**（例如 MediaStore 扫描间接触发了什么）不算：那不是这条路径的
/// 破坏形态，误判会在目标库本来就该被写入的场景里挡住迁移。
bool lostTargetDatabase({required int? beforeRows, required int? afterRows}) {
  if (beforeRows == null) return false;
  if (afterRows == null) return true;
  return afterRows < beforeRows;
}

/// 一轮迁移"没完成"的终态说明（MF-3）。
///
/// 为什么需要它：`DownloadMigrationController` 结束时只把 `_running` 置 false，
/// 任务壳（`migration_task.dart`）看到"不在跑"就一律 `finish()` → 通知无条件
/// 写"迁移完成"。空间预检拒绝、前置失败、runner 抛异常都会走到那条路，于是
/// 用户在设置页看到"空间不足、迁移没有开始"，后台却推了一条"迁移完成"。
///
/// 现在 controller 把"为什么没完成"留在这里，壳在 `finish(completed: false)`
/// 时把 [noticeDetail] 带进通知详情。
class DownloadMigrationAbort {
  const DownloadMigrationAbort({
    required this.message,
    required this.noticeDetail,
    this.precheckRejected = false,
  });

  /// 面向用户的完整原因（含"要多少 / 剩多少"这类数字）。
  final String message;

  /// 通知栏一行的短结论。**不得**出现「迁移完成」字样。
  final String noticeDetail;

  /// 是否为"写目标之前的空间预检拒绝"：此时目标里**一个条目都不该多出来**。
  final bool precheckRejected;
}

/// `migrateDownloadEntries` 的可注入签名（078 §P0-1 的测试 seam）。
typedef DownloadMigrationRunner = Future<DownloadMigrationResult> Function({
  required String from,
  required String to,
  required bool deleteSourceAsWeGo,
  void Function(DownloadMigrationProgress)? onProgress,
  bool Function()? shouldStop,
  Set<String>? retryEntries,
  Set<String>? cleanupEntries,
});

/// 测试注入用：非 null 时 [DownloadMigrationController.start] 走它。
///
/// 生产代码不写它 —— 这是**内部 seam**，不加设置项、不进 UI。
@visibleForTesting
DownloadMigrationRunner? debugDownloadMigrationRunner;

/// 103：壳侧实验标识的反向注册点（避免 controller ↔ migration_task 循环 import）。
///
/// 由 `migration_task.dart` 在初始化时设置；未注册时迁移日志不含任何壳侧字段，
/// 生产日志逐字不变。
String Function()? migrationTaskExperimentSuffix;

/// 下载数据迁移的运行器。
///
/// 负责三件事：
/// 1. **持久化**未搬完的任务 —— 应用被杀掉重启后，"继续迁移"仍然可用；
/// 2. **广播进度**给任意正在显示的进度界面（可以是多个，也可以是 0 个）；
/// 3. **可中断**：`requestStop()` 后任务在当前条目边界停下，已完成的成果保留。
///
/// 之所以把"是否搬完"的判断交给文件系统（[downloadEntriesState]）而不是
/// 记一份清单：文件系统的真实状态是唯一不会与实际漂移的真相。但"读不到"
/// （SD 卡拔出/权限丢失）**不能**当"搬完了" —— 那是三态而不是 bool 的理由。
class DownloadMigrationController extends ChangeNotifier {
  DownloadMigrationController._();

  static final DownloadMigrationController instance =
      DownloadMigrationController._();

  static const String _prefsKey = 'download_migration_pending';
  static const String _lowStoragePrefsKey = 'download_migration_low_storage';

  PendingDownloadMigration? _pending;
  DownloadMigrationProgress? _progress;
  bool _running = false;
  bool _databaseSuspended = false;
  bool _activationExpected = false;

  // -------------------------------------------------------------------------
  // 107 · controller 层进度通知合并（生产默认开启）
  // -------------------------------------------------------------------------
  //
  // ## 为什么这一层也要合并
  //
  // 103 只合并了**壳**那一层（`MigrationTaskController._notifyCoalesced`），
  // 但上游 `DownloadMigrationController` 仍在逐次裸调 `notifyListeners()`：
  //
  //   copyWorker.onBytes
  //     → progressSink(DownloadMigrationProgress(...))   1,293 次
  //     → DownloadMigrationController._notifyProgress()
  //     → notifyListeners()                              1,293 次，未合并
  //          ├→ migration_task 的 _onDownloadMigrationChanged → report()（已合并）
  //          └→ **直接监听 controller 的 widget** → 每次真 rebuild
  //
  // 106 A/B 实测：整条通知链断掉（`PICA_MIGRATION_SILENT_PROGRESS=1`，仍走 512 KiB
  // 分块复制）copy 4,559 → 3,459 ms（−1,100 ms，−24.1%，区间不重叠）。
  // 那 1,100 ms 就在这一层，不在对象构造（对象构造 1,293 × ~100ns ≈ 0.13 ms）。
  //
  // ## 102 为什么失败
  //
  // 102 用的是 `scheduleMicrotask`。**微任务不跨 await 合并**：复制循环是
  // `await readInto → await writeFrom → await readInto …`，每个 await 都让出事件
  // 循环一次，微任务队列随即被排空 ⇒ 1,293 次回调 = 1,293 次 notify，合并率 0%。
  // 所以 102 是**坏的实现**，不是被证伪的假设。
  //
  // ## 三条硬约束（缺一不可）
  //
  // 1. **必须用 `Timer`，不能用 `scheduleMicrotask`** —— 后者不跨 await 合并；
  // 2. **一次性自续约，不是 `Timer.periodic`** —— 单例上 periodic 会永久每秒唤醒
  //    （103 已为此修过一次泄漏）；
  // 3. **终态必须直发并取消定时器** —— 否则面板晚 15 ms 才消失，
  //    且在 dispose 后可能再发一次。

  /// 单测 seam：实际调用 `notifyListeners` 的次数（合并生效时应远小于回调次数）。
  @visibleForTesting
  int debugProgressNotifyCount = 0;

  /// 单测 seam：收到 `onProgress` 的次数。
  @visibleForTesting
  int debugProgressReportCount = 0;

  /// 进度通知：**直接转发**。
  ///
  /// ## 为什么这里不合并（107 已回退）
  ///
  /// 107 曾在这一层加 15 ms 合并，实测 copy 4,559 → 4,522 ms（区间重叠，**无效**）。
  /// 原因：`DownloadMigrationController` **只有一个监听者**
  /// （`migration_task.dart:809`），而那一层已经被 103 合并过 15 ms 了。
  /// 在同一层合并两次只会增加最坏 30 ms 的延迟，不减少任何重建。
  ///
  /// 真正吃掉时间的是**每次通知引发的 widget 重建 + `PkProgressBar` 的 ticker
  /// 重启**（108 实测：进度条改 `immediate` 后 copy 4,522 → 3,968 ms，−554 ms）。
  ///
  /// 保留函数名而不是内联 `notifyListeners()`：将来若真的出现第二个监听者，
  /// 改回合并只需要动这一个函数。
  void _notifyProgress() {
    debugProgressReportCount++;
    debugProgressNotifyCount++;
    notifyListeners();
  }

  /// 终态 / 阶段跃迁用的通知入口。
  ///
  /// 107 合并期间它需要「取消挂起的定时器」；回退后合并已删，语义与
  /// [_notifyProgress] 等价，只是把「终态走这里」这个意图显式保留下来。
  void _notifyProgressNow() {
    debugProgressNotifyCount++;
    notifyListeners();
  }

  /// 单测 seam：直接走一次 `_notifyProgress`，用于验证合并语义。
  @visibleForTesting
  void debugNotifyProgressForTest() => _notifyProgress();

  // ---------------------------------------------------------------------------
  // 111 · 进度单调钳制（修「进度条头一前一后抖」）
  // ---------------------------------------------------------------------------
  //
  // ## 现象
  //
  // 用户观察：进度条走到一半时，**推进的头会一前一后地抖**（像
  // `----------[----___]_______` 里那个头来回蹭）。
  //
  // ## 根因
  //
  // `fraction` 现在是 `(processedBytes + currentEntryBytes) / totalBytes`。
  // 4 个 worker 并发时，**每个 worker 都在报自己的 `currentEntryBytes`**，
  // 全都写进同一个快照字段 —— 这个值在「worker A 的 3 MB」和「worker B 的
  // 0.1 MB」之间来回跳。
  //
  // 更关键的是条目完成瞬间：`processedBytes += entryTotal`（整条计入）与
  // 该 worker 的 `currentEntryBytes` 归零**同时**发生，而其它 worker 仍在报自己的
  // 在飞值 ⇒ `processedBytes + currentEntryBytes` 先跳高、再跳低。
  //
  // ## 为什么在 controller 修，而不是改 4 个 worker
  //
  // worker 侧要修就得给每个 worker 一份独立在飞值再求和 —— 那需要给
  // `copyWorker` 加 workerId、改 3 处调用、并保证 worker 异常退出时清理。
  // 而**进度条只需要「不倒退」**这一个性质：在 controller 记住历史最大值，
  // 任何回退都钳到已到达的最大值即可。改动集中在一处，且对任何
  // 「未来新增的进度来源」都自动生效。
  //
  // 代价：进度条**不可能倒退** —— 这本来就是需求（用户的直觉是进度只能涨）。
  // 掉队的那部分（某个 worker 的在飞值归零）会被钳住，视觉上表现为
  // 「这一帧不涨」，而不是「往回跳」。
  double? _lastMonotonicFraction;

  DownloadMigrationProgress _keepMonotonic(DownloadMigrationProgress p) {
    // 125：**锁住当前条目名**。
    //
    // 4 个 worker 各自把「自己正在搬的条目名」写进同一个 `currentEntry` 字段，
    // UI 上就会在两条名字之间一前一后地闪（用户实测反馈）。
    // 这里改成：只在 `completed` 变化（= 有条目完成）时才换名字，
    // 期间沿用上一次显示的名字 —— 稳定，且仍然提供上下文。
    if (p.completed != _lastCompleted) {
      _lastCompleted = p.completed;
      _lastEntryName = p.currentEntry;
    } else if (_lastEntryName.isNotEmpty && _lastEntryName != p.currentEntry) {
      p = p.copyWithCurrentEntry(_lastEntryName);
    }
    // 阶段变化（含 done/failed）不参与钳制：换阶段时 fraction 的基准会变，
    // 沿用旧值会把清理阶段直接顶到 100%。
    final phase = p.phase;
    if (phase != _lastMonotonicPhase) {
      _lastMonotonicPhase = phase;
      _lastMonotonicFraction = p.fraction;
      return p;
    }
    final current = p.fraction;
    final last = _lastMonotonicFraction;
    if (last == null || current >= last) {
      _lastMonotonicFraction = current;
      return p;
    }
    // 回退：把 this frame 的字节口径「抬」到历史最大，构造一个等价快照。
    _lastMonotonicFraction = last;
    return p.copyWithMonotonicFraction(last);
  }

  DownloadMigrationPhase? _lastMonotonicPhase;

  /// 125：当前显示用的条目名（只在条目完成时更新）。
  String _lastEntryName = '';
  int _lastCompleted = -1;

  /// 单测 seam：重置单调钳制状态（每条用例都要清）。
  @visibleForTesting
  void debugResetMonotonicFraction() {
    _lastMonotonicFraction = null;
    _lastMonotonicPhase = null;
  }

  /// 单测 seam：当前钳制到的最大 fraction。
  @visibleForTesting
  double? get debugMonotonicFraction => _lastMonotonicFraction;

  /// 单测 seam：模拟一次进度上报（走与生产完全相同的钳制路径）。
  @visibleForTesting
  void debugApplyProgressForTest(DownloadMigrationProgress p) {
    _progress = _keepMonotonic(p);
  }

  /// 前置阶段（库/设置校验）的同步闸门（088 复查 P1-2）。
  ///
  /// `start` 的 guard 与 `_running = true` 之间有若干 `await`；没有这个标志时
  /// 两个并发 `start()` 都能穿过 guard、各自跑一遍前置与 runner。前置阶段
  /// 同样必须单飞，否则会把同一批文件并发搬两次。
  bool _preparing = false;
  bool _stopRequested = false;
  bool _lowStorageMode = false;
  bool _preferencesLoaded = false;

  PendingDownloadMigration? get pending => _pending;
  DownloadMigrationProgress? get progress => _progress;
  bool get isRunning => _running || _preparing;

  /// 最近一轮**没完成**的原因；`null` = 正常完成（或还没跑过）。
  ///
  /// 由 [start] / [startCopy] 在"抛异常 / 前置失败 / 结果未落定"时写入，
  /// 任务壳据此把通知从"迁移完成"改成真实的终态（MF-3）。
  DownloadMigrationAbort? get lastAbort => _lastAbort;
  DownloadMigrationAbort? _lastAbort;

  /// 最近一轮成功完成时的**保留意见短版**（`completionCaveatBrief`）；`null` = 没有。
  ///
  /// 通知栏与任务面板续跑都要消费它 —— `completionCaveat` 以前只有设置页
  /// （`app_settings.dart` 的完成提示）一条出口，其余出口都当"无条件完成"。
  String? get lastCompletionNote => _lastCompletionNote;
  String? _lastCompletionNote;

  /// 「存储紧张时的迁移」开关。
  ///
  /// false（默认）：先把全部内容复制到新目录，确认没失败后才清理旧目录，
  /// 峰值占用约两倍，但过程中旧目录始终完整。
  /// true：搬一本删一本，峰值占用只多一本，适合空间吃紧的设备。
  bool get lowStorageMode => _lowStorageMode;

  bool get preferencesLoaded => _preferencesLoaded;

  /// 读取迁移相关偏好（开关状态）。可重复调用。
  Future<void> loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _lowStorageMode = prefs.getBool(_lowStoragePrefsKey) ?? false;
    } catch (_) {
      _lowStorageMode = false;
    }
    _preferencesLoaded = true;
    notifyListeners();
  }

  Future<void> setLowStorageMode(bool value) async {
    _lowStorageMode = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_lowStoragePrefsKey, value);
    } catch (_) {
      // 存不下来只影响下次启动的默认值，不影响本次迁移行为。
    }
  }

  /// 读取上次没搬完的任务。应用启动、进入设置页时调用。
  Future<PendingDownloadMigration?> loadPending() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      _pending = (raw == null || raw.isEmpty)
          ? null
          : PendingDownloadMigration.fromJson(jsonDecode(raw));
    } catch (_) {
      _pending = null;
    }
    notifyListeners();
    return _pending;
  }

  Future<void> _savePending(PendingDownloadMigration? migration) async {
    _pending = migration;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (migration == null) {
        await prefs.remove(_prefsKey);
      } else {
        await prefs.setString(_prefsKey, jsonEncode(migration.toJson()));
      }
    } catch (_) {
      // 存不下来不影响本次迁移，只是重启后没法自动提示继续。
    }
    notifyListeners();
  }

  /// 「内容已搬完，但下载根还没切过去」时补回一条待续记录（088 收官）。
  ///
  /// 新一轮的顺序是「引擎搬完 → 调用方切 settings」。搬完时 controller 会按
  /// 「源空 + 无失败 + 库到位」销账；万一随后的切根失败（设置写入异常、
  /// 页面已销毁），就会落到**内容在新根、配置在旧根、又没有待续记录**的
  /// 死角：列表空着，用户也看不到"继续转移"入口。
  ///
  /// 这条记录不重搬内容（源已空，`retryEntries`/`cleanupPending` 都为空），
  /// 作用只是让入口重新出现、把用户领回设置页再切一次根。
  Future<void> retainPendingRootSwitch({
    required String from,
    required String to,
  }) {
    return _savePending(PendingDownloadMigration(
      from: from,
      to: to,
      // 用库标记表达"这一次没做完"：tile 会显示「还没收尾」，
      // 与真实的失败原因（切根没完成）同属"还要再点一次"。
      databasePending: true,
    ));
  }

  /// 收拾 [retainPendingRootSwitch] 留下的记录：配置已经切到目标、源目录也
  /// 确实空了，就销账。只在设置页刷新入口时调用 —— 那时磁盘与配置都已定型。
  Future<void> retainPendingRootSwitchDone() => _savePending(null);

  /// **只复制**一份目录内容（不删除源），进度广播与 [start] 共用一套。
  ///
  /// 用在「原应用下载目录」选择"复制到本应用"时：用户想摆脱对原目录与权限的
  /// 依赖，但原应用的数据必须原封不动。
  ///
  /// 与 [start] 的区别是**不写"待续迁移"记录** —— 复制本身幂等（目标已存在
  /// 且内容一致即跳过），中断后重跑一次即可，不需要额外的断点信息。
  Future<DownloadMigrationResult?> startCopy({
    required String from,
    required String to,
  }) async {
    if (_running || _preparing) {
      return null;
    }
    _running = true;
    _stopRequested = false;
    _progress = null;
    _lastAbort = null;
    _lastCompletionNote = null;
    notifyListeners();
    final media = DownloadMediaVisibility.instance;
    // 复制前那份标记是不是**我们**建的。目标根原本就带 `.nomedia` 时，
    // 失败回滚不能把用户已有的标记一起删掉。
    var markerPreexisting = false;
    var markerWritten = false;
    try {
      final result = await copyDirectoryContents(
        from: from,
        to: to,
        onProgress: (progress) {
          _progress = _keepMonotonic(progress);
          _notifyProgress();
        },
        shouldStop: () => _stopRequested,
        // 080 P2 复查：**复制前**就必须把目标根隔离掉，而不是复制完再补。
        //
        // 旧顺序是「复制 → `applyRoot`」：复制期间目标根从第一个文件落地起
        // 就在被 MediaScanner 扫（用户实测迁移后「相册」96.8% CPU 约 90 s）。
        // 这个回调在本文件的空间闸门通过、目标目录建好、**一个内容条目都还
        // 没出现**时执行 —— 早于第一个文件，又不破坏 MF-1「空间拒绝时目标里
        // 零新建内容」。注意不能把这段提到 `copyDirectoryContents` 调用之前：
        // 空间闸门在它内部，提前写会先建目标目录。
        beforeCopy: (targetPath) async {
          markerPreexisting = await media.isHidden(targetPath);
          // 复制期一律先隔离：此刻目标里是半份副本，无论「允许相册索引」
          // 开关是什么状态，都不该在复制途中被扫。最终开关状态仍由复制后的
          // `applyRoot` 落（可见模式会在那时删标记并批量通知）。
          //
          // ## 为什么必须是 `hideRoot`，不能换成 `applyRoot`
          //
          // `applyRoot` = `_visible ? showRoot : hideRoot`。开关打开时它走
          // `showRoot`：**删标记 + `scanRoot`**（最多 500 个文件送去
          // MediaScanner）—— 等于把正在写的半份副本主动送进相册，与"复制期
          // 先隔离"恰好相反。而提前调它没有任何收益：终态偏好反正要在复制
          // 结束后由下面那个 `applyRoot` 再落一次。复制期的目标只有"别被扫"。
          //
          // 失败回滚同理不能用 `showRoot`：它删完标记也会 `scanRoot`，
          // 正好把"撤掉标记"变成"把半成品索引进相册"。回滚走
          // `removeRootMarker`（只删文件、不通知 MediaStore）。
          final hidden = await media.hideRoot(targetPath);
          markerWritten = hidden && !markerPreexisting;
          if (!hidden) {
            LogManager.addLog(
              LogLevel.warning,
              'DownloadMigration',
              '复制期间相册隔离未生效（目标根）：${downloadRootLogLabel(targetPath)}',
            );
          }
        },
      );
      // 复制没完成（有失败条目 / 被用户停）时**不能**留标记。
      //
      // 旧实现在这里无条件 `applyRoot`：复制全挂时目标里照样多一个
      // `.nomedia`，看起来"已隔离、已就绪"，实际内容为空 —— 假完成。
      if (result.failures.isNotEmpty || result.stopped) {
        await _discardCopyMarker(media, to, created: markerWritten);
      } else {
        // 080 P2：只复制的场景同样把"相册可见性"落到新根（不删源，写标记安全）。
        await media.load();
        await media.applyRoot(to);
      }
      _lastCompletionNote = result.completionCaveatBrief;
      return result;
    } catch (e) {
      // 抛异常同样回滚：目标里可能已经有一批半成品 + 复制前写下的标记。
      await _discardCopyMarker(media, to, created: markerWritten);
      // MF-4：这条入口也要有"没完成"的终态（空间闸门拒绝会抛在这里）。
      //
      // `precheckRejected` 只按闸门自己那两句文案判：其它
      // `DownloadMigrationException`（源/目标重叠、目录读不了）不是空间结论，
      // 不能借这个标签让调用方以为"目标里什么都没多"。
      _lastAbort = _abortFromError(e);
      rethrow;
    } finally {
      _running = false;
      _stopRequested = false;
      _progress = null;
      // 107：终态必须立即通知并取消挂起的合并定时器（否则面板晚 15 ms 才消失，且在 dispose 后可能再发一次）。
      _notifyProgressNow();
    }
  }

  /// 撤掉 [startCopy] 复制前写入的 `.nomedia`（失败 / 停止 / 抛异常三条路径）。
  ///
  /// 只撤**我们**写的那份：目标根原本就有标记时，删掉它等于替用户改已有状态。
  /// 撤不掉只记日志 —— 下一次复制会在写第一个文件之前再检查一次（已存在
  /// 的不会重写），不会因此中断。
  Future<void> _discardCopyMarker(
    DownloadMediaVisibility media,
    String to, {
    required bool created,
  }) async {
    if (!created) {
      return;
    }
    final removed = await media.removeRootMarker(to);
    LogManager.addLog(
      LogLevel.info,
      'DownloadMigration',
      '复制未完成：${removed ? '已撤掉' : '撤不掉'}复制前写入的 .nomedia'
          '（${downloadRootLogLabel(to)}）',
    );
  }

  /// 请求在当前条目边界停下。已经搬过去的不会退回。
  void requestStop() {
    if (_running || _preparing) {
      _stopRequested = true;
    }
  }

  /// 把异常折成"这一轮没完成"的终态说明。
  ///
  /// 空间类异常的文案由 `DownloadCopySpaceCheck.errorMessage` 给出，这里只按
  /// 关键词把通知那一行收短；其它异常（参数非法、目录读不了）用通用文案。
  DownloadMigrationAbort _abortFromError(Object error) {
    final message =
        error is DownloadMigrationException ? error.message : '$error';
    final spaceRejected =
        message.contains('空间不足') || message.contains('无法确认目标位置');
    return DownloadMigrationAbort(
      message: message,
      noticeDetail: spaceRejected ? '空间不足已中止' : '迁移已中止，点按查看详情',
      precheckRejected: spaceRejected,
    );
  }

  /// 开始或继续一次迁移。已有任务在跑时返回 null（不并发搬同一批文件）。
  ///
  /// 先排空下载写入、关闭活动库，再检查/复制/清理；完整成功后才激活新根。
  /// 搬移方式由 [lowStorageMode] 决定（见该开关的说明）。
  ///
  /// ## 跨重启的失败项（078 §P0-1）
  ///
  /// 1. **先取旧记录**再写新 pending：内存里已有 pending 时不能直接用 prefs
  ///    的空值覆盖它（否则失败集合在一次重启内就丢了）；
  /// 2. 只有 `from`/`to` 与旧记录相同才继承 `failedEntries`/`cleanupPending` ——
  ///    不同迁移之间复用失败集合会误删/误跳过；
  /// 3. 开始前把继承值**写回** pending：本次中途被杀时，旧集合仍是"待处理集合"
  ///    的子集，不会漏掉未处理条目；
  /// 4. 结束后按三态决定销账：只有 `empty` 且**没有任何失败**才清 pending。
  Future<DownloadMigrationResult?> start({
    required String from,
    required String to,
    Future<bool> Function(DownloadMigrationResult result)? activateTarget,
  }) async {
    // 088 复查 P1-2：`_running` 在前置阶段结束前都是 false，只靠它挡不住
    // 两个并发 `start()`。`_preparing` 是同步置位的，第二个调用会立刻返回。
    if (_running || _preparing) {
      return null;
    }
    _preparing = true;
    _stopRequested = false;
    _activationExpected = activateTarget != null;
    DownloadMigrationUnlock? unlock;
    DownloadManagerLifecycle? suspended;
    void Function()? resumePassiveReads;
    var activated = false;
    try {
      final acquire = downloadMigrationAcquireWriteBarrier;
      if (acquire != null && debugDownloadMigrationRunner == null) {
        unlock = await acquire(from: from, to: to);
        final lifecycle = downloadManagerLifecycle;
        if (lifecycle is DownloadManagerMigrationSuspension) {
          final suspension = lifecycle as DownloadManagerMigrationSuspension;
          resumePassiveReads = await suspension.suspendMigrationReads();
        }
        final activeRoot = _normalizedDownloadRoot(lifecycle?.path ?? '');
        if (lifecycle != null &&
            activeRoot.isNotEmpty &&
            (activeRoot == _normalizedDownloadRoot(from) ||
                activeRoot == _normalizedDownloadRoot(to))) {
          lifecycle.dispose();
          suspended = lifecycle;
          _databaseSuspended = true;
        }
      }
      final result = await _startPrepared(from: from, to: to);
      if (result != null &&
          activateTarget != null &&
          !result.stopped &&
          result.failures.isEmpty &&
          result.failedNames.isEmpty &&
          result.databaseSettled &&
          await downloadEntriesState(from, to: to) ==
              DownloadEntriesState.empty) {
        // Keep a durable root-switch checkpoint across the commit window.
        await retainPendingRootSwitch(from: from, to: to);
        if (!_stopRequested) activated = await activateTarget(result);
        if (!activated) {
          _lastCompletionNote = null;
          _lastAbort = const DownloadMigrationAbort(
            message: '内容已复制，新目录尚未启用，可继续完成切换',
            noticeDetail: '迁移待完成：新目录尚未启用',
          );
        }
      }
      return result;
    } catch (error) {
      _lastCompletionNote = null;
      _lastAbort = _abortFromError(error);
      rethrow;
    } finally {
      var reopened = false;
      try {
        // Failure returns to the old root. A successful activation has already
        // persisted the new root, so init verifies/reopens that root instead.
        if (suspended != null) await suspended.init();
        reopened = true;
      } catch (error) {
        _lastCompletionNote = null;
        _lastAbort = _abortFromError(error);
        rethrow;
      } finally {
        var readsResumed = false;
        try {
          try {
            // Resume passive reads before queue release: a resumed downloader
            // may itself await normal init(). The controlled reopen is finished.
            resumePassiveReads?.call();
            readsResumed = true;
          } finally {
            if (unlock != null) {
              await unlock(activated && reopened && readsResumed);
            }
          }
          if (activated && reopened && readsResumed) {
            await downloadMigrationOnVerifiedMove?.call(from, to);
            await _savePending(null);
          }
        } catch (error) {
          _lastCompletionNote = null;
          _lastAbort = _abortFromError(error);
          rethrow;
        } finally {
          _databaseSuspended = false;
          _activationExpected = false;
          _preparing = false;
          _running = false;
          _stopRequested = false;
          _progress = null;
          _notifyProgressNow();
        }
      }
    }
  }

  Future<DownloadMigrationResult?> _startPrepared({
    required String from,
    required String to,
  }) async {
    // **整条链路唯一的一次源树 stat**：闸门与复制引擎共用它（见下方预扫块）。
    // 必须在两个 try 之外声明 —— runner 在第二个块里调用，也要用它。
    DownloadMigrationScanPlan? prescan;
    Stopwatch? prepareAfterScan;
    try {
      // 每一轮都先清掉上一轮的终态结论：否则"这一轮失败"会沿用上一轮的
      // 完成/中止标签，通知与面板都会说错（MF-3）。
      _lastAbort = null;
      _lastCompletionNote = null;
      // 092 步骤 2：分段计时必须在这里清零 —— **在 seed 之前**。
      //
      // 放在 `migrateDownloadEntries` 里清会让 seed 那一段白测（seed 在 runner
      // 之前跑，清了就只剩闸门）；放在这里，`db` 段才等于"seed + gate"的合计。
      // 引擎本身不清：直接调 `migrateDownloadEntries` 的测试/调用方由自己调
      // `debugResetMigrationTimingProbe`，不自作主张吞掉调用方已记的耗时。
      downloadMigrationTimingProbe.reset();
      // 111：单文件复制分项探针同样每轮清零，否则跨轮累加。
      copyIoProbe.reset();
      // P13：文件级快路径分项探针同样每轮清零。`runFastCopy` 自己也会清，
      // 这里清是为了让「没走快路径」的轮次也不会显示上一轮的残留。
      fastCopyProbe.reset();
      // MF-1：**copy 模式的空间预检必须在任何写目标之前**。
      //
      // ## 这条不变量叫「预检零副作用」
      //
      // 定义：**只要预检判了"不行"，目标目录里就必须一个字节都没多出来**
      // —— 没有目录、没有 `download.db`、没有 `.nomedia`、没有 `.bak-*`。
      // 否则用户看到"空间不足、没有开始"，磁盘上却已经多了一堆东西，
      // 下次重试还得先清现场。
      //
      // **它被违反过一次**：原实现把闸门放在 seed `to/download.db` 之后，
      // 那时目标里已经有库文件了 —— 等于这条预检根本不存在。当时的错误
      // 文案还写着"源与目标都保持原样"，是假话（已改成"没有复制任何文件"）。
      //
      // 所以：**任何"往目标写"的动作都不许挤到这个块之前**，包括
      // `ensureRoot`（建目录）、`applyRoot`（写 `.nomedia`）、seed、
      // 引擎里的 `target.create` 与 `_cleanupPartialArtifacts`。引擎侧对应
      // 的闸门在 `download_directory_migration.dart` 的 copy 分支里，同样
      // 守着这条；两处是同一要求的两个入口，不是重复判定。
      //
      // 这个位置是本函数里最早能读到偏好、又还没碰过目标的点：
      // 下面依次是 seed `to/download.db`、`media.ensureRoot(to)`（建目录）、
      // `media.applyRoot(to)`（写 `.nomedia`），再往后才进引擎。
      // 旧顺序下"拒绝"时目标里已经有 `download.db` / `.nomedia` / 可能还有
      // `.bak-*`，而错误文案当时写着"源与目标都保持原样"——那是假话（这段
      // 文案已同步改成"没有复制任何文件"）。
      //
      // 真机 3 万文件上，这一趟曾经是**两次**全树 stat：闸门自己量一遍
      // （`scannedBytes: null` → 闸门内部重扫），引擎入口再预扫一遍。现在下面
      // 先做一次只读预扫，两处共用（见紧接着的预扫块）。
      // move 模式（存储紧张）不吃额外空间，一次都不跑这条闸。
      //
      // `loadPreferences()` 必须在这里调：`_lowStorageMode` 在应用刚启动时
      // 还是默认 false，不读偏好就可能给 move 模式的用户白跑一趟 copy 闸。
      await loadPreferences();
      // **一次 stat 喂两处**：预扫提前到这里（只读，所以不破上面那条铁律），
      // 闸门吃它的字节、复制引擎吃它的逐文件 sizes —— 旧顺序里闸门自己
      // `scannedBytes: null` 重扫一遍源树，引擎入口再预扫一遍，同一棵树被 stat
      // 两次，而前一趟**不在 `scan=` 计时里**，日志上看不见（3 万文件各 5–11 s）。
      //
      // 只在 copy 模式预扫：move 模式不吃空间、且整目录 rename 必须排在任何
      // 扫描之前（`download_directory_migration.dart` 的整目录快路径注释），
      // 提前扫一遍等于白付 6–19 s。
      //
      // 注入 runner 的单测不预扫：`DownloadMigrationRunner` 的签名不含计划，
      // 而且它用的 `/old` `/new` 这类路径不在磁盘上 —— 预扫只会白跑。
      if (!_lowStorageMode && debugDownloadMigrationRunner == null) {
        prescan = await scanDownloadMigrationSource(
          from: from,
          to: to,
          // 静默开关由 `scanDownloadMigrationSource` 自己判（与引擎同口径）。
          onProgress: (progress) {
            _progress = _keepMonotonic(progress);
            _notifyProgress();
          },
        );
        if (prescan != null) prepareAfterScan = Stopwatch()..start();
      }
      if (_stopRequested) {
        _lastAbort = const DownloadMigrationAbort(
          message: '已停止迁移，未复制或清理源内容',
          noticeDetail: '迁移已停止',
        );
        return null;
      }
      if (!_lowStorageMode &&
          prescan != null &&
          effectiveMigrationSilentProgress() != 1) {
        _progress = DownloadMigrationProgress(
          completed: prescan.scannedFiles,
          total: 0,
          currentEntry: '',
          phase: DownloadMigrationPhase.preparing,
        );
        _notifyProgress();
      }
      if (!_lowStorageMode &&
          !downloadMigrationSourceInsideTarget(from: from, to: to)) {
        final precheck = await checkCopyMigrationSpace(
          from: from,
          to: to,
          // 预扫完整时直接用它的真实字节（闸门不再自己遍历一遍）；
          // 不完整（超 8 s 预算 / 条目读失败）时传 null，让闸门按既有口径
          // 自己重扫 —— 量不出就拒绝，绝不估少。
          scannedBytes: prescan != null && prescan.totalBytesKnown
              ? prescan.totalBytes
              : null,
        );
        LogManager.addLog(
          LogLevel.info,
          'DownloadMigration',
          '迁移前空间预检（写目标之前）：copy 模式 ${precheck.toLogLine}',
        );
        if (!precheck.allowed) {
          _lastAbort = DownloadMigrationAbort(
            message: precheck.errorMessage,
            noticeDetail: precheck.abortNotice,
            precheckRejected: true,
          );
          throw DownloadMigrationException(precheck.errorMessage);
        }
      }
      // 088 复查 P1-1：先用能区分 missing/unreadable 的判定读源库。
      // `null` = 库损坏/无表/打不开；直接返回 null 保留 pending，绝不能把
      // "读不出来"当成"没有记录"继续跑。
      final sourceHasRecords = await sourceDownloadDatabaseHasRecords(from);
      if (sourceHasRecords == null) {
        LogManager.addLog(
          LogLevel.error,
          'DownloadMigration',
          '续跑前置失败：源库无法读取，已中止（from=${p.basename(from)}）',
        );
        _lastAbort = const DownloadMigrationAbort(
          message: '下载记录的前置检查没通过：源 download.db 读不了',
          noticeDetail: '迁移未开始：源下载记录读不了',
        );
        return null;
      }
      final sourceRows =
          sourceHasRecords ? await downloadDatabaseRowCount(from) : null;
      if (sourceHasRecords && sourceRows == null) {
        LogManager.addLog(
          LogLevel.error,
          'DownloadMigration',
          '续跑前置失败：源库行数读取失败，已中止（from=${p.basename(from)}）',
        );
        _lastAbort = const DownloadMigrationAbort(
          message: '下载记录的前置检查没通过：源 download.db 行数读不出',
          noticeDetail: '迁移未开始：下载记录行数读不出',
        );
        return null;
      }

      // 088 步骤 6：入口 5（任务面板续跑）拿不到 BuildContext，不能走 UI 层
      // prelude。这里做一次**无 UI 的库前置**：目标库缺失/比源库旧时先 seed。
      // 失败只写 error 并返回 null —— 调用方保持 pending 不销账，绝不带着
      // "目录搬了、库没搬"的状态继续跑。
      //
      // 088 第三轮：`seeded` 记录本次是否真的**替换过** `to/download.db`
      //（旧库被改名成 `.bak-*`）。只比较 `settings[22]` 不够：设置本来就等于
      // `to` 时活动库仍握着那个旧 inode，`DownloadManager.init()` 会因
      // `_dbFilePath == configuredPath/download.db` 直接返回，不会重开。
      var seeded = false;
      final desiredRoot = _normalizedDownloadRoot(to);
      // 088 第五轮：seed 前关掉的库由它兜底重开。任何提前返回（seed 失败、
      // 设置写回失败、重开失败）都不能把应用留在"无库"状态，所以清空它的
      // 唯一时机是「已经成功 init 过」。
      DownloadManagerLifecycle? seedClosedLifecycle;
      Future<void> reopenAfterSeedFailure() async {
        final lifecycle = seedClosedLifecycle;
        if (lifecycle == null) {
          return;
        }
        seedClosedLifecycle = null;
        try {
          await lifecycle.init();
        } catch (e) {
          LogManager.addLog(
            LogLevel.error,
            'DownloadMigration',
            '续跑前置失败：seed 失败后重开活动库也失败（to='
                '${p.basename(to)}）：$e',
          );
        }
      }

      final targetRows = await downloadDatabaseRowCount(to);
      if (sourceHasRecords &&
          (targetRows == null || targetRows < sourceRows!)) {
        // 088 第五轮：`seedDownloadDatabase` 会把 `to/download.db` **改名**成
        // `.bak-*` 再复制源库。若活动库正开着这个文件，Windows 上 rename 会
        // 失败（共享冲突），Android 上旧 inode 仍被持有、留下孤儿句柄 ——
        // 必须在 seed **之前**先关库，而不是等 seed 之后再 dispose。
        //
        // 只在活动库确实指向 `to` 时关：指向 `from` 或别的根时关库没有收益，
        // 只会多一次无谓的关开窗口。
        final seedLifecycle = downloadManagerLifecycle;
        final closeBeforeSeed = !_databaseSuspended &&
            seedLifecycle != null &&
            desiredRoot.isNotEmpty &&
            _normalizedDownloadRoot(seedLifecycle.path ?? '') == desiredRoot;
        if (closeBeforeSeed) {
          try {
            // `dispose()` 是同步 `void`，不能 `await`；必须在 seed 的 rename 之前完成。
            seedLifecycle.dispose();
            seedClosedLifecycle = seedLifecycle;
          } catch (e) {
            LogManager.addLog(
              LogLevel.error,
              'DownloadMigration',
              '续跑前置失败：seed 前关闭活动库失败，已中止（to='
                  '${p.basename(to)}）：$e',
            );
            _lastAbort = const DownloadMigrationAbort(
              message: '下载记录的前置检查没通过：关闭当前记录库失败',
              noticeDetail: '迁移未开始：关闭下载记录库失败',
            );
            return null;
          }
        }

        try {
          seeded = await seedDownloadDatabase(from: from, to: to);
          if (!seeded) {
            LogManager.addLog(
              LogLevel.error,
              'DownloadMigration',
              '续跑前置失败：目标库未到位，已中止（from=${p.basename(from)} '
                  'to=${p.basename(to)} sourceRows=$sourceRows '
                  'targetRows=${targetRows ?? 'null'}）',
            );
            await reopenAfterSeedFailure();
            _lastAbort = const DownloadMigrationAbort(
              message: '下载记录没有复制到新目录，迁移没有开始',
              noticeDetail: '迁移未开始：下载记录没到位',
            );
            return null;
          }
          LogManager.addLog(
            LogLevel.info,
            'DownloadMigration',
            '续跑前置：已把下载记录补到目标（sourceRows=$sourceRows '
                'targetRows=${targetRows ?? 'null'}）',
          );
        } catch (e) {
          LogManager.addLog(
            LogLevel.error,
            'DownloadMigration',
            '续跑前置失败：复制下载记录异常，已中止（${p.basename(from)} → '
                '${p.basename(to)}）：$e',
          );
          await reopenAfterSeedFailure();
          _lastAbort = const DownloadMigrationAbort(
            message: '复制下载记录到新目录失败，迁移没有开始',
            noticeDetail: '迁移未开始：下载记录复制失败',
          );
          return null;
        }
      }

      // 088 复查 P1-3 的「先写 settings[22] 再搬」已被**撤销**（088 收官）：
      // 用户规则是「搬完才切」。切换下载根只允许发生在「内容搬完 + 库到位」
      // 之后，由调用方（设置页入口、任务面板续跑）按 `databaseSettled` 决定。
      //
      // 这里**只**做「seed 之后把活动库重开到新库」，不碰 settings[22]：
      // - settings[22] 仍等于 to（入口 3/4 上一轮已切、或用户配置本来就指向
      //   to）时，seed 把 `to/download.db` 换了 inode，不重开就继续读旧 inode；
      // - settings[22] 仍等于 from 时，活动库本来就该留在 from —— 迁移期间
      //   列表继续展示旧根的记录，比中途切到一个"文件还没搬完"的根更安全。
      //
      // 副作用（已知、可接受）：整目录 rename 快路径要求 `lifecycle.path == to`，
      // 在「设置尚未切」的首次迁移里会以 `path_not_switched` 中止，退回逐条目
      // 搬运。慢，但不会在内容到位前改动任何生效配置。
      final lifecycle = downloadManagerLifecycle;
      final lifecycleRoot = _normalizedDownloadRoot(lifecycle?.path ?? '');
      final lifecycleRootMismatch = lifecycle != null &&
          lifecycleRoot != desiredRoot &&
          _normalizedDownloadRoot(appdata.settings[22]) == desiredRoot;
      // 「seed 换掉了活动库正握着的那份文件」才需要重开。活动库若还开在
      // 旧根上，seed 动的是 `to/download.db`，与它无关 —— 此时 dispose → init
      // 只会把同一份旧库原地关开一次，白付一次窗口期。
      final seededActiveTarget = seeded && lifecycleRoot == desiredRoot;
      if (!_databaseSuspended &&
          (seededActiveTarget || lifecycleRootMismatch)) {
        if (lifecycle != null) {
          try {
            // `DownloadManagerLifecycle.dispose()` 是同步 `void`（生产实现直接
            // 转发 `DownloadManager.dispose()`），不能 `await`；但它必须在
            // `init()` 之前执行完，且同样在 try 内。
            lifecycle.dispose(); // 让 _dbFilePath 置空，绕过 init 的快速返回
            await lifecycle.init(); // 让活动库指向（并重新打开）目标库
            // 重开成功：seed 前那次关闭已经由这一步兜住，清掉兜底标记。
            seedClosedLifecycle = null;
          } catch (e) {
            LogManager.addLog(
              LogLevel.error,
              'DownloadMigration',
              '库前置：重开活动库失败：$e',
            );
            // 重开失败时活动库句柄状态未知，不再二次 init；只清掉兜底标记。
            seedClosedLifecycle = null;
            _lastAbort = const DownloadMigrationAbort(
              message: '下载记录的前置检查没通过：重新打开记录库失败',
              noticeDetail: '迁移未开始：重开下载记录库失败',
            );
            return null; // 保留 pending，不销账
          }
        }
      }

      _running = true;
    } finally {
      // Only start's outer transaction releases the preparation guard.
    }

    if (_progress?.phase != DownloadMigrationPhase.preparing) {
      _progress = null;
    }
    notifyListeners();

    // 080 复查 should 3：`start` 可能被后台续跑/直接调用，内存里的
    // `_lowStorageMode` 未必等于偏好 —— 已在函数开头（空间预检之前）读过一次，
    // 保证日志里的 `mode` 就是**本次实际**用的模式，这里不再重复读。

    // 取旧记录：优先用内存里的（可能是本次会话刚 load 出来的），
    // 内存没有才回落到 prefs，避免 prefs 的空值把内存中的 pending 覆盖掉。
    var previous = _pending;
    previous ??= await loadPending();
    final prev = previous;
    final inherits =
        prev != null && p.equals(prev.from, from) && p.equals(prev.to, to);
    // 088 复查 P2-2：旧记录可能把 `download.db` 存进失败集合（旧 gate 行为）。
    // 读回时过滤掉，避免 `retryEntries` 非空导致整目录快路径永久失效。
    final inheritedFailed = inherits
        ? _withoutDownloadDatabase(prev.failedEntries)
        : const <String>[];
    final inheritedCleanup = inherits
        ? _withoutDownloadDatabase(prev.cleanupPending)
        : const <String>[];
    final retryEntries =
        inheritedFailed.isNotEmpty ? inheritedFailed.toSet() : null;
    final cleanupEntries =
        inheritedCleanup.isNotEmpty ? inheritedCleanup.toSet() : null;
    final current = PendingDownloadMigration(
      from: from,
      to: to,
      failedEntries: inheritedFailed,
      cleanupPending: inheritedCleanup,
      databasePending: inherits ? prev.databasePending : false,
    );
    // 崩溃安全：开始前就把"待处理集合"落盘。
    await _savePending(current);

    // 080 P1：**先记模式**再谈 errno。
    //
    // 默认模式（`_lowStorageMode == false`）走 `_copyThenCleanUp`，全程
    // `_copyEntity`、一次 rename 都不调 —— 用户看到的"同盘仍复制"是设计，
    // 不是 rename 失败。只有低存储模式才可能产生 EXDEV/EPERM/EACCES。
    final mode = _lowStorageMode ? 'move' : 'copy';
    downloadRenameDiagnostics
      ..reset()
      ..mode = mode;
    LogManager.addLog(
        LogLevel.info, 'DownloadMigration', '开始下载目录迁移：mode=$mode');
    // 080 P2：读相册可见性开关（默认 false = 下载根对系统相册不可见）。
    final media = DownloadMediaVisibility.instance;
    await media.load();
    // 走真实引擎时把预扫计划一并交下去；注入 runner 时退回 7 参签名。
    //
    // 为什么不给 `DownloadMigrationRunner` 加参数：那是 16 处测试闭包共同的
    // 编译契约，为一个内部计划扩签名会让它们全部编译失败。注入 runner 时
    // `prescan` 必定为 null（只在真实引擎下预扫），两条分支行为等价。
    Future<DownloadMigrationResult> runMigration() {
      void onProgress(DownloadMigrationProgress progress) {
        if (prepareAfterScan?.isRunning == true &&
            progress.phase == DownloadMigrationPhase.copying) {
          prepareAfterScan!.stop();
          LogManager.addLog(
            LogLevel.info,
            'DownloadMigration',
            '扫描到复制首帧耗时：${prepareAfterScan.elapsedMilliseconds}ms',
          );
        }
        _progress = _keepMonotonic(progress);
        _notifyProgress();
      }

      final target = _lowStorageMode ? null : cleanupEntries;
      final injected = debugDownloadMigrationRunner;
      if (injected != null) {
        return injected(
          from: from,
          to: to,
          deleteSourceAsWeGo: _lowStorageMode,
          onProgress: onProgress,
          shouldStop: () => _stopRequested,
          retryEntries: retryEntries,
          cleanupEntries: target,
        );
      }
      return migrateDownloadEntries(
        from: from,
        to: to,
        deleteSourceAsWeGo: _lowStorageMode,
        onProgress: onProgress,
        shouldStop: () => _stopRequested,
        retryEntries: retryEntries,
        cleanupEntries: target,
        prescan: prescan,
      );
    }

    // 080 复查 must-fix 2：**复制前**就把目标根隔离掉。
    //
    // M4 没有 M2 的 `matchesSnapshot(to, snapshot)` 约束，提前写 `.nomedia` 是
    // 安全的；等到复制完再写，复制期间目标根已经被 MediaStore 扫过一遍
    // （用户截图里的相册 CPU 就是那段时间起来的）。
    //
    // 首次迁移目标根可能还不存在：先建目录，否则 `hideRoot` 会跳过、标记写晚。
    // 只对**真实 runner** 建目录：注入 runner 的测试用 `/old` `/new` 这种路径，
    // 建目录会在开发机上留下垃圾目录。
    if (debugDownloadMigrationRunner == null) {
      await media.ensureRoot(to);
    }
    // 088 收官修复：`applyRoot` 是这段流程里唯一会碰 MediaStore 的动作，也是
    // 真机事故里"刚 seed 完的 `to/download.db` 消失"的唯一嫌疑点。这里在它
    // **前后各量一次目标库**，把跨越写成可断言的证据，而不是等下一步的 gate
    // 用一句"库未到位"反推。
    //
    // 测量放在 `debugDownloadMigrationRunner` 分支之外：注入 runner 的单测同样
    // 要能覆盖这条断言（否则它只能在真机上验证）。
    downloadMediaGateProbe.reset();
    final rowsBeforeApplyRoot = await downloadDatabaseRowCount(to);
    downloadMediaGateProbe.beforeRows = rowsBeforeApplyRoot;
    if (!await media.hideRoot(to)) {
      LogManager.addLog(LogLevel.warning, 'DownloadMigration',
          '相册隔离未生效（目标根）：${downloadRootLogLabel(to)}');
    }
    final rowsAfterApplyRoot = await downloadDatabaseRowCount(to);
    downloadMediaGateProbe
      ..afterRows = rowsAfterApplyRoot
      ..blocked = lostTargetDatabase(
        beforeRows: rowsBeforeApplyRoot,
        afterRows: rowsAfterApplyRoot,
      );
    if (downloadMediaGateProbe.blocked) {
      // 硬中止：目标库刚才还在、现在没了。继续跑 runner 只会在一个残缺的
      // 目标上搬文件（引擎的 gate 也会拒），而 resume 的价值在于"保留现状"，
      // 所以这里**不**跑 runner、**不**销账，下一次 start 会重新 seed。
      //
      // 日志只打最后两段路径：完整共享存储路径会随反馈导出。
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '迁移前置失败：落相册可见性后目标库丢失，已中止'
            '（fromRoot=${downloadRootLogLabel(from)} '
            'toRoot=${downloadRootLogLabel(to)} '
            'beforeRows=${rowsBeforeApplyRoot ?? 'null'} '
            'afterRows=${rowsAfterApplyRoot ?? 'null'}）',
      );
      _progress = null;
      _lastAbort = const DownloadMigrationAbort(
        message: '写入目标目录的相册可见性后目标下载记录丢失，迁移已中止',
        noticeDetail: '迁移已中止：目标下载记录丢失',
      );
      // 107：终态必须立即通知并取消挂起的合并定时器（否则面板晚 15 ms 才消失，且在 dispose 后可能再发一次）。
      return null;
    }

    try {
      if (prepareAfterScan != null) {
        LogManager.addLog(
          LogLevel.info,
          'DownloadMigration',
          '扫描后准备耗时：${prepareAfterScan.elapsedMilliseconds}ms',
        );
      }
      final result = await runMigration();
      // 只有旧目录**确认空了且没有任何失败**才销账；否则保留记录供下次继续。
      // 必须把 `to` 传进去：目标在源目录内部时，"通往目标的路径"会永远留在
      // 源目录里，不排除它就永远判不出"搬完了"。
      //
      // ⚠️ 三态：`unknown`（SD 卡拔出/权限丢失/空路径）**不能**当空。
      final state = await downloadEntriesState(from, to: to);
      // 080 复查（阻断）：只有"旧根确认空了 + 没有任何失败"才算源已清干净。
      // 失败/停止/unknown 时源根**仍有文件**，此时绝不能删旧根的 MediaStore 行
      // —— 那会让相册丢图（文件还在、索引没了）。
      // 088 步骤 7：销账必须同时满足「源目录空 + 无失败 + 目标库到位」。
      // 库侧只用 gate 写进结果里的 `databaseSettled`，**不**在 controller 里
      // 再读一次 `to/download.db`：两次读取之间库可能被写，会出现
      // "gate 说落后、controller 说没问题"的自相矛盾。
      final sourceSettled = state == DownloadEntriesState.empty &&
          !result.stopped &&
          result.failures.isEmpty &&
          result.failedNames.isEmpty &&
          result.databaseSettled;
      // MF-3：终态结论必须在 `finally` 的 `_notifyProgressNow()` **之前**落定
      // —— 任务壳就是在那次通知里 `finish()` 并把结论写进通知的。
      if (sourceSettled) {
        _lastCompletionNote = result.completionCaveatBrief;
      } else {
        _lastCompletionNote = null;
        _lastAbort = DownloadMigrationAbort(
          message: result.failures.isEmpty
              ? '迁移未完成：旧目录里还有内容，或下载记录没到位'
              : '迁移未完成：${result.failures.length} 项失败',
          noticeDetail: result.failures.isEmpty
              ? '迁移未完成：还有内容或下载记录没到位'
              : '迁移未完成，${result.failures.length} 项失败',
        );
      }
      if (sourceSettled) {
        if (_activationExpected) {
          await retainPendingRootSwitch(from: from, to: to);
        } else {
          await _savePending(null);
        }
      } else {
        await _savePending(PendingDownloadMigration(
          from: from,
          to: to,
          failedEntries: _withoutDownloadDatabase(result.failedNames),
          // 复查 S5：低存储模式不产出 `cleanupPendingNames`（见
          // `_moveEntryByEntry`），这里显式写空，避免把上一轮默认模式留下的
          // 待清理集合错带进低存储重试。
          cleanupPending: _lowStorageMode
              ? const <String>[]
              : _withoutDownloadDatabase(result.cleanupPendingNames),
          databasePending: !result.databaseSettled,
        ));
      }
      // 080 复查 must-fix 2：复制完成后**再落一次**相册可见性。
      // - 不可见模式：标记在复制前已写好，这里幂等，并补删复制期间被新索引的行；
      // - 可见模式：复制前目标根还是空的，这里才会真正批量 `scanFile`。
      if (!await media.applyRoot(to)) {
        LogManager.addLog(LogLevel.warning, 'DownloadMigration',
            '相册可见性未生效（目标根）：${p.basename(to)}');
      }
      // 080 复查 must-fix 3 + 阻断修复：源根确认清干净才通知 MediaStore 忘掉旧根。
      //
      // 判据与"销账"完全一致（`sourceSettled`）：失败/停止/`unknown` 时源根还有
      // 文件，删掉它们的 MediaStore 行就是"相册丢图"——文件还在、索引没了。
      if (sourceSettled) {
        await media.forgetRoot(from);
      } else {
        LogManager.addLog(LogLevel.warning, 'DownloadMigration',
            '旧根仍有内容或本次有失败，跳过相册旧记录清理：${p.basename(from)}');
      }
      // 080 P1：迁移结束汇总。默认模式不写任何"rename 失败"字样。
      //
      // 092 步骤 2：末尾追加分段耗时（`；耗时 scan=… copy=… verify=…(n=…)
      // cleanup=… db=…`），位在失败项之前 —— 失败项是"结论"，耗时是"过程"，
      // 结论更该靠近行尾被人一眼看到。
      LogManager.addLog(
          LogLevel.info,
          'DownloadMigration',
          '下载目录迁移结束：${downloadRenameDiagnostics.summary}'
              '${downloadMigrationTimingProbe.suffix}'
              // 103 壳侧实验标识（UI 合并 + report 探针）。由 migration_task.dart
              // 反向注册，避免 controller ↔ migration_task 的循环 import。
              // 未注册 / 未开启时为空串 ⇒ 生产日志逐字不变。
              '${migrationTaskExperimentSuffix?.call() ?? ''}'
              // 124：测试开关标识（默认关闭时为空串 ⇒ 生产日志逐字不变）。
              '${kCopyKeepSourceEnabled ? ' keepSource=1' : ''}'
              '${result.failures.isEmpty ? '' : '；失败 ${result.failures.length} 项：'
                  '${result.failures.take(5).join(' | ')}'
                  '${result.failures.length > 5 ? ' …' : ''}'}');
      return result;
    } catch (e) {
      // 外层异常（参数非法、目标建不出来、源列举失败等）**不在**条目级
      // try 里，`migrateDownloadEntries` 不会把它转成 `result.failures`。
      // 这里必须保留原 pending（含旧失败集合）并 rethrow，绝不能清记录：
      // 清了用户就再也看不到"还有一次迁移没做完"。
      //
      // MF-3：同时把"这一轮没完成"写进 `_lastAbort`，否则任务壳只会看到
      // `isRunning == false`，把预检拒绝/任何异常都当成"迁移完成"推通知。
      // 预检拒绝在更早的位置已经写过（带 `precheckRejected` 与空间数字），
      // 这里不要用一句笼统的话把它覆盖掉。
      _lastAbort ??= _abortFromError(e);
      _lastCompletionNote = null;
      await _savePending(previous);
      rethrow;
    } finally {
      // The outer transaction owns the final notification: activation and
      // writer release must finish before the UI announces completion.
    }
  }
}
