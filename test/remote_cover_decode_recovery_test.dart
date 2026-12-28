import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';

import 'support/http_image_fixture.dart';
import 'support/image_disk_quota_fixture.dart';
import 'support/cover_lifecycle_fixture.dart';

class _RealHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  late HttpServer server;
  late RemoteLibraryClient client;
  late String address;
  late String savedAddress;
  HttpOverrides? previousHttp;
  final coverRequests = <String>[];
  var responseCount = 0;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('remote-cover-recovery-');
    App.dataPath = workspace.path;
    App.cachePath = p.join(workspace.path, 'cache');
    await Directory(App.cachePath).create(recursive: true);
    savedAddress = appdata.settings[remoteServerAddressSettingIndex];
  });

  setUp(() async {
    previousHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttp();
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    final ledger = Directory(p.join(App.dataPath, 'cover_lifecycle'));
    if (await ledger.exists()) await ledger.delete(recursive: true);
    CoverCacheGuard.managedPaths.clear();
    CoverCacheGuard.metadataPaths.clear();
    CoverCacheGuard.quotaExemptPaths.clear();
    await CoverCache.instance.initialize();
    await (await CoverLifecycleStore.forCurrentRoot())
        .beginOwnerRecoveryInventory([]);
    installTaskDiskQuota(() => [workspace.path]);
    coverRequests.clear();
    responseCount = 0;
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      if (request.uri.path == '/status') {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({
          'imageCapabilities': {
            'version': 1,
            'coverWidths': [384],
            'coverFormats': ['png'],
            'manifests': false,
          }
        }));
      } else {
        coverRequests.add(request.uri.toString());
        responseCount++;
        final bytes = responseCount == 1
            ? Uint8List.fromList(const [1, 2, 3])
            : syntheticHttpPng();
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
      }
      await request.response.close();
    });
    appdata.settings[remoteServerAddressSettingIndex] =
        'http://127.0.0.1:${server.port}';
    client = RemoteLibraryClient.fromCurrentSettings();
    address = client.resolveUrlString('/api/library/items/recovery/cover');
  });

  tearDown(() async {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    await server.close(force: true);
    await ImageDiskQuota.shared.drain();
    ImageDiskQuota.overrideForTesting = null;
    appdata.settings[remoteServerAddressSettingIndex] = savedAddress;
    HttpOverrides.global = previousHttp;
  });

  tearDownAll(() async {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    await workspace.delete(recursive: true);
  });

  Future<ui.Image> resolve(ImageProvider<Object> provider) {
    final stream = provider.resolve(ImageConfiguration.empty);
    final done = Completer<ui.Image>();
    late ImageStreamListener listener;
    listener = ImageStreamListener((info, _) {
      done.complete(info.image.clone());
      stream.removeListener(listener);
    }, onError: (Object error, StackTrace? stack) {
      done.completeError(error, stack);
      stream.removeListener(listener);
    });
    stream.addListener(listener);
    return done.future.timeout(const Duration(seconds: 10));
  }

  test('远程封面非空坏文件只恢复一次并保留作品关联', () async {
    final identity = remoteLibraryCoverIdentity(
      client,
      rootId: 'library',
      workId: 'recovery',
      canonicalCoverUrl: address,
    )!;
    final store = await CoverLifecycleStore.forCurrentRoot();
    await store.replaceOwnerScope(
      kind: CoverOwnerKind.history,
      scope: 'remote-recovery',
      references: [CoverReference(identity: identity, ownerId: 'recovery')],
    );
    final provider = client.coverImageProviderForUrl(
      address,
      identity: identity,
      requestCategory: CoverOwnerKind.history,
    )!;

    final image = await resolve(provider);
    expect(image.width, greaterThan(0));
    image.dispose();
    expect(responseCount, 2, reason: '坏磁盘实体应通过受控路径失效后只重取一次');
    expect(coverRequests, hasLength(2));
    expect((await store.inspect(identity))?.references, hasLength(1));
    final entity = (await store.entitiesForWork(identity)).single;
    expect(await File(entity.path).readAsBytes(), syntheticHttpPng());
  });
}
