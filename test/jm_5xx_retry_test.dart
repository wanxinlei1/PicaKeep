import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/network/jm_network/jm_headers.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/ecb.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

/// 30 计划 P0-2（2026-11-29 lead 决策后收窄）：JM 读请求 5xx 换域重试。
///
/// 全部用 `dioFactoryOverride` 注入替身回放，不真连网。锁四条语义：
/// 1) `_get` 读请求 5xx 会换到下一个候选域名重试，第三次成功即返回；
/// 2) 持续 5xx 时次数有上限（首次 + 4 次重试 = 5 个请求），文案含重试次数/最后域名；
/// 3) `_post` 写请求**不**做 5xx 自动重试（非幂等 + 业务失败语义，见实现注释）；
/// 4) 登录路径同样不进入重试链（30 计划 §8-10）。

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

/// 按请求自带的 tokenparam 时间加密响应体（模拟服务端用客户端 token 时间加解密）。
Map<String, Object> _encryptedResponse(RequestOptions request, Object plain) {
  final time = request.headers['tokenparam'].toString().split(',').first;
  final key =
      utf8.encode(md5.convert(utf8.encode('$time$kJmSecret')).toString());
  final jsonBytes = utf8.encode(jsonEncode(plain));
  final input = Uint8List((jsonBytes.length + 15) ~/ 16 * 16)
    ..setAll(0, jsonBytes);
  final output = Uint8List(input.length);
  final cipher = ECBBlockCipher(AESEngine())
    ..init(true, KeyParameter(Uint8List.fromList(key)));
  for (var i = 0; i < input.length; i += 16) {
    cipher.processBlock(input, i, output, i);
  }
  return {'data': base64Encode(output)};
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
    workspace = await Directory.systemTemp.createTemp('picakeep_jm_5xx_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = savedPaths;
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {
      // 单例 cookie jar 仍持句柄时清理失败不影响断言。
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    appdata.settings = Appdata().settings;
    appdata.settings[85] = 'a.example.test,b.example.test,c.example.test';
    appdata.settings[17] = '0';
    JmNetwork().dioFactoryOverride = null;
    JmNetwork().domainListOverride = null;
    // 退避是产品行为，但单测不应真实等待：注入零延迟，重试次数/换域断言仍有效。
    JmNetwork().retryDelayOverride = (_) => Duration.zero;
  });

  tearDown(() {
    JmNetwork().dioFactoryOverride = null;
    JmNetwork().domainListOverride = null;
    JmNetwork().retryDelayOverride = null;
  });

  test('前两次 503 后第三次 200：换域重试并在第 3 次成功', () async {
    final adapter = _Adapter((request) {
      final host = request.uri.host;
      if (host == 'a.example.test' || host == 'b.example.test') {
        return (503, {'msg': 'Service Temporarily Unavailable'});
      }
      return (200, _encryptedResponse(
          request, {'img_host': 'https://images.example.test'}));
    });
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    final result = await JmNetwork().updateImgUrl(1);

    expect(result.error, isFalse);
    expect(result.data, 'https://images.example.test');
    expect(adapter.requests.length, 3);
    expect(
      adapter.requests.map((r) => r.uri.host).toList(),
      ['a.example.test', 'b.example.test', 'c.example.test'],
      reason: '每次重试必须换到下一个候选域名',
    );
    expect(adapter.requests.every((r) => r.uri.path == '/setting'), isTrue);
    expect(
      appdata.settings[17],
      '0',
      reason: '重试是单请求内的故障切换，不得静默改用户的 API 分流选择',
    );
  });

  test('持续 5xx：有限次数后失败，文案含重试次数与最后域名', () async {
    final adapter = _Adapter((_) => (503, {'msg': 'unavailable'}));
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    final result = await JmNetwork().updateImgUrl(1);

    expect(result.error, isTrue);
    // 首次 + 4 次重试 = 5 个请求；有上限，不允许无限重试。
    expect(adapter.requests.length, 5, reason: '次数上限必须生效');
    expect(
      adapter.requests.map((r) => r.uri.host).toList(),
      [
        'a.example.test',
        'b.example.test',
        'c.example.test',
        'a.example.test',
        'b.example.test',
      ],
      reason: '每次重试都轮转到下一个候选域名',
    );
    expect(result.errorMessage, contains('已重试 4 次'));
    expect(result.errorMessage, contains('b.example.test'),
        reason: '文案必须带上最后一次尝试的域名');
    expect(result.errorMessage, contains('503'));
    expect(result.errorCode, ResErrorCode.network);
    expect(result.statusCode, 503);
  });

  test('POST 写请求 5xx 不自动重试（非幂等 + 业务失败语义）', () async {
    final adapter = _Adapter((_) => (503, {'msg': 'unavailable'}));
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    final result = await JmNetwork().likeComic('42');

    expect(result.error, isTrue);
    expect(
      adapter.requests.length,
      1,
      reason: '收藏/点赞是 toggle：5xx 若发生在服务端已执行之后，重试会反向切换',
    );
    expect(adapter.requests.single.uri.path, '/like');
    expect(result.errorMessage, isNot(contains('已重试')));
    expect(result.errorMessage, isNot(contains('已换域重试')));
  });

  test('登录路径不进入 5xx 重试链（30 计划 §8-10）', () async {
    final adapter = _Adapter((_) => (503, {'msg': 'unavailable'}));
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    final result = await JmNetwork().login('neutral-account', 'neutral-pass');

    expect(result.error, isTrue);
    expect(
      adapter.requests.length,
      1,
      reason: '登录被重点观察，放大成 N× 登录请求更像异常流量',
    );
    expect(adapter.requests.single.uri.path, '/login');
    expect(result.errorMessage, isNot(contains('已重试')));
  });
}