/// 网络可用性探针（124 §124.14 / §124.15）的纯逻辑 + 真实 HTTP 单测。
///
/// - 判定逻辑全部走注入的 [NetworkHostReachability]，不碰真实网络；
/// - 真实 [probeNetworkHost] 只对本地回环 `HttpServer` 验证「拿到任意 HTTP
///   响应（含 403）算通 / 挂起超时 / 连接失败算不通」，不出外网。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/foundation/network_reachability.dart';

/// 把 [probeNetworkHost] 的底层 `HttpClient` 强制直连，避免测试机环境代理
/// 把发往 127.0.0.1 的请求带走。
///
/// ⚠️ 必须经 `super.createHttpClient` 取真实客户端：在 `createHttpClient` 回调里
/// 再调 `HttpClient()` 会再次走 override → 无限递归（Stack Overflow）。
class _DirectHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (_) => 'DIRECT';
    return client;
  }
}

Future<T> _direct<T>(Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(body, _DirectHttpOverrides());

void main() {
  group('probeHostFromSiteUrl（站点地址归一化）', () {
    test('裸 host / 完整 URL / 大小写 / 显式端口', () {
      expect(probeHostFromSiteUrl('www.pixiv.net'), 'www.pixiv.net');
      expect(probeHostFromSiteUrl('https://www.pixiv.net/'), 'www.pixiv.net');
      expect(probeHostFromSiteUrl('HTTPS://WWW.Pixiv.Net/artworks/1'),
          'www.pixiv.net');
      expect(probeHostFromSiteUrl('127.0.0.1:8080'), '127.0.0.1:8080');
      expect(probeHostFromSiteUrl('http://127.0.0.1:8080/'), '127.0.0.1:8080');
    });

    test('空 / 非法 → null', () {
      expect(probeHostFromSiteUrl(null), isNull);
      expect(probeHostFromSiteUrl(''), isNull);
      expect(probeHostFromSiteUrl('   '), isNull);
      expect(probeHostFromSiteUrl('/relative/path'), isNull);
    });
  });

  group('defaultNetworkProbeHosts（探针目标 = 无需登录的公开站点）', () {
    test('Pixiv 首页首选，nhentai / e-hentai 备用；不含需要登录的源', () {
      expect(defaultNetworkProbeHosts.first, 'www.pixiv.net');
      expect(
        defaultNetworkProbeHosts,
        containsAll(<String>['nhentai.net', 'e-hentai.org']),
      );
      for (final host in defaultNetworkProbeHosts) {
        expect(
          host,
          isNot(anyOf('picaapi.picacomic.com', '18comic.vip', 'komiic.com')),
          reason: '不用需要登录 / 账号态的源当可用性探针',
        );
      }
    });
  });

  group('checkNetworkReachability（任意一个拿到响应即算通）', () {
    test('任意一个 host 为 true → 网络可用', () async {
      final probed = <String>[];
      final ok = await checkNetworkReachability(
        hosts: const <String>['www.pixiv.net', 'nhentai.net'],
        probeHost: (host) async {
          probed.add(host);
          return host == 'nhentai.net';
        },
      );
      expect(ok, isTrue);
      expect(probed, unorderedEquals(<String>['www.pixiv.net', 'nhentai.net']));
    });

    test('全部 false → 不通', () async {
      final ok = await checkNetworkReachability(
        hosts: defaultNetworkProbeHosts,
        probeHost: (_) async => false,
      );
      expect(ok, isFalse);
    });

    test('host 探测抛异常按不通处理；另一个成功仍算通', () async {
      final ok = await checkNetworkReachability(
        hosts: const <String>['www.pixiv.net', 'e-hentai.org'],
        probeHost: (host) async {
          if (host == 'www.pixiv.net') throw TimeoutException('超时');
          return true;
        },
      );
      expect(ok, isTrue);
    });

    test('全部抛异常 → 不通，且异常不外冒', () async {
      final ok = await checkNetworkReachability(
        hosts: const <String>['www.pixiv.net', 'nhentai.net'],
        probeHost: (_) async => throw StateError('连接失败'),
      );
      expect(ok, isFalse);
    });

    test('候选去重、空候选 → false（由调用方决定是否放行）', () async {
      final probed = <String>[];
      await checkNetworkReachability(
        hosts: const <String>['www.pixiv.net', 'www.pixiv.net', 'nhentai.net'],
        probeHost: (host) async {
          probed.add(host);
          return false;
        },
      );
      expect(probed, unorderedEquals(<String>['www.pixiv.net', 'nhentai.net']));

      expect(
        await checkNetworkReachability(
          hosts: const <String>[],
          probeHost: (_) async => fail('空候选不应发起探测'),
        ),
        isFalse,
      );
    });
  });

  group('runNetworkReachabilityGate（不通 → 暂停 → 继续重探 / 取消）', () {
    test('第一次 false → 暂停一次 → 点继续 → 再探 true → 通过', () async {
      var probeCalls = 0;
      var pauseCalls = 0;
      final passed = await runNetworkReachabilityGate(
        probe: () async {
          probeCalls++;
          return probeCalls >= 2;
        },
        onUnavailable: () async {
          pauseCalls++;
          return true;
        },
      );
      expect(passed, isTrue);
      expect(pauseCalls, 1);
      expect(probeCalls, 2);
    });

    test('第一次就通 → 不弹暂停框', () async {
      var pauseCalls = 0;
      final passed = await runNetworkReachabilityGate(
        probe: () async => true,
        onUnavailable: () async {
          pauseCalls++;
          return true;
        },
      );
      expect(passed, isTrue);
      expect(pauseCalls, 0);
    });

    test('点取消 → 闸门返回 false，不再重探', () async {
      var probeCalls = 0;
      final passed = await runNetworkReachabilityGate(
        probe: () async {
          probeCalls++;
          return false;
        },
        onUnavailable: () async => false,
      );
      expect(passed, isFalse);
      expect(probeCalls, 1);
    });

    test('探针抛异常按不通处理：暂停 → 继续 → 通过', () async {
      var probeCalls = 0;
      final passed = await runNetworkReachabilityGate(
        probe: () async {
          probeCalls++;
          if (probeCalls == 1) throw StateError('探针炸了');
          return true;
        },
        onUnavailable: () async => true,
      );
      expect(passed, isTrue);
      expect(probeCalls, 2);
    });

    test('暂停回调抛异常按取消处理', () async {
      final passed = await runNetworkReachabilityGate(
        probe: () async => false,
        onUnavailable: () async => throw StateError('弹窗失败'),
      );
      expect(passed, isFalse);
    });
  });

  group('probeNetworkHost（真实 HTTP 判定，只打本地回环）', () {
    test('收到 403（Cloudflare 挑战也算）→ true，不拿响应体内容当判据', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final host = '127.0.0.1:${server.port}';
      final ok = await _direct(
        () => probeNetworkHost(host, secure: false, timeout: const Duration(seconds: 3)),
      );
      expect(ok, isTrue);
    });

    test('收到 302（不跟随重定向）→ true', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(HttpHeaders.locationHeader, 'https://example.invalid/');
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final host = '127.0.0.1:${server.port}';
      final ok = await _direct(
        () => probeNetworkHost(host, secure: false, timeout: const Duration(seconds: 3)),
      );
      expect(ok, isTrue);
    });

    test('连接被拒绝 → false', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      await server.close(force: true);
      final ok = await probeNetworkHost(
        '127.0.0.1:$port',
        secure: false,
        timeout: const Duration(milliseconds: 800),
      );
      expect(ok, isFalse);
    });

    test('服务器收到请求后一直不响应 → 超时 → false', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final pending = <HttpRequest>[];
      server.listen(pending.add);
      addTearDown(() async {
        await server.close(force: true);
      });
      final host = '127.0.0.1:${server.port}';
      final ok = await _direct(
        () => probeNetworkHost(
          host,
          secure: false,
          timeout: const Duration(milliseconds: 300),
        ),
      );
      expect(ok, isFalse);
      // 请求确实发到了服务器，且因为超时被放弃（不挂死）。
      expect(pending.length, 1);
    });

    test('空 host → false（不发起请求）', () async {
      expect(await probeNetworkHost('', secure: false), isFalse);
    });
  });
}
