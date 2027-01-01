// 分享清单广场 · 设计稿冒烟测试（widget test；不启动 runner、不构建 APK）。
//
// R3 改版后的结构：
// * 顶栏 48：`[目录图标+广场]`（点按开侧栏、长按开预览控制）— 中部紧凑分段
//   `全年龄 | R18`（点击区 48 高）— 「我的清单」— 更多菜单；窄屏（<364）时
//   「我的清单」收成 48×48 IconButton（Tooltip）。
// * 轻 meta 行：`共 N 份清单` / `R18 档已隐藏`。
// * 卡片只做摘要（整卡进详情）；没有「展开/收起」、内联条目或「查看全部 N 条」。
// * 侧栏：宽 min(312, 0.86×宽)，点标题或内容区右滑打开；关闭按钮 / 遮罩 /
//   系统返回先关栏；内容为账号块 + 我的收藏清单（详情书签联动）+ 最近看过 +
//   广场说明（发布须知），快捷入口「我的清单」「新建清单」。
// * 详情：条目为「已下载」整卡观感（大封面 100.64×148、标题/作者、作品标签最多 2 行
//   （tag + sourceTags）、单行自定义标签最多 3 个 + `+N`、底栏 sourceId/sizeLabel +
//   备注图标 + 来源 badge）；无 chevron、无内联展开、无安全角标；
//   点整卡 → 大面积详情 sheet（移动端初始 ≈0.86 屏高、可上拉/滚动；宽屏 ≥720
//   为右侧栏面板），sheet 内展示全部来源标签 / 自定义标签 / 清单备注，底部只有
//   「关闭」；关闭/遮罩/X/系统返回只关 sheet。详情是浏览页，没有编辑入口
//   （编辑入口只在「我的清单」）。
// * 底栏在 body 的 Stack 内（用 `find.byType(PlazaBottomBar)` 定位）。
//
// 说明（Flutter 3.38 实测）：两档用 IndexedStack 常驻，隐藏档的 widget 仍在
// 树里（状态/滚动位置都保留），但 `_IndexedStackElement.debugVisitOnstageChildren`
// 只访问当前 index 的子级——默认 Finder（skipOffstage: true）**看不到**隐藏档。
// 所以验证「隐藏档仍常驻 / R18 关闭后 R18 feed 真的不构建」必须显式传
// `skipOffstage: false`，否则断言会空转。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'preview.dart';
import 'widgets/cover_art.dart';
import 'widgets/plaza_bottom_bar.dart';

const ValueKey<String> _titleKey = ValueKey<String>('plaza-title');
const ValueKey<String> _allAgesShelfKey = ValueKey<String>(
  'plaza-shelf-all-ages',
);
const ValueKey<String> _r18ShelfKey = ValueKey<String>('plaza-shelf-r18');
const ValueKey<String> _r18FeedKey = ValueKey<String>('feed-r18');
const ValueKey<String> _drawerKey = ValueKey<String>('plaza-drawer');
const ValueKey<String> _drawerScrimKey = ValueKey<String>(
  'plaza-drawer-scrim',
);
const ValueKey<String> _drawerCloseKey = ValueKey<String>(
  'plaza-drawer-close',
);
const ValueKey<String> _drawerMyListsKey = ValueKey<String>(
  'plaza-drawer-my-lists',
);
const ValueKey<String> _drawerCreateKey = ValueKey<String>(
  'plaza-drawer-create',
);
const ValueKey<String> _skeletonCardKey = ValueKey<String>(
  'plaza-skeleton-card',
);

Finder _feed(String feedKey, {bool skipOffstage = true}) =>
    find.byKey(ValueKey<String>(feedKey), skipOffstage: skipOffstage);

Finder _inFeed(String feedKey, Finder matching) =>
    find.descendant(of: _feed(feedKey), matching: matching);

Finder _feedScrollable(String feedKey) =>
    find.descendant(of: _feed(feedKey), matching: find.byType(Scrollable));

Finder _countBadge(String listId) =>
    find.byKey(ValueKey<String>('share-card-count-$listId'));

Finder _card(String feedName, String id, {bool skipOffstage = true}) =>
    find.byKey(
      ValueKey<String>('share-card-$feedName-$id'),
      skipOffstage: skipOffstage,
    );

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

Finder _sheet() => find.byKey(_sheetKey);

/// 关闭 sheet（X 按钮），并等动画结束。
Future<void> _closeSheetByX(WidgetTester tester) async {
  await tester.tap(find.byKey(_sheetXKey));
  await tester.pumpAndSettle();
  expect(_sheet(), findsNothing);
}

Finder _drawer() => find.byKey(_drawerKey);

Future<void> _setViewport(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 读某个 feed 当前的滚动偏移（像素）。
double _scrollOffset(WidgetTester tester, Finder scrollable) =>
    tester.state<ScrollableState>(scrollable).position.pixels;

/// 长按标题打开预览控制（显式 pump，兼容加载骨架的永续呼吸动画）。
Future<void> _openPreview(WidgetTester tester) async {
  await tester.longPress(find.byKey(_titleKey));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  expect(find.text('预览控制'), findsOneWidget);
  expect(_drawer(), findsNothing, reason: '长按标题只开预览控制，不应同时开侧栏');
}

/// 点「完成」关闭预览控制（显式 pump，不依赖 pumpAndSettle）。
Future<void> _closePreview(WidgetTester tester) async {
  await tester.tap(find.text('完成'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

/// 点按标题打开侧栏（目录图标 + 广场是同一块 48 高可点区）。
Future<void> _tapTitleToOpenDrawer(WidgetTester tester) async {
  await tester.tap(find.byKey(_titleKey));
  await tester.pumpAndSettle();
  expect(_drawer(), findsOneWidget, reason: '点按标题应打开侧栏');
}

/// 打开一条清单的详情：滚到卡片 → 点整卡 → 等路由完成。
Future<void> _openDetailFromCard(
  WidgetTester tester,
  String feedKey,
  String cardKey,
) async {
  await tester.scrollUntilVisible(
    find.byKey(ValueKey<String>(cardKey)),
    300,
    scrollable: _feedScrollable(feedKey),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ValueKey<String>(cardKey)));
  await tester.pumpAndSettle();
  expect(find.text('清单详情'), findsOneWidget);
}

void main() {
  testWidgets(
    '390 / 360 / 320 宽度：顶栏分段在标题与「我的清单」之间；首屏、滚动、详情展开不溢出；全年龄档不含 R18 内容',
    (WidgetTester tester) async {
      for (final Size size in const <Size>[
        Size(390, 844),
        Size(360, 800),
        Size(320, 800),
      ]) {
        await _setViewport(tester, size);
        // 每轮换一个 key，强制重建整棵树：否则相同位置/类型的 App 会复用 State，
        // 上一轮滚动后的偏移会被带进下一轮。
        await tester.pumpWidget(
          SharePlazaPreviewApp(key: ValueKey<Size>(size)),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull, reason: '首屏 $size 有布局异常');
        expect(find.text('广场'), findsOneWidget);

        // ── 顶栏：48 高；分段在标题与「我的清单」之间（不再占独立行）。
        final Rect titleRect = tester.getRect(find.byKey(_titleKey));
        final Rect allRect = tester.getRect(find.byKey(_allAgesShelfKey));
        final Rect r18Rect = tester.getRect(find.byKey(_r18ShelfKey));
        final Rect settingsRect = tester.getRect(
          find.byKey(const ValueKey<String>('plaza-settings-button')),
        );
        expect(titleRect.top, greaterThanOrEqualTo(0));
        expect(titleRect.bottom, lessThanOrEqualTo(48.5));
        expect(allRect.top, greaterThanOrEqualTo(0));
        expect(allRect.bottom, lessThanOrEqualTo(48.5));
        expect(r18Rect.bottom, lessThanOrEqualTo(48.5));
        expect(
          titleRect.right,
          lessThanOrEqualTo(allRect.left + 0.5),
          reason: '分段的左边缘应在标题右侧',
        );
        expect(
          r18Rect.right,
          lessThanOrEqualTo(settingsRect.left + 0.5),
          reason: '分段的右边缘应在右侧齿轮按钮左侧',
        );
        expect(
          settingsRect.right,
          lessThanOrEqualTo(size.width + 0.5),
          reason: '齿轮按钮不应超出屏宽',
        );
        // 紧凑分段：两段等宽、点击区仍 48 高、总宽明显窄于旧独立行（176）。
        // 具体像素宽 / 视觉高度 / 配色（全年龄湖水青、R18 玫瑰粉）是持续微调的
        // 视觉参数，这里不做硬断言；320/360 不溢出与对比度另在 QA 里检查。
        expect(allRect.width, closeTo(r18Rect.width, 0.5));
        expect(allRect.width, greaterThanOrEqualTo(48));
        expect(allRect.right, closeTo(r18Rect.left, 0.5));
        expect(allRect.height, closeTo(48, 0.5));
        expect(r18Rect.height, closeTo(48, 0.5));
        expect(
          r18Rect.right - allRect.left,
          lessThan(176),
          reason: '紧凑分段应明显窄于旧独立行 176',
        );
        // 顶栏右侧：单个齿轮「广场设置」入口（旧的「我的清单」/更多菜单已移除）。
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

        // ── 底栏移入 body Stack：PlazaBottomBar 在屏底，Scaffold 不再设
        // bottomNavigationBar（因此 body 要自己给底栏留位置）。
        expect(find.byType(PlazaBottomBar), findsOneWidget);
        expect(
          tester.getRect(find.byType(PlazaBottomBar)).bottom,
          closeTo(size.height, 0.5),
        );
        final Scaffold plazaScaffold = tester.widget<Scaffold>(
          find.byType(Scaffold).first,
        );
        expect(
          plazaScaffold.bottomNavigationBar,
          isNull,
          reason: '底栏已移入 body Stack，不再是 Scaffold.bottomNavigationBar',
        );

        // ── 轻 meta 行 + 首屏：共 7 份清单、首张卡可见；全年龄无 R18 内容。
        expect(
          _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
          findsOneWidget,
          reason: '$size 首张清单应可见',
        );
        expect(
          _inFeed('feed-allAges', find.text('深夜放映室：五部成人向短片')),
          findsNothing,
        );
        expect(_inFeed('feed-allAges', find.text('月亮背面')), findsNothing);

        // ── 卡片只有摘要：没有「展开/收起」「查看全部 N 条」。
        final Finder firstCard = _card('allAges', 'rainy-rereads');
        expect(
          find.descendant(of: firstCard, matching: find.text('展开')),
          findsNothing,
        );
        expect(
          find.descendant(of: firstCard, matching: find.text('收起')),
          findsNothing,
        );
        expect(
          find.descendant(of: firstCard, matching: find.textContaining('查看全部')),
          findsNothing,
        );
        expect(
          _countBadge('rainy-rereads'),
          findsOneWidget,
        );

        // ── 滚到全年龄档最后一份清单（320 宽下最窄的卡片布局）。
        await tester.scrollUntilVisible(
          _card('allAges', 'train-stories'),
          400,
          scrollable: _feedScrollable('feed-allAges'),
        );
        await tester.pumpAndSettle();
        expect(
          tester.takeException(),
          isNull,
          reason: '滚到底 $size 有布局异常',
        );
        expect(_card('allAges', 'train-stories'), findsOneWidget);

        // ── 回到中间看混合清单卡片：全年龄只报 3 条，不露 R18 条目/隐藏数量。
        await tester.scrollUntilVisible(
          _card('allAges', 'late-night-pages'),
          -300,
          scrollable: _feedScrollable('feed-allAges'),
        );
        await tester.pumpAndSettle();
        final Finder mixedCard = _card('allAges', 'late-night-pages');
        expect(
          _countBadge('late-night-pages'),
          findsOneWidget,
        );
        expect(
          find.descendant(of: mixedCard, matching: find.text('已筛选')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: mixedCard, matching: find.textContaining('6 条')),
          findsNothing,
        );
        expect(
          find.descendant(of: mixedCard, matching: find.text('月亮背面')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);

        // ── 整卡点击进详情：320/360 下详情、点卡开 sheet/关 sheet 都不溢出。
        await tester.tap(mixedCard);
        await tester.pumpAndSettle();
        expect(find.text('清单详情'), findsOneWidget);
        expect(find.text('本档仅展示全年龄条目，已为你自动筛选。'), findsOneWidget);
        expect(find.text('本档 3 条'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: '$size 详情首屏布局异常');
        await tester.scrollUntilVisible(
          _detailItem(0),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(_detailItem(0));
        await tester.pumpAndSettle();
        expect(_sheet(), findsOneWidget, reason: '$size 点卡应开详情 sheet');
        expect(tester.takeException(), isNull, reason: '$size 详情 sheet 布局异常');
        await _closeSheetByX(tester);
        await tester.tap(find.byTooltip('返回广场'));
        await tester.pumpAndSettle();
        expect(find.text('广场'), findsOneWidget);
        expect(mixedCard, findsOneWidget);
      }
    },
  );

  testWidgets(
    '顶栏分段切换：切档保留各自滚动位置；R18 关闭无 R18 段/feed/内容；重开恢复并仍停全年龄',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // 初始：全年龄档、共 7 份；R18 feed 常驻但不可见（默认 Finder 跳过）。
      expect(_feed('feed-allAges'), findsOneWidget);
      expect(find.byKey(_r18FeedKey), findsNothing);
      expect(find.byKey(_r18FeedKey, skipOffstage: false), findsOneWidget);

      // 全年龄滚到混合清单，记下滚动位置。
      final Finder mixedCard = _card('allAges', 'late-night-pages');
      await tester.scrollUntilVisible(
        mixedCard,
        300,
        scrollable: _feedScrollable('feed-allAges'),
      );
      await tester.pumpAndSettle();
      expect(
        _countBadge('late-night-pages'),
        findsOneWidget,
      );
      final double allAgesOffset = _scrollOffset(
        tester,
        _feedScrollable('feed-allAges'),
      );
      expect(allAgesOffset, greaterThan(0));

      // ── 切到 R18 档：共 10 份；仅 R18 清单出现；全年龄 feed 隐藏常驻。
      await tester.tap(find.byKey(_r18ShelfKey));
      await tester.pumpAndSettle();
      expect(
        _inFeed('feed-r18', find.text('深夜放映室：五部成人向短片')),
        findsOneWidget,
      );
      expect(_feed('feed-allAges'), findsNothing);
      expect(_feed('feed-allAges', skipOffstage: false), findsOneWidget);

      // R18 滚到混合清单：显示全部 6 条与「含 R18 条目」。
      final Finder mixedR18Card = _card('r18', 'late-night-pages');
      await tester.scrollUntilVisible(
        mixedR18Card,
        300,
        scrollable: _feedScrollable('feed-r18'),
      );
      await tester.pumpAndSettle();
      expect(
        _countBadge('late-night-pages'),
        findsOneWidget,
      );
      expect(
        find.descendant(of: mixedR18Card, matching: find.text('含 R18 条目')),
        findsOneWidget,
      );
      final double r18Offset = _scrollOffset(
        tester,
        _feedScrollable('feed-r18'),
      );
      expect(r18Offset, greaterThan(0));

      // ── 切回全年龄：全年龄自己的滚动位置保留在混合清单处；无 R18-only 清单。
      await tester.tap(find.byKey(_allAgesShelfKey));
      await tester.pumpAndSettle();
      expect(
        _scrollOffset(tester, _feedScrollable('feed-allAges')),
        closeTo(allAgesOffset, 0.5),
        reason: '切到 R18 再切回，全年龄档的滚动位置应保留',
      );
      expect(mixedCard, findsOneWidget);
      expect(
        _inFeed('feed-allAges', find.text('深夜放映室：五部成人向短片')),
        findsNothing,
      );

      // ── 再切到 R18：R18 自己的滚动位置也保留。
      await tester.tap(find.byKey(_r18ShelfKey));
      await tester.pumpAndSettle();
      expect(
        _scrollOffset(tester, _feedScrollable('feed-r18')),
        closeTo(r18Offset, 0.5),
        reason: '再切回 R18，应保留 R18 档自己的滚动位置',
      );
      expect(mixedR18Card, findsOneWidget);
      expect(
        _countBadge('late-night-pages'),
        findsOneWidget,
      );

      // 把 R18 档滚回顶部让仅 R18 清单进入构建区：这样下面「关闭 R18 后它
      // 消失」的断言才不是空转（关闭前它确实在树里、确实被渲染过）。
      await tester.scrollUntilVisible(
        _inFeed('feed-r18', find.text('深夜放映室：五部成人向短片')),
        -300,
        scrollable: _feedScrollable('feed-r18'),
      );
      await tester.pumpAndSettle();
      expect(
        _inFeed('feed-r18', find.text('深夜放映室：五部成人向短片')),
        findsOneWidget,
      );

      // ── 长按标题开预览控制 → 关闭 R18。
      await _openPreview(tester);
      expect(
        find.text('开启：广场显示「全年龄 | R18」两档，默认停在当前档位'),
        findsOneWidget,
      );
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      expect(
        find.text('已关闭：只保留全年龄，不请求也不显示 R18 档'),
        findsOneWidget,
      );

      // R18 段 / feed / 内容全部消失。
      //
      // 注意：IndexedStack 的隐藏子级会被默认 Finder（skipOffstage: true）跳过
      // （`_IndexedStackElement.debugVisitOnstageChildren` 只访问当前 index 的
      // 子级），所以「关闭后不再构建 R18 feed / 不再有 R18 内容」必须带
      // `skipOffstage: false` 断言；否则树里即便还留着隐藏的 R18 feed 也会假通过。
      expect(find.byKey(_r18ShelfKey), findsNothing);
      expect(find.byKey(_r18FeedKey, skipOffstage: false), findsNothing);
      expect(
        _card('r18', 'midnight-screening', skipOffstage: false),
        findsNothing,
        reason: '关闭 R18 后不应再构建仅 R18 清单的卡片',
      );
      expect(
        find.text('深夜放映室：五部成人向短片', skipOffstage: false),
        findsNothing,
      );
      // 页面立即回到全年龄，且全年龄自己的滚动位置保留。
      expect(
        _scrollOffset(tester, _feedScrollable('feed-allAges')),
        closeTo(allAgesOffset, 0.5),
        reason: '关闭 R18 回到全年龄，不应重置全年龄的滚动位置',
      );
      expect(mixedCard, findsOneWidget);

      await _closePreview(tester);
      await tester.pumpAndSettle();
      expect(find.byKey(_r18ShelfKey), findsNothing);
      expect(find.byKey(_r18FeedKey, skipOffstage: false), findsNothing);
      expect(
        find.text('深夜放映室：五部成人向短片', skipOffstage: false),
        findsNothing,
      );
      expect(_feed('feed-allAges'), findsOneWidget);

      // 全年龄档回到首张清单（滚动位置可回顶）。
      await tester.scrollUntilVisible(
        _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
        -300,
        scrollable: _feedScrollable('feed-allAges'),
      );
      await tester.pumpAndSettle();
      expect(
        _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
        findsOneWidget,
      );

      // ── 重新开启 R18：两档回来，默认仍停在全年龄。
      await _openPreview(tester);
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      expect(
        find.text('开启：广场显示「全年龄 | R18」两档，默认停在当前档位'),
        findsOneWidget,
      );
      await _closePreview(tester);
      await tester.pumpAndSettle();
      expect(find.byKey(_r18ShelfKey), findsOneWidget);
      expect(find.byKey(_allAgesShelfKey), findsOneWidget);
      // R18 feed 重新构建并常驻（当前页仍是全年龄，所以默认 Finder 看不到它）。
      expect(find.byKey(_r18FeedKey, skipOffstage: false), findsOneWidget);
      // 两档回来，但当前仍停在全年龄档（IndexedStack 的可见页是 0）。
      final IndexedStack feedStack = tester.widget<IndexedStack>(
        find.ancestor(
          of: _feed('feed-allAges'),
          matching: find.byType(IndexedStack),
        ),
      );
      expect(
        feedStack.children.length,
        2,
        reason: '重新开启后 IndexedStack 应重新挂回 R18 feed',
      );
      expect(feedStack.index, 0, reason: '重新开启 R18 后应仍停在全年龄档');

      // 重新开启后 R18 档再次可进入，且只显示 R18 档内容。
      await tester.tap(find.byKey(_r18ShelfKey));
      await tester.pumpAndSettle();
      final Finder r18FirstCard = _card('r18', 'midnight-screening');
      expect(r18FirstCard, findsOneWidget);
      expect(
        find.descendant(
          of: r18FirstCard,
          matching: find.text('深夜放映室：五部成人向短片'),
        ),
        findsOneWidget,
      );
      expect(
        _countBadge('midnight-screening'),
        findsOneWidget,
        reason: 'R18 档首张仅 R18 清单应显示全部 5 条',
      );
      expect(
        find.descendant(of: r18FirstCard, matching: find.text('R18')),
        findsOneWidget,
        reason: '仅 R18 清单在 R18 档应是「R18」徽标',
      );
    },
  );

  testWidgets(
    '侧栏：点标题/内容区右滑打开；关闭按钮/遮罩/系统返回先关栏；快捷入口进我的清单/新建清单；窄屏宽度 min(312,0.86W)',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // ── 点按标题开侧栏：390 宽下宽 312。
      await _tapTitleToOpenDrawer(tester);
      expect(tester.getSize(_drawer()).width, closeTo(312, 0.5));
      expect(find.byKey(_drawerCloseKey), findsOneWidget);
      expect(find.byKey(_drawerMyListsKey), findsOneWidget);
      expect(find.byKey(_drawerCreateKey), findsOneWidget);

      // 关闭按钮。
      await tester.tap(find.byKey(_drawerCloseKey));
      await tester.pumpAndSettle();
      expect(_drawer(), findsNothing);

      // 再开：点遮罩关闭。
      await _tapTitleToOpenDrawer(tester);
      await tester.tap(find.byKey(_drawerScrimKey));
      await tester.pumpAndSettle();
      expect(_drawer(), findsNothing);

      // ── 内容区空白处右滑可开；系统返回先关侧栏，广场仍在。
      await tester.drag(_feed('feed-allAges'), const Offset(220, 0));
      await tester.pumpAndSettle();
      expect(_drawer(), findsOneWidget, reason: '内容区右滑应开侧栏');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_drawer(), findsNothing, reason: '系统返回应先关侧栏');
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(find.text('清单详情'), findsNothing);
      expect(_feed('feed-allAges'), findsOneWidget);

      // 在卡片上右滑也能开（内容区任意处）。
      await tester.drag(
        _card('allAges', 'rainy-rereads'),
        const Offset(220, 0),
      );
      await tester.pumpAndSettle();
      expect(_drawer(), findsOneWidget, reason: '卡片上右滑也应开侧栏');
      await tester.tap(find.byKey(_drawerScrimKey));
      await tester.pumpAndSettle();
      expect(_drawer(), findsNothing);

      // ── 快捷「我的清单」→ 真实 MyListsPage（侧栏已先关）。
      await _tapTitleToOpenDrawer(tester);
      await tester.tap(find.byKey(_drawerMyListsKey));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('my-lists-tab-drafts')),
        findsOneWidget,
      );
      expect(_drawer(), findsNothing);
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(_drawer(), findsNothing);

      // ── 快捷「新建清单」→ 真实编辑器（侧栏已先关）；pop 回到广场。
      await _tapTitleToOpenDrawer(tester);
      await tester.tap(find.byKey(_drawerCreateKey));
      await tester.pumpAndSettle();
      expect(find.text('保存草稿'), findsWidgets);
      expect(find.text('清单信息'), findsOneWidget);
      expect(_drawer(), findsNothing);
      Navigator.of(tester.element(find.byType(Scaffold).first)).pop();
      await tester.pumpAndSettle();
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(_drawer(), findsNothing);
      expect(_feed('feed-allAges'), findsOneWidget);

      // ── 320 / 360：侧栏宽度 = min(312, 0.86×宽)，开关不溢出。
      for (final Size size in const <Size>[Size(360, 800), Size(320, 800)]) {
        await _setViewport(tester, size);
        await tester.pumpWidget(
          SharePlazaPreviewApp(key: ValueKey<Size>(size)),
        );
        await tester.pumpAndSettle();
        await _tapTitleToOpenDrawer(tester);
        expect(
          tester.getSize(_drawer()).width,
          closeTo(size.width * 0.86, 0.5),
          reason: '$size 侧栏宽应为 0.86×宽',
        );
        expect(
          tester.takeException(),
          isNull,
          reason: '$size 侧栏打开不应溢出',
        );
        await tester.tap(find.byKey(_drawerScrimKey));
        await tester.pumpAndSettle();
        expect(_drawer(), findsNothing);
      }
    },
  );

  testWidgets(
    'R5 详情：条目为已下载整卡（无 chevron/无内联/无安全角标）；点卡开大 sheet（≈0.86 屏高/可上拉/可滚动）；sheet 内大封面/标题/作者/来源+安全/来源标签/自定义标签/备注；X/关闭/遮罩/返回可关；详情无编辑入口；返回保留滚动',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      final Finder firstCard = _card('allAges', 'rainy-rereads');
      final double plazaOffsetBefore = _scrollOffset(
        tester,
        _feedScrollable('feed-allAges'),
      );
      await tester.tap(firstCard);
      await tester.pumpAndSettle();

      expect(find.text('清单详情'), findsOneWidget);
      expect(find.textContaining('不赶进度的那种重读'), findsOneWidget);
      expect(find.text('共 6 条'), findsWidgets);
      expect(find.text('本档仅展示全年龄条目，已为你自动筛选。'), findsNothing);

      // ── 条目区：已下载整卡观感（大封面 100.64×148、无 01/02 序号、无 chevron）。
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
      expect(
        find.byKey(
          const ValueKey<String>('detail-item-expand-0'),
          skipOffstage: false,
        ),
        findsNothing,
        reason: 'R3 已删除行尾 chevron',
      );
      expect(
        find.byKey(
          const ValueKey<String>('detail-item-details-0'),
          skipOffstage: false,
        ),
        findsNothing,
        reason: 'R3 已删除内联展开区',
      );
      expect(find.text('展开'), findsNothing);
      expect(find.text('收起'), findsNothing);
      expect(
        find.descendant(
          of: _detailItem(0),
          matching: find.byTooltip('发布者写了备注'),
        ),
        findsOneWidget,
        reason: '有备注的条目在底栏（来源 badge 左侧）显示备注图标',
      );
      // R4/R5 卡片：无「第 N 条」、无安全角标；左下来源 ID，右下来源 badge。
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('第 1 条')),
        findsNothing,
      );
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('全年龄')),
        findsNothing,
        reason: 'R4 已移除卡片安全角标（安全信息只在 sheet）',
      );
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('kc10482')),
        findsOneWidget,
        reason: '卡片左下应显示 sourceId',
      );
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('Komiic')),
        findsOneWidget,
        reason: '卡片右下应显示 sourceName 来源 badge',
      );
      // R5：备注图标在底栏（来源 badge 左侧）恢复；无备注条目不显示。
      expect(
        find.descendant(
          of: _detailItem(0),
          matching: find.byTooltip('发布者写了备注'),
        ),
        findsOneWidget,
      );
      // 作品标签默认最多 2 行：尾部标签只在 sheet 出现。
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('旧书店')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: _detailItem(0), matching: find.text('周末')),
        findsNothing,
        reason: '作品标签默认最多 2 行，第 3 行起的标签不在卡片显示',
      );
      expect(tester.getSize(_detailItem(0)).height, greaterThanOrEqualTo(48));

      // ── 点整卡 → 大面积底部 sheet：初始 0.86、可上拉到 0.94、内容可滚动。
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      final DraggableScrollableSheet draggable =
          tester.widget<DraggableScrollableSheet>(
        find.byType(DraggableScrollableSheet),
      );
      expect(draggable.initialChildSize, 0.86);
      expect(draggable.minChildSize, 0.50);
      expect(draggable.maxChildSize, 0.94);
      final double initialHeight = tester.getSize(_sheet()).height;
      expect(
        initialHeight,
        greaterThanOrEqualTo(844 * 0.8),
        reason: 'sheet 初始高度应 ≥ 0.8 屏',
      );
      await tester.drag(
        find.descendant(
          of: _sheet(),
          matching: find.byType(SingleChildScrollView),
        ),
        const Offset(0, -200),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getSize(_sheet()).height,
        greaterThan(initialHeight),
        reason: '上拉应把 sheet 拉高（最大 0.94）',
      );
      expect(
        find.descendant(of: _sheet(), matching: find.byType(Scrollable)),
        findsWidgets,
      );

      // ── sheet 内容：大封面 / 标题 / 作者 / 来源·类别 / 安全徽标 / 来源标签 /
      // 自定义标签 / 清单备注 / 底部两个动作。
      expect(
        tester.widget<Text>(find.byKey(_sheetTitleKey)).data,
        '猫与旧书店',
      );
      expect(find.descendant(of: _sheet(), matching: find.text('林见鹿')), findsOneWidget);
      expect(
        find.descendant(of: _sheet(), matching: find.text('Komiic · 短篇')),
        findsOneWidget,
        reason: 'sheet header meta 行用 sourceName · tag',
      );
      for (final String text in <String>['Komiic', '本地收藏', '短篇', '全年龄', '旧书店']) {
        expect(
          find.descendant(
            of: find.byKey(_sheetSourceTagsKey),
            matching: find.text(text),
          ),
          findsOneWidget,
          reason: '来源标签组应含「$text」',
        );
      }
      // 卡片上被 2 行上限隐藏的尾部作品标签，在 sheet 里应完整出现。
      expect(
        find.descendant(
          of: find.byKey(_sheetSourceTagsKey),
          matching: find.text('周末'),
        ),
        findsOneWidget,
        reason: '作品标签尾部标签只在 sheet 出现',
      );
      for (final String label in <String>['#旧书摊', '#重读']) {
        expect(
          find.descendant(
            of: find.byKey(_sheetCustomLabelsKey),
            matching: find.text(label),
          ),
          findsOneWidget,
        );
      }
      expect(find.byKey(_sheetNoteKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(_sheetNoteKey),
          matching: find.textContaining('旧书摊那几页适合在雨停之前翻完'),
        ),
        findsOneWidget,
      );
      // sheet 底部动作：像已下载 sheet 一样是「查看详情」+「阅读」，没有关闭/编辑按钮。
      expect(find.byKey(_sheetViewDetailKey), findsOneWidget);
      expect(find.byKey(_sheetReadKey), findsOneWidget);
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
        reason: '旧的「关闭」按钮已删除',
      );
      expect(find.byTooltip('关闭漫画详情'), findsOneWidget);
      // 详情是浏览页：sheet 里没有「编辑清单」按钮。
      expect(find.byKey(_sheetEditKey, skipOffstage: false), findsNothing);
      expect(find.text('编辑清单'), findsNothing);

      // ── 关闭/动作：X → 「查看详情」占位 → 「阅读」占位 → 遮罩 → 系统返回。
      await _closeSheetByX(tester);
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      await tester.tap(find.byKey(_sheetViewDetailKey));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing);
      expect(find.text('预览占位：将打开来源作品详情页'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 2400));
      await tester.pumpAndSettle();
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      await tester.tap(find.byKey(_sheetReadKey));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing);
      expect(find.text('预览占位：将进入阅读页'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 2400));
      await tester.pumpAndSettle();
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      await tester.tapAt(const Offset(195, 24));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing, reason: '点遮罩应关闭 sheet');
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing, reason: '系统返回应先关 sheet');
      expect(find.text('清单详情'), findsOneWidget);

      // ── 详情是浏览页：没有编辑入口（无 FAB / 无 sheet 编辑按钮）。
      expect(find.text('编辑清单'), findsNothing);
      expect(
        find.byKey(
          const ValueKey<String>('detail-edit-fab'),
          skipOffstage: false,
        ),
        findsNothing,
        reason: '详情页不应有编辑入口',
      );
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      expect(find.byKey(_sheetEditKey, skipOffstage: false), findsNothing);
      expect(find.byKey(_sheetViewDetailKey), findsOneWidget);
      await _closeSheetByX(tester);
      expect(tester.takeException(), isNull);

      // 返回广场：滚动位置保留（仍在首张卡）。
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      expect(find.text('广场'), findsOneWidget);
      expect(firstCard, findsOneWidget);
      expect(
        _scrollOffset(tester, _feedScrollable('feed-allAges')),
        closeTo(plazaOffsetBefore, 0.5),
      );
    },
  );

  testWidgets(
    'R3 混合清单详情（全年龄档）：只显示 3 条（实际 safe 数）；逐条开 sheet 仍无 R18 条目/标签/备注/隐藏数量；R18 档同清单 6 条且第 4 条 sheet 为「仅 R18」+ #成人向',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // 先滚到混合清单并记下广场的滚动位置（进详情后广场路由会 offstage，
      // 就不能再读它的 Scrollable 了）。
      final Finder mixedCard = _card('allAges', 'late-night-pages');
      await tester.scrollUntilVisible(
        mixedCard,
        300,
        scrollable: _feedScrollable('feed-allAges'),
      );
      await tester.pumpAndSettle();
      final double offset = _scrollOffset(
        tester,
        _feedScrollable('feed-allAges'),
      );
      expect(offset, greaterThan(0));
      await tester.tap(mixedCard);
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);

      expect(find.text('本档仅展示全年龄条目，已为你自动筛选。'), findsOneWidget);
      expect(find.text('本档 3 条'), findsOneWidget);
      expect(find.textContaining('6 条'), findsNothing);
      expect(find.text('月亮背面'), findsNothing);
      expect(find.text('晚班车第七节车厢'), findsNothing);
      expect(find.text('落日之后才开门的书店'), findsNothing);
      expect(find.textContaining('成人向'), findsNothing);
      expect(find.textContaining('R18'), findsNothing);

      // 逐条开 sheet：3 条安全条目；sheet 里也只有 safe 内容，第 4 条不存在。
      const List<String> safeTitles = <String>['雨夜慢车', '星星落下的夜晚', '旧唱片店'];
      for (int i = 0; i < 3; i++) {
        await tester.scrollUntilVisible(
          _detailItem(i),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(_detailItem(i));
        await tester.pumpAndSettle();
        expect(_sheet(), findsOneWidget, reason: '第 ${i + 1} 条应能打开 sheet');
        expect(
          tester.widget<Text>(find.byKey(_sheetTitleKey)).data,
          safeTitles[i],
        );
        expect(
          find.descendant(
            of: find.byKey(_sheetSourceTagsKey),
            matching: find.text('全年龄'),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('成人向'), findsNothing);
        expect(find.textContaining('R18'), findsNothing);
        // 备注：第 1 条（雨夜慢车）有、第 2 条（星星落下的夜晚）没有。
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
        reason: '全年龄档混合清单只有 3 条 safe 条目（旧注释的 4 条是错的）',
      );
      expect(find.textContaining('成人向'), findsNothing);
      expect(find.textContaining('6 条'), findsNothing);
      for (final String r18Title in <String>[
        '月亮背面',
        '晚班车第七节车厢',
        '落日之后才开门的书店',
        '午夜便利店',
        '雨停之前别回去',
        '最后一班渡轮',
      ]) {
        // 用默认 Finder（跳过 offstage）：skipOffstage:false 会连广场路由里
        // 隐藏的 R18 feed 一起遍历（IndexedStack 子级仍构建），那是另一档
        // 的常驻内容，不是本详情页渲染出来的东西。
        expect(
          find.text(r18Title),
          findsNothing,
          reason: '全年龄档详情页不应渲染 R18 条目：$r18Title',
        );
      }
      expect(tester.takeException(), isNull);

      // 返回广场：滚动位置保留在混合清单处。
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      expect(mixedCard, findsOneWidget);
      expect(
        _scrollOffset(tester, _feedScrollable('feed-allAges')),
        closeTo(offset, 0.5),
        reason: '返回广场应保留滚动位置',
      );

      // ── R18 档：同一份混合清单显示全部 6 条，含 R18 条目；第 4 条 sheet 为「仅 R18」。
      await tester.tap(find.byKey(_r18ShelfKey));
      await tester.pumpAndSettle();
      await _openDetailFromCard(
        tester,
        'feed-r18',
        'share-card-r18-late-night-pages',
      );
      expect(find.text('本档仅展示全年龄条目，已为你自动筛选。'), findsNothing);
      expect(find.text('共 6 条'), findsWidgets);
      expect(find.text('含 R18 条目'), findsOneWidget);
      await tester.scrollUntilVisible(
        _detailItem(3),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('月亮背面'), findsOneWidget);
      await tester.tap(_detailItem(3));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(_sheetTitleKey)).data,
        '月亮背面',
      );
      expect(
        find.descendant(
          of: find.byKey(_sheetSourceTagsKey),
          matching: find.text('仅 R18'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(_sheetCustomLabelsKey),
          matching: find.text('#成人向'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(_sheetNoteKey),
        findsNothing,
        reason: '月亮背面没有备注，不应出现清单备注区',
      );
      await _closeSheetByX(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('预览控制：错误重试、空态新建、离线缓存、加载骨架、深色模式（深色下进详情展开条目）', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(const SharePlazaPreviewApp());
    await tester.pumpAndSettle();

    // ── 错误态 → 重试 → 骨架 → 有内容。
    await _openPreview(tester);
    await tester.tap(find.byKey(const ValueKey<String>('preview-state-error')));
    await tester.pumpAndSettle();
    await _closePreview(tester);
    await tester.pumpAndSettle();
    expect(
      _inFeed('feed-allAges', find.text('清单没能铺开')),
      findsOneWidget,
    );
    expect(_inFeed('feed-allAges', find.text('再试一次')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(_inFeed('feed-allAges', find.text('再试一次')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(_skeletonCardKey), findsWidgets);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
    expect(_inFeed('feed-allAges', find.text('清单没能铺开')), findsNothing);
    expect(
      _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    // ── 空态 → 新建清单 → 真实编辑器 → 返回仍为空态。
    await _openPreview(tester);
    await tester.tap(find.byKey(const ValueKey<String>('preview-state-empty')));
    await tester.pumpAndSettle();
    await _closePreview(tester);
    await tester.pumpAndSettle();
    expect(_inFeed('feed-allAges', find.text('广场还空着')), findsOneWidget);
    expect(_inFeed('feed-allAges', find.text('新建清单')), findsOneWidget);
    await tester.tap(_inFeed('feed-allAges', find.text('新建清单')));
    await tester.pumpAndSettle();
    expect(find.text('保存草稿'), findsWidgets);
    expect(find.text('清单信息'), findsOneWidget);
    Navigator.of(tester.element(find.byType(Scaffold).first)).pop();
    await tester.pumpAndSettle();
    expect(_inFeed('feed-allAges', find.text('广场还空着')), findsOneWidget);

    // ── 离线缓存：提示条 + 卡片；点重新加载 → 骨架 → 有内容。
    await _openPreview(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('preview-state-offline')),
    );
    await tester.pumpAndSettle();
    await _closePreview(tester);
    await tester.pumpAndSettle();
    expect(
      _inFeed('feed-allAges', find.text('离线缓存 · 上次保存的清单')),
      findsOneWidget,
    );
    expect(
      _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
      findsOneWidget,
    );
    await tester.tap(_inFeed('feed-allAges', find.byTooltip('重新加载')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(_skeletonCardKey), findsWidgets);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
    expect(
      _inFeed('feed-allAges', find.text('离线缓存 · 上次保存的清单')),
      findsNothing,
    );
    expect(
      _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
      findsOneWidget,
    );

    // ── 加载中：骨架屏（不是转圈），再切回有内容。
    await _openPreview(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('preview-state-loading')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await _closePreview(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(_skeletonCardKey), findsWidgets);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
    await _openPreview(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('preview-state-content')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await _closePreview(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.byKey(_skeletonCardKey), findsNothing);
    expect(
      _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
      findsOneWidget,
    );

    // ── 深色模式：切换后不破版；深色下进详情、展开条目也正常。
    await _openPreview(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('preview-theme-dark')),
    );
    await tester.pumpAndSettle();
    expect(find.text('深色纸面'), findsOneWidget);
    await _closePreview(tester);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final BuildContext scaffoldContext = tester.element(
      find.byType(Scaffold).first,
    );
    expect(Theme.of(scaffoldContext).brightness, Brightness.dark);
    expect(
      _inFeed('feed-allAges', find.text('雨天适合重读的六本旧书')),
      findsOneWidget,
    );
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
    expect(tester.takeException(), isNull, reason: '深色下条目详情 sheet 不应溢出');
    await _closeSheetByX(tester);
    await tester.tap(find.byTooltip('返回广场'));
    await tester.pumpAndSettle();
    expect(find.text('广场'), findsOneWidget);
    expect(_card('allAges', 'rainy-rereads'), findsOneWidget);
  });

  testWidgets(
    'R6 侧栏入口 → 二级集合页：空态/收藏联动/最近新在前/按档过滤/发布须知',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // 空态：入口行显示空态文案；旧的内联区段 key 已不存在。
      await _tapTitleToOpenDrawer(tester);
      expect(
        find.byKey(const ValueKey<String>('plaza-drawer-account')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey<String>('plaza-drawer-admin')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('plaza-drawer-admin-pending')),
        findsOneWidget,
      );
      final Finder savedEntry = find.byKey(
        const ValueKey<String>('plaza-drawer-saved-entry'),
      );
      final Finder recentEntry = find.byKey(
        const ValueKey<String>('plaza-drawer-recent-entry'),
      );
      expect(savedEntry, findsOneWidget);
      expect(recentEntry, findsOneWidget);
      expect(
        find.descendant(of: savedEntry, matching: find.text('还没有收藏清单')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: recentEntry, matching: find.text('还没有最近看过')),
        findsOneWidget,
      );
      for (final String old in <String>[
        'plaza-drawer-saved-section',
        'plaza-drawer-recent-section',
        'plaza-drawer-saved-empty',
        'plaza-drawer-recent-empty',
      ]) {
        expect(
          find.byKey(ValueKey<String>(old), skipOffstage: false),
          findsNothing,
          reason: '旧的内联区段/空态 key 已删除：$old',
        );
      }
      // 入口 → 空态集合页。
      await tester.tap(savedEntry);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('plaza-collection-page')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('plaza-collection-empty')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey<String>('plaza-collection-back')));
      await tester.pumpAndSettle();
      expect(find.text('广场'), findsOneWidget);

      // 书签收藏 + 打开即进最近：入口计数出现 → 收藏集合页卡片 → 详情取消收藏 → 空态。
      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('收藏这份清单'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      await _tapTitleToOpenDrawer(tester);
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
      final Finder savedCard = find.byKey(
        const ValueKey<String>('plaza-collection-item-rainy-rereads'),
      );
      expect(savedCard, findsOneWidget);
      await tester.tap(savedCard);
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
      expect(find.byTooltip('取消收藏'), findsOneWidget, reason: '书签共享态');
      await tester.tap(find.byTooltip('取消收藏'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('plaza-collection-page')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey<String>('plaza-collection-back')));
      await tester.pumpAndSettle();
      // 集合页是打开时的快照：退回抽屉重新进入才看到取消收藏后的空态。
      await _tapTitleToOpenDrawer(tester);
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
      await tester.tap(find.byKey(const ValueKey<String>('plaza-collection-back')));
      await tester.pumpAndSettle();

      // 再看一份混合清单 → 最近集合页：新在前、全年龄 3 条。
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
      await _tapTitleToOpenDrawer(tester);
      await tester.tap(recentEntry);
      await tester.pumpAndSettle();
      final Finder recentLate = find.byKey(
        const ValueKey<String>('plaza-collection-item-late-night-pages'),
      );
      final Finder recentRainy = find.byKey(
        const ValueKey<String>('plaza-collection-item-rainy-rereads'),
      );
      expect(recentLate, findsOneWidget);
      expect(recentRainy, findsOneWidget);
      expect(
        tester.getRect(recentLate).top,
        lessThan(tester.getRect(recentRainy).top),
        reason: '最近看过应新的在前',
      );
      expect(
        _countBadge('late-night-pages'),
        findsOneWidget,
        reason: '最近看过的混合清单条数应按全年龄档的 3 条',
      );
      expect(
        find.descendant(
          of: recentLate,
          matching: find.textContaining('6 条'),
        ),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey<String>('plaza-collection-back')));
      await tester.pumpAndSettle();

      // 发布须知仍从侧栏进入。
      await _tapTitleToOpenDrawer(tester);
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-drawer-notes-button')),
      );
      await tester.pumpAndSettle();
      expect(find.text('两档可见范围'), findsOneWidget);
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();
      expect(find.text('广场'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'R6 收藏/最近集合页按档位过滤：R18-only 在全年龄档与 R18 关闭时隐藏、R18 档显示；混合清单条数 6↔3',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // R18 档：收藏仅 R18 首张 + 打开混合清单 → 最近。
      await tester.tap(find.byKey(_r18ShelfKey));
      await tester.pumpAndSettle();
      await tester.tap(_card('r18', 'midnight-screening'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('收藏这份清单'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        _card('r18', 'late-night-pages'),
        300,
        scrollable: _feedScrollable('feed-r18'),
      );
      await tester.pumpAndSettle();
      await tester.tap(_card('r18', 'late-night-pages'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      await _tapTitleToOpenDrawer(tester);
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-drawer-recent-entry')),
      );
      await tester.pumpAndSettle();
      final Finder recentLateR18 = find.byKey(
        const ValueKey<String>('plaza-collection-item-late-night-pages'),
      );
      expect(recentLateR18, findsOneWidget);
      expect(
        _countBadge('late-night-pages'),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey<String>('plaza-collection-item-midnight-screening'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey<String>('plaza-collection-back')));
      await tester.pumpAndSettle();

      // 切全年龄：收藏集合空（仅 R18-only），最近集合只剩混合清单 3 条。
      await tester.tap(find.byKey(_allAgesShelfKey));
      await tester.pumpAndSettle();
      await _tapTitleToOpenDrawer(tester);
      final Finder savedEntry = find.byKey(
        const ValueKey<String>('plaza-drawer-saved-entry'),
      );
      expect(
        find.descendant(of: savedEntry, matching: find.text('还没有收藏清单')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-drawer-recent-entry')),
      );
      await tester.pumpAndSettle();
      final Finder recentLate = find.byKey(
        const ValueKey<String>('plaza-collection-item-late-night-pages'),
      );
      expect(recentLate, findsOneWidget);
      expect(
        _countBadge('late-night-pages'),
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
      await tester.tap(find.byKey(const ValueKey<String>('plaza-collection-back')));
      await tester.pumpAndSettle();

      // 切回 R18：收藏集合重新出现 midnight-screening。
      await tester.tap(find.byKey(_r18ShelfKey));
      await tester.pumpAndSettle();
      await _tapTitleToOpenDrawer(tester);
      await tester.tap(savedEntry);
      await tester.pumpAndSettle();
      expect(
        find.byKey(
          const ValueKey<String>('plaza-collection-item-midnight-screening'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey<String>('plaza-collection-back')));
      await tester.pumpAndSettle();

      // 关闭 R18：抽屉无 R18-only（收藏入口空态；最近集合只余全年龄可见项）。
      await _openPreview(tester);
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      await _closePreview(tester);
      await tester.pumpAndSettle();
      await _tapTitleToOpenDrawer(tester);
      expect(
        find.descendant(of: savedEntry, matching: find.text('还没有收藏清单')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-drawer-recent-entry')),
      );
      await tester.pumpAndSettle();
      final Finder recentLateOff = find.byKey(
        const ValueKey<String>('plaza-collection-item-late-night-pages'),
      );
      expect(recentLateOff, findsOneWidget);
      expect(
        _countBadge('late-night-pages'),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey<String>('plaza-collection-item-midnight-screening'),
          skipOffstage: false,
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'R5 宽屏（900×800，≥720）：点卡弹出右侧栏面板而非底部 sheet（宽 400、高满屏）；X/关闭/遮罩/返回可关；无编辑入口',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(900, 800));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '宽屏首屏不应溢出');

      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
      // 详情是浏览页：宽屏也没有编辑入口（无 FAB / 无底部编辑栏）。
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
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();

      expect(_sheet(), findsOneWidget);
      expect(
        find.byType(DraggableScrollableSheet),
        findsNothing,
        reason: '宽屏用右侧栏面板，不用底部可拖拽 sheet',
      );
      final Rect panel = tester.getRect(_sheet());
      expect(panel.right, closeTo(900, 0.5));
      expect(panel.left, closeTo(900 - 400, 0.5));
      expect(panel.width, closeTo(400, 0.5));
      expect(panel.top, closeTo(0, 0.5));
      expect(panel.bottom, closeTo(800, 0.5));
      expect(tester.widget<Text>(find.byKey(_sheetTitleKey)).data, '猫与旧书店');

      // X 关。
      await _closeSheetByX(tester);
      // 再开：底部「查看详情」→ 面板关闭 + 占位 SnackBar。
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      await tester.tap(find.byKey(_sheetViewDetailKey));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing);
      expect(find.text('预览占位：将打开来源作品详情页'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 2400));
      await tester.pumpAndSettle();
      // 再开：点左侧遮罩关。
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      await tester.tapAt(const Offset(100, 400));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing, reason: '点遮罩应关闭宽屏面板');
      // 再开：系统返回先关面板、详情仍在。
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing, reason: '系统返回应先关宽屏面板');
      expect(find.text('清单详情'), findsOneWidget);
      // 宽屏面板同样无编辑入口，只能关闭。
      expect(find.text('编辑清单'), findsNothing);
      await tester.tap(_detailItem(0));
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      expect(find.byKey(_sheetEditKey, skipOffstage: false), findsNothing);
      expect(find.byKey(_sheetViewDetailKey), findsOneWidget);
      expect(find.byKey(_sheetReadKey), findsOneWidget);
      await _closeSheetByX(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'R5 侧栏账号块 → 我的页（管理员标/统计/列表）；详情作者块 → 作者用户页（他人无管理员标）；均为浏览页无编辑入口',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      // 侧栏账号块：整块可点、显示管理员标。
      await _tapTitleToOpenDrawer(tester);
      final Finder account = find.byKey(
        const ValueKey<String>('plaza-drawer-account'),
      );
      expect(account, findsOneWidget);
      expect(tester.getSize(account).height, greaterThanOrEqualTo(48));
      expect(
        find.byKey(const ValueKey<String>('plaza-drawer-admin-badge')),
        findsOneWidget,
      );
      await tester.tap(account);
      await tester.pumpAndSettle();
      expect(_drawer(), findsNothing, reason: '点账号块应先关侧栏');
      expect(
        find.byKey(const ValueKey<String>('user-profile-page')),
        findsOneWidget,
      );
      expect(find.text('我的页'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('user-profile-admin-badge')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey<String>('user-profile-username')),
            )
            .data,
        '晚风收件箱',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey<String>('user-profile-id')),
            )
            .data,
        'GitHub ID · 10024817',
      );
      expect(
        find.descendant(
          of: find.byKey(
            const ValueKey<String>('user-profile-published-count'),
          ),
          matching: find.text('2'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey<String>('user-profile-list-after-work-light'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('user-profile-list-goodbye-letters')),
        findsOneWidget,
      );
      expect(find.text('编辑清单'), findsNothing);

      // 用户页卡片 → 详情（浏览）→ 返回用户页。
      await tester.tap(
        find.byKey(const ValueKey<String>('user-profile-list-after-work-light')),
      );
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
      await tester.tap(find.byTooltip('返回广场'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('user-profile-page')),
        findsOneWidget,
      );

      // 返回广场。
      await tester.tap(find.byKey(const ValueKey<String>('user-profile-back')));
      await tester.pumpAndSettle();
      expect(find.text('广场'), findsOneWidget);

      // 详情作者块 → 作者用户页（他人：无管理员标）。
      await tester.tap(_card('allAges', 'rainy-rereads'));
      await tester.pumpAndSettle();
      final Finder authorBlock = find.byKey(
        const ValueKey<String>('detail-author-block'),
      );
      expect(authorBlock, findsOneWidget);
      expect(tester.getSize(authorBlock).height, greaterThanOrEqualTo(48));
      await tester.tap(authorBlock);
      await tester.pumpAndSettle();
      expect(find.text('用户页'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('user-profile-admin-badge')),
        findsNothing,
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey<String>('user-profile-username')),
            )
            .data,
        '纸灯',
      );
      expect(
        find.descendant(
          of: find.byKey(
            const ValueKey<String>('user-profile-published-count'),
          ),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('user-profile-list-rainy-rereads')),
        findsOneWidget,
      );
      expect(find.text('编辑清单'), findsNothing);
      await tester.tap(find.byKey(const ValueKey<String>('user-profile-back')));
      await tester.pumpAndSettle();
      expect(find.text('清单详情'), findsOneWidget);
    },
  );

  testWidgets(
    'R7 齿轮 → 广场设置页（R18 开关/标签行数选项/返回）；侧栏管理入口 → 管理页（管理员）',
    (WidgetTester tester) async {
      await _setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(const SharePlazaPreviewApp());
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-settings-button')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('plaza-settings-page')),
        findsOneWidget,
      );
      for (final String key in <String>[
        'settings-r18-switch',
        'settings-tag-rows-2',
        'settings-tag-rows-3',
        'settings-tag-rows-unlimited',
        'settings-publish-notes',
      ]) {
        expect(find.byKey(ValueKey<String>(key)), findsOneWidget, reason: key);
      }
      // 设置里关闭 R18 → 返回广场后 R18 段消失；再开回来恢复。
      await tester.tap(find.byKey(const ValueKey<String>('settings-r18-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('plaza-settings-back')));
      await tester.pumpAndSettle();
      expect(find.text('广场'), findsOneWidget);
      expect(find.byKey(_r18ShelfKey), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-settings-button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('settings-r18-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('plaza-settings-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(_r18ShelfKey), findsOneWidget);

      // 侧栏管理入口（仅管理员可见）→ 管理页 → 返回广场。
      await _tapTitleToOpenDrawer(tester);
      expect(
        find.byKey(const ValueKey<String>('plaza-drawer-admin')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('plaza-drawer-admin')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('admin-page')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('admin-tab-reports')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('admin-tab-removed')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('admin-tab-banned')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey<String>('admin-back')));
      await tester.pumpAndSettle();
      expect(find.text('广场'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
