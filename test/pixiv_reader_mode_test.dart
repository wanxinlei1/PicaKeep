// 72 · Pixiv 独立阅读模式（独立 prefs `pixiv_reader_page_mode`）回归闸门。
//
// 背景（见 docs/计划/round-01/72-计划-Pixiv独立阅读模式.md）：
//  - Pixiv 的阅读模式与公共 `settings[9]` 完全隔离；
//  - 除 Pixiv 外所有来源共用公共 `settings[9]`（41 §11 已删除兜底单页判定）；
//  - 独立值存 SharedPreferences，启动 `readDeferredData` 预加载到内存字段，
//    同步 getter 读内存、写时先改内存再落盘。
//
// 本文件只做真实状态断言：appdata 字段、prefs 内容、logic.readingMethod、
// pageController.initialPage，不用「找不到元素」这类弱断言。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/local_favorites.dart' show FavoriteType;
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:shared_preferences/shared_preferences.dart';

/// 轻量夹具：只实现阅读器构造与派生所需成员，不做任何真实加载。
class _FixtureReadingData extends reader.ReadingData {
  _FixtureReadingData({
    required this.sourceKey,
    required this.comicType,
    required this.hasEp,
    required this.eps,
  });

  @override
  final String sourceKey;
  @override
  final ComicType comicType;
  @override
  final bool hasEp;
  @override
  final Map<String, String>? eps;

  @override
  String get id => 'fixture-$sourceKey';
  @override
  String get downloadId => id;
  @override
  String get title => 'fixture';
  @override
  FavoriteType get favoriteType => FavoriteType.jm;
  @override
  bool get downloaded => false;
  @override
  Future<List<String>> loadEpNetwork(int ep) async => const <String>[];
  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) =>
      const Stream<List<int>>.empty();
  @override
  Future<ReaderPageSource> resolvePageSource(
          int ep, int page, String url) async =>
      throw UnimplementedError('fixture 不加载真实图片');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> savedSettings;
  late List<String> savedImplicit;
  late String savedPixiv;

  setUp(() async {
    savedSettings = List.of(appdata.settings);
    savedImplicit = List.of(appdata.implicitData);
    savedPixiv = appdata.pixivReaderPageMode;
    // 每个用例从「无任何 prefs 键」的干净状态起，便于验证默认回落。
    SharedPreferences.setMockInitialValues(<String, Object>{});
    appdata.pixivReaderPageMode = '1';
    await appdata.readDeferredData();
  });

  tearDown(() {
    while (true) {
      final logic = StateController.findOrNull<reader.ComicReadingPageLogic>();
      if (logic == null) break;
      logic.clearPhotoViewControllers();
      logic.pageController.dispose();
      logic.scrollController.dispose();
      logic.focusNode.dispose();
      logic.dispose();
    }
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicit;
    appdata.pixivReaderPageMode = savedPixiv;
  });

  group('Pixiv 独立值与公共值隔离', () {
    test('① Pixiv 写独立值不修改 settings[9]', () async {
      appdata.settings[9] = '2';
      final globalBefore = appdata.settings[9];
      await appdata.setPixivReaderPageMode('5');
      expect(appdata.pixivReaderPageMode, '5', reason: '内存先改，立即生效');
      expect(appdata.settings[9], globalBefore,
          reason: 'Pixiv 独立写入不得触碰公共 settings[9]');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('pixiv_reader_page_mode'), '5', reason: '独立键已落盘');
    });

    test('② 公共写不修改 Pixiv 独立值', () async {
      await appdata.setPixivReaderPageMode('5');
      appdata.settings[9] = '3';
      expect(appdata.pixivReaderPageMode, '5',
          reason: '公共设置写入不得覆盖 Pixiv 独立值');
      expect(appdata.settings[9], '3');
    });

    test('③ 首次无 prefs 键时默认 1', () {
      // setUp 已清空 prefs 并 readDeferredData。
      expect(appdata.pixivReaderPageMode, '1');
    });

    test('③b 冷启动预加载后 Pixiv 值保持', () async {
      await appdata.setPixivReaderPageMode('4');
      appdata.pixivReaderPageMode = '1'; // 模拟内存重置
      await appdata.readDeferredData();
      expect(appdata.pixivReaderPageMode, '4', reason: '从 prefs 恢复');
    });
  });

  group('判据：非 Pixiv 一律共用公共', () {
    test('非 Pixiv 的 other 来源（venera 样条）不再判默认单页', () {
      expect(
        reader.readerSourcePrefersSinglePage(
          comicType: ComicType.other,
          sourceKey: 'other',
          hasEp: false,
          eps: null,
        ),
        isFalse,
        reason: 'venera 导入条目不得再被判默认单页',
      );
      expect(
        reader.readerSessionPageModeFor(
          comicType: ComicType.other,
          sourceKey: 'other',
          hasEp: false,
          eps: null,
          globalPageMode: '5',
        ),
        isNull,
        reason: '非 Pixiv 必须沿用全局 settings[9]，不得派生单页',
      );
    });

    test('本地图集 / 压缩包共用公共', () {
      expect(
        reader.readerSessionPageModeFor(
          comicType: ComicType.other,
          sourceKey: 'local_album',
          hasEp: false,
          eps: null,
          globalPageMode: '3',
        ),
        isNull,
      );
    });

    test('Pixiv 仍标记 preferSinglePage（兼容历史派生调用）', () {
      expect(
        reader.readerSourcePrefersSinglePage(
          comicType: ComicType.pixiv,
          sourceKey: 'pixiv',
          hasEp: false,
          eps: null,
        ),
        isTrue,
      );
    });
  });

  test('⑤ 非 Pixiv（other + sourceKey=other）仍读 settings[9]', () {
    appdata.settings[9] = '3'; // 从上至下
    appdata.pixivReaderPageMode = '5'; // Pixiv 独立值，非 Pixiv 不得读取
    reader.ComicReadingPage(
      _FixtureReadingData(
        sourceKey: 'other',
        comicType: ComicType.other,
        hasEp: false,
        eps: null,
      ),
      1,
      1,
    );
    final logic = StateController.find<reader.ComicReadingPageLogic>();
    expect(logic.sessionPageMode, isNull, reason: '非 Pixiv 不再派生会话单页');
    expect(logic.readingMethod, reader.ReadingMethod.topToBottom,
        reason: '非 Pixiv 由 settings[9]=3 决定，而非 Pixiv 独立值 5');
    expect(appdata.pixivReaderPageMode, '5', reason: '非 Pixiv 读取不改 Pixiv 值');
  });

  testWidgets('④ Pixiv 面板切到 5：readingMethod 双页、settings[9] 不变、页码重置',
      (tester) async {
    appdata.settings[9] = '1'; // 公共保持单页
    appdata.pixivReaderPageMode = '1';
    reader.ComicReadingPage(
      _FixtureReadingData(
        sourceKey: 'pixiv',
        comicType: ComicType.pixiv,
        hasEp: false,
        eps: null,
      ),
      4, // 初始第 4 页，切换后应重置回第 1 页
      1,
    );
    final logic = StateController.find<reader.ComicReadingPageLogic>();
    expect(logic.readingMethod, reader.ReadingMethod.leftToRight);

    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: reader.ReadingSettings()),
    ));
    await tester.tap(find.text('阅读模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('双页'));
    await tester.pumpAndSettle();

    expect(appdata.pixivReaderPageMode, '5', reason: 'Pixiv 面板写独立 prefs');
    expect(appdata.settings[9], '1', reason: 'Pixiv 面板不得写公共 settings[9]');
    expect(logic.readingMethod, reader.ReadingMethod.twoPage,
        reason: 'readingMethod 立即按独立值 5 生效');
    expect(logic.pageController.initialPage, 1, reason: '切换后页码重置为第 1 页');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('pixiv_reader_page_mode'), '5', reason: '独立键已落盘');
  });
}
