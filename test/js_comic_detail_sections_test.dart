/// JS 源详情页新增区块的组件级契约测试。
///
/// 为什么测组件而不是测 `JsComicPage` 本体：页面需要一个已建引擎的
/// `JsSourceRuntime`，单元测试里起不了；而这轮新增的「分组章节」「作者/更新行」
/// 「标签分组（含平铺兜底）」「统计数字缩写」都是**纯展示**组件，输入是普通值，
/// 可以直接实例化。真正需要运行时的那层（序号如何映射回阅读器）在类的注释里
/// 写成了硬约束，并由这里的分组用例间接锁住：分组里给什么序号就回调什么序号。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/grouped_episode_list.dart';
import 'package:picakeep/components/js_comic_detail_sections.dart';

Widget _host(Widget child) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Padding(padding: const EdgeInsets.all(16), child: child),
        ),
      ),
    );

void main() {
  group('formatJsCount', () {
    test('一万以下原样输出', () {
      expect(formatJsCount(0), '0');
      expect(formatJsCount(9), '9');
      expect(formatJsCount(9999), '9999');
    });

    test('一万以上缩写成万，百万以上不保留小数', () {
      expect(formatJsCount(10000), '1.0万');
      expect(formatJsCount(12345), '1.2万');
      expect(formatJsCount(1234567), '123万');
    });

    test('负数按 0 处理（源给脏数据时不显示 -1）', () {
      expect(formatJsCount(-3), '0');
    });
  });

  group('JsUploaderRow', () {
    testWidgets('上传者 + 更新时间：上传者走 chip，时间走第一行', (tester) async {
      // 2026-12-12 起 uploader **不再占第一行**（对齐 venera：标题下只放
      // `subTitle` 作者，uploader 只在信息区 chip）。所以这里断言 chip 存在。
      await tester.pumpWidget(_host(const JsUploaderRow(
        uploader: '某某画师',
        updateTime: '2024-01-02',
      )));
      expect(find.text('上传者 某某画师'), findsOneWidget, reason: '上传者 chip');
      expect(find.text('2024-01-02'), findsOneWidget);
    });

    testWidgets('两项都为空时整块不渲染（不留空壳、不显示「未知」）',
        (tester) async {
      await tester.pumpWidget(_host(const JsUploaderRow(
        uploader: '   ',
        updateTime: null,
      )));
      expect(find.byType(Row), findsNothing);
      expect(find.textContaining('未知'), findsNothing);
      expect(find.textContaining('暂无'), findsNothing);
    });

    testWidgets('只有上传者 → 走 chip，不占第一行', (tester) async {
      // 对齐 venera：源只给 uploader（wnacg 就是这一态）时，标题下方不显示人名，
      // 上传者出现在信息区的 chip 里。
      await tester.pumpWidget(_host(const JsUploaderRow(uploader: '画师 A')));
      expect(find.text('上传者 画师 A'), findsOneWidget);
      expect(find.text('2024-01-02'), findsNothing);
      expect(find.byIcon(Icons.person_outline), findsNothing,
          reason: 'uploader 不再顶替第一行，person 图标不该出现');
    });
  });

  group('JsTagsSection', () {
    testWidgets('分组标签：每组一行，分类 chip 与标签 chip 都显示', (tester) async {
      await tester.pumpWidget(_host(JsTagsSection(
        tags: const {
          '作者': ['某画师'],
          '类型': ['中篇', '恋爱'],
        },
        onTagTap: (_, __) {},
      )));
      expect(find.text('作者'), findsOneWidget);
      expect(find.text('某画师'), findsOneWidget);
      expect(find.text('类型'), findsOneWidget);
      expect(find.text('中篇'), findsOneWidget);
      expect(find.text('恋爱'), findsOneWidget);
    });

    testWidgets('平铺兜底（空分类名）不画空分类 chip', (tester) async {
      await tester.pumpWidget(_host(JsTagsSection(
        tags: const {
          '': ['tag-a', 'tag-b'],
        },
        onTagTap: null,
      )));
      expect(find.text('tag-a'), findsOneWidget);
      expect(find.text('tag-b'), findsOneWidget);
      expect(find.text(''), findsNothing);
    });

    testWidgets('全空时整块不渲染', (tester) async {
      await tester.pumpWidget(_host(JsTagsSection(
        tags: const {'作者': <String>[]},
        onTagTap: (_, __) {},
      )));
      expect(find.byType(Wrap), findsNothing);
    });

    testWidgets('上传者在信息区末行（venera 的 Uploader 位置）', (tester) async {
      // 2026-12-12 用户定：上传者 chip 属于「信息」区，与页数/分类/标签同块；
      // 它不该出现在标题下方（那是 `buildInfoDetails` 的位置，只放作者）。
      await tester.pumpWidget(_host(JsTagsSection(
        tags: const {
          '類型': ['短篇'],
        },
        onTagTap: null,
        uploader: '飞鸟',
      )));
      expect(find.text('短篇'), findsOneWidget);
      expect(find.text('上传者 飞鸟'), findsOneWidget);
      expect(find.byKey(const ValueKey('js-uploader-chip')), findsOneWidget);
    });

    testWidgets('只有上传者、没有标签时也渲染（不整块吞掉）', (tester) async {
      await tester.pumpWidget(_host(const JsTagsSection(
        tags: {},
        onTagTap: null,
        uploader: '飞鸟',
      )));
      expect(find.text('上传者 飞鸟'), findsOneWidget);
    });

    testWidgets('上传者为空/空串时不画 chip', (tester) async {
      await tester.pumpWidget(_host(const JsTagsSection(
        tags: {},
        onTagTap: null,
        uploader: '   ',
      )));
      expect(find.byKey(const ValueKey('js-uploader-chip')), findsNothing);
    });

    testWidgets('点标签把原文与分类一起回调', (tester) async {
      String? tappedTag;
      String? tappedCategory;
      await tester.pumpWidget(_host(JsTagsSection(
        tags: const {
          '类型': ['恋爱'],
        },
        onTagTap: (tag, category) {
          tappedTag = tag;
          tappedCategory = category;
        },
      )));
      await tester.tap(find.text('恋爱'));
      await tester.pumpAndSettle();
      expect(tappedTag, '恋爱');
      expect(tappedCategory, '类型');
    });
  });

  group('GroupedEpisodeList', () {
    testWidgets('每组显示组名与该组条数，点击回调的是全局 1-based 序号',
        (tester) async {
      final tapped = <int>[];
      await tester.pumpWidget(_host(GroupedEpisodeList(
        groups: const [
          EpisodeGroup(name: '单话', episodes: [1, 2]),
          EpisodeGroup(name: '单行本', episodes: [3]),
        ],
        labelOf: (ep) => '第$ep话',
        onEpisodeTap: tapped.add,
      )));
      expect(find.text('单话'), findsOneWidget);
      expect(find.text('单行本'), findsOneWidget);
      // 组内第二条是全局第 2 话（不是组内第 2 条的话——这里组内也是 2，
      // 所以再用「单行本」的唯一一条验证全局序号）。
      await tester.tap(find.text('第3话'));
      await tester.pumpAndSettle();
      expect(tapped, <int>[3]);
    });

    testWidgets('大组默认折叠并可展开；小组不折叠', (tester) async {
      await tester.pumpWidget(_host(GroupedEpisodeList(
        groups: [
          EpisodeGroup(
            name: '单行本',
            episodes: List<int>.generate(45, (i) => i + 1),
          ),
          const EpisodeGroup(name: '番外篇', episodes: [46, 47]),
        ],
        labelOf: (ep) => '第$ep话',
        onEpisodeTap: (_) {},
        defaultCollapseCount: 20,
      )));
      // 折叠后大组只显示前 20 条 → 第 21 话不在树里。
      expect(find.text('第20话'), findsOneWidget);
      expect(find.text('第21话'), findsNothing);
      // 小组 2 条始终全部显示。
      expect(find.text('第47话'), findsOneWidget);
      expect(find.text('显示全部 (45)'), findsOneWidget);

      // 注意：200 条以内的小书在 800×600 的测试视口里展开后整页会超过视口高度，
      // 「显示全部」按钮可能落在视口外——`tap` 会 warnIfMissed。这里先滚到可见
      // 再点，模拟真实用户操作，也顺手验证了「按钮可滚动到」。
      final expandButton = find.text('显示全部 (45)');
      await tester.ensureVisible(expandButton);
      await tester.pumpAndSettle();
      await tester.tap(expandButton);
      await tester.pumpAndSettle();
      // 展开后第 21 话进入树中；它可能在视口外，所以用 `find.text(..., skipOffstage: false)`
      // 之外还要配合滚动，这里只断言「已展开」这一事实即可（按钮变成「收起」）。
      expect(find.text('收起'), findsOneWidget);
      expect(tester.widgetList(find.text('第21话', skipOffstage: false)),
          isNotEmpty);
    });

    testWidgets('组为空时整组不渲染（不出现只有标题的空组）', (tester) async {
      await tester.pumpWidget(_host(GroupedEpisodeList(
        groups: const [
          EpisodeGroup(name: '空组', episodes: []),
          EpisodeGroup(name: '有内容', episodes: [1]),
        ],
        labelOf: (ep) => '第$ep话',
        onEpisodeTap: (_) {},
      )));
      expect(find.text('空组'), findsNothing);
      expect(find.text('有内容'), findsOneWidget);
    });
  });

  group('JsContinueReadingBar', () {
    testWidgets('显示目标章节名并可点击', (tester) async {
      var taps = 0;
      await tester.pumpWidget(_host(JsContinueReadingBar(
        episodeNumber: 7,
        episodeName: '第七话：重逢',
        onTap: () => taps++,
      )));
      expect(find.textContaining('继续阅读'), findsOneWidget);
      expect(find.textContaining('第七话：重逢'), findsOneWidget);
      await tester.tap(find.textContaining('继续阅读'));
      await tester.pumpAndSettle();
      expect(taps, 1);
    });

    testWidgets('章节名为空时用序号兜底', (tester) async {
      await tester.pumpWidget(_host(JsContinueReadingBar(
        episodeNumber: 5,
        episodeName: '',
        onTap: () {},
      )));
      expect(find.textContaining('第 5 话'), findsOneWidget);
    });
  });
}
