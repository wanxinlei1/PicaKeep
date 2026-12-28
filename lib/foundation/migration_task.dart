/// 迁移任务壳（074 §4 P2）。
///
/// ## 只抽什么
///
/// 只抽 **调度 + 上报 + Checkpoint**（064 §9.3）：
/// - 一条任务的当前状态（[MigrationTaskHandle]）；
/// - 统一进度模型（[MigrationProgress]）；
/// - 单例控制器（[MigrationTaskController.instance]）与 M4 adapter 注册。
///
/// ## 明确**不**抽什么
///
/// - **单条执行体**（`_moveEntity` / `_copyEntity`）仍在各链路自己文件里；
/// - **校验强度**（Pixiv SHA-256 vs 漫画 staging 后缀）各链路自己定；
/// - **根模型**与**并发模型**不进壳；
/// - **共享 stage 枚举**不定义：`stage` 就是一个 `String`，M2 的六阶段与
///   漫画 `DownloadMigrationPhase` 各自保留，壳不收敛；
/// - `shouldStop` 的具体实现各链路自持。
///
/// 壳**只管调度与上报，不碰文件**。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/log.dart';
import 'speed_sampler.dart';
import 'package:picakeep/base.dart' show appdata;

/// 漫画换下载目录（M4）在壳里的链路标识。
const String kDownloadMigrationTaskKind = 'download_directory_move';

/// 103 实验开关：关闭壳的 `report()`（保留 controller 通知与对象构造）。
///
/// 目的：拆开 098 的 −1,942 ms —— `report()` 里有 2 s 滑窗速度计算 + 又一次
/// `notifyListeners()`，随后触发 `AnimatedBuilder` 整块重建。
/// 未传 / 非 `1` ⇒ `false`，生产逐字不变。
const bool kSilentTaskReport =
    String.fromEnvironment('PICA_TASK_REPORT_OFF', defaultValue: '') == '1';

/// 进度的计量单位（064 §10 R10）。
///
/// 四选一是**显式**的：`items` 表示"第几项 / 共几项"，`files` 表示"多少个
/// 文件"，`bytes` 表示字节，`stages` 表示"第几个阶段 / 共几个阶段"。不允许用
/// 平滑伪造 `bytes`。
///
/// `files` 是 M4（下载目录迁移）专用：迁移引擎的 `total` 已统一成**文件数**
/// （快路径与条目级路径同口径），文案必须写「N 个文件」而不是「N 项」——
/// 3 万文件的库上把文件数说成"项"会差一个数量级。
enum MigrationUnit { items, files, bytes, stages }

/// 只有有限正数才是有效速度；NaN/Inf/0 一律视为"未知"。
double? _positiveFiniteSpeed(double? value) =>
    value != null && value.isFinite && value > 0 ? value : null;

/// 一次任务的统一进度快照。
@immutable
class MigrationProgress {
  const MigrationProgress({
    required this.stage,
    this.completed = 0,
    this.total = 0,
    this.currentEntry = '',
    this.unit = MigrationUnit.items,
    this.processedBytes = 0,
    this.totalBytes = 0,
    this.bytesPerSecond,
    double? lastKnownBytesPerSecond,
    this.eta,
    this.currentEntryBytes = 0,
    this.currentEntryTotalBytes = 0,
    this.overallFraction,
  }) : lastKnownBytesPerSecond = lastKnownBytesPerSecond ?? bytesPerSecond;

  /// 当前阶段。**由各链路自定的字符串**（如 `preparing` / `copy` / `published`
  /// 或 `copying` / `cleaningUp`），壳不做枚举收敛。
  final String stage;

  /// 当前阶段内已完成的数量。
  final int completed;

  /// 当前阶段内总数；`<= 0` 表示"还不知道总数"。
  final int total;

  /// 正在处理的条目名（可为空）。
  final String currentEntry;

  final MigrationUnit unit;

  /// 任务累计已写字节（链路保证单调不减）。
  final int processedBytes;

  /// 任务总字节；`<= 0` 表示未知。
  final int totalBytes;

  /// 壳用 2 秒滑动窗口 + 指数平滑计算的速度；`null` = 未知/为 0/统计阶段。
  final double? bytesPerSecond;

  /// 最近一次有效速度（冻结值）。
  ///
  /// 清理/发布阶段不再有字节流动，`bytesPerSecond` 可能被壳清空；速度槽位
  /// 仍应显示**上一次真实速度**，而不是换成一句「正在收尾」。构造时若只给
  /// 了 [bytesPerSecond]，它自动成为冻结值；新任务重新构造即自然清空。
  final double? lastKnownBytesPerSecond;

  /// 壳计算的剩余时间；`null` = 未知/统计阶段。
  final Duration? eta;

  /// 是否还在"统计阶段"：此时一个字节都还没流动，速度和剩余时间都是
  /// **未知**而不是 0，展示上要给"统计中"而不是"0 B/s"或"0 秒"。
  ///
  /// 判据刻意放在进度模型上，让壳（算速率）与视图（写文案）用同一套口径：
  /// - 链路显式声明的 `scanning`（M2/M3/M4 的迁移前预扫）；
  /// - 或总量与已处理量都还是 0（刚 begin、首帧还没测出字节）。
  bool get isCollectingStats =>
      stage == 'scanning' || (totalBytes == 0 && processedBytes == 0);

  /// 当前文件已写字节。
  final int currentEntryBytes;

  /// 当前文件总字节（用户口径的 `totalEntryBytes`）。
  final int currentEntryTotalBytes;

  /// 链路给出的"阶段 + 字节"组合进度；`null` = 由 [unit] 决定。
  final double? overallFraction;

  /// 0..1；总数未知时是 `null`（**不得**伪造成 0）。
  double? get fraction {
    if (total <= 0) {
      return null;
    }
    return (completed / total).clamp(0.0, 1.0);
  }

  /// 任务级字节进度；总字节未知时为 `null`。
  double? get byteFraction =>
      totalBytes <= 0 ? null : (processedBytes / totalBytes).clamp(0.0, 1.0);

  /// 剩余条目数 = `total - completed`，clamp 到 `0..total`。
  ///
  /// 语义照 TwinTrack `TransferSnapshot.remainingEntries`：已经处理过的条目
  /// （含跳过与失败）都算"完成"，不减会在有跳过项时算出负数（真机出现过 -6）。
  ///
  /// `total <= 0`（总数未知）返回 **0**，调用方必须结合 [total] 判断"未知"，
  /// 不能把这里的 0 当成"已经搬完"。
  int get remainingItems {
    if (total <= 0) return 0;
    return (total - completed).clamp(0, total);
  }

  /// 剩余字节 = `totalBytes - (processedBytes + currentEntryBytes)`，clamp。
  ///
  /// 必须带上在飞字节 [currentEntryBytes]：M4 的 `processedBytes` 只在条目
  /// **完成时**累加，搬一个 69 MB 的大条目期间它一动不动；与
  /// `DownloadMigrationProgress.fraction`（109b）保持同一口径。
  ///
  /// `totalBytes <= 0`（总量未知）返回 **0**，调用方须结合 [totalBytes] 判断
  /// "未知"，不能写成"剩余 0 B"。
  int get remainingBytes {
    if (totalBytes <= 0) return 0;
    final done = processedBytes + currentEntryBytes;
    return (totalBytes - done).clamp(0, totalBytes);
  }

  /// 唯一显示规则：
  /// 1) `overallFraction` 优先（M2 阶段权重 + 字节、M4 0.9/0.1）；
  /// 2) `unit == bytes` → [byteFraction]；
  /// 3) `unit == items/stages` → [fraction]；
  /// 4) 结果为 `null` → 不确定态（`value:null`）。
  double? get displayFraction {
    if (stage == 'done') return 1.0; // 收尾必须 100%，不能停在 rebased 的 0.99
    if (overallFraction != null) {
      return overallFraction!.clamp(0.0, 1.0);
    }
    return unit == MigrationUnit.bytes ? byteFraction : fraction;
  }

  /// 只替换速度/ETA；`null` 表示"未知"，用于显式清空（`copyWith` 的 `??`
  /// 无法清空 nullable 字段）。
  ///
  /// [lastKnownBytesPerSecond] 用于跨 `report()` 传递冻结值：控制器每次收到
  /// 的是链路新建的快照，本身不携带上一帧的历史；不显式传入就会在清理阶段
  /// 丢掉最后一次速度。未传时优先保留本对象已有的冻结值。
  MigrationProgress withRates({
    double? bytesPerSecond,
    Duration? eta,
    double? lastKnownBytesPerSecond,
  }) {
    final frozen = _positiveFiniteSpeed(lastKnownBytesPerSecond) ??
        _positiveFiniteSpeed(this.lastKnownBytesPerSecond) ??
        _positiveFiniteSpeed(bytesPerSecond);
    return MigrationProgress(
      stage: stage,
      completed: completed,
      total: total,
      currentEntry: currentEntry,
      unit: unit,
      processedBytes: processedBytes,
      totalBytes: totalBytes,
      bytesPerSecond: bytesPerSecond,
      lastKnownBytesPerSecond: frozen,
      eta: eta,
      currentEntryBytes: currentEntryBytes,
      currentEntryTotalBytes: currentEntryTotalBytes,
      overallFraction: overallFraction,
    );
  }

  MigrationProgress copyWith({
    String? stage,
    int? completed,
    int? total,
    String? currentEntry,
    MigrationUnit? unit,
    int? processedBytes,
    int? totalBytes,
    int? currentEntryBytes,
    int? currentEntryTotalBytes,
    double? overallFraction,
  }) =>
      MigrationProgress(
        stage: stage ?? this.stage,
        completed: completed ?? this.completed,
        total: total ?? this.total,
        currentEntry: currentEntry ?? this.currentEntry,
        unit: unit ?? this.unit,
        processedBytes: processedBytes ?? this.processedBytes,
        totalBytes: totalBytes ?? this.totalBytes,
        // 速率/ETA **原样保留**：copyWith 不接受它们，也就不能静默清空；
        // 需要清空/替换时走 [withRates]。
        bytesPerSecond: bytesPerSecond,
        lastKnownBytesPerSecond: lastKnownBytesPerSecond,
        eta: eta,
        currentEntryBytes: currentEntryBytes ?? this.currentEntryBytes,
        currentEntryTotalBytes:
            currentEntryTotalBytes ?? this.currentEntryTotalBytes,
        overallFraction: overallFraction ?? this.overallFraction,
      );

  @override
  String toString() => 'MigrationProgress($stage $completed/$total $unit'
      '${currentEntry.isEmpty ? '' : ' $currentEntry'}'
      '${totalBytes > 0 ? ' $processedBytes/$totalBytes B' : ''})';
}

/// 一条已开始（或刚结束）的迁移任务的句柄。
///
/// 句柄本身是值对象：`report` / `finish` / `fail` 都转发给控制器，由控制器
/// 决定"这条任务还是不是当前任务"（ID 不匹配的上报直接丢弃，避免上一轮的
/// 异步回调污染下一轮）。
class MigrationTaskHandle {
  MigrationTaskHandle._(
    this._owner, {
    required this.id,
    required this.kind,
    required this.source,
    required this.target,
    required this.startedAt,
    required this.unit,
  });

  final MigrationTaskController _owner;

  /// 全局唯一（单例内自增），不是持久化 ID。
  final String id;

  /// 链路标识（`pixiv_legacy_move` / `pixiv_root_move` / `pixiv_batch` /
  /// `download_directory_move`）。
  final String kind;

  final String source;
  final String target;
  final DateTime startedAt;
  final MigrationUnit unit;

  /// 这条任务是否仍是控制器的当前任务。
  bool get isRunning => _owner.current?.id == id;

  /// 上报一次进度。总数未知时 `total` 传 0，不要编造。
  void report({
    required String stage,
    int? completed,
    int? total,
    String? currentEntry,
    MigrationUnit? unit,
    int? processedBytes,
    int? totalBytes,
    int? currentEntryBytes,
    int? currentEntryTotalBytes,
    double? overallFraction,
  }) {
    _owner.report(
      id,
      MigrationProgress(
        stage: stage,
        completed: completed ?? 0,
        total: total ?? 0,
        currentEntry: currentEntry ?? '',
        unit: unit ?? this.unit,
        processedBytes: processedBytes ?? 0,
        totalBytes: totalBytes ?? 0,
        currentEntryBytes: currentEntryBytes ?? 0,
        currentEntryTotalBytes: currentEntryTotalBytes ?? 0,
        overallFraction: overallFraction,
      ),
    );
  }

  /// 只推进阶段，保留上一次的 `completed` / `total` / `unit`。
  ///
  /// 用于"journal 阶段变了但条数没变"的场景（M3 的 transfer 阶段）。
  void advance(String stage) => _owner.reportStage(id, stage);

  /// 结束任务。[failures] 供 M1 的失败集合透出（壳只存不解释）。
  ///
  /// [completed] 为 false 表示"这一轮**没有**完成"（预检拒绝 / 中途失败 /
  /// 内容没搬完）：阶段必须落成 `failed` 而不是 `done`，否则通知栏会说
  /// "迁移完成"（MF-3）。[detail] 是终态的一句话（进通知详情），不传则用默认文案。
  void finish({
    List<String>? failures,
    bool completed = true,
    String? detail,
  }) =>
      _owner.finish(
        id,
        failures: failures,
        completed: completed,
        detail: detail,
      );

  /// 失败结束（异常仍应由调用方继续抛出，壳不吞）。
  void fail(Object error) => _owner.fail(id, error);
}

/// 各链路自己实现的"未完成任务"查询与续跑入口。
///
/// 壳只持有它们，不知道任何文件系统细节。
abstract class MigrationCheckpoint {
  /// 与 [MigrationTaskHandle.kind] 同口径。
  String get kind;

  /// 当前是否还有未完成的迁移。
  Future<bool> hasPending();

  /// 续跑。具体做什么由各链路决定。
  Future<void> resume();
}

/// 迁移任务单例壳（`ChangeNotifier`，页面可订阅）。
///
/// **单任务**：同一时刻只有一条当前任务（迁移本身是重的 IO，并发跑两条只会
/// 互相抢盘）。M4 通过 adapter 注册进来，不新建第二套生命周期，也不改
/// `DownloadMigrationController` 主体。
class MigrationTaskController extends ChangeNotifier {
  MigrationTaskController._() {
    _attachDownloadMigrationAdapter();
    // 103：把壳侧实验标识（UI 合并周期 + report 探针）反向注册给 controller，
    // 让「下载目录迁移结束」那行能带上它们；未开启时返回空串，生产逐字不变。
    migrationTaskExperimentSuffix =
        () => '$uiCoalesceExperimentSuffix$reportProbeSuffix';
  }

  static final MigrationTaskController instance = MigrationTaskController._();

  /// 速度窗口的时钟 seam；测试用可变时钟推进，生产不写它。
  @visibleForTesting
  static DateTime Function() debugClock = DateTime.now;

  MigrationTaskHandle? _current;
  MigrationProgress? _progress;
  Object? _error;
  List<String> _failures = const <String>[];
  Future<void>? _activeFuture;
  int _nextSequence = 0;
  MigrationTaskHandle? _downloadAdapterHandle;

  /// 终态的一句话（进通知详情）；`null` = 用默认文案。
  ///
  /// MF-3：通知要能区分「迁移完成」与「空间不足已中止」，也要能带上
  /// `completionCaveat`（旧目录仍保留 download.db）。这三种话以前没有地方存，
  /// 于是通知只能一律说"完成"。
  String? _terminalDetail;

  /// 最近一次终态的补充说明；`null` = 没有（用默认文案）。
  String? get terminalDetail => _terminalDetail;

  final Map<String, MigrationCheckpoint> _checkpoints =
      <String, MigrationCheckpoint>{};

  // ---------------------------------------------------------------------------
  // 103 插桩：量出 report() 每一段到底花多少
  // ---------------------------------------------------------------------------
  //
  // 目的：103 组 2 已证明「整个 report() 关掉」省 1,004 ms，但三次「减少通知」
  // 的实验（099 降频 / 102 controller 合并 / 103 UI 合并）全部无效。
  // 说明开销在 report() 内部的算术与对象构造，不在通知。
  //
  // 这里把 report() 拆成四段分别计时（仅在 `PICA_REPORT_PROBE=1` 时累计，
  // 生产不增加任何计时开销），迁移结束打一行汇总。
  static const bool kReportProbeEnabled =
      String.fromEnvironment('PICA_REPORT_PROBE', defaultValue: '') == '1';

  /// 四段累计耗时（微秒）与调用次数。
  @visibleForTesting
  int probeRecordUs = 0;
  @visibleForTesting
  int probeSpeedUs = 0;
  @visibleForTesting
  int probeEtaUs = 0;
  @visibleForTesting
  int probeNotifyUs = 0;
  @visibleForTesting
  int probeCalls = 0;

  /// 探针汇总（仅 `PICA_REPORT_PROBE=1` 非空）。
  String get reportProbeSuffix {
    if (!kReportProbeEnabled || probeCalls == 0) return '';
    int ms(int us) => us ~/ 1000;
    return ' reportProbe(n=$probeCalls'
        ' record=${ms(probeRecordUs)}ms'
        ' speed=${ms(probeSpeedUs)}ms'
        ' eta=${ms(probeEtaUs)}ms'
        ' notify=${ms(probeNotifyUs)}ms)';
  }

  @visibleForTesting
  void resetReportProbe() {
    probeRecordUs = 0;
    probeSpeedUs = 0;
    probeEtaUs = 0;
    probeNotifyUs = 0;
    probeCalls = 0;
  }

  /// 当前任务；没有则为 `null`。
  MigrationTaskHandle? get current => _current;

  /// 最近一次上报的进度（任务结束后保留最后一份，便于页面收尾展示）。
  MigrationProgress? get progress => _progress;

  bool get isRunning => _current != null;

  /// 最近一次失败（`null` 表示没失败）。
  Object? get error => _error;

  /// 最近一次结束时的失败集合（M1 的 `failures` 透出口）。
  List<String> get failures => _failures;

  /// 壳持有的任务 future（"任务归壳持有"的落点；页面离开不会取消它）。
  Future<void>? get activeFuture => _activeFuture;

  /// 开始一条任务。已有任务时直接替换当前任务（迁移是显式操作，后者优先）。
  MigrationTaskHandle begin({
    required String kind,
    String source = '',
    String target = '',
    int total = 0,
    MigrationUnit unit = MigrationUnit.items,
  }) {
    final handle = MigrationTaskHandle._(
      this,
      id: '$kind#${_nextSequence++}',
      kind: kind,
      source: source,
      target: target,
      startedAt: DateTime.now(),
      unit: unit,
    );
    _current = handle;
    _error = null;
    _failures = const <String>[];
    _terminalDetail = null;
    // 133：**必须**连采样器一起重置。132 把速度从「本地滑动窗口」换成
    // `_speedSampler`，而它是挂在单例上的字段：不清它，新任务首帧就会带着
    // 上一轮的平滑值，直到下一次重算才掉下来。
    _resetSpeedSampling();
    _progress = MigrationProgress(stage: 'start', total: total, unit: unit);
    notifyListeners();
    return handle;
  }

  /// 跑一条由壳持有 future 的任务。
  ///
  /// [body] 负责真正的搬迁（壳不碰文件）；页面可以只 `unawaited` 地启动它，
  /// 离开页面后任务与进度上报都不受影响。
  Future<T> run<T>({
    required String kind,
    String source = '',
    String target = '',
    int total = 0,
    MigrationUnit unit = MigrationUnit.items,
    required Future<T> Function(MigrationTaskHandle handle) body,
  }) {
    final handle = begin(
      kind: kind,
      source: source,
      target: target,
      total: total,
      unit: unit,
    );
    final future = _run(handle, body);
    _activeFuture = future.then<void>((_) {}, onError: (Object _) {});
    return future;
  }

  Future<T> _run<T>(
    MigrationTaskHandle handle,
    Future<T> Function(MigrationTaskHandle handle) body,
  ) async {
    try {
      final result = await body(handle);
      finish(handle.id);
      return result;
    } catch (error) {
      fail(handle.id, error);
      rethrow;
    }
  }

  /// 上报进度；ID 不是当前任务时**静默丢弃**。
  void report(String id, MigrationProgress progress) {
    if (_current?.id != id) {
      return;
    }
    // 链路每次上报都是**新对象**，冻结速度不会自己跟过来；先在替换 `_progress`
    // 之前取出，下面每个分支都显式写回。清理阶段因此仍能显示最后一次真实
    // 速度，而不是被阶段话术覆盖。
    final previousKnownSpeed = _progress?.lastKnownBytesPerSecond;
    if (progress.isCollectingStats) {
      // 统计阶段一条字节都没动：这里既没有速度也没有剩余时间。显式给
      // `null`（而不是 0 B/s），视图据此写"统计中" —— 写 0 是假话，写
      // "计算中"又暗示马上就算得出来，而统计可能要跑好几分钟。
      //
      // 同时清掉采样状态：统计阶段结束后的第一个速度应当是干净的重算值，
      // 不能被之前残留的数值拖慢。`_lastCumulativeBytes` 也一起清，否则预扫
      // 回来后的第一帧会把"预扫期间没报字节"的缺口算成一次巨大增量。
      _resetSpeedSampling();
      _progress = progress.withRates(
        bytesPerSecond: null,
        eta: null,
        lastKnownBytesPerSecond: previousKnownSpeed,
      );
    } else if (progress.processedBytes > 0 || progress.totalBytes > 0) {
      probeCalls++;
      final sw = kReportProbeEnabled ? (Stopwatch()..start()) : null;
      // 126：速度采样必须含**在飞字节**。processedBytes 只在条目完成时累加，
      // 一个大条目搬几十秒期间它一动不动 ⇒ 采样窗口里没有新样本 ⇒ 面板长时间显示
      // 「速度计算中」。加上 currentEntryBytes（当前文件已写）就是连续值。
      // 132：按 **增量** 喂 TwinTrack 的采样器（`SpeedSampler.add(delta)`）。
      //
      // 上游是写入侧直接 `_account(delta)`；壳层拿到的是累积值，这里差分一次。
      // 累积值在多 worker 下可能回退，用「只在变大时喂」夹住 ——
      // 采样器本身只接受正增量，回退帧等价于「这一帧没进展」。
      //
      // 129 复查（must-fix 3）：基线必须用 `max(previous, cumulative)`。
      // 只写 `cumulative` 时，回退帧会把基线降到低值，下一帧即便只是回到
      // 原来的高度，差额也会被当成**新写入**再来一遍 ⇒ 速度虚高（且样本
      // 里凭空多出一份不存在的字节）。回退帧不喂增量，也不降低基线。
      final cumulative = progress.processedBytes + progress.currentEntryBytes;
      final previous = _lastCumulativeBytes;
      if (previous == null) {
        _lastCumulativeBytes = cumulative;
        // 首个带字节的帧只立时间基准（对应旧实现"第一个样本只记累积值"）。
        // 没有它，第一个增量样本的跨度恒为 0，速度要等到第三个上报帧才出现。
        _speedSampler.markStart();
      } else {
        _lastCumulativeBytes = math.max(previous, cumulative);
        // 只有「真的超过了历史最高累积值」才是新写入的字节。
        if (cumulative > previous) {
          _speedSampler.add(cumulative - previous);
        }
      }
      if (sw != null) {
        probeRecordUs += sw.elapsedMicroseconds;
        sw.reset();
      }
      final speed = _speedSampler.bytesPerSecond <= 0
          ? null
          : _speedSampler.bytesPerSecond;
      if (sw != null) {
        probeSpeedUs += sw.elapsedMicroseconds;
        sw.reset();
      }
      _progress = progress.withRates(
        bytesPerSecond: speed,
        eta: _etaFor(progress.processedBytes, progress.totalBytes, speed),
        lastKnownBytesPerSecond: speed ?? previousKnownSpeed,
      );
      if (sw != null) {
        probeEtaUs += sw.elapsedMicroseconds;
        sw.reset();
      }
      _notifyCoalesced();
      if (sw != null) {
        probeNotifyUs += sw.elapsedMicroseconds;
      }
    } else {
      // 阶段切换 / 总量未知且没有字节：显式清掉旧速率，不能靠 copyWith 的 ??。
      // 冻结值仍保留：若这是清理阶段，速度槽位要继续显示最后一次真实速度。
      _progress = progress.withRates(
        bytesPerSecond: null,
        eta: null,
        lastKnownBytesPerSecond: previousKnownSpeed,
      );
    }
    _notifyCoalesced();
  }

  // ---------------------------------------------------------------------------
  // 103 · 壳的 UI 通知合并
  // ---------------------------------------------------------------------------
  //
  // 实测（103 组 2）：把 `report()` 整体关掉，copy 5,144 → 4,140 ms（−1,004 ms，
  // 两轮差 2 ms）。但 102 证明「只合并 controller 的 notifyListeners」无效 ——
  // 因为真正触发 `AnimatedBuilder` 重建的是**这里**这一次 `notifyListeners()`。
  //
  // 做法与 TwinTrack 一致（`transfer_task.dart:60-65 / :204-207`）：
  // 写入侧只置脏，由一个周期定时器批量刷；区别是 PicaKeep 的 UI 直接监听
  // 本 ChangeNotifier，所以定时器里调 `notifyListeners()` 即等价于「换快照」。
  //
  // `--dart-define=PICA_UI_COALESCE_MS=<n>` 可覆盖；传 0 关闭合并（逐次直发）。

  /// 默认合并周期 **50 ms**（P13 从 15 ms 翻默认）。
  ///
  /// 103 曾把 15 ms 作为生产默认：把整条 UI 通知链关掉时 copy 5,629 → 4,140
  /// ms（−1,004 ms），15 ms 合并回收了 939 ms。TwinTrack 在 1.4 GB / 5,816
  /// 文件上又实测 15 → 50 ms 可再省约 2.5 s：15 ms 相当于每个 16.7 ms 的
  /// 帧都可能触发一次整块 rebuild，而 50 ms（20 Hz）对进度条足够，且把
  /// rebuild 次数压到 1/3。
  ///
  /// 为什么不是更小：8 ms 比帧还快，多出的 tick 不会多画一帧；33 ms 会掉到
  /// 30 fps；50 ms 对“看进度”仍是无感的量级。
  static const int kUiCoalesceMsDefault = 50;

  static const int _kUiCoalesceMsDefine = int.fromEnvironment(
    'PICA_UI_COALESCE_MS',
    defaultValue: kUiCoalesceMsDefault,
  );

  /// 单测 seam：非 null 时覆盖合并周期（毫秒）。`0` = 关闭合并（逐次直发）。
  ///
  /// 单测需要「`report()` 之后立刻能看到新进度」，而合并会把通知推迟到定时器；
  /// 因此受影响用例在 `setUp` 里把它设为 0，保持确定性。生产不写它。
  @visibleForTesting
  static int? debugUiCoalesceMsOverride;

  /// 生效的合并周期（毫秒）；`<= 0` 表示不合并。
  static int get uiCoalesceMs {
    final override = debugUiCoalesceMsOverride;
    if (override != null) {
      return override > 0 ? override : 0;
    }
    return _kUiCoalesceMsDefine > 0 ? _kUiCoalesceMsDefine : 0;
  }

  /// 本次构建的合并标识：**仅非默认值**时非空（默认 15 ms 时日志逐字不变）。
  static String get uiCoalesceExperimentSuffix =>
      uiCoalesceMs == kUiCoalesceMsDefault
          ? ''
          : ' uiCoalesce=${uiCoalesceMs}ms';

  bool _uiDirty = false;
  Timer? _uiTimer;

  /// 单测 seam：真正调用 `notifyListeners()` 的次数。
  @visibleForTesting
  int debugUiNotifyCount = 0;

  /// 单测 seam：当前是否还有**挂起的**合并定时器。
  ///
  /// 这是「定时器泄漏」的唯一可观测判据：一次性定时器在回调里先 `_uiTimer = null`，
  /// 所以刷完之后这里必须是 `false`；如果哪天有人改回 `Timer.periodic`（且忘了清），
  /// 定时器会永久挂着 → 这里恒 `true`。
  ///
  /// 注意：**只靠「通知次数」抓不到这个退化** —— `Timer.periodic` 的回调里有
  /// `if (!_uiDirty) return`，空闲时不会多发通知，但会每秒空转 66 次。
  @visibleForTesting
  bool get debugUiTimerActive => _uiTimer != null;

  void _notifyCoalesced() {
    final ms = uiCoalesceMs;
    if (ms <= 0) {
      debugUiNotifyCount++;
      notifyListeners();
      return;
    }
    _uiDirty = true;
    // **一次性自续约**，不是 `Timer.periodic`。
    //
    // `Timer.periodic` 会在没有进度上报时也每 ms 醒一次；而
    // `MigrationTaskController.instance` 是单例、`dispose()` 全项目没有调用点，
    // 于是那个周期定时器会**永久存在**（每秒 66 次唤醒，一辈子）。
    // 现在它藏在开关后面，一旦翻默认就是生产事故。
    //
    // 一次性定时器的语义完全相同（ms 后刷一次脏值），但**没有上报就没有定时器**，
    // 空闲时零唤醒。
    _uiTimer ??= Timer(Duration(milliseconds: ms), () {
      _uiTimer = null; // 先清：下一次 report 才会重新约，否则永远只刷一次
      if (!_uiDirty) return;
      _uiDirty = false;
      debugUiNotifyCount++;
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _uiTimer?.cancel();
    _uiTimer = null;
    super.dispose();
  }

  /// 立即通知并清掉待发的合并通知。
  ///
  /// 用于**终态**（`finish` / `fail`）与阶段切换：这些不能被 15 ms 合并推迟，
  /// 否则面板会停在 99% 或旧阶段。
  ///
  /// 同时**取消挂起的定时器并清脏标记**：不这么做的话，终态通知之后 15 ms
  /// 定时器还会再发一次；若那时面板已销毁、controller 已 dispose，
  /// 就会变成 `notifyListeners after dispose` 的崩溃。
  void _notifyNow() {
    _uiTimer?.cancel();
    _uiTimer = null;
    _uiDirty = false;
    debugUiNotifyCount++;
    notifyListeners();
  }

  /// 只推进阶段，保留条数（M3 的 journal 阶段用）。
  void reportStage(String id, String stage) {
    if (_current?.id != id) {
      return;
    }
    final previous = _progress;
    _progress = previous == null
        ? MigrationProgress(stage: stage)
        : previous.copyWith(stage: stage);
    // 阶段切换是低频、且用户可见的关键跃迁：立即发，不参与合并。
    _notifyNow();
  }

  /// 上报给"某种链路"；该链路当前没有任务时是 no-op。
  ///
  /// 供 M3 的 `_continueTransfer` 之类"可能由批量任务触发、也可能单独触发"的
  /// 位置使用：单独转移时不会凭空造出一条任务。
  void reportForKind(String kind, MigrationProgress progress) {
    final handle = _current;
    if (handle == null || handle.kind != kind) {
      return;
    }
    report(handle.id, progress);
  }

  /// 只推进"某种链路"的阶段；没有该链路的当前任务时是 no-op。
  void advanceForKind(String kind, String stage) {
    final handle = _current;
    if (handle == null || handle.kind != kind) {
      return;
    }
    reportStage(handle.id, stage);
  }

  /// 结束任务。ID 不匹配时忽略（幂等）。
  ///
  /// [completed] / [detail] 是 MF-3 加的：旧实现无条件把阶段写成 `done`，
  /// 于是"空间预检拒绝、一个文件都没搬"也会推一条"迁移完成"的通知。
  void finish(
    String id, {
    List<String>? failures,
    bool completed = true,
    String? detail,
  }) {
    if (_current?.id != id) {
      return;
    }
    _current = null;
    if (failures != null) {
      _failures = List<String>.unmodifiable(failures);
    }
    _terminalDetail = detail;
    _resetSpeedSampling();
    _progress = completed
        ? _progress
            ?.withRates(bytesPerSecond: null, eta: null)
            .copyWith(stage: 'done', overallFraction: 1.0)
        // 没完成：阶段是 `failed`，且**不能**把 fraction 顶到 100%。
        : _progress
            ?.withRates(bytesPerSecond: null, eta: null)
            .copyWith(stage: 'failed');
    // 终态：立即发，并清掉挂起的合并通知（防 dispose 后定时器再发一次）。
    _notifyNow();
  }

  /// 失败结束。异常本身仍由调用方继续抛出（壳不吞异常）。
  void fail(String id, Object error) {
    if (_current?.id != id) {
      return;
    }
    _current = null;
    _error = error;
    _failures = <String>[..._failures, error.toString()];
    _terminalDetail = null;
    _resetSpeedSampling();
    _progress = _progress
        ?.withRates(bytesPerSecond: null, eta: null)
        .copyWith(stage: 'failed');
    // 终态：立即发，并清掉挂起的合并通知。
    _notifyNow();
  }

  // ---------------------------------------------------------------------------
  // 速度/ETA：壳里只算一次（TwinTrack 滑窗采样器，增量口径）
  // ---------------------------------------------------------------------------

  /// 133 · 清空全部速度状态（窗口 + 上次累积值）。
  ///
  /// 新任务 / 结束 / 统计阶段都要调：`_lastCumulativeBytes` 是**跨任务**的
  /// 差值基准，不清的话新任务第一次 report 会拿上一轮的累积值做差，得出一个
  /// 巨大（或负）的增量，速度瞬间虚高 —— 这正是"上一轮速度污染下一轮"的成因。
  void _resetSpeedSampling() {
    _speedSampler.reset();
    _lastCumulativeBytes = null;
  }

  /// 132 · 直译 TwinTrack 的滑窗采样器（增量口径）。
  ///
  /// 时钟走 [debugClock]（测试用可变时钟推进，生产是 `DateTime.now`）。
  final SpeedSampler _speedSampler = SpeedSampler(clock: () => debugClock());

  /// 上一次的上报累积值，用来算增量（见 [_resetSpeedSampling]）。
  int? _lastCumulativeBytes;

  Duration? _etaFor(int processedBytes, int totalBytes, double? speed) {
    if (speed == null || speed <= 0 || totalBytes <= 0) {
      return null;
    }
    final remaining = totalBytes - processedBytes;
    if (remaining <= 0) {
      return Duration.zero;
    }
    final seconds = remaining / speed;
    if (seconds > const Duration(days: 7).inSeconds) {
      return null; // 避免荒谬 ETA
    }
    return Duration(milliseconds: (seconds * 1000).round());
  }

  // ---------------------------------------------------------------------------
  // Checkpoint（"有未完成任务查询 + resume 由各链路实现"）
  // ---------------------------------------------------------------------------

  void registerCheckpoint(MigrationCheckpoint checkpoint) {
    _checkpoints[checkpoint.kind] = checkpoint;
  }

  MigrationCheckpoint? checkpointFor(String kind) => _checkpoints[kind];

  /// 是否有任意已注册的链路还有未完成任务。
  Future<bool> hasPendingCheckpoint([String? kind]) async {
    if (kind != null) {
      return await _checkpoints[kind]?.hasPending() ?? false;
    }
    for (final checkpoint in _checkpoints.values) {
      if (await checkpoint.hasPending()) {
        return true;
      }
    }
    return false;
  }

  Future<void> resumeCheckpoint(String kind) async {
    final checkpoint = _checkpoints[kind];
    if (checkpoint == null) {
      throw StateError('没有注册该迁移链路的续跑入口：$kind');
    }
    await checkpoint.resume();
  }

  // ---------------------------------------------------------------------------
  // M4 adapter（只读观察，不改 DownloadMigrationController 主体）
  // ---------------------------------------------------------------------------

  /// 注册 M4 的检查点（构造壳时只注册一次）。
  void _attachDownloadMigrationAdapter() {
    registerCheckpoint(DownloadMigrationCheckpoint());
    DownloadMigrationController.instance
        .addListener(_onDownloadMigrationChanged);
  }

  /// 把 M4 的进度映射成统一的 [MigrationProgress]。
  ///
  /// **`fraction` 的 0.9/0.1 原样保留**：壳不接管加权，只映射
  /// `phase` / `completed` / `total` / `currentEntry`；漫画侧的进度条继续读
  /// `DownloadMigrationProgress.fraction`。
  void _onDownloadMigrationChanged() {
    final source = DownloadMigrationController.instance;
    if (!source.isRunning) {
      final adapter = _downloadAdapterHandle;
      if (adapter != null) {
        _downloadAdapterHandle = null;
        // MF-3：controller 不在跑 ≠ 迁移完成。预检拒绝 / 前置失败 / runner
        // 抛异常都会走到这里；把它们当成功会让通知说"迁移完成，点按查看结果"，
        // 与设置页那句"空间不足、本次迁移没有开始"直接打架。
        final abort = source.lastAbort;
        if (abort != null) {
          finish(
            adapter.id,
            failures: <String>[abort.message],
            completed: false,
            detail: abort.noticeDetail,
          );
        } else {
          // 成功出口也要带保留意见：`completionCaveat` 不能只活在设置页。
          finish(adapter.id, detail: source.lastCompletionNote);
        }
      }
      return;
    }
    final progress = source.progress;
    var adapter = _downloadAdapterHandle;
    if (adapter == null) {
      final pending = source.pending;
      adapter = begin(
        kind: kDownloadMigrationTaskKind,
        source: pending?.from ?? '',
        target: pending?.to ?? '',
        total: progress?.total ?? 0,
        unit: MigrationUnit.files,
      );
      _downloadAdapterHandle = adapter;
    }
    if (progress != null) {
      // 103 实验：只关「壳的 report()」，保留 controller 通知与对象构造。
      // 用来拆开 098 的 −1,942 ms：report() 里含 2 s 滑窗速度计算 +
      // 又一次 notifyListeners()，随后触发 AnimatedBuilder 整块重建。
      // `--dart-define=PICA_TASK_REPORT_OFF=1` 关闭；默认 0（生产逐字不变）。
      if (!kSilentTaskReport) {
        report(
          adapter.id,
          MigrationProgress(
            stage: progress.phase.name,
            completed: progress.completed,
            total: progress.total,
            currentEntry: progress.currentEntry,
            unit: MigrationUnit.files,
            // 079 P0-7：M4 补上任务级字节，壳的 5 秒滑窗才有样本可算速度/ETA
            // （此前恒 0 → 速度与剩余时间永远是"计算中"）。只透传，不改算法。
            processedBytes: progress.processedBytes,
            totalBytes: progress.totalBytes,
            currentEntryBytes: progress.currentEntryBytes,
            currentEntryTotalBytes: progress.currentEntryTotalBytes,
            // 0.9/0.1 原样映射；total<=0 时 `fraction` 旧行为返回 1，
            // 必须守卫，否则任务刚启动就显示 100%。
            overallFraction: progress.total > 0 ? progress.fraction : null,
          ),
        );
      }
    }
  }
}

/// M4（漫画换下载目录）的检查点：复用 `DownloadMigrationController` 的持久化
/// 记录，不新建第二套生命周期。
class DownloadMigrationCheckpoint implements MigrationCheckpoint {
  @override
  String get kind => kDownloadMigrationTaskKind;

  @override
  Future<bool> hasPending() async {
    final controller = DownloadMigrationController.instance;
    await controller.loadPending();
    return controller.pending != null;
  }

  @override
  Future<void> resume() async {
    final controller = DownloadMigrationController.instance;
    await controller.loadPending();
    final pending = controller.pending;
    if (pending == null) {
      return;
    }
    final result = await controller.start(
      from: pending.from,
      to: pending.to,
      activateTarget: (_) => _activatePendingDownloadRoot(pending),
    );
    if (result == null) {
      // 088 复查 P1-3：`start` 返回 null 有两种语义 —— 真在跑，或前置失败
      // （源库损坏 / 目标库补不上）。不能都报成"正在运行"，否则用户会一直
      // 重试一个永远起不来的任务。
      //
      // MF-3：前置失败时 controller 已经把原因留在 `lastAbort`（可能是空间
      // 预检拒绝，带"要多少 / 剩多少"）。原句式保留（既有断言锁着
      // "前置检查未通过"这个说法），具体原因追加在括号里。
      final abort = controller.lastAbort;
      throw StateError(controller.isRunning
          ? '下载目录迁移正在运行，请稍后重试'
          : '下载目录迁移前置检查未通过，请到设置页检查下载目录与下载记录'
              '${abort == null ? '' : '（${abort.message}）'}');
    }
    // MF-3：任务面板续跑也是"迁移完成"的出口之一，但它拿不到 BuildContext，
    // 没有弹窗可弹。`completionCaveat` 以前只接到设置页那条 SnackBar 上，
    // 从这里完成的迁移**只有结果对象和日志**知道旧目录里还留着库 —— 用户
    // 随后删掉旧目录，那批迁移前的记录就永久没了。这里至少落一条 warning。
    final caveat = result.completionCaveat;
    if (caveat != null) {
      LogManager.addLog(
        LogLevel.warning,
        'DownloadMigration',
        '任务面板续跑完成：$caveat'
            '（toRoot=${p.basename(pending.to)}）',
      );
    }
  }
}

/// Runs inside the controller's writer barrier, after all content is settled.
Future<bool> _activatePendingDownloadRoot(
    PendingDownloadMigration pending) async {
  if (_sameDownloadRoot(appdata.settings[22], pending.to)) return true;
  final writer = debugDownloadMigrationWriteDownloadRoot;
  if (writer == null) {
    LogManager.addLog(
        LogLevel.warning, 'DownloadMigration', '任务面板续跑：下载目录设置写入通道缺失，未切换下载根');
    return false;
  }
  final previous = appdata.settings[22];
  try {
    await writer(pending.to);
    final lifecycle = downloadManagerLifecycle;
    if (lifecycle != null) {
      lifecycle.dispose();
      await lifecycle.init();
    }
    return true;
  } catch (error) {
    LogManager.addLog(
        LogLevel.error, 'DownloadMigration', '任务面板续跑：切换下载根失败：$error');
    try {
      await writer(previous);
      await downloadManagerLifecycle?.init();
    } catch (rollbackError) {
      LogManager.addLog(LogLevel.error, 'DownloadMigration',
          '切换下载根失败后重开旧库也失败：$rollbackError');
    }
    return false;
  }
}

/// 两个下载根是否指向同一处（分隔符 / 尾部斜杠差异不算不同）。
///
/// 这里刻意只做**字符串级**归一，不复用 `normalizeDownloadDestinationPath`：
/// 后者依赖 Android 私有根信息，纯 Dart 的 `migration_task.dart` 不该为了
/// 一次比较引入那层依赖。比较目的仅是"要不要写设置"，写错了也只会多写一次
/// 相同的值。
bool _sameDownloadRoot(String a, String b) {
  String normalize(String value) {
    var normalized = value.trim().replaceAll('\\', '/');
    while (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  return normalize(a) == normalize(b);
}
