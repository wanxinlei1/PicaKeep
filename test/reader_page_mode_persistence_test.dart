// 41 · 阅读器「阅读模式」持久化修复的回归闸门。
//
// 背景（见 docs/计划/round-01/41-计划-阅读器设置持久化修复.md）：
// 旧实现 `ComicReadingPage` 构造时按来源临时改写全局 `appdata.settings[9]`
// 为 '1'（Pixiv / C'other' 桶），退出只还原内存不落盘，导致已下载 Komiic 等
// 章漫用户设的 '3'..'6' 重进/冷启动丢失。
//
// 修复后：
//  - 不再写全局 `settings[9]`；
//  - 由 `readerSessionPageModeFor` 派生「会话内有效模式」（null=沿用全局）；
//  - Pixiv / 远程单话图集 / 无源图片收藏保持单页默认，有章节漫画尊重用户设置；
//  - 本地图集与本地压缩包尊重全局（41 §10，2026-12-05 起）；
//  - 面板无 logic 时用 `findOrNull` 回退全局，不崩。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/local_favorites.dart' show FavoriteType;
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:shared_preferences/shared_preferences.dart';

/// 轻量夹具：只实现阅读器构造与派生所需的成员，不做任何真实加载。
class _FixtureReadingData extends reader.ReadingData {
  _FixtureReadingData({
    required this.sourceKey,
    required this.comicType,
    required this.hasEp,
    required this.eps,
    this.chapters = 1,
  });

  @override
  final String sourceKey;
  @override
  final ComicType comicType;
  @override
  final bool hasEp;
  @override
  final Map<String, String>? eps;
  final int chapters;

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

  setUp(() {
    savedSettings = List.of(appdata.settings);
    savedImplicit = List.of(appdata.implicitData);
    savedPixiv = appdata.pixivReaderPageMode;
    appdata.pixivReaderPageMode = '1';
  });

  tearDown(() {
    // 清理所有被 put 进 StateController 的阅读器 logic。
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

  group('判别纯函数 readerSourcePrefersSinglePage / readerSessionPageModeFor', () {
    test('已下载 Komiic 是有章节漫画：不单页、全局 5 保持', () {
      const eps = {'1': '第1话', '2': '第2话'};
      expect(
          reader.readerSourcePrefersSinglePage(
            comicType: ComicType.other,
            sourceKey: 'Komiic',
            hasEp: true,
            eps: eps,
          ),
          isFalse);
      expect(
          reader.readerSessionPageModeFor(
            comicType: ComicType.other,
            sourceKey: 'Komiic',
            hasEp: true,
            eps: eps,
            globalPageMode: '5',
          ),
          isNull);
    });

    test('copy_manga / custom_* 同为章漫，不派生会话模式', () {
      const eps = {'1': 'a', '2': 'b'};
      for (final key in ['copy_manga', 'custom_download']) {
        expect(
            reader.readerSourcePrefersSinglePage(
              comicType: ComicType.other,
              sourceKey: key,
              hasEp: true,
              eps: eps,
            ),
            isFalse,
            reason: key);
        expect(
            reader.readerSessionPageModeFor(
              comicType: ComicType.other,
              sourceKey: key,
              hasEp: true,
              eps: eps,
              globalPageMode: '5',
            ),
            isNull,
            reason: key);
      }
    });

    test('大小写与空白归一： komiic 命中集合', () {
      expect(
          reader.readerSourcePrefersSinglePage(
            comicType: ComicType.other,
            sourceKey: '  KoMiic ',
            hasEp: true,
            eps: const {'1': 'a', '2': 'b'},
          ),
          isFalse);
    });

    test('Pixiv 判据仍为单页（派生值仅供兼容，阅读器已改读独立 prefs）', () {
      // readerSourcePrefersSinglePage 对 Pixiv 仍返回 true（判据侧保留），
      // 但 reading_logic 对 Pixiv 直接读 appdata.pixivReaderPageMode，
      // 故这里派生出的 '1' 已不再驱动阅读器；纯函数行为保持不变。
      expect(
          reader.readerSourcePrefersSinglePage(
            comicType: ComicType.pixiv,
            sourceKey: 'pixiv',
            hasEp: false,
            eps: null,
          ),
          isTrue);
      for (final global in ['3', '4', '5', '6']) {
        expect(
            reader.readerSessionPageModeFor(
              comicType: ComicType.pixiv,
              sourceKey: 'pixiv',
              hasEp: false,
              eps: null,
              globalPageMode: global,
            ),
            '1',
            reason: global);
      }
      for (final global in ['1', '2']) {
        expect(
            reader.readerSessionPageModeFor(
              comicType: ComicType.pixiv,
              sourceKey: 'pixiv',
              hasEp: false,
              eps: null,
              globalPageMode: global,
            ),
            isNull,
            reason: global);
      }
    });

    test('无章节本地图集尊重全局（全局 3 时不再派生）', () {
      for (final global in ['3', '5', '6']) {
        expect(
            reader.readerSessionPageModeFor(
              comicType: ComicType.other,
              sourceKey: 'local_album',
              hasEp: false,
              eps: null,
              globalPageMode: global,
            ),
            isNull,
            reason: global);
      }
    });

    test('本地图集/本地压缩包判据：不单页，全局 5/6 不派生会话模式', () {
      // 本地图集与单章本地压缩包的 sourceKey 同为 'local_album'（41 §10）。
      for (final key in ['local_album', ' Local_Album ']) {
        expect(
            reader.readerSourcePrefersSinglePage(
              comicType: ComicType.other,
              sourceKey: key,
              hasEp: false,
              eps: null,
            ),
            isFalse,
            reason: key);
        for (final global in ['5', '6']) {
          expect(
              reader.readerSessionPageModeFor(
                comicType: ComicType.other,
                sourceKey: key,
                hasEp: false,
                eps: null,
                globalPageMode: global,
              ),
              isNull,
              reason: '$key/$global');
        }
      }
      // 1 话合集图集（首键为 1、eps 长度 1）也随本地图集尊重全局（41 §10.6-6）。
      expect(
          reader.readerSourcePrefersSinglePage(
            comicType: ComicType.other,
            sourceKey: 'local_album',
            hasEp: true,
            eps: const {'1': '全部'},
          ),
          isFalse);
    });

    test('多话远程库不单页；无 eps 的远程库也尊重全局', () {
      expect(
          reader.readerSourcePrefersSinglePage(
            comicType: ComicType.other,
            sourceKey: 'remote_library',
            hasEp: true,
            eps: const {'1': 'a', '2': 'b', '3': 'c'},
          ),
          isFalse);
      // 41 §11（2026-12-06）：非 Pixiv 一律 false，不再有「无多话即单页」兜底。
      expect(
          reader.readerSourcePrefersSinglePage(
            comicType: ComicType.other,
            sourceKey: 'remote_library',
            hasEp: false,
            eps: null,
          ),
          isFalse);
    });

    test('具名漫画源 jm 不单页（行为不变）', () {
      expect(
          reader.readerSourcePrefersSinglePage(
            comicType: ComicType.jm,
            sourceKey: 'jm',
            hasEp: true,
            eps: const {'1': 'a', '2': 'b'},
          ),
          isFalse);
    });
  });

  group('构造阅读器不改全局 settings[9]', () {
    test('已下载 Komiic 设 5：settings 仍 5，readingMethod 为双页', () {
      appdata.settings[9] = '5';
      reader.ComicReadingPage(
        _FixtureReadingData(
          sourceKey: 'Komiic',
          comicType: ComicType.other,
          hasEp: true,
          eps: const {'1': '第1话', '2': '第2话'},
          chapters: 2,
        ),
        1,
        1,
      );
      final logic = StateController.find<reader.ComicReadingPageLogic>();
      expect(appdata.settings[9], '5', reason: '章漫不得被临时改成 1');
      expect(logic.readingMethod, reader.ReadingMethod.twoPage);
      expect(logic.sessionPageMode, isNull, reason: '章漫沿用全局，不派生会话模式');
    });

    test('Pixiv 设 5：settings 仍 5，readingMethod 取独立 prefs 值', () {
      appdata.settings[9] = '5';
      appdata.pixivReaderPageMode = '1'; // 独立值默认单页
      reader.ComicReadingPage(
        _FixtureReadingData(
          sourceKey: 'pixiv',
          comicType: ComicType.pixiv,
          hasEp: false,
          eps: null,
        ),
        4,
        1,
      );
      final logic = StateController.find<reader.ComicReadingPageLogic>();
      expect(appdata.settings[9], '5', reason: 'Pixiv 不写公共 settings[9]');
      // 读独立 prefs='1' 而非 settings[9]='5'：若误读公共值会是双页。
      expect(logic.readingMethod, reader.ReadingMethod.leftToRight);
      // 单页模式下 initialPage=4 不应被双页算法折成 3。
      expect(logic.pageController.initialPage, 4);
    });

    test('无章节本地图集设 3：settings 仍 3，readingMethod 尊重全局（topToBottom）', () {
      appdata.settings[9] = '3';
      reader.ComicReadingPage(
        _FixtureReadingData(
          sourceKey: 'local_album',
          comicType: ComicType.other,
          hasEp: false,
          eps: null,
        ),
        1,
        1,
      );
      final logic = StateController.find<reader.ComicReadingPageLogic>();
      expect(appdata.settings[9], '3');
      expect(logic.sessionPageMode, isNull, reason: '本地图集不再派生会话单页模式');
      expect(logic.readingMethod, reader.ReadingMethod.topToBottom);
    });

    test('无章节本地图集设 5：sessionPageMode 为 null，沿用全局双页', () {
      appdata.settings[9] = '5';
      reader.ComicReadingPage(
        _FixtureReadingData(
          sourceKey: 'local_album',
          comicType: ComicType.other,
          hasEp: false,
          eps: null,
        ),
        1,
        1,
      );
      final logic = StateController.find<reader.ComicReadingPageLogic>();
      expect(appdata.settings[9], '5');
      expect(logic.sessionPageMode, isNull, reason: '全局双页不得被派生单页覆盖');
      expect(logic.readingMethod, reader.ReadingMethod.twoPage);
    });

    test('custom_* 设 6：settings 仍 6，readingMethod 等于全局（双页反向）', () {
      appdata.settings[9] = '6';
      reader.ComicReadingPage(
        _FixtureReadingData(
          sourceKey: 'custom_demo',
          comicType: ComicType.other,
          hasEp: true,
          eps: const {'1': 'a', '2': 'b'},
          chapters: 2,
        ),
        1,
        1,
      );
      final logic = StateController.find<reader.ComicReadingPageLogic>();
      expect(appdata.settings[9], '6');
      expect(logic.readingMethod, reader.ReadingMethod.twoPageReversed);
    });

    test('退出（dispose）后 settings[9] 仍为用户值', () {
      appdata.settings[9] = '5';
      reader.ComicReadingPage(
        _FixtureReadingData(
          sourceKey: 'Komiic',
          comicType: ComicType.other,
          hasEp: true,
          eps: const {'1': 'a', '2': 'b'},
          chapters: 2,
        ),
        1,
        1,
      );
      final logic = StateController.find<reader.ComicReadingPageLogic>();
      logic.clearPhotoViewControllers();
      logic.pageController.dispose();
      logic.scrollController.dispose();
      logic.focusNode.dispose();
      logic.dispose();
      expect(appdata.settings[9], '5');
      expect(StateController.findOrNull<reader.ComicReadingPageLogic>(), isNull);
    });
  });

  group('设置面板显示生效模式（无 logic 回退不崩）', () {
    testWidgets('Pixiv 会话（全局 5）副标题为「从左至右」', (tester) async {
      appdata.settings[9] = '5';
      reader.ComicReadingPage(
        _FixtureReadingData(
          sourceKey: 'pixiv',
          comicType: ComicType.pixiv,
          hasEp: false,
          eps: null,
        ),
        1,
        1,
      );
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: reader.ReadingSettings()),
      ));
      expect(find.text('从左至右'), findsWidgets);
    });

    testWidgets('Komiic 会话（全局 3）副标题为「从上至下」', (tester) async {
      appdata.settings[9] = '3';
      reader.ComicReadingPage(
        _FixtureReadingData(
          sourceKey: 'Komiic',
          comicType: ComicType.other,
          hasEp: true,
          eps: const {'1': 'a', '2': 'b'},
          chapters: 2,
        ),
        1,
        1,
      );
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: reader.ReadingSettings()),
      ));
      expect(find.text('从上至下'), findsWidgets);
    });

    testWidgets('无 logic 时 findOrNull 回退全局，不崩', (tester) async {
      appdata.settings[9] = '5';
      expect(StateController.findOrNull<reader.ComicReadingPageLogic>(), isNull);
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: reader.ReadingSettings()),
      ));
      expect(tester.takeException(), isNull);
      expect(find.text('双页'), findsWidgets);
    });
  });

  group('P2 「首页显示单张图片」落盘 implicitData', () {
    test('writeImplicitData 把 implicitData[1] 写入 prefs', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'implicitData': <String>['1;;', '0', '0', 'ua'],
      });
      appdata.implicitData[1] = '1';
      await appdata.writeImplicitData();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('implicitData')![1], '1');
      appdata.implicitData[1] = '0';
    });
  });
}
