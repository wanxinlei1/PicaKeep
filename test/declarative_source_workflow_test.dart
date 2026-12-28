import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/comic_source/declarative/store.dart';
import 'package:picakeep/comic_source/declarative/transport.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/adapter.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/pages/online_comic/declarative_comic_page.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

Map<String, dynamic> fixture({bool html = false}) {
  Map<String, dynamic> endpoint(String path, Map<String, dynamic> fields,
          {String? items}) =>
      {
        'request': {'url': 'https://fixture.example/$path'},
        'format': html ? 'html' : 'json',
        'fields': fields,
        if (items != null) 'items': items
      };
  Object mapping(String pointer, String selector,
          {String? attr, bool all = false}) =>
      html
          ? {
              'selector': selector,
              if (attr != null) 'attribute': attr,
              if (all) 'all': true
            }
          : pointer;
  final comicFields = {
    'id': mapping('/id', '.id'),
    'title': mapping('/title', '.title'),
    'cover': mapping('/cover', 'img', attr: 'src'),
    'tags': mapping('/tags', '.tag', all: true)
  };
  return {
    'schemaVersion': 1,
    'sourceKey': html ? 'custom_html' : 'custom_json',
    'name': 'Neutral fixture',
    'revision': '1',
    'origins': {
      'api': ['https://fixture.example'],
      'image': ['https://fixture.example']
    },
    'search': {
      ...endpoint('search', comicFields, items: html ? '.comic' : '/items'),
      'request': {
        'url': 'https://fixture.example/search',
        'query': {'q': '{keyword}', 'page': '{page}'}
      },
      'pagination': {'mode': 'page', 'totalPages': mapping('/pages', '.pages')}
    },
    'detail': endpoint('detail/{comicId}', {
      ...comicFields,
      'description': mapping('/description', '.description'),
      if (!html) 'chapters': '/chapters',
      if (html)
        'chapterIds': mapping('', '.chapter', attr: 'data-id', all: true),
      if (html) 'chapterTitles': mapping('', '.chapter', all: true)
    }),
    'images': endpoint(
        'images/{chapterId}', {'url': mapping('/url', '', attr: 'src')},
        items: html ? 'img.page' : '/items')
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  late HttpServer server;
  late Uri origin;
  final requests = <String>[];
  var failSecond = false;
  final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
  }
  setUpAll(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    workspace = await Directory.systemTemp.createTemp('declarative_workflow_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((req) async {
      requests.add(req.uri.toString());
      final isHtml = req.headers.value('X-Format') == 'html';
      String comicHtml() =>
          '<span class="id">book</span><span class="title">Sample Book</span><img src="https://fixture.example/p.png"><span class="tag">sample</span>';
      if (req.uri.path == '/search') {
        req.response.write(isHtml
            ? '<div class="comic">${comicHtml()}</div><span class="pages">2</span>'
            : jsonEncode({
                'items': [
                  {
                    'id': 'book',
                    'title': 'Sample Book',
                    'cover': 'https://fixture.example/p.png',
                    'tags': ['sample']
                  }
                ],
                'pages': 2
              }));
      } else if (req.uri.path == '/detail/book') {
        req.response.write(isHtml
            ? '${comicHtml()}<a class="chapter" data-id="a">A</a><a class="chapter" data-id="b">B</a>'
            : jsonEncode({
                'id': 'book',
                'title': 'Sample Book',
                'cover': 'https://fixture.example/p.png',
                'tags': ['sample'],
                'chapters': [
                  {'id': 'a', 'title': 'A'},
                  {'id': 'b', 'title': 'B'}
                ]
              }));
      } else if (req.uri.path.startsWith('/images/')) {
        if (failSecond && req.uri.path == '/images/b') {
          req.response.statusCode = 503;
        } else {
          req.response.write(isHtml
              ? '<img class="page" src="https://fixture.example/p.png">'
              : jsonEncode({
                  'items': [
                    {'url': 'https://fixture.example/p.png'}
                  ]
                }));
        }
      } else if (req.uri.path == '/redirect') {
        req.response.statusCode = 302;
        req.response.headers.set('location', 'https://evil.example/p.png');
      } else {
        req.response.headers.contentType = ContentType('image', 'png');
        req.response.add(png);
      }
      await req.response.close();
    });
  });
  tearDownAll(() async {
    await server.close(force: true);
    for (final r in DeclarativeSources.runtimes.values) {
      r.transport.close();
    }
    await workspace.delete(recursive: true);
  });
  test('reject executable/unknown capability and definition escaping', () {
    expect(() => SourceDefinition.parse('alert(1)'), throwsFormatException);
    final bad = fixture()..['schemaVersion'] = 2;
    expect(
        () => SourceDefinition.parse(jsonEncode(bad)), throwsFormatException);
    final code = fixture()..['account'] = {'eval': 'anything'};
    expect(
        () => SourceDefinition.parse(jsonEncode(code)), throwsFormatException);
    final slots = fixture();
    (slots['images'] as Map)['request'] = {
      'url': 'https://fixture.example/{shell}'
    };
    expect(
        () => SourceDefinition.parse(jsonEncode(slots)), throwsFormatException);
  });
  test(
      'same key fresh reinstall does not inherit storage identity; invalid update preserves source',
      () async {
    final store = DeclarativeSourceStore(p.join(workspace.path, 'store'));
    final definition = SourceDefinition.parse(jsonEncode(fixture()));
    final first = await store.install(definition, provenance: 'local');
    await File(store.dataPath(first.installationId))
        .parent
        .create(recursive: true);
    await File(store.dataPath(first.installationId)).writeAsString('retained');
    await expectLater(
        store.install(definition, provenance: 'elsewhere', update: true),
        throwsFormatException);
    expect(
        store.installed[definition.key]!.installationId, first.installationId);
    await store.remove(definition.key);
    final second = await store.install(definition, provenance: 'local');
    expect(second.installationId, isNot(first.installationId));
    expect(await File(store.dataPath(first.installationId)).readAsString(),
        'retained');
    await store.load();
    expect(
        store.installed[definition.key]!.installationId, second.installationId);
    expect(store.tombstones, hasLength(1));
    final next =
        SourceDefinition.parse(jsonEncode(fixture()..['revision'] = '2'));
    await expectLater(
        store.install(next,
            provenance: 'local',
            update: true,
            beforeCommit: (_) async => throw StateError('controlled failure')),
        throwsStateError);
    await store.load();
    expect(store.installed[definition.key]!.definition.revision, '1');
    await store.remove(definition.key);
    await expectLater(
        store.install(definition,
            provenance: 'other', restoreInstallationId: first.installationId),
        throwsFormatException);
    final restored = await store.install(definition,
        provenance: 'local', restoreInstallationId: first.installationId);
    expect(restored.installationId, first.installationId);
    expect(await File(store.dataPath(restored.installationId)).readAsString(),
        'retained');
  });
  test(
      'declared browse sections/categories/options use same controlled interpreter',
      () async {
    final raw = fixture();
    raw['browse'] = {
      ...raw['search'] as Map,
      'options': [
        {'id': 'alpha', 'label': 'Sample category'}
      ],
      'entries': [
        {'id': 'latest', 'label': 'Latest', 'kind': 'recommend'},
        {'id': 'rank', 'label': 'Ranking', 'kind': 'ranking'},
        {'id': 'categories', 'label': 'Categories', 'kind': 'category'}
      ],
      'request': {
        'url': 'https://fixture.example/search',
        'query': {
          'page': '{page}',
          'section': '{entryId}',
          'category': '{option}'
        }
      }
    };
    final definition = SourceDefinition.parse(jsonEncode(raw));
    final runtime = DeclarativeRuntime(definition, 'browse-install',
        transport: DeclarativeTransport(definition, testOrigin: origin));
    DeclarativeSources.registerRuntimeForTesting(runtime);
    final provider = DeclarativeExploreProvider(runtime);
    expect(provider.descriptor.entries.map((entry) => entry.kind),
        ExploreSectionKind.values);
    final request = ExploreRequest(
        sessionId: 'sample',
        sourceKey: definition.key,
        entryId: '${definition.key}.categories');
    final directory = await provider.loadDirectory(request);
    expect(
        directory.dataOrNull!.groups.single.items.single.route!.value, 'alpha');
    final page = await provider.loadComics(request.copyWith(
        category: directory.dataOrNull!.groups.single.items.single.route));
    expect(page.dataOrNull!.items.single.id, 'book');
    expect(Uri.parse(requests.last).queryParameters,
        {'page': '1', 'section': 'categories', 'category': 'alpha'});
    final overview = await provider
        .loadOverview(request.copyWith(entryId: '${definition.key}.latest'));
    expect(overview.dataOrNull!.sections.single.items.single.id, 'book');
  });
  test('JSON and HTML real interpreter / URI / chapter reader paths', () async {
    for (final html in [false, true]) {
      final raw = fixture(html: html);
      if (html) {
        for (final key in ['search', 'detail', 'images']) {
          final endpoint = raw[key] as Map;
          endpoint['request'] = {
            ...(endpoint['request'] as Map),
            'headers': {'X-Format': 'html'}
          };
        }
      }
      final definition = SourceDefinition.parse(jsonEncode(raw));
      final runtime = DeclarativeRuntime(
          definition, html ? 'html-install' : 'json-install',
          transport: DeclarativeTransport(definition, testOrigin: origin));
      const query = 'sample & # + 雪';
      final page = await runtime.page('search', keyword: query);
      expect(page.items.single.id, 'book');
      expect(page.hasNext, isTrue);
      expect(Uri.parse(requests.last).queryParameters['q'], query);
      final detail = await runtime.detail('book');
      expect(detail.chapters.keys, ['a', 'b']);
      DeclarativeSources.registerRuntimeForTesting(runtime);
      final reading = DeclarativeReadingData(runtime, detail);
      final images = await reading.loadEpNetwork(2);
      expect(images, ['https://fixture.example/p.png']);
      final bytes = await reading
          .loadImageNetwork(2, 1, images.first)
          .expand((x) => x)
          .toList();
      expect(bytes, png);
      final count = requests.length;
      final oldScope = runtime.scope;
      ComicSource.notifyAvailabilityChanged(definition.key);
      await expectLater(
          runtime.loadImage(images.first, expectedScope: oldScope),
          throwsStateError);
      final settings = List<String>.of(appdata.settings);
      final disabled = ComicSourceSettings.fromSettings(appdata.settings)
        ..enabled[definition.key] = false;
      disabled.writeTo(appdata.settings);
      await expectLater(
          reading.loadOriginalNetworkWithProgress(2, 1, images.first),
          throwsStateError);
      expect(requests.length, count,
          reason: 'disabled or stale scopes must not start an image request');
      appdata.settings = settings;
      expect(ComicSource.find(definition.key)!.requiresLogin, isFalse);
      await expectLater(
          runtime.transport.text(Uri.parse('https://fixture.example/redirect')),
          throwsFormatException);
    }
  });
  test(
      'generic download commits chapter, restores checkpoint and skips completed originals',
      () async {
    for (final html in [false, true]) {
      final raw = fixture(html: html);
      if (html) {
        for (final role in ['search', 'detail', 'images']) {
          final endpoint = raw[role] as Map;
          endpoint['request'] = {
            ...(endpoint['request'] as Map),
            'headers': {'X-Format': 'html'}
          };
        }
      }
      final def = SourceDefinition.parse(jsonEncode(raw));
      final installation = html ? 'html-queue-install' : 'queue-install';
      final runtime = DeclarativeRuntime(def, installation,
          transport: DeclarativeTransport(def, testOrigin: origin));
      DeclarativeSources.registerRuntimeForTesting(runtime);
      final detail = await runtime.detail('book');
      final root =
          p.join(workspace.path, html ? 'html-downloads' : 'downloads');
      final first = OnlineDownloadManager.forTesting(downloadRoot: root);
      failSecond = true;
      final queued = await first.enqueueDeclarative(runtime, detail);
      expect(queued.success, isTrue, reason: queued.errorMessage);
      for (var i = 0;
          i < 100 && first.tasks.any((t) => t.error == null && !t.completed);
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(first.tasks.single.error, isNotNull);
      expect(first.tasks.single.completedChapters, {0});
      first.pauseAll();
      await first.persistQueue();
      final queue = jsonDecode(
              await File(p.join(root, 'download_queue.json')).readAsString())
          as List;
      expect(queue.single['taskType'], 'declarative-v1');
      expect(queue.single['installationId'], installation);
      failSecond = false;
      requests.clear();
      final restored = OnlineDownloadManager.forTesting(downloadRoot: root);
      await restored.loadQueue(strict: true);
      restored.retry(restored.tasks.single.id);
      for (var i = 0; i < 100 && !restored.tasks.single.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(restored.tasks.single.completed, isTrue,
          reason: restored.tasks.single.error);
      expect(requests.where((r) => r.startsWith('/images/a')), isEmpty);
      final db = sqlite3.open(p.join(root, 'download.db'));
      final record = db.select('select id,json,directory from download').single;
      final item =
          CustomDownloadedItem.fromJson(jsonDecode(record['json'] as String));
      expect(item.downloadedEps, [0, 1]);
      expect(
          await File(p.join(root, record['directory'] as String, '2', '1.png'))
              .readAsBytes(),
          png);
      db.dispose();
      restored.pauseAll();
      await restored.persistQueue();
    }
  });
  test('private/link-local/IPv6 mapped addresses and undeclared origins fail',
      () {
    for (final host in [
      '127.0.0.1',
      '10.0.0.1',
      '169.254.169.254',
      '172.16.1.1',
      '192.168.0.1',
      '::1',
      'fc00::1',
      '::ffff:127.0.0.1'
    ]) {
      expect(DeclarativeTransport.publicAddress(InternetAddress(host)), isFalse,
          reason: host);
    }
  });
}
