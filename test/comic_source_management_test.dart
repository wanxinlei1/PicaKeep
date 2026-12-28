import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/res.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'));
    root = await Directory.systemTemp.createTemp('picakeep_058_');
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: '${root.path}/data');
  });

  setUp(() {
    appdata.settings = Appdata().settings;
    // 18 计划：live 的布局版本章必须与当前布局一致；否则普通提交把 226 的空串
    // 写回盘，会制造「227 + 空章」阻断态并污染后续用例。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    // 40 计划：R18 内置源默认关闭会隐藏 picacg，而本文件验的是来源管理/签到主
    // 链路，需要完整六源可见。默认关闭的反向行为由文件末尾的显式用例覆盖。
    ComicSourceSettings(r18SourcesVisible: true).writeTo(appdata.settings);
    ComicSourceCheckIn.instance.requestOverride = null;
  });

  test('legacy bits use original source order, not the current registry', () {
    final settings = List<String>.filled(172, '');
    settings[82] = '101000';
    settings[63] = 'jm';
    final config = ComicSourceSettings.fromSettings(settings);
    expect(config.enabled['picacg'], isTrue);
    expect(config.enabled['ehentai'], isFalse);
    expect(config.enabled['jm'], isTrue);
    expect(config.enabled['nhentai'], isFalse);
    expect(config.isEnabled('pixiv'), isTrue);
    expect(config.isEnabled('komiic'), isTrue);
    expect(config.defaultSearchSource, 'jm');
    expect(config.automaticCheckIn, isEmpty);
  });

  test('malformed bits fall back individually and new values take priority',
      () {
    // 18 计划后 `writeTo` 写新 221 槽（旧 171）；用**可增长的 227 项**夹具，
    // 固定长度 172 列表会在 writeTo 时抛 Cannot add to a fixed-length list。
    // 其余槽留空串 → `fromSettings` 的 221 版本化 JSON 无效、回落到 legacy 82。
    final settings = List<String>.filled(kSettingsSlotCount, '', growable: true);
    settings[82] = '0?';
    final config = ComicSourceSettings.fromSettings(settings);
    expect(config.isEnabled('picacg'), isFalse);
    expect(config.isEnabled('ehentai'), isTrue);
    config.enabled['picacg'] = true;
    config.writeTo(settings);
    expect(
        ComicSourceSettings.fromSettings(settings).isEnabled('picacg'), isTrue);
    expect(
        ComicSourceSettings.fromSettings(settings, preferLegacy: true)
            .isEnabled('picacg'),
        isFalse);
  });

  test('default fallback does not change the saved preference', () {
    final config = ComicSourceSettings(defaultSearchSource: 'ehentai');
    expect(config.resolveDefaultSearchSource(['jm', 'picacg']), 'jm');
    expect(config.defaultSearchSource, 'ehentai');
    expect(config.resolveDefaultSearchSource([]), isNull);
    config.pageOrder['favorites'] = ['jm', 'picacg'];
    config.pageVisibility['favorites/ehentai'] = false;
    expect(
        config.orderPages('favorites', ['picacg', 'ehentai', 'jm'], (v) => v),
        ['jm', 'picacg']);
  });

  test('disable invalidates online generations while definition/data remain',
      () async {
    await ComicSource.init();
    final source = ComicSource.require('picacg');
    source.data['token'] = 'fake-token';
    final before = source.onlineGeneration;
    await ComicSourcePreferences.setEnabled(source, false);
    expect(source.isEnabled, isFalse);
    expect(source.onlineGeneration, greaterThan(before));
    expect(ComicSource.availableSources.where((s) => s.key == source.key),
        isEmpty);
    expect(ComicSource.find(source.key), same(source));
    expect(source.data['token'], 'fake-token');
    expect(() => ComicSource.requireOnline(source.key), throwsStateError);
    final disk =
        (jsonDecode(await File('${App.dataPath}/settings').readAsString())
                as List)
            .cast<String>();
    expect(
        ComicSourceSettings.fromSettings(disk).isEnabled(source.key), isFalse);
    source.data.remove('token');
  });

  test('failed source write rolls back its preference', () async {
    final source = ComicSource.named(
        key: 'neutral', name: 'Neutral', data: {'quality': 'old'});
    source.writeDataFile =
        (_, __) async => throw const FileSystemException('injected');
    await expectLater(
        ComicSourcePreferences.saveSourceData(source, 'quality', 'new'),
        throwsA(isA<FileSystemException>()));
    expect(source.data['quality'], 'old');
  });

  test('explicit check-in handles repeat, account change, disable and logout',
      () async {
    await ComicSource.init();
    final source = ComicSource.require('picacg');
    source.data['token'] = 'fake';
    source.data['user'] = {'id': 'neutral-a'};
    source.data.remove('checkInSuccess');
    var calls = 0;
    ComicSourceCheckIn.instance.clock = () => DateTime(2026, 10, 12);
    ComicSourceCheckIn.instance.requestOverride = (_) async {
      calls++;
      return const Res<bool>(true, subData: 'ok');
    };
    expect((await ComicSourceCheckIn.instance.run(source.key)).error, isTrue);
    expect(calls, 0);
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    config.automaticCheckIn[source.key] = true;
    config.writeTo(appdata.settings);
    expect((await ComicSourceCheckIn.instance.run(source.key)).success, isTrue);
    expect((await ComicSourceCheckIn.instance.run(source.key)).success, isTrue);
    expect(calls, 1);
    source.data['user'] = {'id': 'neutral-b'};
    await ComicSourceCheckIn.instance.run(source.key);
    expect(calls, 2);
    config.enabled[source.key] = false;
    config.writeTo(appdata.settings);
    expect((await ComicSourceCheckIn.instance.run(source.key)).error, isTrue);
    expect(calls, 2);
    source.data.remove('token');
    source.data.remove('user');
    ComicSourceCheckIn.instance.requestOverride = null;
  });

  test('R18 内置源默认关闭时显式签到返回「该来源已隐藏」且不发起请求', () async {
    // 反向用例：保持默认 false，不依赖 setUp 的 true 夹具。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings().encode();
    await ComicSource.init();
    final source = ComicSource.require('picacg');
    source.data['token'] = 'fake';
    source.data['user'] = {'id': 'neutral-a'};
    var calls = 0;
    ComicSourceCheckIn.instance.requestOverride = (_) async {
      calls++;
      return const Res<bool>(true, subData: 'ok');
    };
    addTearDown(() {
      ComicSourceCheckIn.instance.requestOverride = null;
      source.data.remove('token');
      source.data.remove('user');
    });

    final result = await ComicSourceCheckIn.instance.run(source.key);
    expect(result.error, isTrue);
    expect(result.errorMessage, '该来源已隐藏');
    expect(calls, 0, reason: '隐藏源不得进入请求层，更不能发起签到');
  });

  test(
      'NH full-family cookie action preserves another source and parent domains',
      () {
    final jar = CookieJarSql('${root.path}/neutral_cookies.db');
    jar.saveFromResponse(
        Uri.parse('https://nhentai.net/'), [Cookie('jwt', 'a')]);
    jar.saveFromResponse(
        Uri.parse('https://cdn.nhentai.net/'), [Cookie('cf', 'b')]);
    jar.saveFromResponse(
        Uri.parse('https://other.net/'), [Cookie('keep', 'c')]);
    jar.deleteDomainAndSubdomains('nhentai.net');
    expect(jar.loadForRequest(Uri.parse('https://nhentai.net/')), isEmpty);
    expect(jar.loadForRequest(Uri.parse('https://cdn.nhentai.net/')), isEmpty);
    expect(
        jar.loadForRequest(Uri.parse('https://other.net/')).single.value, 'c');
    jar.dispose();
  });
  test(
      'background check-in re-reads persisted permission and account after its lock',
      () async {
    await ComicSource.init();
    final source = ComicSource.require('picacg');
    source.data
      ..clear()
      ..addAll({
        'token': 'old',
        'user': {'id': 'old'}
      });
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    config.automaticCheckIn['picacg'] = true;
    config.writeTo(appdata.settings);
    await source.saveData();
    var calls = 0;
    final worker = ComicSourceCheckIn.instance;
    worker.requestOverride = (fresh) async {
      calls++;
      expect((fresh.data['user'] as Map)['id'], 'fresh');
      return const Res(true);
    };
    final freshSettings = List<String>.from(appdata.settings);
    config.enabled['picacg'] = false;
    config.writeTo(freshSettings);
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(freshSettings));
    // 模拟"设置已持久化并发布到 live"：live 必须与盘面一致。否则
    // `_readFreshState` 会把 live 里尚未发布的旧值当成"本地未提交编辑"保留下来，
    // 覆盖刚读到的权威 221 值（`captureSnapshotDelta` 的语义，不是本用例要测的）。
    appdata.settings = List.of(freshSettings);
    expect((await worker.run('picacg', recheckPersistedState: true)).error,
        isTrue);
    expect(calls, 0);
    config.enabled['picacg'] = true;
    config.writeTo(freshSettings);
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(freshSettings));
    appdata.settings = List.of(freshSettings);
    await File(source.filePath).writeAsString(jsonEncode({
      'token': 'fresh',
      'user': {'id': 'fresh'}
    }));
    expect((await worker.run('picacg', recheckPersistedState: true)).success,
        isTrue);
    expect(calls, 1);
    await File(source.filePath).writeAsString('{"token":"broken');
    expect((await worker.run('picacg', recheckPersistedState: true)).error,
        isTrue);
    expect(calls, 1);
    worker.freshStateReaderOverride = (_) async {
      final config = ComicSourceSettings.fromSettings(appdata.settings);
      config.automaticCheckIn['picacg'] = false;
      config.writeTo(appdata.settings);
    };
    expect((await worker.run('picacg', recheckPersistedState: true)).error,
        isTrue);
    expect(calls, 1);
    worker.freshStateReaderOverride = null;
    worker.requestOverride = null;
    source.data.clear();
    await source.saveData();
  });
  test(
      'NH full clear restores credentials after failed logout without overwriting another source',
      () async {
    final jar = CookieJarSql('${root.path}/rollback_family.db');
    jar.saveFromResponse(
        Uri.https('nhentai.net', '/'), [Cookie('access_token', 'old')]);
    jar.saveFromResponse(
        Uri.https('other.net', '/'), [Cookie('keep', 'before')]);
    final source = ComicSource.named(
        key: 'nhentai',
        name: 'NH',
        data: {'token': 'old', 'preference': 'keep'});
    await expectLater(
        ComicSourcePreferences.clearCookieFamily(source, jar, 'nhentai.net',
            logout: () async {
          source.data.remove('token');
          jar.deleteDomainAndSubdomains('nhentai.net');
          jar.saveFromResponse(Uri.https('other.net', '/'),
              [Cookie('keep', 'new-other-session')]);
          throw const FileSystemException('injected');
        }),
        throwsA(isA<FileSystemException>()));
    expect(source.data, {'token': 'old', 'preference': 'keep'});
    expect(
        jar.loadForRequest(Uri.https('nhentai.net', '/')).single.value, 'old');
    expect(jar.loadForRequest(Uri.https('other.net', '/')).single.value,
        'new-other-session');
    jar.dispose();
  });

  group('40 计划 §7.2.5：R18 隐藏源的自动签到同步', () {
    test('R18 关闭时 JM 自动签到不再发起前台签到请求', () async {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(
        r18SourcesVisible: false,
        automaticCheckIn: {'jm': true},
      ).encode();
      await ComicSource.init();
      final source = ComicSource.require('jm');
      source.data['token'] = 'fake-token';
      var calls = 0;
      ComicSourceCheckIn.instance.requestOverride = (_) async {
        calls++;
        return const Res<bool>(true, subData: 'ok');
      };
      addTearDown(() {
        ComicSourceCheckIn.instance.requestOverride = null;
        source.data.remove('token');
      });

      await ComicSourceCheckIn.instance.synchronize(sourceKey: 'jm');

      expect(calls, 0,
          reason: 'R18 关闭时隐藏源等同停用后台签到，桌面/前台也不得发起 run()');
    });

    test('Android：R18 关闭时 JM 自动签到 synchronize 发送 cancel（参数含 jm）', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(ComicSourceCheckIn.channel,
          (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(
          () => messenger.setMockMethodCallHandler(ComicSourceCheckIn.channel, null));

      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(
        r18SourcesVisible: false,
        automaticCheckIn: {'jm': true},
      ).encode();
      await ComicSource.init();
      final source = ComicSource.require('jm');
      source.data['token'] = 'fake-token';
      addTearDown(() => source.data.remove('token'));

      await ComicSourceCheckIn.instance.synchronize(sourceKey: 'jm');

      final cancelCalls = calls.where((call) => call.method == 'cancel').toList();
      expect(cancelCalls, hasLength(1), reason: 'R18 关闭必须取消 JM 的后台排程');
      expect((cancelCalls.single.arguments as Map)['sourceKey'], 'jm');

      // 正向对照：同一夹具打开 R18 后必须重新 schedule，证明上面的 cancel
      // 不是“通道根本收不到任何调用”的假绿。
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(
        r18SourcesVisible: true,
        automaticCheckIn: {'jm': true},
      ).encode();
      await ComicSourceCheckIn.instance.synchronize(sourceKey: 'jm');
      expect(calls.where((call) => call.method == 'schedule'), hasLength(1));
    }, skip: !Platform.isAndroid
        ? 'ComicSourceCheckIn.synchronize 的 Android 调度分支直接使用 '
            'dart:io Platform.isAndroid（lib/foundation/comic_source_preferences.dart:154），'
            'Windows 测试宿主无法进入；需 Android 实机/模拟器执行或给实现补平台注入接缝'
        : false);
  });
}
