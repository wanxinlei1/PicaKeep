/// NH `logged` 登录态的**jar 校准**测试。
///
/// 背景（用户 2026-12-14：「有时候明明已经登录（内置 nh），但点进去状态不对」）：
/// `logged` 原本只在 [NhentaiNetwork.init] 里读一次 jar。登录页 `_prepare` 为了
/// 确保 jar 就绪会先调 `init()`，随后把 `logged` 还原成进入前的值（那次读取旧
/// jar 不算本次登录）。若用户取消登录，进程内就留下「jar 有 token、logged 仍为
/// false」的错位状态；而 `cookieJar != null` 后 `get()` / `getFavorites()` 都不再
/// 走 `init()`，于是收藏列表误报未登录、详情页收藏态恒为 false。
///
/// 修复：所有依赖 `logged` 的入口先用 jar 校准（`_syncLoggedFromJar`）——jar 是
/// 唯一事实来源。本文件锁定这些行为，全部离线（注入假适配器 / 假 get）。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:sqlite3/open.dart';

/// 不触网的 Dio 适配器：一律返回 200 空正文。
class _OkAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async =>
      ResponseBody.fromString('ok', 200, headers: {
        Headers.contentTypeHeader: [Headers.textPlainContentType],
      });

  @override
  void close({bool force = false}) {}
}

Dio _okDio() => Dio(BaseOptions(validateStatus: (i) => i == 200))
  ..httpClientAdapter = _OkAdapter();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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

  setUp(() async {
    originalInstance = SingleInstanceCookieJar.instance;
    SingleInstanceCookieJar.instance = null;
    directory = await Directory.systemTemp.createTemp('nh_logged_state_');
    jar = SingleInstanceCookieJar('${directory.path}/cookies.db');
  });

  tearDown(() async {
    jar.dispose();
    SingleInstanceCookieJar.instance = originalInstance;
    await directory.delete(recursive: true);
  });

  final uri = Uri.parse('https://nhentai.net/');
  Cookie seed(String name, String value) => Cookie(name, value)
    ..domain = '.nhentai.net'
    ..path = '/';

  group('get() 请求前校准 logged', () {
    test('jar 有 token 但 logged 被置 false（登录页准备后取消的错位）→ 校准回 true',
        () async {
      jar.saveFromResponse(uri, [seed('access_token', 'token')]);
      final network = NhentaiNetwork.forTesting(dio: _okDio())
        ..cookieJar = jar
        ..logged = false;

      final res = await network.get('https://nhentai.net/g/1/');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(network.logged, isTrue);
    });

    test('jar 无 token（即使 logged 被置 true）→ 校准为 false', () async {
      jar.saveFromResponse(uri, [seed('cf_clearance', 'clearance')]);
      final network = NhentaiNetwork.forTesting(dio: _okDio())
        ..cookieJar = jar
        ..logged = true;

      final res = await network.get('https://nhentai.net/g/1/');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(network.logged, isFalse);
    });

    test('空值 token 不算已登录（与登录校验口径一致）', () async {
      jar.saveFromResponse(uri, [
        seed('access_token', ''),
        seed('refresh_token', ''),
      ]);
      final network = NhentaiNetwork.forTesting(dio: _okDio())
        ..cookieJar = jar
        ..logged = true;

      await network.get('https://nhentai.net/g/1/');

      expect(network.logged, isFalse);
    });

    test('任一 JWT（refresh_token）非空即视为已登录', () async {
      jar.saveFromResponse(uri, [seed('refresh_token', 'refresh')]);
      final network = NhentaiNetwork.forTesting(dio: _okDio())
        ..cookieJar = jar
        ..logged = false;

      await network.get('https://nhentai.net/g/1/');

      expect(network.logged, isTrue);
    });
  });

  group('getFavorites() 请求前校准 logged', () {
    test('jar 有 token 但 logged 错位 false → 不再误报 loginRequired，正常请求收藏',
        () async {
      jar.saveFromResponse(uri, [seed('access_token', 'token')]);
      final requests = <String>[];
      final network = NhentaiNetwork.forTesting(get: (url) async {
        requests.add(url);
        if (url.contains('/api/v2/cdn')) {
          return const Res('{"thumb_servers":["https://t.nhentai.net"]}');
        }
        if (url.contains('/api/v2/favorites')) {
          return const Res('{"result":[],"num_pages":1,"total":0}');
        }
        return const Res('{}');
      })
        ..cookieJar = jar
        ..logged = false;

      final res = await network.getFavorites(1);

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data, isEmpty);
      expect(network.logged, isTrue);
      expect(
        requests.any((url) => url.contains('/api/v2/favorites?page=1')),
        isTrue,
        reason: '应真的发出收藏列表请求，而不是在 logged 检查处返回未登录',
      );
    });

    test('jar 无 token（即使 logged 错位 true）→ 返回 loginRequired 且不发请求',
        () async {
      jar.saveFromResponse(uri, [seed('cf_clearance', 'clearance')]);
      final requests = <String>[];
      final network = NhentaiNetwork.forTesting(get: (url) async {
        requests.add(url);
        return const Res('{}');
      })
        ..cookieJar = jar
        ..logged = true;

      final res = await network.getFavorites(1);

      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.loginRequired);
      expect(network.logged, isFalse);
      expect(requests, isEmpty);
    });
  });

  group('init() 用 jar 校准 logged', () {
    test('绑定的共享 jar 有 token → init 后 logged=true', () async {
      SingleInstanceCookieJar.instance = jar;
      jar.saveFromResponse(uri, [seed('access_token', 'token')]);
      final network = NhentaiNetwork()
        ..cookieJar = null
        ..logged = false;

      await network.init();

      expect(network.cookieJar, same(jar));
      expect(network.logged, isTrue);
    });

    test('共享 jar 被清空后再次 init → logged 回到 false（不残留旧值）', () async {
      SingleInstanceCookieJar.instance = jar;
      jar.saveFromResponse(uri, [seed('access_token', 'token')]);
      final network = NhentaiNetwork()
        ..cookieJar = null
        ..logged = false;
      await network.init();
      expect(network.logged, isTrue);

      jar.delete(uri, 'access_token');
      network
        ..cookieJar = null
        ..logged = true;

      await network.init();

      expect(network.logged, isFalse);
    });
  });
}
