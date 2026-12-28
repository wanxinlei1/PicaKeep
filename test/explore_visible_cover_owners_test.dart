import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/cover_explore_owners.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/network/online_image/online_image_cache.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:sqlite3/open.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handle);

  final Future<ResponseBody> Function(RequestOptions) handle;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
          Stream<Uint8List>? requestStream, Future<void>? cancelFuture) =>
      handle(options);

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final cache = CoverCache.instance;
  final jm = CoverIdentity.fromSource('jm', '123')!;
  final pixiv = CoverIdentity.fromSource('pixiv', '456')!;
  final savedQuota = ImageDiskQuota.overrideForTesting;
  late Directory root;
  late CoverLifecycleStore store;
  late ImageDiskQuota quota;
  var caseNumber = 0;

  String url(String name) => 'https://explore-cover.invalid/$caseNumber/$name';

  Future<List<int>> read(Future<StreamImageLoadResult> pending) async =>
      (await pending).stream.expand((bytes) => bytes).toList();

  OnlineImageManager manager(
      Future<ResponseBody> Function(RequestOptions) handle) {
    final dio = Dio()..httpClientAdapter = _Adapter(handle);
    addTearDown(() => dio.close(force: true));
    return OnlineImageManager.forTesting(dio);
  }

  ResponseBody response(List<int> bytes) =>
      ResponseBody.fromBytes(bytes, 200, headers: {
        Headers.contentTypeHeader: ['image/png'],
        Headers.contentLengthHeader: ['${bytes.length}'],
      });

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    root = await Directory.systemTemp.createTemp('explore-visible-owners-');
    App.dataPath = p.join(root.path, 'data');
    App.cachePath = p.join(root.path, 'cache');
    await Directory(App.dataPath).create(recursive: true);
    await Directory(App.cachePath).create(recursive: true);
    quota = ImageDiskQuota(
        roots: () => [App.cachePath],
        idleLimitBytes: () => 500 << 20,
        space: (_) async => const ImageDiskSpace(16 << 30, 'fixture-volume'));
    ImageDiskQuota.overrideForTesting = quota;
  });

  setUp(() async {
    caseNumber++;
    final ledgerDirectory = Directory(p.join(App.dataPath, 'cover_lifecycle'));
    if (await ledgerDirectory.exists()) {
      await ledgerDirectory.delete(recursive: true);
    }
    CoverCacheGuard.managedPaths.clear();
    CoverCacheGuard.quotaExemptPaths.clear();
    CoverCacheGuard.metadataPaths.clear();
    store = await CoverLifecycleStore.forCurrentRoot();
    await store.beginOwnerRecoveryInventory([]);
    await cache.initialize();
  });

  tearDown(() async {
    await cache.flush();
    await quota.drain();
    await store.close();
  });

  tearDownAll(() async {
    ImageDiskQuota.overrideForTesting = savedQuota;
    await root.delete(recursive: true);
  });

  test('无列表快照的首次漫画和Pixiv可见封面建立独立归属并共享实体，重开仍保留', () async {
    var requests = 0;
    final images = manager((_) async {
      requests++;
      return response([1, 2, 3]);
    });
    final address = url('shared.png');
    expect(await store.inspect(jm), isNull);
    expect(await store.inspect(pixiv), isNull);

    await read(cache.loadNetwork(jm, address,
        manager: images, requestCategory: CoverOwnerKind.comicExplore));
    await read(cache.loadNetwork(pixiv, address,
        manager: images, requestCategory: CoverOwnerKind.illustrationExplore));

    expect(requests, 1);
    expect(await Directory(p.join(App.dataPath, 'explore_snapshots')).exists(),
        isFalse);
    final entity = (await store.listEntities()).single;
    expect(entity.workKeys, containsAll([jm.key, pixiv.key]));
    expect(
        entity.categories,
        containsAll([
          CoverOwnerKind.comicExplore,
          CoverOwnerKind.illustrationExplore,
        ]));
    final stats = await store.statistics();
    expect(stats.totalBytes, 3);
    for (final kind in [
      CoverOwnerKind.comicExplore,
      CoverOwnerKind.illustrationExplore,
    ]) {
      expect(stats.categories[kind]!.associationCount, 1);
      expect(stats.categories[kind]!.byteLength, 3);
    }

    await store.close();
    store = await CoverLifecycleStore.open(App.dataPath, sessionId: 'reopened');
    await store.beginOwnerRecoveryInventory([
      CoverOwnerKind.comicExplore,
      CoverOwnerKind.illustrationExplore,
    ]);
    await synchronizeExploreCoverOwners(
        directory: p.join(App.dataPath, 'explore_snapshots'),
        store: store,
        enumerate: true);
    expect(await store.isRecoveryComplete(), isTrue);
    expect((await store.inspect(jm))!.references.single.kind,
        CoverOwnerKind.comicExplore);
    expect((await store.inspect(pixiv))!.references.single.kind,
        CoverOwnerKind.illustrationExplore);
    expect((await store.inspectEntity(entity.key))!.retention,
        CoverRetention.persistent);
  });

  test('普通搜索详情请求不创建探索归属，缺少业务记录的其它分类也不被推测', () async {
    final images = manager((_) async => response([4, 5]));
    await read(cache.loadNetwork(jm, url('search.png'), manager: images));
    await read(cache.loadNetwork(pixiv, url('favorite.png'),
        manager: images, requestCategory: CoverOwnerKind.networkFavorite));
    expect((await store.inspect(jm))!.references, isEmpty);
    expect((await store.inspect(pixiv))!.references, isEmpty);
    expect(
        (await store.listEntities())
            .every((entity) => entity.retention == CoverRetention.session),
        isTrue);
  });

  test('分类清理后普通及其它分类请求不复活探索，仅当前明确探索请求重新激活', () async {
    final images = manager((_) async => response([6, 7, 8]));
    final address = url('clear.png');
    await read(cache.loadNetwork(jm, address,
        manager: images, requestCategory: CoverOwnerKind.comicExplore));
    await read(cache.loadNetwork(pixiv, address,
        manager: images, requestCategory: CoverOwnerKind.illustrationExplore));
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'history',
        references: [CoverReference(identity: jm, ownerId: jm.key)]);
    final entityKey = (await store.listEntities()).single.key;
    await cache.clear(category: CoverOwnerKind.comicExplore);
    await cache.clear(category: CoverOwnerKind.illustrationExplore);
    expect((await store.inspectEntity(entityKey))!.categories,
        [CoverOwnerKind.history]);
    await read(cache.loadNetwork(jm, address, manager: images));
    await read(cache.loadNetwork(pixiv, address,
        manager: images, requestCategory: CoverOwnerKind.networkFavorite));
    expect((await store.inspectEntity(entityKey))!.categories,
        [CoverOwnerKind.history]);
    await synchronizeExploreCoverOwners(
        directory: p.join(App.dataPath, 'explore_snapshots'), store: store);
    expect((await store.inspectEntity(entityKey))!.categories,
        [CoverOwnerKind.history]);

    await read(cache.loadNetwork(jm, address,
        manager: images, requestCategory: CoverOwnerKind.comicExplore));
    expect((await store.inspectEntity(entityKey))!.categories,
        containsAll([CoverOwnerKind.history, CoverOwnerKind.comicExplore]));
    expect((await store.inspectEntity(entityKey))!.categories,
        isNot(contains(CoverOwnerKind.illustrationExplore)));
    expect(
        (await store.inspect(jm))!.references.where(
            (reference) => reference.kind == CoverOwnerKind.comicExplore),
        hasLength(1));
  });

  test('首次探索请求在清理前开始而清理后返回，不得迟到创建归属', () async {
    final started = Completer<void>();
    final body = StreamController<Uint8List>();
    final images = manager((_) async {
      started.complete();
      return ResponseBody(body.stream, 200, headers: {
        Headers.contentTypeHeader: ['image/png'],
        Headers.contentLengthHeader: ['2'],
      });
    });
    final address = url('late.png');
    final pending = cache.loadNetwork(jm, address,
        manager: images, requestCategory: CoverOwnerKind.comicExplore);
    final rejected = expectLater(pending, throwsStateError);
    await started.future;
    await cache.clear(category: CoverOwnerKind.comicExplore);
    body.add(Uint8List.fromList([9, 10]));
    await body.close();
    await rejected;
    expect((await store.inspect(jm))!.references, isEmpty);
    expect(await store.listEntities(), isEmpty);

    final freshImages = manager((_) async => response([11, 12]));
    await read(cache.loadNetwork(jm, address,
        manager: freshImages, requestCategory: CoverOwnerKind.comicExplore));
    expect((await store.inspect(jm))!.references.single.kind,
        CoverOwnerKind.comicExplore);
  });

  test('声明式受限传输首次可见探索和缓存命中建立同一安装实例归属', () async {
    final declared = CoverIdentity.fromSource('sample', 'work',
        installationId: 'instance-a')!;
    final address = url('declarative.png');
    var requests = 0;
    Future<StreamImageLoadResult> load({CoverOwnerKind? category}) =>
        cache.loadValidatedSource(declared, address,
            scope: 'instance-a/account-a',
            isCurrent: () => true,
            requestCategory: category,
            load: () async {
              requests++;
              return StreamImageLoadResult(
                  stream: Stream.value([13, 14]), expectedTotalBytes: 2);
            });
    await read(load());
    expect((await store.inspect(declared))!.references, isEmpty);
    await read(load(category: CoverOwnerKind.comicExplore));
    await read(load(category: CoverOwnerKind.comicExplore));
    expect(requests, 1);
    expect((await store.inspect(declared))!.references, hasLength(1));
    final entity = (await store.entitiesForWork(declared)).single;
    expect(entity.categories, [CoverOwnerKind.comicExplore]);
    final cached = await OnlineImageCache.instance.get(
        'validated-cover::${CoverEntityKey.network(address, variant: 'validated:instance-a/account-a').key}');
    expect(cached, isNotNull);
  });

  test('后台发布即使带探索分类也不得创建可见浏览归属', () async {
    final file =
        await File(p.join(App.cachePath, 'background.png')).writeAsBytes([15]);
    final ticket = await store.beginEntityPublication(jm, 'background',
        requestCategory: CoverOwnerKind.comicExplore);
    expect(
        await store.mutateEntity(
            'background',
            (mutation) =>
                mutation.publish(ticket, path: file.path, byteLength: 1)),
        isTrue);
    expect((await store.inspect(jm))!.references, isEmpty);
    expect((await store.inspectEntity('background'))!.categories, isEmpty);
  });
}
