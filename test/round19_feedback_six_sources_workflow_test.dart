// Real source page actions, network serialization/parsing, SQLite and queue IO.
// Only the HTTP adapter is replaced; no feedback-display helper is mocked.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/built_in/picacg.dart' as builtin;
import 'package:picakeep/components/components.dart' show NaviObserver;
import 'package:picakeep/components/pixiv_bookmark_button.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/pixiv_bookmark_state.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/jm_network/jm_headers.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/komiic_network/komiic_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/base_online_comic_page.dart';
import 'package:picakeep/pages/online_comic/chapter_download_selection.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/komiic_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/local_favorite_actions.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_logic.dart';
import 'package:picakeep/pages/online_comic/picacg_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/pixiv_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/pixiv_online_detail_view.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/ecb.dart';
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

class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Round19 fixture must not create a real HTTP client');
}

class _Wire implements HttpClientAdapter {
  _Wire(this.fixture);
  final _Platform fixture;
  @override
  Future<ResponseBody> fetch(RequestOptions request, Stream<Uint8List>? body,
          Future<void>? cancel) =>
      fixture.respond(request);
  @override
  void close({bool force = false}) {}
}

/// A neutral durable remote fixture. HTTP request forms are production forms.
class _Platform {
  _Platform(this.root);
  final Directory root;
  final writes = <(String, String, String)>[];
  final folders = <String>{};
  bool favorite = false;
  bool fail = false, failMove = false;
  String? failFolder;
  Completer<void>? gate;
  int mutations = 0;
  Dio dio([BaseOptions? options]) =>
      Dio(options)..httpClientAdapter = _Wire(this);
  Future<void> save() =>
      File(p.join(root.path, 'remote-state.json')).writeAsString(
          jsonEncode({'favorite': favorite, 'folders': folders.toList()}),
          flush: true);
  Future<Map<String, dynamic>> durable() async => jsonDecode(
          await File(p.join(root.path, 'remote-state.json')).readAsString())
      as Map<String, dynamic>;

  String jm(Map<String, dynamic> value, RequestOptions request) {
    final time = '${request.headers['tokenparam']}'.split(',').first;
    final key =
        utf8.encode(md5.convert(utf8.encode('$time$kJmSecret')).toString());
    final raw = utf8.encode(jsonEncode(value));
    final padded = Uint8List((raw.length + 15) ~/ 16 * 16)..setAll(0, raw);
    final output = Uint8List(padded.length);
    final cipher = ECBBlockCipher(AESEngine())..init(true, KeyParameter(key));
    for (var i = 0; i < padded.length; i += 16) {
      cipher.processBlock(padded, i, output, i);
    }
    return jsonEncode({'code': 200, 'data': base64Encode(output)});
  }

  Future<ResponseBody> respond(RequestOptions request) async {
    final uri = request.uri;
    final path = uri.path;
    final body = request.data;
    Map<String, dynamic> data() => body is Map
        ? Map<String, dynamic>.from(body)
        : body is String && body.startsWith('{')
            ? jsonDecode(body) as Map<String, dynamic>
            : <String, dynamic>{};
    final graph = uri.host == 'komiic.com';
    final operation = graph ? '${data()['operationName']}' : '';
    final isWrite = request.method != 'GET' &&
        (!graph ||
            operation == 'addComicToFolder' ||
            operation == 'removeComicToFolder');
    if (isWrite) {
      mutations++;
      writes.add((uri.host, path, '$body'));
      await gate?.future;
    }
    if (graph) {
      final variables = data()['variables'] as Map;
      if (operation == 'myFolder') {
        return _json({
          'data': {
            'folders': [
              {'id': 'A', 'name': 'A'},
              {'id': 'B', 'name': 'B'}
            ]
          }
        });
      }
      if (operation == 'comicInAccountFolders') {
        return _json({
          'data': {'comicInAccountFolders': folders.toList()}
        });
      }
      if (fail || variables['folderId'] == failFolder) {
        return _json({
          'errors': [
            {'message': 'Neutral mutation failure'}
          ]
        });
      }
      if (operation == 'addComicToFolder') {
        folders.add('${variables['folderId']}');
      } else if (operation == 'removeComicToFolder') {
        folders.remove('${variables['folderId']}');
      } else {
        throw StateError('Unexpected GraphQL operation $operation');
      }
      favorite = folders.isNotEmpty;
      await save();
      return _json({
        'data': {operation: true}
      });
    }
    if (uri.host == 'picaapi.picacomic.com') {
      if (fail) return _json({'message': 'Neutral mutation failure'}, 400);
      favorite = !favorite;
      await save();
      return _json({'code': 200, 'data': {}});
    }
    if (uri.host == 'www.pixiv.net') {
      if (path.startsWith('/ajax/illust/') && request.method == 'GET') {
        return _json({
          'error': false,
          'body': {
            'bookmarkData': favorite ? {'id': '99001', 'private': false} : null,
            'isBookmarkable': true
          }
        });
      }
      if (fail) {
        return _json({'error': true, 'message': 'Neutral mutation failure'});
      }
      if (path.endsWith('/add')) {
        favorite = true;
      } else if (path.endsWith('/delete')) {
        favorite = false;
      } else {
        throw StateError('Unexpected Pixiv endpoint $path');
      }
      await save();
      return _json({'error': false, 'body': {}});
    }
    if (uri.host.contains('hentai.org')) {
      if (fail) return ResponseBody.fromString('Failure', 200);
      final form = Uri.splitQueryString('$body');
      favorite = form['favcat'] != 'favdel';
      await save();
      return ResponseBody.fromString(
          '<html>Neutral saved response</html>', 200);
    }
    if (uri.host == 'nhentai.net') {
      if (fail) return ResponseBody.fromString('Neutral mutation failure', 500);
      favorite = !path.endsWith('/unfavorite') && request.method != 'DELETE';
      await save();
      return _json({});
    }
    // JM's real AES envelope, actual tokenparam and default-folder semantics.
    if (request.method == 'GET' && path == '/favorite') {
      return ResponseBody.fromString(
          jm({
            'folder_list': [
              {'FID': '7', 'name': 'B'}
            ]
          }, request),
          200);
    }
    if (fail || (path == '/favorite_folder' && failMove)) {
      return ResponseBody.fromString('Neutral mutation failure', 500);
    }
    if (path == '/favorite') {
      favorite = !favorite;
      await save();
      return ResponseBody.fromString(
          jm({'type': favorite ? 'add' : 'del'}, request), 200);
    }
    if (path == '/favorite_folder') {
      folders.add(Uri.splitQueryString('$body')['folder_id']!);
      await save();
      return ResponseBody.fromString(jm({'ok': true}, request), 200);
    }
    throw StateError('Unexpected fixture request ${request.method} $uri');
  }

  ResponseBody _json(Object body, [int status = 200]) =>
      ResponseBody.fromString(jsonEncode(body), status, headers: {
        Headers.contentTypeHeader: ['application/json']
      });
}

class _Case {
  const _Case(
      this.key, this.type, this.target, this.folder, this.page, this.data);
  final String key, target, folder;
  final FavoriteType type;
  final BaseOnlineComicPage<dynamic> Function() page;
  final dynamic Function(bool favorite) data;
}

final _cases = <_Case>[
  _Case(
      'picacg',
      FavoriteType.picacg,
      '62001',
      'picacg',
      () => const PicacgComicPageV2('62001'),
      (fav) => PicacgComicItem.fromApi(json: {
            '_id': '62001',
            'title': 'Neutral Pica',
            'author': 'Author',
            'isFavourite': fav,
          }, eps: [
            'First'
          ], recommendation: [])),
  _Case(
      'jm',
      FavoriteType.jm,
      '62002',
      '7',
      () => const JmComicPageV2('62002'),
      (fav) => JmComicInfo(
          id: '62002',
          title: 'Neutral JM',
          authors: const ['Author'],
          description: '',
          likes: 0,
          views: 0,
          comments: 0,
          tags: const [],
          works: const [],
          actors: const [],
          series: const {},
          epNames: const ['First'],
          isFavourite: fav,
          isLiked: false,
          coverUrl: '',
          relatedComics: const [])),
  _Case(
      'ehentai',
      FavoriteType.ehentai,
      'https://e-hentai.org/g/62003/neutral/',
      '0',
      () => const EhentaiComicPageV2('https://e-hentai.org/g/62003/neutral/'),
      (fav) => Gallery(
          'Neutral EH',
          'manga',
          '',
          'Author',
          0,
          null,
          '',
          {},
          [],
          {'gid': '62003', 'token': 'neutral'},
          fav,
          'https://e-hentai.org/g/62003/neutral/',
          '3',
          20,
          [],
          'jpg',
          100,
          null)),
  _Case(
      'nhentai',
      FavoriteType.nhentai,
      '62004',
      'nhentai',
      () => const NhentaiComicPageV2('62004'),
      (fav) => NhentaiComic(
          '62004',
          'Neutral NH',
          '',
          '',
          {
            'Pages': ['3']
          },
          fav,
          ['', '', ''],
          [],
          'neutral-csrf')),
  _Case(
      'komiic',
      FavoriteType.komiic,
      '62005',
      'A',
      () => const KomiicComicPageV2('62005'),
      (_) => const KomiicComicInfo(
          id: '62005',
          title: 'Neutral Komiic',
          coverUrl: '',
          authors: ['Author'],
          tags: [],
          description: '',
          status: '',
          year: '',
          updateTime: '',
          views: 0,
          monthViews: 0,
          favoriteCount: 0,
          chapters: [
            KomiicChapter(
                id: 'c1', serial: '1', type: 'chapter', dateUpdated: '')
          ],
          recommendations: [])),
];

dynamic _chapterData(_Case value) => switch (value.key) {
      'picacg' => PicacgComicItem.fromApi(
          json: {'_id': value.target, 'title': 'Neutral chapter selection'},
          eps: const ['First', 'Second', 'Third', 'Fourth'],
          recommendation: const []),
      'jm' => JmComicInfo(
          id: value.target,
          title: 'Neutral chapter selection',
          authors: const [],
          description: '',
          likes: 0,
          views: 0,
          comments: 0,
          tags: const [],
          works: const [],
          actors: const [],
          series: const {1: '7001', 2: '7002', 3: '7003', 4: '7004'},
          epNames: const ['First', 'Second', 'Third', 'Fourth'],
          isFavourite: false,
          isLiked: false,
          coverUrl: '',
          relatedComics: const []),
      'komiic' => KomiicComicInfo(
          id: value.target,
          title: 'Neutral chapter selection',
          coverUrl: '',
          authors: const [],
          tags: const [],
          description: '',
          status: '',
          year: '',
          updateTime: '',
          views: 0,
          monthViews: 0,
          favoriteCount: 0,
          recommendations: const [],
          chapters: List.generate(
              4,
              (i) => KomiicChapter(
                  id: 'c${i + 1}',
                  serial: '${i + 1}',
                  type: 'chapter',
                  dateUpdated: ''))),
      _ => throw StateError('Source has no chapter selector'),
    };

PixivComicInfo _pixiv(String id) => PixivComicInfo(
    id: id,
    title: 'Neutral Pixiv',
    author: 'Author',
    authorId: '',
    coverUrl: '',
    tags: const [],
    description: '',
    pageCount: 0,
    illustType: 0,
    likeCount: 0,
    viewCount: 0,
    width: 20,
    height: 30,
    isOriginal: true,
    createDate: '',
    uploadDate: '',
    userId: '1',
    isBookmarkable: true);

Future<void> _flush(WidgetTester tester, [int count = 1]) async {
  for (var i = 0; i < count; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _until(
    WidgetTester tester, bool Function() ready, String reason) async {
  for (var i = 0; i < 250 && !ready(); i++) {
    await _flush(tester);
  }
  if (!ready()) {
    debugPrintSynchronously('Round19 phase failed: $reason; '
        'tasks=${OnlineDownloadManager.instance.tasks.map((t) => '${t.sourceKey}/${t.taskId}/${t.paused}').toList()}; '
        'visible=${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).whereType<String>().toList()}');
  }
  expect(ready(), isTrue, reason: reason);
}

Future<void> _tapIO(WidgetTester tester, Finder control) =>
    tester.runAsync(() => tester.tap(control));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  final savedSources = List<ComicSource>.of(ComicSource.sources);
  final savedSettings = List<String>.of(appdata.settings);
  final savedHttp = HttpOverrides.current;
  final savedPicaData = Map<String, dynamic>.of(builtin.picacg.data);
  final local = LocalFavoritesManager();
  final downloads = OnlineDownloadManager.instance;
  late Directory workspace, root;
  late Dio savedNhDio;
  final savedSharedJar = SingleInstanceCookieJar.instance;
  late _Platform remote;
  var serial = 0;
  final registered = <String>[];
  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace =
        await Directory.systemTemp.createTemp('pk_round19_six_sources_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    SingleInstanceCookieJar(p.join(workspace.path, 'nh-cookies.db'));
    downloads.pauseAll();
    await downloads.persistQueue();
    await NhentaiNetwork().init();
    savedNhDio = NhentaiNetwork().dio;
  });
  setUp(() async {
    root = await Directory(p.join(workspace.path, 'case-${serial++}')).create();
    remote = _Platform(root);
    await remote.save();
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    await local.init();
    local.createFolder('A');
    local.createFolder('B');
    ComicSource.sources
      ..clear()
      ..addAll([
        for (final key in [
          'picacg',
          'jm',
          'ehentai',
          'nhentai',
          'komiic',
          'pixiv'
        ])
          ComicSource.named(
              key: key,
              name: key,
              data: {'token': 'neutral-account', 'userId': '1'})
      ]);
    appdata.settings[20] = '0';
    appdata.settings[15] = '0';
    appdata.settings[44] = '1';
    appdata.settings[49] = '0';
    appdata.settings[22] = p.join(root.path, 'downloads');
    appdata.settings[pixivDownloadDirSettingIndex] = p.join(root.path, 'pixiv');
    await Directory(appdata.settings[22]).create();
    builtin.picacg.data['token'] = 'neutral-account';
    PicacgNetwork().dioFactoryOverride = remote.dio;
    JmNetwork().dioFactoryOverride = remote.dio;
    KomiicNetwork().dioFactoryOverride = remote.dio;
    EhNetwork().dioFactoryOverride = remote.dio;
    EhNetwork().cookieJar.saveFromResponse(Uri.parse('https://e-hentai.org/'),
        [Cookie('ipb_member_id', 'neutral-member')]);
    NhentaiNetwork().cookieJar!.deleteUri(Uri.parse('https://nhentai.net/'));
    NhentaiNetwork().dio =
        remote.dio(BaseOptions(responseType: ResponseType.plain));
    PixivNetwork().dioFactoryOverride = () => remote.dio();
    await PixivNetwork().saveCookies(
        {'PHPSESSID': 'neutral-account', 'XSRF-TOKEN': 'neutral-csrf'});
    downloads.removeAll(downloads.tasks.map((t) => t.id).toList());
    await downloads.persistQueue();
    HttpOverrides.global = _Offline();
  });
  tearDown(() async {
    PicacgNetwork().dioFactoryOverride = null;
    JmNetwork().dioFactoryOverride = null;
    KomiicNetwork().dioFactoryOverride = null;
    EhNetwork().dioFactoryOverride = null;
    PixivNetwork().dioFactoryOverride = null;
    NhentaiNetwork().dio = savedNhDio;
    HttpOverrides.global = savedHttp;
    for (final tag in registered) {
      StateController.findOrNull<OnlineComicPageLogic>(tag: tag)?.dispose();
    }
    registered.clear();
    await downloads.persistQueue();
    local.dispose();
  });
  tearDownAll(() async {
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    builtin.picacg.data
      ..clear()
      ..addAll(savedPicaData);
    // Cookie singletons remain process-owned; no deletion under open SQLite DBs.
    SingleInstanceCookieJar.instance = savedSharedJar;
  });

  Future<GlobalKey<NavigatorState>> host(WidgetTester tester, _Case value,
      {bool favorite = false, dynamic dataOverride}) async {
    final page = value.page();
    final data = dataOverride ?? value.data(favorite);
    if (registered.contains(page.tag)) {
      StateController.findOrNull<OnlineComicPageLogic>(tag: page.tag)
          ?.dispose();
    } else {
      registered.add(page.tag);
    }
    void register<T>(T typed) => StateController.put(
        OnlineComicPageLogic<T>(loadData: () async => Res(typed))
          ..data = typed
          ..favorite = favorite
          ..loading = false,
        tag: page.tag);
    switch (value.key) {
      case 'picacg':
        register<PicacgComicItem>(data);
      case 'jm':
        register<JmComicInfo>(data);
      case 'ehentai':
        register<Gallery>(data);
      case 'nhentai':
        register<NhentaiComic>(data);
      case 'komiic':
        register<KomiicComicInfo>(data);
    }
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
        navigatorKey: navigator,
        home: Scaffold(
            body: Builder(
                builder: (context) => Column(children: [
                      TextButton(
                          onPressed: () => page.onFavorite(context, data),
                          child: const Text('平台收藏入口')),
                      TextButton(
                          onPressed: () => page.onDownload(context, data),
                          child: const Text('下载入口')),
                    ])))));
    await tester.pump();
    return navigator;
  }

  Future<void> panel(WidgetTester tester) async {
    await _tapIO(tester, find.text('平台收藏入口'));
    await _until(tester, () => find.text('网络').evaluate().isNotEmpty,
        'real platform panel opens');
    await _flush(tester, 15);
  }

  Future<void> add(WidgetTester tester, _Case value) async {
    await panel(tester);
    await _until(
        tester,
        () => find
            .byKey(ValueKey('folder-${value.folder}'))
            .evaluate()
            .isNotEmpty,
        'real source folders parsed');
    await _tapIO(tester, find.byKey(ValueKey('folder-${value.folder}')));
    await tester.pump();
    await _tapIO(tester, find.widgetWithText(FilledButton, '收藏'));
  }

  Future<void> disposeHost(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _flush(tester, 3);
    expect(tester.takeException(), isNull);
  }

  for (final value in _cases) {
    testWidgets(
        '${value.key}: production favorite persists, repeat keeps target, cancellation persists',
        (tester) async {
      await host(tester, value);
      await add(tester, value);
      await _until(tester, () => find.text('已加入网络收藏').evaluate().isNotEmpty,
          'persisted add feedback');
      expect((await tester.runAsync(remote.durable))!['favorite'], isTrue);
      expect(remote.writes, isNotEmpty);
      final writesBefore = remote.mutations;
      await host(tester, value, favorite: true);
      await add(tester, value);
      await _until(tester, () => find.text('已加入网络收藏').evaluate().isNotEmpty,
          'same target result');
      expect((await tester.runAsync(remote.durable))!['favorite'], isTrue);
      if (value.key == 'picacg' || value.key == 'nhentai') {
        expect(remote.mutations, writesBefore,
            reason: 'same target never toggles back');
      }
      await host(tester, value, favorite: true);
      await panel(tester);
      await _tapIO(tester, find.widgetWithText(FilledButton, '取消收藏'));
      await _until(tester, () => find.text('已取消网络收藏').evaluate().isNotEmpty,
          'persisted removal feedback');
      expect((await tester.runAsync(remote.durable))!['favorite'], isFalse);
      expect(
          StateController.find<OnlineComicPageLogic>(tag: value.page().tag)
              .favorite,
          isFalse);
      await disposeHost(tester);
    });

    testWidgets(
        '${value.key}: production modal cancellation writes nothing; failure remains retryable',
        (tester) async {
      await host(tester, value);
      await panel(tester);
      final sheetContext = tester.element(find.text('网络'));
      Navigator.of(sheetContext).pop();
      await _flush(tester, 15);
      expect(remote.mutations, 0);
      expect((await tester.runAsync(remote.durable))!['favorite'], isFalse);
      remote.fail = true;
      await add(tester, value);
      await _until(
          tester, () => remote.mutations > 0, 'real failure endpoint reached');
      await _flush(tester, 20);
      expect(find.text('网络'), findsOneWidget,
          reason: 'failed sheet remains open');
      expect(find.text('已加入网络收藏'), findsNothing);
      expect(
          find.textContaining(switch (value.key) {
            'ehentai' => '平台收藏失败',
            'komiic' => '收藏失败',
            _ => '操作失败',
          }),
          findsWidgets);
      expect((await tester.runAsync(remote.durable))!['favorite'], isFalse);
      remote.fail = false;
      await _tapIO(tester, find.widgetWithText(FilledButton, '收藏'));
      await _until(tester, () => find.text('已加入网络收藏').evaluate().isNotEmpty,
          'retry writes target');
      expect((await tester.runAsync(remote.durable))!['favorite'], isTrue);
      await disposeHost(tester);
    });

    testWidgets(
        '${value.key}: late committed request cannot publish feedback on another route',
        (tester) async {
      final navigator = await host(tester, value);
      remote.gate = (await tester.runAsync(() async => Completer<void>()))!;
      await add(tester, value);
      await _until(tester, () => remote.mutations > 0,
          'request accepted before navigation');
      // Drop both the pending sheet and its source subtree, retaining a new route.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester
          .pumpWidget(const MaterialApp(home: Scaffold(body: Text('另一个页面'))));
      remote.gate!.complete();
      await _until(
          tester, () => remote.favorite, 'accepted write still commits');
      await _flush(tester, 15);
      expect(find.text('已加入网络收藏'), findsNothing);
      expect(find.text('正在提交网络收藏…'), findsNothing);
      expect(navigator.currentState, isNull);
      expect((await tester.runAsync(remote.durable))!['favorite'], isTrue);
      await disposeHost(tester);
    });

    testWidgets(
        '${value.key}: actual download UI persists queue and repeated request never creates another task',
        (tester) async {
      await host(tester, value);
      await _tapIO(tester, find.text('下载入口'));
      if (value.key == 'ehentai') {
        await _flush(tester, 15);
        await _tapIO(tester, find.widgetWithText(FilledButton, '确认'));
      }
      await _until(
          tester,
          () =>
              downloads.tasks.length == 1 &&
              find.text('已加入下载队列').evaluate().isNotEmpty,
          'queue persistence precedes UI success');
      await tester.runAsync(downloads.persistQueue);
      final queue =
          File(p.join(workspace.path, 'download', 'download_queue.json'));
      expect((jsonDecode((await tester.runAsync(queue.readAsString))!) as List),
          hasLength(1));
      expect(downloads.tasks.single.paused, isTrue);
      final id = downloads.tasks.single.id;
      await _tapIO(tester, find.text('下载入口'));
      if (value.key == 'ehentai') {
        await _flush(tester, 15);
        await _tapIO(tester, find.widgetWithText(FilledButton, '确认'));
      }
      await _flush(tester, 25);
      expect(downloads.tasks, hasLength(1));
      expect(downloads.tasks.single.id, id);
      expect(find.text('已加入下载队列').evaluate().length, lessThanOrEqualTo(1));
      expect(find.text(value.key == 'ehentai' ? '已在下载队列中' : '已下载或已在下载队列中'),
          findsOneWidget);
      await disposeHost(tester);
    });

    testWidgets(
        '${value.key}: account changes during modal reject write and late account result stays off',
        (tester) async {
      await host(tester, value);
      await panel(tester);
      ComicSource.find(value.key)!.data['token'] = 'different-neutral-account';
      await _tapIO(tester, find.byKey(ValueKey('folder-${value.folder}')));
      await tester.pump();
      await _tapIO(tester, find.widgetWithText(FilledButton, '收藏'));
      await _until(
          tester,
          () => find.text('账号或来源已改变，请重新确认').evaluate().isNotEmpty,
          'pre-submit account rejected');
      expect(remote.mutations, 0);
      await disposeHost(tester);
      ComicSource.find(value.key)!.data['token'] = 'neutral-account';
      await host(tester, value);
      remote.gate = (await tester.runAsync(() async => Completer<void>()))!;
      await add(tester, value);
      await _until(tester, () => remote.mutations == 1,
          'accepted before account change');
      ComicSource.find(value.key)!.data['token'] = 'different-neutral-account';
      remote.gate!.complete();
      await _until(tester, () => remote.favorite,
          'accepted original account write commits');
      await _flush(tester, 15);
      expect(find.text('已加入网络收藏'), findsNothing);
      expect(
          StateController.find<OnlineComicPageLogic>(tag: value.page().tag)
              .favorite,
          isFalse);
      await disposeHost(tester);
    });
  }

  testWidgets(
      'JM: add commits but failed move is explicit partial, no undo toggle',
      (tester) async {
    final value = _cases.firstWhere((v) => v.key == 'jm');
    remote.failMove = true;
    await host(tester, value);
    await add(tester, value);
    await _until(
        tester,
        () => find.text('已收藏，但移入所选收藏夹失败；请从网络收藏页重新移夹').evaluate().isNotEmpty,
        'partial outcome text on parent route');
    final state = (await tester.runAsync(remote.durable))!;
    expect(state['favorite'], isTrue);
    expect(state['folders'], isEmpty);
    expect(remote.writes.where((w) => w.$2 == '/favorite'), hasLength(1));
    expect(
        StateController.find<OnlineComicPageLogic>(tag: value.page().tag)
            .favorite,
        isTrue);
    await disposeHost(tester);
  });

  testWidgets(
      'Komiic: partial multi-folder cancellation retries only remaining folders',
      (tester) async {
    final value = _cases.last;
    remote.folders.addAll(['A', 'B']);
    remote.favorite = true;
    await tester.runAsync(remote.save);
    remote.failFolder = 'B';
    await host(tester, value, favorite: true);
    await panel(tester);
    await _tapIO(tester, find.widgetWithText(FilledButton, '取消收藏'));
    await _until(
        tester,
        () =>
            find.text('已从 1 个收藏夹移除，其余取消失败；再次提交只处理剩余收藏夹').evaluate().isNotEmpty,
        'partial mutation must remain visible');
    expect((await tester.runAsync(remote.durable))!['folders'], ['B']);
    remote.failFolder = null;
    await _tapIO(tester, find.widgetWithText(FilledButton, '取消收藏'));
    await _until(tester, () => find.text('已取消网络收藏').evaluate().isNotEmpty,
        'retry removes remainder');
    expect((await tester.runAsync(remote.durable))!['folders'], isEmpty);
    final removed = remote.writes
        .where((w) => w.$3.contains('removeComicToFolder'))
        .map((w) => (jsonDecode(w.$3) as Map)['variables']['folderId'])
        .toList();
    expect(removed, ['A', 'B', 'B']);
    await disposeHost(tester);
  });

  for (final value in [
    ..._cases,
    _Case('pixiv', FavoriteType.pixiv, '62006', '',
        () => const PixivComicPageV2('62006'), (_) => _pixiv('62006'))
  ]) {
    testWidgets(
        '${value.key}: local UI commits SQLite, unchanged selection is no-op, cancel and remove persist',
        (tester) async {
      final item = FavoriteItem(
          target: value.target,
          name: 'Neutral ${value.key}',
          coverPath: '',
          author: 'Author',
          type: value.type,
          tags: const []);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Builder(
                  builder: (context) => TextButton(
                      onPressed: () =>
                          showLocalFavoriteFoldersWithFeedback(context, item),
                      child: const Text('本地入口'))))));
      Future<void> open() async {
        await _tapIO(tester, find.text('本地入口'));
        await _flush(tester, 15);
      }

      await open();
      await _tapIO(tester, find.text('A'));
      await _tapIO(tester, find.text('完成'));
      await _until(tester, () => find.text('已添加到本地收藏').evaluate().isNotEmpty,
          'SQLite write feedback');
      expect(local.comicExists('A', value.target, value.type.key), isTrue);
      await tester.runAsync(() async {
        local.dispose();
        await local.init();
      });
      expect(local.getAllComics('A').single.target, value.target);
      await open();
      await _tapIO(tester, find.text('完成'));
      await _flush(tester, 15);
      expect(local.getAllComics('A'), hasLength(1));
      await open();
      await _tapIO(tester, find.text('B'));
      await _tapIO(tester, find.text('取消'));
      await _flush(tester, 15);
      expect(local.comicExists('B', value.target, value.type.key), isFalse);
      await open();
      await _tapIO(tester, find.text('A'));
      await _tapIO(tester, find.text('完成'));
      await _until(
          tester,
          () => !local.comicExists('A', value.target, value.type.key),
          'actual relation removed');
      await _until(tester, () => find.text('已取消本地收藏').evaluate().isNotEmpty,
          'parent removal feedback settled');
      await tester.runAsync(() async {
        local.dispose();
        await local.init();
      });
      expect(local.comicExists('A', value.target, value.type.key), isFalse);
      await disposeHost(tester);
    });
  }

  testWidgets(
      'six-source local batch uses actual SQL partial failures, retains successes and idempotent retry',
      (tester) async {
    final items = [
      for (final value in _cases)
        FavoriteItem(
            target: value.target,
            name: value.key,
            coverPath: '',
            author: '',
            type: value.type,
            tags: const []),
      FavoriteItem(
          target: '62006',
          name: 'pixiv',
          coverPath: '',
          author: '',
          type: FavoriteType.pixiv,
          tags: const [])
    ];
    final db = sqlite3.open(p.join(root.path, 'local_favorite.db'));
    db.execute(
        'CREATE TRIGGER reject BEFORE INSERT ON "B" BEGIN SELECT RAISE(ABORT, \'Neutral fixture SQL failure\'); END;');
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () async {
                      final result =
                          await showAddToLocalFavoriteFolders(context, items);
                      if (context.mounted && result != null) {
                        showLocalFavoriteResultFeedback(context, result,
                            batch: true);
                      }
                    },
                    child: const Text('批量入口'))))));
    Future<void> submit() async {
      await _tapIO(tester, find.text('批量入口'));
      await _flush(tester, 15);
      await _tapIO(tester, find.text('A'));
      await _tapIO(tester, find.text('B'));
      await _tapIO(tester, find.text('添加到所选收藏夹'));
      await _until(tester, () => find.byType(AlertDialog).evaluate().isEmpty,
          'real batch returns receipt');
    }

    await submit();
    expect(local.getAllComics('A'), hasLength(6));
    expect(local.getAllComics('B'), isEmpty);
    expect(find.textContaining('6 项失败'), findsOneWidget);
    db.execute('DROP TRIGGER reject');
    db.dispose();
    await submit();
    expect(local.getAllComics('A'), hasLength(6));
    expect(local.getAllComics('B'), hasLength(6));
    expect(find.textContaining('6 项已存在'), findsWidgets);
    await disposeHost(tester);
  });

  Future<void> pixivHost(WidgetTester tester) async {
    const page = PixivComicPageV2('62006');
    final store = PixivBookmarkStateStore();
    await tester.pumpWidget(MaterialApp(
        navigatorObservers: [NaviObserver()],
        home: PixivOnlineDetailView(
          comicId: '62006',
          loadDetail: () async => Res(_pixiv('62006')),
          loadPages: (_) async => const Res([]),
          writeBookmark: (id, {required isAdding, required isPrivate}) =>
              PixivNetwork().setBookmark(id,
                  isAdding: isAdding,
                  visibility: isPrivate
                      ? PixivBookmarkVisibility.private
                      : PixivBookmarkVisibility.public),
          onRead: (_, __, ___) {},
          onDownload: page.onDownload,
          onDownloadLongPress: page.onDownloadLongPress,
          onTagTap: (_, __, ___) {},
          bookmarkStore: store,
          accountIdentity: () => 'neutral-account',
          isLoggedIn: () => true,
          loadRecommendations: (_) async =>
              const Res(PixivRecommendationsPage(items: [], nextIds: [])),
        )));
    await _until(
        tester,
        () => find.byType(PixivBookmarkButton).evaluate().isNotEmpty,
        'real drawer bookmark control');
  }

  Future<void> pixivPress(WidgetTester tester, {bool private = false}) async {
    final button = tester
        .widget<PixivBookmarkButton>(find.byType(PixivBookmarkButton).first);
    if (private) {
      button.onLongPress!();
    } else {
      button.onPressed!();
    }
    await tester.pump();
  }

  testWidgets(
      'Pixiv: production drawer + real writer public/private, busy duplicate, failure and removal',
      (tester) async {
    await pixivHost(tester);
    remote.gate = (await tester.runAsync(() async => Completer<void>()))!;
    await pixivPress(tester);
    await _until(
        tester, () => remote.mutations == 1, 'production JSON add endpoint');
    final button = tester
        .widget<PixivBookmarkButton>(find.byType(PixivBookmarkButton).first);
    expect(button.busy, isTrue);
    button.onPressed?.call();
    await _flush(tester, 5);
    expect(remote.mutations, 1);
    remote.gate!.complete();
    remote.gate = null;
    await _until(tester, () => find.text('已添加公开收藏').evaluate().isNotEmpty,
        'public bookmark feedback');
    expect((await tester.runAsync(remote.durable))!['favorite'], isTrue);
    await pixivPress(tester);
    await _until(tester, () => !remote.favorite, 'latest bookmark ID delete');
    expect(remote.writes.last.$2, '/ajax/illusts/bookmarks/delete');
    await _until(
        tester,
        () =>
            find.text('已取消收藏').evaluate().isNotEmpty &&
            !tester
                .widget<PixivBookmarkButton>(
                    find.byType(PixivBookmarkButton).first)
                .busy,
        'removal UI settles before next accepted action');
    remote.fail = true;
    await pixivPress(tester);
    await _flush(tester, 25);
    expect(remote.favorite, isFalse);
    expect(
        tester
            .widget<PixivBookmarkButton>(find.byType(PixivBookmarkButton).first)
            .isBookmarked,
        isFalse);
    expect(find.textContaining('Neutral mutation failure'), findsWidgets);
    remote.fail = false;
    await pixivPress(tester, private: true);
    await _until(tester, () => remote.favorite, 'private bookmark commits');
    expect((jsonDecode(remote.writes.last.$3) as Map)['restrict'], 1);
    await disposeHost(tester);
  });

  testWidgets(
      'Pixiv: actual download action persists target queue and existing receipt',
      (tester) async {
    const page = PixivComicPageV2('62006');
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => page.onDownload(context, _pixiv('62006')),
                    child: const Text('Pixiv下载'))))));
    await _tapIO(tester, find.text('Pixiv下载'));
    await _until(
        tester,
        () =>
            downloads.tasks.length == 1 &&
            find.text('已加入下载队列').evaluate().isNotEmpty,
        'production library default target + durable queue');
    final target = downloads.tasks.single.pixivTarget;
    expect(target, isNotNull);
    await _tapIO(tester, find.text('Pixiv下载'));
    await _until(tester, () => find.text('已下载或已在下载队列中').evaluate().isNotEmpty,
        'existing receipt');
    expect(downloads.tasks, hasLength(1));
    expect(downloads.tasks.single.pixivTarget, target);
    await disposeHost(tester);
  });

  for (final value in [
    ..._cases,
    _Case('pixiv', FavoriteType.pixiv, '62006', '',
        () => const PixivComicPageV2('62006'), (_) => _pixiv('62006'))
  ]) {
    testWidgets(
        '${value.key}: production download save failure never emits success or leaves new task',
        (tester) async {
      final page = value.page();
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Builder(
                  builder: (context) => TextButton(
                      onPressed: () =>
                          page.onDownload(context, value.data(false)),
                      child: const Text('失败下载入口'))))));
      final queue =
          File(p.join(workspace.path, 'download', 'download_queue.json'));
      await tester.runAsync(() async {
        await downloads.persistQueue();
        await queue.delete();
        await Directory(queue.path).create();
      });
      try {
        await _tapIO(tester, find.text('失败下载入口'));
        if (value.key == 'ehentai') {
          await _flush(tester, 15);
          await _tapIO(tester, find.widgetWithText(FilledButton, '确认'));
        }
        await _until(
            tester,
            () => find.textContaining('入队失败').evaluate().isNotEmpty,
            'durable save failure displayed');
        expect(downloads.tasks, isEmpty);
        expect(find.text('已加入下载队列'), findsNothing);
        expect(find.text('已下载或已在下载队列中'), findsNothing);
      } finally {
        await tester.runAsync(() => Directory(queue.path).delete());
        await tester.runAsync(downloads.persistQueue);
      }
      await disposeHost(tester);
    });
  }

  testWidgets(
      'EH: cancelling actual download choice produces no task or message',
      (tester) async {
    await host(tester, _cases[2]);
    await _tapIO(tester, find.text('下载入口'));
    await _flush(tester, 15);
    await _tapIO(tester, find.text('取消'));
    await _flush(tester, 15);
    expect(downloads.tasks, isEmpty);
    expect(find.text('已加入下载队列'), findsNothing);
    await disposeHost(tester);
  });

  testWidgets(
      'Pixiv: leaving actual drawer before late bookmark commit clears visual result',
      (tester) async {
    await pixivHost(tester);
    remote.gate = (await tester.runAsync(() async => Completer<void>()))!;
    await pixivPress(tester);
    await _until(tester, () => remote.mutations == 1, 'accepted real writer');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: Text('离开作品'))));
    remote.gate!.complete();
    await _until(
        tester, () => remote.favorite, 'accepted request still commits');
    await _flush(tester, 15);
    expect((await tester.runAsync(remote.durable))!['favorite'], isTrue);
    expect(find.text('已收藏'), findsNothing);
    expect(find.byKey(const ValueKey('pixiv-bookmark-feedback')), findsNothing);
    await disposeHost(tester);
  });

  testWidgets(
      'two production download actions retain independent concurrent messages and two durable tasks',
      (tester) async {
    final nh = _cases[3];
    final jm = _cases[1];
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => Column(children: [
                      TextButton(
                          onPressed: () =>
                              nh.page().onDownload(context, nh.data(false)),
                          child: const Text('NH入队')),
                      TextButton(
                          onPressed: () =>
                              jm.page().onDownload(context, jm.data(false)),
                          child: const Text('JM入队')),
                    ])))));
    await _tapIO(tester, find.text('NH入队'));
    await _tapIO(tester, find.text('JM入队'));
    await _until(
        tester,
        () =>
            downloads.tasks.length == 2 &&
            find.text('已加入下载队列').evaluate().length == 2,
        'two accepted transactions keep independent feedback');
    await tester.runAsync(downloads.persistQueue);
    final file =
        File(p.join(workspace.path, 'download', 'download_queue.json'));
    expect((jsonDecode((await tester.runAsync(file.readAsString))!) as List),
        hasLength(2));
    await disposeHost(tester);
  });

  for (final value in _cases
      .where((v) => const ['picacg', 'jm', 'komiic'].contains(v.key))) {
    testWidgets(
        '${value.key}: actual chapter selector cancels, persists sparse selection, rolls back failed supplement and disables duplicates',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final data = _chapterData(value);
      await host(tester, value, dataOverride: data);
      final queue =
          File(p.join(workspace.path, 'download', 'download_queue.json'));
      Future<void> openChapters() async {
        await _tapIO(tester, find.text('下载入口'));
        await _until(
            tester,
            () =>
                find.byType(ChapterDownloadSelection).evaluate().isNotEmpty &&
                find
                    .byKey(const ValueKey('chapter-download-3'))
                    .evaluate()
                    .isNotEmpty,
            'production chapter statuses loaded');
        // Cells exist while the modal entrance is still below the viewport.
        // Wait for the actual route animation before hit-testing its controls.
        await _flush(tester, 20);
        await tester.ensureVisible(find.text('取消'));
        await tester.pump();
        expect(tester.getCenter(find.text('取消')).dy, lessThan(900));
      }

      Future<void> choose(int index) async {
        await tester
            .ensureVisible(find.byKey(ValueKey('chapter-download-$index')));
        await tester.pump();
        await _tapIO(tester, find.byKey(ValueKey('chapter-download-$index')));
        await tester.pump();
      }

      Future<List<dynamic>> durableQueue() async =>
          jsonDecode((await tester.runAsync(queue.readAsString))!)
              as List<dynamic>;

      await openChapters();
      await choose(0);
      await _tapIO(tester, find.text('取消'));
      await _until(
          tester,
          () => find.byType(ChapterDownloadSelection).evaluate().isEmpty,
          'cancel closes actual selector');
      expect(downloads.tasks, isEmpty);
      expect(await durableQueue(), isEmpty);
      expect(find.text('已加入下载队列'), findsNothing);

      await openChapters();
      await choose(0);
      await choose(2);
      expect(find.text('共 4 章，已选 2 章'), findsOneWidget);
      await _tapIO(tester, find.widgetWithText(FilledButton, '下载所选（2）'));
      await _until(
          tester,
          () =>
              find.byType(ChapterDownloadSelection).evaluate().isEmpty &&
              find.text('已加入下载队列').evaluate().isNotEmpty,
          'sparse selection commits before parent feedback');
      final existing = downloads.tasks.single;
      expect(existing.requestedChapters, [0, 2]);
      expect((await durableQueue()).single['chapterIndexes'], [0, 2]);
      expect(remote.mutations, 0);
      await tester.pump(const Duration(seconds: 3));

      await openChapters();
      for (final index in [0, 2]) {
        expect(
            tester
                .widget<Semantics>(
                    find.byKey(ValueKey('chapter-download-$index')))
                .properties
                .enabled,
            isFalse,
            reason: 'already paused/queued chapters cannot be resubmitted');
      }
      await choose(0);
      expect(find.text('共 4 章，已选 0 章'), findsOneWidget);
      await choose(1);
      final savedQueue = (await tester.runAsync(queue.readAsString))!;
      await tester.runAsync(() async {
        await queue.delete();
        await Directory(queue.path).create();
      });
      try {
        await _tapIO(tester, find.widgetWithText(FilledButton, '下载所选（1）'));
        await _until(
            tester,
            () => find.textContaining('章节入队失败').evaluate().isNotEmpty,
            'actual supplement disk failure remains in selector');
        expect(find.byType(ChapterDownloadSelection), findsOneWidget);
        expect(downloads.tasks.single, same(existing));
        expect(existing.requestedChapters, [0, 2]);
        expect(find.textContaining('已补入'), findsNothing);
        expect(find.text('已加入下载队列'), findsNothing);
      } finally {
        await tester.runAsync(() async {
          await Directory(queue.path).delete();
          await queue.writeAsString(savedQueue, flush: true);
        });
      }
      expect((await durableQueue()).single['chapterIndexes'], [0, 2]);
      await _tapIO(tester, find.widgetWithText(FilledButton, '下载所选（1）'));
      await _until(
          tester,
          () =>
              find.byType(ChapterDownloadSelection).evaluate().isEmpty &&
              find.text('已补入 1 章到下载队列').evaluate().isNotEmpty,
          'retry commits only selected remaining chapter');
      expect(downloads.tasks, hasLength(1));
      expect(downloads.tasks.single, same(existing));
      expect(existing.requestedChapters, [0, 1, 2]);
      expect((await durableQueue()).single['chapterIndexes'], [0, 1, 2]);
      await tester.pump(const Duration(seconds: 3));

      await openChapters();
      await _tapIO(tester, find.text('全选可下载'));
      await tester.pump();
      expect(find.text('共 4 章，已选 1 章'), findsOneWidget);
      await _tapIO(tester, find.widgetWithText(FilledButton, '下载所选（1）'));
      await _until(
          tester,
          () => find.byType(ChapterDownloadSelection).evaluate().isEmpty,
          'last available chapter supplements existing task');
      expect(existing.requestedChapters, [0, 1, 2, 3]);
      final completeQueue = (await tester.runAsync(queue.readAsString))!;
      await openChapters();
      await _tapIO(tester, find.text('全选可下载'));
      await tester.pump();
      expect(find.text('共 4 章，已选 0 章'), findsOneWidget);
      expect(
          tester
              .widget<FilledButton>(
                  find.widgetWithText(FilledButton, '下载所选（0）'))
              .onPressed,
          isNull);
      await _tapIO(tester, find.text('取消'));
      await _until(
          tester,
          () => find.byType(ChapterDownloadSelection).evaluate().isEmpty,
          'all queued selector cancellation');
      expect(downloads.tasks.single, same(existing));
      expect((await tester.runAsync(queue.readAsString))!, completeQueue);
      expect(remote.mutations, 0);
      await disposeHost(tester);
    });
  }

  for (final value
      in _cases.where((v) => const ['ehentai', 'nhentai'].contains(v.key))) {
    testWidgets(
        '${value.key}: actual raw authentication cookie change rejects old panel before write and hides late committed result',
        (tester) async {
      final source = ComicSource.find(value.key)!;
      final storedToken = source.data['token'];
      void cookies(String identity) {
        final jar = value.key == 'ehentai'
            ? EhNetwork().cookieJar
            : NhentaiNetwork().cookieJar!;
        jar.saveFromResponse(
            Uri.parse(value.key == 'ehentai'
                ? 'https://e-hentai.org/'
                : 'https://nhentai.net/'),
            value.key == 'ehentai'
                ? [
                    Cookie('ipb_member_id', identity),
                    Cookie('ipb_pass_hash', '$identity-auth'),
                  ]
                : [
                    Cookie('access_token', '$identity-access'),
                    Cookie('refresh_token', '$identity-refresh'),
                    Cookie('csrftoken', '$identity-csrf'),
                  ]);
      }

      cookies('neutral-A');
      await host(tester, value);
      await panel(tester);
      cookies('neutral-B');
      expect(source.data['token'], storedToken);
      await _tapIO(tester, find.byKey(ValueKey('folder-${value.folder}')));
      await tester.pump();
      await _tapIO(tester, find.widgetWithText(FilledButton, '收藏'));
      await _until(
          tester,
          () => find.text('账号或来源已改变，请重新确认').evaluate().isNotEmpty,
          'raw cookie identity rejects before actual production writer');
      expect(remote.mutations, 0);
      expect((await tester.runAsync(remote.durable))!['favorite'], isFalse);
      expect(find.text('网络'), findsOneWidget);
      await disposeHost(tester);

      cookies('neutral-A');
      remote.gate = (await tester.runAsync(() async => Completer<void>()))!;
      await host(tester, value);
      await add(tester, value);
      await _until(tester, () => remote.mutations == 1,
          'real request accepted with original cookie');
      cookies('neutral-B');
      expect(source.data['token'], storedToken);
      remote.gate!.complete();
      await _until(tester, () => remote.favorite,
          'accepted old account write still commits fixture');
      await _flush(tester, 20);
      expect((await tester.runAsync(remote.durable))!['favorite'], isTrue);
      expect(find.text('已加入网络收藏'), findsNothing);
      expect(
          StateController.find<OnlineComicPageLogic>(tag: value.page().tag)
              .favorite,
          isFalse);
      expect(find.text('网络'), findsOneWidget);
      await disposeHost(tester);
    });
  }
}
