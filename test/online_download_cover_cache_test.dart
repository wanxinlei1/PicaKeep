import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_components.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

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

OnlineDownloadTask _task() => OnlineDownloadTask.jm(
    jmInfo: const JmComicInfo(
        id: '41',
        title: '共享封面',
        authors: [],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {1: '501'},
        epNames: ['One'],
        isFavourite: false,
        isLiked: false,
        coverUrl: 'https://cover.invalid/shared.png',
        relatedComics: []));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  final previousQuota = ImageDiskQuota.overrideForTesting;
  late ImageDiskQuota quota;
  var sequence = 0;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('download-cover-cache-');
    App.dataPath = p.join(workspace.path, 'data');
    App.cachePath = p.join(workspace.path, 'cache');
    await Directory(App.dataPath).create(recursive: true);
    await Directory(App.cachePath).create(recursive: true);
    quota = ImageDiskQuota(
        roots: () => [App.cachePath],
        idleLimitBytes: () => 500 << 20,
        space: (_) async => const ImageDiskSpace(16 << 30, 'fixture'));
    ImageDiskQuota.overrideForTesting = quota;
  });

  tearDownAll(() async {
    await quota.drain();
    await closeCoverLifecycleFixture();
    ImageDiskQuota.overrideForTesting = previousQuota;
    await workspace.delete(recursive: true);
  });

  ResponseBody response(List<int> bytes) =>
      ResponseBody.fromBytes(bytes, 200, headers: {
        Headers.contentTypeHeader: ['image/png'],
        Headers.contentLengthHeader: ['${bytes.length}']
      });

  test('列表已请求的同身份封面直接流写下载原件，不重复HTTP', () async {
    final task = _task();
    final address = 'https://cover.invalid/${sequence++}/shared.png';
    var requests = 0;
    final dio = Dio()
      ..httpClientAdapter = _Adapter((_) async {
        requests++;
        return response([1, 2, 3, 4]);
      });
    addTearDown(() => dio.close(force: true));
    final headers = {'Referer': 'https://fixture.invalid/'};
    final loaded = await CoverCache.instance.loadNetwork(
        task.coverIdentity!, address,
        headers: headers, manager: OnlineImageManager.forTesting(dio));
    await loaded.stream.drain<void>();
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: workspace.path, imageDio: dio);
    final target =
        File(p.join(workspace.path, 'work-${sequence++}', 'cover.png'));
    await manager.downloadCoverForTesting(task, address, target,
        headers: headers);
    expect(await target.readAsBytes(), [1, 2, 3, 4]);
    expect(await File('${target.path}.part').exists(), isFalse);
    expect(requests, 1);
    final record = await (await CoverLifecycleStore.forCurrentRoot())
        .inspect(task.coverIdentity!);
    expect(
        record!.sources.any((source) => source.locator == target.path), isTrue,
        reason: '封面写入后即登记来源，不依赖正文下载完成');
  });

  test('同URL不同账号头不会把另一账号封面写入下载目录', () async {
    final task = _task();
    final address = 'https://cover.invalid/${sequence++}/private.png';
    var requests = 0;
    final dio = Dio()
      ..httpClientAdapter = _Adapter((options) async {
        requests++;
        expect(options.followRedirects, isFalse);
        return response(options.headers['Cookie'] == 'account=A' ? [11] : [22]);
      });
    addTearDown(() => dio.close(force: true));
    final first = await CoverCache.instance.loadNetwork(
        task.coverIdentity!, address,
        headers: {'Cookie': 'account=A'},
        followRedirects: false,
        manager: OnlineImageManager.forTesting(dio));
    await first.stream.drain<void>();
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: workspace.path, imageDio: dio);
    final target =
        File(p.join(workspace.path, 'work-${sequence++}', 'cover.png'));
    await manager.downloadCoverForTesting(task, address, target,
        headers: {'Cookie': 'account=B'});
    expect(await target.readAsBytes(), [22]);
    expect(requests, 2);
  });

  test('暂停后立即恢复也不能让旧封面消费发布下载文件', () async {
    final task = _task();
    final address = 'https://cover.invalid/${sequence++}/slow.png';
    final entered = Completer<void>();
    final release = Completer<void>();
    var requests = 0;
    final dio = Dio()
      ..httpClientAdapter = _Adapter((_) async {
        if (++requests == 1) {
          entered.complete();
          await release.future;
        }
        return response([31, 32]);
      });
    addTearDown(() => dio.close(force: true));
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: workspace.path, imageDio: dio);
    final target =
        File(p.join(workspace.path, 'work-${sequence++}', 'cover.png'));
    final pending = manager.downloadCoverForTesting(task, address, target);
    final rejected = expectLater(pending, throwsA(anything));
    await entered.future;
    task.paused = true;
    task.pauseEpoch++;
    task.cancelAllTokens();
    task.paused = false;
    await rejected.timeout(const Duration(seconds: 2));
    release.complete();
    // 最后一个消费者取消后新请求重新传输；旧任务不发布原件或残留 .part。
    final fresh = await CoverCache.instance.loadNetwork(
        task.coverIdentity!, address,
        manager: OnlineImageManager.forTesting(dio));
    expect(await fresh.stream.expand((chunk) => chunk).toList(), [31, 32]);
    expect(requests, 2);
    expect(await target.exists(), isFalse);
    expect(await File('${target.path}.part').exists(), isFalse);
  });

  test('缺失队列文件保留已知关联，新的空队列与成功写入空队列可完成恢复', () async {
    final store = await CoverLifecycleStore.forCurrentRoot();
    await store
        .beginOwnerRecoveryInventory(const [CoverOwnerKind.downloadQueue]);
    final knownPath = p.join(workspace.path, 'known-queue.json');
    final knownIdentity =
        CoverIdentity.fromSource('jm', '${900000 + sequence++}')!;
    final knownScope = coverOwnerDatabaseScope(knownPath);
    await synchronizeOnlineDownloadCoverOwners(knownPath, [
      (
        sourceKey: 'jm',
        workId: knownIdentity.workId,
        ownerId: 'known-owner',
        installationId: null
      ),
    ]);
    expect(
        await store.hasOwnerScopeReferences(
            CoverOwnerKind.downloadQueue, knownScope),
        isTrue);

    // A vanished file is not proof that the user cleared the queue.
    await synchronizeOnlineDownloadCoverOwners(knownPath, const [],
        missing: true);
    expect(
        await store.hasOwnerScopeReferences(
            CoverOwnerKind.downloadQueue, knownScope),
        isTrue);
    expect(
        (await store.recoveryStates())
            .singleWhere((state) => state.scope == knownScope)
            .state,
        CoverRecoveryState.failed);

    // A scope with no previous evidence may safely start as an empty queue.
    final freshPath = p.join(workspace.path, 'fresh-queue.json');
    final freshScope = coverOwnerDatabaseScope(freshPath);
    await synchronizeOnlineDownloadCoverOwners(freshPath, const [],
        missing: true);
    expect(
        await store.hasOwnerScopeReferences(
            CoverOwnerKind.downloadQueue, freshScope),
        isFalse);
    expect(
        (await store.recoveryStates())
            .singleWhere((state) => state.scope == freshScope)
            .state,
        CoverRecoveryState.complete);

    // An explicit persisted empty snapshot is authoritative and removes refs.
    final savedEmptyPath = p.join(workspace.path, 'saved-empty-queue.json');
    final savedEmptyScope = coverOwnerDatabaseScope(savedEmptyPath);
    final savedIdentity =
        CoverIdentity.fromSource('jm', '${910000 + sequence++}')!;
    await synchronizeOnlineDownloadCoverOwners(savedEmptyPath, [
      (
        sourceKey: 'jm',
        workId: savedIdentity.workId,
        ownerId: 'saved-owner',
        installationId: null
      ),
    ]);
    await synchronizeOnlineDownloadCoverOwners(savedEmptyPath, const []);
    expect(
        await store.hasOwnerScopeReferences(
            CoverOwnerKind.downloadQueue, savedEmptyScope),
        isFalse);
    expect(
        (await store.recoveryStates())
            .singleWhere((state) => state.scope == savedEmptyScope)
            .state,
        CoverRecoveryState.complete);
  });

  testWidgets('真实推荐网格复用同作品已请求封面，显示像素且不再请求网络', (tester) async {
    final identity = CoverIdentity.fromSource('nhentai', '90234')!;
    final address = 'https://cover.invalid/${sequence++}/recommendation.png';
    const headers = {'Referer': 'https://nhentai.net/'};
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
    var requests = 0;
    final dio = Dio()
      ..httpClientAdapter = _Adapter((_) async {
        requests++;
        return response(png);
      });
    final images = OnlineImageManager.forTesting(dio);
    final previousImages = workCoverImageManagerForTesting;
    workCoverImageManagerForTesting = images;
    addTearDown(() {
      workCoverImageManagerForTesting = previousImages;
      clearOnlineCoverProviderCache();
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      dio.close(force: true);
    });
    await tester.runAsync(() async {
      final loaded = await CoverCache.instance
          .loadNetwork(identity, address, headers: headers, manager: images);
      await loaded.stream.drain<void>();
    });
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SizedBox(
                width: 360,
                height: 420,
                child: OnlineComicRecommendationGrid(
                    sourceKey: 'nhentai',
                    comics: [
                      OnlineComicRecommendation(
                          id: '90234', title: '推荐作品', cover: address)
                    ],
                    headers: headers,
                    onComicTap: (_) {})))));
    for (var attempt = 0; attempt < 120; attempt++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await tester.pump();
      final image = find.byType(RawImage);
      if (image.evaluate().isNotEmpty &&
          tester.widget<RawImage>(image.first).image != null) {
        break;
      }
    }
    expect(
        tester.widget<RawImage>(find.byType(RawImage).first).image, isNotNull);
    expect(requests, 1, reason: '推荐网格应与列表/详情共用相同身份和字节');
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
