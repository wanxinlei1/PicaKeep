import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/lost_downloads.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_pipeline/derived_image_store.dart';
import 'package:picakeep/network/online_image/online_image_cache.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:sqlite3/open.dart';
import 'support/http_image_fixture.dart';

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
  late Directory workspace;
  late ImageDiskQuota quota;
  late CoverLifecycleStore store;
  var caseNumber = 0;

  String url(String name) => 'https://cover.invalid/$caseNumber/$name.png';
  Future<List<int>> read(Future<StreamImageLoadResult> future) async =>
      (await future).stream.expand((chunk) => chunk).toList();

  OnlineImageManager manager(
      Future<ResponseBody> Function(RequestOptions) handle) {
    final dio = Dio()..httpClientAdapter = _Adapter(handle);
    addTearDown(() => dio.close(force: true));
    return OnlineImageManager.forTesting(dio);
  }

  ResponseBody response(List<int> bytes) =>
      ResponseBody.fromBytes(bytes, 200, headers: {
        Headers.contentTypeHeader: ['image/png'],
        Headers.contentLengthHeader: ['${bytes.length}']
      });

  Future<void> own(CoverOwnerKind kind, CoverIdentity identity,
          [String owner = 'owner']) =>
      store.replaceOwnerScope(
          kind: kind,
          scope: 'scope-${kind.name}',
          references: [CoverReference(identity: identity, ownerId: owner)]);

  Future<File> managedFile(String name, List<int> bytes) async {
    final file = File(p.join(App.cachePath, 'local', name));
    await file.parent.create(recursive: true);
    return file.writeAsBytes(bytes, flush: true);
  }

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace =
        await Directory.systemTemp.createTemp('cover-cache-integration-');
    App.dataPath = p.join(workspace.path, 'data');
    App.cachePath = p.join(workspace.path, 'cache');
    await Directory(App.dataPath).create(recursive: true);
    await Directory(App.cachePath).create(recursive: true);
    quota = ImageDiskQuota(
        roots: () =>
            [App.cachePath, p.join(App.dataPath, 'cover_lifecycle', 'files')],
        idleLimitBytes: () => 500 << 20,
        space: (_) async => const ImageDiskSpace(16 << 30, 'fixture-volume'));
    ImageDiskQuota.overrideForTesting = quota;
  });

  setUp(() async {
    caseNumber++;
    await quota.drain();
    await (await CoverLifecycleStore.forCurrentRoot()).close();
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

  tearDownAll(() async {
    await quota.drain();
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    ImageDiskQuota.overrideForTesting = savedQuota;
    await workspace.delete(recursive: true);
  });

  test('真实网络实体跨作品与分类共享，分类清理只解除本分类申请', () async {
    await own(CoverOwnerKind.history, jm);
    await own(CoverOwnerKind.localFavorite, pixiv);
    var requests = 0;
    final images = manager((_) async {
      requests++;
      return response([1, 2, 3]);
    });
    final address = url('shared');
    expect(
        await read(cache.loadNetwork(jm, address, manager: images)), [1, 2, 3]);
    expect(await read(cache.loadNetwork(pixiv, address, manager: images)),
        [1, 2, 3]);
    final entity = (await store.listEntities()).single;
    expect(entity.workKeys, hasLength(2));
    expect(requests, 1);
    await cache.clear(category: CoverOwnerKind.history);
    expect((await store.inspect(jm))!.references, hasLength(1));
    expect((await store.inspectEntity(entity.key))!.categories,
        [CoverOwnerKind.localFavorite]);
    expect(await File(entity.path).readAsBytes(), [1, 2, 3]);
  });

  test('全局手动清理保留本地展示物与原件', () async {
    await own(CoverOwnerKind.localWork, jm);
    await own(CoverOwnerKind.history, jm);
    final generated = await managedFile('generated-$caseNumber.png', [4, 5, 6]);
    final original =
        await File(p.join(workspace.path, 'original-$caseNumber.png'))
            .writeAsBytes([7, 8, 9]);
    await cache.registerLocalDisplay(jm,
        sourceId: 'generated', path: generated.path, generated: true);
    await cache.registerLocalDisplay(jm,
        sourceId: 'original', path: original.path, generated: false);
    await cache.clear();
    expect(await generated.readAsBytes(), [4, 5, 6]);
    expect(await original.readAsBytes(), [7, 8, 9]);
    expect((await store.listEntities()).single.retention, CoverRetention.local);
    expect(CoverCacheGuard.quotaExemptPaths,
        contains(CoverCacheGuard.key(generated.path)));
  });

  test('迟到网络发布被清理拒绝，同时保住已有有效body和metadata', () async {
    await own(CoverOwnerKind.history, jm);
    final subscribed = Completer<void>();
    final body =
        StreamController<Uint8List>(onListen: () => subscribed.complete());
    final images =
        manager((_) async => ResponseBody(body.stream, 200, headers: {
              Headers.contentTypeHeader: ['image/png']
            }));
    final address = url('late');
    final pending = cache.loadNetwork(jm, address, manager: images);
    final rejected = expectLater(pending, throwsStateError);
    await subscribed.future;
    final diskIdentity = images.cacheIdentityFor(address,
        maximumBytes: CoverCache.maximumNetworkBytes);
    final family = p.join(App.cachePath, 'online_images',
        OnlineImageCache.instance.keyForUrl(diskIdentity));
    final oldBody = File('$family.png');
    await oldBody.writeAsBytes([11, 12, 13], flush: true);
    final oldMeta = File('$family.json');
    final metadata = jsonEncode(
        {'extension': 'png', 'contentType': 'image/png', 'length': 3});
    await oldMeta.writeAsString(metadata, flush: true);
    expect(await OnlineImageCache.instance.get(diskIdentity), isNotNull);
    await cache.clear(category: CoverOwnerKind.history);
    body.add(Uint8List.fromList([90, 91]));
    await body.close();
    await rejected;
    expect(await oldBody.readAsBytes(), [11, 12, 13]);
    expect(await oldMeta.readAsString(), metadata);
    expect(await OnlineImageCache.instance.get(diskIdentity), isNotNull);
  });

  test('同URL请求头和重定向策略隔离，作品兜底不能跨账号读取网络实体', () async {
    await own(CoverOwnerKind.history, jm);
    final requests = <(String, bool)>[];
    final images = manager((request) async {
      final cookie = '${request.headers['Cookie']}';
      requests.add((cookie, request.followRedirects));
      return response(
          [cookie == 'account-a' ? 1 : 2, request.followRedirects ? 3 : 4]);
    });
    final address = url('private');
    expect(
        await read(cache.loadNetwork(jm, address,
            headers: {'Cookie': 'account-a'}, manager: images)),
        [1, 3]);
    expect(
        await read(cache.loadNetwork(jm, address,
            headers: {'Cookie': 'account-b'}, manager: images)),
        [2, 3]);
    expect(
        await read(cache.loadNetwork(jm, address,
            headers: {'Cookie': 'account-a'},
            followRedirects: false,
            manager: images)),
        [1, 4]);
    expect(requests,
        [('account-a', true), ('account-b', true), ('account-a', false)]);
    expect((await store.entitiesForWork(jm)).map((entry) => entry.path).toSet(),
        hasLength(3));
    expect(await cache.loadRetained(jm), isNull);
  });

  test('不同作品加入同一网络作业后等待清理，所有旧请求都不能复活', () async {
    await own(CoverOwnerKind.history, jm);
    await own(CoverOwnerKind.localFavorite, pixiv);
    final entered = Completer<void>();
    final body = StreamController<Uint8List>();
    var requests = 0;
    final images = manager((_) async {
      requests++;
      entered.complete();
      return ResponseBody(body.stream, 200, headers: {
        Headers.contentTypeHeader: ['image/png']
      });
    });
    final address = url('join');
    final first = cache.loadNetwork(jm, address, manager: images);
    final firstRejected = expectLater(first, throwsStateError);
    await entered.future;
    final second = cache.loadNetwork(pixiv, address, manager: images);
    final secondRejected = expectLater(second, throwsStateError);
    // 排空第二个调用在真实账本中已排队的加入操作。
    await Future<void>.delayed(Duration.zero);
    await cache.clear();
    body.add(Uint8List.fromList([1, 2, 3]));
    await body.close();
    await Future.wait([firstRejected, secondRejected]);
    expect(requests, 1);
    expect(await store.listEntities(), isEmpty);
    expect((await store.inspect(jm))!.references, hasLength(1));
    expect((await store.inspect(pixiv))!.references, hasLength(1));
  });

  test('账本切换时加入失败仍释放等待者，旧生产者结束后同查询可重试', () async {
    final entered = Completer<void>();
    final firstBody = StreamController<Uint8List>();
    var requests = 0;
    final images = manager((_) async {
      requests++;
      if (requests == 1) {
        entered.complete();
        return ResponseBody(firstBody.stream, 200, headers: {
          Headers.contentTypeHeader: ['image/png']
        });
      }
      return response([74, 75, 76]);
    });
    final address = url('join-ledger-switch');
    final first = cache.loadNetwork(jm, address, manager: images);
    await entered.future;

    // 让第二个消费者使用新账本加入旧生产者，必须失败；第一个消费者仍
    // 持有共享任务，因此失败的加入者不能提前移除 _loads 映射。
    await store.close();
    store = await CoverLifecycleStore.forCurrentRoot();
    await store.beginOwnerRecoveryInventory([]);
    final second = cache.loadNetwork(pixiv, address, manager: images);
    await expectLater(second, throwsA(isA<ArgumentError>()));

    firstBody.add(Uint8List.fromList([71, 72, 73]));
    await firstBody.close();
    await expectLater(first, throwsA(anything));

    // 旧生产者结束后，共享映射已退出；重试必须重新取得新响应并完成新账本发布。
    expect(await read(cache.loadNetwork(pixiv, address, manager: images)),
        [74, 75, 76]);
    expect(requests, 2);
  });

  test('启动只回收上一会话三类，使用中的实体及当前会话结果保留', () async {
    await store.close();
    final previous =
        await CoverLifecycleStore.open(App.dataPath, sessionId: 'previous');
    final old = await managedFile('old-session-$caseNumber.png', [1]);
    final busy = await managedFile('busy-session-$caseNumber.png', [2]);
    for (final entry in [(old, 'old'), (busy, 'busy')]) {
      final ticket = await previous.beginEntityPublication(jm, entry.$2);
      await previous.mutateEntity(
          entry.$2,
          (mutation) =>
              mutation.publish(ticket, path: entry.$1.path, byteLength: 1));
    }
    await previous.close();
    store = await CoverLifecycleStore.forCurrentRoot();
    await store.beginOwnerRecoveryInventory([]);
    await cache.initialize();
    final lease = await store.acquireEntityLease('busy');
    final fresh = await managedFile('fresh-session-$caseNumber.png', [3]);
    final ticket = await store.beginEntityPublication(jm, 'fresh');
    await store.mutateEntity(
        'fresh',
        (mutation) =>
            mutation.publish(ticket, path: fresh.path, byteLength: 1));
    await cache.collectPreviousSession();
    expect(await old.exists(), isFalse);
    expect(await busy.exists(), isTrue);
    expect(await fresh.exists(), isTrue);
    await lease.release();
    await cache.collectPreviousSession();
    expect(await busy.exists(), isFalse);
    expect(await fresh.exists(), isTrue);
  });

  test('删除原件前转存成功，删除后历史可独立读取真实副本', () async {
    await own(CoverOwnerKind.downloadedWork, jm);
    await own(CoverOwnerKind.history, jm);
    final original =
        await File(p.join(workspace.path, 'delete-original-$caseNumber.png'))
            .writeAsBytes([8, 7, 6]);
    await cache.registerLocalDisplay(jm,
        sourceId: 'download', path: original.path, generated: false);
    final release =
        await cache.preserveBeforeDelete(jm, coverPath: original.path);
    await original.delete();
    await cache.unregisterLocalDisplay(jm, sourceId: 'download');
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: 'scope-downloadedWork',
        references: []);
    final retained = await cache.loadRetained(jm);
    expect(retained, isNotNull);
    expect(await retained!.stream.expand((chunk) => chunk).toList(), [8, 7, 6]);
    expect((await store.entitiesForWork(jm)).single.retention,
        CoverRetention.persistent);
    await release();
  });

  test('关联恢复尚未完整时，无已知引用也必须先保留再删除来源', () async {
    await store.beginOwnerRecoveryInventory([CoverOwnerKind.history]);
    expect(await store.isRecoveryComplete(), isFalse);
    expect(await store.inspect(jm), isNull);
    final original =
        await File(p.join(workspace.path, 'unrecovered-$caseNumber.png'))
            .writeAsBytes([21, 22, 23]);
    final release =
        await cache.preserveBeforeDelete(jm, coverPath: original.path);
    final entity = (await store.entitiesForWork(jm)).single;
    try {
      expect(entity.path, isNot(original.path));
      expect(entity.leased, isTrue);
      await original.delete();
      expect(await File(entity.path).readAsBytes(), [21, 22, 23]);
      expect((await store.inspect(jm))!.references, isEmpty);
      // 恢复结束后仍由删除流程持有租约，清理不能抢先移除唯一副本。
      await store.markOwnerKindEnumerated(CoverOwnerKind.history,
          complete: true);
      expect(await store.isRecoveryComplete(), isTrue);
      await cache.clear();
      expect(await File(entity.path).exists(), isTrue);
    } finally {
      await release();
    }
    await release();
    await cache.clear();
    expect(await File(entity.path).exists(), isFalse);
  });

  test('丢失下载入口离线复用删除前保留封面，不依赖失效下载路径', () async {
    await own(CoverOwnerKind.history, jm);
    final original = await File(p.join(workspace.path, 'lost-$caseNumber.png'))
        .writeAsBytes([19, 20, 21]);
    final release =
        await cache.preserveBeforeDelete(jm, coverPath: original.path);
    await original.delete();
    await release();
    final provider = await resolveLostDownloadCover(LostDownloadEntry(
      item: DownloadedJmComic(
          comicId: '123', name: '丢失正文', downloadedChapters: [1]),
      absoluteDirectory: p.join(workspace.path, 'missing-download'),
      sizeMb: 1,
      kind: LostDownloadKind.directoryMissing,
    ));
    expect(provider, isNotNull);
    expect(
        await (await loadWorkCoverProvider(provider))
            .stream
            .expand((chunk) => chunk)
            .toList(),
        [19, 20, 21]);
    expect((await store.entitiesForWork(jm)).single.retention,
        CoverRetention.persistent);
  });

  test('已有独立保留副本时，原封面缺失仍可持租约完成删除', () async {
    await own(CoverOwnerKind.history, jm);
    final original =
        await File(p.join(workspace.path, 'preserved-$caseNumber.png'))
            .writeAsBytes([31, 32, 33]);
    final firstRelease =
        await cache.preserveBeforeDelete(jm, coverPath: original.path);
    await firstRelease();
    final entity = (await store.entitiesForWork(jm)).single;
    expect(entity.leased, isFalse);
    await original.delete();
    final release =
        await cache.preserveBeforeDelete(jm, coverPath: original.path);
    try {
      expect((await store.inspectEntity(entity.key))!.leased, isTrue);
      await cache.clear(category: CoverOwnerKind.history);
      expect(await File(entity.path).readAsBytes(), [31, 32, 33]);
      final retained =
          await cache.loadRetained(jm, requestCategory: CoverOwnerKind.history);
      expect(retained, isNotNull);
      expect(await retained!.stream.expand((chunk) => chunk).toList(),
          [31, 32, 33]);
    } finally {
      await release();
    }
    expect((await store.inspectEntity(entity.key))!.leased, isFalse);
    await cache.clear(category: CoverOwnerKind.history);
    expect(await File(entity.path).exists(), isFalse);
  });

  test('受限源真实磁盘缓存复用，同 URL 的安装与账号 scope 相互隔离', () async {
    await own(CoverOwnerKind.history, jm);
    final address = url('validated-scopes');
    final requests = <String>[];
    Future<StreamImageLoadResult> load(String scope, List<int> bytes) =>
        cache.loadValidatedSource(jm, address,
            scope: scope,
            isCurrent: () => true,
            load: () async {
              requests.add(scope);
              return StreamImageLoadResult(
                  stream: Stream.value(bytes),
                  expectedTotalBytes: bytes.length);
            });
    const firstScope = 'installation-a/account-a';
    expect(await read(load(firstScope, [1, 2])), [1, 2]);
    expect(await read(load(firstScope, [99])), [1, 2]);
    expect(await read(load('installation-a/account-b', [3, 4])), [3, 4]);
    expect(await read(load('installation-b/account-a', [5, 6])), [5, 6]);
    expect(requests,
        [firstScope, 'installation-a/account-b', 'installation-b/account-a']);
    final entities = await store.entitiesForWork(jm);
    expect(entities.map((entity) => entity.path).toSet(), hasLength(3));
    final diskIdentity =
        'validated-cover::${CoverEntityKey.network(address, variant: 'validated:$firstScope').key}';
    final cached = await OnlineImageCache.instance.get(diskIdentity);
    expect(cached, isNotNull);
    expect(await cached!.file.readAsBytes(), [1, 2]);
  });

  test('受限源失效后既不能命中旧缓存，也不能消费先前取得的旧流', () async {
    await own(CoverOwnerKind.history, jm);
    final address = url('validated-stale');
    var current = true;
    var requests = 0;
    Future<StreamImageLoadResult> load() =>
        cache.loadValidatedSource(jm, address,
            scope: 'installation/account',
            isCurrent: () => current,
            load: () async {
              requests++;
              return StreamImageLoadResult(stream: Stream.value([7, 8, 9]));
            });
    expect(await read(load()), [7, 8, 9]);
    final pendingRead = await load();
    current = false;
    try {
      await expectLater(load(), throwsStateError);
      await expectLater(pendingRead.stream.expand((chunk) => chunk).toList(),
          throwsStateError);
      expect(requests, 1);
    } finally {
      await pendingRead.cancel?.call();
    }
    expect((await store.entitiesForWork(jm)).single.leased, isFalse);
  });

  test('受限源清理前开始的旧流不能落盘，清理后新请求可重新发布', () async {
    await own(CoverOwnerKind.history, jm);
    final address = url('validated-late');
    const scope = 'installation/account';
    final subscribed = Completer<void>();
    final body =
        StreamController<List<int>>(onListen: () => subscribed.complete());
    final pending = cache.loadValidatedSource(jm, address,
        scope: scope,
        isCurrent: () => true,
        load: () async => StreamImageLoadResult(stream: body.stream));
    final rejected = expectLater(pending, throwsStateError);
    await subscribed.future;
    await cache.clear(category: CoverOwnerKind.history);
    body.add([41, 42]);
    await body.close();
    await rejected;
    final diskIdentity =
        'validated-cover::${CoverEntityKey.network(address, variant: 'validated:$scope').key}';
    expect(await OnlineImageCache.instance.get(diskIdentity), isNull);
    expect(await store.entitiesForWork(jm), isEmpty);
    expect(
        await read(cache.loadValidatedSource(jm, address,
            scope: scope,
            requestCategory: CoverOwnerKind.history,
            isCurrent: () => true,
            load: () async =>
                StreamImageLoadResult(stream: Stream.value([43, 44])))),
        [43, 44]);
    expect((await store.entitiesForWork(jm)).single.categories,
        [CoverOwnerKind.history]);
  });

  test('分类清理不顺带删除无关的上一会话和当前会话实体', () async {
    await store.close();
    final previous = await CoverLifecycleStore.open(App.dataPath,
        sessionId: 'unrelated-previous');
    final old = await managedFile('unrelated-old-$caseNumber.png', [51]);
    final previousTicket =
        await previous.beginEntityPublication(pixiv, 'unrelated-old');
    await previous.mutateEntity(
        'unrelated-old',
        (mutation) =>
            mutation.publish(previousTicket, path: old.path, byteLength: 1));
    await previous.close();
    store = await CoverLifecycleStore.forCurrentRoot();
    await store.beginOwnerRecoveryInventory([]);
    await cache.initialize();
    final fresh = await managedFile('unrelated-fresh-$caseNumber.png', [52]);
    final currentTicket =
        await store.beginEntityPublication(pixiv, 'unrelated-fresh');
    await store.mutateEntity(
        'unrelated-fresh',
        (mutation) =>
            mutation.publish(currentTicket, path: fresh.path, byteLength: 1));
    await cache.refreshProtection();
    await own(CoverOwnerKind.history, jm);
    final images = manager((_) async => response([53, 54]));
    await read(
        cache.loadNetwork(jm, url('clear-only-history'), manager: images));
    final related = (await store.entitiesForWork(jm)).single;
    // 在线存储给新文件的五秒交接租约属于“在用保护”，先等真实交接结束。
    final deadline = DateTime.now().add(const Duration(seconds: 7));
    while (DerivedImageStore.isPathLeased(related.path) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(DerivedImageStore.isPathLeased(related.path), isFalse);
    expect(await cache.clear(category: CoverOwnerKind.history), 2);
    expect(await File(related.path).exists(), isFalse);
    expect(await old.readAsBytes(), [51]);
    expect(await fresh.readAsBytes(), [52]);
    expect((await store.listEntities()).map((entity) => entity.key).toSet(),
        {'unrelated-old', 'unrelated-fresh'});
    expect((await store.inspect(jm))!.references, hasLength(1));
  });

  test('探索清理后普通或收藏请求不复活，明确探索请求才复活探索申请', () async {
    await own(CoverOwnerKind.comicExplore, jm);
    await own(CoverOwnerKind.localFavorite, jm);
    final images = manager((_) async => response([61, 62]));
    final address = url('category-revival');

    await read(cache.loadNetwork(jm, address,
        manager: images, requestCategory: CoverOwnerKind.comicExplore));
    await cache.clear(category: CoverOwnerKind.comicExplore);
    expect((await store.entitiesForWork(jm)).single.categories,
        [CoverOwnerKind.localFavorite]);

    // 搜索/详情不携带分类；收藏页只可重新申请收藏分类。
    await read(cache.loadNetwork(jm, address, manager: images));
    expect((await store.entitiesForWork(jm)).single.categories,
        [CoverOwnerKind.localFavorite]);
    await read(cache.loadNetwork(jm, address,
        manager: images, requestCategory: CoverOwnerKind.localFavorite));
    expect((await store.entitiesForWork(jm)).single.categories,
        [CoverOwnerKind.localFavorite]);

    await read(cache.loadNetwork(jm, address,
        manager: images, requestCategory: CoverOwnerKind.comicExplore));
    expect(
        (await store.entitiesForWork(jm)).single.categories,
        containsAll(<CoverOwnerKind>[
          CoverOwnerKind.localFavorite,
          CoverOwnerKind.comicExplore,
        ]));
  });

  test('旧网络路径的清理回调不能删除已发布的新路径', () async {
    await own(CoverOwnerKind.history, jm);
    var value = 0;
    final images = manager((_) async => response([++value]));
    final address = url('replacement');
    await read(cache.loadNetwork(jm, address, manager: images));
    final old = (await store.entitiesForWork(jm)).single.path;
    await images.invalidateImage(address,
        maximumBytes: CoverCache.maximumNetworkBytes);
    expect(await read(cache.loadNetwork(jm, address, manager: images)), [2]);
    final current = (await store.entitiesForWork(jm)).single.path;
    expect(current, isNot(old));
    expect(await CoverCacheGuard.delete(old, manual: true), isNot(isTrue));
    expect(await File(current).readAsBytes(), [2]);
  });

  test('缩略图正式发布继承开始代际，清理或来源删除后不会写入正式文件', () async {
    await own(CoverOwnerKind.localWork, jm);
    final original =
        await File(p.join(workspace.path, 'thumb-source-$caseNumber.png'))
            .writeAsBytes([1, 2]);
    await cache.registerLocalDisplay(jm,
        sourceId: 'source', path: original.path, generated: false);
    final lateClear =
        await cache.prepareLocalDerivativePublisher(jm, sourceId: 'source');
    final target = File(p.join(App.cachePath, 'late-thumb-$caseNumber.png'));
    await cache.clear(category: CoverOwnerKind.history);
    var writes = 0;
    await expectLater(
        lateClear(target.path, () async {
          writes++;
          await target.writeAsBytes([3]);
        }),
        throwsStateError);
    expect(writes, 0);
    final lateDelete =
        await cache.prepareLocalDerivativePublisher(jm, sourceId: 'source');
    await cache.unregisterLocalDisplay(jm, sourceId: 'source');
    await expectLater(
        lateDelete(target.path, () async {
          writes++;
          await target.writeAsBytes([4]);
        }),
        throwsStateError);
    expect(writes, 0);
    expect(await target.exists(), isFalse);
  });

  test('未完整枚举根或恢复失败时，真实手动和启动清理都不把未知当零关联', () async {
    final file = await managedFile('unknown-$caseNumber.png', [1, 2]);
    final ticket = await store.beginEntityPublication(jm, 'unknown');
    await store.mutateEntity('unknown',
        (mutation) => mutation.publish(ticket, path: file.path, byteLength: 2));
    await cache.refreshProtection();
    await store.beginOwnerRecoveryInventory([CoverOwnerKind.localWork]);
    await store.markOwnerKindEnumerated(CoverOwnerKind.localWork,
        complete: false);
    await cache.clear();
    await cache.collectPreviousSession();
    expect(await file.exists(), isTrue);
    await store.markOwnerKindEnumerated(CoverOwnerKind.localWork,
        complete: true);
    await store.markScopeFailed(
        kind: CoverOwnerKind.localWork, scope: 'unreadable-root');
    await cache.clear();
    expect(await file.exists(), isTrue);
  });

  test('真实解码坏网络缓存只重取一次，后续读取命中新有效实体', () async {
    final address = url('bad-codec');
    var requests = 0;
    final images = manager((_) async =>
        response(++requests == 1 ? [1, 2, 3] : syntheticHttpPng()));
    final provider = _CacheImage(
        () => cache.loadNetwork(jm, address, manager: images), address);
    final resolved = Completer<ImageInfo>();
    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((image, _) => resolved.complete(image),
        onError: (Object error, StackTrace? stack) =>
            resolved.completeError(error, stack));
    stream.addListener(listener);
    final pixels = await resolved.future.timeout(const Duration(seconds: 10));
    stream.removeListener(listener);
    expect(pixels.image.width, greaterThan(0));
    pixels.dispose();
    expect(requests, 2);
    expect(await read(cache.loadNetwork(jm, address, manager: images)),
        syntheticHttpPng());
    expect(requests, 2);
  });

  test('专用传输共享发布沿用开始代际，清理后旧加入者也不能发布', () async {
    await own(CoverOwnerKind.networkFavorite, jm);
    final target = await managedFile('external-$caseNumber.png', [11]);
    final producer = await cache.prepareExternalPublication(jm,
        entityKey: 'external', requestCategory: null);
    final joined = await producer.join(jm,
        requestCategory: CoverOwnerKind.networkFavorite);
    await producer(target.path, () async {});
    await joined(target.path, () async {});
    expect((await store.inspectEntity('external'))!.categories,
        [CoverOwnerKind.networkFavorite]);
    final stale = await producer.join(jm,
        requestCategory: CoverOwnerKind.networkFavorite);
    await cache.clear(category: CoverOwnerKind.networkFavorite);
    var published = false;
    await expectLater(
        stale(target.path, () async {
          published = true;
        }),
        throwsStateError);
    expect(published, isFalse);
    expect(await target.exists(), isFalse);
    expect((await store.inspect(jm))!.references, hasLength(1));
  });

  test('旧解码失败不能删除后来发布的版本，同版本可安全失效并保留关联', () async {
    await own(CoverOwnerKind.history, jm);
    final target = await managedFile('decode-version-$caseNumber.png', [1]);
    final first =
        await cache.prepareExternalPublication(jm, entityKey: 'decode');
    await first(target.path, () async {});
    final previous = (await store.inspectEntity('decode'))!;
    final second =
        await cache.prepareExternalPublication(jm, entityKey: 'decode');
    await second(target.path, () async {
      await target.writeAsBytes([2]);
    });
    expect(await cache.invalidateDecodedEntity(previous), isFalse);
    expect(await target.readAsBytes(), [2]);
    final current = (await store.inspectEntity('decode'))!;
    expect(await cache.invalidateDecodedEntity(current), isTrue);
    expect(await target.exists(), isFalse);
    expect((await store.inspect(jm))!.references, hasLength(1));
  });

  test('取消一个共享消费者立即结束等待，其他消费者照常发布且释放租约', () async {
    final release = Completer<void>();
    var requests = 0;
    final images = manager((_) async {
      requests++;
      await release.future;
      return response([8, 9]);
    });
    final abort = StreamImageAbortSignal();
    final address = url('cancel-one');
    final first =
        cache.loadNetwork(jm, address, manager: images, abortSignal: abort);
    final failed = expectLater(first, throwsStateError);
    final second = read(cache.loadNetwork(pixiv, address, manager: images));
    abort.abort();
    await failed;
    release.complete();
    expect(await second, [8, 9]);
    await cache.flush();
    expect(requests, 1);
    expect((await store.listEntities()).single.leased, isFalse);
  });
}

class _CacheImage extends StreamImageProvider {
  _CacheImage(super.loadWithProgress, super.imageKey) : super.withProgress();
  @override
  bool get cacheRawBytes => false;
}
