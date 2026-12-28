import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/eh_content_warning.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'));
    final directory = await Directory.systemTemp.createTemp('picakeep_058_eh_');
    PathProviderPlatform.instance = _Paths(directory.path);
    await App.init(dataPathOverride: '${directory.path}/data');
  });
  setUp(() {
    appdata.settings = Appdata().settings;
  });
  tearDown(() {
    EhNetwork().profileRequestOverride = null;
    EhNetwork().originalImageVerifierOverride = null;
  });

  test('ignore-content-warning requests nw=true immediately', () async {
    final calls = <bool>[];
    await requestEhGalleryInfoWithContentWarning(
        link: 'https://example.test/g/1/a/',
        ignoreContentWarning: true,
        request: (_, bypass) async {
          calls.add(bypass);
          return const Res<Gallery>.error('No gallery');
        },
        confirmContentWarning: () async => throw StateError('must not prompt'));
    expect(calls, [true]);
  });

  test(
      'original URL is complete, honors gallery site and falls back after denial',
      () async {
    appdata.settings[29] = '1';
    final requests = <String>[];
    EhNetwork().originalImageVerifierOverride = (url) async {
      requests.add(url);
    };
    const html =
        '<a href="/fullimg.php?gid=123&amp;page=1&amp;key=neutral">Download original</a>';
    final result = await EhNetwork().resolvePreferredOriginalImage(
        html,
        'https://exhentai.org/s/neutral/123-1',
        'https://images.example.test/resampled.jpg');
    expect(
        result, 'https://exhentai.org/fullimg.php?gid=123&page=1&key=neutral');
    expect(requests, [result]);
    EhNetwork().originalImageVerifierOverride =
        (_) async => throw StateError('quota');
    expect(
        await EhNetwork().resolvePreferredOriginalImage(
            html, 'https://exhentai.org/s/neutral/123-1', 'fallback'),
        'fallback');
    expect(
        await EhNetwork().resolvePreferredOriginalImage(
            '<div>No permission</div>',
            'https://exhentai.org/s/neutral/123-1',
            'fallback'),
        'fallback');
    appdata.settings[29] = '0';
    expect(
        await EhNetwork().resolvePreferredOriginalImage(
            html, 'https://exhentai.org/s/neutral/123-1', 'fallback'),
        'fallback');
  });

  test(
      'subtitle preference changes the same download while metadata stays intact',
      () {
    final item = DownloadedGallery.fromJson({
      'galleryTitle': 'Main',
      'subtitle': 'Secondary',
      'link': 'https://e-hentai.org/g/123/neutral/',
      'coverPath': 'cover'
    });
    final id = item.id;
    final json = item.toJson();
    expect(item.name, 'Main');
    appdata.settings[78] = '1';
    expect(item.name, 'Secondary');
    expect(item.id, id);
    expect(item.toJson(), json);
    appdata.settings[78] = '0';
    expect(item.name, 'Main');
  });

  testWidgets('EH site bypass switch writes the shared source data key',
      (tester) async {
    appdata.settings = Appdata().settings;
    // 40 计划：E-Hentai 是 R18 内置源，默认关闭时源设置页不渲染它；
    // 本用例验的是 EH 开关写入链路，需要显式开启四源可见。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    final source = ComicSource.require('ehentai');
    source.data.remove(ehSiteFilterBypassDataKey);
    addTearDown(() => source.data.remove(ehSiteFilterBypassDataKey));
    tester.view.physicalSize = const ui.Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: ComicSourcesSettings()))));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('E-Hentai'));
    await tester.tap(find.text('E-Hentai'));
    await tester.pumpAndSettle();
    final tile = find.widgetWithText(SwitchListTile, '忽略站点过滤器');
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    expect(tile, findsOneWidget);
    expect(readEhSiteFilterBypass(source: source), isFalse);
    // 文件写入接缝换成即时完成：本用例只验证"开关 → 共享源数据键"的链路，
    // 真实落盘与回滚由 eh_site_filter_bypass_test 覆盖。
    final realWrite = source.writeDataFile;
    source.writeDataFile = (_, __) async {};
    addTearDown(() => source.writeDataFile = realWrite);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(source.data[ehSiteFilterBypassDataKey], '1');
    expect(readEhSiteFilterBypass(source: source), isTrue);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(source.data[ehSiteFilterBypassDataKey], '0');
    expect(readEhSiteFilterBypass(source: source), isFalse);
  });

  testWidgets('R18 内置源默认关闭时源设置不显示 E-Hentai', (tester) async {
    // 反向断言：默认 false 时四个内置 R18 源不渲染，Pixiv/Komiic 仍在。
    appdata.settings = Appdata().settings;
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    tester.view.physicalSize = const ui.Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: ComicSourcesSettings()))));
    await tester.pumpAndSettle();
    expect(find.text('E-Hentai'), findsNothing);
    expect(find.text('Picacg'), findsNothing);
    // Pixiv 会同时出现在「默认搜索源」选项与源列表里，只要求至少存在。
    expect(find.text('Pixiv'), findsWidgets);
    expect(find.text('Komiic'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('profile loading can retry and choose do-not-modify durably',
      (tester) async {
    var attempts = 0;
    EhNetwork().profileRequestOverride = (url) async {
      expect(url, 'https://e-hentai.org/uconfig.php');
      attempts++;
      return attempts == 1
          ? const Res.error('neutral failure')
          : const Res(
              '<select name="profile_set"><option value="1">Neutral profile</option></select>');
    };
    appdata.settings[75] = '1';
    await tester.pumpWidget(const MaterialApp(home: EhProfileSettingsPage()));
    await tester.pumpAndSettle();
    expect(find.text('neutral failure'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('Neutral profile'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('不修改'));
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pumpAndSettle();
    expect(appdata.settings[75], '');
    expect(attempts, 2);
  });
}
