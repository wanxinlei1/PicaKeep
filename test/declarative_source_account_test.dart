import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/adapter.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/store.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/comic_source/declarative/transport.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';
}

Map<String, dynamic> accountFixture(String mode) {
  Map<String, dynamic> endpoint(String path, Map<String, String> fields,
          {String method = 'GET', String? items, Map<String, String>? body}) =>
      {
        'request': {
          'url': 'https://neutral.example/$path',
          'method': method,
          if (body != null) 'body': body
        },
        'format': 'json',
        'fields': fields,
        if (items != null) 'items': items
      };
  final comic = {'id': '/id', 'title': '/title', 'cover': '/cover'};
  return {
    'schemaVersion': 1,
    'sourceKey': 'custom_${mode}_account',
    'name': 'Neutral account',
    'revision': '1',
    'origins': {
      'api': ['https://neutral.example', 'https://other.example'],
      'image': ['https://neutral.example'],
      'auth': ['https://neutral.example']
    },
    'search': endpoint('search', comic, items: '/items'),
    'detail': endpoint('detail/{comicId}', comic),
    'images': endpoint('images/{chapterId}', {'url': '/url'}, items: '/items'),
    'account': {
      'mode': mode,
      'login': {
        ...endpoint(
            'login', {'success': '/ok', 'token': '/token', 'name': '/name'},
            method: 'POST',
            body: {
              'username': '{username}',
              'password': '{password}',
              'csrf': '{csrf}'
            }),
        'success': true
      },
      'csrf': endpoint('csrf', {'csrf': '/csrf'}),
      'logout': {
        ...endpoint('logout', {'success': '/ok'}, method: 'POST', body: {}),
        'success': true
      }
    },
    'favorites': {
      'list': endpoint('favorites', comic, items: '/items'),
      'add': {
        ...endpoint('favorite/add', {'success': '/ok'},
            method: 'POST', body: {'id': '{comicId}', 'csrf': '{csrf}'}),
        'success': true
      },
      'remove': {
        ...endpoint('favorite/remove', {'success': '/ok'},
            method: 'POST', body: {'id': '{comicId}', 'csrf': '{csrf}'}),
        'success': true
      }
    },
    'comments': {
      'list': endpoint(
          'comments', {'id': '/id', 'content': '/content', 'author': '/author'},
          items: '/items'),
      'send': {
        ...endpoint('comment/send', {'success': '/ok'},
            method: 'POST',
            body: {
              'id': '{comicId}',
              'content': '{content}',
              'csrf': '{csrf}'
            }),
        'success': true
      }
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late HttpServer server;
  late Uri origin;
  final requests = <(String, String?, String?)>[];
  final bodies = <String>[];
  var confirmWrites = true;
  var commentsUnauthorized = false;
  Completer<void>? commentsGate;
  final pagination = <String, Object?>{};
  setUpAll(() async {
    HttpOverrides.global = null;
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'));
    directory = await Directory.systemTemp.createTemp('declarative_accounts_');
    PathProviderPlatform.instance = _Paths(directory.path);
    await App.init(dataPathOverride: '${directory.path}/data');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      requests.add((
        request.uri.path,
        request.headers.value('cookie'),
        request.headers.value('authorization')
      ));
      bodies.add(await utf8.decoder.bind(request).join());
      final response = request.response;
      if (request.uri.path == '/csrf') {
        response.write(jsonEncode({'csrf': 'neutral-csrf'}));
      } else if (request.uri.path == '/login') {
        response.cookies.add(Cookie('session', 'neutral-session')..path = '/');
        response.write(jsonEncode(
            {'ok': true, 'token': 'neutral-bearer', 'name': 'Neutral'}));
      } else if (request.uri.path == '/favorites') {
        response.write(jsonEncode({
          'items': [
            {
              'id': 'book',
              'title': 'Book',
              'cover': 'https://neutral.example/p.png'
            }
          ]
        }));
      } else if (request.uri.path == '/comments') {
        await commentsGate?.future;
        if (commentsUnauthorized) response.statusCode = 401;
        response.write(jsonEncode({
          'items': [
            {'id': 'c1', 'content': 'Neutral comment', 'author': 'Reader'}
          ],
          ...pagination
        }));
      } else if (request.uri.path == '/p.png') {
        response.headers.contentType = ContentType('image', 'png');
        response.add([1, 2, 3]);
      } else {
        response.write(jsonEncode({'ok': confirmWrites}));
      }
      await response.close();
    });
  });
  tearDownAll(() async {
    await server.close(force: true);
  });
  setUp(() {
    appdata.settings = Appdata().settings;
    requests.clear();
    bodies.clear();
    confirmWrites = true;
    commentsUnauthorized = false;
    commentsGate = null;
    pagination.clear();
  });

  test(
      'local credential removal works while disabled and preserves non-account data',
      () async {
    final def = SourceDefinition.parse(jsonEncode(accountFixture('cookie')));
    final runtime = DeclarativeRuntime(def, 'forget-local',
        transport: DeclarativeTransport(def, testOrigin: origin));
    final source =
        declarativeComicSource(runtime, '${directory.path}/forget-local.data');
    ComicSource.sources.add(source);
    try {
      expect((await runtime.login('reader', 'password')).success, isTrue);
      source.data['preference'] = 'kept';
      await source.saveData();
      final settings = ComicSourceSettings.fromSettings(appdata.settings);
      settings.enabled[source.key] = false;
      settings.writeTo(appdata.settings);
      final before = requests.length;
      await runtime.forgetCredentials();
      expect(requests.length, before);
      expect(source.isLoggedIn, isFalse);
      expect(source.data, {'preference': 'kept'});
      expect(runtime.transport.cookieJar!.snapshotAll(), isEmpty);
      expect(runtime.transport.authOrigin, isNull);
      expect(runtime.transport.bearer, isNull);
      final restored = ComicSource.named(
          key: source.key, name: source.name, sourceDataPath: source.filePath);
      await restored.loadData();
      expect(restored.data, {'preference': 'kept'});
    } finally {
      runtime.transport.close();
      ComicSource.sources.remove(source);
    }
  });

  test(
      'failed local credential save restores the account and cookie without a request',
      () async {
    final def = SourceDefinition.parse(jsonEncode(accountFixture('bearer')));
    final runtime = DeclarativeRuntime(def, 'forget-failure',
        transport: DeclarativeTransport(def, testOrigin: origin));
    final source = declarativeComicSource(
        runtime, '${directory.path}/forget-failure.data');
    ComicSource.sources.add(source);
    try {
      expect((await runtime.login('reader', 'password')).success, isTrue);
      final beforeData = Map<String, dynamic>.from(source.data);
      final scope = runtime.scope;
      source.writeDataFile =
          (_, __) async => throw const FileSystemException('injected');
      final before = requests.length;
      await expectLater(
          runtime.forgetCredentials(), throwsA(isA<FileSystemException>()));
      expect(requests.length, before);
      expect(source.data, beforeData);
      expect(runtime.scope, scope);
      expect(runtime.transport.bearer, 'neutral-bearer');
      expect(runtime.transport.cookieJar!.snapshotAll(), isNotEmpty);
    } finally {
      runtime.transport.close();
      ComicSource.sources.remove(source);
    }
  });

  test(
      'cookie account scope rotates and survives load; revoked auth origin is rejected',
      () async {
    final def = SourceDefinition.parse(jsonEncode(accountFixture('cookie')));
    final path = '${directory.path}/scope.data';
    final runtime = DeclarativeRuntime(def, 'scope',
        transport: DeclarativeTransport(def, testOrigin: origin));
    final source = declarativeComicSource(runtime, path);
    ComicSource.sources.add(source);
    try {
      expect((await runtime.login('first', 'password')).success, isTrue);
      final firstIdentity = source.data['sessionIdentity'];
      final firstScope = runtime.scope;
      expect((await runtime.login('second', 'password')).success, isTrue);
      expect(source.data['sessionIdentity'], isNot(firstIdentity));
      expect(runtime.scope, isNot(firstScope));
      final identity = source.data['sessionIdentity'];
      final reloaded = DeclarativeRuntime(def, 'scope',
          transport: DeclarativeTransport(def, testOrigin: origin));
      final fresh = declarativeComicSource(reloaded, path);
      await fresh.loadData();
      expect(reloaded.accountData!['sessionIdentity'], identity);
      expect(reloaded.transport.authOrigin, 'https://neutral.example');
      reloaded.transport.close();
      final changed = accountFixture('cookie');
      final revoked = SourceDefinition.parse(jsonEncode(changed)
          .replaceAll('neutral.example', 'replacement.example'));
      final transport = DeclarativeTransport(revoked, testOrigin: origin);
      expect(
          () => transport.bindSession(
              cookiePath: '${directory.path}/revoked.cookies',
              origin: 'https://neutral.example'),
          throwsFormatException);
      transport.close();
    } finally {
      runtime.transport.close();
      ComicSource.sources.remove(source);
    }
  });

  test('comments use explicit paging and reject stale source or HTTP 401',
      () async {
    final raw = accountFixture('cookie');
    (raw['comments'] as Map)['list']['pagination'] = {
      'mode': 'page',
      'totalPages': '/pages',
      'next': '/next'
    };
    final def = SourceDefinition.parse(jsonEncode(raw));
    final runtime = DeclarativeRuntime(def, 'comments',
        transport: DeclarativeTransport(def, testOrigin: origin));
    final source =
        declarativeComicSource(runtime, '${directory.path}/comments.data');
    ComicSource.sources.add(source);
    try {
      pagination.addAll({'pages': 2, 'next': true});
      final first = await runtime.comments('book', 1);
      expect(first.totalPages, 2);
      expect(first.hasNext, isTrue);
      pagination['next'] = false;
      expect((await runtime.comments('book', 2)).hasNext, isFalse);
      commentsUnauthorized = true;
      await expectLater(
          runtime.comments('book', 1), throwsA(isA<HttpException>()));
      commentsUnauthorized = false;
      commentsGate = Completer<void>();
      final pending = runtime.comments('book', 1);
      for (var i = 0;
          i < 50 && !requests.any((request) => request.$1 == '/comments');
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      ComicSource.notifyAvailabilityChanged(source.key);
      commentsGate!.complete();
      await expectLater(pending, throwsStateError);
      ComicSource.sources.remove(source);
      ComicSource.sources
          .add(ComicSource.named(key: source.key, name: 'Replacement'));
      final before = requests.length;
      await expectLater(runtime.comments('book', 1), throwsStateError);
      expect(requests.length, before);
    } finally {
      runtime.transport.close();
      ComicSource.sources.removeWhere((value) => value.key == source.key);
    }
  });

  test(
      'Cookie and Bearer login, remote favorites and comments use approved session only',
      () async {
    for (final mode in ['cookie', 'bearer']) {
      final definition =
          SourceDefinition.parse(jsonEncode(accountFixture(mode)));
      final runtime = DeclarativeRuntime(definition, 'neutral-$mode',
          transport: DeclarativeTransport(definition, testOrigin: origin));
      final source =
          declarativeComicSource(runtime, '${directory.path}/$mode.data');
      ComicSource.sources.add(source);
      expect(
          (await source.account!.login('reader', 'neutral-password')).success,
          isTrue);
      expect(requests.take(2).map((r) => r.$1), ['/csrf', '/login']);
      expect(jsonDecode(bodies[1]), {
        'username': 'reader',
        'password': 'neutral-password',
        'csrf': 'neutral-csrf'
      });
      expect(source.data.containsKey('password'), isFalse);
      expect((await source.favoriteData!.loadComic(1)).data.single.id, 'book');
      expect(requests.last.$2, contains('session=neutral-session'));
      expect(
          requests.last.$3, mode == 'bearer' ? 'Bearer neutral-bearer' : null);
      expect((await runtime.writeFavorite('book', true)).success, isTrue);
      expect((await runtime.comments('book', 1)).items.single['content'],
          'Neutral comment');
      expect(
          (await runtime.sendComment('book', 'Neutral body')).success, isTrue);
      final image =
          await runtime.transport.image('https://neutral.example/p.png');
      await image.stream.drain<void>();
      expect(requests.last.$2, isNull);
      expect(requests.last.$3, isNull);
      await runtime.transport.text(Uri.parse('https://other.example/public'));
      expect(requests.last.$2, isNull);
      expect(requests.last.$3, isNull);
      final fresh = ComicSource.named(
          key: source.key, name: source.name, sourceDataPath: source.filePath);
      await fresh.loadData();
      expect(fresh.data['token'], source.data['token']);
      confirmWrites = false;
      final before = requests.length;
      expect((await runtime.sendComment('book', 'Rejected')).error, isTrue);
      expect(requests.length,
          before + 2); // exactly CSRF GET + one POST, no retry.
      confirmWrites = true;
      await source.account!.logout!();
      expect(source.isLoggedIn, isFalse);
      expect(runtime.transport.cookieJar!.snapshotAll(), isEmpty);
      expect((await runtime.writeFavorite('book', true)).error, isTrue);
      runtime.transport.close();
      runtime.transport.cookieJar?.dispose();
      ComicSource.sources.remove(source);
      requests.clear();
      bodies.clear();
    }
  });

  test(
      'isolated installed source can clear only its credentials and re-register',
      () async {
    final def = SourceDefinition.parse(jsonEncode(accountFixture('cookie')));
    final store = DeclarativeSources.store;
    final record =
        InstalledDeclarativeSource(def, 'isolated-credentials', 'local');
    store.installed[def.key] = record;
    final path = store.dataPath(record.installationId);
    await File(path).parent.create(recursive: true);
    await File(path).writeAsString(jsonEncode({
      'authOrigin': 'https://revoked.example',
      'token': 'old',
      'name': 'Old',
      'preference': 'keep'
    }));
    final jar = CookieJarSql('$path.cookies.db');
    jar.saveFromResponse(
        Uri.https('revoked.example', '/'), [Cookie('session', 'old')]);
    jar.dispose();
    try {
      await expectLater(
          DeclarativeSources.register(record), throwsFormatException);
      expect(DeclarativeSources.runtimes[def.key], isNull);
      final before = requests.length;
      await DeclarativeSources.clearCredentials(def.key);
      expect(requests.length, before);
      expect(ComicSource.require(def.key).data, {'preference': 'keep'});
      expect(
          DeclarativeSources.runtimes[def.key]!.transport.cookieJar!
              .snapshotAll(),
          isEmpty);
      expect(ComicSource.require(def.key).isLoggedIn, isFalse);
    } finally {
      DeclarativeSources.runtimes.remove(def.key)?.transport.close();
      ComicSource.sources.removeWhere((source) => source.key == def.key);
      store.installed.remove(def.key);
    }
  });

  test('failed durable login restores prior account and independent cookies',
      () async {
    final definition =
        SourceDefinition.parse(jsonEncode(accountFixture('cookie')));
    final runtime = DeclarativeRuntime(definition, 'rollback',
        transport: DeclarativeTransport(definition, testOrigin: origin));
    final source =
        declarativeComicSource(runtime, '${directory.path}/rollback.data');
    ComicSource.sources.add(source);
    source.data.addAll({
      'token': 'old-token',
      'name': 'Old',
      'authOrigin': 'https://neutral.example'
    });
    runtime.transport.authOrigin = 'https://neutral.example';
    runtime.transport.cookieJar!.saveFromResponse(
        Uri.parse('https://neutral.example/'),
        [Cookie('session', 'old-cookie')..path = '/']);
    source.writeDataFile =
        (_, __) async => throw const FileSystemException('injected');
    expect((await runtime.login('new', 'password')).error, isTrue);
    expect(source.data['name'], 'Old');
    expect(source.data['token'], 'old-token');
    expect(
        runtime.transport.cookieJar!
            .loadForRequest(Uri.parse('https://neutral.example/'))
            .single
            .value,
        'old-cookie');
    runtime.transport.close();
    runtime.transport.cookieJar?.dispose();
    ComicSource.sources.remove(source);
  });

  test('templates/options/deep data cannot mutate after validation', () {
    final raw = accountFixture('cookie');
    final definition = SourceDefinition.parse(jsonEncode(raw));
    expect(
        () => (definition.json['origins'] as Map)['api']
            .add('https://evil.example'),
        throwsUnsupportedError);
    final bad = accountFixture('cookie');
    (bad['images'] as Map)['request'] = {
      'url': 'https://neutral.example/{comicId'
    };
    expect(
        () => SourceDefinition.parse(jsonEncode(bad)), throwsFormatException);
    final options = accountFixture('cookie');
    (options['search'] as Map)['options'] = [
      {'id': 'x', 'label': 'X'},
      {'id': 'x', 'label': 'Again'}
    ];
    expect(() => SourceDefinition.parse(jsonEncode(options)),
        throwsFormatException);
  });
}
