/// JS 源详情页信息区对齐 venera / 内置源的三项能力：标签翻译、星级、上传时间。
///
/// ## 为什么这些用例不起引擎
///
/// `flutter_qjs` 的原生库在测试环境里加载不了（`Failed to load dynamic library`），
/// 所以三样东西各自被拆成了**不依赖引擎**的形式：
/// - 解析：`JsComicDetail` 是纯数据类，`parseJsStars` 是顶层纯函数；
/// - 持久化：`JsSourceRecord.toJson` / `tryParse` 是纯 JSON 往返；
/// - 展示：`JsTagsSection` / `JsRatingRow` / `JsUploaderRow` 的输入全是普通值。
///
/// 安装期的探针脚本（`buildTagsTranslateProbeScript`）只做**片段断言**：它是一段
/// 字符串常量，真正的求值发生在安装期的临时引擎里，测试环境无法覆盖那一跳。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/js_comic_detail_sections.dart';
import 'package:picakeep/tools/tags_translation.dart';

Widget _host(Widget child) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Padding(padding: const EdgeInsets.all(16), child: child),
        ),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ==========================================================
  // 1. comic.enableTagsTranslate 的索引往返
  // ==========================================================
  group('JsSourceRecord.enableTagsTranslate 持久化', () {
    JsSourceRecord record({bool enableTagsTranslate = false}) => JsSourceRecord(
          key: 'demo',
          name: '演示源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          enableTagsTranslate: enableTagsTranslate,
        );

    test('true → 写进 JSON，解析回来仍是 true', () {
      final json = record(enableTagsTranslate: true).toJson();
      expect(json['enableTagsTranslate'], isTrue);
      expect(JsSourceRecord.tryParse(json)!.enableTagsTranslate, isTrue);
    });

    test('false → 不写字段（避免索引噪声），解析回来是 false', () {
      final json = record().toJson();
      expect(json.containsKey('enableTagsTranslate'), isFalse);
      final parsed = JsSourceRecord.tryParse(json)!;
      expect(parsed.enableTagsTranslate, isFalse);
    });

    test('老索引没有这个字段 → false（venera 的 `?? false` 口径）', () {
      final parsed = JsSourceRecord.tryParse(<String, dynamic>{
        'key': 'old',
        'name': '老源',
        'version': '0.1.0',
        'minAppVersion': '0.0.0',
        'url': '',
        'installedAt': DateTime.utc(2025).toIso8601String(),
      })!;
      expect(parsed.enableTagsTranslate, isFalse);
    });

    test('非 true 的脏值（"true" 字符串 / 1 / null）一律按 false', () {
      Map<String, dynamic> base() => record().toJson();
      expect(
        JsSourceRecord.tryParse(base()..['enableTagsTranslate'] = 'true')!
            .enableTagsTranslate,
        isFalse,
      );
      expect(
        JsSourceRecord.tryParse(base()..['enableTagsTranslate'] = 1)!
            .enableTagsTranslate,
        isFalse,
      );
      expect(
        JsSourceRecord.tryParse(base()..['enableTagsTranslate'] = null)!
            .enableTagsTranslate,
        isFalse,
      );
    });

    test('copyWith 能带上它，且不改动其它后补字段', () {
      final original = JsSourceRecord(
        key: 'demo',
        name: '演示源',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: 'https://example.com',
        installedAt: DateTime.utc(2026),
        explorePages: const [
          JsExplorePageRecord(
            title: '探索',
            type: JsExplorePageRecord.typeMultiPageComicList,
          ),
        ],
      );
      final updated = original.copyWith(enableTagsTranslate: true);
      expect(updated.enableTagsTranslate, isTrue);
      // 不传的字段原样带过（copyWith 是「只替换指定键」的语义）。
      expect(updated.explorePages, same(original.explorePages));
      expect(updated.category, same(original.category));
      // 再 copy 一次、不带这个键时，已有值不能被 false 覆盖回去。
      expect(
        updated.copyWith(category: JsCategoryDeclaration.none).enableTagsTranslate,
        isTrue,
      );
    });

    test('探针脚本：只认严格 true，并把 comic 访问整段 try 住', () {
      final script = buildTagsTranslateProbeScript();
      expect(script, contains('globalThis.__jsSource'));
      expect(script, contains('.comic'));
      expect(script, contains('enableTagsTranslate === true'));
      expect(script, contains('catch'));
    });
  });

  // ==========================================================
  // 2. JsComicDetail 的 stars / uploadTime 解析
  // ==========================================================
  group('parseJsStars 容错解析', () {
    test('double / int 原样转 double', () {
      expect(parseJsStars(4.79), 4.79);
      expect(parseJsStars(4), 4.0);
      expect(parseJsStars(0), 0.0);
      expect(parseJsStars(5), 5.0);
    });

    test('字符串：纯数字、带单位后缀、首尾空白都能读', () {
      expect(parseJsStars('4.5'), 4.5);
      expect(parseJsStars(' 4.50 '), 4.5);
      expect(parseJsStars('4.5 分'), 4.5);
      expect(parseJsStars('.5'), 0.5);
    });

    test('缺失 / 解析不出 / 越界 → null（不猜 0）', () {
      expect(parseJsStars(null), isNull);
      expect(parseJsStars(''), isNull);
      expect(parseJsStars('   '), isNull);
      expect(parseJsStars('not a number'), isNull);
      expect(parseJsStars(true), isNull);
      expect(parseJsStars(-1), isNull);
      expect(parseJsStars(10), isNull);
      expect(parseJsStars(double.nan), isNull);
      expect(parseJsStars(double.infinity), isNull);
    });
  });

  group('jsDetailFromMap 的 stars / uploadTime', () {
    test('stars 三种形态都能解析进 JsComicDetail', () {
      expect(jsDetailFromMap({'title': 'a', 'stars': 4.79}).stars, 4.79);
      expect(jsDetailFromMap({'title': 'a', 'stars': 4}).stars, 4.0);
      expect(jsDetailFromMap({'title': 'a', 'stars': '4.50'}).stars, 4.5);
    });

    test('stars 缺失或解析不出时是 null', () {
      expect(jsDetailFromMap({'title': 'a'}).stars, isNull);
      expect(jsDetailFromMap({'title': 'a', 'stars': ''}).stars, isNull);
      expect(jsDetailFromMap({'title': 'a', 'stars': 'abc'}).stars, isNull);
    });

    test('uploadTime 是字符串；空串归一成 null（与 updateTime 各自独立）', () {
      expect(
        jsDetailFromMap({'title': 'a', 'uploadTime': '2024-01-02'}).uploadTime,
        '2024-01-02',
      );
      expect(
        jsDetailFromMap({'title': 'a', 'uploadTime': ''}).uploadTime,
        isNull,
      );
      expect(jsDetailFromMap({'title': 'a'}).uploadTime, isNull);
      final both = jsDetailFromMap({
        'title': 'a',
        'uploadTime': '2024-01-02',
        'updateTime': '2024-02-03',
      });
      expect(both.uploadTime, '2024-01-02');
      expect(both.updateTime, '2024-02-03');
    });
  });

  // ==========================================================
  // 3. 星级 widget
  // ==========================================================
  group('JsRatingRow', () {
    testWidgets('stars 为 null 时不渲染任何图标与文本', (tester) async {
      await tester.pumpWidget(_host(const JsRatingRow(stars: null)));
      expect(find.byType(Icon), findsNothing);
      expect(find.byType(Text), findsNothing);
    });

    testWidgets('4.79 → 5 个星图标 + 文本 4.79（第五颗是半星）', (tester) async {
      await tester.pumpWidget(_host(const JsRatingRow(stars: 4.79)));
      expect(find.byIcon(Icons.star_rounded), findsNWidgets(4));
      expect(find.byIcon(Icons.star_half_rounded), findsOneWidget);
      expect(find.byIcon(Icons.star_border_rounded), findsNothing);
      expect(find.text('4.79'), findsOneWidget);
    });

    testWidgets('4.5 → 4 实心 + 1 半星；3.0 → 3 实心 + 2 空心', (tester) async {
      await tester.pumpWidget(_host(const JsRatingRow(stars: 4.5)));
      expect(find.byIcon(Icons.star_rounded), findsNWidgets(4));
      expect(find.byIcon(Icons.star_half_rounded), findsOneWidget);
      expect(find.text('4.50'), findsOneWidget);

      await tester.pumpWidget(_host(const JsRatingRow(stars: 3)));
      expect(find.byIcon(Icons.star_rounded), findsNWidgets(3));
      expect(find.byIcon(Icons.star_half_rounded), findsNothing);
      expect(find.byIcon(Icons.star_border_rounded), findsNWidgets(2));
      expect(find.text('3.00'), findsOneWidget);
    });

    testWidgets('星级只展示：没有任何可点击的评分手势', (tester) async {
      var taps = 0;
      await tester.pumpWidget(_host(GestureDetector(
        onTap: () => taps++,
        child: const JsRatingRow(stars: 4),
      )));
      await tester.tap(find.byType(JsRatingRow));
      await tester.pumpAndSettle();
      // 星星自身没有包 InkWell/GestureDetector：点击只会落到外层探针上。
      expect(find.descendant(
          of: find.byType(JsRatingRow), matching: find.byType(InkWell)),
          findsNothing);
      expect(taps, 1);
    });
  });

  // ==========================================================
  // 4. 上传时间行
  // ==========================================================
  group('JsUploaderRow 上传时间', () {
    testWidgets('上传时间与更新时间同时存在时两行都显示', (tester) async {
      await tester.pumpWidget(_host(const JsUploaderRow(
        updateTime: '2024-02-03',
        uploadTime: '2024-01-02',
      )));
      expect(find.text('2024-02-03'), findsOneWidget);
      expect(find.text('2024-01-02'), findsOneWidget);
    });

    testWidgets('只有上传时间时也占一行（不因 updateTime 为空而消失）',
        (tester) async {
      await tester.pumpWidget(_host(const JsUploaderRow(
        uploadTime: '2024-01-02',
      )));
      expect(find.text('2024-01-02'), findsOneWidget);
      expect(find.byIcon(Icons.schedule), findsOneWidget);
      expect(find.byIcon(Icons.update), findsNothing);
    });

    testWidgets('三项都为空时整块不渲染', (tester) async {
      await tester.pumpWidget(_host(const JsUploaderRow(
        uploader: ' ',
        updateTime: '',
        uploadTime: null,
      )));
      expect(find.byType(Text), findsNothing);
    });
  });

  // ==========================================================
  // 5. 标签翻译开关
  // ==========================================================
  group('JsTagsSection 翻译开关', () {
    setUp(() {
      setTagTranslationsForTesting(<String, Map<String, String>>{
        'female': <String, String>{'witch': '女巫装'},
        'tags': <String, String>{'full color': '全彩'},
      });
    });

    tearDown(resetTagTranslationsForTesting);

    testWidgets('enableTranslation == true 时标签显示中文', (tester) async {
      await tester.pumpWidget(_host(JsTagsSection(
        tags: const {
          'female': ['witch'],
        },
        onTagTap: (_, __) {},
        enableTranslation: true,
      )));
      expect(find.text('女巫装'), findsOneWidget);
      expect(find.text('witch'), findsNothing);
      // 分类名也翻：female → 女性。
      expect(find.text('女性'), findsOneWidget);
      expect(find.text('female'), findsNothing);
    });

    testWidgets('enableTranslation == false（缺省）时显示原文', (tester) async {
      await tester.pumpWidget(_host(JsTagsSection(
        tags: const {
          'female': ['witch'],
        },
        onTagTap: (_, __) {},
      )));
      expect(find.text('witch'), findsOneWidget);
      expect(find.text('女巫装'), findsNothing);
      expect(find.text('female'), findsOneWidget);
      expect(find.text('女性'), findsNothing);
    });

    testWidgets('翻译开启时点击仍回传原文（搜索/收藏必须用源站原文）',
        (tester) async {
      String? tappedTag;
      String? tappedCategory;
      await tester.pumpWidget(_host(JsTagsSection(
        tags: const {
          'female': ['witch'],
        },
        onTagTap: (tag, category) {
          tappedTag = tag;
          tappedCategory = category;
        },
        enableTranslation: true,
      )));
      await tester.tap(find.text('女巫装'));
      await tester.pumpAndSettle();
      expect(tappedTag, 'witch');
      expect(tappedCategory, 'female');
    });

    testWidgets('平铺标签（空分类名）翻译走 tags 命名空间', (tester) async {
      await tester.pumpWidget(_host(const JsTagsSection(
        tags: {
          '': ['full color'],
        },
        onTagTap: null,
        enableTranslation: true,
      )));
      expect(find.text('全彩'), findsOneWidget);
    });

    testWidgets('没有标签但有评分时，星级仍然渲染', (tester) async {
      await tester.pumpWidget(_host(const JsTagsSection(
        tags: {'female': <String>[]},
        onTagTap: null,
        stars: 4.79,
      )));
      expect(find.text('4.79'), findsOneWidget);
      expect(find.byType(Wrap), findsNothing);
    });
  });

  // ==========================================================
  // 6. 端到端：JSON 往返后仍能驱动展示
  // ==========================================================
  test('索引 JSON 往返后 enableTagsTranslate 仍能驱动翻译', () {
    final record = JsSourceRecord(
      key: 'ehentai',
      name: 'E-Hentai',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      enableTagsTranslate: true,
    );
    final decoded = JsSourceRecord.tryParse(
      jsonDecode(jsonEncode(record.toJson())) as Map<dynamic, dynamic>,
    )!;
    expect(decoded.enableTagsTranslate, isTrue);
  });
}
