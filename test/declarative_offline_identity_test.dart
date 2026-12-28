import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/comic_source/declarative/transport.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/declarative_identity.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'declarative_source_workflow_test.dart' show fixture;
import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationCachePath() async => p.join(path, 'cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'removed source local reader and favorite/history retain old installation; fresh same key is isolated',
      () async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    final root = await Directory.systemTemp.createTemp('pk059_offline_');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: p.join(root.path, 'app'));
    final oldPath = appdata.settings[22];
    appdata.settings[22] = p.join(root.path, 'downloads');
    final manager = DownloadManager();
    await manager.init();
    final definition = SourceDefinition.parse(jsonEncode(fixture()));
    final runtime = DeclarativeRuntime(definition, 'old-install');
    DeclarativeSources.registerRuntimeForTesting(runtime);
    final id = runtime.downloadId('book');
    final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');
    final directory = p.join(manager.path!, id, '1');
    await Directory(directory).create(recursive: true);
    await File(p.join(directory, '1.png')).writeAsBytes(bytes);
    final item = CustomDownloadedItem(
        installationId: 'old-install',
        id: id,
        name: 'Neutral',
        subTitle: '',
        tags: [],
        sourceKey: definition.key,
        sourceName: 'Fixture',
        cover: '',
        comicId: 'book',
        chapters: {'1': 'A'},
        downloadedEps: [0]);
    final db = sqlite3.open(manager.dbFilePath!);
    db.execute(
        'insert into download (id,title,subtitle,time,directory,size,json) values (?,?,?,?,?,?,?)',
        [id, item.name, '', 0, id, 0, jsonEncode(item.toJson())]);
    db.dispose();
    manager.dispose();
    await manager.init();
    final favorite = FavoriteItem.fromDownloadedItem(item, coverPath: '');
    expect(favorite.target, declarativeReference('old-install', 'book'));
    expect(favorite.candidateDownloadIds(), contains(id));
    final history = History(HistoryType(definition.key.hashCode),
        DateTime.now(), 'Neutral', '', '', 1, 1, favorite.target);
    expect(history.candidateDownloadIds(), contains(id));
    await DeclarativeSources.remove(definition.key);
    final route = item.createReadingPage(ep: 1, page: 1) as ComicReadingPage;
    expect(await route.readingData.loadEp(1), ['']);
    final body = await route.readingData
        .loadImage(1, 1, '')
        .expand((chunk) => chunk)
        .toList();
    expect(body, bytes);
    final fresh = DeclarativeRuntime(definition, 'fresh-install');
    DeclarativeSources.registerRuntimeForTesting(fresh);
    expect(fresh.downloadId('book'), isNot(id));
    expect(
        DeclarativeSources.isTaskCurrent(
            definition.key, 'old-install', definition.revision),
        isFalse);
    final detail = DeclarativeDetail(
        title: 'Neutral',
        subTitle: '',
        cover: '',
        id: 'book',
        tags: [],
        description: '',
        sourceKey: definition.key,
        chapters: {'a': 'A'});
    final downloads = OnlineDownloadManager.forTesting(
        downloadRoot: p.join(root.path, 'queue'));
    // No accepted tasks exist yet: avoid scheduling an unrelated async pause save.
    final stale = await downloads.enqueueDeclarative(runtime, detail);
    expect(stale.error, isTrue);
    final freshFavorite = FavoriteItem(
        target: declarativeReference('fresh-install', 'book'),
        name: 'Neutral',
        coverPath: '',
        author: '',
        type: FavoriteType(definition.key.hashCode),
        tags: []);
    expect(freshFavorite.candidateDownloadIds(), isNot(contains(id)));
    manager.dispose();
    appdata.settings[22] = oldPath;
    for (final r in DeclarativeSources.runtimes.values) {
      r.transport.close();
    }
    DeclarativeSources.runtimes.clear();
    PathProviderPlatform.instance = paths;
    await OnlineDownloadManager.instance.persistQueue();
    await closeCoverLifecycleFixture();
    await root.delete(recursive: true);
  });
  test(
      'declarative transport abort ends a pending image header request promptly',
      () async {
    HttpOverrides.global = null;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final started = Completer<void>();
    final release = Completer<void>();
    server.listen((request) async {
      started.complete();
      await release.future;
      try {
        await request.response.close();
      } catch (_) {}
    });
    final definition = SourceDefinition.parse(jsonEncode(fixture()));
    final transport = DeclarativeTransport(definition,
        testOrigin: Uri.parse('http://127.0.0.1:${server.port}'));
    final signal = StreamImageAbortSignal();
    final pending =
        transport.image('https://fixture.example/p.png', abortSignal: signal);
    final rejected = expectLater(pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<StateError>()));
    await started.future;
    signal.abort();
    await rejected;
    release.complete();
    transport.close();
    await server.close(force: true);
  });
}
