// 分享清单广场 · 只读 QA 测试（模型可见性 / R18 关闭规则 / 无障碍 / 暗色 /
// 减弱动效 / 纯黑主题 / 长标题截断 / 侧栏手势与返回 / 详情条目展开）。
//
// 纯测试文件：不改设计主稿、不启动 runner、不构建 APK。与 smoke test 互补，
// 聚焦「规则、可访问性、主题、手势边界」，不重复主交互流程。
//
// R1 改版后的结构：顶栏 48 内是 `[目录+广场]` / 紧凑分段 / 「我的清单」/ 更多；
// 卡片只做摘要（整卡进详情，无展开内页）；详情条目复用已下载详细档观感、
// 默认折叠、点整行或行尾 chevron 展开；底栏在 body Stack 内。
//
// 侧栏内容（task-8 从「清单索引」改为「我的收藏清单 + 最近看过 + 广场说明」）
// 仍在改，本文件只断言侧栏的开关 / 手势 / 返回优先 / 宽度，不对索引内容断言。
library;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'models.dart';
import 'mock_data.dart';
import 'pages/list_detail_page.dart';
import 'pages/plaza_page.dart';
import 'preview.dart';
import 'preview_controller.dart';
import 'tokens.dart';
import 'widgets/cover_art.dart';
import 'widgets/plaza_bottom_bar.dart';
import 'widgets/share_list_card.dart';

const ValueKey<String> _titleKey = ValueKey<String>('plaza-title');
const ValueKey<String> _skeletonCardKey = ValueKey<String>(
  'plaza-skeleton-card',
);
const ValueKey<String> _drawerKey = ValueKey<String>('plaza-drawer');
const ValueKey<String> _scrimKey = ValueKey<String>('plaza-drawer-scrim');

Finder _feed(String feedKey, {bool skipOffstage = true}) =>
    find.byKey(ValueKey<String>(feedKey), skipOffstage: skipOffstage);

Finder _inFeed(String feedKey, Finder matching) =>
    find.descendant(of: _feed(feedKey), matching: matching);

Finder _feedScrollable(String feedKey) =>
    find.descendant(of: _feed(feedKey), matching: find.byType(Scrollable));

Finder _card(String feedName, String id, {bool skipOffstage = true}) =>
    find.byKey(
      ValueKey<String>('share-card-$feedName-$id'),
      skipOffstage: skipOffstage,
    );

Finder _countBadge(String listId) =>
    find.byKey(ValueKey<String>('share-card-count-$listId'));

Finder _detailItem(int index) =>
    find.byKey(ValueKey<String>('detail-item-$index'));

const ValueKey<String> _sheetKey = ValueKey<String>('detail-item-sheet');
const ValueKey<String> _sheetXKey = ValueKey<String>('detail-item-sheet-x');
const ValueKey<String> _sheetViewDetailKey = ValueKey<String>(
  'detail-item-sheet-view-detail',
);
const ValueKey<String> _sheetReadKey = ValueKey<String>(
  'detail-item-sheet-read',
);
const ValueKey<String> _sheetEditKey = ValueKey<String>('detail-item-sheet-edit');
const ValueKey<String> _sheetTitleKey = ValueKey<String>(
  'detail-item-sheet-title',
);
const ValueKey<String> _sheetSourceTagsKey = ValueKey<String>(
  'detail-item-sheet-source-tags',
);
const ValueKey<String> _sheetCustomLabelsKey = ValueKey<String>(
  'detail-item-sheet-custom-labels',
);
const ValueKey<String> _sheetNoteKey = ValueKey<String>(
  'detail-item-sheet-note',
);
const ValueKey<String> _tagExpandKey = ValueKey<String>(
  'detail-item-tag-expand',
);

Finder _sheet() => find.byKey(_sheetKey);

Finder _customLabelsLine(int index) =>
    find.byKey(ValueKey<String>('detail-item-custom-labels-$index'));

Finder _customMore(int index) =>
    find.byKey(ValueKey<String>('detail-item-custom-more-$index'));

/// 详情页列表的 Scrollable（限定在 ListDetailPage 子树内）。
Finder _detailScrollable() => find
    .descendant(
      of: find.byType(ListDetailPage),
      matching: find.byType(Scrollable),
    )
    .first;

/// 打开某条目的详情 sheet（整卡点击）。先把详情列表拉回顶部，再向下滚到目标条目，
/// 避免目标在当前滚动位置上方时 scrollUntilVisible 方向相反、白跑 50 次拖动。
Future<void> _openItemSheet(WidgetTester tester, int index) async {
  final ScrollableState state = tester.state<ScrollableState>(
    _detailScrollable(),
  );
  if (state.position.pixels != 0) {
    state.position.jumpTo(0);
    await tester.pumpAndSettle();
  }
  await tester.scrollUntilVisible(
    _detailItem(index),
    200,
    scrollable: _detailScrollable(),
  );
  await tester.pumpAndSettle();
  await tester.tap(_detailItem(index));
  await tester.pumpAndSettle();
  expect(_sheet(), findsOneWidget, reason: '点整卡应打开详情 sheet');
}

/// 用 X 关掉 sheet。
Future<void> _closeSheetByX(WidgetTester tester) async {
  await tester.tap(find.byKey(_sheetXKey));
  await tester.pumpAndSettle();
  expect(_sheet(), findsNothing);
}

double _scrollOffset(WidgetTester tester, Finder scrollable) =>
    tester.state<ScrollableState>(scrollable).position.pixels;

Future<void> _openDrawer(WidgetTester tester) async {
  await tester.tap(find.byKey(_titleKey));
  await tester.pumpAndSettle();
  expect(find.byKey(_drawerKey), findsOneWidget);
}

Future<void> _closeDrawer(WidgetTester tester) async {
  await tester.tap(find.byKey(_scrimKey));
  await tester.pumpAndSettle();
  expect(find.byKey(_drawerKey), findsNothing);
}

Future<void> _setViewport(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _openPreview(WidgetTester tester) async {
  await tester.longPress(find.byKey(_titleKey));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  expect(find.text('预览控制'), findsOneWidget);
}

Future<void> _closePreview(WidgetTester tester) async {
  // 预览控制面板的「页面状态」已改成紧凑换行（5 项不再各占一行），360/320 窄屏
  // 上「完成」也在首屏内可直接点，不需要滚面板（深色用例里有显式断言）。
  await tester.tap(find.text('完成'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

double _contrast(Color a, Color b) {
  final double la = a.computeLuminance();
  final double lb = b.computeLuminance();
  final double lighter = la > lb ? la : lb;
  final double darker = la > lb ? lb : la;
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  group('模型可见性规则（全年龄不泄露）', () {
    test('全年龄档 7 份、不含仅 R18 清单；R18 档 10 份全量', () {
      final List<ShareList> allAges = SharePlazaMock.visibleOn(
        ShareShelf.allAges,
      );
      final List<ShareList> r18 = SharePlazaMock.visibleOn(ShareShelf.r18);

      expect(allAges.length, 7, reason: '5 份全年龄 + 2 份混合（筛掉 R18 条目）');
      expect(r18.length, SharePlazaMock.lists.length);
      expect(
        allAges.where((ShareList l) => l.type == ShareListType.matureOnly),
        isEmpty,
        reason: '仅 R18 清单不得出现在全年龄档',
      );
      expect(
        r18.where((ShareList l) => l.type == ShareListType.matureOnly).length,
        3,
      );
      expect(
        r18.where((ShareList l) => l.type == ShareListType.mixed).length,
        2,
      );
      expect(
        allAges
            .where((ShareList l) => l.type == ShareListType.mixed)
            .map((ShareList l) => l.id),
        containsAll(<String>['late-night-pages', 'goodbye-letters']),
      );

      final Set<String> allAgesIds = allAges.map((ShareList l) => l.id).toSet();
      for (final ShareList list in SharePlazaMock.lists) {
        if (list.type == ShareListType.matureOnly) {
          expect(allAgesIds.contains(list.id), isFalse, reason: list.id);
          expect(list.isVisibleOn(ShareShelf.allAges), isFalse);
          expect(list.isVisibleOn(ShareShelf.r18), isTrue);
        }
      }
    });

    test('逐份清单：全年龄档只返回 safe 条目且计数一致；R18 档返回全部', () {
      for (final ShareList list in SharePlazaMock.lists) {
        final List<ShareItem> safeItems = list.visibleItems(ShareShelf.allAges);
        expect(
          safeItems.every((ShareItem item) => item.safe),
          isTrue,
          reason: '${list.id} 全年龄档只能取到 safe 条目',
        );
        expect(safeItems.length, list.safeCount, reason: list.id);
        expect(
          list.visibleCount(ShareShelf.allAges),
          list.safeCount,
          reason: list.id,
        );
        expect(
          list.visibleCount(ShareShelf.r18),
          list.totalCount,
          reason: list.id,
        );
        expect(
          list.visibleItems(ShareShelf.r18).length,
          list.totalCount,
          reason: list.id,
        );
        // 全年龄档返回的条目集合 == 数据里 safe 的条目集合（不夹带 R18 条目）。
        expect(
          safeItems.map((ShareItem i) => i.title).toSet(),
          list.items
              .where((ShareItem i) => i.safe)
              .map((ShareItem i) => i.title)
              .toSet(),
          reason: list.id,
        );
      }

      // 混合清单：全年龄档自动筛选并说明；R18 档全显并标「含 R18 条目」。
      for (final ShareList mixed in SharePlazaMock.lists.where(
        (ShareList l) => l.type == ShareListType.mixed,
      )) {
        expect(mixed.totalCount, greaterThan(mixed.safeCount));
        expect(mixed.isFilteredOn(ShareShelf.allAges), isTrue);
        expect(mixed.isFilteredOn(ShareShelf.r18), isFalse);
        expect(mixed.needsFilterNote(ShareShelf.allAges), isTrue);
        expect(mixed.needsFilterNote(ShareShelf.r18), isFalse);
        expect(mixed.badgeLabel(ShareShelf.allAges), '已筛选');
        expect(mixed.badgeLabel(ShareShelf.r18), '含 R18 条目');
        // 全年龄档的徽标文案不得含「R18」或隐藏数量。
        expect(mixed.badgeLabel(ShareShelf.allAges).contains('R18'), isFalse);
      }

      for (final ShareList pure in SharePlazaMock.lists.where(
        (ShareList l) => l.type == ShareListType.allAges,
      )) {
        expect(pure.badgeLabel(ShareShelf.allAges), '全年龄');
        expect(pure.badgeLabel(ShareShelf.r18), '全年龄');
      }
      for (final ShareList mature in SharePlazaMock.lists.where(
        (ShareList l) => l.type == ShareListType.matureOnly,
      )) {
        expect(mature.badgeLabel(ShareShelf.r18), 'R18');
      }

      // 全年龄档会展示的条目名，与任何 safe=false 的 R18 条目名无交集。
      final Set<String> r18Titles = SharePlazaMock.lists
          .expand((ShareList l) => l.items)
          .where((ShareItem i) => !i.safe)
          .map((ShareItem i) => i.title)
          .toSet();
      final Set<String> allAgesVisibleTitles = SharePlazaMock.visibleOn(
        ShareShelf.allAges,
      ).expand((ShareList l) => l.visibleItems(ShareShelf.allAges)).map(
            (ShareItem i) => i.title,
          ).toSet();
      expect(allAgesVisibleTitles.intersection(r18Titles), isEmpty);
    });
  });

  group('PreviewController：R18 关闭/恢复的状态规则', () {
    test('关闭后只剩全年龄、立即退出 R18 且不能选 R18；重开不自动跳 R18', () {
      final PreviewController controller = PreviewController();
      addTearDown(controller.dispose);

      expect(controller.r18Enabled, isTrue, reason: '预览默认开 R18 是为了展示两档');
      expect(controller.requestedShelves, <ShareShelf>[
        ShareShelf.allAges,
        ShareShelf.r18,
      ]);

      controller.setShelf(ShareShelf.r18);
      expect(controller.shelf, ShareShelf.r18);

      controller.setR18Enabled(false);
      expect(controller.r18Enabled, isFalse);
      expect(
        controller.shelf,
        ShareShelf.allAges,
        reason: '关闭 R18 时同一帧退出 R18 档',
      );
      expect(controller.requestedShelves, <ShareShelf>[ShareShelf.allAges]);

      controller.setShelf(ShareShelf.r18);
      expect(controller.shelf, ShareShelf.allAges, reason: 'R18 关闭时选 R18 无效');

      controller.setR18Enabled(true);
      expect(controller.shelf, ShareShelf.allAges, reason: '重开不自动跳回 R18');
      expect(controller.requestedShelves, <ShareShelf>[
        ShareShelf.allAges,
        ShareShelf.r18,
      ]);
    });

    test('resetDemoData：回全年龄+有内容、resetEpoch 自增；保留 R18 开关与主题', () {
      final PreviewController controller = PreviewController();
      addTearDown(controller.dispose);

      controller.setR18Enabled(false);
      controller.setDark(true);
      controller.setFeedStatus(PlazaFeedStatus.error);
      final int epoch = controller.resetEpoch;

      controller.resetDemoData();
      expect(controller.feedStatus, PlazaFeedStatus.content);
      expect(controller.shelf, ShareShelf.allAges);
      expect(controller.r18Enabled, isFalse, reason: 'R18 开关属于预览设置，保持原样');
      expect(controller.dark, isTrue, reason: '主题属于预览设置，保持原样');
      expect(controller.resetEpoch, epoch + 1);
    });
  });

  testWidgets(
    '全年龄档隐私：卡片摘要、详情逐条展开与语义标签都不出现 R18 条目/隐藏数量/封面',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      // 注意：SemanticsHandle 要在测试体结束前显式 dispose（addTearDown 晚于
      // flutter_test 的「SemanticsHandle 未释放」校验，会误报）。
      final SemanticsHandle handle = tester.ensureSemantics();
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      const List<String> r18OnlyListTitles = <String>[
        '深夜放映室：五部成人向短片',
        '晚班车第七节车厢', // 同时是仅 R18 清单标题与 R18 条目名
        '给失眠的人：午夜以后的八篇',
      ];
      const List<String> r18ItemTitles = <String>[
        '月亮背面',
        '晚班车第七节车厢',
        '雨停之前别回去',
        '最后一班渡轮',
        '落日之后才开门的书店',
        '午夜便利店',
        '月色不合时宜',
        '与你无关的雨',
        '深夜的借阅卡',
        '在深夜重新认识你',
      ];

      // ── 首屏：混合清单卡片摘要只报 3 条（safeCount），不报 6 条；无 R18 文字/语义。
      expect(find.text('雨天适合重读的六本旧书'), findsOneWidget);
      expect(
        find.bySemanticsLabel('只适合在深夜看的几本，夜航船 的清单，共 3 条'),
        findsOneWidget,
        reason: '混合清单卡片语义标签的条数应是全年龄可见的 3 条',
      );
      expect(
        find.bySemanticsLabel(RegExp('只适合在深夜看的几本.*6 条')),
        findsNothing,
      );
      for (final String title in r18ItemTitles) {
        expect(
          find.text(title),
          findsNothing,
          reason: '全年龄档不应出现 R18 条目文字：$title',
        );
        expect(
          find.bySemanticsLabel(RegExp(RegExp.escape(title))),
          findsNothing,
          reason: '全年龄档不应出现 R18 条目语义：$title',
        );
      }
      for (final String title in r18OnlyListTitles) {
        expect(
          find.text(title),
          findsNothing,
          reason: '全年龄档不应出现仅 R18 清单：$title',
        );
        expect(find.bySemanticsLabel(RegExp(RegExp.escape(title))), findsNothing);
      }
      expect(find.text('含 R18 条目'), findsNothing);
      expect(_inFeed('feed-allAges', find.textContaining('R18')), findsNothing);
      expect(_inFeed('feed-allAges', find.textContaining('成人向')), findsNothing);

      final Finder mixedCard = _card('allAges', 'late-night-pages');
      expect(_countBadge('late-night-pages'), findsOneWidget);
      expect(
        find.descendant(
          of: _countBadge('late-night-pages'),
          matching: find.text('3 条'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: mixedCard, matching: find.text('已筛选')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: mixedCard, matching: find.textContaining('6 条')),
        findsNothing,
        reason: '混合清单卡片不得露出被隐藏的 3 条数量',
      );
      expect(
        find.descendant(of: mixedCard, matching: find.textContaining('查看全部')),
        findsNothing,
      );
      // 卡片不再内联任何条目标题（旧版「展开内页」已移除，条目只在详情里）。
      for (final String safeTitle in <String>['雨夜慢车', '星星落下的夜晚', '旧唱片店']) {
        expect(
          find.descendant(of: mixedCard, matching: find.text(safeTitle)),
          findsNothing,
          reason: '卡片只做摘要，不应内联条目：$safeTitle',
        );
      }

      // ── 第二张混合清单（关于告别，我想推荐这些）：全年龄档同样只报 3 条。
      final Finder goodbyeCard = _card('allAges', 'goodbye-letters');
      await tester.scrollUntilVisible(
        goodbyeCard,
        400,
        scrollable: _feedScrollable('feed-allAges'),
      );
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel('关于告别，我想推荐这些，晚风收件箱 的清单，共 3 条'),
        findsOneWidget,
      );
      expect(_countBadge('goodbye-letters'), findsOneWidget);
      expect(
        find.descendant(
          of: _countBadge('goodbye-letters'),
          matching: find.text('3 条'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: goodbyeCard, matching: find.text('已筛选')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: goodbyeCard, matching: find.textContaining('5 条')),
        findsNothing,
        reason: '混合清单卡片不得露出 R18 档的 5 条',
      );
      expect(
        find.descendant(of: goodbyeCard, matching: find.text('雨停之前别回去')),
        findsNothing,
      );
      expect(
        find.descendant(of: goodbyeCard, matching: find.text('最后一班渡轮')),
        findsNothing,
      );

      // ── 回混合清单进详情：Hero 合并语义只含 3 条 safe 的封面叠片；逐条展开仍不泄露。
      await tester.scrollUntilVisible(
        mixedCard,
        -300,
        scrollable: _feedScrollable('feed-allAges'),
      );
      await tester.pumpAndSettle();
      await tester.tap(mixedCard);
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
      expect(find.text('本档 3 条'), findsOneWidget);
      expect(find.textContaining('6 条'), findsNothing);
      expect(find.textContaining('R18'), findsNothing);
      expect(find.textContaining('成人向'), findsNothing);
      // 详情页整张 Hero 卡片被合并成一个语义节点（ListView 子项的 IndexedSemantics），
      // 其 label 里包含封面叠片的默认语义。它只应列出 3 条安全条目。
      final Finder heroSemantics = find.bySemanticsLabel(
        RegExp('封面叠片：雨夜慢车、星星落下的夜晚、旧唱片店'),
      );
      expect(
        heroSemantics,
        findsOneWidget,
        reason: '详情页封面叠片的语义标签只能来自全年龄档可见的 safe 条目',
      );
      final String heroLabel = tester.getSemantics(heroSemantics).label;
      expect(heroLabel.contains('6 条'), isFalse, reason: '详情页不得露出被隐藏的 6 条');
      expect(heroLabel.contains('含 R18'), isFalse);
      // hero footer 已移除：条数只在 _SectionHeader（「本档 3 条」）；hero 语义里
      // 仍在标签 Wrap 第一颗的档位徽标「档位：已筛选」。
      expect(heroLabel.contains('档位：已筛选'), isTrue);

      // 逐条开 sheet：3 条安全条目；每条 sheet 都只展示 safe 内容；第 4 条不构建
      // （旧 mock 注释的「4 条」是错的，实际 safe=3）。
      for (int i = 0; i < 3; i++) {
        await _openItemSheet(tester, i);
        expect(find.textContaining('成人向'), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(_sheetSourceTagsKey),
            matching: find.text('全年龄'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(_sheetNoteKey),
          i == 0 || i == 2 ? findsOneWidget : findsNothing,
          reason: '第 ${i + 1} 条备注区应按数据出现/隐藏',
        );
        await _closeSheetByX(tester);
      }
      expect(
        find.byKey(
          const ValueKey<String>('detail-item-3'),
          skipOffstage: false,
        ),
        findsNothing,
        reason: '全年龄档混合清单只有 3 条 safe 条目',
      );
      for (final String title in r18ItemTitles) {
        // 用默认 Finder（跳过 offstage）：skipOffstage:false 会连广场路由里
        // 隐藏的 R18 feed 一起遍历（IndexedStack 子级仍构建），那是另一档的
        // 常驻内容，不是本详情页渲染出来的东西。
        expect(
          find.text(title),
          findsNothing,
          reason: '全年龄档详情页不应渲染 R18 条目：$title',
        );
        expect(find.bySemanticsLabel(RegExp(RegExp.escape(title))), findsNothing);
      }
      expect(find.textContaining('成人向'), findsNothing);
      expect(find.textContaining('含 R18'), findsNothing);
      expect(find.textContaining('6 条'), findsNothing);
      handle.dispose();
    },
  );

  testWidgets(
    '深色 320/360/390：首屏、滚到底、进详情展开条目均不溢出；对比度/tap target guideline 通过',
    (WidgetTester tester) async {
      for (final Size size in const <Size>[
        Size(390, 844),
        Size(360, 800),
        Size(320, 800),
      ]) {
        await _setViewport(tester, size);
        await tester.pumpWidget(
          SharePlazaPreviewApp(key: ValueKey<Size>(size)),
        );
        await tester.pumpAndSettle();
        await _openPreview(tester);
        // 预览面板回归：「页面状态」紧凑换行后，360×800 / 320×800 下「完成」按钮
        // 也在首屏内、无需滚动面板。
        final Rect doneRect = tester.getRect(
          find.ancestor(
            of: find.text('完成'),
            matching: find.byWidgetPredicate((Widget w) => w is FilledButton),
          ),
        );
        expect(
          doneRect.bottom,
          lessThanOrEqualTo(size.height),
          reason: '$size 预览控制「完成」应在首屏内（不需滚动面板）',
        );
        expect(doneRect.top, greaterThanOrEqualTo(0));
        await tester.tap(
          find.byKey(const ValueKey<String>('preview-theme-dark')),
        );
        await tester.pumpAndSettle();
        await _closePreview(tester);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull, reason: '深色首屏 $size 有布局异常');
        expect(
          Theme.of(tester.element(find.byType(Scaffold).first)).brightness,
          Brightness.dark,
        );
        expect(
          _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
          findsOneWidget,
          reason: '深色 $size 首张清单应可见',
        );

        final Finder scrollable = _feedScrollable('feed-allAges');
        await tester.scrollUntilVisible(
          _card('allAges', 'train-stories'),
          400,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '深色滚到底 $size 有布局异常');

        await tester.scrollUntilVisible(
          _card('allAges', 'late-night-pages'),
          -300,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();
        await tester.tap(_card('allAges', 'late-night-pages'));
        await tester.pumpAndSettle();
        expect(find.text('清单详情'), findsOneWidget);
        expect(find.text('本档仅展示全年龄条目，已为你自动筛选。'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: '深色详情 $size 有布局异常');

        await tester.scrollUntilVisible(
          _detailItem(0),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(_detailItem(0));
        await tester.pumpAndSettle();
        expect(_sheet(), findsOneWidget);
        expect(tester.takeException(), isNull, reason: '深色详情 sheet $size 有布局异常');
        await _closeSheetByX(tester);
        await tester.tap(find.byTooltip('返回广场'));
        await tester.pumpAndSettle();
        expect(find.text('广场'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 320 / 360 / 390 各尺寸的对比度 & 点击区 guideline（深色）。
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));

        // 切回浅色再跑一遍：用户指定色板两主题同色，浅色 320/360/390 也要过。
        await _openPreview(tester);
        await tester.tap(
          find.byKey(const ValueKey<String>('preview-theme-light')),
        );
        await tester.pumpAndSettle();
        await _closePreview(tester);
        await tester.pumpAndSettle();
        expect(
          Theme.of(tester.element(find.byType(Scaffold).first)).brightness,
          Brightness.light,
        );
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      }
    },
  );

  group('颜色对比度（ColorScheme 语义对，WCAG 2.1 AA：正文/小字 >= 4.5:1）', () {
    for (final Brightness brightness in Brightness.values) {
      test(brightness.name, () {
        final ColorScheme cs = buildSharePlazaTheme(brightness).colorScheme;
        final List<(String, Color, Color)> pairs = <(String, Color, Color)>[
          ('onSurface on surface', cs.onSurface, cs.surface),
          ('onSurfaceVariant on surface', cs.onSurfaceVariant, cs.surface),
          ('onSurface on surfaceContainer', cs.onSurface, cs.surfaceContainer),
          (
            'onSurfaceVariant on surfaceContainer',
            cs.onSurfaceVariant,
            cs.surfaceContainer,
          ),
          (
            'onSurface on surfaceContainerHigh',
            cs.onSurface,
            cs.surfaceContainerHigh,
          ),
          (
            'onSurfaceVariant on surfaceContainerHigh',
            cs.onSurfaceVariant,
            cs.surfaceContainerHigh,
          ),
          (
            'onSurfaceVariant on surfaceContainerHighest',
            cs.onSurfaceVariant,
            cs.surfaceContainerHighest,
          ),
          (
            'onSurface on surfaceContainerLowest',
            cs.onSurface,
            cs.surfaceContainerLowest,
          ),
          ('primary on surface', cs.primary, cs.surface),
          ('primary on surfaceContainer', cs.primary, cs.surfaceContainer),
          ('onPrimary on primary', cs.onPrimary, cs.primary),
          (
            'onPrimaryContainer on primaryContainer',
            cs.onPrimaryContainer,
            cs.primaryContainer,
          ),
          (
            'onSecondaryContainer on secondaryContainer',
            cs.onSecondaryContainer,
            cs.secondaryContainer,
          ),
          (
            'onTertiaryContainer on tertiaryContainer',
            cs.onTertiaryContainer,
            cs.tertiaryContainer,
          ),
          (
            'onErrorContainer on errorContainer',
            cs.onErrorContainer,
            cs.errorContainer,
          ),
        ];
        for (final (String name, Color fg, Color bg) in pairs) {
          final double ratio = _contrast(fg, bg);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '$brightness $name: ${ratio.toStringAsFixed(2)}:1',
          );
        }
        // 10px 序号（列表 / 侧栏索引）：onSurfaceVariant 以 80%/纯色叠在
        // surface / surfaceContainer 上。
        for (final (String name, Color bg) in <(String, Color)>[
          ('index on surface', cs.surface),
          ('index on surfaceContainer', cs.surfaceContainer),
        ]) {
          final Color blended = Color.alphaBlend(
            cs.onSurfaceVariant.withValues(alpha: 0.8),
            bg,
          );
          final double ratio = _contrast(blended, bg);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '$brightness $name: ${ratio.toStringAsFixed(2)}:1',
          );
        }
      });
    }
  });

  group('档位分段色板（用户指定色号，全年龄湖水青 / R18 玫瑰粉）：未选字严格 ≥4.5；选中字低于 AA 属用户指定、显式记录并豁免', () {
    test('未选字对比度达标（全年龄湖水青 / R18 玫瑰粉）', () {
      const PlazaTierColors tier = PlazaTierColors.palette;
      final List<(String, Color, Color)> pairs = <(String, Color, Color)>[
        (
          '全年龄未选字 #215A5A on 湖水青轨道 #EDFAFA',
          tier.allAges.inactiveForegroundColor,
          tier.allAges.trackColor,
        ),
        (
          'R18 未选字 #6B2C46 on 轨道 #FFF2F6',
          tier.r18.inactiveForegroundColor,
          tier.r18.trackColor,
        ),
      ];
      for (final (String name, Color fg, Color bg) in pairs) {
        final double ratio = _contrast(fg, bg);
        expect(
          ratio,
          greaterThanOrEqualTo(4.5),
          reason: '$name: ${ratio.toStringAsFixed(2)}:1',
        );
      }
      // 色板确为用户指定（全年龄湖水青：task-12；R18 玫瑰粉：task-11）：
      // 轨道 / 描边 / 滑块 / 投影 / 未选字 / 选中字的常量与用户给的色号一致。
      expect(tier.allAges.trackColor, const Color(0xFFEDFAFA));
      expect(tier.allAges.borderColor, const Color(0xFFB7E4E4));
      expect(tier.allAges.thumbColor, const Color(0xFF3BC4C4));
      expect(tier.allAges.thumbShadowColor, const Color(0x593BC4C4));
      expect(tier.allAges.inactiveForegroundColor, const Color(0xFF215A5A));
      // 全年龄选中字：用户后续改为深青 #215A5A（非白）。
      expect(tier.allAges.selectedForegroundColor, const Color(0xFF215A5A));
      expect(tier.r18.trackColor, const Color(0xFFFFF2F6));
      expect(tier.r18.borderColor, const Color(0xFFF8C8DA));
      expect(tier.r18.thumbColor, const Color(0xFFEC6E9B));
      expect(tier.r18.thumbShadowColor, const Color(0x59EC6E9B));
      expect(tier.r18.inactiveForegroundColor, const Color(0xFF6B2C46));
      expect(tier.r18.selectedForegroundColor, const Color(0xFFFFFFFF));
    });

    test('选中档文字：用户指定色号下的 AA 豁免记录（实测低于 4.5，不假报通过）', () {
      const PlazaTierColors tier = PlazaTierColors.palette;
      // 来源：用户指定色板——全年龄湖水青（选中字深青 #215A5A / 滑块 #3BC4C4）、
      // R18 玫瑰粉（选中字白 #FFFFFF / 滑块 #EC6E9B）。两处选中字对比度都低于
      // WCAG AA 4.5:1；用户明确指定色号，不私改颜色、不假报通过：这里把实测值
      // 作为「已知 AA 豁免项」显式断言为低于 4.5 并记录数值，供评审知悉。
      // 其余文本对比度仍按 >=4.5 严格断言。
      final double selectedOnLake = _contrast(
        tier.allAges.selectedForegroundColor,
        tier.allAges.thumbColor,
      );
      final double whiteOnRose = _contrast(
        tier.r18.selectedForegroundColor,
        tier.r18.thumbColor,
      );
      expect(
        selectedOnLake,
        lessThan(4.5),
        reason: '全年龄选中字 #215A5A on #3BC4C4 = 实测 ${selectedOnLake.toStringAsFixed(2)}:1，'
            '低于 AA 4.5；用户指定色板，豁免（非通过）',
      );
      expect(
        whiteOnRose,
        lessThan(4.5),
        reason: 'R18 选中白字 #FFFFFF on #EC6E9B = 实测 ${whiteOnRose.toStringAsFixed(2)}:1，'
            '低于 AA 4.5；用户指定色板（task-11），豁免（非通过）',
      );
      expect(selectedOnLake, closeTo(3.69, 0.02), reason: '实测 3.69:1');
      expect(whiteOnRose, closeTo(2.89, 0.02), reason: '实测 2.89:1');
    });
  });

  testWidgets(
    '点按区、Tooltip 与语义：顶栏/底栏/卡片/详情条目与 chevron/预览控制/侧栏快捷入口均 >= 48 且可读屏',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      final SemanticsHandle handle = tester.ensureSemantics();
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // ── 底栏 5 项：整格 78×58，带 Tooltip 与「底部导航」语义容器。
      expect(find.bySemanticsLabel('底部导航'), findsOneWidget);
      const List<String> tabs = <String>['我', 'AI', '收藏', '探索', '广场'];
      for (final String tab in tabs) {
        final Finder tooltip = find.byTooltip(tab);
        expect(tooltip, findsOneWidget, reason: '底栏 $tab 应有 Tooltip');
        final Size size = tester.getSize(tooltip);
        expect(size.width, greaterThanOrEqualTo(48), reason: '底栏 $tab 宽');
        expect(size.height, greaterThanOrEqualTo(48), reason: '底栏 $tab 高');
      }
      expect(find.byType(PlazaBottomBar), findsOneWidget);
      expect(
        tester.getSemantics(find.bySemanticsLabel('探索')),
        isSemantics(
          label: '探索',
          isButton: true,
          isSelected: false,
          hasSelectedState: true,
          hasTapAction: true,
        ),
      );
      final Finder selectedTab = find.descendant(
        of: find.bySemanticsLabel('底部导航'),
        matching: find.bySemanticsLabel('广场'),
      );
      expect(
        tester.getSemantics(selectedTab),
        isSemantics(
          label: '广场',
          isButton: true,
          isSelected: true,
          hasSelectedState: true,
          hasTapAction: true,
        ),
      );

      // ── 顶栏标题：48 高；语义同时暴露点按开侧栏 + 长按开预览控制。
      expect(
        tester.getSize(find.byKey(_titleKey)).height,
        greaterThanOrEqualTo(48),
      );
      expect(
        tester.getSemantics(find.byKey(_titleKey)),
        isSemantics(
          label: '广场，打开侧栏',
          hint: '点按打开侧栏（收藏与足迹），长按打开预览控制',
          isButton: true,
          hasTapAction: true,
          hasLongPressAction: true,
        ),
      );

      // ── 顶栏分段：两段各 74×48；选中/未选语义 + 互斥组。
      expect(
        tester.getSemantics(find.bySemanticsLabel('全年龄')),
        isSemantics(
          label: '全年龄',
          isButton: true,
          isSelected: true,
          hasSelectedState: true,
          isInMutuallyExclusiveGroup: true,
          hasTapAction: true,
        ),
      );
      expect(
        tester.getSemantics(find.bySemanticsLabel('R18')),
        isSemantics(
          label: 'R18',
          isButton: true,
          isSelected: false,
          hasSelectedState: true,
          isInMutuallyExclusiveGroup: true,
          hasTapAction: true,
        ),
      );

      // ── 顶栏右侧：单个齿轮「广场设置」入口（旧的「我的清单」/更多菜单已移除）。
      expect(
        find.byKey(const ValueKey<String>('plaza-settings-button')),
        findsOneWidget,
      );
      expect(find.byTooltip('广场设置'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey<String>('plaza-my-lists-button'),
          skipOffstage: false,
        ),
        findsNothing,
      );
      expect(
        find.byKey(
          const ValueKey<String>('plaza-more-button'),
          skipOffstage: false,
        ),
        findsNothing,
      );
      final Size gearSem = tester
          .getSemantics(find.byTooltip('广场设置'))
          .rect
          .size;
      expect(gearSem.width, greaterThanOrEqualTo(48));
      expect(gearSem.height, greaterThanOrEqualTo(48));

      // ── 卡片：整卡一个语义按钮，label 只报可见条数（6 条），hint 说明可进详情。
      final Finder card = _card('allAges', 'rainy-rereads');
      expect(
        tester.getSemantics(card),
        isSemantics(
          label: '雨天适合重读的六本旧书，纸灯 的清单，共 6 条',
          hint: '查看清单详情',
          isButton: true,
          hasTapAction: true,
        ),
      );
      expect(tester.getSize(card).height, greaterThanOrEqualTo(48));

      // ── 详情：返回/收藏 语义区 48×48；右下编辑 FAB（detail-edit-fab）≥48 且贴内容列右下；
      // 条目整卡 >= 48。
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
      for (final String tooltip in <String>['返回广场', '收藏这份清单']) {
        expect(find.byTooltip(tooltip), findsOneWidget);
        final Size semSize = tester
            .getSemantics(find.byTooltip(tooltip))
            .rect
            .size;
        expect(semSize.width, greaterThanOrEqualTo(48), reason: '$tooltip 语义宽');
        expect(semSize.height, greaterThanOrEqualTo(48), reason: '$tooltip 语义高');
      }
      // 底部整条「编辑清单」栏与右下 FAB 都已移除：详情是浏览页，没有编辑入口。
      expect(find.text('编辑清单'), findsNothing);
      expect(
        find.byKey(
          const ValueKey<String>('detail-edit-fab'),
          skipOffstage: false,
        ),
        findsNothing,
      );
      expect(
        find.byKey(_sheetEditKey, skipOffstage: false),
        findsNothing,
      );
      await tester.scrollUntilVisible(
        _detailItem(0),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(_detailItem(0)).height, greaterThanOrEqualTo(48));
      expect(
        find.byKey(
          const ValueKey<String>('detail-item-expand-0'),
          skipOffstage: false,
        ),
        findsNothing,
        reason: 'R3 已删除行尾 chevron',
      );
      expect(
        tester.getSemantics(_detailItem(0)),
        isSemantics(
          label: '猫与旧书店，作者 林见鹿，来源 Komiic，全年龄，有备注，已下载',
          hint: '查看漫画详情、标签与备注',
          isButton: true,
          hasTapAction: true,
        ),
      );
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      final Size sheetXSize = tester
          .getSemantics(find.byKey(_sheetXKey))
          .rect
          .size;
      expect(sheetXSize.width, greaterThanOrEqualTo(48), reason: 'sheet X 语义宽');
      expect(sheetXSize.height, greaterThanOrEqualTo(48), reason: 'sheet X 语义高');
      expect(find.byTooltip('关闭漫画详情'), findsOneWidget);
      // sheet 底部动作：「查看详情」+「阅读」两个 ≥48 高按钮；旧的「关闭」按钮已删除。
      expect(
        tester.getSize(find.byKey(_sheetViewDetailKey)).height,
        greaterThanOrEqualTo(48),
      );
      expect(
        tester.getSize(find.byKey(_sheetReadKey)).height,
        greaterThanOrEqualTo(48),
      );
      expect(
        find.byKey(
          const ValueKey<String>('detail-item-sheet-close'),
          skipOffstage: false,
        ),
        findsNothing,
      );
      // 详情是浏览页：sheet 里没有「编辑清单」按钮。
      expect(find.byKey(_sheetEditKey, skipOffstage: false), findsNothing);
      expect(find.text('编辑清单'), findsNothing);
      expect(tester.widget<Text>(find.byKey(_sheetTitleKey)).data, '猫与旧书店');
      await _closeSheetByX(tester);
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();

      // ── 预览控制：关闭按钮 48×48、状态选项与主按钮 >= 48 高。
      await _openPreview(tester);
      expect(find.byTooltip('关闭预览控制'), findsOneWidget);
      expect(
        tester.getSemantics(find.byTooltip('关闭预览控制')).rect.size,
        const Size(48, 48),
      );
      for (final String state in <String>[
        'content',
        'loading',
        'empty',
        'offline',
        'error',
      ]) {
        expect(
          tester
              .getSize(find.byKey(ValueKey<String>('preview-state-$state')))
              .height,
          greaterThanOrEqualTo(48),
          reason: '状态选项 $state 高',
        );
      }
      await _closePreview(tester);
      await tester.pumpAndSettle();

      // ── 侧栏快捷入口（我的清单 / 新建清单）>= 48 高；关闭按钮语义区 48×48。
      await tester.tap(find.byKey(_titleKey));
      await tester.pumpAndSettle();
      expect(find.byKey(_drawerKey), findsOneWidget);
      for (final String key in <String>[
        'plaza-drawer-my-lists',
        'plaza-drawer-create',
      ]) {
        expect(
          tester.getSize(find.byKey(ValueKey<String>(key))).height,
          greaterThanOrEqualTo(48),
          reason: '$key 高',
        );
      }
      expect(find.byTooltip('关闭侧栏'), findsOneWidget);
      expect(
        tester.getSemantics(find.byTooltip('关闭侧栏')).rect.size.width,
        greaterThanOrEqualTo(48),
      );
      expect(
        tester.getSemantics(find.byTooltip('关闭侧栏')).rect.size.height,
        greaterThanOrEqualTo(48),
      );
      await tester.tap(find.byKey(_scrimKey));
      await tester.pumpAndSettle();
      expect(find.byKey(_drawerKey), findsNothing);
      expect(tester.takeException(), isNull);
      handle.dispose();
    },
  );

  testWidgets(
    '减弱动效（disableAnimations）：骨架不呼吸、侧栏即时开合、详情条目即时展开、pumpAndSettle 可结束',
    (WidgetTester tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();
      expect(
        MediaQuery.disableAnimationsOf(
          tester.element(find.byType(Scaffold).first),
        ),
        isTrue,
      );

      // 加载骨架：减弱动效下不启动呼吸 ticker → pumpAndSettle 能自然结束（不超时）。
      await _openPreview(tester);
      await tester.tap(
        find.byKey(const ValueKey<String>('preview-state-loading')),
      );
      await tester.pump();
      await _closePreview(tester);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(_skeletonCardKey), findsWidgets);
      await tester.pumpAndSettle();
      expect(find.byKey(_skeletonCardKey), findsWidgets);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // 回到内容。
      await _openPreview(tester);
      await tester.tap(
        find.byKey(const ValueKey<String>('preview-state-content')),
      );
      await tester.pump();
      await _closePreview(tester);
      await tester.pumpAndSettle();
      expect(find.byKey(_skeletonCardKey), findsNothing);

      // 侧栏：减弱动效下即时打开（无 220ms 过渡）——一帧 pump 后就能看到抽屉。
      await tester.tap(find.byKey(_titleKey));
      await tester.pump();
      expect(
        find.byKey(_drawerKey),
        findsOneWidget,
        reason: '减弱动效下侧栏应即时打开',
      );
      await tester.tap(find.byKey(_scrimKey));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(_drawerKey), findsNothing);

      // 详情条目：点整卡开 sheet（减弱动效下不挂 AnimatedSize，不触发零时长断言）。
      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
      await tester.scrollUntilVisible(
        _detailItem(0),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget, reason: '减弱动效下点卡应打开详情 sheet');
      expect(
        tester.takeException(),
        isNull,
        reason: '减弱动效下开 sheet 不应触发 AnimatedSize 断言',
      );
      await tester.tap(find.byKey(_sheetXKey));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing, reason: '减弱动效下关闭 sheet 应即时完成');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('长标题 / 长昵称 / 长标签在 320 宽下截断不溢出；卡片只有摘要', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(320, 800));
    const String longTitle =
        '一个特别特别特别特别特别特别特别特别特别特别特别特别特别特别特别特别长的清单标题，用来验证两行截断';
    const String longNickname = '一个名字特别特别特别特别特别特别长的发布者昵称';
    const String longTag = '一个非常非常非常非常非常非常长的自定义标签';
    final ShareList longList = ShareList(
      id: 'long',
      title: longTitle,
      description: '描述',
      author: const ShareAuthor(nickname: longNickname, tint: AuthorTint.plum),
      updatedLabel: '很久很久以前更新',
      tags: const <String>[longTag, longTag],
      items: const <ShareItem>[
        ShareItem(
          title: '条目一',
          author: '作者甲',
          source: '本地收藏',
          tag: '短篇',
          safe: true,
          motif: CoverMotif.cat,
        ),
        ShareItem(
          title: '条目二',
          author: '作者乙',
          source: '在线收藏',
          tag: '短篇',
          safe: true,
          motif: CoverMotif.rain,
        ),
      ],
      type: ShareListType.allAges,
    );
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildSharePlazaTheme(Brightness.light),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: ShareListCard(
              list: longList,
              shelf: ShareShelf.allAges,
              onOpenDetail: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '320 宽长文本卡片不应溢出');

    // 卡片宽度不超出 320 - 2×16 = 288。
    final Rect cardRect = tester.getRect(find.byType(ShareListCard));
    expect(cardRect.width, lessThanOrEqualTo(288.5));
    expect(cardRect.right, lessThanOrEqualTo(320));

    // 标题：最多 2 行 + ellipsis，且确实发生了截断。
    final Text titleText = tester.widget<Text>(find.text(longTitle));
    expect(titleText.maxLines, 2);
    expect(titleText.overflow, TextOverflow.ellipsis);
    expect(
      tester
          .renderObject<RenderParagraph>(find.text(longTitle))
          .didExceedMaxLines,
      isTrue,
      reason: '超长标题应在 2 行内截断',
    );
    // 昵称：1 行 + ellipsis。
    final Text nicknameText = tester.widget<Text>(find.text(longNickname));
    expect(nicknameText.maxLines, 1);
    expect(nicknameText.overflow, TextOverflow.ellipsis);
    expect(
      tester
          .renderObject<RenderParagraph>(find.text(longNickname))
          .didExceedMaxLines,
      isTrue,
    );
    // 标签：1 行 + ellipsis，不横向溢出。
    final Finder tagFinder = find.text('#$longTag').first;
    final Text tagText = tester.widget<Text>(tagFinder);
    expect(tagText.maxLines, 1);
    expect(tagText.overflow, TextOverflow.ellipsis);
    expect(tester.getRect(tagFinder).right, lessThanOrEqualTo(cardRect.right));

    // 卡片只有摘要：没有展开/收起/查看全部。
    expect(find.text('展开'), findsNothing);
    expect(find.text('收起'), findsNothing);
    expect(find.textContaining('查看全部'), findsNothing);
  });

  testWidgets(
    '纯黑主题（surface=#000、surfaceContainerHighest=#121212）：首屏、详情展开条目正常，对比度达标',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      final PreviewController controller = PreviewController();
      addTearDown(controller.dispose);
      final ThemeData dark = buildSharePlazaTheme(Brightness.dark);
      final ColorScheme pureBlackScheme = dark.colorScheme.copyWith(
        surface: Colors.black,
        surfaceContainerHighest: const Color(0xFF121212),
      );
      final ThemeData pureBlackTheme = dark.copyWith(
        colorScheme: pureBlackScheme,
        scaffoldBackgroundColor: Colors.black,
      );
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: pureBlackTheme,
          builder: (BuildContext context, Widget? child) => PreviewScope(
            controller: controller,
            child: child ?? const SizedBox.shrink(),
          ),
          home: const PlazaPage(),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        Theme.of(tester.element(find.byType(Scaffold).first)).brightness,
        Brightness.dark,
      );
      expect(find.text('雨天适合重读的六本旧书'), findsOneWidget);
      // 纯黑下关键文字对比度。
      for (final (String name, Color fg, Color bg) in <(String, Color, Color)>[
        ('onSurface on black', pureBlackScheme.onSurface, Colors.black),
        (
          'onSurfaceVariant on black',
          pureBlackScheme.onSurfaceVariant,
          Colors.black,
        ),
        ('primary on black', pureBlackScheme.primary, Colors.black),
        (
          'onSurfaceVariant on surfaceContainer',
          pureBlackScheme.onSurfaceVariant,
          pureBlackScheme.surfaceContainer,
        ),
        (
          'onSecondaryContainer on secondaryContainer',
          pureBlackScheme.onSecondaryContainer,
          pureBlackScheme.secondaryContainer,
        ),
      ]) {
        expect(
          _contrast(fg, bg),
          greaterThanOrEqualTo(4.5),
          reason: '纯黑 $name: ${_contrast(fg, bg).toStringAsFixed(2)}:1',
        );
      }
      // 进详情并点卡开 sheet：不溢出，sheet 内容可见。
      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
      await tester.scrollUntilVisible(
        _detailItem(0),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '纯黑详情 sheet 不应溢出');
      await _closeSheetByX(tester);
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      expect(find.text('广场'), findsOneWidget);
    },
  );

  testWidgets(
    '侧栏手势与返回优先：空白/卡片右滑可开、左滑不开、竖向拖动仍滚动、慢拖不过阈值回弹、遮罩/返回先关栏',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // 空白处（栏首按语）右滑 → 开。
      await tester.drag(_feed('feed-allAges'), const Offset(220, 0));
      await tester.pumpAndSettle();
      expect(
        find.byKey(_drawerKey),
        findsOneWidget,
        reason: '内容区空白处右滑应开侧栏',
      );
      // 在面板上左拖 → 跟手收起（打开态用收栏阈值 0.76）。
      await tester.drag(find.byKey(_drawerKey), const Offset(-220, 0));
      await tester.pumpAndSettle();
      expect(find.byKey(_drawerKey), findsNothing, reason: '侧栏左滑应收起');

      // 向左滑不开侧栏。
      await tester.drag(_feed('feed-allAges'), const Offset(-220, 0));
      await tester.pumpAndSettle();
      expect(find.byKey(_drawerKey), findsNothing, reason: '左滑不应打开侧栏');

      // 卡片上右滑也能开；系统返回先关侧栏、广场仍在。
      await tester.drag(
        _card('allAges', 'rainy-rereads'),
        const Offset(220, 0),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(_drawerKey),
        findsOneWidget,
        reason: '卡片上右滑也应开侧栏',
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(_drawerKey), findsNothing, reason: '系统返回应先关侧栏');
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(find.text('清单详情'), findsNothing);
      expect(_feed('feed-allAges'), findsOneWidget);

      // 竖向拖动仍能滚列表（不被侧栏手势抢走）。
      final double before = _scrollOffset(
        tester,
        _feedScrollable('feed-allAges'),
      );
      await tester.drag(_feed('feed-allAges'), const Offset(0, -260));
      await tester.pumpAndSettle();
      final double after = _scrollOffset(
        tester,
        _feedScrollable('feed-allAges'),
      );
      expect(after, greaterThan(before));
      expect(find.byKey(_drawerKey), findsNothing);

      // 慢拖不过阈值（0.32）→ 回弹关闭。
      await tester.timedDrag(
        _feed('feed-allAges'),
        const Offset(60, 0),
        const Duration(milliseconds: 600),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(_drawerKey),
        findsNothing,
        reason: '慢拖不到阈值应回弹关闭',
      );

      // 点遮罩关闭，不触发列表点击。
      await tester.drag(_feed('feed-allAges'), const Offset(220, 0));
      await tester.pumpAndSettle();
      expect(find.byKey(_drawerKey), findsOneWidget);
      await tester.tap(find.byKey(_scrimKey));
      await tester.pumpAndSettle();
      expect(find.byKey(_drawerKey), findsNothing);
      expect(find.text('清单详情'), findsNothing);
      expect(find.text('广场'), findsOneWidget);
    },
  );

  testWidgets(
    'R3 详情条目：已下载整卡（无 chevron/无内联）；点卡开 sheet 展示来源标签/自定义标签/备注（有&无）；X/关闭/返回可关；无 01/02 序号、封面 100.64×148',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      final SemanticsHandle handle = tester.ensureSemantics();
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();
      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);

      // 整卡：大封面 100.64×148、无 01/02 序号、无 chevron/内联详情 key。
      await tester.scrollUntilVisible(
        _detailItem(0),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      final Finder tileCover = find.byWidgetPredicate(
        (Widget w) => w is CoverArt && w.width == 100.64 && w.height == 148,
      );
      expect(tileCover, findsWidgets);
      expect(tester.getSize(tileCover.first), const Size(100.64, 148));
      expect(find.text('01'), findsNothing);
      expect(find.text('02'), findsNothing);
      expect(find.text('03'), findsNothing);
      for (final Key key in <Key>[
        const ValueKey<String>('detail-item-expand-0'),
        const ValueKey<String>('detail-item-details-0'),
      ]) {
        expect(find.byKey(key, skipOffstage: false), findsNothing);
      }
      expect(tester.getSize(_detailItem(0)).height, greaterThanOrEqualTo(48));
      // 自定义标签独立一行（高 22）。
      expect(_customLabelsLine(0), findsOneWidget);
      expect(tester.getSize(_customLabelsLine(0)).height, 22);
      // R4/R5 卡片：无安全角标 / 无「第 N 条」/ 无便签图标；左下来源 ID、右下来源 badge；
      // 作品标签默认最多 2 行（尾部标签只在 sheet 出现）。
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('全年龄')),
        findsNothing,
        reason: '安全信息只在 sheet，卡片不再有安全角标',
      );
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('第 1 条')),
        findsNothing,
      );
      // 备注图标：有备注的条目在底栏显示 tooltip「发布者写了备注」，位置在来源 badge 左侧。
      final Finder noteIcon = find.descendant(
        of: _detailItem(0),
        matching: find.byTooltip('发布者写了备注'),
      );
      expect(noteIcon, findsOneWidget);
      final Finder cardBadge = find.descendant(
        of: _detailItem(0),
        matching: find.text('Komiic'),
      );
      expect(
        tester.getRect(noteIcon).right,
        lessThanOrEqualTo(tester.getRect(cardBadge).left),
        reason: '备注图标应在来源 badge 之前',
      );
      // 无备注的条目（云上邮差）不显示该图标（稍后验证）。
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('kc10482')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('Komiic')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('周末')),
        findsNothing,
        reason: '作品标签默认最多 2 行，尾部标签不在卡片显示',
      );

      // 点卡开 sheet：标题 / 作者 / 来源·类别 / 来源标签组 / 自定义标签组 / 备注。
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(_sheetTitleKey)).data, '猫与旧书店');
      expect(
        find.descendant(of: _sheet(), matching: find.text('林见鹿')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: _sheet(), matching: find.text('Komiic · 短篇')),
        findsOneWidget,
        reason: 'sheet header meta 行用 sourceName · tag',
      );
      expect(find.byKey(_sheetSourceTagsKey), findsOneWidget);
      for (final String text in <String>[
        'Komiic',
        '本地收藏',
        '短篇',
        '全年龄',
        '旧书店',
        '周末',
      ]) {
        expect(
          find.descendant(
            of: find.byKey(_sheetSourceTagsKey),
            matching: find.text(text),
          ),
          findsOneWidget,
          reason: '来源标签组应含「$text」',
        );
      }
      expect(find.byKey(_sheetCustomLabelsKey), findsOneWidget);
      expect(find.byKey(_sheetNoteKey), findsOneWidget);
      expect(find.byKey(_sheetViewDetailKey), findsOneWidget);
      expect(find.byKey(_sheetReadKey), findsOneWidget);
      // 详情是浏览页：sheet 无「编辑清单」按钮。
      expect(find.byKey(_sheetEditKey, skipOffstage: false), findsNothing);
      await _closeSheetByX(tester);
      expect(find.text('清单详情'), findsOneWidget, reason: '关 sheet 后应仍在详情页');

      // 第 4 条（云上邮差，无备注）：sheet 不出现清单备注区；卡片也没有备注图标。
      expect(
        find.descendant(
          of: _detailItem(3),
          matching: find.byTooltip('发布者写了备注'),
        ),
        findsNothing,
        reason: '无备注条目不应显示备注图标',
      );
      await _openItemSheet(tester, 3);
      expect(_sheet(), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(_sheetTitleKey)).data, '云上邮差');
      expect(find.byKey(_sheetNoteKey), findsNothing);
      await _closeSheetByX(tester);

      // 系统返回只关 sheet，详情仍在。
      await _openItemSheet(tester, 0);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing);
      expect(find.text('清单详情'), findsOneWidget);
      expect(tester.takeException(), isNull);
      handle.dispose();
    },
  );

  testWidgets(
    'R3 自定义标签行：单行、最多 3 个、超宽省略并显示 +N；sheet 里全部标签且 >5 可展开/收起',
    (WidgetTester tester) async {
      const String noteText = '这条备注用来验证 sheet 的清单备注区。';
      final ShareList customList = ShareList(
        id: 'custom',
        title: '自定义标签样例',
        description: '用于验证单行自定义标签与 sheet 展开。',
        author: const ShareAuthor(nickname: '夜航船', tint: AuthorTint.ink),
        updatedLabel: '刚刚更新',
        tags: const <String>['样例'],
        items: const <ShareItem>[
          ShareItem(
            title: '六个标签的条目',
            author: '南屿',
            source: '本地收藏',
            tag: '短篇',
            safe: true,
            motif: CoverMotif.cat,
            labels: <String>[
              '一号标签',
              '二号标签',
              '三号标签',
              '四号标签',
              '五号标签',
              '六号标签',
            ],
            note: noteText,
          ),
        ],
        type: ShareListType.allAges,
      );
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildSharePlazaTheme(Brightness.light),
          home: ListDetailPage(list: customList, shelf: ShareShelf.allAges),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        _detailItem(0),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      // 卡片行：固定 22 高单行；出现 +N（6 个标签）；最多 3 个完整 chip。
      expect(_customLabelsLine(0), findsOneWidget);
      expect(tester.getSize(_customLabelsLine(0)).height, 22);
      expect(_customMore(0), findsOneWidget, reason: '6 个自定义标签应出现 +N');
      final String moreText = tester
          .widget<Text>(
            find.descendant(of: _customMore(0), matching: find.byType(Text)),
          )
          .data!;
      expect(
        RegExp(r'^\+\d+$').hasMatch(moreText),
        isTrue,
        reason: 'more chip 文本应形如 +N，实际「$moreText」',
      );
      final int shownCount = <String>[
        '#一号标签',
        '#二号标签',
        '#三号标签',
      ].where((String t) => find.text(t).evaluate().isNotEmpty).length;
      expect(shownCount, lessThanOrEqualTo(3));

      // sheet：全部自定义标签（>5 先收 5 个 + 展开按钮）。
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      expect(find.byKey(_tagExpandKey), findsOneWidget);
      expect(find.text('展开全部标签（共 6 个）'), findsOneWidget);
      await tester.tap(find.byKey(_tagExpandKey));
      await tester.pumpAndSettle();
      for (final String label in <String>[
        '#一号标签',
        '#二号标签',
        '#三号标签',
        '#四号标签',
        '#五号标签',
        '#六号标签',
      ]) {
        expect(
          find.descendant(
            of: find.byKey(_sheetCustomLabelsKey),
            matching: find.text(label),
          ),
          findsOneWidget,
        );
      }
      expect(find.text('收起标签'), findsOneWidget);
      expect(find.byKey(_sheetNoteKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(_sheetNoteKey),
          matching: find.text(noteText),
        ),
        findsOneWidget,
      );
      await _closeSheetByX(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'R6 侧栏入口 → 集合页：空态、收藏联动（书签共享态）、最近新在前、入口≥48',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();
      await _openDrawer(tester);
      final Finder savedEntry = find.byKey(
        const ValueKey<String>('plaza-drawer-saved-entry'),
      );
      final Finder recentEntry = find.byKey(
        const ValueKey<String>('plaza-drawer-recent-entry'),
      );
      expect(savedEntry, findsOneWidget);
      expect(recentEntry, findsOneWidget);
      expect(tester.getSize(savedEntry).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(recentEntry).height, greaterThanOrEqualTo(48));
      expect(
        find.descendant(of: savedEntry, matching: find.text('还没有收藏清单')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: recentEntry, matching: find.text('还没有最近看过')),
        findsOneWidget,
      );
      await _closeDrawer(tester);

      // 收藏 + 最近 → 入口计数 → 集合页卡片 → 详情（书签共享态）。
      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('收藏这份清单'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      await _openDrawer(tester);
      expect(
        find.descendant(
          of: savedEntry,
          matching: find.text('1 份 · 点开查看全部'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: recentEntry,
          matching: find.text('1 份 · 点开查看全部'),
        ),
        findsOneWidget,
      );
      await tester.tap(savedEntry);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('plaza-collection-page')),
        findsOneWidget,
      );
      final Finder savedCard = find.byKey(
        const ValueKey<String>('plaza-collection-item-rainy-rereads'),
      );
      expect(savedCard, findsOneWidget);
      await tester.tap(savedCard);
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
      expect(find.byTooltip('取消收藏'), findsOneWidget, reason: '书签共享态');
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-collection-back')),
      );
      await tester.pumpAndSettle();

      // 再看一份混合清单 → 最近集合页：新在前、全年龄 3 条（角标）。
      await tester.scrollUntilVisible(
        _card('allAges', 'late-night-pages'),
        300,
        scrollable: _feedScrollable('feed-allAges'),
      );
      await tester.pumpAndSettle();
      await tester.tap(_card('allAges', 'late-night-pages'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      await _openDrawer(tester);
      await tester.tap(recentEntry);
      await tester.pumpAndSettle();
      final Finder late = find.byKey(
        const ValueKey<String>('plaza-collection-item-late-night-pages'),
      );
      final Finder rainy = find.byKey(
        const ValueKey<String>('plaza-collection-item-rainy-rereads'),
      );
      expect(late, findsOneWidget);
      expect(rainy, findsOneWidget);
      expect(
        tester.getRect(late).top,
        lessThan(tester.getRect(rainy).top),
        reason: '最近看过应新的在前',
      );
      expect(
        find.descendant(of: late, matching: find.text('3 条')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: late, matching: find.textContaining('6 条')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'R6 集合页 R18 过滤：R18-only 收藏/最近在全年龄档隐藏、R18 档显示',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('plaza-shelf-r18')));
      await tester.pumpAndSettle();
      await tester.tap(_card('r18', 'midnight-screening'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('收藏这份清单'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      await _openDrawer(tester);
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-drawer-saved-entry')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(
          const ValueKey<String>('plaza-collection-item-midnight-screening'),
        ),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-collection-back')),
      );
      await tester.pumpAndSettle();

      // 切全年龄：收藏入口回空态；集合页不含 R18-only。
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-shelf-all-ages')),
      );
      await tester.pumpAndSettle();
      await _openDrawer(tester);
      final Finder savedEntry = find.byKey(
        const ValueKey<String>('plaza-drawer-saved-entry'),
      );
      expect(
        find.descendant(of: savedEntry, matching: find.text('还没有收藏清单')),
        findsOneWidget,
      );
      await tester.tap(savedEntry);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('plaza-collection-empty')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey<String>('plaza-collection-item-midnight-screening'),
          skipOffstage: false,
        ),
        findsNothing,
        reason: '全年龄档集合页不应出现 R18-only 清单',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'R5 详情 sheet 底部动作：「查看详情」/「阅读」关闭 sheet 并给对应占位提示；无关闭/编辑按钮；X/返回/遮罩可关',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();
      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      await _openItemSheet(tester, 0);
      expect(find.byKey(_sheetViewDetailKey), findsOneWidget);
      expect(find.byKey(_sheetReadKey), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey<String>('detail-item-sheet-close'),
          skipOffstage: false,
        ),
        findsNothing,
      );
      await tester.tap(find.byKey(_sheetViewDetailKey));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing);
      expect(find.text('预览占位：将打开来源作品详情页'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 2400));
      await tester.pumpAndSettle();

      await _openItemSheet(tester, 0);
      await tester.tap(find.byKey(_sheetReadKey));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing);
      expect(find.text('预览占位：将进入阅读页'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 2400));
      await tester.pumpAndSettle();

      // 返回键只关 sheet，详情仍在。
      await _openItemSheet(tester, 0);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing);
      expect(find.text('清单详情'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'R5 用户页按档位过滤：全年龄纸灯 1 份 / R18 2 份（含 insomnia-eight）；他人无管理员标；无编辑入口',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // 全年龄：详情作者块 → 纸灯用户页。
      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('detail-author-block')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('user-profile-page')), findsOneWidget);
      expect(find.text('用户页'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('user-profile-admin-badge')),
        findsNothing,
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey<String>('user-profile-list-count')),
            )
            .data,
        '共 1 份',
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('user-profile-published-count')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('user-profile-list-rainy-rereads')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey<String>('user-profile-list-insomnia-eight'),
          skipOffstage: false,
        ),
        findsNothing,
        reason: '全年龄档用户页不应出现 R18-only 清单',
      );
      expect(find.text('编辑清单'), findsNothing);
      await tester.tap(find.byKey(const ValueKey<String>('user-profile-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();

      // R18：同一作者 2 份（rainy-rereads + insomnia-eight）。
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-shelf-r18')),
      );
      await tester.pumpAndSettle();
      await tester.tap(_card('r18', 'rainy-rereads'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('detail-author-block')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('user-profile-page')), findsOneWidget);
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey<String>('user-profile-list-count')),
            )
            .data,
        '共 2 份',
      );
      expect(
        find.byKey(const ValueKey<String>('user-profile-list-rainy-rereads')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('user-profile-list-insomnia-eight')),
        findsOneWidget,
      );
      expect(find.text('编辑清单'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
