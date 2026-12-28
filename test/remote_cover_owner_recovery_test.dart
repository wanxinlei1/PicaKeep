import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:test/test.dart';

import 'support/cover_lifecycle_fixture.dart';

void main() {
  late Directory workspace;
  late HttpServer server;
  late RemoteLibraryClient client;
  late String savedAddress;
  final folders = <String, Object>{};
  var holdNextGet = false;
  var failNextGet = false;
  Completer<void>? getStarted;
  Completer<void>? releaseGet;

  Future<void> writeJson(
    HttpRequest request,
    Object body, {
    int status = 200,
  }) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  Map<String, dynamic> itemJson(String id, String coverUrl) => {
        'itemId': id,
        'id': id,
        'displayId': id,
        'name': '测试作品',
        'author': '测试作者',
        'type': 0,
        'tags': const <String>[],
        'target': id,
        'time': 'now',
        'coverUrl': coverUrl,
      };

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('remote-owner-recovery-');
    App.dataPath = p.join(workspace.path, 'data');
    App.cachePath = p.join(workspace.path, 'cache');
    await Directory(App.dataPath).create(recursive: true);
    await Directory(App.cachePath).create(recursive: true);
    savedAddress = appdata.settings[remoteServerAddressSettingIndex];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final segments = request.uri.pathSegments;
      if (segments.length < 4 ||
          segments[0] != 'api' ||
          segments[1] != 'library' ||
          segments[2] != 'favorites') {
        await writeJson(request, const <String, dynamic>{}, status: 404);
        return;
      }
      final folder = segments[3];
      if (request.method == 'GET' && segments.length == 4) {
        final value = folders[folder];
        if (holdNextGet) {
          holdNextGet = false;
          getStarted?.complete();
          await releaseGet?.future;
        }
        if (failNextGet) {
          failNextGet = false;
          await writeJson(request, const <String, dynamic>{}, status: 503);
          return;
        }
        await writeJson(request, {
          'items': value is Map
              ? value['items']
              : value is List
                  ? value
                  : const <dynamic>[],
        });
        return;
      }
      if (request.method == 'DELETE' && segments.length == 4) {
        folders.remove(folder);
        await writeJson(request, const <String, dynamic>{});
        return;
      }
      if (request.method == 'DELETE' && segments.length == 5) {
        final target = segments[4];
        final value = folders[folder];
        if (value is List) {
          value.removeWhere((entry) =>
              entry is Map &&
              (entry['itemId'] == target || entry['target'] == target));
        }
        await writeJson(request, const <String, dynamic>{});
        return;
      }
      if (request.method == 'PUT' && segments.length == 4) {
        final body = await utf8.decoder.bind(request).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final newName = decoded['newName'] as String;
        final value = folders.remove(folder) ?? const <dynamic>[];
        folders[newName] = value;
        await writeJson(request, const <String, dynamic>{});
        return;
      }
      await writeJson(request, const <String, dynamic>{}, status: 404);
    });
    appdata.settings[remoteServerAddressSettingIndex] =
        'http://127.0.0.1:${server.port}';
    client = RemoteLibraryClient.fromCurrentSettings();
  });

  setUp(() async {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    final ledger = Directory(p.join(App.dataPath, 'cover_lifecycle'));
    if (await ledger.exists()) await ledger.delete(recursive: true);
    folders.clear();
    holdNextGet = false;
    failNextGet = false;
    getStarted = null;
    releaseGet = null;
    await (await CoverLifecycleStore.forCurrentRoot())
        .beginOwnerRecoveryInventory([]);
  });

  tearDownAll(() async {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    await server.close(force: true);
    appdata.settings[remoteServerAddressSettingIndex] = savedAddress;
    await workspace.delete(recursive: true);
  });

  RemoteFavoriteItem favorite(String id) => RemoteFavoriteItem(
        itemId: id,
        displayId: id,
        name: '测试作品',
        author: '测试作者',
        type: const FavoriteType(0),
        tags: const <String>[],
        target: id,
        time: 'now',
        coverUrl: client.resolveUrlString('/api/library/items/$id/cover'),
      );

  Future<CoverLifecycleRecord> own(String folder, String id) async {
    final item = favorite(id);
    folders[folder] = [itemJson(id, item.coverUrl)];
    await client.fetchFavoritesInFolder(folder);
    final identity = remoteLibraryCoverIdentity(
      client,
      rootId: '_route',
      workId: id,
      canonicalCoverUrl: item.coverUrl,
    )!;
    final record =
        await (await CoverLifecycleStore.forCurrentRoot()).inspect(identity);
    return record!;
  }

  test('malformed favorite payload keeps known references and marks failure',
      () async {
    final record = await own('malformed', 'malformed-item');
    expect(record.references, isNotEmpty);
    folders['malformed'] = {'items': 'invalid'};
    expect(await client.fetchFavoritesInFolder('malformed'), isEmpty);
    expect(
      (await (await CoverLifecycleStore.forCurrentRoot())
              .inspect(record.identity))
          ?.references,
      isNotEmpty,
    );
    final invalidEntry = <String, dynamic>{'itemId': 42};
    folders['malformed'] = [invalidEntry];
    await client.fetchFavoritesInFolder('malformed');
    expect(
      (await (await CoverLifecycleStore.forCurrentRoot())
              .inspect(record.identity))
          ?.references,
      isNotEmpty,
    );
  });

  test('confirmed item delete refresh removes only its favorite scope',
      () async {
    final record = await own('item-delete', 'item-delete-id');
    final store = await CoverLifecycleStore.forCurrentRoot();
    await store.replaceOwnerScope(
      kind: CoverOwnerKind.history,
      scope: 'history-owner',
      references: [
        CoverReference(identity: record.identity, ownerId: 'history-item'),
      ],
    );
    await client.deleteRemoteFavorite(
        'item-delete', favorite('item-delete-id'));
    final references = (await store.inspect(record.identity))!.references;
    expect(
        references.where(
            (reference) => reference.kind == CoverOwnerKind.networkFavorite),
        isEmpty);
    expect(
        references
            .where((reference) => reference.kind == CoverOwnerKind.history),
        isNotEmpty);
  });

  test('confirmed folder delete writes an empty owner scope', () async {
    final record = await own('folder-delete', 'folder-delete-id');
    await client.deleteRemoteFolder('folder-delete');
    expect(
      (await (await CoverLifecycleStore.forCurrentRoot())
              .inspect(record.identity))
          ?.references
          .where(
              (reference) => reference.kind == CoverOwnerKind.networkFavorite),
      isEmpty,
    );
  });

  test('rename refresh failure preserves old folder protection', () async {
    final record = await own('rename-old', 'rename-id');
    failNextGet = true;
    await client.renameRemoteFolder('rename-old', 'rename-new');
    expect(
      (await (await CoverLifecycleStore.forCurrentRoot())
              .inspect(record.identity))
          ?.references
          .where(
              (reference) => reference.kind == CoverOwnerKind.networkFavorite),
      isNotEmpty,
    );
  });

  test('stale pre-delete GET cannot restore removed favorite refs', () async {
    final record = await own('stale-delete', 'stale-id');
    getStarted = Completer<void>();
    releaseGet = Completer<void>();
    holdNextGet = true;
    final staleFetch = client.fetchFavoritesInFolder('stale-delete');
    await getStarted!.future;
    final delete = client.deleteRemoteFolder('stale-delete');
    await delete;
    releaseGet!.complete();
    await staleFetch;
    expect(
      (await (await CoverLifecycleStore.forCurrentRoot())
              .inspect(record.identity))
          ?.references
          .where(
              (reference) => reference.kind == CoverOwnerKind.networkFavorite),
      isEmpty,
    );
  });
}
