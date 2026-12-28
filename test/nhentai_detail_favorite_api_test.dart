/// NH 详情页收藏态：v2 API（Check Favorite）主来源 + HTML 回退测试。
///
/// 背景（114 §11，2026-12-15 真机）：登录后 `/g/` 已能打开，但已收藏条目详情显示
/// 「未收藏」；浏览器里已收藏按钮文案是 `"Unfavorite (1596)"`（带收藏数），HTML
/// 选择器/文案不可靠；真机日志证明 `api/v2/*` 不被 CF 挑战，且同一 token 的
/// `POST /api/v2/galleries/{id}/favorite` 与 `GET /api/v2/favorites` 成功。
///
/// 契约（`docs/API/nhentai.json`，nhentai API 2.0.0+e6c54d1）：
///   GET /api/v2/galleries/{gallery_id}/favorite（Check Favorite）
///   Authorization: User <access_token>
///   → FavoriteResponse `{ favorited: bool, num_favorites: int|null }`
/// 限速 15/min per user；401/429 时回退 HTML，不阻断详情页。
///
/// 本文件锁定：
/// 1. `favorited: true/false/0/1` 是主来源，可覆盖 HTML 文案（API 权威）；
/// 2. 401 / 429 / 非法 JSON / 缺字段 / 未登录 → 回退 HTML 前缀判定；
/// 3. 选择器失效（无 `button#favorite`）但 API 可用时仍能判出已收藏（真机最可能
///    的故障形态）；
/// 4. 请求带 `Authorization: User <token>`；`[NH Favorite]` 日志字段与不泄露约束；
/// 5. `/random` 先解析真实 gallery id，再查该 id 的收藏态。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:sqlite3/open.dart';

/// 能通过详情页分类器（`#cover` + `div.tag-container`）的最小 gallery 夹具。
///
/// `favoriteButton` 是 `button#favorite` 的完整 HTML（null 表示页面上没有该按钮）；
/// `galleryId` 为 true 时带 `h3#gallery_id`，供 `/random` 解析真实 id。
String _detailHtml({String? favoriteButton, bool galleryId = false}) => '''
<html><body>
  <div id="cover" class="cover"><a href="/g/123456/1/"><img src="https://t.nhentai.net/galleries/123456/cover.jpg" /></a></div>
  <h1 class="title"><span class="pretty">Sample Favorite Title</span></h1>
  <div class="tag-container">Tags: <span class="name">big breasts</span></div>
  ${galleryId ? '<h3 id="gallery_id">Gallery 777888</h3>' : ''}
  ${favoriteButton ?? ''}
</body></html>
''';

class _RoutingAdapter implements HttpClientAdapter {
  _RoutingAdapter(this.respond);

  final ResponseBody Function(RequestOptions options) respond;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _jsonResponse(String body, [int status = 200]) =>
    ResponseBody.fromString(body, status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });

ResponseBody _htmlResponse(String body) =>
    ResponseBody.fromString(body, 200, headers: {
      Headers.contentTypeHeader: ['text/html; charset=utf-8'],
    });

String _favoriteJson(Object? favorited) =>
    jsonEncode({'favorited': favorited, 'num_favorites': 1596});

String? _header(RequestOptions options, String name) {
  for (final entry in options.headers.entries) {
    if (entry.key.toLowerCase() == name.toLowerCase()) {
      return '${entry.value}';
    }
  }
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 本机 sqlite3 动态库随仓库放在 windows/ 下（与其它 cookie 持久化测试一致）。
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open(
      '${Directory.current.path}${Platform.pathSeparator}windows'
      '${Platform.pathSeparator}sqlite3.dll',
    ),
  );

  late Directory directory;
  late SingleInstanceCookieJar jar;
  SingleInstanceCookieJar? originalInstance;

  final rootUri = Uri.parse('https://nhentai.net/');
  Cookie seed(String name, String value) => Cookie(name, value)
    ..domain = '.nhentai.net'
    ..path = '/';

  setUp(() async {
    LogManager.clear();
    originalInstance = SingleInstanceCookieJar.instance;
    SingleInstanceCookieJar.instance = null;
    directory = await Directory.systemTemp.createTemp('nh_fav_api_');
    jar = SingleInstanceCookieJar('${directory.path}/cookies.db');
  });

  tearDown(() async {
    jar.dispose();
    SingleInstanceCookieJar.instance = originalInstance;
    await directory.delete(recursive: true);
  });

  /// 建一个不触网的详情网络：`/favorite` 走 [favorite]，其余 URL 返回 [html]。
  ///
  /// 注入 Dio 会跳过 `init()`（无真实 jar/appdata），但 `get()` 仍会执行
  /// `_syncLoggedFromJar()`，`_getAccessToken()` 读本次测试的临时 jar。
  ({NhentaiNetwork network, _RoutingAdapter adapter}) buildNetwork({
    required String html,
    required ResponseBody Function(RequestOptions) favorite,
    bool loggedIn = true,
    String token = 'secret-access-token',
  }) {
    if (loggedIn) jar.saveFromResponse(rootUri, [seed('access_token', token)]);
    final adapter = _RoutingAdapter((options) {
      if (options.uri.path.endsWith('/favorite')) return favorite(options);
      return _htmlResponse(html);
    });
    final dio = Dio(BaseOptions(
      validateStatus: (i) => i == 200 || i == 301 || i == 302 || i == 308,
    ))..httpClientAdapter = adapter;
    final network = NhentaiNetwork.forTesting(dio: dio)
      ..cookieJar = jar
      ..logged = loggedIn;
    return (network: network, adapter: adapter);
  }

  group('v2 Check Favorite 为主来源', () {
    test('API favorited=true 覆盖 HTML "Favorite (1596)"；请求带 User token', () async {
      final built = buildNetwork(
        html: _detailHtml(
            favoriteButton:
                '<button id="favorite"><span class="text">Favorite (1596)</span></button>'),
        favorite: (_) => _jsonResponse(_favoriteJson(true)),
      );

      final res = await built.network.getComicInfo('123456');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.favorite, isTrue);
      expect(
        built.adapter.requests.map((r) => r.uri.toString()).toList(),
        [
          'https://nhentai.net/g/123456/',
          'https://nhentai.net/api/v2/galleries/123456/favorite',
        ],
      );
      final apiRequest = built.adapter.requests[1];
      expect(apiRequest.method, 'GET');
      expect(_header(apiRequest, 'authorization'), 'User secret-access-token');

      final log = LogManager.logs
          .singleWhere((log) => log.title == 'NH Favorite');
      expect(log.level, LogLevel.info);
      expect(
        log.content,
        'id=123456 logged=true hasBtn=true hasSpanText=true '
        'text=Favorite (1596) htmlFavorite=false apiFavorited=true '
        'source=api cookieNames=[access_token]',
      );
      // 只打字段与短文本：token 值绝不落日志。
      expect(log.content, isNot(contains('secret-access-token')));
    });

    test('API favorited=false 覆盖 HTML "Unfavorite (1596)"（API 权威）', () async {
      final built = buildNetwork(
        html: _detailHtml(
            favoriteButton:
                '<button id="favorite"><span class="text">Unfavorite (1596)</span></button>'),
        favorite: (_) => _jsonResponse(_favoriteJson(false)),
      );

      final res = await built.network.getComicInfo('123456');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.favorite, isFalse);
      final log = LogManager.logs
          .singleWhere((log) => log.title == 'NH Favorite');
      expect(
        log.content,
        contains('text=Unfavorite (1596) htmlFavorite=true '
            'apiFavorited=false source=api'),
      );
    });

    test('兼容 favorited 为 1 / 0', () async {
      for (final (raw, expected) in [(1, true), (0, false)]) {
        LogManager.clear();
        final built = buildNetwork(
          html: _detailHtml(
              favoriteButton:
                  '<button id="favorite"><span class="text">Unfavorite (1596)</span></button>'),
          favorite: (_) => _jsonResponse(_favoriteJson(raw)),
        );

        final res = await built.network.getComicInfo('123456');

        expect(res.error, isFalse, reason: res.errorMessage ?? '');
        expect(res.data.favorite, expected, reason: 'favorited=$raw');
      }
    });

    test('HTML 选择器失效（无 button#favorite）但 API 可用 → 仍判已收藏', () async {
      final built = buildNetwork(
        html: _detailHtml(),
        favorite: (_) => _jsonResponse(_favoriteJson(true)),
      );

      final res = await built.network.getComicInfo('123456');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.favorite, isTrue);
      final log = LogManager.logs
          .singleWhere((log) => log.title == 'NH Favorite');
      expect(
        log.content,
        'id=123456 logged=true hasBtn=false hasSpanText=false text= '
        'htmlFavorite=false apiFavorited=true source=api '
        'cookieNames=[access_token]',
      );
      expect(log.content, isNot(contains('btnHtml=')));
    });

    test('/random 先解析真实 gallery id，再查该 id 的收藏态', () async {
      final built = buildNetwork(
        html: _detailHtml(galleryId: true),
        favorite: (_) => _jsonResponse(_favoriteJson(true)),
      );

      final res = await built.network.getComicInfo('');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.id, '777888');
      expect(res.data.favorite, isTrue);
      expect(
        built.adapter.requests.map((r) => r.uri.toString()).toList(),
        [
          'https://nhentai.net/random',
          'https://nhentai.net/api/v2/galleries/777888/favorite',
        ],
      );
    });
  });

  group('API 不可用 → 回退 HTML 前缀判定（不阻断详情页）', () {
    test('401 → 回退 HTML：Unfavorite (1596) → true', () async {
      final built = buildNetwork(
        html: _detailHtml(
            favoriteButton:
                '<button id="favorite"><span class="text">Unfavorite (1596)</span></button>'),
        favorite: (_) => _jsonResponse('{"detail":"Unauthorized"}', 401),
      );

      final res = await built.network.getComicInfo('123456');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.favorite, isTrue);
      final log = LogManager.logs
          .singleWhere((log) => log.title == 'NH Favorite');
      expect(
        log.content,
        contains('htmlFavorite=true apiFavorited=unavailable(http-401) '
            'source=html'),
      );
    });

    test('429 → 回退 HTML：Favorite (1596) → false', () async {
      final built = buildNetwork(
        html: _detailHtml(
            favoriteButton:
                '<button id="favorite"><span class="text">Favorite (1596)</span></button>'),
        favorite: (_) => _jsonResponse('{"detail":"Too many requests"}', 429),
      );

      final res = await built.network.getComicInfo('123456');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.favorite, isFalse);
      final log = LogManager.logs
          .singleWhere((log) => log.title == 'NH Favorite');
      expect(
        log.content,
        contains('text=Favorite (1596) htmlFavorite=false '
            'apiFavorited=unavailable(http-429) source=html'),
      );
    });

    test('API 返回非 JSON / 缺 favorited → 回退 HTML（unavailable(invalid)）',
        () async {
      for (final body in ['not-json', '{"num_favorites":1596}']) {
        LogManager.clear();
        final built = buildNetwork(
          html: _detailHtml(
              favoriteButton:
                  '<button id="favorite"><span class="text">Unfavorite (1596)</span></button>'),
          favorite: (_) => _jsonResponse(body),
        );

        final res = await built.network.getComicInfo('123456');

        expect(res.error, isFalse, reason: res.errorMessage ?? '');
        expect(res.data.favorite, isTrue, reason: 'body=$body');
        final log = LogManager.logs
            .singleWhere((log) => log.title == 'NH Favorite');
        expect(
          log.content,
          contains('apiFavorited=unavailable(invalid) source=html'),
          reason: 'body=$body',
        );
      }
    });

    test('未登录（无 token）→ 不发 API 请求，回退 HTML 且未登录恒 false', () async {
      final built = buildNetwork(
        html: _detailHtml(
            favoriteButton:
                '<button id="favorite"><span class="text">Unfavorite (1596)</span></button>'),
        favorite: (_) => _jsonResponse(_favoriteJson(true)),
        loggedIn: false,
      );

      final res = await built.network.getComicInfo('123456');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.favorite, isFalse);
      expect(
        built.adapter.requests.map((r) => r.uri.path).toList(),
        ['/g/123456/'],
        reason: '无 token 时不应发 Check Favorite 请求',
      );
      final log = LogManager.logs
          .singleWhere((log) => log.title == 'NH Favorite');
      expect(log.content, contains('logged=false'));
      expect(
        log.content,
        contains('htmlFavorite=false apiFavorited=unavailable(no-token) '
            'source=html cookieNames=[]'),
      );
    });
  });
}
