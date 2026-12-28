// wnacg 官方域登录 Cookie 写父域（`.wnacg.com`）的回归。
//
// ## 背景（2026-12-14 真机反馈「登录成功但网络收藏显示暂无收藏夹」）
//
// 登录页 / 登录后的「我的空间」在 `https://www.wnacg.com/...`，而源 `wnacg.js`
// 的 `baseUrl` 默认是裸域 `https://wnacg.com`（`domain0: 'wnacg.com'`），
// `favorites.loadFolders` 请求裸域 `/users-addfav-id-210814.html`。旧实现把 Cookie
// 存成 host-only（按 `origin.host` = `www.wnacg.com` 归档），裸域请求读不到凭据 →
// 站点返回登录页 / 空页面（HTTP 200）→ 源解析不到 `<option>` → 空收藏夹。
//
// 本文件锁住：
// 1. wnacg 官方域（裸域 / www / m）一律写父域 `.wnacg.com`，三域互读；
// 2. 非官方域（自定义镜像 / 其它子域）与非 wnacg 源保持 host-only，行为不变；
// 3. 写父域后清掉官方域旧的 host-only 副本，避免同名 Cookie 重复；
// 4. 父域 Cookie 在 PersistCookieJar 下可持久化（重启后仍能读回）。
//
// 两条登录入口共用 `submitFreeCookieLogin`：粘贴 Cookie（不传 `webviewPage`）与
// 网页登录（传 `webviewPage`），两条都要写父域。

import 'dart:io' show Directory;

import 'package:cookie_jar/cookie_jar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/cookie_login_probe.dart'
    show WnacgWebviewPage, wnacgOfficialHosts;
import 'package:picakeep/pages/settings/source_cookie_login_dialog.dart';

const String _jsKey = 'wnacg';
const String _sourceKey = 'custom_js_wnacg';

/// 会员页的最小 HTML：源 `loadFolders` 认 `<option>`，宿主验证认 `select[name=favc_id]`。
const String _memberPage =
    '<select name="favc_id"><option value="">选择</option>'
    '<option value="7">收藏架</option></select>';

ComicSource _source() {
  final source = ComicSource.named(
    key: _sourceKey,
    name: '绅士漫画',
    sourceDataPath: 'wnacg-cookie-domain.test',
    requiresLogin: false,
  );
  // 登录态镜像会写盘；这里只关心 data 里的键。
  source.writeDataFile = (_, __) async {};
  return source;
}

/// 粘贴 Cookie 入口的站点验证替身：返回会员页，不联网。
Future<CookieProbeResponse> _memberProbe(Uri uri, List<Cookie> cookies) async =>
    (status: 200, body: _memberPage);

/// 构造「我的空间」已验证的 wnacg 网页登录快照。
WnacgWebviewPage _verifiedPage(String origin) =>
    WnacgWebviewPage.decode(<String, Object>{
      'origin': origin,
      'path': '/users.html',
      'verified': true,
    })!;

/// 三域上能读到的 Cookie（`name=value` 排序后），用于不依赖顺序的比较。
Future<List<String>> _cookiesFor(CookieJar jar, String host) async {
  final loaded = await jar.loadForRequest(Uri.parse('https://$host/'));
  return loaded.map((c) => '${c.name}=${c.value}').toList()..sort();
}

void main() {
  group('wnacg 官方域 Cookie 作用域', () {
    test('官方域名单只有裸域 / www / m 三项（与登录地址校验共用）', () {
      expect(wnacgOfficialHosts, {'wnacg.com', 'www.wnacg.com', 'm.wnacg.com'});
    });

    for (final loginHost in ['wnacg.com', 'www.wnacg.com', 'm.wnacg.com']) {
      test('粘贴入口从 $loginHost 登录 → 写 .wnacg.com，三域都能读到', () async {
        final jar = CookieJar();
        final result = await submitFreeCookieLogin(
          _source(),
          _jsKey,
          host: loginHost,
          cookieText: 'PHPSESSID=member; cf_clearance=test',
          jarOverride: jar,
          probe: _memberProbe,
        );
        expect(result.ok, isTrue, reason: result.message);
        expect(result.verified, isTrue);
        expect(result.count, 2);

        for (final host in wnacgOfficialHosts) {
          final loaded = await jar.loadForRequest(Uri.parse('https://$host/'));
          expect(loaded.map((c) => '${c.name}=${c.value}').toList()..sort(),
              ['PHPSESSID=member', 'cf_clearance=test']..sort(),
              reason: '登录在 $loginHost，读 $host');
          // 写的是父域 Cookie，不是 host-only。
          expect(loaded.every((c) => c.domain == '.wnacg.com'), isTrue,
              reason: '登录在 $loginHost，读 $host');
        }

        // 非官方域不会收到这份凭据（不是无差别扩大作用域）。
        expect(await jar.loadForRequest(Uri.parse('https://example.com/')),
            isEmpty);
        expect(await jar.loadForRequest(Uri.parse('https://evilwnacg.com/')),
            isEmpty);
      });
    }

    test('网页登录入口（webviewPage 已确认身份）同样写父域', () async {
      final jar = CookieJar();
      final page = _verifiedPage('https://www.wnacg.com');
      final result = await submitFreeCookieLogin(
        _source(),
        _jsKey,
        host: page.origin.host,
        cookieText: 'PHPSESSID=member',
        jarOverride: jar,
        webviewPage: page,
        // 页面已确认身份时宿主不应再探测（与既有流程一致）。
        probe: (_, __) async => fail('网页已确认身份，不应再探测'),
      );
      expect(result.ok, isTrue, reason: result.message);
      expect(result.verified, isTrue);
      for (final host in wnacgOfficialHosts) {
        expect(await _cookiesFor(jar, host), ['PHPSESSID=member'],
            reason: host);
      }
    });

    test('域名输入带协议 / 路径时仍按实际 host 写父域', () async {
      final jar = CookieJar();
      final result = await submitFreeCookieLogin(
        _source(),
        _jsKey,
        host: 'https://www.wnacg.com/users-login.html',
        cookieText: 'PHPSESSID=member',
        jarOverride: jar,
        probe: _memberProbe,
      );
      expect(result.ok, isTrue, reason: result.message);
      for (final host in wnacgOfficialHosts) {
        expect(await _cookiesFor(jar, host), ['PHPSESSID=member'],
            reason: host);
      }
    });

    test('wnacg 自定义镜像域：保持 host-only，不扩大到 wnacg 官方域', () async {
      final jar = CookieJar();
      const mirror = 'mirror.example.org';
      final result = await submitFreeCookieLogin(
        _source(),
        _jsKey,
        host: mirror,
        cookieText: 'PHPSESSID=member',
        jarOverride: jar,
        probe: _memberProbe,
      );
      expect(result.ok, isTrue, reason: result.message);
      final loaded = await jar.loadForRequest(Uri.parse('https://$mirror/'));
      expect(loaded.single.value, 'member');
      expect(loaded.single.domain, isNull, reason: '非官方域仍为 host-only');
      expect(await jar.loadForRequest(Uri.parse('https://wnacg.com/')), isEmpty);
      expect(await jar.loadForRequest(Uri.parse('https://www.wnacg.com/')),
          isEmpty);
      expect(await jar.loadForRequest(Uri.parse('https://m.wnacg.com/')),
          isEmpty);
    });

    test('其它 wnacg 子域（非官方名单）：保持 host-only', () async {
      final jar = CookieJar();
      const other = 'other.wnacg.com';
      final result = await submitFreeCookieLogin(
        _source(),
        _jsKey,
        host: other,
        cookieText: 'PHPSESSID=member',
        jarOverride: jar,
        probe: _memberProbe,
      );
      expect(result.ok, isTrue, reason: result.message);
      final loaded = await jar.loadForRequest(Uri.parse('https://$other/'));
      expect(loaded.single.domain, isNull);
      expect(await jar.loadForRequest(Uri.parse('https://wnacg.com/')), isEmpty);
      expect(await jar.loadForRequest(Uri.parse('https://www.wnacg.com/')),
          isEmpty);
    });

    test('非 wnacg 源即使填 wnacg.com：仍 host-only（行为不变）', () async {
      final jar = CookieJar();
      final result = await submitFreeCookieLogin(
        _source(),
        'freepaste',
        host: 'wnacg.com',
        cookieText: 'a=1',
        jarOverride: jar,
        probe: (_, __) async => (status: 200, body: ''),
      );
      expect(result.ok, isTrue, reason: result.message);
      final loaded = await jar.loadForRequest(Uri.parse('https://wnacg.com/'));
      expect(loaded.single.value, '1');
      expect(loaded.single.domain, isNull);
      expect(await jar.loadForRequest(Uri.parse('https://www.wnacg.com/')),
          isEmpty);
      expect(await jar.loadForRequest(Uri.parse('https://m.wnacg.com/')),
          isEmpty);
    });

    test('验证失败时不写父域、不标登录（先验证再落盘不变）', () async {
      final jar = CookieJar();
      final result = await submitFreeCookieLogin(
        _source(),
        _jsKey,
        host: 'www.wnacg.com',
        cookieText: 'PHPSESSID=member',
        jarOverride: jar,
        probe: (_, __) async => (status: 403, body: ''),
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('HTTP 403'));
      for (final host in wnacgOfficialHosts) {
        expect(await jar.loadForRequest(Uri.parse('https://$host/')), isEmpty,
            reason: host);
      }
    });
  });

  group('旧 host-only 副本清理', () {
    test('写父域后清掉官方域旧 host-only 副本，不留下同名重复 Cookie', () async {
      final jar = CookieJar();
      // 模拟修复前登录过的设备：官方域上留有 host-only 副本。
      await jar.saveFromResponse(Uri.parse('https://www.wnacg.com/'), [
        Cookie('PHPSESSID', 'legacy-www'),
        Cookie('cf_clearance', 'legacy-cf'),
      ]);
      await jar.saveFromResponse(Uri.parse('https://m.wnacg.com/'), [
        Cookie('PHPSESSID', 'legacy-m'),
      ]);
      await jar.saveFromResponse(Uri.parse('https://wnacg.com/'), [
        Cookie('PHPSESSID', 'legacy-bare'),
      ]);
      // 无关域上的旧 Cookie 不应被清理波及。
      await jar.saveFromResponse(Uri.parse('https://example.com/'), [
        Cookie('unrelated', 'keep'),
      ]);

      final result = await submitFreeCookieLogin(
        _source(),
        _jsKey,
        host: 'www.wnacg.com',
        cookieText: 'PHPSESSID=member; cf_clearance=test',
        jarOverride: jar,
        probe: _memberProbe,
      );
      expect(result.ok, isTrue, reason: result.message);

      for (final host in wnacgOfficialHosts) {
        final loaded = await jar.loadForRequest(Uri.parse('https://$host/'));
        expect(loaded.map((c) => '${c.name}=${c.value}').toList()..sort(),
            ['PHPSESSID=member', 'cf_clearance=test']..sort(),
            reason: host);
        expect(loaded.every((c) => c.domain == '.wnacg.com'), isTrue,
            reason: host);
      }
      // 清理只动 wnacg 官方域的 host-only，不影响其它域。
      expect(
          (await jar.loadForRequest(Uri.parse('https://example.com/')))
              .single
              .value,
          'keep');
    });

    test('旧 host-only 同名值不同：登录成功后读回的是新值，不报「读不回来」', () async {
      final jar = CookieJar();
      await jar.saveFromResponse(
          Uri.parse('https://www.wnacg.com/'), [Cookie('PHPSESSID', 'stale')]);

      final result = await submitFreeCookieLogin(
        _source(),
        _jsKey,
        host: 'www.wnacg.com',
        cookieText: 'PHPSESSID=fresh',
        jarOverride: jar,
        probe: _memberProbe,
      );
      expect(result.ok, isTrue, reason: result.message);
      for (final host in wnacgOfficialHosts) {
        expect(await _cookiesFor(jar, host), ['PHPSESSID=fresh'], reason: host);
      }
    });
  });

  group('父域 Cookie 持久化', () {
    test('PersistCookieJar 重载后三域仍能读回，旧 host-only 清理也落盘', () async {
      final dir = await Directory.systemTemp.createTemp('wnacg_cookie_domain_');
      try {
        final jar = PersistCookieJar(
          ignoreExpires: false,
          storage: FileStorage(dir.path),
        );
        // 旧 host-only 副本已落盘；修复后登录成功应把它清掉。
        await jar.saveFromResponse(Uri.parse('https://www.wnacg.com/'),
            [Cookie('PHPSESSID', 'legacy')]);

        final result = await submitFreeCookieLogin(
          _source(),
          _jsKey,
          host: 'www.wnacg.com',
          cookieText: 'PHPSESSID=member; cf_clearance=test',
          jarOverride: jar,
          probe: _memberProbe,
        );
        expect(result.ok, isTrue, reason: result.message);

        // 新实例模拟应用重启后从磁盘重读。
        final reloaded = PersistCookieJar(
          ignoreExpires: false,
          storage: FileStorage(dir.path),
        );
        for (final host in wnacgOfficialHosts) {
          expect(await _cookiesFor(reloaded, host),
              ['PHPSESSID=member', 'cf_clearance=test']..sort(),
              reason: host);
        }
        expect(
            await reloaded.loadForRequest(Uri.parse('https://example.com/')),
            isEmpty);
      } finally {
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    });
  });
}
