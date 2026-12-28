import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/network/jm_network/jm_headers.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/ecb.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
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
    return ResponseBody.fromString(jsonEncode(body), status, headers: {
      'content-type': ['application/json']
    });
  }

  @override
  void close({bool force = false}) {}
}

Map<String, Object> _jmResponse(RequestOptions request, Object body) {
  final time = request.headers['tokenparam'].toString().split(',').first;
  final key =
      utf8.encode(md5.convert(utf8.encode('$time$kJmSecret')).toString());
  final json = utf8.encode(jsonEncode(body));
  final input = Uint8List((json.length + 15) ~/ 16 * 16)..setAll(0, json);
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
  setUpAll(() async {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'));
    final directory =
        await Directory.systemTemp.createTemp('picakeep_058_requests_');
    PathProviderPlatform.instance = _Paths(directory.path);
    await App.init(dataPathOverride: '${directory.path}/data');
    await ComicSource.init();
  });
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    appdata.settings = Appdata().settings;
  });
  tearDown(() {
    PicacgNetwork().dioFactoryOverride = null;
    JmNetwork().dioFactoryOverride = null;
    JmNetwork().domainListOverride = null;
  });

  test(
      'JM API domain/version preparation commits together and consumes persisted version',
      () async {
    final network = JmNetwork();
    appdata.settings[15] = '0';
    appdata.settings[85] = 'old.example.test';
    appdata.settings[17] = '0';
    var valid = false;
    network.domainListOverride = () async => ['new.example.test'];
    final adapter = _Adapter((request) =>
        request.uri.path.endsWith('version.json')
            ? (200, {'version': valid ? '3.2.51' : 'invalid'})
            : (404, {'msg': 'neutral unavailable'}));
    network.dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;
    final before = List<String>.from(appdata.settings);
    expect((await network.prepareApiDomainUpdate()).error, isTrue);
    expect(appdata.settings, before);
    valid = true;
    final prepared = await network.prepareApiDomainUpdate();
    expect(prepared.data, {85: 'new.example.test', 17: '0', 89: '3.2.51'});
    expect(adapter.requests.last.uri.host, 'new.example.test');
    await ComicSourcePreferences.save(prepared.data, sourceKey: 'jm');
    expect(
        (jsonDecode(await File('${App.dataPath}/settings').readAsString())
            as List)[89],
        '3.2.51');
    await network.getFolderComicsPage('0', 1);
    expect(adapter.requests.last.headers['tokenparam'].toString(),
        endsWith(',3.2.51'));
    expect(adapter.requests.last.uri.host, 'new.example.test');
  });

  test('Pica quality/channel and favorite order reach the actual request',
      () async {
    final source = ComicSource.require('picacg');
    source.data.addAll(
        {'token': 'neutral-token', 'appChannel': '2', 'imageQuality': 'high'});
    final adapter = _Adapter((_) => (
          200,
          {
            'data': {
              'comics': {'docs': [], 'pages': 1}
            }
          }
        ));
    PicacgNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;
    appdata.settings[30] = '0';
    await PicacgNetwork().getFavorites(1);
    expect(adapter.requests.single.uri.queryParameters['s'], 'da');
    expect(adapter.requests.single.headers['app-channel'], '2');
    expect(adapter.requests.single.headers['image-quality'], 'high');
    appdata.settings[30] = '1';
    await PicacgNetwork().getFavorites(2);
    expect(adapter.requests.last.uri.queryParameters['s'], 'dd');
    final config = ComicSourceSettings.fromSettings(appdata.settings)
      ..enabled['picacg'] = false;
    config.writeTo(appdata.settings);
    expect((await PicacgNetwork().getFavorites(3)).error, isTrue);
    expect(adapter.requests.length, 2);
  });

  test(
      'JM manual mode keeps its route, including 404; version and sort are sent',
      () async {
    appdata.settings[15] = '0';
    appdata.settings[42] = '1';
    appdata.settings[89] = '3.2.42';
    final adapter = _Adapter((_) => (404, {'msg': 'neutral unavailable'}));
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;
    await JmNetwork().selectDomain();
    expect(adapter.requests, isEmpty);
    await JmNetwork().getFolderComicsPage('0', 2);
    expect(adapter.requests.length, 1);
    expect(adapter.requests.single.uri.queryParameters['o'], 'mp');
    expect(adapter.requests.single.headers['tokenparam'].toString(),
        endsWith(',3.2.42'));
    expect(validatedJmAppVersion('invalid,extra'), jmAppVersion);
  });

  test(
      'JM image shunt resolves a complete valid origin and preserves old value on failure',
      () async {
    var valid = true;
    final adapter = _Adapter((request) => (
          200,
          _jmResponse(
              request, {'img_host': valid ? 'https://images.example.test' : ''})
        ));
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;
    final before = appdata.settings[86];
    final result = await JmNetwork().updateImgUrl(3);
    expect(result.data, 'https://images.example.test');
    expect(adapter.requests.single.uri.queryParameters['app_img_shunt'], '3');
    valid = false;
    expect((await JmNetwork().updateImgUrl(4)).error, isTrue);
    expect(appdata.settings[86], before);
  });

  test('JM check-in confirms server status, not merely HTTP success', () async {
    var message = '今天已签到';
    final adapter = _Adapter((request) => (
          200,
          _jmResponse(
              request,
              request.uri.path.endsWith('daily')
                  ? {'daily_id': 'neutral-id'}
                  : {'msg': message})
        ));
    JmNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;
    expect((await JmNetwork().dailyChk('neutral-uid')).success, isTrue);
    expect(
        adapter.requests.first.uri.queryParameters['user_id'], 'neutral-uid');
    expect(
        adapter.requests.last.data, 'user_id=neutral-uid&daily_id=neutral-id&');
    message = 'Unknown outcome';
    expect((await JmNetwork().dailyChk('neutral-uid')).error, isTrue);
  });
}
