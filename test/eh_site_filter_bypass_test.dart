import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'package:picakeep/pages/online_search/online_search_logic.dart';
import 'package:picakeep/pages/online_search/search_options_form.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  late Directory root;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('picakeep_037_bypass_');
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: '${root.path}/data');
    await ComicSource.init();
  });

  setUp(() {
    ComicSource.require('ehentai').data.remove(ehSiteFilterBypassDataKey);
  });

  test('bypass preference defaults to off when the key is missing', () {
    expect(readEhSiteFilterBypass(), isFalse);
    expect(readEhSiteFilterBypass(source: ComicSource.require('ehentai')),
        isFalse);
    expect(ComicSource.find('ehentai')!.data.containsKey(
        ehSiteFilterBypassDataKey), isFalse);
  });

  test('write persists the source data key and read reflects it', () async {
    final source = ComicSource.named(
        key: 'neutral-eh', name: 'Neutral', data: {'keep': 'x'});
    final written = <String>[];
    source.writeDataFile = (path, contents) async => written.add(contents);

    await writeEhSiteFilterBypass(source, true);
    expect(source.data[ehSiteFilterBypassDataKey], '1');
    expect(readEhSiteFilterBypass(source: source), isTrue);
    expect(jsonDecode(written.last), {
      'keep': 'x',
      ehSiteFilterBypassDataKey: '1',
    });

    await writeEhSiteFilterBypass(source, false);
    expect(source.data[ehSiteFilterBypassDataKey], '0');
    expect(readEhSiteFilterBypass(source: source), isFalse);
  });

  test('failed write rolls the in-memory value back', () async {
    final source = ComicSource.named(
        key: 'neutral-eh-fail', name: 'Neutral', data: {'keep': 'x'});
    source.writeDataFile =
        (_, __) async => throw const FileSystemException('injected');
    await expectLater(writeEhSiteFilterBypass(source, true),
        throwsA(isA<FileSystemException>()));
    expect(source.data.containsKey(ehSiteFilterBypassDataKey), isFalse);
    expect(readEhSiteFilterBypass(source: source), isFalse);
  });

  test('notify: false does not broadcast source availability', () async {
    final source = ComicSource.named(key: 'neutral-eh-quiet', name: 'Neutral');
    source.writeDataFile = (_, __) async {};
    final before = ComicSource.availabilityChanges.value;
    await writeEhSiteFilterBypass(source, true, notify: false);
    expect(ComicSource.availabilityChanges.value, before);
    await writeEhSiteFilterBypass(source, false);
    expect(ComicSource.availabilityChanges.value, before + 1);
  });

  test('only bypassSiteFilters differing makes two queries unequal', () {
    const base = SearchQuery(sourceKey: 'ehentai', inputKeyword: 'sample');
    const on = SearchQuery(
        sourceKey: 'ehentai', inputKeyword: 'sample', bypassSiteFilters: true);
    expect(base == on, isFalse);
    expect(base.fingerprint, isNot(on.fingerprint));
    expect(base.copyWith(bypassSiteFilters: true), on);
    expect(base.copyWith(), base);
    expect(base.copyWith(inputKeyword: 'other').bypassSiteFilters, isFalse);
  });

  test('prepare clears the bypass draft for non-EH sources', () {
    final logic = OnlineSearchLogic();
    final source = ComicSource.require('ehentai');
    // prepare 先校验登录态；这里只测开关传递，用中性 token 满足前置条件。
    final hadEhToken = source.data['token'];
    source.data['token'] = 'neutral';
    addTearDown(() {
      if (hadEhToken == null) {
        source.data.remove('token');
      } else {
        source.data['token'] = hadEhToken;
      }
    });
    final prepared = logic.prepare(
        source,
        const SearchQuery(
            sourceKey: 'ehentai',
            inputKeyword: 'sample',
            bypassSiteFilters: true));
    expect(prepared.bypassSiteFilters, isTrue);
    // 非 EH 源：即使草稿脏带 true 也必须被清掉。
    final nonEh = ComicSource.sources
        .firstWhere((s) => s.key == 'jm' || s.key == 'picacg');
    final hadToken = nonEh.data['token'];
    nonEh.data['token'] = 'neutral';
    addTearDown(() {
      if (hadToken == null) {
        nonEh.data.remove('token');
      } else {
        nonEh.data['token'] = hadToken;
      }
    });
    final dirty = SearchQuery(
        sourceKey: nonEh.key, inputKeyword: 'sample', bypassSiteFilters: true);
    final cleaned = logic.prepare(nonEh, dirty);
    expect(cleaned.bypassSiteFilters, isFalse);
  });

  testWidgets(
      'search options form edits only the draft and never writes the key',
      (tester) async {
    final eh = ComicSource.require('ehentai');
    final hadToken = eh.data['token'];
    eh.data['token'] = 'neutral';
    addTearDown(() {
      if (hadToken == null) {
        eh.data.remove('token');
      } else {
        eh.data['token'] = hadToken;
      }
    });
    var draft = const SearchQuery(sourceKey: 'ehentai', inputKeyword: 'x');
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: StatefulBuilder(
                builder: (context, update) => SingleChildScrollView(
                    child: SearchOptionsForm(
                        data: eh.searchPageData!,
                        query: draft,
                        onChanged: (v) => update(() => draft = v)))))));
    await tester.pumpAndSettle();
    final toggle = find.widgetWithText(SwitchListTile, '忽略站点过滤器');
    expect(toggle, findsOneWidget);
    expect(draft.bypassSiteFilters, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(draft.bypassSiteFilters, isTrue);
    // 表单只改草稿：源数据键在提交点之前必须保持缺省。
    expect(eh.data.containsKey(ehSiteFilterBypassDataKey), isFalse);
    // 设置页打开后，同一份状态让表单渲染为已打开。
    eh.data[ehSiteFilterBypassDataKey] = '1';
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SearchOptionsForm(
                data: eh.searchPageData!,
                query: SearchQuery(
                    sourceKey: 'ehentai',
                    inputKeyword: 'x',
                    bypassSiteFilters:
                        readEhSiteFilterBypass(source: eh)),
                onChanged: (_) {}))));
    await tester.pumpAndSettle();
    final rendered = tester.widget<SwitchListTile>(
        find.widgetWithText(SwitchListTile, '忽略站点过滤器'));
    expect(rendered.value, isTrue);
  });

  test('initialQuery seeds the persisted value only for EH', () {
    final logic = OnlineSearchLogic();
    final eh = ComicSource.require('ehentai');
    expect(logic.initialQuery(eh).bypassSiteFilters, isFalse);
    eh.data[ehSiteFilterBypassDataKey] = '1';
    expect(logic.initialQuery(eh).bypassSiteFilters, isTrue);
    expect(logic.initialQuery(ComicSource.require('jm')).bypassSiteFilters,
        isFalse);
  });
}
