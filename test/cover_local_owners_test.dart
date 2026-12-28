import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_thumbnail_cache.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_download_root.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/privileged_storage_access.dart';
import 'package:picakeep/foundation/trash.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';
import 'package:picakeep/tools/read_history_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

const _info = PixivComicInfo(
    id: '42',
    title: '封面测试',
    author: '作者',
    authorId: '1',
    coverUrl: '',
    tags: [],
    description: '',
    pageCount: 1,
    illustType: 0,
    likeCount: 0,
    viewCount: 0,
    width: 10,
    height: 12,
    isOriginal: true,
    createDate: '',
    uploadDate: '',
    userId: '1');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedMode = managedDataSourceMode;
  final savedQuota = ImageDiskQuota.overrideForTesting;
  late Directory workspace;
  late Directory root;
  late CoverLifecycleStore store;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    SharedPreferences.setMockInitialValues({});
    workspace = await Directory.systemTemp.createTemp('local_cover_owners_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    store = await CoverLifecycleStore.forCurrentRoot();
    await store.beginOwnerRecoveryInventory([
      CoverOwnerKind.downloadQueue,
      CoverOwnerKind.downloadedWork,
      CoverOwnerKind.localWork
    ]);
  });
  setUp(() async {
    root = await workspace.createTemp('case_');
    appdata.settings[22] =
        (await Directory(p.join(root.path, 'current')).create()).path;
    appdata.settings[originalDownloadDirSettingIndex] = '';
    appdata.settings[localComicPathsSettingIndex] = '[]';
    appdata.settings[pixivDownloadDirSettingIndex] = p.join(root.path, 'pixiv');
    await Directory(effectivePixivDownloadRoot()).create(recursive: true);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });
  tearDown(() async {
    LocalTrashStore.instance.dispose();
    await flushLocalCoverOwnerPublications();
  });
  tearDownAll(() async {
    PixivLibrary.beforeFolderPurge = null;
    PixivLibrary.onFolderStorageChanged = null;
    downloadMigrationOnVerifiedMove = null;
    await closeCoverLifecycleFixture();
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    ImageDiskQuota.overrideForTesting = savedQuota;
    await workspace.delete(recursive: true);
  });

  test('本地 UUID 持久查询、内移与删除后路径复用相互隔离', () async {
    final from = p.join(root.path, '旧图集');
    final to = p.join(root.path, '新图集');
    final first =
        localCoverIdentityForPath(from, aliases: ['local_album::$from']);
    expect(localCoverIdentityForPath(from), first);
    relocateLocalCoverIdentities(from, to);
    expect(localCoverIdentityForPath(to), first);
    expect(localCoverIdentityForAlias('local_album::$from'), first);
    expect(localCoverIdentityForAlias(localCoverReference(first)), first);
    expect(localCoverCurrentPath(first), p.normalize(to).toLowerCase());
    final replacement = localCoverIdentityForPath(from);
    expect(replacement, isNot(first));
    forgetLocalCoverLocation(to);
    expect(localCoverCurrentPath(first), isNull);
    expect(localCoverIdentityForPath(to), isNot(first));
    expect(localCoverIdentityForAlias('local_album::$from'), first);
  });

  test('新本地历史与收藏使用 UUID，内移兼容旧引用且路径复用不混入旧历史', () async {
    final albums = await Directory(p.join(root.path, '本地图集')).create();
    final from = await Directory(p.join(albums.path, '原作品')).create();
    await File(p.join(from.path, '1.png'))
        .writeAsBytes(img.encodePng(img.Image(width: 8, height: 12)));
    appdata.settings[localComicPathsSettingIndex] =
        encodeLocalComicPathList([albums.path]);
    final manager = LocalLibraryManager();
    await manager.refresh();
    final original = manager.findCachedById('local_album::${from.path}')!;
    final reference = localCoverReferenceForItem(original);
    expect(reference, startsWith('local_work::'));
    expect(original.createLocalReadingData().id, reference);
    expect(original.createLocalReadingData().downloadId, original.id);
    expect(FavoriteItem.fromDownloadedItem(original, coverPath: '').target,
        reference);
    expect(historyCoverOwnerIdentity(7, reference),
        downloadedCoverIdentity(original));
    expect(favoriteCoverOwnerIdentity(0, reference),
        downloadedCoverIdentity(original));
    final db = sqlite3.openInMemory();
    final savedHistory = HistoryManager.cache;
    final history = HistoryManager.withDatabasesForTesting(db);
    HistoryManager.cache = history;
    try {
      await history.addHistory(History(HistoryType.localAlbum, DateTime.now(),
          '旧标题', '', '', 0, 3, original.id));
      await ensureHistoryBeforeRead(original);
      expect(history.findSync(reference)?.page, 3);
      expect(history.findSync(original.id), isNull);
      final to = p.join(albums.path, '移后作品');
      await from.rename(to);
      relocateLocalCoverIdentities(from.path, to);
      await manager.refresh();
      expect(manager.findCachedById(reference)?.fileSystemPath, to);
      expect(manager.findCachedById(original.id)?.fileSystemPath, to);
      await Directory(from.path).create();
      await File(p.join(from.path, '1.png'))
          .writeAsBytes(img.encodePng(img.Image(width: 12, height: 8)));
      await manager.refresh();
      final replacement = (await manager.getAll())
          .singleWhere((item) => item.fileSystemPath == from.path);
      final replacementReference = localCoverReferenceForItem(replacement);
      expect(replacementReference, isNot(reference));
      await ensureHistoryBeforeRead(replacement);
      expect(history.findSync(replacementReference)?.page, 0);
      expect(history.findSync(reference)?.page, 3);
      expect(manager.findCachedById(original.id)?.fileSystemPath, to);
      await Directory(to).delete(recursive: true);
      forgetLocalCoverLocation(to);
      await manager.refresh();
      expect(manager.findCachedById(reference), isNull);
      expect(manager.findCachedById(original.id), isNull);
      expect(manager.findCachedById(replacementReference), isNotNull);
    } finally {
      await flushCoverOwnerPublications();
      HistoryManager.cache = savedHistory;
      db.dispose();
    }
  });

  test('未获证实的外部移动不按文件名或内容合并身份', () {
    final a = localCoverIdentityForPath(p.join(root.path, 'A', '42.zip'));
    final b = localCoverIdentityForPath(p.join(root.path, 'B', '42.zip'));
    expect(a, isNot(b));
  });

  test('真实在线队列暂停、失败、重开仍保留，显式移除后解除', () async {
    final queueRoot = p.join(root.path, 'queue');
    final manager = OnlineDownloadManager.forTesting(downloadRoot: queueRoot);
    manager.pauseAll();
    await manager.enqueuePixiv(_info);
    final identity = CoverIdentity.fromSource('pixiv', '42')!;
    final scope =
        coverOwnerDatabaseScope(p.join(queueRoot, 'download_queue.json'));
    List<CoverOwnerReference> queueOwners(CoverLifecycleRecord? record) =>
        record?.references
            .where((ref) =>
                ref.kind == CoverOwnerKind.downloadQueue && ref.scope == scope)
            .toList() ??
        [];
    expect(queueOwners(await store.inspect(identity)), hasLength(1));
    manager.tasks.single.error = '断网';
    await manager.persistQueue();
    final restored = OnlineDownloadManager.forTesting(downloadRoot: queueRoot);
    restored.pauseAll();
    await restored.loadQueue(strict: true);
    expect(restored.tasks.single.paused, isTrue);
    expect(restored.tasks.single.error, '断网');
    expect(queueOwners(await store.inspect(identity)), hasLength(1));
    restored.removeAll([restored.tasks.single.id]);
    await restored.persistQueue();
    expect(queueOwners(await store.inspect(identity)), isEmpty);
  });

  test('坏队列读取失败不会撤销旧引用', () async {
    final queueRoot = p.join(root.path, 'broken_queue');
    final manager = OnlineDownloadManager.forTesting(downloadRoot: queueRoot);
    manager.pauseAll();
    await manager.enqueuePixiv(_info);
    await File(p.join(queueRoot, 'download_queue.json'))
        .writeAsString('[broken');
    final restored = OnlineDownloadManager.forTesting(downloadRoot: queueRoot);
    await expectLater(restored.loadQueue(strict: true), throwsFormatException);
    final scope =
        coverOwnerDatabaseScope(p.join(queueRoot, 'download_queue.json'));
    expect(
        (await store.inspect(CoverIdentity.fromSource('pixiv', '42')!))!
            .references
            .any((ref) => ref.scope == scope),
        isTrue);
    expect(
        (await store.recoveryStates())
            .singleWhere((state) => state.scope == scope)
            .state,
        CoverRecoveryState.failed);
  });

  test('完整恢复包含列表隐藏的当前根、原应用根和本地图集归档', () async {
    final original = await Directory(p.join(root.path, 'original')).create();
    appdata.settings[originalDownloadDirSettingIndex] = original.path;
    setManagedDataSourceMode(managedDataSourceModeOriginalOnly);
    for (final entry in [(appdata.settings[22], '51'), (original.path, '52')]) {
      final comic = CustomDownloadedItem(
          id: 'pixiv${entry.$2}',
          name: '测试',
          subTitle: '',
          tags: [],
          sourceKey: 'pixiv',
          sourceName: 'Pixiv',
          cover: '',
          comicId: entry.$2,
          downloadedEps: [0]);
      final db = sqlite3.open(p.join(entry.$1, 'download.db'));
      db.execute(
          'CREATE TABLE download(id TEXT PRIMARY KEY,title TEXT,subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
      db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)',
          [comic.id, comic.name, '', 1, '作品', 1.0, jsonEncode(comic.toJson())]);
      db.dispose();
    }
    final albums = await Directory(p.join(root.path, 'albums')).create();
    final album = await Directory(p.join(albums.path, '图集')).create();
    await File(p.join(album.path, '1.png')).writeAsBytes([1, 2, 3]);
    final archive =
        await File(p.join(albums.path, '画集.zip')).writeAsBytes([1, 2, 3]);
    appdata.settings[localComicPathsSettingIndex] =
        encodeLocalComicPathList([albums.path]);
    await LocalLibraryManager().synchronizeCoverOwners();
    for (final id in ['51', '52']) {
      expect(
          (await store.inspect(CoverIdentity.fromSource('pixiv', id)!))!
              .references
              .any((ref) => ref.kind == CoverOwnerKind.downloadedWork),
          isTrue);
    }
    for (final path in [album.path, archive.path]) {
      expect(
          (await store.inspect(localCoverIdentityForPath(path)))!
              .references
              .any((ref) => ref.kind == CoverOwnerKind.localWork),
          isTrue);
    }
  });

  test('回收站的 Pixiv 与 pending 记录仍归属原在线作品', () async {
    final comic = CustomDownloadedItem(
        id: 'pixiv61',
        name: '测试',
        subTitle: '',
        tags: [],
        sourceKey: 'pixiv',
        sourceName: 'Pixiv',
        cover: '',
        comicId: '61',
        downloadedEps: [0]);
    await LocalTrashStore.instance.upsert(LocalTrashRecordData(
        id: 'owner_test_pending',
        state: localTrashStatePending,
        itemKind: 'album',
        itemId: comic.id,
        title: comic.name,
        subtitle: '',
        cover: '',
        sourceLabel: 'Pixiv',
        originalPath: p.join(root.path, 'old'),
        trashedPath: '',
        deletedAtMillis: 1,
        sizeBytes: 1,
        snapshotJson: jsonEncode(comic.toJson())));
    await LocalLibraryManager().synchronizeTrashCoverOwners();
    expect(
        (await store.inspect(CoverIdentity.fromSource('pixiv', '61')!))!
            .references
            .any((ref) => ref.ownerId == 'owner_test_pending'),
        isTrue);
    final scope =
        coverOwnerDatabaseScope(LocalTrashStore.instance.databasePath);
    expect(
        (await store.recoveryStates())
            .singleWhere((state) => state.scope == scope)
            .state,
        CoverRecoveryState.partial);
    await LocalTrashStore.instance.delete('owner_test_pending');
    await LocalLibraryManager().synchronizeTrashCoverOwners();
  });

  test('严格目录读取将失败与真实空目录区分', () async {
    expect(await PrivilegedStorageAccess.listDirectoryEntriesStrict(root.path),
        isNotEmpty);
    final empty = await Directory(p.join(root.path, 'empty')).create();
    expect(await PrivilegedStorageAccess.listDirectoryEntriesStrict(empty.path),
        isEmpty);
    await expectLater(
        PrivilegedStorageAccess.listDirectoryEntriesStrict(
            p.join(root.path, 'missing')),
        throwsA(isA<FileSystemException>()));
  });

  for (final keepChild in [false, true]) {
    test(
        keepChild
            ? '批量设置移除父根会退休关联，仍配置的子根保留一类封面'
            : '真实设置移除根会退休关联和来源，历史所需缓存降为二类且原件保留', () async {
      final manager = LocalLibraryManager();
      final albums = await Directory(p.join(root.path, 'configured')).create();
      final album = await Directory(p.join(albums.path, 'album')).create();
      final bytes = img.encodePng(img.Image(width: 8, height: 12));
      final original =
          await File(p.join(album.path, 'cover.png')).writeAsBytes(bytes);
      final archive =
          await File(p.join(albums.path, 'album.zip')).writeAsBytes([1, 2]);
      await manager.setConfiguredLocalComicPaths([
        albums.path,
        if (keepChild) album.path,
      ]);
      await manager.synchronizeCoverOwners();
      final identity = localCoverIdentityForPath(album.path);
      final archiveIdentity = localCoverIdentityForPath(archive.path);
      final scope = coverOwnerDatabaseScope(albums.path);
      await store.replaceOwnerScope(
          kind: CoverOwnerKind.history,
          scope: 'configuration-history-${root.path}',
          references: [
            CoverReference(identity: identity, ownerId: 'album'),
            CoverReference(identity: archiveIdentity, ownerId: 'archive'),
          ]);
      final derivative = File(
          p.join(App.cachePath, 'configured-${p.basename(root.path)}.png'));
      final publish = await CoverCache.instance.prepareLocalDerivativePublisher(
          identity,
          sourceId: localCoverSourceId(identity, album.path));
      await publish(derivative.path, () async {
        await derivative.parent.create(recursive: true);
        await derivative.writeAsBytes(bytes);
      });
      // 模拟上一会话的归档来源：来源映射已经落盘，本轮没有对应内存条目。
      final archiveCover =
          File(p.join(App.cachePath, 'archive-${p.basename(root.path)}.png'));
      await archiveCover.writeAsBytes(bytes);
      final archiveSource = localCoverSourceId(archiveIdentity, archive.path);
      await CoverCache.instance.registerLocalDisplay(archiveIdentity,
          sourceId: archiveSource, path: archiveCover.path, generated: true);
      final identities = sqlite3
          .open(p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db'));
      identities.execute('INSERT OR REPLACE INTO local_displays VALUES(?,?,?)',
          [archiveSource, archiveIdentity.key, archive.path]);
      identities.dispose();
      expect((await store.entitiesForWork(identity)).single.retention,
          CoverRetention.local);
      expect((await store.entitiesForWork(archiveIdentity)).single.retention,
          CoverRetention.local);
      if (keepChild) {
        await manager.setConfiguredLocalComicPaths([album.path]);
      } else {
        await manager.removeConfiguredLocalComicPath(albums.path);
      }
      expect(
          (await store.recoveryStates()).any((state) =>
              state.scope == scope &&
              [CoverOwnerKind.localWork, CoverOwnerKind.downloadedWork]
                  .contains(state.kind)),
          isFalse);
      expect((await store.inspect(archiveIdentity))!.sources, isEmpty);
      expect((await store.entitiesForWork(archiveIdentity)).single.retention,
          CoverRetention.persistent);
      expect((await store.entitiesForWork(identity)).single.retention,
          keepChild ? CoverRetention.local : CoverRetention.persistent);
      if (!keepChild) expect((await store.inspect(identity))!.sources, isEmpty);
      final retained = await CoverCache.instance.loadRetained(archiveIdentity);
      expect(await retained!.stream.expand((chunk) => chunk).toList(), bytes);
      expect(await original.readAsBytes(), bytes);
      expect(await archive.readAsBytes(), [1, 2]);
      expect(await derivative.readAsBytes(), bytes);
      expect(localCoverCurrentPath(identity), isNotNull);
    });
  }

  test('根暂时无法读取不会退休，用户之后明确移除才解除旧关联', () async {
    final manager = LocalLibraryManager();
    final configured =
        await Directory(p.join(root.path, 'temporarily-missing')).create();
    await File(p.join(configured.path, 'cover.png'))
        .writeAsBytes(img.encodePng(img.Image(width: 8, height: 12)));
    await manager.setConfiguredLocalComicPaths([configured.path]);
    await manager.synchronizeCoverOwners();
    final identity = localCoverIdentityForPath(configured.path);
    final scope = coverOwnerDatabaseScope(configured.path);
    final outside = '${configured.path}-external';
    await configured.rename(outside);
    await manager.synchronizeCoverOwners();
    expect(await store.hasOwnerScopeReferences(CoverOwnerKind.localWork, scope),
        isTrue);
    expect(
        (await store.recoveryStates())
            .singleWhere((state) =>
                state.kind == CoverOwnerKind.localWork && state.scope == scope)
            .state,
        CoverRecoveryState.failed);
    expect((await store.inspect(identity))!.sources, isNotEmpty);
    // 恢复权限/目录后再次同步应重新枚举同一 scope，打开屏障；不能要求重启。
    await Directory(outside).rename(configured.path);
    await manager.synchronizeCoverOwners();
    expect(
        (await store.recoveryStates())
            .singleWhere((state) =>
                state.kind == CoverOwnerKind.localWork && state.scope == scope)
            .state,
        CoverRecoveryState.complete);
    expect(await store.hasOwnerScopeReferences(CoverOwnerKind.localWork, scope),
        isTrue);
    // 再次模拟目录暂时消失，确认“明确移除”断言仍针对原始故障场景，
    // 而不是把恢复后的目录误当成外部文件。
    await Directory(configured.path).rename(outside);
    await manager.synchronizeCoverOwners();
    expect(
        (await store.recoveryStates())
            .singleWhere((state) =>
                state.kind == CoverOwnerKind.localWork && state.scope == scope)
            .state,
        CoverRecoveryState.failed);
    await manager.removeConfiguredLocalComicPath(configured.path);
    expect(await store.hasOwnerScopeReferences(CoverOwnerKind.localWork, scope),
        isFalse);
    expect((await store.recoveryStates()).any((state) => state.scope == scope),
        isFalse);
    expect((await store.inspect(identity))!.sources, isEmpty);
    expect(await Directory(outside).exists(), isTrue);
  });

  test('需要历史封面但来源缺图时拒绝删除并保留原件', () async {
    final directory = await Directory(p.join(root.path, '无封面作品')).create();
    await File(p.join(directory.path, '原件.dat')).writeAsString('原件');
    final item = LocalLibraryComicItem(
        itemId: 'local_album::${directory.path}',
        originalId: directory.path,
        type: DownloadType.favorite,
        name: '无封面',
        subTitle: '',
        tags: [],
        sourceDisplayName: '图集',
        fileSystemPath: directory.path,
        episodeFiles: {},
        downloadedEps: [],
        eps: [],
        localCoverPath: null,
        localStorageExists: true,
        canDelete: true,
        aliases: [directory.path]);
    final identity = downloadedCoverIdentity(item)!;
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: directory.path,
        references: [CoverReference(identity: identity, ownerId: 'history')]);
    final result = await TrashManager.instance.forceDeletePermanently(item);
    expect(result.error, deleteFailureCoverPreservation);
    expect(await directory.exists(), isTrue);
    expect(await File(p.join(directory.path, '原件.dat')).readAsString(), '原件');
  });

  test('永久删除成功前转存历史所需封面，解除本地来源后仍可读', () async {
    final directory = await Directory(p.join(root.path, '有封面作品')).create();
    final bytes = img.encodePng(img.Image(width: 8, height: 12));
    final original =
        await File(p.join(directory.path, 'cover.png')).writeAsBytes(bytes);
    final item = LocalLibraryComicItem(
        itemId: 'local_album::${directory.path}',
        originalId: directory.path,
        type: DownloadType.favorite,
        name: '有封面',
        subTitle: '',
        tags: [],
        sourceDisplayName: '图集',
        fileSystemPath: directory.path,
        episodeFiles: {
          0: [original.path]
        },
        downloadedEps: [0],
        eps: ['一'],
        localCoverPath: original.path,
        localStorageExists: true,
        canDelete: true,
        aliases: [directory.path]);
    final identity = downloadedCoverIdentity(item)!;
    await registerLocalCoverSource(identity, directory.path, original.path);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: directory.path,
        references: [CoverReference(identity: identity, ownerId: 'history')]);
    final result = await TrashManager.instance.forceDeletePermanently(item);
    expect(result.error, isNull);
    expect(await directory.exists(), isFalse);
    final entities = await store.entitiesForWork(identity);
    expect(entities, hasLength(1));
    expect(entities.single.retention, CoverRetention.persistent);
    expect(await File(entities.single.path).readAsBytes(), bytes);
    expect(localCoverIdentityForPath(directory.path), isNot(identity));
  });

  test('真实缩略图发布登记一类，删除来源后的迟到回调不能复活', () async {
    final directory = await Directory(p.join(root.path, '衍生来源')).create();
    final original = await File(p.join(directory.path, 'cover.png'))
        .writeAsBytes(img.encodePng(img.Image(width: 16, height: 24)));
    final identity = localCoverIdentityForPath(directory.path);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: directory.path,
        references: [CoverReference(identity: identity, ownerId: 'local')]);
    await registerLocalCoverSource(identity, directory.path, original.path);
    final publish = await CoverCache.instance.prepareLocalDerivative(identity,
        sourceId: localCoverSourceId(identity, directory.path));
    CoverThumbnailCache.nativeAvailableForTesting = false;
    try {
      final thumbnail = await CoverThumbnailCache.prepareDisplay(
          original.path, 96,
          canContinue: () => true, onPublished: publish);
      expect(thumbnail, isNotNull);
      final before = await store.entitiesForWork(identity);
      expect(before, hasLength(1));
      expect(before.single.path, thumbnail);
      expect(before.single.retention, CoverRetention.local);
      await removeLocalCoverSource(identity, directory.path);
      await publish(thumbnail!);
      expect((await store.entitiesForWork(identity)).single.retention,
          isNot(CoverRetention.local));
    } finally {
      CoverThumbnailCache.nativeAvailableForTesting = null;
      await CoverThumbnailCache.waitForMaintenanceForTesting();
    }
  });

  test('来源解除发生在正式发布前时，缩略图守卫阻止迟到文件落盘', () async {
    final directory = await Directory(p.join(root.path, '发布守卫')).create();
    final original = await File(p.join(directory.path, 'cover.png'))
        .writeAsBytes(img.encodePng(img.Image(width: 24, height: 32)));
    final identity = localCoverIdentityForPath(directory.path);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: directory.path,
        references: [CoverReference(identity: identity, ownerId: 'local')]);
    await registerLocalCoverSource(identity, directory.path, original.path);
    final publish = await CoverCache.instance.prepareLocalDerivativePublisher(
        identity,
        sourceId: localCoverSourceId(identity, directory.path));
    String? destination;
    CoverThumbnailCache.nativeAvailableForTesting = false;
    try {
      final thumbnail =
          await CoverThumbnailCache.prepareDisplay(original.path, 192,
              canContinue: () => true,
              onPublish: (path, action) async {
                destination = path;
                await removeLocalCoverSource(identity, directory.path);
                await publish(path, action);
              });
      expect(thumbnail, isNull);
      expect(destination, isNotNull);
      expect(await File(destination!).exists(), isFalse);
      expect(await original.exists(), isTrue);
    } finally {
      CoverThumbnailCache.nativeAvailableForTesting = null;
      await CoverThumbnailCache.waitForMaintenanceForTesting();
    }
  });

  test('Pixiv 整文件夹回收、还原与永久删除保留同一在线作品关系', () async {
    final library = PixivLibrary(effectivePixivDownloadRoot());
    await library.initialize();
    final folder = await library.createFolder('封面文件夹');
    final work = await Directory(p.join(folder.path, '作品')).create();
    final bytes = img.encodePng(img.Image(width: 8, height: 12));
    await File(p.join(work.path, 'cover.png')).writeAsBytes(bytes);
    final item = CustomDownloadedItem(
        id: 'pixiv88',
        name: '作品',
        subTitle: '',
        tags: [],
        sourceKey: 'pixiv',
        sourceName: 'Pixiv',
        cover: '',
        comicId: '88',
        downloadedEps: [0]);
    final db = PixivLibrary.openDownloads(folder.path);
    db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)',
        [item.id, item.name, '', 1, '作品', 1.0, jsonEncode(item.toJson())]);
    db.dispose();
    final identity = CoverIdentity.fromSource('pixiv', '88')!;
    await LocalLibraryManager().synchronizeCoverOwners();
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: work.path,
        references: [CoverReference(identity: identity, ownerId: 'history')]);
    await library.removeFolder(folder.id, keepWorks: false, useTrash: true);
    expect(await work.exists(), isFalse);
    final trashed = library.trashedFolders().single;
    final payload = jsonDecode(trashed['payload'] as String) as Map;
    final quarantine = payload['quarantine'] as String;
    expect(
        (await store.inspect(identity))!.references.any((ref) =>
            ref.kind == CoverOwnerKind.downloadedWork &&
            ref.scope == coverOwnerDatabaseScope(quarantine)),
        isTrue);
    await library.restoreFolder(trashed['id'] as String);
    expect(await work.exists(), isTrue);
    expect(
        (await store.inspect(identity))!.references.any((ref) =>
            ref.kind == CoverOwnerKind.downloadedWork &&
            ref.scope == coverOwnerDatabaseScope(folder.path)),
        isTrue);
    await library.removeFolder(folder.id, keepWorks: false, useTrash: false);
    expect(await work.exists(), isFalse);
    expect(
        (await store.inspect(identity))!
            .references
            .any((ref) => ref.kind == CoverOwnerKind.history),
        isTrue);
    final preserved = (await store.entitiesForWork(identity))
        .where((entity) => entity.retention == CoverRetention.persistent)
        .toList();
    expect(preserved, isNotEmpty);
    expect(await File(preserved.first.path).readAsBytes(), bytes);
  });
}
