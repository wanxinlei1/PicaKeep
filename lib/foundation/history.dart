// ignore_for_file: no_leading_underscores_for_local_identifiers

import 'dart:async';
import 'dart:io';
import 'cover_owner_bindings.dart';
import 'cover_url_normalizer.dart';
import 'declarative_identity.dart';
import 'js_comic_identity.dart';
import 'package:flutter/foundation.dart';
import 'pixiv_library_merge_history_barrier.dart';

import 'package:picakeep/foundation/local_data_source.dart';
// 「历史 type ↔ sourceKey ↔ 显示名」的统一解析中心；本文件不再自己维护映射表。
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:sqlite3/sqlite3.dart';
import '../foundation/state_controller.dart';

String? _extractEhGalleryId(String target) {
  final index = target.indexOf('/g/');
  if (index == -1) return null;
  final start = index + 3;
  final end = target.indexOf('/', start);
  if (end == -1) return null;
  final id = target.substring(start, end).trim();
  return id.isEmpty ? null : id;
}

String? _extractHitomiId(String target) {
  final htmlMatch = RegExp(r'(\d+)(?=\.html(?:$|\?))').firstMatch(target);
  if (htmlMatch != null) {
    return htmlMatch.group(1);
  }
  final digitsOnly = RegExp(r'^\d+$').firstMatch(target.trim());
  return digitsOnly?.group(0);
}

/// 历史侧 type → 自定义源 key（与内置源无关）。
///
/// 只在**默认分支**（不是任何内置编号）使用：历史表里「内置源」由 switch 的
/// 显式 case 负责，这里只负责把落库的自定义源 type 认回 key，供拼下载 id 候选。
String? _preferredCustomHistorySourceKey(int type) =>
    ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.history, type);

const _currentManagedHistoryPrefix = 'local_download::current_download::';
const _originalManagedHistoryPrefix = 'local_download::original_download::';

void _addCandidate(Set<String> candidates, String value) {
  final v = value.trim();
  if (v.isNotEmpty) {
    candidates.add(v);
  }
}

void _addCustomHistoryCandidates(Set<String> candidates, String target,
    [String? preferredSourceKey]) {
  if (preferredSourceKey != null && preferredSourceKey.isNotEmpty) {
    _addCandidate(candidates, '$preferredSourceKey-$target');
  }
  for (final key in ComicSourceTypeRegistry.legacyCustomSourceKeys) {
    _addCandidate(candidates, '$key-$target');
  }
}

List<String> _buildHistoryDownloadIdCandidates(String target, int type) {
  final candidates = <String>{};
  final declared = parseDeclarativeReference(target);
  if (declared != null) {
    candidates
        .add(declarativeLocalId(declared.installationId, declared.comicId));
  }
  // 只补同源下载记录的精确键。候选也用于历史删除，不能把裸数字当跨源别名。
  final js = JsComicIdentity.parseTarget(target.trim());
  if (js != null && js.sourceKey.hashCode == type) {
    candidates.add(js.downloadId);
  }
  _addCandidate(candidates, target);

  switch (type) {
    case 1:
      final ehId = _extractEhGalleryId(target);
      if (ehId != null) {
        _addCandidate(candidates, ehId);
      }
      break;
    case 2:
      _addCandidate(candidates, target.startsWith('jm') ? target : 'jm$target');
      break;
    case 3:
      final hitomiId = _extractHitomiId(target);
      if (target.startsWith('hitomi')) {
        _addCandidate(candidates, target);
      } else if (hitomiId != null) {
        _addCandidate(candidates, 'hitomi$hitomiId');
      }
      break;
    case 4:
      if (target.startsWith('Ht') || target.startsWith('ht')) {
        final suffix = target.substring(2);
        _addCandidate(candidates, 'Ht$suffix');
        _addCandidate(candidates, 'ht$suffix');
      } else {
        _addCandidate(candidates, 'Ht$target');
        _addCandidate(candidates, 'ht$target');
      }
      break;
    case 5:
      _addCandidate(
          candidates, target.startsWith('nhentai') ? target : 'nhentai$target');
      break;
    case 6:
      // `other` 没有专属前缀：历史行只存过裸 target，或带着**任意**自定义源 key
      // 前缀的 `<key>-<target>`（早期写入侧不区分是哪个源）。所以这里把内置源之外
      // 的所有来源前缀都列进候选，再让调用方与真实下载 id 精确比对；用
      // `sourceKeyOf(history, 6)` 去取 key 会拿到 `other` 本身，反而漏掉真正的源。
      _addCustomHistoryCandidates(candidates, target);
      break;
    case 7:
      break;
    default:
      _addCustomHistoryCandidates(
          candidates, target, _preferredCustomHistorySourceKey(type));
      break;
  }

  return candidates.toList();
}

final class HistoryType {
  static HistoryType get picacg => const HistoryType(0);
  static HistoryType get ehentai => const HistoryType(1);
  static HistoryType get jmComic => const HistoryType(2);
  static HistoryType get hitomi => const HistoryType(3);
  static HistoryType get htmanga => const HistoryType(4);
  static HistoryType get nhentai => const HistoryType(5);

  /// Generic local/custom source fallback used by PicaKeep.
  static HistoryType get other => const HistoryType(6);
  static HistoryType get localAlbum => const HistoryType(7);

  /// 第十八轮新增：Pixiv 阅读历史类型（key=8 紧接图集之后）。
  static HistoryType get pixiv => const HistoryType(8);

  final int value;

  /// 来源显示名：内置源的固定名 / 4 个历史别名 / JS 源自己声明的 name；
  /// 源未装载（`JsSources.load()` 之前或已卸载）时退化为 sourceKey（如 `hitomi`），
  /// 不会退化成一串「other」。
  ///
  /// 映射全部由 [ComicSourceTypeRegistry] 按**历史侧枚举**解析——历史与收藏的编号
  /// 不同（nhentai 历史=5/收藏=6，pixiv 历史=8/收藏=9），不能共用一张表。
  String get name => ComicSourceTypeRegistry.displayNameOf(
      SourceTypeDomain.history, value);

  const HistoryType(this.value);

  @override
  bool operator ==(Object other) =>
      other is HistoryType && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

class History {
  HistoryType type;
  DateTime time;
  String title;
  String subtitle;
  String cover;
  int ep;
  int page;
  String target;
  Set<int> readEpisode;
  int? maxPage;

  History(this.type, this.time, this.title, this.subtitle, this.cover, this.ep,
      this.page, this.target,
      [this.readEpisode = const <int>{}, this.maxPage]);

  Map<String, dynamic> toMap() => {
        "type": type.value,
        "time": time.millisecondsSinceEpoch,
        "title": title,
        "subtitle": subtitle,
        "cover": cover,
        "ep": ep,
        "page": page,
        "target": target,
        "readEpisode": readEpisode.toList(),
        "max_page": maxPage
      };

  History.fromMap(Map<String, dynamic> map)
      : type = HistoryType(map["type"]),
        time = DateTime.fromMillisecondsSinceEpoch(map["time"]),
        title = map["title"],
        subtitle = map["subtitle"],
        // 与 fromRow 同口径：历史封面也走 nhentai 归一（旧的 JSON 导入路径）。
        cover = normalizeNhentaiCoverUrl(map["cover"]),
        ep = map["ep"],
        page = map["page"],
        target = map["target"],
        readEpisode = Set<int>.from(
            (map["readEpisode"] as List<dynamic>?)?.toSet() ?? const <int>{}),
        maxPage = map["max_page"];

  History.fromRow(Row row)
      : type = HistoryType(row["type"]),
        time = DateTime.fromMillisecondsSinceEpoch(row["time"]),
        title = row["title"],
        subtitle = row["subtitle"],
        // 旧数据兜底：venera 导入的 nhentai 历史行里封面也是双后缀（实测 463 条）
        // 或协议相对（50 条），读出时归一（不改库）。规则见 cover_url_normalizer.dart。
        cover = normalizeNhentaiCoverUrl(row["cover"]),
        ep = row["ep"],
        page = row["page"],
        target = row["target"],
        readEpisode = Set<int>.from((row["readEpisode"] as String)
            .split(',')
            .where((element) => element != "")
            .map((e) => int.parse(e))),
        maxPage = row["max_page"];

  List<String> candidateDownloadIds() =>
      _buildHistoryDownloadIdCandidates(target, type.value);

  /// Ensure a DB row exists for this reading session ([ComicReadingPage] uses [target] == [readingData.id]).
  static Future<History> ensureForLocalRead({
    required String target,
    required HistoryType type,
    required String title,
    required String subtitle,
    required String cover,
    Iterable<String> legacyTargets = const <String>[],
    int ep = 0,
    int page = 0,
  }) async {
    final manager = HistoryManager();
    return HistoryWriteBarrier.instance.runAsyncWrite<History>(
      target,
      (resolvedTarget) async {
        await manager._prepareGuardedWrite();
        final existing = manager._findInAnyDb(resolvedTarget);
        if (existing != null) {
          return existing;
        }
        final resolvedLegacyTargets = <String>[];
        for (final legacyTarget in legacyTargets) {
          final resolvedLegacy =
              manager._resolveLegacyTargetForWrite(legacyTarget);
          if (resolvedLegacy == null || resolvedLegacy == resolvedTarget) {
            continue;
          }
          if (!resolvedLegacyTargets.contains(resolvedLegacy)) {
            resolvedLegacyTargets.add(resolvedLegacy);
          }
          final migrated = manager._migrateResolvedLegacyRow(
            legacyTarget: resolvedLegacy,
            newTarget: resolvedTarget,
            type: type,
            title: title,
            subtitle: subtitle,
            cover: cover,
          );
          if (migrated != null) {
            return migrated;
          }
        }
        final h = History(
          type,
          DateTime.now(),
          title,
          subtitle,
          cover,
          ep,
          page,
          resolvedTarget,
        );
        manager._addHistoryResolved(
          h,
          resolvedTarget: resolvedTarget,
          legacyTargets: resolvedLegacyTargets,
        );
        return manager._findInAnyDb(resolvedTarget) ?? h;
      },
    );
  }
}

enum _HistoryManagerLifecycle {
  uninitialized,
  writable,
  coldStartReadOnly,
}

class HistoryManager {
  static HistoryManager? cache;

  /// 阅读进度只影响「我」页的历史预览，不代表本地库或收藏数量变化。
  static const readingPreviewTag = 'me_page.reading_history';

  HistoryManager.create();

  @visibleForTesting
  HistoryManager.withDatabasesForTesting(Database primary,
      {Database? secondary}) {
    _db = primary;
    _secondaryDb = secondary;
    _hasPrimaryDb = true;
    _lifecycle = _HistoryManagerLifecycle.writable;
    _lastManagedRoots = null;
    _configureDatabase(primary);
    if (secondary != null) _configureDatabase(secondary);
    unawaited(_synchronizeCoverOwners());
  }

  @visibleForTesting
  void Function(String sql, List<Object?> parameters)? onLookupForTesting;

  factory HistoryManager() =>
      cache == null ? (cache = HistoryManager.create()) : cache!;

  late Database _db;
  Database? _secondaryDb;
  bool _hasPrimaryDb = false;
  _HistoryManagerLifecycle _lifecycle = _HistoryManagerLifecycle.uninitialized;
  Future<void>? _normalInitFuture;
  Future<void>? _coldInitFuture;
  List<String>? _lastManagedRoots;

  bool get isInitialized =>
      _lifecycle != _HistoryManagerLifecycle.uninitialized;

  /// 冷启动 pending 的只读状态：只读已有 history.db、不建表/不写，
  /// 合并完成（barrier idle）后由后续 [init] 或下一次普通写升级为可写。
  bool get isColdStartReadOnly =>
      _lifecycle == _HistoryManagerLifecycle.coldStartReadOnly;

  bool get _writableReady =>
      _lifecycle == _HistoryManagerLifecycle.writable && _hasPrimaryDb;

  Future<void> _synchronizeCoverOwners() => _writableReady
      ? synchronizeHistoryCoverOwners(databases)
      : Future<void>.value();

  int get length => count();

  /// Primary DB handle. 合并 pending 的冷启动只读态可能没有主库文件/句柄。
  Database get database {
    if (!_hasPrimaryDb) {
      throw StateError('历史库没有可用的主库连接（合并待恢复时仅开放只读读取）');
    }
    return _db;
  }

  /// Ordered DB handles used by the current source mode.
  List<Database> get databases => [
        if (_hasPrimaryDb) _db,
        if (_secondaryDb != null) _secondaryDb!,
      ];

  Future<void> init() async {
    final barrier = HistoryWriteBarrier.instance;
    final inFlightNormal = _normalInitFuture;
    if (inFlightNormal != null) {
      // 在屏障取得前已经开始的普通 init：自身不依赖合并完成，直接等待它
      // 结束（恢复/写屏障都在等同一个 future），不重开、不 dispose。
      await inFlightNormal;
      return;
    }
    final inFlightCold = _coldInitFuture;
    if (inFlightCold != null) {
      await inFlightCold;
      if (barrier.isIdle && !barrier.isMergePending) {
        // 冷启动只读 init 完成后 barrier 已空闲：这一次调用应当把它升级。
        return init();
      }
      return;
    }
    if (_lifecycle != _HistoryManagerLifecycle.uninitialized) {
      if (barrier.isBusy || barrier.isMergePending) {
        // 已有普通 init 在飞/已初始化：复用，绝不重开或 dispose 当前句柄，
        // 不写 DDL、不 reconcile、不等待合并完成。
        return;
      }
      await _startNormalInit();
      return;
    }
    if (barrier.isBusy || barrier.isMergePending) {
      // 冷启动 pending（本管理器尚无连接、普通 init 未开始）：无等待只读。
      await _startColdReadOnlyInit();
      return;
    }
    try {
      await _startNormalInit();
    } on HistoryWriteBlocked {
      if (!barrier.isBusy && !barrier.isMergePending) rethrow;
      if (_lifecycle == _HistoryManagerLifecycle.writable) return;
      await _startColdReadOnlyInit();
    }
  }

  Future<void> _startNormalInit() {
    final existing = _normalInitFuture;
    if (existing != null) return existing;
    late final Future<void> future;
    future = HistoryWriteBarrier.instance
        .runPreArmOperation<void>(_initializeWritable)
        .whenComplete(() {
      if (identical(_normalInitFuture, future)) _normalInitFuture = null;
    });
    _normalInitFuture = future;
    return future;
  }

  Future<void> _startColdReadOnlyInit() {
    final existing = _coldInitFuture;
    if (existing != null) return existing;
    late final Future<void> future;
    future = _initializeColdStartReadOnly().whenComplete(() {
      if (identical(_coldInitFuture, future)) _coldInitFuture = null;
    });
    _coldInitFuture = future;
    return future;
  }

  Future<void> _initializeWritable() async {
    unawaited(_synchronizeCoverOwners());
    final roots = await getManagedDataRoots();
    _openFromRoots(roots);
    await _synchronizeCoverOwners();
  }

  /// 打开/重开可写主副库并建表、reconcile；仅在已获得屏障许可（pre-arm
  /// 普通 init 或 draining 后的队列写）时调用。失败保留旧句柄。
  void _openFromRoots(List<String> roots) {
    final normalizedRoots =
        roots.where((root) => root.trim().isNotEmpty).toList(growable: false);
    if (normalizedRoots.isEmpty) {
      throw StateError('受管数据根为空，无法初始化阅读历史');
    }
    final primaryPath = managedDataFilePath(normalizedRoots.first, 'history.db');
    File(primaryPath).parent.createSync(recursive: true);

    final previousHasPrimary = _hasPrimaryDb;
    final previousDb = previousHasPrimary ? _db : null;
    final previousSecondaryDb = _secondaryDb;
    final previousLifecycle = _lifecycle;
    final previousRoots = _lastManagedRoots;
    Database? nextDb;
    Database? nextSecondaryDb;
    try {
      nextDb = sqlite3.open(primaryPath);
      _configureDatabase(nextDb);
      if (normalizedRoots.length > 1) {
        final secondaryPath =
            managedDataFilePath(normalizedRoots[1], 'history.db');
        if (File(secondaryPath).existsSync()) {
          final openedSecondaryDb = sqlite3.open(secondaryPath);
          try {
            _configureDatabase(openedSecondaryDb);
          } catch (_) {
            openedSecondaryDb.dispose();
            rethrow;
          }
          nextSecondaryDb = openedSecondaryDb;
        }
      }
      _db = nextDb;
      _hasPrimaryDb = true;
      _secondaryDb = nextSecondaryDb;
      _reconcileManagedHistoryStorage();
      _lifecycle = _HistoryManagerLifecycle.writable;
      _lastManagedRoots = List<String>.unmodifiable(normalizedRoots);
    } catch (_) {
      if (previousHasPrimary) {
        _db = previousDb!;
      }
      _hasPrimaryDb = previousHasPrimary;
      _secondaryDb = previousSecondaryDb;
      _lifecycle = previousLifecycle;
      _lastManagedRoots = previousRoots;
      if (nextDb != null && !identical(nextDb, previousDb)) {
        try {
          nextDb.dispose();
        } catch (_) {}
      }
      if (nextSecondaryDb != null &&
          !identical(nextSecondaryDb, previousSecondaryDb)) {
        try {
          nextSecondaryDb.dispose();
        } catch (_) {}
      }
      rethrow;
    }

    if (!identical(previousDb, nextDb)) {
      try {
        previousDb?.dispose();
      } catch (_) {}
    }
    if (!identical(previousSecondaryDb, nextSecondaryDb)) {
      try {
        previousSecondaryDb?.dispose();
      } catch (_) {}
    }
  }

  /// 冷启动 pending：只打开实际存在的 history.db（readOnly）；不建目录、
  /// 不建表/ALTER、不 reconcile、不写盘、不等待合并完成。
  Future<void> _initializeColdStartReadOnly() async {
    final roots = (await getManagedDataRoots())
        .where((root) => root.trim().isNotEmpty)
        .toList(growable: false);
    if (roots.isEmpty) {
      throw StateError('受管数据根为空，无法读取阅读历史');
    }
    Database? nextPrimary;
    Database? nextSecondary;
    try {
      final primaryPath = managedDataFilePath(roots.first, 'history.db');
      if (File(primaryPath).existsSync()) {
        nextPrimary =
            sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      }
      if (roots.length > 1) {
        final secondaryPath = managedDataFilePath(roots[1], 'history.db');
        if (File(secondaryPath).existsSync()) {
          nextSecondary =
              sqlite3.open(secondaryPath, mode: OpenMode.readOnly);
        }
      }
    } catch (_) {
      try {
        nextPrimary?.dispose();
      } catch (_) {}
      try {
        nextSecondary?.dispose();
      } catch (_) {}
      rethrow;
    }
    _secondaryDb = nextSecondary;
    if (nextPrimary != null) {
      _db = nextPrimary;
      _hasPrimaryDb = true;
    } else {
      _hasPrimaryDb = false;
    }
    _lastManagedRoots = List<String>.unmodifiable(roots);
    _lifecycle = _HistoryManagerLifecycle.coldStartReadOnly;
  }

  void dispose() {
    final barrier = HistoryWriteBarrier.instance;
    if (barrier.isBusy || barrier.isMergePending) {
      // 合并阶段不卸载可能被排队写/恢复使用的句柄；显式完成/恢复或测试
      // reset 后再 dispose。
      return;
    }
    unawaited(_synchronizeCoverOwners());
    try {
      if (_hasPrimaryDb) _db.dispose();
    } catch (_) {}
    try {
      _secondaryDb?.dispose();
    } catch (_) {}
    _secondaryDb = null;
    _hasPrimaryDb = false;
    _lifecycle = _HistoryManagerLifecycle.uninitialized;
    _lastManagedRoots = null;
  }

  void _configureDatabase(Database db) {
    db.execute("""
      create table if not exists history  (
        target text primary key,
        title text,
        subtitle text,
        cover text,
        time int,
        type int,
        ep int,
        page int,
        readEpisode text,
        max_page int
      );
    """);

    final res = db.select("""
      PRAGMA table_info(history);
    """);
    if (res.every((row) => row["name"] != "max_page")) {
      db.execute("""
        alter table history
        add column max_page int;
      """);
    }

    db.execute("""
      CREATE TABLE IF NOT EXISTS image_favorites (
        id TEXT,
        title TEXT NOT NULL,
        cover TEXT NOT NULL,
        ep INTEGER NOT NULL,
        page INTEGER NOT NULL,
        other TEXT NOT NULL,
        PRIMARY KEY (id, ep, page)
      );
    """);
  }

  bool _existsInDb(Database db, String target) {
    final res = db.select(
      """
      select 1 from history
      where target == ?
      limit 1;
    """,
      [target],
    );
    return res.isNotEmpty;
  }

  History? _findInDb(Database db, String target) {
    const sql = """
      select * from history
      where target == ?;
    """;
    onLookupForTesting?.call(sql, [target]);
    final res = db.select(sql, [target]);
    if (res.isEmpty) {
      return null;
    }
    return History.fromRow(res.first);
  }

  Database? _findDbContainingTarget(String target) {
    for (final db in databases) {
      if (_existsInDb(db, target)) {
        return db;
      }
    }
    return null;
  }

  void _upsertHistoryInDb(Database db, History item) {
    db.execute("""
      insert or replace into history
        (target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page)
      values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
    """, [
      item.target,
      item.title,
      item.subtitle,
      item.cover,
      item.time.millisecondsSinceEpoch,
      item.type.value,
      item.ep,
      item.page,
      item.readEpisode.join(','),
      item.maxPage,
    ]);
  }

  Database _preferredDbForHistoryTarget(
    String target, {
    Iterable<String> legacyTargets = const <String>[],
  }) {
    final normalizedTarget = target.trim();
    final existingDb = _findDbContainingTarget(normalizedTarget);
    if (existingDb != null) {
      return existingDb;
    }
    for (final legacyTarget in legacyTargets) {
      final normalizedLegacyTarget = legacyTarget.trim();
      if (normalizedLegacyTarget.isEmpty) {
        continue;
      }
      final legacyDb = _findDbContainingTarget(normalizedLegacyTarget);
      if (legacyDb != null) {
        return legacyDb;
      }
    }
    if (normalizedTarget.startsWith(_originalManagedHistoryPrefix) &&
        _secondaryDb != null) {
      return _secondaryDb!;
    }
    return _db;
  }

  bool _shouldExposeHistoryTarget(String target) {
    final normalizedTarget = target.trim();
    switch (managedDataSourceMode) {
      case managedDataSourceModeOriginalOnly:
        return !normalizedTarget.startsWith(_currentManagedHistoryPrefix);
      case managedDataSourceModeCurrentOnly:
        return !normalizedTarget.startsWith(_originalManagedHistoryPrefix);
      case managedDataSourceModeCurrentAndOriginal:
        return true;
      default:
        return true;
    }
  }

  void _reconcileManagedHistoryStorage() {
    final secondaryDb = _secondaryDb;
    if (secondaryDb == null) {
      return;
    }

    void moveManagedRows({
      required Database from,
      required Database to,
      required bool Function(String target) shouldMove,
    }) {
      final rows = from.select("""
        select * from history;
      """);
      for (final row in rows) {
        final item = History.fromRow(row);
        if (!shouldMove(item.target)) {
          continue;
        }
        final existing = _findInDb(to, item.target);
        if (existing == null || item.time.isAfter(existing.time)) {
          _upsertHistoryInDb(to, item);
        }
        from.execute("""
          delete from history
          where target == ?;
        """, [item.target]);
      }
    }

    moveManagedRows(
      from: _db,
      to: secondaryDb,
      shouldMove: (target) =>
          target.trim().startsWith(_originalManagedHistoryPrefix),
    );
    moveManagedRows(
      from: secondaryDb,
      to: _db,
      shouldMove: (target) =>
          target.trim().startsWith(_currentManagedHistoryPrefix),
    );
  }

  History? _findInAnyDb(String target) {
    for (final db in databases) {
      final found = _findInDb(db, target);
      if (found != null) return found;
    }
    return null;
  }

  /// 排队写已获得 barrier 许可后调用：等前置普通 init（若有）结束；冷启动
  /// 只读态/尚未打开时改用当前根升级为可写句柄（在许可内，无需等合并）。
  Future<void> _prepareGuardedWrite() async {
    final inFlight = _normalInitFuture;
    if (inFlight != null) {
      await inFlight;
    }
    if (_writableReady) return;
    final roots = _lastManagedRoots ?? await getManagedDataRoots();
    _openFromRoots(roots);
    unawaited(_synchronizeCoverOwners());
  }

  /// 同步删除/迁移在已通过 barrier 的同步检查后的惰性升级；不发起任何 await。
  void _ensureWritableForSyncWrite() {
    if (_writableReady) return;
    final roots = _lastManagedRoots;
    if (roots == null || roots.isEmpty) {
      throw StateError('阅读历史尚未初始化，无法执行同步写操作');
    }
    _openFromRoots(roots);
    unawaited(_synchronizeCoverOwners());
  }

  /// 历史库伴随表（`image_favorites`）或 Venera 历史导入这类**直接 SQL**
  /// 写者在已通过 `HistoryWriteBarrier` 的 idle/pre-arm 许可后调用：冷启动
  /// 只读态升级为可写句柄；不改变 barrier 状态。barrier busy 或 journal
  /// pending 时同样拒绝（fail-closed），避免调用方遗漏准入检查。
  void ensureWritableForDirectWrite() {
    final barrier = HistoryWriteBarrier.instance;
    if (!barrier.isIdle || barrier.isMergePending) {
      throw const HistoryWriteBlocked(
        '合并进行中，历史库写入暂不可用；请完成或恢复合并后再试',
        operation: 'direct-history-write',
      );
    }
    _ensureWritableForSyncWrite();
  }

  String? _resolveLegacyTargetForWrite(String target) {
    if (target.trim().isEmpty) return null;
    try {
      return HistoryWriteBarrier.instance.resolveWriteTarget(target);
    } on HistoryAliasResolutionException {
      rethrow;
    } on HistoryWriteBlocked {
      // 冲突/未处理的旧目标只是候选 legacy 行：不读也不写它，继续新目标。
      return null;
    }
  }

  void _saveHistoryRow(Database db, History item) {
    db.execute('''
      INSERT INTO history
        (target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(target) DO UPDATE SET
        title = excluded.title,
        subtitle = excluded.subtitle,
        cover = excluded.cover,
        time = excluded.time,
        type = excluded.type,
        ep = excluded.ep,
        page = excluded.page,
        readEpisode = excluded.readEpisode,
        max_page = excluded.max_page;
    ''', [
      item.target,
      item.title,
      item.subtitle,
      item.cover,
      item.time.millisecondsSinceEpoch,
      item.type.value,
      item.ep,
      item.page,
      item.readEpisode.join(','),
      item.maxPage,
    ]);
  }

  void _addHistoryResolved(
    History newItem, {
    required String resolvedTarget,
    required Iterable<String> legacyTargets,
  }) {
    final existing = _findInAnyDb(resolvedTarget);
    if (existing != null) {
      // 已存在的新 target：不覆盖主行进度；只并集已读集合、补空元数据、
      // 刷新最近打开时间（与旧 addHistory 的“已存在只改 time”兼容）。
      final db = _findDbContainingTarget(resolvedTarget)!;
      final mergedRead = <int>{
        ...existing.readEpisode,
        ...newItem.readEpisode,
      }.toList()
        ..sort();
      _saveHistoryRow(
        db,
        History(
          existing.type,
          DateTime.now(),
          existing.title.isNotEmpty ? existing.title : newItem.title,
          existing.subtitle.isNotEmpty ? existing.subtitle : newItem.subtitle,
          existing.cover.isNotEmpty ? existing.cover : newItem.cover,
          existing.ep,
          existing.page,
          resolvedTarget,
          Set<int>.from(mergedRead),
          existing.maxPage,
        ),
      );
      return;
    }
    final db = _preferredDbForHistoryTarget(
      resolvedTarget,
      legacyTargets: legacyTargets,
    );
    _upsertHistoryInDb(
      db,
      History(
        newItem.type,
        newItem.time,
        newItem.title,
        newItem.subtitle,
        newItem.cover,
        newItem.ep,
        newItem.page,
        resolvedTarget,
        newItem.readEpisode,
        newItem.maxPage,
      ),
    );
    unawaited(_synchronizeCoverOwners());
  }

  Future<void> addHistory(
    History newItem, {
    Iterable<String> legacyTargets = const <String>[],
  }) async {
    await HistoryWriteBarrier.instance.runAsyncWrite<void>(
      newItem.target,
      (resolvedTarget) async {
        await _prepareGuardedWrite();
        final resolvedLegacyTargets = <String>[];
        for (final legacyTarget in legacyTargets) {
          final resolved = _resolveLegacyTargetForWrite(legacyTarget);
          if (resolved == null ||
              resolved == resolvedTarget ||
              resolvedLegacyTargets.contains(resolved)) {
            continue;
          }
          resolvedLegacyTargets.add(resolved);
        }
        _addHistoryResolved(
          newItem,
          resolvedTarget: resolvedTarget,
          legacyTargets: resolvedLegacyTargets,
        );
      },
    );
  }

  /// 把 legacyTarget 行迁到 newTarget 的共用实现（目标已存在则不覆盖）。
  /// 调用方负责已经通过 barrier 检查/已在许可内，并使用解析后的 target。
  History? _migrateResolvedLegacyRow({
    required String legacyTarget,
    required String newTarget,
    required HistoryType type,
    required String title,
    required String subtitle,
    required String cover,
  }) {
    if (legacyTarget == newTarget) {
      return _findInAnyDb(newTarget);
    }
    final existing = _findInAnyDb(newTarget);
    if (existing != null) {
      return existing;
    }
    for (final db in databases) {
      final legacy = _findInDb(db, legacyTarget);
      if (legacy == null) {
        continue;
      }
      final migrated = History(
        type,
        legacy.time,
        title,
        subtitle,
        cover.isNotEmpty ? cover : legacy.cover,
        legacy.ep,
        legacy.page,
        newTarget,
        legacy.readEpisode,
        legacy.maxPage,
      );
      db.execute('BEGIN IMMEDIATE');
      try {
        _saveHistoryRow(db, migrated);
        db.execute(
          'DELETE FROM history WHERE target = ?;',
          [legacyTarget],
        );
        db.execute('COMMIT');
      } catch (_) {
        try {
          db.execute('ROLLBACK');
        } catch (_) {}
        rethrow;
      }
      unawaited(_synchronizeCoverOwners());
      return _findInAnyDb(newTarget) ?? migrated;
    }
    return null;
  }

  /// 旧同步迁移入口：保留签名；merge/journal 活跃时直接拒绝（不写旧行）。
  /// 普通异步路径用 [History.ensureForLocalRead] 的 barrier 包装。
  History? migrateLegacyTarget({
    required String legacyTarget,
    required String newTarget,
    required HistoryType type,
    required String title,
    required String subtitle,
    required String cover,
  }) {
    final barrier = HistoryWriteBarrier.instance;
    if (!barrier.isIdle || barrier.isMergePending) {
      throw const HistoryWriteBlocked(
        '合并进行中，暂不能迁移阅读历史；请完成或恢复合并后再试',
        operation: 'migrateLegacyTarget',
      );
    }
    final resolvedLegacy = barrier.resolveWriteTarget(legacyTarget);
    final resolvedNew = barrier.resolveWriteTarget(newTarget);
    if (resolvedLegacy == resolvedNew) {
      return findSync(resolvedNew);
    }
    _ensureWritableForSyncWrite();
    return _migrateResolvedLegacyRow(
      legacyTarget: resolvedLegacy,
      newTarget: resolvedNew,
      type: type,
      title: title,
      subtitle: subtitle,
      cover: cover,
    );
  }

  Future<void> saveReadHistory(History history,
      [bool updateMePage = true]) async {
    await HistoryWriteBarrier.instance.runAsyncWrite<void>(
      history.target,
      (resolvedTarget) async {
        await _prepareGuardedWrite();
        final existing = _findInAnyDb(resolvedTarget);
        final now = DateTime.now();
        if (existing != null) {
          // readEpisode 是累计已读集合：存储的并集绝不能因旧页面内存集合被
          // 整值覆盖而缩小。位置/最大页/时间取本次最新写入（即使为 0）；
          // 标题/封面/type 以既有主行为准，只补空。
          final mergedRead = <int>{
            ...existing.readEpisode,
            ...history.readEpisode,
          }.toList()
            ..sort();
          _saveHistoryRow(
            _findDbContainingTarget(resolvedTarget)!,
            History(
              existing.type,
              now,
              existing.title.isNotEmpty ? existing.title : history.title,
              existing.subtitle.isNotEmpty
                  ? existing.subtitle
                  : history.subtitle,
              existing.cover.isNotEmpty ? existing.cover : history.cover,
              history.ep,
              history.page,
              resolvedTarget,
              Set<int>.from(mergedRead),
              history.maxPage,
            ),
          );
        } else {
          _saveHistoryRow(
            _preferredDbForHistoryTarget(resolvedTarget),
            History(
              history.type,
              now,
              history.title,
              history.subtitle,
              history.cover,
              history.ep,
              history.page,
              resolvedTarget,
              history.readEpisode,
              history.maxPage,
            ),
          );
        }
      },
    );
    if (updateMePage) {
      Future.microtask(() {
        StateController.findOrNull<SimpleController>(tag: readingPreviewTag)
            ?.update();
      });
    }
  }

  /// 历史 JSON 导入（同步遍历旧契约）的前置检查。
  ///
  /// armed/writerHeld/draining 时导入的 `addHistory` 会进入写屏障 FIFO（由
  /// 释放后的 alias 解析落最终 target），**不在这里拒绝**；只有 barrier
  /// idle 但 journal 仍未完成（崩溃/停止待恢复）时，异步 Future 错误无法被
  /// 同步调用方捕获，才抛出可被 base.dart 捕获并提示的 [HistoryWriteBlocked]。
  void ensureImportAllowed() {
    final barrier = HistoryWriteBarrier.instance;
    if (barrier.isIdle && barrier.isMergePending) {
      throw const HistoryWriteBlocked(
        '合并进行中，阅读历史的导入暂不可用，请完成或恢复合并后再试',
        operation: 'import',
      );
    }
  }

  void readDataFromJson(dynamic json) {
    if (json is! List) return;
    ensureImportAllowed();
    final barrier = HistoryWriteBarrier.instance;
    final validateNow = barrier.isIdle;
    final queuedDuringMerge = !barrier.isIdle;
    for (final h in json) {
      if (h is Map<String, dynamic>) {
        final item = History.fromMap(h);
        // 合并排队期（armed/writerHeld/draining）不能因“旧行此刻还在”就
        // 跳过导入：旧行即将随合并删除、且导入要到 release 后才执行。全部
        // 交给 addHistory 的 FIFO，在放行时解析 alias 后落最终 target。
        if (queuedDuringMerge || find(item.target) == null) {
          // 校验（alias 环/超深/冲突旧 target）同步失败，避免 unawaited
          // addHistory 的 Future 错误逃逸；真正写入仍经 addHistory 的 barrier。
          // barrier 忙时 alias/冲突可能要到 release 后才确定，不能此时预解析。
          if (validateNow) barrier.resolveWriteTarget(item.target);
          addHistory(item);
        }
      }
    }
  }

  void _notifyHistoryChanged() {
    Future.microtask(() {
      StateController.findOrNull<SimpleController>(tag: "me_page")?.update();
    });
  }

  void clearHistory() {
    final barrier = HistoryWriteBarrier.instance;
    barrier.ensureDeletesAllowed();
    _ensureWritableForSyncWrite();
    for (final db in databases) {
      db.execute("delete from history;");
    }
    unawaited(_synchronizeCoverOwners());
    _notifyHistoryChanged();
  }

  void remove(String id) {
    final barrier = HistoryWriteBarrier.instance;
    barrier.ensureDeletesAllowed();
    final resolved = barrier.resolveWriteTarget(id);
    _ensureWritableForSyncWrite();
    for (final db in databases) {
      db.execute("""
        delete from history
        where target == ?;
      """, [resolved]);
    }
    unawaited(_synchronizeCoverOwners());
    _notifyHistoryChanged();
  }

  /// Removes several history rows in one pass.
  ///
  /// Mirrors [remove]'s shape on purpose: the delete is issued against **every**
  /// handle in [databases] (the primary DB plus the secondary one opened when
  /// `roots.length > 1`, see [init]). Deleting only from the primary would leave
  /// the secondary copy behind, so the row would reappear as soon as the source
  /// mode starts exposing that handle again.
  ///
  /// [_notifyHistoryChanged] fires once for the whole batch; callers own their
  /// own list refresh (the history page does not listen to `me_page`).
  void removeMany(Iterable<String> targets) {
    final normalized = <String>{
      for (final target in targets)
        if (target.trim().isNotEmpty) target.trim(),
    };
    if (normalized.isEmpty) {
      return;
    }
    final barrier = HistoryWriteBarrier.instance;
    barrier.ensureDeletesAllowed();
    final resolved = <String>{
      for (final target in normalized) barrier.resolveWriteTarget(target),
    };
    _ensureWritableForSyncWrite();
    for (final db in databases) {
      for (final target in resolved) {
        db.execute("""
          delete from history
          where target == ?;
        """, [target]);
      }
    }
    unawaited(_synchronizeCoverOwners());
    _notifyHistoryChanged();
  }

  History? findSync(String target) {
    return find(target);
  }

  History? find(String target) {
    if (!isInitialized) {
      return null;
    }
    // Filter before querying; single-item reads must not materialize the library.
    if (!_shouldExposeHistoryTarget(target)) {
      return null;
    }
    for (final db in databases) {
      final item = _findInDb(db, target);
      if (item != null) return item;
    }
    return null;
  }

  Map<String, History> findManySync(Iterable<String> targets) {
    if (!isInitialized) {
      return const <String, History>{};
    }
    final normalizedTargets = <String>{
      for (final target in targets)
        if (target.trim().isNotEmpty) target.trim(),
    };
    if (normalizedTargets.isEmpty) {
      return const <String, History>{};
    }

    final requested = normalizedTargets
        .where(_shouldExposeHistoryTarget)
        .toList(growable: false);
    if (requested.isEmpty) {
      return const <String, History>{};
    }

    // Keep getAll()'s cross-database merge semantics without reading unrelated
    // history rows. Chunk below SQLite's common bind-parameter limit.
    const batchSize = 500;
    final result = <String, History>{};
    for (final db in databases) {
      for (var offset = 0; offset < requested.length; offset += batchSize) {
        final end = offset + batchSize < requested.length
            ? offset + batchSize
            : requested.length;
        final batch = requested.sublist(offset, end);
        final placeholders = List<String>.filled(batch.length, '?').join(',');
        final sql = 'select * from history where target in ($placeholders);';
        onLookupForTesting?.call(sql, batch.cast<Object?>());
        for (final row in db.select(sql, batch)) {
          final item = History.fromRow(row);
          final existing = result[item.target];
          if (existing == null || item.time.isAfter(existing.time)) {
            result[item.target] = item;
          }
        }
      }
    }
    final ordered = result.values.toList()
      ..sort((a, b) => b.time.compareTo(a.time));
    return {for (final item in ordered) item.target: item};
  }

  List<History> getAll() {
    if (!isInitialized) {
      return const <History>[];
    }
    final merged = <String, History>{};
    for (final db in databases) {
      final res = db.select("""
        select * from history;
      """);
      for (final element in res) {
        final item = History.fromRow(element);
        if (!_shouldExposeHistoryTarget(item.target)) {
          continue;
        }
        final existing = merged[item.target];
        if (existing == null || item.time.isAfter(existing.time)) {
          merged[item.target] = item;
        }
      }
    }
    final items = merged.values.toList()
      ..sort((a, b) => b.time.compareTo(a.time));
    return items;
  }

  /// 「我」页面历史卡片最多展示的条数。
  static const int recentLimit = 20;

  /// 最近记录 **+ 全量条数**，一次 [getAll] 同时给出两者。
  ///
  /// 之所以要一起返回：`getRecent()` 的列表被截断在 [recentLimit]，
  /// 拿它的 `length` 当总数显示，数字会**永远停在 20**；而历史页用的是
  /// [getAll]，两处数字会对不上。分两次调用又会白跑一遍全量查询。
  ({List<History> recent, int total}) getRecentWithTotal() {
    final items = getAll();
    final recent =
        items.length <= recentLimit ? items : items.sublist(0, recentLimit);
    return (recent: recent, total: items.length);
  }

  List<History> getRecent() => getRecentWithTotal().recent;

  int count() {
    return getAll().length;
  }
}
