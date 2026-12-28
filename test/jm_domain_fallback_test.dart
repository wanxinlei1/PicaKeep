import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/network/jm_network/jm_headers.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

/// 30 计划 P0-3：选域失败回退官方清单 + 首次使用启动拉取。
///
/// 全部用 `dioFactoryOverride` / `domainListOverride` 注入，不真连网。锁四条语义：
/// 1) 现有清单探测全失败 → 拉官方清单并落 settings（且只探测一次新清单）；
/// 2) 用户手填清单不被自动路径静默覆盖（06 M3）；
/// 3) 「首次使用」判定不依赖「自动选择API域名」开关，且不重复探测（§8-5 / 06 M3）；
/// 4) 本应用自动写过的清单下一次失效仍可自愈（来源记录）。

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.reply);

  final (int, Object) Function(RequestOptions) reply;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream,
      Future<void>? cancel) async {
    requests.add(options);
    final (status, body) = reply(options);
    return ResponseBody.fromString(
      body is String ? body : jsonEncode(body),
      status,
      headers: {
        'content-type': [
          body is String ? 'text/plain' : 'application/json',
        ],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  final savedPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
          '${Directory.current.path}${Platform.pathSeparator}windows'
          '${Platform.pathSeparator}sqlite3.dll',
        ),
      );
    }
    workspace = await Directory.systemTemp.createTemp('picakeep_jm_fallback_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = savedPaths;
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {
      // 清理失败不影响断言。
    }
  });

  setUp(() {
    // 每个用例都从"磁盘无设置文件、prefs 为空"起步：真实协调器以 disk 为权威，
    // 用例之间不清理会让上一个用例写下的值污染下一次提交的 base。
    final settingsFile = File('${App.dataPath}/settings');
    if (settingsFile.existsSync()) settingsFile.deleteSync();
    final provenance = File(
        '${App.dataPath}${Platform.pathSeparator}comic_source'
        '${Platform.pathSeparator}jm_api_domains_auto.json');
    if (provenance.existsSync()) provenance.deleteSync();
    SharedPreferences.setMockInitialValues({});
    appdata.settings = Appdata().settings;
    appdata.settings[17] = '0';
    JmNetwork().dioFactoryOverride = null;
    JmNetwork().domainListOverride = null;
    JmNetwork().retryDelayOverride = (_) => Duration.zero;
  });

  tearDown(() {
    JmNetwork().dioFactoryOverride = null;
    JmNetwork().domainListOverride = null;
    JmNetwork().retryDelayOverride = null;
  });

  test('探测全失败 → 回退拉官方清单并写入 settings[85]/[17]', () async {
    appdata.settings[15] = '1';
    appdata.settings[85] = kLegacyJmApiDomains;
    final fetched = ['new1.example.test', 'new2.example.test'];
    var fetchCount = 0;
    final network = JmNetwork();
    network.domainListOverride = () async {
      fetchCount++;
      return fetched;
    };
    final legacyHosts = kLegacyJmApiDomains.split(',').toSet();
    final adapter = _Adapter((request) {
      final host = request.uri.host;
      if (legacyHosts.contains(host)) {
        return (503, {'msg': 'old domain gone'});
      }
      if (host == 'new1.example.test') {
        return (401, {'errorMsg': '用戶名和密碼字段不能留空！'});
      }
      return (503, {'msg': 'new2 down'});
    });
    network.dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    await network.selectDomain();

    expect(fetchCount, 1, reason: '只拉一次清单');
    expect(appdata.settings[85], fetched.join(','),
        reason: '旧内置清单全部失效时必须换成官方新清单');
    expect(appdata.settings[17], '0', reason: '新清单里第 1 个可用域名被选中');
    // 旧清单 4 个域名各探测一次（探测不参与 5xx 换域重试，不能放大成 4×5 次）。
    final legacyRequests =
        adapter.requests.where((r) => legacyHosts.contains(r.uri.host));
    expect(legacyRequests.length, 4);
    // 新清单只探测一轮（prepareApiDomainUpdate 内部 1 次），不重复探测。
    final newRequests = adapter.requests
        .where((r) => r.uri.host.startsWith('new'))
        .map((r) => r.uri.host)
        .toList();
    expect(newRequests.length, 2);
    // 来源记录：自动写过的值要能读懂"是怎么来的"。
    final provenance = File(
        '${App.dataPath}${Platform.pathSeparator}comic_source'
        '${Platform.pathSeparator}jm_api_domains_auto.json');
    expect(provenance.existsSync(), isTrue);
    final record =
        jsonDecode(provenance.readAsStringSync()) as Map<String, dynamic>;
    expect(record['autoWrittenDomains'], fetched.join(','));
    expect(record['previousDomains'], kLegacyJmApiDomains);
  });

  test('用户手填清单不被自动路径静默覆盖（06 M3）', () async {
    const custom = 'custom1.example.test,custom2.example.test';
    appdata.settings[15] = '1';
    appdata.settings[85] = custom;
    final network = JmNetwork();
    var fetchCount = 0;
    network.domainListOverride = () async {
      fetchCount++;
      return ['auto1.example.test'];
    };
    final adapter = _Adapter((request) {
      if (request.uri.host == 'auto1.example.test') {
        return (401, {'errorMsg': '用戶名和密碼字段不能留空！'});
      }
      return (503, {'msg': 'custom dead'});
    });
    network.dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    await network.selectDomain();

    expect(fetchCount, 1, reason: '回退路径仍然会尝试拉官方清单（但不写回）');
    expect(appdata.settings[85], custom, reason: '用户手填值不得被静默覆盖');
    expect(appdata.settings[17], '0');
  });

  test('首次使用判定不依赖「自动选择API域名」，且不重复探测（§8-5 / 06 M3）',
      () async {
    appdata.settings[15] = '0'; // 用户关过自动选域
    appdata.settings[85] = kLegacyJmApiDomains;
    final network = JmNetwork();
    var fetchCount = 0;
    network.domainListOverride = () async {
      fetchCount++;
      return ['warm1.example.test', 'warm2.example.test'];
    };
    final adapter = _Adapter((request) {
      fail('自动选域关闭时首次使用只拉清单，不应发探测/登录请求：${request.uri}');
    });
    network.dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    await network.warmUpForTesting();

    expect(fetchCount, 1);
    expect(appdata.settings[85], 'warm1.example.test,warm2.example.test',
        reason: '关过自动选域的新装/清数据用户也必须拿到可用清单');
    expect(appdata.settings[17], '0');
    expect(adapter.requests, isEmpty,
        reason: '06 M3：不要为了选路再并发探测 4 次登录请求');
  });

  test('本应用自动写过的清单再次失效时仍允许自愈（来源记录）', () async {
    // 第一步：首次使用拉取到 warm 清单，写入并记录来源。
    appdata.settings[15] = '0';
    appdata.settings[85] = kLegacyJmApiDomains;
    final network = JmNetwork();
    network.domainListOverride = () async => ['warm1.example.test'];
    network.dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = _Adapter((_) =>
            (200, '')); // 本步不应发请求
    await network.warmUpForTesting();
    expect(appdata.settings[85], 'warm1.example.test');

    // 第二步：这份"自动写过的清单"也失效（用户并未手填过），应允许再次自愈。
    appdata.settings[15] = '1';
    network.domainListOverride = () async => ['fresh1.example.test'];
    final adapter = _Adapter((request) {
      if (request.uri.host == 'fresh1.example.test') {
        return (401, {'errorMsg': '用戶名和密碼字段不能留空！'});
      }
      return (503, {'msg': 'warm dead'});
    });
    network.dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    await network.selectDomain();

    expect(appdata.settings[85], 'fresh1.example.test',
        reason: '来源记录证明该值是本应用自动写的，不应被当成用户手填而卡死');
  });
}