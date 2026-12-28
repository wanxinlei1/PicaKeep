/// 065 P0b：下载管理器卡面 = `DownloadedComicTile` 详细档 + 进度区 + 收藏夹同款选中框。
///
/// ## 本文件守的契约（逐条对应计划 §7）
///
/// 1. `download-selection-*`（`ComicSelectionFrame.frameKey` 的 `DecoratedBox`）与
///    `download-card-*`（卡片 `ClipRRect`）Rect **完全相等** —— 框贴卡边、零内缝；
/// 2. 装饰 1.2 @ primary 75%、fill primary 14%、radius 16、无渐变无阴影；
/// 3. 卡片是**详细档** `DownloadedComicTile`：标题、章节行（多章）、进度区都在，
///    作者/标签/id 这些取不到的槽位**不渲染空行**；来源标（070 起）**不在底部
///    角标位**（`type == null`），而是进度区顶部单独一行、位于进度文案上方；
/// 4. 进度区 = 来源标（`download-source-badge-*`，10pt、**右对齐**，072）→ 文案
///    （10pt，072）→ `PkProgressBar`（`download-progress-*`，4dp 胶囊），自上而下；
/// 5. 操作区非多选态可点、多选态隐藏，且隐藏前后 `download-card-*` 的 Rect
///    **完全相等**（R14：`Expanded` 变宽 50 不影响卡片外框）；
/// 6. 390×844 / 800×400 / 1.3 倍字号三档 `takeException() == null`；
/// 7. 070：卡片高 **160**（列表 item 164 = 160 + margin 2+2，与已下载页同高）；
/// 单章底部无第二行「已下载 x/y」，多章章节行保留（`_buildFooter` 空则整行不占高）。
///
/// ## 两条不能省的写法
///
/// - **断言终态前先推进动画**：`ComicSelectionFrame` 的 160ms 过渡会让
///   `border.color.a` 停在中间值，必须 `pump(200ms)`。
/// - **`frameKey` 常驻**（R13）：未选中时 `download-selection-*` 也在树里，只把
///   颜色置透明。判断"是否选中"读装饰的 alpha，不要用 `findsNothing`。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/progress_bar.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/pages/downloading/downloading_page.dart';

class _Queue extends OnlineDownloadManager {
  _Queue(this.items) : super.forTesting(downloadRoot: '');

  final List<OnlineDownloadTask> items;
  final pausedIds = <String>[];
  final resumedIds = <String>[];
  final cancelledIds = <String>[];
  final removedIds = <String>[];

  @override
  List<OnlineDownloadTask> get tasks => List.of(items);

  @override
  void pauseOne(String id) {
    pausedIds.add(id);
    items.firstWhere((task) => task.id == id).paused = true;
    version.value++;
  }

  @override
  void resumeOne(String id) {
    resumedIds.add(id);
    items.firstWhere((task) => task.id == id).paused = false;
    version.value++;
  }

  @override
  void cancelAll(List<String> ids) {
    cancelledIds.addAll(ids);
    for (final task in items.where((task) => ids.contains(task.id))) {
      task.cancelled = true;
    }
    version.value++;
  }

  @override
  void removeAll(List<String> ids) {
    removedIds.addAll(ids);
    items.removeWhere((task) => ids.contains(task.id));
    version.value++;
  }
}

OnlineDownloadTask _task(String id, String title) {
  return OnlineDownloadTask.picacg(
    comic: PicacgComicItem.fromApi(
      json: {'_id': id, 'title': title},
      eps: List.generate(44, (index) => '${index + 1}'),
      recommendation: const [],
    ),
  )
    ..totalEps = 44
    ..chapterIndexes = List.generate(12, (index) => index)
    ..currentEp = 2
    ..currentEpName = '02'
    ..totalPages = 10
    ..currentPage = 3;
}

/// 判断 [inner] 是否完整落在 [outer] 内。
///
/// `Rect.contains` 只接受 `Offset`，且右/下边界是开区间 —— 贴边时用裸
/// `contains` 会假红。这里把外框按 eps 膨胀后比较内框的两个角点。
bool _containsRect(Rect outer, Rect inner) {
  final inflated = outer.inflate(0.01);
  return inflated.contains(inner.topLeft) &&
      inflated.contains(inner.bottomRight);
}

/// 带输入法/主题的最小宿主；`textScale` 用于 1.3 倍字号回归。
Widget _app(Widget home, {double textScale = 1}) {
  return MaterialApp(
    theme: ThemeData(colorSchemeSeed: Colors.purple),
    home: textScale == 1
        ? home
        : MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
            child: home,
          ),
  );
}

void main() {
  testWidgets('多选整卡框：Rect 相等 / radius 16 / 1.2@75% / fill .14 / 无渐变',
      (tester) async {
    final manager = _Queue([
      _task('first', 'First queue item'),
      _task('second', 'Second queue item'),
    ]);
    addTearDown(manager.version.dispose);
    final theme = ThemeData(colorSchemeSeed: Colors.purple);
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: DownloadingPage(manager: manager),
    ));
    await tester.pumpAndSettle();

    // 章节行（详细档 `size` 槽位）：两卡都有。
    expect(find.text('第 2/12 章：02'), findsNWidgets(2));

    // 非多选态：框常驻但全透明（R13）。
    final idleFrame = tester.widget<DecoratedBox>(
      find.byKey(const ValueKey('download-selection-first')),
    );
    final idleDecoration = idleFrame.decoration as BoxDecoration;
    expect(idleDecoration.color!.a, 0,
        reason: '未选中时装饰层仍在树里，只把填充置透明');
    expect((idleDecoration.border! as Border).top.color.a, 0);
    expect((idleDecoration.border! as Border).top.width, 1.2,
        reason: '描边宽度必须常驻 —— border: null → 非 null 会让 tween 失败并跳布局');

    await tester.longPress(find.text('First queue item'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('已选择 1 个项目'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
    expect(find.byIcon(Icons.more_horiz), findsOneWidget);
    expect(find.byIcon(Icons.close), findsOneWidget);
    expect(tester.widget<AppBar>(find.byType(AppBar)).backgroundColor,
        theme.colorScheme.primaryContainer);

    final frameKey = find.byKey(const ValueKey('download-selection-first'));
    final cardKey = find.byKey(const ValueKey('download-card-first'));
    expect(cardKey, findsOneWidget);
    expect(frameKey, findsOneWidget);

    // R16：新结构里装饰层是卡片的**祖先**（065 把框移到了卡片外面）。
    expect(find.descendant(of: frameKey, matching: cardKey), findsOneWidget,
        reason: 'download-selection-*（DecoratedBox）必须是 download-card-* 的祖先');

    final cardRect = tester.getRect(cardKey);
    expect(cardRect.width, greaterThan(300),
        reason: '卡片本身必须仍然是整行宽（列表项，不是小角标）');
    expect(tester.getRect(frameKey), cardRect,
        reason: '框必须贴卡片外沿：装饰层 Rect 与卡片 Rect 完全相等');

    final decoration =
        tester.widget<DecoratedBox>(frameKey).decoration as BoxDecoration;
    expect(decoration.borderRadius, BorderRadius.circular(16),
        reason: '圆角与卡片 ClipRRect 同为 16');
    final border = decoration.border! as Border;
    expect(border.top.width, 1.2, reason: '描边 1.2（055 的 1.6 已废弃）');
    expect(border.top.color.a, moreOrLessEquals(0.75, epsilon: 0.001),
        reason: '描边 primary@75%');
    expect(decoration.color!.a, moreOrLessEquals(0.14, epsilon: 0.001),
        reason: '填充 primary@14%（055 的 .22 已废弃）');
    expect(decoration.gradient, isNull, reason: '无渐变：旧的 .14→.28 竖向渐变已废弃');
    expect(decoration.boxShadow, isNull, reason: '无阴影');

    // 卡片高度写死 160（与已下载页卡片同高），列表 item = 160 + margin 2+2 = 164。
    expect(cardRect.height, moreOrLessEquals(160, epsilon: 0.01));

    // 字段全在框内（封面是详细档的内缩封面，不是旧的 84 贴边封面）。
    final cover = find.byKey(const ValueKey('download-cover-first'));
    expect(cover, findsOneWidget);
    expect(_containsRect(cardRect, tester.getRect(cover)), isTrue,
        reason: '封面必须完整落在卡片内');
    final progress = find.byKey(const ValueKey('download-progress-first'));
    expect(_containsRect(cardRect, tester.getRect(progress)), isTrue,
        reason: '进度条必须完整落在卡片内');

    await tester.tap(find.text('Second queue item'));
    await tester.pumpAndSettle();
    expect(find.text('已选择 2 个项目'), findsOneWidget);
    await tester.tap(find.text('First queue item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Second queue item'));
    await tester.pumpAndSettle();
    expect(find.text('下载管理器'), findsOneWidget);
    expect(find.byIcon(Icons.more_horiz), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('管理器卡片是详细档：标题/章节行/来源标/进度区，作者与标签不渲染',
      (tester) async {
    final manager = _Queue([
      _task('first', 'First queue item'),
      _task('second', 'Second queue item'),
    ]);
    addTearDown(manager.version.dispose);
    await tester.pumpWidget(_app(DownloadingPage(manager: manager)));
    await tester.pumpAndSettle();

    expect(find.byType(DownloadedComicTile), findsNWidgets(2),
        reason: '管理器复用的是同一张 `DownloadedComicTile`');

    // 详细档专属信息：标题 / 章节行 / 来源标 / 进度区。
    expect(find.text('First queue item'), findsOneWidget);
    expect(find.text('第 2/12 章：02'), findsNWidgets(2));
    expect(find.text('哔咔'), findsNWidgets(2),
        reason: 'sourceKey=picacg → 来源标文案「哔咔」');
    expect(find.byKey(const ValueKey('download-progress-first')), findsOneWidget);

    // R21：`OnlineDownloadTask` 没有 author/tags，**不得**为了贴近预览而伪造。
    for (final element in find.byType(DownloadedComicTile).evaluate()) {
      final tile = element.widget as DownloadedComicTile;
      expect(tile.author, isEmpty);
      expect(tile.tag, isEmpty);
      expect(tile.descriptionLeading, isNull);
      expect(tile.isFavoriteOverride, isFalse,
          reason: '必须显式 false：否则每卡走 8 次 isComicFavorited 并画绿标（R18）');
      expect(tile.forceDetailedMode, isTrue);
      expect(tile.coverKey, isNotNull);
      // 070：来源标搬到进度区顶部后，底部角标位必须彻底留空。
      expect(tile.type, isNull,
          reason: '070：底部来源角标已废弃，type 必须为 null');
    }

    // 进度区规格（066 A1 的最终验收落点）。
    final bar = tester.widget<PkProgressBar>(
      find.byKey(const ValueKey('download-progress-first')),
    );
    expect(bar.value, moreOrLessEquals(0.025, epsilon: 0.0001),
        reason: 'value = task.progress：章节任务里 currentEp=2/44、'
            '12 个已选章节已完成 0 个、当前章 3/10 页 → (0 + 0.3) / 12');
    expect(bar.height, kPkProgressHeight, reason: '4dp（规范 §3）');
    expect(bar.radius, isNull, reason: 'null → height/2 = 两端全圆角胶囊');
    expect(bar.color, isNull, reason: 'null → colorScheme.primary');
    expect(bar.trackColor, isNull,
        reason: 'null + 浅色主题 → kPkProgressTrackLight（#E7E0EC）');
    expect(bar.motion, PkProgressMotion.smooth, reason: '指数平滑');
    expect(bar.smoothingTau, const Duration(milliseconds: 250));
    final barRect =
        tester.getRect(find.byKey(const ValueKey('download-progress-first')));
    expect(barRect.height, moreOrLessEquals(4, epsilon: 0.01));

    // 内部局部刷新：`PkProgressBar` 把 `CustomPaint` 包在 `RepaintBoundary` 里，
    // 进度每帧变化只重绘这条，不重建/重绘整张卡片。这里断言该隔离层存在。
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('download-progress-first')),
        matching: find.byType(RepaintBoundary),
      ),
      findsOneWidget,
      reason: '进度条必须有独立的 RepaintBoundary（内部局部刷新，不重绘整卡）',
    );

    // 进度文案 10dp（072 由 8.2 上调）、在条**上方**（两张卡文案相同，取第一张即可）。
    final progressText =
        tester.widget<Text>(find.text('已下载 3/10 · 0 B/s').first);
    expect(progressText.style!.fontSize, moreOrLessEquals(10, epsilon: 0.001),
        reason: '072：进度文案字号 10（8.2 已废弃）');
    final textRect = tester.getRect(find.text('已下载 3/10 · 0 B/s').first);
    expect(textRect.bottom, lessThanOrEqualTo(barRect.top),
        reason: '文案必须在进度条上方');

    // 070：来源标单独一行，位于进度**文案之上**（不是最底部那行、也不与文案同行）。
    final badge = find.byKey(const ValueKey('download-source-badge-first'));
    expect(badge, findsOneWidget, reason: '070：来源标在进度区，不在底部行');
    final badgeRect = tester.getRect(badge);
    expect(badgeRect.bottom, lessThanOrEqualTo(textRect.top),
        reason: '070：来源标必须在进度文案**上方**（单独一行）');
    // 072：右对齐。`Align(centerRight)` 的右边界是 footer 可用宽度右端，而
    // `PkProgressBar` 是 `width: double.infinity`，两者右端恒等 —— 拿条右端做
    // 基准比 `cardRect.right - 常量` 稳：卡片右 padding 24 与操作区 50 都是
    // 上游布局细节，任一变化都会让魔法常量假红（072 计划里的 `cardRect.right - 8`
    // 是预估，实测为 74，见下方 reason）。
    expect(badgeRect.right, moreOrLessEquals(barRect.right, epsilon: 0.5),
        reason: '072：来源标右对齐到内容区右端（与进度条右端同一条竖线）');
    final cardRect = tester.getRect(
      find.byKey(const ValueKey('download-card-first')),
    );
    // 实测：cardRect.right - badgeRect.right = 24（详细档右 padding）+
    // 50（非多选态操作区）= 74；计划 §7 的 -8 不成立，这里锁真实值。
    expect(cardRect.right - badgeRect.right, moreOrLessEquals(74, epsilon: 0.5),
        reason: '072：右端 = 卡右沿 - 24（卡内右 padding）- 50（操作区）');
    expect(badgeRect.left, greaterThan(textRect.left),
        reason: '072：右对齐后来源标左端必须比文案左端更靠右（不再左对齐）');
    expect(_containsRect(barRect, badgeRect), isFalse,
        reason: '来源标不能压在进度条上');
    final badgeText = tester.widget<Text>(
      find.descendant(of: badge, matching: find.text('哔咔')).first,
    );
    expect(badgeText.style!.fontSize, moreOrLessEquals(10, epsilon: 0.001),
        reason: '070：字号保持 10（10 → 11 的放大方向已作废）');
    expect(badgeText.style!.color,
        Theme.of(tester.element(badge)).colorScheme.onTertiaryContainer,
        reason: '070：来源标文字色与卡片角标同款（onTertiaryContainer）');

    expect(tester.takeException(), isNull);
  });

  testWidgets('070：单章任务底部不再有第二行「已下载 x/y」，多章章节行保留',
      (tester) async {
    // 单章：totalEps = 1 → 底部 `size` 传空串，`type` 传 null，整行不占高。
    final single = _task('single', 'Single chapter item')
      ..totalEps = 1
      ..chapterIndexes = null
      ..currentEp = 1
      ..currentEpName = '01'
      ..totalPages = 206
      ..currentPage = 138;
    final multi = _task('multi', 'Multi chapter item');
    final manager = _Queue([single, multi]);
    addTearDown(manager.version.dispose);

    await tester.pumpWidget(_app(DownloadingPage(manager: manager)));
    await tester.pumpAndSettle();

    // 单章：进度文案里仍要有「已下载 138/206」，但**只有这一处**。
    expect(find.text('已下载 138/206 · 0 B/s'), findsOneWidget);
    expect(find.text('已下载 138/206'), findsNothing,
        reason: '070：底部那行重复的「已下载 x/y」必须整行消失');

    // 多章：底部章节行保留（且只在带章节的那张卡上）。
    expect(find.text('第 2/12 章：02'), findsOneWidget);

    // 底部整行不占高：单章卡片里 `已下载 138/206` 这条文案的最低点必须仍
    // 在进度条之上/附近，不会在卡片下半部再冒出一行。
    final singleCard =
        tester.getRect(find.byKey(const ValueKey('download-card-single')));
    final singleBar = tester
        .getRect(find.byKey(const ValueKey('download-progress-single')));
    expect(_containsRect(singleCard, singleBar), isTrue,
        reason: '进度条必须仍在卡片内');
    expect(singleCard.bottom - singleBar.bottom, lessThan(12),
        reason: '070：单章底部无内容时进度区就该贴到卡片底部（不留空行）');

    // 多章卡片底部确实有章节行：它的底边要低于进度条底边。
    final chapterLine = tester.getRect(find.text('第 2/12 章：02'));
    final multiBar =
        tester.getRect(find.byKey(const ValueKey('download-progress-multi')));
    expect(chapterLine.top, greaterThanOrEqualTo(multiBar.bottom),
        reason: '070：多章章节行仍在进度条下方（底部行）');

    expect(tester.takeException(), isNull);
  });

  testWidgets('全局卡片设置选简略档时管理器仍是详细档（forceDetailedMode）',
      (tester) async {
    // `settings[44]` 首段不是 '0'/'3' 时全局卡片走简略档；管理器必须无视它。
    // 只在本用例内改、结束即还原（并行会话读的是同一个全局）。
    final previous = appdata.settings[44];
    appdata.settings[44] = '1,1.0';
    addTearDown(() => appdata.settings[44] = previous);

    final manager = _Queue([_task('first', 'First queue item')]);
    addTearDown(manager.version.dispose);
    await tester.pumpWidget(_app(DownloadingPage(manager: manager)));
    await tester.pumpAndSettle();

    final tile = tester.widget<DownloadedComicTile>(
      find.byType(DownloadedComicTile),
    );
    expect(tile.forceDetailedMode, isTrue);
    // 简略档只有「封面 + 单行标题」，不会有封面锚点、章节行、进度区。
    expect(find.byKey(const ValueKey('download-cover-first')), findsOneWidget,
        reason: '强制详细档时封面锚点存在（简略档没有这层 Container）');
    expect(find.text('第 2/12 章：02'), findsOneWidget,
        reason: '章节行只在详细档渲染');
    expect(find.byKey(const ValueKey('download-progress-first')), findsOneWidget,
        reason: '进度区不能因为全局设置切简略档而消失');
    expect(tester.takeException(), isNull);
  });

  testWidgets('进度区：completed → value 1 且无文案；error → 红字',
      (tester) async {
    final manager = _Queue([
      _task('done', 'Done item')..completed = true,
      _task('boom', 'Boom item')..error = 'JM 图片重组超出安全内存预算，暂时无法处理',
    ]);
    addTearDown(manager.version.dispose);
    await tester.pumpWidget(_app(DownloadingPage(manager: manager)));
    await tester.pumpAndSettle();

    final doneBar = tester.widget<PkProgressBar>(
      find.byKey(const ValueKey('download-progress-done')),
    );
    expect(doneBar.value, 1, reason: 'completed 收尾到 100%');
    expect(find.byKey(const ValueKey('download-progress-boom')), findsOneWidget);

    final errorText = tester.widget<Text>(
      find.textContaining('出错：JM 图片重组超出安全内存预算'),
    );
    final theme = ThemeData(colorSchemeSeed: Colors.purple);
    expect(errorText.style!.color, theme.colorScheme.error,
        reason: '错误文案必须是 colorScheme.error（红）');
    expect(errorText.style!.fontSize, moreOrLessEquals(10, epsilon: 0.001),
        reason: '072：错误文案与普通文案同字号 10');

    // 已完成任务不再显示"已下载 x/y · 速度"这类文案，只留条。
    expect(find.textContaining('已下载 3/10 ·'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('操作区：非多选态可点；多选隐藏且卡片 Rect 完全不变', (tester) async {
    final manager = _Queue([
      _task('first', 'First queue item'),
      _task('second', 'Second queue item'),
    ]);
    addTearDown(manager.version.dispose);
    await tester.pumpWidget(_app(DownloadingPage(manager: manager)));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('download-card-first'));
    final beforeRect = tester.getRect(card);
    final beforeSize = tester.getSize(card);

    // 非多选态：暂停按钮可点（回调进队列）。
    await tester.tap(find.byTooltip('暂停').first);
    await tester.pumpAndSettle();
    expect(manager.pausedIds, ['first']);

    // 置顶按钮同样在操作区。
    expect(find.byTooltip('置顶'), findsWidgets);

    // 进多选后操作区隐藏；卡片 Rect 必须**完全相等**（R14）。
    await tester.longPress(find.text('First queue item'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byTooltip('置顶'), findsNothing, reason: '多选态隐藏操作区');
    expect(find.byTooltip('暂停'), findsNothing);
    expect(tester.getRect(card), beforeRect,
        reason: '多选隐藏 50 宽操作区后，卡片外框 Rect 必须完全相等（宽高与左上角）');
    expect(tester.getSize(card), beforeSize);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择菜单保留全选与各任务操作', (tester) async {
    final manager = _Queue([
      _task('first', 'First queue item'),
      _task('second', 'Second queue item'),
    ]);
    addTearDown(manager.version.dispose);
    await tester.pumpWidget(_app(DownloadingPage(manager: manager)));
    await tester.pumpAndSettle();

    Future<void> choose(String label) async {
      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await tester.longPress(find.text('First queue item'));
    await tester.pumpAndSettle();
    await choose('全选');
    expect(find.text('已选择 2 个项目'), findsOneWidget);
    await choose('暂停所选');
    expect(manager.pausedIds, ['first', 'second']);
    expect(find.text('下载管理器'), findsOneWidget);

    await tester.longPress(find.text('First queue item'));
    await tester.pumpAndSettle();
    await choose('继续所选');
    expect(manager.resumedIds, ['first']);
    await tester.longPress(find.text('First queue item'));
    await tester.pumpAndSettle();
    await choose('取消所选');
    expect(manager.cancelledIds, ['first']);
    await tester.longPress(find.text('First queue item'));
    await tester.pumpAndSettle();
    await choose('从列表移除');
    expect(manager.removedIds, ['first']);
    expect(find.text('First queue item'), findsNothing);
    expect(find.text('Second queue item'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('间距：左右屏边 8、两卡纵向 4（单列）', (tester) async {
    final manager = _Queue([
      _task('first', 'First queue item'),
      _task('second', 'Second queue item'),
    ]);
    addTearDown(manager.version.dispose);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_app(DownloadingPage(manager: manager)));
    await tester.pumpAndSettle();

    final first = tester.getRect(find.byKey(const ValueKey('download-card-first')));
    final second =
        tester.getRect(find.byKey(const ValueKey('download-card-second')));
    expect(first.left, moreOrLessEquals(8, epsilon: 0.01),
        reason: '屏边 = list padding 4 + margin 4 = 8');
    expect(first.right, moreOrLessEquals(390 - 8, epsilon: 0.01));
    expect(second.top - first.bottom, moreOrLessEquals(4, epsilon: 0.01),
        reason: '两卡纵向间距 = 上下 margin 2+2 = 4');
    // 070：卡片 160 + 上下 margin 2+2 = item 164，与已下载页网格 item 同高。
    expect(first.height, moreOrLessEquals(160, epsilon: 0.01));
    expect(second.top - first.top, moreOrLessEquals(164, epsilon: 0.01),
        reason: '列表 item 高 = 卡片 160 + margin 2+2 = 164（与已下载页一致）');
    expect(tester.takeException(), isNull);
  });

  // 溢出回归（计划 §7 第 10 条）：三档都不能有 `RenderFlex overflowed`。
  for (final spec in <({String name, Size size, double textScale})>[
    (name: '390×844', size: const Size(390, 844), textScale: 1),
    (name: '800×400 横屏', size: const Size(800, 400), textScale: 1),
    (name: '390×844 + 1.3 倍字号', size: const Size(390, 844), textScale: 1.3),
  ]) {
    testWidgets('无 overflow：${spec.name}', (tester) async {
      final manager = _Queue([
        _task('first', '深海图书馆的午后借阅记录与那些未曾归还的书页'),
        _task('second', '雨夜车站的最后一班列车'),
        _task('third', '被遗忘在阁楼里的旧唱片与它的封套'),
        _task('fourth', '清晨六点的面包房与第一炉可颂'),
        _task('fifth', '海边的旧灯塔与新来的守塔人'),
        _task('sixth', '长夜将尽时写下的最后一封信'),
      ]);
      addTearDown(manager.version.dispose);
      tester.view.physicalSize = spec.size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        _app(DownloadingPage(manager: manager), textScale: spec.textScale),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull,
          reason: '${spec.name} 下首屏不得溢出');

      // 多选态下操作区消失、`Expanded` 变宽，再验一次。
      await tester.longPress(
        find.text('深海图书馆的午后借阅记录与那些未曾归还的书页'),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull,
          reason: '${spec.name} 下多选态不得溢出');

      // 滚到列表末尾：最后一项可见且全程无异常。
      final list = find.byType(ListView);
      for (var attempt = 0; attempt < 8; attempt++) {
        if (find.text('长夜将尽时写下的最后一封信').evaluate().isNotEmpty) break;
        await tester.drag(list, const Offset(0, -400));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.text('长夜将尽时写下的最后一封信'), findsOneWidget,
          reason: '${spec.name} 下滚到末尾最后一项可见');
      expect(tester.takeException(), isNull);
    });
  }
}
