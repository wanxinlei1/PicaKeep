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
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/ecb.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

/// 30 计划 P0-3：上游域名清单密文的 BOM/空白清洗。
///
/// 上半锁纯函数行为（只洗开头、幂等、非法输入不猜），下半用 `dioFactoryOverride`
/// 回放「带 BOM 的合法密文」与「非法密文」，确认能解出清单 / 失败不抛。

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

/// 与生产 `convertJmData` 对称的加密（密钥来自被测代码暴露的测试 getter，
/// 避免测试再硬编码一份 secret）。
String _encryptDomainPayload(Object json) {
  final key = utf8.encode(
      md5.convert(utf8.encode(jmDomainListSecretForTesting)).toString());
  final plain = utf8.encode(jsonEncode(json));
  final input = Uint8List((plain.length + 15) ~/ 16 * 16)..setAll(0, plain);
  final output = Uint8List(input.length);
  final cipher = ECBBlockCipher(AESEngine())
    ..init(true, KeyParameter(Uint8List.fromList(key)));
  for (var i = 0; i < input.length; i += 16) {
    cipher.processBlock(input, i, output, i);
  }
  return base64Encode(output);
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
    workspace = await Directory.systemTemp.createTemp('picakeep_jm_bom_');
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
    SharedPreferences.setMockInitialValues({});
    appdata.settings = Appdata().settings;
    // 关闭自动选域：prepareApiDomainUpdate 不做 401 探测，本用例只验证解密链路。
    appdata.settings[15] = '0';
    JmNetwork().dioFactoryOverride = null;
    JmNetwork().domainListOverride = null;
  });

  tearDown(() {
    JmNetwork().dioFactoryOverride = null;
    JmNetwork().domainListOverride = null;
  });

  group('stripJmDomainListPayload', () {
    test('只剥离开头 BOM 与空白，不动 base64 内容，且幂等', () {
      const body = 'QUJDREVGRw==';
      expect(stripJmDomainListPayload('\uFEFF$body'), body);
      expect(stripJmDomainListPayload('\uFEFF\uFEFF \n\t\r$body'), body);
      expect(stripJmDomainListPayload(body), body);
      expect(stripJmDomainListPayload('  $body'), body);
      // 中间与尾随空白属于内容：宁可按非法密文失败并记日志，也不静默猜测。
      expect(stripJmDomainListPayload('$body '), '$body ');
      expect(stripJmDomainListPayload('QUJ D'), 'QUJ D');
      expect(stripJmDomainListPayload('\uFEFF  \uFEFF$body'), body);

      final once = stripJmDomainListPayload('\uFEFF  \uFEFF$body');
      expect(stripJmDomainListPayload(once), once, reason: '幂等');
    });

    test('非法/空输入原样返回，不抛异常', () {
      expect(stripJmDomainListPayload(''), '');
      expect(stripJmDomainListPayload('\uFEFF'), '');
      expect(stripJmDomainListPayload('###not-base64###'), '###not-base64###');
    });
  });

  test('带 BOM 的上游密文能解出域名清单', () async {
    final payload = '\uFEFF${_encryptDomainPayload({
          'Server': ['new1.example.test', 'new2.example.test'],
        })}';
    final adapter =
        _Adapter((_) => (200, payload)); // 任何节点都回同一份带 BOM 密文
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    final result = await JmNetwork().prepareApiDomainUpdate(
      refreshVersion: false,
    );

    expect(result.error, isFalse, reason: 'BOM 必须先被清洗，否则 base64Decode 抛异常');
    expect(
      result.data[85],
      'new1.example.test,new2.example.test',
      reason: '解出的清单要与 Server 字段一致',
    );
    expect(result.data[17], '0');
    // 两个 bytepluses 节点只应命中第一个可用节点（这里第一份就成功）。
    expect(adapter.requests.length, 1);
  });

  test('带 BOM 的非法密文：返回错误不抛，并记录脱敏前缀', () async {
    final adapter = _Adapter((_) => (200, '\uFEFF###not-base64###'));
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;

    final result = await JmNetwork().prepareApiDomainUpdate(
      refreshVersion: false,
    );

    expect(result.error, isTrue);
    expect(result.errorCode, isNull);
    expect(adapter.requests.length, 2, reason: '两个节点都尝试过');
    final logText = LogManager.logs.map((log) => log.content).join('\n');
    expect(logText, contains('密文清洗后仍无法解密'));
    expect(logText, contains('head(hex)'), reason: '失败要记原文前 16 字节的脱敏形式');
    expect(logText, isNot(contains('###not-base64###')),
        reason: '日志只能记脱敏前缀，不能落原文内容');
  });
}