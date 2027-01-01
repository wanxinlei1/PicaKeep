import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/share_plaza/plaza_api.dart';
import 'package:picakeep/pages/share_plaza/plaza_preferences.dart';
import 'package:picakeep/pages/share_plaza/plaza_store.dart';

/// 仅本地 Miniflare，GitHub 由 fixture 的固定用户代替。需要先在 share_worker 安装开发依赖。
class _LoopbackHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));

  test('128 客户端与独立 Worker · 登录、三份发布、缓存、冲突、注销', () async {
    final temp = await Directory.systemTemp.createTemp('pk-worker-');
    await App.init(dataPathOverride: temp.path, cachePathOverride: temp.path);
    final server = await Process.start('node', ['test/fixture.mjs'],
        workingDirectory: 'share_worker');
    final errors = server.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      PlazaStore.instance.dispose();
      await temp.delete(recursive: true);
      server.stdin.writeln('stop');
      await server.stdin.close();
      final code = await server.exitCode.timeout(const Duration(seconds: 10),
          onTimeout: () {
        server.kill();
        return -1;
      });
      expect(code, 0, reason: await errors);
    });
    final line = await server.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 15));
    final endpoint = jsonDecode(line)['endpoint'] as String;
    expect(Uri.parse(endpoint).host, '127.0.0.1');
    SharedPreferences.setMockInitialValues({});
    final prefs = PlazaPreferences.instance;
    await prefs.load();
    await prefs.setEndpoint(endpoint);
    await HttpOverrides.runWithHttpOverrides(() async {
      final api = PlazaApi.instance;
      final flow = await api.request('/auth/github/device/start',
          method: 'POST', auth: false);
      await Future<void>.delayed(Duration(seconds: flow['interval']));
      final session = await api.request('/auth/github/device/poll',
          method: 'POST', auth: false, body: {'flowToken': flow['flowToken']});
      api.login(session, endpoint);
      expect(api.user!['id'], '3');
      final lists = [
        for (var i = 0; i < 3; i++)
          plazaSnapshot({
            ...emptyDraft(),
            'title': '清单 $i',
            'items': [
              {'sourceKey': 'komiic', 'sourceComicId': 'id$i', 'title': '测试作品'},
              {
                'sourceKey': 'jm',
                'sourceComicId': 'hidden$i',
                'title': '不可见作品'
              },
            ]
          }),
      ];
      final key = plazaId();
      Future<PlazaJson> upload() => api.request('/lists/batch',
          method: 'POST', body: {'lists': lists}, idempotency: key);
      final result = await upload();
      expect(result['remaining'], 47);
      expect((await upload())['remaining'], 47);
      final id = result['lists'][0]['id'];
      const query = {'tier': 'all_age'};
      expect((await api.public('/lists', query))['lists'], hasLength(3));
      final visible = await api.public('/lists/$id', query);
      expect(visible['items'], hasLength(1));
      expect(jsonEncode(visible), isNot(contains('不可见作品')));
      expect(await api.public('/lists/$id', query, refresh: true), visible);
      await expectLater(
          api.request('/lists/$id',
              method: 'PUT', body: {...lists.first, 'expectedVersion': 0}),
          throwsA(isA<PlazaError>().having((e) => e.status, 'status', 412)));
      await api.request('/auth/logout', method: 'POST');
      api.clear();
      expect(api.signedIn, isFalse);
      await expectLater(api.request('/me'), throwsA(isA<PlazaError>()));
    }, _LoopbackHttp());
  },
      skip: !Directory('share_worker/node_modules/miniflare').existsSync()
          ? '需在 share_worker 运行 npm ci'
          : false);
}
