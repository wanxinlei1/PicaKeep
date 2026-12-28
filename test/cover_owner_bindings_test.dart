import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

History _history(String id, {int type = 2}) => History(HistoryType(type),
    DateTime(2026), 'Fixture', '', 'https://example.com/cover.jpg', 1, 1, id);

FavoriteItem _favorite(String id,
        {FavoriteType type = const FavoriteType(2)}) =>
    FavoriteItem(
      target: id,
      name: 'Fixture',
      coverPath: 'https://example.com/cover.jpg',
      author: '',
      type: type,
      tags: const [],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  late Directory workspace;
  late Directory root;
  HistoryManager? history;
  LocalFavoritesManager? favorites;
  late CoverLifecycleStore store;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('cover_owner_bindings_');
    SharedPreferences.setMockInitialValues({});
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
    store = await CoverLifecycleStore.forCurrentRoot();
  });

  setUp(() async {
    root = await workspace.createTemp('case_');
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    HistoryManager.cache = null;
    LocalFavoritesManager.cache = null;
    // 收藏写入口经组服务串行队列，结构操作要写 journal；组库与 pending 索引必须
    // 显式钉到本用例的临时目录，不能落到 ambient 根或 `App.dataPath`。
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    final db =
        sqlite3.open(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'));
    try {
      db.execute('DELETE FROM cover_refs; DELETE FROM cover_recovery; '
          'DELETE FROM cover_sources; DELETE FROM cover_works;');
    } finally {
      db.dispose();
    }
  });

  tearDown(() async {
    // 顺序是硬约束（06 §5.3.9）：先让组服务 settle 在飞操作并关 sidecar，再让
    // manager 在串行队列里关 legacy 句柄，最后复位服务单例供下一个用例重开。
    // HistoryManager 仍是同步 dispose；收藏管理器已是持久完成 Future。
    await LocalFavoriteGroupService.instance.dispose();
    history?.dispose();
    await favorites?.dispose();
    history = null;
    favorites = null;
    // dispose 会排一次账本发布，等它落完再让 tearDownAll 关账本。
    await coverOwnerBindingsSettledForTesting();
    await LocalFavoriteGroupService.instance.debugReset();
  });

  tearDownAll(() async {
    await store.close();
    PathProviderPlatform.instance = savedPaths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    await workspace.delete(recursive: true);
  });

  CoverIdentity identity(String source, String id) =>
      CoverIdentity.fromSource(source, id)!;

  /// 换受管根时让组服务与 manager 指向同一份根清单。
  ///
  /// 不这样做的话，manager 单独换根会触发服务按 **ambient** 根重开 sidecar，
  /// 组库位置就漂到注入目录之外。这里显式重开：先 settle 并关 sidecar，再按同一
  /// 临时 groupRoot/contextIndex 重新打开，最后重开 legacy 两库。
  Future<void> openRoots(List<String> roots) async {
    await LocalFavoriteGroupService.instance.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: roots,
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await favorites!.init(dataRoots: roots);
  }

  Future<List<CoverOwnerReference>> owners(String source, String id) async =>
      (await store.inspect(identity(source, id)))?.references ?? [];

  Future<CoverOwnerRecovery> recovery(CoverOwnerKind kind, String path) async =>
      (await store.recoveryStates()).singleWhere((state) =>
          state.kind == kind && state.scope == coverOwnerDatabaseScope(path));

  test('来源类型单独适配，不猜未知类型、本地路径和存储来源', () {
    expect(
        historyCoverOwnerIdentity(5, 'nhentai123'), identity('nhentai', '123'));
    expect(favoriteCoverOwnerIdentity(6, '123'), identity('nhentai', '123'));
    expect(favoriteCoverOwnerIdentity(9, 'pixiv123'), identity('pixiv', '123'));
    expect(favoriteCoverOwnerIdentity('pixiv'.hashCode, '123'),
        identity('pixiv', '123'));
    expect(historyCoverOwnerIdentity('Komiic'.hashCode, '123'),
        identity('komiic', '123'));
    expect(historyCoverOwnerIdentity(6, '123'), isNull);
    expect(favoriteCoverOwnerIdentity(5, '123'), isNull);
    expect(
        historyCoverOwnerIdentity(0, 'local_download::current_download::123'),
        identity('picacg', '123'));
    expect(
        historyCoverOwnerIdentity(
            2, 'local_download::original_download::jm123'),
        identity('jm', '123'));
    expect(favoriteCoverOwnerIdentity(0, 'local_album::D:/Fixture'), isNull);
    expect(favoriteCoverOwnerIdentity(2, 'https://unknown.test/123'), isNull);
    expect(favoriteCoverOwnerIdentity(9, 'declarative:installed:123'),
        CoverIdentity.fromSource('pixiv', '123', installationId: 'installed'));
  });

  test(
      'managed download wrappers bind by business type and preserve local aliases',
      () async {
    const localAlias = 'local_download::current_download::jm777';
    final localIdentity = localCoverIdentityForPath(
      p.join(root.path, 'local', 'work'),
      aliases: [localAlias],
    );
    final historyDb = sqlite3.open(p.join(root.path, 'managed-history.db'));
    final favoritesDb = sqlite3.open(p.join(root.path, 'managed-favorites.db'));
    try {
      historyDb.execute('CREATE TABLE history(target TEXT, type INT)');
      historyDb.execute('INSERT INTO history VALUES(?, ?)',
          ['local_download::current_download::jm123', 2]);
      historyDb.execute('INSERT INTO history VALUES(?, ?)', [localAlias, 2]);
      favoritesDb.execute('CREATE TABLE Folder(target TEXT, type INT)');
      favoritesDb.execute('INSERT INTO Folder VALUES(?, ?)',
          ['local_download::original_download::jm123', 2]);

      await synchronizeHistoryCoverOwners([historyDb]);
      await synchronizeFavoriteCoverOwners([favoritesDb]);
      await coverOwnerBindingsSettledForTesting();
    } finally {
      historyDb.dispose();
      favoritesDb.dispose();
    }

    final online = identity('jm', '123');
    final onlineReferences = (await store.inspect(online))!.references;
    expect(onlineReferences, hasLength(2));
    expect(onlineReferences.map((reference) => reference.kind).toSet(),
        {CoverOwnerKind.history, CoverOwnerKind.localFavorite});
    expect((await store.inspect(localIdentity))!.references.single.kind,
        CoverOwnerKind.history);
    expect(await store.inspect(identity('jm', '777')), isNull,
        reason: 'a known UUID alias must remain local rather than become JM');
  });

  test(
      'managed wrapper rejects mismatched source, unknown type, and malformed ids',
      () async {
    final db = sqlite3.open(p.join(root.path, 'rejected-managed-history.db'));
    try {
      db.execute('CREATE TABLE history(target TEXT, type INT)');
      db.execute('INSERT INTO history VALUES(?, ?)',
          ['local_download::current_download::pixiv123', 2]);
      db.execute('INSERT INTO history VALUES(?, ?)',
          ['local_download::current_download::123', 6]);
      db.execute('INSERT INTO history VALUES(?, ?)',
          ['local_download::current_download::', 2]);
      db.execute('INSERT INTO history VALUES(?, ?)',
          ['local_download::current_download::123::tail', 2]);
      db.execute('INSERT INTO history VALUES(?, ?)',
          ['local_download::pixiv::jm456', 2]);

      await synchronizeHistoryCoverOwners([db]);
      await coverOwnerBindingsSettledForTesting();
    } finally {
      db.dispose();
    }

    expect(await store.inspect(identity('jm', '123')), isNull);
    expect(await store.inspect(identity('pixiv', '123')), isNull);
    expect(await store.inspect(identity('jm', '456')), isNotNull,
        reason: 'the role segment must not override the declared JM type');
    final state = await recovery(CoverOwnerKind.history,
        p.join(root.path, 'rejected-managed-history.db'));
    expect(state.state, CoverRecoveryState.partial);
    expect(state.unresolvedCount, 4);
  });

  test('调用方 Zone 不再执行微任务，后续物理范围仍可完成发布', () async {
    final first = sqlite3.open(p.join(root.path, 'first.db'));
    final second = sqlite3.open(p.join(root.path, 'second.db'));
    try {
      for (final pair in [(first, '123'), (second, '456')]) {
        pair.$1.execute('CREATE TABLE history(target TEXT, type INT);');
        pair.$1.execute('INSERT INTO history VALUES(?, ?)', [pair.$2, 2]);
      }
      final abandonedMicrotasks = <void Function()>[];
      final firstPublication = runZoned(
        () => synchronizeHistoryCoverOwners([first]),
        zoneSpecification: ZoneSpecification(
            scheduleMicrotask: (self, parent, zone, task) =>
                abandonedMicrotasks.add(task)),
      );
      // 故意不再驱动旧调用方的微任务，模拟页面所属异步环境已经结束。
      await synchronizeHistoryCoverOwners([second])
          .timeout(const Duration(seconds: 3));
      await firstPublication.timeout(const Duration(seconds: 3));
      expect(await owners('jm', '123'), hasLength(1));
      expect(await owners('jm', '456'), hasLength(1));
    } finally {
      first.dispose();
      second.dispose();
    }
  });

  test('真实历史初始化恢复，新增、单删、批删和清空同步关联', () async {
    history = HistoryManager();
    await history!.init();
    await history!.addHistory(_history('123'));
    await history!.addHistory(_history('456'));
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '123'), hasLength(1));
    expect((await owners('jm', '123')).single.ownerId, jsonEncode([2, '123']));

    history!.dispose();
    await history!.init();
    expect(await owners('jm', '456'), hasLength(1));
    history!.remove('123');
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '123'), isEmpty);
    await history!.addHistory(_history('789'));
    history!.removeMany(['456', '789']);
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '456'), isEmpty);
    expect(await owners('jm', '789'), isEmpty);
    await history!.addHistory(_history('999'));
    history!.clearHistory();
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '999'), isEmpty);
    expect(
        (await recovery(
                CoverOwnerKind.history, p.join(root.path, 'history.db')))
            .state,
        CoverRecoveryState.complete);
  });

  test('历史扫描全部已打开数据库，UI 隐藏的未知本地条目仍计入恢复范围', () async {
    final primary = sqlite3.open(p.join(root.path, 'primary.db'));
    final secondary = sqlite3.open(p.join(root.path, 'secondary.db'));
    history =
        HistoryManager.withDatabasesForTesting(primary, secondary: secondary);
    await history!.addHistory(_history('123'));
    secondary
        .execute('INSERT INTO history(target, type) VALUES(?, ?)', ['456', 2]);
    primary.execute('INSERT INTO history(target, type) VALUES(?, ?)',
        ['local_download::current_download::local', 6]);
    setManagedDataSourceMode(managedDataSourceModeOriginalOnly);
    await synchronizeHistoryCoverOwners(history!.databases);
    expect(await owners('jm', '123'), hasLength(1));
    expect(await owners('jm', '456'), hasLength(1));
    final state =
        await recovery(CoverOwnerKind.history, p.join(root.path, 'primary.db'));
    expect(state.state, CoverRecoveryState.partial);
    expect(state.unresolvedCount, 1);
    expect((await owners('jm', '123')).single.scope,
        isNot((await owners('jm', '456')).single.scope));
  });

  test('历史未知条目令恢复保持 partial，不撤销旧关联；完整恢复后才能移除', () async {
    history = HistoryManager();
    await history!.init();
    await history!.addHistory(_history('123'));
    await coverOwnerBindingsSettledForTesting();
    await history!.addHistory(_history('unknown', type: 6));
    history!.remove('123');
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '123'), hasLength(1));
    expect(
        (await recovery(
                CoverOwnerKind.history, p.join(root.path, 'history.db')))
            .state,
        CoverRecoveryState.partial);
    history!.remove('unknown');
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '123'), isEmpty);
  });

  test('历史 SQL 扫描失败记 failed，不能当空范围清除旧关联', () async {
    history = HistoryManager();
    await history!.init();
    await history!.addHistory(_history('123'));
    await coverOwnerBindingsSettledForTesting();
    history!.database
        .execute('ALTER TABLE history RENAME COLUMN type TO old_type');
    await synchronizeHistoryCoverOwners(history!.databases);
    expect(await owners('jm', '123'), hasLength(1));
    expect(
        (await recovery(
                CoverOwnerKind.history, p.join(root.path, 'history.db')))
            .state,
        CoverRecoveryState.failed);
  });

  /// 用最小 history 表直接驱动扫描，逐条验证「确定无封面」判据。
  ///
  /// 只建 target/type/cover 三列：判据只依赖这三列，用真实 HistoryManager 建表
  /// 反而会把用例耦合到无关列上。
  Future<CoverOwnerRecovery> scanRows(
      String name, List<(String target, int type, String? cover)> rows) async {
    final path = p.join(root.path, name);
    final db = sqlite3.open(path);
    try {
      db.execute(
          'CREATE TABLE history(target TEXT PRIMARY KEY, type INT, cover TEXT)');
      for (final row in rows) {
        db.execute(
            'INSERT INTO history VALUES(?, ?, ?)', [row.$1, row.$2, row.$3]);
      }
      await synchronizeHistoryCoverOwners([db]);
      await coverOwnerBindingsSettledForTesting();
    } finally {
      db.dispose();
    }
    return recovery(CoverOwnerKind.history, path);
  }

  test('local_download 历史指向已不存在的本地封面时不计 unresolved', () async {
    // 现场形态：下载目录已被用户删除，cover 是本地缓存路径且文件确实不在。
    final missing = p.join(root.path, 'local_library_cache', 'covers', 'a.jpg');
    expect(File(missing).existsSync(), isFalse);
    final state = await scanRows('missing-cover.db', [
      ('local_download::current_download::[misoya] 屑魔女', 6, missing),
    ]);
    expect(state.state, CoverRecoveryState.complete);
    expect(state.unresolvedCount, 0);
  });

  test('local_download 历史指向仍存在的本地封面时计入 unresolved', () async {
    // 安全底线：封面文件还在就必须保护，不能因为身份解析不出就放行负向推断。
    final present =
        File(p.join(root.path, 'local_library_cache', 'covers', 'present.jpg'));
    await present.parent.create(recursive: true);
    await present.writeAsBytes(<int>[0x89, 0x50, 0x4E, 0x47]);
    expect(present.existsSync(), isTrue);
    final state = await scanRows('present-cover.db', [
      ('local_download::current_download::还活着的作品', 6, present.path),
    ]);
    expect(state.state, CoverRecoveryState.partial);
    expect(state.unresolvedCount, 1);
  });

  test('local_download 历史的 cover 是网络地址时计入 unresolved', () async {
    final state = await scanRows('remote-cover.db', [
      (
        'local_download::current_download::远端封面',
        6,
        'https://example.com/never-downloaded.jpg'
      ),
      // 非文件系统 URI 也不能当成「本地路径不存在」：existsSync 的 false 只说明
      // 没有这个文件名，证明不了这条记录没有封面。
      ('local_download::current_download::文件URI', 6, 'file:///tmp/x.jpg'),
    ]);
    expect(state.state, CoverRecoveryState.partial);
    expect(state.unresolvedCount, 2);
  });

  test('local_download 历史的 cover 为空时计入 unresolved', () async {
    final state = await scanRows('empty-cover.db', [
      ('local_download::current_download::空封面', 6, ''),
      ('local_download::current_download::无封面列值', 6, null),
    ]);
    expect(state.state, CoverRecoveryState.partial);
    expect(state.unresolvedCount, 2);
  });

  test('非 local_download 记录不适用无封面判据，行为不变', () async {
    // 普通在线记录即使 cover 指向的本地文件不存在，也不能被降级：它的封面
    // 可能来自网络或缓存，本地文件缺失证明不了「没有封面」。
    final missing = p.join(root.path, 'local_library_cache', 'covers', 'b.jpg');
    expect(File(missing).existsSync(), isFalse);
    final state = await scanRows('plain-cover.db', [
      ('jm123', 2, missing),
      ('unknown-a', 6, missing),
    ]);
    expect(state.state, CoverRecoveryState.partial);
    expect(state.unresolvedCount, 1);
    // 能正常解析的普通记录仍然产生关联，说明本次改动没有动主路径。
    expect(await owners('jm', '123'), hasLength(1));
  });

  test('仅阅读进度和收藏元数据变化不重扫关联，结构变更才重新核对', () async {
    history = HistoryManager();
    await history!.init();
    await history!.addHistory(_history('123'));
    await history!.addHistory(_history('456'));
    favorites = LocalFavoritesManager();
    await favorites!.init();
    await favorites!.createFolder('A');
    await favorites!.addComic('A', _favorite('123'));
    await favorites!.addComic('A', _favorite('456'));
    await coverOwnerBindingsSettledForTesting();

    // 外部变更只用于辨别是否发生全表扫描；普通元数据通知不应隐式接管它。
    history!.database.execute('DELETE FROM history WHERE target = ?', ['456']);
    final db = sqlite3.open(p.join(root.path, 'local_favorite.db'));
    try {
      db.execute('DELETE FROM A WHERE target = ?', ['456']);
      await history!.addHistory(_history('123'));
      await history!.saveReadHistory(_history('123'), false);
      await favorites!.editTags('123', 'A', ['Tag']);
      await favorites!.updateComicInfo('A', '123', FavoriteType.jm.key,
          name: 'Changed title', coverPath: 'https://example.com/new.jpg');
      favorites!.notifyFoldersChanged();
      await coverOwnerBindingsSettledForTesting();
      expect(await owners('jm', '456'), hasLength(2));

      history!.remove('123');
      await favorites!.deleteComic('A', _favorite('123'));
      await coverOwnerBindingsSettledForTesting();
      expect(await owners('jm', '456'), isEmpty);
    } finally {
      db.dispose();
    }
  });

  test('收藏同作品跨夹独立，删一夹不影响另一夹，改名与清空同步', () async {
    favorites = LocalFavoritesManager();
    await favorites!.init();
    await favorites!.createFolder('A');
    await favorites!.createFolder('B');
    await favorites!.addComic('A', _favorite('123'));
    await favorites!.addComic('B', _favorite('123'));
    await favorites!.addComic('B', _favorite('123', type: FavoriteType.pixiv));
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '123'), hasLength(2));
    expect(await owners('pixiv', '123'), hasLength(1));
    await favorites!.deleteComic('A', _favorite('123'));
    await coverOwnerBindingsSettledForTesting();
    expect((await owners('jm', '123')).single.ownerId,
        jsonEncode(['B', 2, '123']));
    await favorites!.rename('B', 'Renamed');
    await coverOwnerBindingsSettledForTesting();
    expect((await owners('jm', '123')).single.ownerId,
        jsonEncode(['Renamed', 2, '123']));
    await favorites!.deleteComicWithTarget('Renamed', '123', FavoriteType.jm);
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '123'), isEmpty);
    expect(await owners('pixiv', '123'), hasLength(1));
    await favorites!.deleteFolder('Renamed');
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('pixiv', '123'), isEmpty);
    await favorites!.createFolder('Clear');
    await favorites!.addComic('Clear', _favorite('999'));
    await favorites!.clearAll();
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '999'), isEmpty);
  });

  test('收藏初始化扫描双库，切成单库不会撤销未打开数据库的关联', () async {
    final secondary = await Directory(p.join(root.path, 'other')).create();
    favorites = LocalFavoritesManager();
    await openRoots([secondary.path]);
    await favorites!.createFolder('Original');
    await favorites!.addComic('Original', _favorite('456'));
    await openRoots([root.path, secondary.path]);
    await favorites!.createFolder('Current');
    await favorites!.addComic('Current', _favorite('123'));
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '456'), hasLength(1));
    await openRoots([root.path]);
    await favorites!.deleteFolder('Current');
    await coverOwnerBindingsSettledForTesting();
    expect(await owners('jm', '123'), isEmpty);
    expect(await owners('jm', '456'), hasLength(1));
  });

  test('收藏未知类型与 SQL 失败都保留旧关系，完整扫描恢复后才撤销', () async {
    favorites = LocalFavoritesManager();
    await favorites!.init();
    await favorites!.createFolder('A');
    await favorites!.addComic('A', _favorite('123'));
    await coverOwnerBindingsSettledForTesting();
    final db = sqlite3.open(p.join(root.path, 'local_favorite.db'));
    try {
      db.execute('INSERT INTO A(target,type) VALUES(?,?)', ['unknown', 5]);
      await favorites!.deleteComic('A', _favorite('123'));
      await coverOwnerBindingsSettledForTesting();
      expect(await owners('jm', '123'), hasLength(1));
      final state = await recovery(
          CoverOwnerKind.localFavorite, p.join(root.path, 'local_favorite.db'));
      expect(state.state, CoverRecoveryState.partial);
      expect(state.unresolvedCount, 1);
      db.execute('ALTER TABLE A RENAME COLUMN type TO old_type');
      await synchronizeFavoriteCoverOwners([db]);
      expect(await owners('jm', '123'), hasLength(1));
      expect(
          (await recovery(CoverOwnerKind.localFavorite,
                  p.join(root.path, 'local_favorite.db')))
              .state,
          CoverRecoveryState.failed);
      db.execute('ALTER TABLE A RENAME COLUMN old_type TO type');
      db.execute('DELETE FROM A');
      await synchronizeFavoriteCoverOwners([db]);
      expect(await owners('jm', '123'), isEmpty);
    } finally {
      db.dispose();
    }
  });

  test('收藏批量让出时请求切库，旧库完整提交后才换根，旧 scope 关联完整', () async {
    favorites = LocalFavoritesManager();
    await favorites!.init();
    await favorites!.createFolder('A');
    final oldRoot = root.path;
    final nextRoot = await Directory(p.join(root.path, 'next')).create();
    final rootsDuringBatch = <List<String>>[];
    Future<void>? switching;
    final result = await favorites!.addComicsToFolders(
        ['A'], List.generate(100, (index) => _favorite('$index')),
        onProgress: (done, total) {
      rootsDuringBatch.add(favorites!.rootPaths);
      // 新合同：切根请求先 settle 在飞操作，不中途换库。队列内只能排一个
      // `manager.init`（同一串行队列的下一棒）；在回调里调 openRoots 会 await
      // settleQueue，而当前批次正占着队首，自我等待死锁。
      if (done == 32) {
        switching = favorites!.init(dataRoots: [nextRoot.path]);
      }
    });
    expect(rootsDuringBatch, isNotEmpty);
    expect(rootsDuringBatch.every((roots) => roots.single == oldRoot), isTrue,
        reason: '批次运行期间（含请求切根之后）必须仍指向旧根');
    expect(result.addedRelations, 100);
    expect(result.allCompleted, isTrue);

    await switching;
    expect(favorites!.rootPaths, [nextRoot.path], reason: '切根请求最终必须真的完成');
    await coverOwnerBindingsSettledForTesting();
    // 旧根 100 条关系全部进入原 scope，没有被中途切库截断。
    expect(await owners('jm', '99'), hasLength(1));
    expect((await owners('jm', '99')).single.scope,
        coverOwnerDatabaseScope(p.join(oldRoot, 'local_favorite.db')));
    final old = sqlite3.open(p.join(oldRoot, 'local_favorite.db'));
    expect(old.select('SELECT * FROM A'), hasLength(100));
    old.dispose();
    final fresh = sqlite3.open(p.join(nextRoot.path, 'local_favorite.db'));
    expect(
        fresh
            .select("SELECT name FROM sqlite_master WHERE type='table'")
            .map((row) => row['name']),
        isNot(contains('A')),
        reason: '新根不得出现旧夹或被旧数据污染');
    fresh.dispose();
  });
}
