import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'local_favorites.dart';
import 'local_favorites_update.dart';
import 'log.dart';

/// 本地收藏「滚动 / 点击时自动更新信息」的开关与队列（124 §124.2）。
///
/// 设计口径（用户原话 + 计划拍板）：
/// - 只对**需要更新**的条目跑：`coverPath` 为空 / 不是 http(s) URL（如
///   `cover.webp` 相对文件名）或**从未更新过**（没有成功记录）；
/// - 一次请求拿全：复用 `updateLocalFavoritesCardInfo` 的生产链路（一次
///   `fetchOnlineComicDetail` 得到 name/author/tags/coverPath），不另造请求；
/// - **串行**队列、同条目去重（排队中 / 运行中不重复入队）；
/// - 成功一次后不再自动跑；失败记时间并冷却 12h 再试；
/// - 开关在「更新卡片信息」弹窗、**默认开**、全局 prefs；关闭时不入队；
/// - 完全静默：不弹 toast，失败只记日志（成功后由数据层通知列表刷新）。
const String localFavoriteAutoUpdateEnabledPrefKey =
    'local_favorite_auto_update_enabled';

/// 自动更新记录（成功 / 失败与最近一次尝试时间）的 prefs 键，值是 JSON。
const String localFavoriteAutoUpdateRecordsPrefKey =
    'local_favorite_auto_update_records';

/// 失败后的默认冷却时长：12 小时内不再对同一条目自动重试。
const Duration localFavoriteAutoUpdateFailureCooldown = Duration(hours: 12);

/// 两条自动更新之间的最小间隔（124 §124.10 F1）。
///
/// 真机日志：滚动后 33 秒内连续发了 ~30 条详情请求，队列「无节流」一条接一条。
/// 每条之间至少空出这段时间，让滚停后的补更新不把网络 / 主线程打满；可在构造
/// 队列时用 `itemInterval` 覆盖（测试传 `Duration.zero` 免等）。
const Duration localFavoriteAutoUpdateItemInterval = Duration(milliseconds: 200);

/// 线上封面判定：只有 http(s) 绝对地址才算「有可显示的封面」。
///
/// `cover.webp` 这类相对文件名、空串都算没有可用封面（124 背景：绅士收藏的
/// `cover_path` 是相对文件名，列表显示不出封面），属于「需要更新」。
bool localFavoriteCoverLooksOnline(String coverPath) {
  final value = coverPath.trim().toLowerCase();
  return value.startsWith('http://') || value.startsWith('https://');
}

/// 一次自动更新结果的持久记录。
///
/// [succeeded] = 最近一次尝试成功（含 `unchanged` 幂等成功）；成功记录让该条目
/// 不再自动跑。失败记录只看 [lastAttemptAt] 做冷却，冷却过后可重试。
class LocalFavoriteAutoUpdateRecord {
  const LocalFavoriteAutoUpdateRecord({
    required this.lastAttemptAt,
    required this.succeeded,
  });

  final DateTime lastAttemptAt;
  final bool succeeded;

  Map<String, Object?> toJson() => <String, Object?>{
        'at': lastAttemptAt.millisecondsSinceEpoch,
        'ok': succeeded,
      };

  static LocalFavoriteAutoUpdateRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final at = raw['at'];
    final ok = raw['ok'];
    if (at is! int || ok is! bool) return null;
    return LocalFavoriteAutoUpdateRecord(
      lastAttemptAt: DateTime.fromMillisecondsSinceEpoch(at),
      succeeded: ok,
    );
  }
}

/// 读开关：缺失 → **默认开**。
///
/// 读 prefs 抛异常（无插件 / 尚未初始化）时按关闭处理：不让"读不到开关"变成
/// 悄悄发网络请求。真机正常路径不受影响（缺失键才回落到默认开）。
Future<bool> loadLocalFavoriteAutoUpdateEnabled() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(localFavoriteAutoUpdateEnabledPrefKey) ?? true;
  } catch (_) {
    return false;
  }
}

/// 写开关。失败时只记录日志并吞掉（当前会话由 UI 自身状态兜住）。
Future<void> saveLocalFavoriteAutoUpdateEnabled(bool enabled) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(localFavoriteAutoUpdateEnabledPrefKey, enabled);
  } catch (error) {
    LogManager.addLog(
      LogLevel.warning,
      'LocalFavoriteAutoUpdate',
      '保存自动更新开关失败：$error',
    );
  }
}

/// 条目记录 key：按「收藏夹 + 来源 + target」区分。
///
/// 同一作品可以在不同收藏夹各有一份，更新只写回入队时那个夹；若按作品去重，
/// 另一个夹的条目会因"已成功"被跳过而永远补不上信息。
String localFavoriteAutoUpdateRecordKey(
  String folder,
  FavoriteItem comic,
) =>
    '$folder|${comic.type.key}|${comic.target}';

/// 纯判定：这条收藏**此刻**是否需要自动更新。
///
/// 顺序（也是验收口径）：
/// 1. 有**成功**记录 → 不需要（成功不再自动跑，避免反复请求）；
/// 2. 有**失败**记录且仍在冷却（默认 12h）→ 不需要；
/// 3. 其余（从未更新过 / 失败冷却已过）→ 需要。
///
/// `coverPath` 的判定（[localFavoriteCoverLooksOnline]）：为空或不是 http(s)
/// URL 的条目属于"没有显示图片"的典型场景；没有成功记录时必然走到第 3 条，
/// 所以它无需单独改变返回值。成功记录后即便源详情没给出封面也不再自动重试：
/// 「成功不再跑」优先于「封面不是 URL」——否则源没封面会无限请求。
bool localFavoriteNeedsAutoUpdate(
  FavoriteItem comic, {
  LocalFavoriteAutoUpdateRecord? record,
  required DateTime now,
  Duration failureCooldown = localFavoriteAutoUpdateFailureCooldown,
}) {
  if (record != null) {
    if (record.succeeded) return false;
    final elapsed = now.difference(record.lastAttemptAt);
    // 记录时间在未来（时钟回拨）按"刚失败"处理，避免立刻重试。
    if (elapsed.isNegative || elapsed < failureCooldown) return false;
  }
  // 到这里：从未更新过，或失败冷却已过 → 需要。
  return true;
}

/// 自动更新记录表的进程内修订号（124 §124.21）。
///
/// 记录表以整份 JSON 存 prefs；自动队列把读到的表缓存在内存里，避免滚动时
/// 每次入队都重读 / 解码。手动「更新信息」与导入后更新成功时由
/// [markLocalFavoriteAutoUpdateSucceeded] 直接写 prefs、不经过队列，所以每次
/// 写回成功都自增这里；队列下一次读记录时发现修订号变了就丢弃缓存重读。
int _recordsRevision = 0;

/// 当前记录表修订号（供测试 / 诊断用；写入统一走
/// [saveLocalFavoriteAutoUpdateRecords] / [markLocalFavoriteAutoUpdateSucceeded]）。
int get localFavoriteAutoUpdateRecordsRevision => _recordsRevision;

/// 读全部记录。损坏 / 缺失一律当空表（不因记录损坏阻断自动更新）。
Future<Map<String, LocalFavoriteAutoUpdateRecord>>
    loadLocalFavoriteAutoUpdateRecords() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(localFavoriteAutoUpdateRecordsPrefKey);
    if (raw == null || raw.isEmpty) {
      return <String, LocalFavoriteAutoUpdateRecord>{};
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return <String, LocalFavoriteAutoUpdateRecord>{};
    final result = <String, LocalFavoriteAutoUpdateRecord>{};
    decoded.forEach((key, value) {
      final record = LocalFavoriteAutoUpdateRecord.fromJson(value);
      if (key is String && record != null) result[key] = record;
    });
    return result;
  } catch (_) {
    return <String, LocalFavoriteAutoUpdateRecord>{};
  }
}

/// 写全部记录。失败只记日志（自动更新是后台增强，不能因此影响前景交互）。
Future<void> saveLocalFavoriteAutoUpdateRecords(
  Map<String, LocalFavoriteAutoUpdateRecord> records,
) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      localFavoriteAutoUpdateRecordsPrefKey,
      jsonEncode(<String, Object?>{
        for (final entry in records.entries)
          entry.key: entry.value.toJson(),
      }),
    );
    // 写回成功后自增修订号：持有 `_recordsCache` 的队列下一次读记录时会发现
    // 变化并重读 prefs（124 §124.21）。
    _recordsRevision++;
  } catch (error) {
    LogManager.addLog(
      LogLevel.warning,
      'LocalFavoriteAutoUpdate',
      '保存自动更新记录失败：$error',
    );
  }
}

/// 「更新信息」成功（`updated` / `unchanged`）后，写该条目的自动更新**成功记录**
/// （124 §124.21）。
///
/// 为什么需要：成功记录原本只在自动队列 `_drain` 里写；手动「更新信息」和导入后
/// 进度页的更新阶段成功时不写 → 用户滚收藏夹时，自动队列看到「没有成功记录」
/// 又把刚更新完的条目当从未更新过重新入队、再拉一遍详情（用户 2026-12-26 17:37
/// 真机反馈卡顿 / 重复请求）。
///
/// 口径与自动队列严格一致：
/// - key 用 [localFavoriteAutoUpdateRecordKey]（收藏夹 + 类型 + target）；
/// - value 为 `LocalFavoriteAutoUpdateRecord(succeeded: true, lastAttemptAt: now)`；
/// - 只改这一条，记录表里其它条目原样保留；
/// - 写回走 [saveLocalFavoriteAutoUpdateRecords]（成功回写后自增修订号），持有
///   `_recordsCache` 的 [LocalFavoritesAutoUpdateQueue] 因此能感知外部写入、下次
///   入队判定前重读 prefs，不会重复入队；
/// - 任何读 / 写异常只记日志并吞掉：自动更新记录是后台增强，不能反过来影响
///   「更新信息」本身的结果（调用方不用 try / catch）。
///
/// 并发边界：记录表是整份 JSON，读改写不加进程内锁（手动更新与自动队列同一
/// 瞬间写不同条目的窗口极小；旧的自动队列写记录也是同一读改写结构）。队列读
/// 记录前会按修订号重读最新表，所以「先写成功记录、随后滚动入队」的常规路径
/// 不会用到旧缓存。
Future<void> markLocalFavoriteAutoUpdateSucceeded({
  required String folder,
  required FavoriteItem comic,
  DateTime? now,
}) async {
  try {
    final records = await loadLocalFavoriteAutoUpdateRecords();
    records[localFavoriteAutoUpdateRecordKey(folder, comic)] =
        LocalFavoriteAutoUpdateRecord(
      lastAttemptAt: now ?? DateTime.now(),
      succeeded: true,
    );
    await saveLocalFavoriteAutoUpdateRecords(records);
  } catch (error) {
    LogManager.addLog(
      LogLevel.warning,
      'LocalFavoriteAutoUpdate',
      '写自动更新成功记录失败（folder=$folder target=${comic.target} '
          'type=${comic.type.key}）：$error',
    );
  }
}

/// 自动更新一条收藏时执行的更新函数。
typedef LocalFavoriteAutoUpdateRunner = Future<LocalFavoriteUpdateReport>
    Function(String folder, FavoriteItem comic);

/// 生产默认 runner：复用「更新信息」同一链路（一次详情拿全信息 → 写回 → 通知）。
///
/// 传 `explicitComics: [comic]` 只更新这一条；内部会 await 到持久完成并
/// `notifyFoldersChanged()`，收藏页因此重载列表（封面/标签即时出现）。
Future<LocalFavoriteUpdateReport> defaultLocalFavoriteAutoUpdateRunner(
  String folder,
  FavoriteItem comic,
) =>
    updateLocalFavoritesCardInfo(
      folder,
      explicitComics: <FavoriteItem>[comic],
      // 自动更新不走 folders 广播：由宿主收藏页用 `_contentVersion++` 刷新夹内
      // 列表，避免清掉用户正在进行的多选（见 updateLocalFavoritesCardInfo 注释）。
      notifyFoldersChanged: false,
    );

class _AutoUpdateTask {
  const _AutoUpdateTask(this.folder, this.comic);
  final String folder;
  final FavoriteItem comic;
}

/// 自动更新的串行队列。
///
/// 页面（或测试）各持有一个实例即可，不需要全局单例：
/// - [enqueue] 只负责"检查 + 入队"，不阻塞调用方；同一 key 排队中/运行中直接
///   忽略（去重）；
/// - 队列内部一次只跑一条（串行），避免并发请求与写库竞争；
/// - [pause] 后**不再开始下一条**（当前在跑的那条自然结束，结果照常记录）；
///   [resume] 继续。收藏页在滚动开始 / 停稳防抖（124 §124.10）时调用；
/// - 两条之间至少隔 [itemInterval]（默认 200ms），避免滚停后连续打满详情请求；
/// - 每条结果落 [LocalFavoriteAutoUpdateRecord]：成功记 `succeeded`，
///   失败（含 unsupported / 异常 / 找不到记录）记失败时间用于冷却；
/// - 所有依赖（开关读取、记录读写、runner、时钟）都可注入，便于纯测试；
/// - [dispose] 后停止处理新条目（当前在跑的那一条自然结束），并唤醒所有暂停 /
///   间隔等待，避免 drain 悬挂。
class LocalFavoritesAutoUpdateQueue {
  LocalFavoritesAutoUpdateQueue({
    LocalFavoriteAutoUpdateRunner? runner,
    Future<bool> Function()? enabledReader,
    Future<Map<String, LocalFavoriteAutoUpdateRecord>> Function()?
        recordsReader,
    Future<void> Function(Map<String, LocalFavoriteAutoUpdateRecord>)?
        recordsWriter,
    DateTime Function()? now,
    this.failureCooldown = localFavoriteAutoUpdateFailureCooldown,
    this.itemInterval = localFavoriteAutoUpdateItemInterval,
  })  : _runner = runner ?? defaultLocalFavoriteAutoUpdateRunner,
        _enabledReader = enabledReader ?? loadLocalFavoriteAutoUpdateEnabled,
        _recordsReader = recordsReader ?? loadLocalFavoriteAutoUpdateRecords,
        _recordsWriter = recordsWriter ?? saveLocalFavoriteAutoUpdateRecords,
        _now = now ?? DateTime.now;

  final LocalFavoriteAutoUpdateRunner _runner;
  final Future<bool> Function() _enabledReader;
  final Future<Map<String, LocalFavoriteAutoUpdateRecord>> Function()
      _recordsReader;
  final Future<void> Function(Map<String, LocalFavoriteAutoUpdateRecord>)
      _recordsWriter;
  final DateTime Function() _now;
  final Duration failureCooldown;
  final Duration itemInterval;

  final _queue = <String, _AutoUpdateTask>{};
  final _queuedKeys = <String>{};
  final _runningKeys = <String>{};
  Map<String, LocalFavoriteAutoUpdateRecord>? _recordsCache;
  /// [_recordsCache] 对应的全局修订号：与 [localFavoriteAutoUpdateRecordsRevision]
  /// 不一致 → 期间有人（手动「更新信息」/ 导入后更新）写过 prefs，缓存过期。
  int _recordsCacheRevision = -1;
  Future<void>? _drainFuture;
  bool _disposed = false;
  bool _paused = false;

  /// 暂停时 drain 在这里等待；[resume] / [dispose] 负责完成它。
  Completer<void>? _resumeCompleter;

  /// 条目间隔等待（[itemInterval]）；用可取消的 Timer，[dispose] 时不留悬空
  /// 定时器（widget 测试里悬空 Timer 会让用例报 pending timer）。
  Timer? _gapTimer;
  Completer<void>? _gapCompleter;

  /// 上一条任务的完成时刻（Stopwatch 只在任务结束后重置并启动）：用来计算
  /// 「距上一条结束还差多少才满 [itemInterval]」。首条不等。
  final Stopwatch _sinceLastTask = Stopwatch();

  /// 测试可观察：当前是否仍有排队 / 运行中的条目。
  bool get isIdle => _queue.isEmpty && _runningKeys.isEmpty;

  /// 测试可观察：是否处于暂停态（[pause] 之后、[resume] 之前）。
  bool get isPaused => _paused;

  /// 等待当前排空（包括期间新入队的条目）。
  ///
  /// ⚠️ 暂停中且队列非空时会一直等（暂停期间不会排空）——测试里先 resume 再
  /// await 它，或改查 [isPendingOrRunning] / [isPaused]。
  Future<void> waitForIdle() async {
    while (true) {
      final drain = _drainFuture;
      if (drain == null) return;
      await drain;
      if (_queue.isEmpty && _drainFuture == null) return;
    }
  }

  /// 条目是否已在排队 / 运行中（去重判据，供测试断言）。
  bool isPendingOrRunning(String folder, FavoriteItem comic) {
    final key = localFavoriteAutoUpdateRecordKey(folder, comic);
    return _queuedKeys.contains(key) || _runningKeys.contains(key);
  }

  Future<Map<String, LocalFavoriteAutoUpdateRecord>> _loadRecords() async {
    final cached = _recordsCache;
    if (cached != null && _recordsCacheRevision == _recordsRevision) {
      return cached;
    }
    // 先记修订号再读：读的 await 期间若又有人写记录（修订号再次自增），
    // 下一次调用仍会判定过期并重读，不会把旧表当最新。
    final revision = _recordsRevision;
    final loaded = await _recordsReader();
    _recordsCache = loaded;
    _recordsCacheRevision = revision;
    return loaded;
  }

  void _pump() {
    if (_drainFuture != null || _disposed) return;
    _drainFuture = _drain().whenComplete(() => _drainFuture = null);
  }

  /// 暂停：不再开始下一条。当前正在跑的那条会自然结束并照常写记录。
  ///
  /// 可在任意时刻调用（含 drain 正在跑 / 正在等条目间隔时）；重复调用幂等。
  /// 暂停期间 [enqueue] 仍可入队（滚动中滚进视口的条目不会丢），只是不会开跑。
  void pause() {
    if (_disposed) return;
    _paused = true;
  }

  /// 恢复：允许 drain 开始下一条；重复调用幂等。
  void resume() {
    _paused = false;
    final waiter = _resumeCompleter;
    _resumeCompleter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
    // 兜底：暂停期间 drain 已退出（队列曾为空 / 被清空）而之后又入了队时，重新泵。
    if (!_disposed && _queue.isNotEmpty && _drainFuture == null) _pump();
  }

  /// 暂停中在此等待；[resume] / [dispose] 完成 completer 后重新判条件。
  Future<void> _waitWhilePaused() async {
    while (_paused && !_disposed) {
      final waiter = _resumeCompleter ??= Completer<void>();
      await waiter.future;
    }
  }

  /// 等满 [duration]（可被 [dispose] 唤醒）。返回后调用方应重新检查暂停 / 队列。
  Future<void> _waitGap(Duration duration) {
    final completer = Completer<void>();
    _gapCompleter = completer;
    _gapTimer = Timer(duration, () {
      _gapTimer = null;
      if (identical(_gapCompleter, completer)) _gapCompleter = null;
      if (!completer.isCompleted) completer.complete();
    });
    return completer.future;
  }

  /// 尝试把一条收藏放入后台队列。
  ///
  /// 先 await 开关（关 → 直接放弃）与记录（成功 / 冷却中 → 放弃），再同步地
  /// 检查去重并加入队列。调用方无需 await 结果；失败只记日志。
  Future<void> enqueue(String folder, FavoriteItem comic) async {
    if (_disposed) return;
    final key = localFavoriteAutoUpdateRecordKey(folder, comic);
    if (_queuedKeys.contains(key) || _runningKeys.contains(key)) return;
    bool enabled;
    try {
      enabled = await _enabledReader();
    } catch (_) {
      enabled = false;
    }
    if (!enabled || _disposed) return;
    final records = await _loadRecords();
    if (!localFavoriteNeedsAutoUpdate(
      comic,
      record: records[key],
      now: _now(),
      failureCooldown: failureCooldown,
    )) {
      return;
    }
    // await 之后重新检查：并发 enqueue 同一 key 时只有一个能进。
    if (_disposed ||
        _queuedKeys.contains(key) ||
        _runningKeys.contains(key)) {
      return;
    }
    _queuedKeys.add(key);
    _queue[key] = _AutoUpdateTask(folder, comic);
    _pump();
  }

  Future<void> _drain() async {
    while (!_disposed) {
      // 暂停：等 resume；等的过程中不开始下一条（当前条已在上轮自然结束）。
      await _waitWhilePaused();
      if (_disposed || _queue.isEmpty) break;
      // 条目间隔：距上一条结束不足 itemInterval 就补等；等完回到循环头重新
      // 检查暂停 / 队列 / dispose（滚动可能在这期间开始）。
      if (itemInterval > Duration.zero && _sinceLastTask.isRunning) {
        final elapsed = _sinceLastTask.elapsed;
        if (elapsed < itemInterval) {
          await _waitGap(itemInterval - elapsed);
          continue;
        }
      }
      final entry = _queue.entries.first;
      _queue.remove(entry.key);
      _queuedKeys.remove(entry.key);
      final key = entry.key;
      final task = entry.value;
      _runningKeys.add(key);
      LocalFavoriteUpdateReport? report;
      try {
        report = await _runner(task.folder, task.comic);
      } catch (error, stack) {
        // 静默：不弹 toast，不打断 UI；只记日志（与手动更新不同，自动更新没有
        // 进度框和错误条可展示）。
        LogManager.addLog(
          LogLevel.error,
          'LocalFavoriteAutoUpdate',
          'auto update ${task.comic.type.key}/${task.comic.target} failed: '
              '$error\n$stack',
        );
      }
      // 成功口径与手动更新一致：updated / unchanged 都算成功（unchanged 是
      // "库内已与详情一致"的幂等成功）；failed / unsupported / 异常都不算成功。
      final succeeded = report != null &&
          report.failed == 0 &&
          !report.cancelled &&
          (report.updated > 0 || report.unchanged > 0);
      try {
        // 124 §124.21：写之前经 `_loadRecords` 取表——若手动「更新信息」刚写过
        // 记录（修订号变了）这里会重读 prefs，不会拿旧缓存把别人的成功记录
        // 覆盖掉；写完把缓存对应的修订号同步到当前值。
        final records = await _loadRecords();
        records[key] = LocalFavoriteAutoUpdateRecord(
          lastAttemptAt: _now(),
          succeeded: succeeded,
        );
        await _recordsWriter(records);
        _recordsCacheRevision = _recordsRevision;
      } catch (error) {
        LogManager.addLog(
          LogLevel.warning,
          'LocalFavoriteAutoUpdate',
          '写自动更新记录失败：$error',
        );
      }
      _runningKeys.remove(key);
      _sinceLastTask
        ..reset()
        ..start();
    }
  }

  /// 页面销毁时调用：清空尚未开始的排队条目（在跑的一条自然结束）。
  ///
  /// 同时唤醒暂停 / 间隔等待中的 drain，避免留下悬空等待或 Timer。
  void dispose() {
    _disposed = true;
    _queue.clear();
    _queuedKeys.clear();
    final resumeWaiter = _resumeCompleter;
    _resumeCompleter = null;
    if (resumeWaiter != null && !resumeWaiter.isCompleted) {
      resumeWaiter.complete();
    }
    _gapTimer?.cancel();
    _gapTimer = null;
    final gapWaiter = _gapCompleter;
    _gapCompleter = null;
    if (gapWaiter != null && !gapWaiter.isCompleted) gapWaiter.complete();
  }
}
