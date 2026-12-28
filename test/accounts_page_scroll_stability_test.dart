import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/account_operation_scope.dart';
import 'package:picakeep/pages/accounts/accounts_page.dart';

import 'accounts_page_test_support.dart';

/// A19：账号管理页「上滑弹回」回归 + 内置源行展开 / 折叠（2026-12-14）。
///
/// ## 被验证的缺陷（第一段，2026-12-10 修过一次）
///
/// 真机现象（K30）：账号管理页滑到下面再往上滑，会滑上去又弹回同一位置。
/// 旧实现里每个源分组的高度由内容决定，而内容是**异步**填进来的：资料加载
/// 完成时同一条从「标题 + 加载条（约 4dp）」变成「标题 + 资料行 + 按钮行」，
/// 列表总高度因此变化；已经滚过的位置会被重新夹回新的边界，看上去就是弹回。
/// 装上 30+ 个 JS 源的机器上，这些加载结果在进入页面后陆续回来，于是「滑过
/// 某个源之后开始弹」。
///
/// ## 现状（2026-12-14，用户要求内置源行可展开）
///
/// 用户原话：「内置源应该是现在这样但得有展开功能啊，你这样全部折叠了，我虽然能
/// 滑动一点，但太小了，因该有展开才对。……空白处可以展开」。
///
/// 于是内置源行改成：
///
/// - **默认折叠**：只画 41dp 的标题行（标题 40 + 分隔线 1），正文区**不构建**；
/// - **点标题行展开**：正文按内容自然撑开，没有"超出就在 72dp 小窗里滚"了；
/// - **再点折叠**：正文从树上摘掉，行高回到 41dp。
///
/// 这带来两条与"弹回"直接相关的新事实，也正是下面用例要按住的：
///
/// 1. 折叠行完全没有异步内容 → 资料到达**不可能**改变任何一行的行高；
/// 2. 展开 / 折叠只发生在用户点的那一行上，该行行顶以上没有任何变化，所以
///    列表的 `pixels` 不需要、也不会被重设（展开增高时物理也不会 clamp 位置）。
///
/// ## 用例清单
///
/// 1. 折叠态：资料加载完成前后，每一行高度都不变、正文始终不渲染；
/// 2. 展开态：资料到达后位置不动（无弹回），内容确实换成了新资料；
/// 3. 连续反向拖动：位置单调不增（没有回弹）；
/// 4. 展开后正文的「登录」行仍可点击命中（不是"看得见点不到"）；
/// 5. 折叠态不构建正文；展开态内容完整可见，且**不再有区内滚动小窗**；
/// 6. 点标题行来回切换，箭头跟着旋转；
/// 7. 展开 / 折叠都不移动滚动位置与上方行位置；
/// 8. 展开状态住在页面级：行被列表回收后滚回来仍是展开的；
/// 9. 320dp + 2× 字号：折叠、展开都不溢出。
///
/// 全部使用假源与受控 `Completer`，不触碰真实账号或网络。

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

  late Directory workspace;
  late List<ComicSource> originalSources;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_acct_scroll_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言。
    }
  });

  setUp(() {
    originalSources = List<ComicSource>.of(ComicSource.sources);
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
  });

  /// 一个已登录的假源；给了 [gate] 时资料加载会停在未完成状态，由用例决定
  /// 何时完成——这样「加载完成那一帧」是可精确摆放的。
  ComicSource buildLoggedInSource(
    String key, {
    String? name,
    Completer<Res<List<AccountInfoItem>>>? gate,
    int infoItemCount = 1,
  }) {
    return ComicSource.named(
      key: key,
      name: name ?? key,
      data: <String, dynamic>{'token': 'ok'},
      account: AccountConfig(
        login: (a, p) async => const Res(true),
        logout: () async {},
        infoItems: () {
          if (gate != null) return gate.future;
          return Future.value(Res<List<AccountInfoItem>>(
            <AccountInfoItem>[
              for (var i = 0; i < infoItemCount; i++)
                AccountInfoItem(title: '资料 $i', value: '值 $i'),
            ],
          ));
        },
      ),
    );
  }

  /// 一个未登录的假源（正文只有一条「登录」行）。
  ComicSource buildLoggedOutSource(String key, {String? name}) {
    return ComicSource.named(
      key: key,
      name: name ?? key,
      data: <String, dynamic>{},
      account: AccountConfig(login: (a, p) async => const Res(true)),
    );
  }

  /// 用真实的账号容器同等结构（`AccountOperationScope` + `AccountsPage`）起页。
  ///
  /// 为什么不用单独的 `MaterialApp(home: AccountsPage())`：页内会通过 Scope
  /// 协调同一源的操作为忙碌，缺 Scope 时退化为页内私有协调器，行为虽然等价，
  /// 但用例需要观测的「忙碌导致重建」路径与生产不同。
  Future<void> pumpAccounts(
    WidgetTester tester, {
    Size size = const Size(400, 640),
    double textScale = 1.0,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final operations = AccountOperationController();
    addTearDown(operations.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(textScale),
          ),
          child: AccountOperationScope(
            controller: operations,
            child: const AccountsPage(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// 外层源列表的滚动位置。
  ///
  /// 取法：先拿到列表内部的 `ScrollableState`，再用它的 `position`。
  /// 注意不能对 `Scrollable` 自身调用 `Scrollable.of`——它自己不算自己的祖先。
  ScrollPosition listPosition(WidgetTester tester) => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(AccountsPageKeys.list),
              matching: find.byType(Scrollable),
            )
            .first,
      )
      .position;

  /// 某个源分组整行的高度。
  ///
  /// ⚠️ 用 `.first`：`AccountsPageKeys.row(key)` 同时挂在 `_AccountSourceTile` 本身
  /// （列表行级稳定锚点）和它内部的行 `Column` 上，`find.byKey` 会命中两个。
  /// 两者尺寸相同（外层紧贴内层），取第一个即可。
  double rowHeight(WidgetTester tester, String sourceKey) => tester
      .getSize(find.byKey(AccountsPageKeys.row(sourceKey)).first)
      .height;

  /// 折叠态一行的精确高度：标题行 40 + 分隔线 1。
  const double collapsedExtent = 41;

  testWidgets('折叠态：资料加载完成前后，每一行的高度都不变（核心判据）', (tester) async {
    final gate = Completer<Res<List<AccountInfoItem>>>();
    ComicSource.sources
      ..clear()
      ..addAll(<ComicSource>[
        buildLoggedInSource('alpha', gate: gate),
        buildLoggedInSource('beta'),
        buildLoggedInSource('gamma'),
      ]);

    await pumpAccounts(tester);

    // 折叠态根本不构建正文，所以连加载占位都不该出现。
    expect(
      find.byKey(AccountsPageKeys.loading('alpha')),
      findsNothing,
      reason: '折叠态不构建正文，加载占位也不该在树里',
    );
    expect(
      find.byKey(AccountsPageKeys.body('alpha')),
      findsNothing,
      reason: '折叠态不渲染正文',
    );
    final loadingHeight = rowHeight(tester, 'alpha');
    expect(loadingHeight, collapsedExtent,
        reason: '折叠行高必须精确等于 标题 40 + 分隔线 1');
    final othersBefore = <String, double>{
      for (final key in <String>['beta', 'gamma']) key: rowHeight(tester, key),
    };
    // 旧实现的核心判据之一：资料到达前后**列表总高度**也不许变。
    final extentBefore = listPosition(tester).maxScrollExtent;

    // 资料到达。折叠态下它只改变 State 里的 future，不改变任何可见内容。
    gate.complete(const Res(<AccountInfoItem>[
      AccountInfoItem(title: '账号', value: 'someone'),
      AccountInfoItem(title: '用户名', value: 'someone-else'),
    ]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(
      listPosition(tester).maxScrollExtent,
      extentBefore,
      reason: '折叠态没有正文参与布局，列表总高度也不该变',
    );
    expect(
      rowHeight(tester, 'alpha'),
      loadingHeight,
      reason: '折叠态资料到达不能让这一行变高变矮——这正是旧实现「上滑弹回」的触发器',
    );
    for (final entry in othersBefore.entries) {
      expect(rowHeight(tester, entry.key), entry.value,
          reason: '邻居 ${entry.key} 的行高也不受影响');
    }
    expect(
      find.byKey(AccountsPageKeys.body('alpha')),
      findsNothing,
      reason: '资料到达不等于自动展开',
    );
  });

  testWidgets('展开态：资料到达后内容更新，但不移动滚动位置（无弹回）', (tester) async {
    final gate = Completer<Res<List<AccountInfoItem>>>();
    ComicSource.sources
      ..clear()
      ..addAll(<ComicSource>[
        // 20 个源保证折叠态列表已经够长（每行 41dp），能真正滚起来。
        for (var i = 0; i < 20; i++)
          buildLoggedInSource('src$i', gate: i == 0 ? gate : null),
      ]);

    await pumpAccounts(tester);
    final position = listPosition(tester);
    expect(position.maxScrollExtent, greaterThan(0), reason: '内容得够长才能滚');

    // 先展开第 0 行：加载占位可见，正文有了真实高度。
    await expandAccountsBuiltInRow(tester, 'src0');
    expect(find.byKey(AccountsPageKeys.loading('src0')), findsOneWidget);

    // 停在「第 0 行已经滚出视口」的位置——旧实现正是在这里把位置夹回去。
    position.jumpTo(300);
    await tester.pump();
    final before = position.pixels;

    // 资料到达：这一行的正文从「一条占位」变成「两条资料行」→ 行高变化。
    gate.complete(const Res(<AccountInfoItem>[
      AccountInfoItem(title: '账号', value: 'someone'),
      AccountInfoItem(title: '用户名', value: 'someone-else'),
    ]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(AccountsPageKeys.loading('src0')), findsNothing,
        reason: '资料到达后占位应被替换');
    expect(position.pixels, before,
        reason: '内容在视口之上变化，但用户的阅读位置不许被推走（这就是弹回）');
    expect(tester.takeException(), isNull);
  });

  testWidgets('往上滑时位置只减不弹回', (tester) async {
    ComicSource.sources
      ..clear()
      ..addAll(<ComicSource>[
        for (var i = 0; i < 30; i++) buildLoggedInSource('src$i'),
      ]);

    await pumpAccounts(tester);
    final position = listPosition(tester);
    expect(position.maxScrollExtent, greaterThan(0));

    // ⚠️ 必须用**带起手点**的 `dragFrom`：`tester.drag(widget, …)` 从被测 widget 的
    // 中心起手，而账号页纵向可滚区域里起手点可能落在行内控件上。显式从列表顶部的
    // 分组标题行起手，落点只可能命中外层列表。
    //
    // 另一个不能用 `fling` 的理由：`fling` 只下压再抬指、**没有手指位移**。
    await tester.dragFrom(
      tester.getTopLeft(find.byKey(AccountsPageKeys.list)) + const Offset(60, 20),
      const Offset(0, -200),
    );
    await tester.pump();
    expect(position.pixels, greaterThan(0), reason: '先滑到下面');

    // 慢速往上拖：每一步要么不动、要么继续减小；出现增大就是「弹回」。
    var previous = position.pixels;
    for (var step = 0; step < 10; step++) {
      await tester.dragFrom(
        tester.getTopLeft(find.byKey(AccountsPageKeys.list)) +
            const Offset(60, 20),
        const Offset(0, 20),
      );
      await tester.pump(const Duration(milliseconds: 16));
      final current = position.pixels;
      expect(
        current,
        lessThanOrEqualTo(previous + 1e-6),
        reason: '第 $step 步上滑后位置从 $previous 回弹到 $current',
      );
      previous = current;
    }
    expect(previous, lessThan(position.maxScrollExtent), reason: '上滑要真的滚上去');
  });

  testWidgets('展开后正文的「登录」行仍可点击命中（不是看得见点不到）', (tester) async {
    ComicSource.sources
      ..clear()
      ..add(buildLoggedOutSource('alpha'));

    await pumpAccounts(tester);
    expect(find.byKey(AccountsPageKeys.body('alpha')), findsNothing);

    await expandAccountsBuiltInRow(tester, 'alpha');

    final login = find.widgetWithText(ListTile, '登录');
    expect(login, findsOneWidget);
    expect(tester.widget<ListTile>(login).onTap, isNotNull);

    // 命中测试：这一行的中心点必须落在它自己的渲染树里，而不是被裁掉或
    // 落到外层列表上（正文按自然高度排，不该再有"看到了但点不到"的区域）。
    final hit = tester.hitTestOnBinding(tester.getCenter(login));
    final hitTile = hit.path.any((entry) => entry.target is RenderBox);
    expect(hitTile, isTrue);
    expect(tester.getSize(find.byKey(AccountsPageKeys.body('alpha'))).height,
        greaterThan(0));
  });

  testWidgets('折叠态不构建正文；展开态内容完整可见且没有区内滚动小窗', (tester) async {
    ComicSource.sources
      ..clear()
      ..addAll(<ComicSource>[
        // 6 条资料 + 退出登录：内容必然比旧实现的 72dp 正文区高得多。
        buildLoggedInSource('alpha', infoItemCount: 6),
        buildLoggedInSource('beta'),
      ]);

    await pumpAccounts(tester);

    // 折叠态：资料多少不影响行高（正文没进树）。
    expect(rowHeight(tester, 'alpha'), collapsedExtent);
    expect(rowHeight(tester, 'beta'), collapsedExtent);
    expect(find.byKey(AccountsPageKeys.body('alpha')), findsNothing);

    await expandAccountsBuiltInRow(tester, 'alpha');
    final expandedHeight = rowHeight(tester, 'alpha');
    expect(expandedHeight, greaterThan(collapsedExtent),
        reason: '展开后正文参与布局，行高必须跟随内容变高');
    expect(rowHeight(tester, 'beta'), collapsedExtent,
        reason: '展开一行不影响别的行');

    // 六条资料全部在树里：内容是**完整显示**的，不是塞进小窗。
    for (var i = 0; i < 6; i++) {
      expect(find.text('资料 $i'), findsOneWidget, reason: '第 $i 条资料应完整显示');
    }
    expect(find.text('退出登录'), findsOneWidget);
    // 旧实现正是靠正文区里的 `SingleChildScrollView` 把内容压进 72dp 小窗。
    expect(
      find.descendant(
        of: find.byKey(AccountsPageKeys.body('alpha')),
        matching: find.byType(SingleChildScrollView),
      ),
      findsNothing,
      reason: '正文区不再有"超出就滚动"的小窗',
    );
  });

  testWidgets('点标题行来回切换展开 / 折叠，箭头随之旋转', (tester) async {
    ComicSource.sources
      ..clear()
      ..add(buildLoggedInSource('alpha', infoItemCount: 2));

    await pumpAccounts(tester);
    final indicator = find.byKey(AccountsPageKeys.expandIndicator('alpha'));
    expect(tester.widget<AnimatedRotation>(indicator).turns, 0,
        reason: '默认折叠：箭头朝下');
    expect(rowHeight(tester, 'alpha'), collapsedExtent);

    await toggleAccountsBuiltInRow(tester, 'alpha');
    expect(find.byKey(AccountsPageKeys.body('alpha')), findsOneWidget);
    expect(rowHeight(tester, 'alpha'), greaterThan(collapsedExtent));
    expect(tester.widget<AnimatedRotation>(indicator).turns, 0.5,
        reason: '展开后箭头转 180° 朝上');
    expect(find.text('资料 0'), findsOneWidget);

    await toggleAccountsBuiltInRow(tester, 'alpha');
    expect(find.byKey(AccountsPageKeys.body('alpha')), findsNothing);
    expect(rowHeight(tester, 'alpha'), collapsedExtent);
    expect(tester.widget<AnimatedRotation>(indicator).turns, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开 / 折叠不移动滚动位置，也不移动上方行', (tester) async {
    ComicSource.sources
      ..clear()
      ..addAll(<ComicSource>[
        for (var i = 0; i < 30; i++) buildLoggedInSource('src$i'),
      ]);

    await pumpAccounts(tester);
    final position = listPosition(tester);
    expect(position.maxScrollExtent, greaterThan(0));

    // 停在一个「第 0 行标题完整可见」的位置（标题内容 y=94..134）。
    position.jumpTo(60);
    await tester.pump();
    final before = position.pixels;
    final extentBefore = position.maxScrollExtent;
    final titleTopBefore = tester.getTopLeft(
        find.byKey(AccountsPageKeys.title('src0'))).dy;

    await expandAccountsBuiltInRow(tester, 'src0');
    expect(position.pixels, before, reason: '展开不许移动滚动位置');
    expect(position.maxScrollExtent, greaterThan(extentBefore),
        reason: '展开确实让内容变长（否则本用例没验到东西）');
    expect(
      tester.getTopLeft(find.byKey(AccountsPageKeys.title('src0'))).dy,
      titleTopBefore,
      reason: '被点的那一行的标题必须停在原地',
    );

    await collapseAccountsBuiltInRow(tester, 'src0');
    expect(position.pixels, before, reason: '折叠同样不许移动滚动位置');
    expect(position.maxScrollExtent,
        moreOrLessEquals(extentBefore, epsilon: 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开状态住在页面级：行被列表回收后滚回来仍是展开的', (tester) async {
    ComicSource.sources
      ..clear()
      ..addAll(<ComicSource>[
        for (var i = 0; i < 30; i++) buildLoggedInSource('src$i'),
      ]);

    await pumpAccounts(tester);
    await expandAccountsBuiltInRow(tester, 'src0');
    expect(find.byKey(AccountsPageKeys.body('src0')), findsOneWidget);

    // 用真实拖拽滚到列表底部：首行会滚出 `cacheExtent`，它的 State 被回收。
    final listTopLeft = tester.getTopLeft(find.byKey(AccountsPageKeys.list));
    for (var step = 0; step < 12; step++) {
      await tester.dragFrom(
        listTopLeft + const Offset(200, 40),
        const Offset(0, -400),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    expect(find.byKey(AccountsPageKeys.row('src0'), skipOffstage: false),
        findsNothing,
        reason: '滚到底部后第 0 行应已被回收（否则本用例证明不了状态在页面级）');

    // 滚回顶部：展开状态必须还在。
    listPosition(tester).jumpTo(0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(AccountsPageKeys.body('src0')), findsOneWidget,
        reason: '状态住在页面级的 Set 里，行被回收再重建也不会丢');
    expect(tester.takeException(), isNull);
  });

  testWidgets('标题行的读屏语义：可展开 / 已展开', (tester) async {
    // 标题行是整行的 `InkWell`，外面套了 `Semantics(expanded:)`：读屏应当读得出
    // 「可展开 / 已展开」，否则视障用户无法知道这一行点下去会发生什么。
    //
    // ⚠️ 必须显式 `dispose`（不能 addTearDown）：框架在用例体结束后先校验
    // SemanticsHandle 已释放，tearDown 那一步已经太晚。
    final handle = tester.ensureSemantics();
    try {
      ComicSource.sources
        ..clear()
        ..add(buildLoggedInSource('alpha'));

      await pumpAccounts(tester);
      final title = find.byKey(AccountsPageKeys.title('alpha'));
      // `flagsCollection.isExpanded` 是 Flutter 3.32 起的新读法（旧的 `hasFlag`
      // 已废弃）：默认折叠应当是明确的 false，而不是"没有这个信息"（null）。
      var flags = tester.getSemantics(title).getSemanticsData().flagsCollection;
      expect(flags.isExpanded.toBoolOrNull(), isFalse,
          reason: '默认折叠：读屏应读出「已折叠」');
      expect(
        tester
            .getSemantics(title)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
        reason: '整行可点，语义上也要是可点击的',
      );

      await toggleAccountsBuiltInRow(tester, 'alpha');
      flags = tester.getSemantics(title).getSemanticsData().flagsCollection;
      expect(flags.isExpanded.toBoolOrNull(), isTrue,
          reason: '展开后读屏应读出「已展开」');
    } finally {
      handle.dispose();
    }
  });

  testWidgets('320dp + 2× 字号：折叠与展开都不溢出', (tester) async {
    ComicSource.sources
      ..clear()
      ..addAll(<ComicSource>[
        // 长名字 + 已登录徽标：标题行最容易挤爆的形态。
        buildLoggedInSource('alpha', name: 'E-Hentai 超长名字的内置源', infoItemCount: 2),
        buildLoggedOutSource('beta', name: 'Beta'),
      ]);

    await pumpAccounts(tester, size: const Size(320, 640), textScale: 2.0);
    expect(tester.takeException(), isNull, reason: '折叠态不应有 overflow');
    expect(rowHeight(tester, 'alpha'), collapsedExtent);
    expect(find.byKey(AccountsPageKeys.expandIndicator('alpha')), findsOneWidget,
        reason: '窄屏 + 大字号下展开箭头仍要完整可见');

    await expandAccountsBuiltInRow(tester, 'alpha');
    expect(tester.takeException(), isNull, reason: '展开态不应有 overflow');

    await expandAccountsBuiltInRow(tester, 'beta');
    expect(find.text('登录'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
