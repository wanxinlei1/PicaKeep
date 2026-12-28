/// 探索首页（[ExplorePage]）的 widget 测试。
///
/// 覆盖两种模式：
///
/// **A. 注入 fake registry**（`ExploreBindings.forTesting` + `debugSetInstance`）
/// —— 页面级行为：四源可达（源是 `TabBar` 的页签，与「卡片信息显示」页同款）、
/// 三页签可达（推荐/榜单/分类）、榜单选项条出现、
/// 分类入口列表出现、未登录源不发**任何**请求且显示登录说明与账号管理入口、
/// 概览分区错误隔离、切榜期换 option（请求 +1 且带新 id）、
/// 以及满屏源页签 + 页签下窄屏大字号不溢出。四个源全部是 fake provider，
/// 不构造真实网络单例；卡片的封面属主发布仍会触达共享 SQLite 账本，teardown 会排空并关闭它。
///
/// **B. ExploreBindings 未初始化时的降级 UI** —— `ExploreBindings.instance == null`
/// 时显示 '探索能力尚未初始化'、不崩、不渲染源条/页签；保留它是因为这是真实的
/// 启动早期状态（`install()` 尚未执行）。
///
/// 页面级覆盖走 `forTesting` 接缝注入纯 fake 注册表，避免构造 `EhNetwork()` 和
/// `CookieJarSql`；封面账本所需的 SQLite DLL 由共享测试 fixture 指向仓库随附版本。
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart'
    show CoverMotionPageHost;
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/explore/explore_snapshot_store.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/pages/explore/explore_page.dart';
import 'package:picakeep/pages/explore/explore_route_scope.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart'
    show OnlineBatchDownloadEntryBuilder;
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/network/res.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../support/cover_lifecycle_fixture.dart';

/// 让 `App.init()` 在测试里拿到临时目录（与仓库内其它 widget 测试同款接缝）。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

// ─────────────────────────────────────────────────────────────────────────────
//  页面级测试替身：全部 fake，不触碰任何真实网络单例
// ─────────────────────────────────────────────────────────────────────────────

class _FakeComic extends BaseComic {
  const _FakeComic(this.id, this.title);

  @override
  final String id;
  @override
  final String title;
  @override
  String get subTitle => '';
  // 空封面：卡片只会走 `errorBuilder` 占位，不产生真实图片请求。
  @override
  String get cover => '';
  @override
  List<String> get tags => const <String>[];
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => {'kind': 'fake', 'id': id};
}

class _BuildProbeComic extends _FakeComic {
  _BuildProbeComic(super.id, super.title);

  int titleReads = 0;
  @override
  String get title {
    titleReads++;
    return super.title;
  }
}

/// 四个源各一个实例；分别统计三类请求，用来断言"未登录源一次都没请求"。
class _PageFakeProvider implements ExploreProvider {
  _PageFakeProvider({
    required this.descriptor,
    required this.loggedIn,
    required this.overviewSections,
  });

  @override
  ExploreSourceDescriptor descriptor;

  bool loggedIn;
  String accountVersion = 'account-1';

  /// 概览返回的分区（可含带 `error` 的分区）。
  List<ExploreSection> overviewSections;
  List<BaseComic>? comics;
  bool overviewUnsupported = false;
  Completer<ExploreResult<ExploreOverview>>? pendingOverview;
  List<ExploreCategoryGroup>? directoryGroups;

  final List<ExploreRequest> comicsRequests = <ExploreRequest>[];
  final List<ExploreRequest> overviewRequests = <ExploreRequest>[];
  final List<ExploreRequest> directoryRequests = <ExploreRequest>[];

  /// 三个方法的总调用次数。
  int get callCount =>
      comicsRequests.length +
      overviewRequests.length +
      directoryRequests.length;

  @override
  bool get isLoggedIn => loggedIn;

  @override
  String get contextFingerprint => 'fp-${descriptor.sourceKey}/$accountVersion';

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
    ExploreRequest request,
  ) async {
    overviewRequests.add(request);
    if (pendingOverview != null) return pendingOverview!.future;
    if (overviewUnsupported) {
      return const ExploreFailure(
          ExploreError(ExploreErrorCode.unsupported, '普通列表入口'));
    }
    return ExploreSuccess<ExploreOverview>(ExploreOverview(
      sourceKey: descriptor.sourceKey,
      entryId: request.entryId,
      sections: overviewSections,
    ));
  }

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
    ExploreRequest request,
  ) async {
    comicsRequests.add(request);
    final option = request.options.first ?? 'none';
    return ExploreSuccess<ExploreComicPage>(ExploreComicPage(
      sourceKey: descriptor.sourceKey,
      entryId: request.entryId,
      optionId: request.options.first,
      items: comics ??
          <BaseComic>[
            _FakeComic('${request.entryId}-$option-1', '条目 $option-1'),
            _FakeComic('${request.entryId}-$option-2', '条目 $option-2'),
          ],
    ));
  }

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
    ExploreRequest request,
  ) async {
    directoryRequests.add(request);
    return ExploreSuccess<ExploreDirectory>(ExploreDirectory(
      sourceKey: descriptor.sourceKey,
      groups: directoryGroups ??
          const <ExploreCategoryGroup>[
            ExploreCategoryGroup(
              id: 'g1',
              title: '本地分组',
              items: <ExploreCategoryItem>[
                ExploreCategoryItem(
                  id: 'c1',
                  label: '目录项 1',
                  route: ExploreCategoryTarget(kind: 'native', value: 'c1'),
                ),
              ],
            ),
          ],
    ));
  }
}

const List<ExploreOption> _rankOptions = <ExploreOption>[
  ExploreOption(id: 'mv', label: '总排行'),
  ExploreOption(id: 'mv_m', label: '月排行'),
];

/// 每个源都声明 recommend + ranking + category 三类入口（三页签才有意义）。
ExploreSourceDescriptor _descriptorFor(String key, String name) {
  return ExploreSourceDescriptor(
    sourceKey: key,
    name: name,
    requiresLogin: true,
    entries: <ExploreEntry>[
      ExploreEntry(
        id: '$key.home',
        label: '$name 主页',
        kind: ExploreSectionKind.recommend,
      ),
      ExploreEntry(
        id: '$key.ranking',
        label: '$name 榜单',
        kind: ExploreSectionKind.ranking,
        options: _rankOptions,
        defaultOptionId: 'mv',
        description: '站点口径',
      ),
      ExploreEntry(
        id: '$key.categories',
        label: '$key 分类目录',
        kind: ExploreSectionKind.category,
      ),
    ],
  );
}

PixivComicBrief _pixivComic(String id, String title) => PixivComicBrief(
      id: id,
      title: title,
      cover: '',
      author: '测试作者',
      tags: const <String>[],
      illustType: 0,
      pageCount: 1,
    );

/// 默认概览：一个成功分区 + 两个条目。
List<ExploreSection> _okSections() => const <ExploreSection>[
      ExploreSection(
        id: 's1',
        title: '热门推荐区',
        entryId: 'jm.home',
        items: <BaseComic>[
          _FakeComic('s1-1', '条目 1'),
          _FakeComic('s1-2', '条目 2'),
        ],
      ),
    ];

/// 「推荐 / 榜单 / 分类」这三个内部页签的定位器。
///
/// 它们已从 `ChoiceChip` 换成**自绘胶囊**（与右侧入口同一套外观，背景画在
/// 普通 `Container` 上，浮层淡出时不会留残影），所以按 `explore-tab-<文案>`
/// 定位。**只有"怎么找控件"变了**，各用例的语义断言未动。
Finder exploreTab(String label) => find.byKey(ValueKey('explore-tab-$label'));

/// 只含 [ExplorePage] 的最小 MaterialApp；[textScale] 用于放大字号。
Widget _exploreApp({
  double textScale = 1.0,
  GlobalKey? captureKey,
  bool withShell = false,
  bool withScaffold = false,
  Brightness brightness = Brightness.light,
  OnlineBatchDownloadEntryBuilder? batchDownloadEntryBuilder,
  Widget Function(Widget page)? pageWrapper,
}) {
  Widget wrapPage(Widget page) => pageWrapper?.call(page) ?? page;
  final observer = NaviObserver();
  return MaterialApp(
    theme: ThemeData(
      brightness: brightness,
      fontFamily: captureKey == null ? null : 'ExploreQA',
      colorSchemeSeed: Colors.deepPurple,
    ),
    home: withShell
        ? Scaffold(
            body: NaviPane(
              observer: observer,
              paneItems: [
                PaneItemEntry(
                    label: '探索',
                    icon: Icons.explore_outlined,
                    activeIcon: Icons.explore),
              ],
              paneActions: [
                PaneActionEntry(
                    label: '在线搜索', icon: Icons.travel_explore, onTap: () {}),
                PaneActionEntry(label: '搜索', icon: Icons.search, onTap: () {}),
                PaneActionEntry(
                    label: '设置', icon: Icons.settings_outlined, onTap: () {}),
              ],
              pageBuilder: (_) => Navigator(
                observers: [observer],
                onGenerateRoute: (_) => AppPageRoute(
                  isRootRoute: true,
                  preventRebuild: false,
                  builder: (_) => ExploreRouteScope(
                      observer: observer,
                      child: wrapPage(ExplorePage(
                          batchDownloadEntryBuilder:
                              batchDownloadEntryBuilder))),
                ),
              ),
            ),
          )
        : withScaffold
            ? Scaffold(
                body: wrapPage(
                  ExplorePage(
                      batchDownloadEntryBuilder: batchDownloadEntryBuilder),
                ),
              )
            : wrapPage(
                ExplorePage(
                    batchDownloadEntryBuilder: batchDownloadEntryBuilder),
              ),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: captureKey == null
          ? child!
          : RepaintBoundary(key: captureKey, child: child!),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('picakeep_explore_page_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  void useScreen(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  test('前提：本文件运行时 ExploreBindings 未初始化（install 在本环境不可用）', () {
    expect(ExploreBindings.instance, isNull);
  });

  testWidgets('未初始化时显示降级 UI：提示文案 + 重试入口，且不渲染源条/页签', (tester) async {
    await tester.pumpWidget(_exploreApp());
    await tester.pump(); // 跑掉 initState 里的首个 postFrameCallback(_initSource)

    expect(tester.takeException(), isNull);
    // 本页**不再自带 AppBar**：标题「探索」由主导航（NaviPane）顶栏提供，
    // 页面自己再加一个就会出现两个「探索」（用户真机反馈的第 1 条）。
    expect(find.byType(AppBar), findsNothing,
        reason: '探索页不得再自带 AppBar（避免与主导航顶栏重复）');
    expect(find.text('探索'), findsNothing,
        reason: '页面自己不再渲染「探索」标题（该文案只由主导航顶栏提供）');
    expect(find.text('探索能力尚未初始化'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    // 没有 registry 就不该出现任何源切换或页签（也不许伪造四源/三页签）。
    expect(find.byType(TabBar), findsNothing);
    expect(exploreTab('推荐'), findsNothing);
    expect(find.text('没有可用的探索源'), findsNothing);

    // 重试仍然只走降级路径：不崩、不改变结论。
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('探索能力尚未初始化'), findsOneWidget);
    expect(find.byType(TabBar), findsNothing);
    expect(exploreTab('推荐'), findsNothing);
  });

  testWidgets('窄屏 360x640 + 字号 1.5 不溢出', (tester) async {
    useScreen(tester, const Size(360, 640));

    await tester.pumpWidget(_exploreApp(textScale: 1.5));
    await tester.pump();

    expect(tester.takeException(), isNull,
        reason: '360x640 + textScaler 1.5 下不得有 overflow 异常');
    expect(find.text('探索能力尚未初始化'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('极窄 320x520 + 字号 2.0 的极端组合不溢出', (tester) async {
    useScreen(tester, const Size(320, 520));

    await tester.pumpWidget(_exploreApp(textScale: 2.0));
    await tester.pump();

    expect(tester.takeException(), isNull,
        reason: '320x520 + textScaler 2.0 下不得有 overflow 异常');
    expect(find.text('探索能力尚未初始化'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽屏 1400x900 可渲染', (tester) async {
    useScreen(tester, const Size(1400, 900));

    await tester.pumpWidget(_exploreApp());
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byType(AppBar), findsNothing, reason: '宽屏下同样不自带 AppBar');
    expect(find.text('探索能力尚未初始化'), findsOneWidget);
    expect(tester.getSize(find.byType(ExplorePage)).width, 1400);

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  模式 A：注入纯 fake registry（四源 / 三页签 / 未登录闸门 / 分区隔离）
  // ───────────────────────────────────────────────────────────────────────────

  group('注入 fake registry 后（四源 / 三页签）', () {
    late List<ComicSource> originalSources;

    setUp(() {
      originalSources = List<ComicSource>.of(ComicSource.sources);
      // 页面的登录闸门读 `ComicSource.find(key)?.isLoggedIn`：
      // jm / picacg 有 token（已登录），ehentai / nhentai 不注册（未登录）。
      ComicSource.sources
        ..clear()
        ..add(ComicSource.named(
          key: 'jm',
          name: '禁漫',
          data: <String, dynamic>{'token': 'token-jm'},
        ))
        ..add(ComicSource.named(
          key: 'picacg',
          name: '哔咔',
          data: <String, dynamic>{'token': 'token-picacg'},
        ));
    });

    tearDown(() {
      ExploreBindings.debugSetInstance(null);
      ComicSource.sources
        ..clear()
        ..addAll(originalSources);
    });

    /// 注册四个 fake 源并注入进程级实例；返回 key → provider 便于计数断言。
    ///
    /// [sourceEnabled] / [orderSources] 对应生产装配（`ExploreBindings.install`）里
    /// 由 `ComicSourceSettings` 驱动的两个钩子：来源停用与顺序都只经这两个钩子进入
    /// 页面。测试必须走同一对钩子，否则"停用/重排"用例测的是测试自己的分支。
    Map<String, _PageFakeProvider> installFakeBindings({
      List<ExploreSection>? overviewSections,
      bool Function(String key)? sourceEnabled,
      List<ExploreSourceDescriptor> Function(List<ExploreSourceDescriptor>)?
          orderSources,
      bool includePixiv = false,
    }) {
      final specs = <(String, String, bool)>[
        ('jm', '禁漫', true),
        ('picacg', '哔咔', true),
        ('ehentai', 'E-Hentai', false),
        ('nhentai', 'Nhentai', false),
      ];
      if (includePixiv) specs.add(('pixiv', 'Pixiv', true));
      final registry = ExploreRegistry(
        sourceEnabled: sourceEnabled,
        orderSources: orderSources,
      );
      final providers = <String, _PageFakeProvider>{};
      for (final spec in specs) {
        providers[spec.$1] = _PageFakeProvider(
          descriptor: _descriptorFor(spec.$1, spec.$2),
          loggedIn: spec.$3,
          overviewSections: overviewSections ?? _okSections(),
        );
        registry.register(providers[spec.$1]!);
      }
      ExploreBindings.debugSetInstance(ExploreBindings.forTesting(registry));
      return providers;
    }

    Future<void> pumpExplorePage(
      WidgetTester tester, {
      Size? size,
      double textScale = 1.0,
      OnlineBatchDownloadEntryBuilder? batchDownloadEntryBuilder,
      bool withScaffold = false,
      Widget Function(Widget page)? pageWrapper,
    }) async {
      if (size != null) useScreen(tester, size);
      await tester.pumpWidget(_exploreApp(
        textScale: textScale,
        batchDownloadEntryBuilder: batchDownloadEntryBuilder,
        withScaffold: withScaffold,
        pageWrapper: pageWrapper,
      ));
      await tester.pumpAndSettle();
    }

    /// 页面把"上次选中的源/页签"存在库级变量里（切 tab 重建页面也不丢），
    /// 所以每个用例都显式点一次目标控件，而不是依赖默认值。
    /// 点已选中项是 no-op（`_selectSource` / `_selectTab` 都会提前返回）。
    ///
    /// 源已从 `ChoiceChip` 改成 `TabBar` 的页签（与「卡片信息显示」页同款），
    /// 因此**源**要用 [tapSourceTab]；而「推荐/榜单/分类」这些内部页签
    /// 也从 `ChoiceChip` 换成了**自绘胶囊**（与右侧入口同一套外观），
    /// 所以这里按 `explore-tab-<文案>` 定位 —— **只改"怎么定位控件"**，
    /// 各用例的语义断言一个都没动。
    ///
    /// 点控件**自身**（而不是它的 Text）：Text 的 RenderParagraph 不在命中路径里，
    /// 点 Text 只是恰好由祖先 InkWell 收到，会带 "would not hit test" 警告。
    Finder chipFinder(String label) =>
        find.byKey(ValueKey('explore-tab-$label'));

    /// 断言 [target] 已挂载、命中数唯一、且**中心点落在测试窗口内**，否则立刻
    /// `fail()`。用于替换"点之前先 `tester.ensureVisible`"这一旧写法。
    ///
    /// 为什么不能再用 `ensureVisible`：它沿祖先链把**每一层** enclosing `Scrollable`
    /// 都滚一遍（`Scrollable.ensureVisible` 的 while 循环），而工具栏里的胶囊 /
    /// 入口按钮在 `Stack` 的 `Positioned(top: 0)` 浮层里，往上第一个 Scrollable
    /// 正是来源分页器的横向 `PageView`。每层走
    /// `ScrollPosition.ensureVisible(alignment: 0, duration: 0)` ⇒
    /// `jumpTo(getOffsetToReveal(目标, 0))`，**位移量等于目标左边缘的 x**：
    ///
    /// * 入口按钮（`Expanded` + 右对齐）左边缘在 800 宽下约 700、360 宽下约 260
    ///   ⇒ 要求走 0.87 / 0.72 页，`PageScrollPhysics` 归到第 1 页并发出 `ScrollEnd`，
    ///   分页器据此把物理页提交成 `onSelected` —— **开一次榜期菜单就等于换一次来源**
    ///   （实测 `TabBar.index`/`PageView.page` 被推成 0→1→2，是「切榜期」「月排行」
    ///   「52dp」三条用例失败的根因，与产品逻辑无关）。
    /// * 页签胶囊靠左（左边缘约 12），位移只有十来像素、归一后仍是本页，**侥幸**
    ///   无副作用；但"侥幸"取决于它当时排在哪，换个布局（`Wrap` 换行、超窄屏）就会
    ///   变成上面那种换源。所以这里一并去掉，改判"本来就在可点位置"。
    ///
    /// 也不能靠 `tester.tap` 的 "would not hit test" 警告兜底：它只打印、不让用例
    /// 失败。这里换成显式 `fail()`，"控件不在可见区"永远是硬红，绝不静默滚走来源。
    void requireVisible(WidgetTester tester, Finder target, String what) {
      final matched = target.evaluate().length;
      if (matched != 1) {
        fail(matched == 0
            ? '$what 不在控件树上（未挂载或已 offstage），拒绝盲点'
            : '$what 命中 $matched 个控件（期望恰好 1 个），拒绝盲点');
      }
      final logicalSize =
          tester.view.physicalSize / tester.view.devicePixelRatio;
      final window = Offset.zero & logicalSize;
      final center = tester.getCenter(target);
      if (!window.contains(center)) {
        fail('$what 的中心 $center 不在测试窗口 $window 内，拒绝盲点');
      }
    }

    Future<void> tapChip(WidgetTester tester, String label) async {
      final target = chipFinder(label);
      requireVisible(tester, target, '页签胶囊「$label」');
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    /// 通过右侧入口菜单改榜期 / 换推荐入口。
    ///
    /// 与 [tapChip] 同一条纪律：**不做** `ensureVisible`（它会把外层来源 `PageView`
    /// 滚到第 1 页并提交换源），改用 [requireVisible] 硬校验；菜单弹出后再确认真的
    /// 拿到了菜单项，避免"点了按钮但其实没开菜单"被当成 no-op 悄悄吞掉。
    Future<void> selectOption(WidgetTester tester, String label) async {
      final menu = find.byType(PopupMenuButton<String>);
      requireVisible(tester, menu, '入口菜单按钮');
      await tester.tap(menu);
      await tester.pumpAndSettle();
      if (find.byType(PopupMenuItem<String>).evaluate().isEmpty) {
        fail('点了入口按钮但菜单没有打开（无 PopupMenuItem<String>），无法选择「$label」');
      }
      final item = find.widgetWithText(PopupMenuItem<String>, label);
      if (item.evaluate().isEmpty) {
        fail('菜单已打开，但里面没有「$label」这一项');
      }
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    bool chipSelected(WidgetTester tester, String label) {
      // 选中态现在报在胶囊自己的 `Semantics.selected` 上（自绘胶囊不再有
      // `ChoiceChip.selected` 可读）。
      final semantics = tester.widget<Semantics>(
        find
            .descendant(of: chipFinder(label), matching: find.byType(Semantics))
            .first,
      );
      return semantics.properties.selected ?? false;
    }

    /// 源页签（`TabBar` 里的 `Tab`）。
    Finder sourceTab(String label) =>
        find.ancestor(of: find.text(label), matching: find.byType(Tab)).first;

    Future<void> tapSourceTab(WidgetTester tester, String label) async {
      await tester.ensureVisible(sourceTab(label));
      await tester.tap(sourceTab(label));
      await tester.pumpAndSettle();
    }

    /// 当前选中的源页签文案（直接读页面传进 `TabBar` 的 controller 下标）。
    ///
    /// 这是"哪个源被选中"的**唯一真相**：既证明了选中态，也证明了选中的
    /// 确实是那个源，而不是只看文案是否存在。
    ///
    /// 外层已改成自持 controller 的 `ExploreSourcePager`（不再有
    /// `DefaultTabController`），所以这里**只认 `tabBar.controller`**：
    /// 若它变成 null，说明有人把外层退回默认 controller，那正是要拦的回归。
    String selectedSourceLabel(WidgetTester tester) {
      final tabBar = tester.widget<TabBar>(find.byType(TabBar));
      final controller = tabBar.controller;
      expect(controller, isNotNull,
          reason: '外层必须自持 controller（`sourceKey` 才是权威选择）');
      final index = controller!.index;
      expect(index, inInclusiveRange(0, tabBar.tabs.length - 1));
      return (tabBar.tabs[index] as Tab).text!;
    }

    /// 分页器内部那把 `PageView` 的 controller —— "跟手"与否只看它的 `page`。
    PageController sourcePager(WidgetTester tester) =>
        tester.widget<PageView>(find.byType(PageView)).controller!;

    /// 空转到 [predicate] 成立（最多 [rounds] 帧），**不**做墙钟超时、也**不**是
    /// 固定延时：满足条件就立刻停，条件不满足才把有界帧数走完（随后断言照常判红）。
    ///
    /// 用它是因为"邻页实体化 / 换源落页 / 首次加载回包"都由**帧后回调**推动
    /// （`_markVisited` → `setState` → 下一帧建 pane → pane 的 `initState` 里发请求），
    /// 写死 `pump()` 次数等于把实现细节钉进断言里，而 `pumpAndSettle` 在有挂起
    /// 慢请求（`pendingOverview`）的用例里根本不会收敛。
    Future<void> pumpUntil(WidgetTester tester, bool Function() predicate,
        {int rounds = 24}) async {
      for (var i = 0; i < rounds && !predicate(); i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    /// 把**会话级选择**（库级 `_sessionSourceKey` / `_sessionKind`）通过真实 UI
    /// 置到「[source] · [chip]」，然后彻底卸载页面。
    ///
    /// 为什么需要：这两个值是**库级**变量，跨用例泄漏是**产品契约**（页面重建仍
    /// 记住上次的源与内部页签）。但有些用例的前提是"该源从未被真正进入过"或
    /// "当前源停在推荐"，泄漏值会把前提悄悄换掉，而且换得毫无痕迹：
    ///
    /// * 上一个用例最后真实滑进过哔咔 ⇒ `_sessionSourceKey = 'picacg'`，
    ///   下一个用例首帧就落在哔咔上，`_buildPage` 的兜底重选立刻
    ///   `_sourceKinds['picacg'] = _storedKind(...)` —— 于是"第一次真正进入哔咔"
    ///   这个前提已经不存在了，测出来的当然是"它保住了旧 kind"。
    /// * 上一个用例停在「分类」⇒ `_sessionKind = category`，下一个用例的兜底源
    ///   直接按分类落定，请求发的是 directory 而不是 overview。
    ///
    /// 这里刻意**只**用真实交互（点源页签 + 点内部页签）改这两个值：不碰私有变量、
    /// 不新增生产侧测试 seam。随后 `pumpWidget(SizedBox.shrink())` 把整棵页面卸载，
    /// 让 `_sourceKinds` / `_visited` / `_sourcePanes` 这些**实例**字段随 State 一起
    /// 消失（它们本来就不跨页面实例），下一个用例装全新 registry 时计数从 0 开始。
    ///
    /// 注意它**不**清 `appdata.settings`、不清任何 provider 的请求列表、不清缓存：
    /// "记住上次选择"和"保活已访源"两条契约都原样保留（本 helper 只是把起点
    /// 摆到用例声明的状态上）。
    Future<void> primeSessionSelection(
      WidgetTester tester, {
      String source = '禁漫',
      String chip = '推荐',
    }) async {
      installFakeBindings();
      await pumpExplorePage(tester);
      await tapSourceTab(tester, source);
      await tapChip(tester, chip);
      expect(selectedSourceLabel(tester), source,
          reason: '前置：会话选择必须真的落到「$source」');
      expect(chipSelected(tester, chip), isTrue,
          reason: '前置：内部页签必须真的落到「$chip」');
      // 彻底卸载：下一个用例要拿到全新的 ExplorePage State。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(find.byType(TabBar), findsNothing, reason: '前置：旧页面必须已卸载');
    }

    testWidgets('四源可达：源条上四个源标签都在，未登录源带「（未登录）」后缀', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester);

      expect(tester.takeException(), isNull);
      // 正常（有源）路径同样不自带 AppBar、不重复标题、没有 AppBar 上的账号按钮。
      expect(find.byType(AppBar), findsNothing,
          reason: '探索页不得再自带 AppBar（标题由主导航顶栏提供）');
      expect(find.text('探索'), findsNothing, reason: '页面自己不渲染「探索」标题，避免与主导航顶栏重复');
      expect(find.byIcon(Icons.manage_accounts_outlined), findsNothing,
          reason: 'AppBar 右上角的账号管理快捷按钮已移除');
      // 源现在住在 `TabBar` 的页签里（与「卡片信息显示」页同款）。
      expect(find.byType(TabBar), findsOneWidget);
      expect(find.byType(Tab), findsNWidgets(4), reason: '四个源四个页签');
      expect(find.text('禁漫'), findsOneWidget);
      expect(find.text('哔咔'), findsOneWidget);
      expect(find.text('E-Hentai（未登录）'), findsOneWidget);
      expect(find.text('Nhentai（未登录）'), findsOneWidget);

      // 默认落到首个已登录源；即使上一次用例把源暂存成别的，显式点一次也能确定。
      await tapSourceTab(tester, '禁漫');
      // 页签固定到推荐，避免上一次用例暂存的榜期选项条干扰计数。
      await tapChip(tester, '推荐');
      expect(selectedSourceLabel(tester), '禁漫');
      expect(selectedSourceLabel(tester), isNot('哔咔'));
      expect(selectedSourceLabel(tester), isNot('E-Hentai（未登录）'));
      expect(selectedSourceLabel(tester), isNot('Nhentai（未登录）'));

      // 切源**真的生效**（而不是只动了页签选中态）：点到另一个已登录源后，
      // 请求必须落到新源上。
      await tapSourceTab(tester, '哔咔');
      await tapChip(tester, '推荐');
      expect(selectedSourceLabel(tester), '哔咔');
      expect(providers['picacg']!.overviewRequests, isNotEmpty,
          reason: '切到哔咔必须真的请求哔咔');

      // 4 个源已从 ChoiceChip 变成 Tab；「推荐/榜单/分类」也不再是 ChoiceChip，
      // 而是与右侧入口同一套的自绘胶囊。
      expect(find.byType(ChoiceChip), findsNothing,
          reason: '源是 Tab；三个内部页签已改成自绘胶囊');
      expect(chipFinder('推荐'), findsOneWidget);
      expect(chipFinder('榜单'), findsOneWidget);
      expect(chipFinder('分类'), findsOneWidget);
    });

    testWidgets('三页签可达：推荐/榜单/分类都在；榜单出榜期选项、分类出目录入口', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');

      // 三个页签都可达（已登录源声明了三类入口）。
      expect(find.text('推荐'), findsOneWidget);
      expect(find.text('榜单'), findsOneWidget);
      expect(find.text('分类'), findsOneWidget);

      // 推荐：概览分区标题与条目可见。
      await tapChip(tester, '推荐');
      expect(chipSelected(tester, '推荐'), isTrue);
      expect(find.text('热门推荐区'), findsOneWidget);
      expect(find.text('条目 1'), findsOneWidget);
      expect(providers['jm']!.overviewRequests, isNotEmpty);

      // 榜单：出现榜期选项条（ExploreOption.label）。
      await tapChip(tester, '榜单');
      expect(chipSelected(tester, '榜单'), isTrue);
      expect(find.text('总排行'), findsOneWidget);
      expect(find.text('月排行'), findsNothing, reason: '未选榜期收进菜单，避免第二排占高度');
      expect(providers['jm']!.comicsRequests, isNotEmpty);

      // 分类：出现分类入口列表（entry.label 可见）。
      await tapChip(tester, '分类');
      expect(chipSelected(tester, '分类'), isTrue);
      expect(find.text('本地分组'), findsOneWidget);
      expect(find.text('目录项 1'), findsOneWidget);
      expect(providers['jm']!.directoryRequests, hasLength(1));

      expect(tester.takeException(), isNull);
    });

    testWidgets('未登录源：三个加载方法调用次数全为 0，并显示需要登录说明与账号管理入口', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester);
      await tapSourceTab(tester, '禁漫');

      await tapSourceTab(tester, 'E-Hentai（未登录）');

      final notLoggedIn = providers['ehentai']!;
      expect(notLoggedIn.overviewRequests, isEmpty);
      expect(notLoggedIn.comicsRequests, isEmpty);
      expect(notLoggedIn.directoryRequests, isEmpty);
      expect(notLoggedIn.callCount, 0, reason: '未登录源不得发任何请求');

      // 顺带确认另一个未登录源同样没有被请求过。
      expect(providers['nhentai']!.callCount, 0);

      expect(find.text('E-Hentai 需要登录后才能浏览'), findsOneWidget);
      // 账号管理入口必须**仍然存在**（AppBar 上那个快捷按钮已按用户要求去掉，
      // 未登录说明里的这个按钮是保留的入口；两者不是同一个控件）。
      expect(find.text('账号管理'), findsOneWidget);
      expect(find.byIcon(Icons.manage_accounts_outlined), findsNothing,
          reason: 'AppBar 上的账号管理快捷按钮已移除');
      expect(selectedSourceLabel(tester), 'E-Hentai（未登录）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('概览分区错误隔离：成功分区条目可见，失败分区显示错误+重试，互不抹掉', (tester) async {
      installFakeBindings(overviewSections: const <ExploreSection>[
        ExploreSection(
          id: 'ok',
          title: '推荐区A',
          entryId: 'jm.home',
          items: <BaseComic>[
            _FakeComic('a1', '条目 A-1'),
            _FakeComic('a2', '条目 A-2'),
          ],
        ),
        ExploreSection(
          id: 'bad',
          title: '推荐区B',
          entryId: 'jm.home',
          error: ExploreError(ExploreErrorCode.network, '分区B炸了'),
        ),
      ]);
      // 大画布：两个分区（含 164dp 卡片）都要真正被 build 出来。
      await pumpExplorePage(tester, size: const Size(1000, 1400));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');

      // 成功分区的内容在。
      expect(find.text('推荐区A'), findsOneWidget);
      expect(find.text('条目 A-1'), findsOneWidget);
      expect(find.text('条目 A-2'), findsOneWidget);
      // 失败分区自己的错误与页内重试在（不是整页错误视图）。
      expect(find.text('推荐区B'), findsOneWidget);
      expect(find.text('分区B炸了'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      // 失败分区没有抹掉成功分区。
      expect(find.text('没有推荐内容'), findsNothing);
      expect(find.text('条目 A-1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('切榜期：新请求带新 option id，且请求次数 +1', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '榜单');

      final jm = providers['jm']!;
      // 先点「总排行」把选中态确定下来（若已选中则是 no-op，不发请求）。
      await selectOption(tester, '总排行');
      final before = jm.comicsRequests.length;

      await selectOption(tester, '月排行');
      // 强回归：榜期菜单是**当前源内部**的操作，不得把来源也换掉。
      // 曾经的实现是 `selectOption` 里先 `ensureVisible`，它沿祖先链把外层来源
      // `PageView` 滚到第 1 页，`PageScrollPhysics` 归位后的 `ScrollEnd` 被分页器
      // 当成"用户滑到了下一个源"而提交选择 —— 于是这一行以前读到的不是「禁漫」。
      expect(selectedSourceLabel(tester), '禁漫', reason: '换榜期不得改变选中来源');

      expect(jm.comicsRequests.length, before + 1, reason: '换榜期恰好新增一次请求');
      expect(jm.comicsRequests.last.options.first, 'mv_m');
      expect(jm.comicsRequests.last.entryId, 'jm.ranking');
      expect(jm.comicsRequests.last.continuation, isNull, reason: '换榜期是首屏请求');
      expect(jm.comicsRequests.last.category, isNull);
      expect(find.text('月排行'), findsOneWidget);
      expect(find.text('总排行'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('列表长按进入多选，当前作品取消不清除其他选择，下载统一入队', (tester) async {
      final providers = installFakeBindings(overviewSections: [
        const ExploreSection(
          id: 'selection',
          title: '多选条目',
          entryId: 'jm.home',
          items: [
            _FakeComic('batch-a', '选择 A'),
            _FakeComic('batch-cancel', '选择取消项'),
            _FakeComic('batch-b', '选择 B'),
          ],
        ),
      ]);
      final resolved = <String>[];
      final enqueued = <String>[];
      await pumpExplorePage(
        tester,
        size: const Size(800, 1000),
        withScaffold: true,
        batchDownloadEntryBuilder: (context, source, comic, key) async {
          resolved.add(comic.id);
          if (comic.id == 'batch-cancel') return null;
          return BatchDownloadEntry(
            key: key,
            title: comic.title,
            enqueue: () async {
              enqueued.add(comic.id);
              return const Res<bool>(true);
            },
          );
        },
      );
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      expect(providers['jm']!.overviewRequests, isNotEmpty);

      await tester.longPress(find.text('选择 A'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);
      await tester.longPress(find.text('选择取消项'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget, reason: '章节选择取消只影响当前作品');
      await tester.tap(find.text('选择 B'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);
      expect(resolved, ['batch-a', 'batch-cancel', 'batch-b']);
      expect(enqueued, isEmpty, reason: '长按/点选仅暂存');

      await tester.tap(find.widgetWithText(FilledButton, '下载'));
      await tester.pumpAndSettle();
      expect(enqueued, ['batch-a', 'batch-b']);
      expect(find.text('已选 2 项'), findsNothing);

      await tester.longPress(find.text('选择 A'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);
      await tapSourceTab(tester, '哔咔');
      expect(find.text('已选 1 项'), findsNothing, reason: '切换探索来源必须丢弃旧来源暂存');
      expect(tester.takeException(), isNull);
    });

    testWidgets('切出探索主 tab 会丢弃迟到的批量选章结果', (tester) async {
      installFakeBindings(overviewSections: [
        const ExploreSection(
          id: 'selection',
          title: '多选条目',
          entryId: 'jm.home',
          items: [_FakeComic('batch-late', '迟到选择')],
        ),
      ]);
      final active = ValueNotifier(true);
      addTearDown(active.dispose);
      final selection = Completer<BatchDownloadEntry?>();
      var resolverStarted = false;
      var enqueued = false;
      await pumpExplorePage(
        tester,
        withScaffold: true,
        pageWrapper: (page) => ValueListenableBuilder<bool>(
          valueListenable: active,
          builder: (context, enabled, _) =>
              TickerMode(enabled: enabled, child: page),
        ),
        batchDownloadEntryBuilder: (context, source, comic, key) {
          resolverStarted = true;
          return selection.future;
        },
      );
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');

      await tester.longPress(find.text('迟到选择'));
      await tester.pump();
      expect(resolverStarted, isTrue);
      expect(find.text('已选 1 项'), findsOneWidget, reason: '后台详情未完成时也应立即登记选择');

      active.value = false;
      await tester.pump();
      expect(find.text('已选 1 项'), findsNothing,
          reason: '离开探索 pane 应清空已立即登记的选择');
      selection.complete(BatchDownloadEntry(
        key: 'jm:batch-late',
        title: '迟到选择',
        enqueue: () async {
          enqueued = true;
          return const Res<bool>(true);
        },
      ));
      await tester.pumpAndSettle();

      active.value = true;
      await tester.pumpAndSettle();
      expect(find.text('已选 0 项'), findsNothing);
      expect(enqueued, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('注入 registry 后窄屏 360x640 + 字号 1.5：满屏源页签+页签不溢出', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(
        tester,
        size: const Size(360, 640),
        textScale: 1.5,
      );
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');

      // 此时确实是"满屏控件"：4 个源页签（可横向滚动）+ 3 个内部页签 chip。
      expect(find.byType(Tab), findsNWidgets(4), reason: '四个源页签都在（超宽时横向滚动）');
      expect(selectedSourceLabel(tester), '禁漫', reason: '窄屏上源页签仍可点中');
      expect(find.text('禁漫'), findsOneWidget);
      expect(find.text('推荐'), findsOneWidget);
      expect(find.text('榜单'), findsOneWidget);
      expect(find.text('分类'), findsOneWidget);
      expect(tester.takeException(), isNull,
          reason: '360x640 + textScaler 1.5 下满屏控件不得 overflow');

      // 再切到榜单（选项条 + 卡片列表）仍然不溢出；并用请求证明切换真的生效。
      await tapChip(tester, '榜单');
      expect(chipSelected(tester, '榜单'), isTrue, reason: '窄屏上页签 chip 仍可点中');
      expect(find.text('总排行'), findsOneWidget);
      expect(providers['jm']!.comicsRequests, isNotEmpty,
          reason: '切到榜单必须真的发起榜单请求');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('切源返回保留已加载内容和滚动位置，不重复发请求', (tester) async {
      final providers = installFakeBindings(overviewSections: [
        ExploreSection(
          id: 'many',
          title: '推荐内容',
          entryId: 'jm.home',
          items: List.generate(20, (i) => _FakeComic('item-$i', '示例条目 $i')),
        )
      ]);
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final before = providers['jm']!.overviewRequests.length;
      await tester.drag(find.byType(ListView), const Offset(0, -630));
      await tester.pumpAndSettle();
      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      final offset = controller.offset;
      expect(offset, greaterThan(300));

      await tapSourceTab(tester, '哔咔');
      expect(providers['picacg']!.overviewRequests, hasLength(1));
      await tapSourceTab(tester, '禁漫');
      expect(providers['jm']!.overviewRequests, hasLength(before));
      expect(tester.widget<ListView>(find.byType(ListView)).controller,
          same(controller));
      expect(controller.offset, closeTo(offset, 0.1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('推荐与榜单相互返回保留请求结果和榜期选择', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      await tapChip(tester, '榜单');
      await selectOption(tester, '月排行');
      final overviewBefore = providers['jm']!.overviewRequests.length;
      final listBefore = providers['jm']!.comicsRequests.length;

      await tapChip(tester, '推荐');
      expect(find.text('条目 1'), findsOneWidget);
      await tapChip(tester, '榜单');
      // 强回归：推荐↔榜单往返同样是当前源内部操作，来源不得被换掉。
      expect(selectedSourceLabel(tester), '禁漫', reason: '内部页签往返不得改变选中来源');
      expect(find.text('月排行'), findsOneWidget);
      expect(find.text('条目 mv_m-1'), findsOneWidget);
      expect(providers['jm']!.overviewRequests, hasLength(overviewBefore));
      expect(providers['jm']!.comicsRequests, hasLength(listBefore));
      expect(tester.takeException(), isNull);
    });

    testWidgets('分类模式跨源保持一致，返回已访问分类不再请求', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '分类');
      final jmBefore = providers['jm']!.directoryRequests.length;
      expect(find.text('目录项 1'), findsOneWidget);
      await tapSourceTab(tester, '哔咔');
      // 强回归：真正进入哔咔后，选中态必须落在**哔咔自己的**胶囊上。
      // 曾经的实现里 `_markVisited`（邻页实体化）会把"此刻禁漫的页签"写进
      // `_sourceKinds['picacg']`，导致哔咔停在「推荐」：胶囊未选中、目录不渲染。
      expect(selectedSourceLabel(tester), '哔咔', reason: '必须真的切到了哔咔');
      expect(chipSelected(tester, '分类'), isTrue);
      expect(providers['picacg']!.directoryRequests, hasLength(1));
      expect(find.text('目录项 1'), findsOneWidget);
      await tapSourceTab(tester, '禁漫');
      expect(chipSelected(tester, '分类'), isTrue);
      expect(providers['jm']!.directoryRequests, hasLength(jmBefore));
      expect(tester.takeException(), isNull);
    });

    for (final empty in [true, false]) {
      testWidgets('概览${empty ? '空' : '短'}内容可以下拉刷新', (tester) async {
        final providers = installFakeBindings(
            overviewSections: empty
                ? []
                : const [
                    ExploreSection(
                        id: 'short',
                        title: '推荐内容',
                        entryId: 'jm.home',
                        items: [_FakeComic('short', '刷新前')]),
                  ]);
        await pumpExplorePage(tester, size: const Size(430, 800));
        await tapSourceTab(tester, '禁漫');
        await tapChip(tester, '推荐');
        final jm = providers['jm']!;
        final before = jm.overviewRequests.length;
        final hostFinder = find.byType(CoverMotionPageHost);
        final revisionBefore =
            tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey;
        if (empty) expect(find.text('没有推荐内容'), findsOneWidget);
        jm.overviewSections = const [
          ExploreSection(
              id: 'fresh',
              title: '更新推荐',
              entryId: 'jm.home',
              items: [_FakeComic('fresh', '刷新后')])
        ];
        await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
        await tester.pumpAndSettle();
        expect(jm.overviewRequests, hasLength(before + 1));
        expect(find.text('刷新后'), findsOneWidget);
        expect(
          tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey,
          isNot(revisionBefore),
          reason: 'Overview 手动刷新成功后推进展示周期',
        );
        expect(tester.takeException(), isNull);
      });

      testWidgets('普通列表${empty ? '空' : '短'}内容可以下拉刷新', (tester) async {
        final providers = installFakeBindings();
        for (final provider in providers.values) {
          provider.overviewUnsupported = true;
          provider.comics = empty ? [] : const [_FakeComic('short', '刷新前')];
        }
        await pumpExplorePage(tester, size: const Size(430, 800));
        await tapSourceTab(tester, '哔咔');
        await tapChip(tester, '推荐');
        final pica = providers['picacg']!;
        final before = pica.comicsRequests.length;
        final hostFinder = find.byType(CoverMotionPageHost);
        final revisionBefore =
            tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey;
        if (empty) expect(find.text('没有内容'), findsOneWidget);
        pica.comics = const [_FakeComic('fresh', '刷新后')];
        await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
        await tester.pumpAndSettle();
        expect(pica.comicsRequests, hasLength(before + 1));
        expect(find.text('刷新后'), findsOneWidget);
        expect(
          tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey,
          isNot(revisionBefore),
          reason: '列表手动刷新成功后推进展示周期',
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('Pixiv 探索瀑布流下拉刷新成功推进展示周期', (tester) async {
      ComicSource.sources.add(ComicSource.named(
        key: 'pixiv',
        name: 'Pixiv',
        data: <String, dynamic>{'token': 'token-pixiv'},
      ));
      final providers = installFakeBindings(includePixiv: true);
      final pixiv = providers['pixiv']!;
      pixiv.overviewSections = [
        ExploreSection(
          id: 'pixiv-recommendations',
          title: '推荐',
          entryId: 'pixiv.home',
          items: [_pixivComic('same-work', '刷新前作品')],
        ),
      ];
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, 'Pixiv');
      await tapChip(tester, '推荐');

      final before = pixiv.overviewRequests.length;
      final hostFinder = find.byType(CoverMotionPageHost);
      final revisionBefore =
          tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey;
      expect(find.text('刷新前作品'), findsOneWidget);

      pixiv.overviewSections = [
        ExploreSection(
          id: 'pixiv-recommendations',
          title: '推荐',
          entryId: 'pixiv.home',
          items: [_pixivComic('same-work', '刷新后作品')],
        ),
      ];
      await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
      await tester.pumpAndSettle();

      expect(pixiv.overviewRequests, hasLength(before + 1));
      expect(find.text('刷新后作品'), findsOneWidget);
      expect(
        tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey,
        isNot(revisionBefore),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('普通列表「从头刷新」成功推进展示周期', (tester) async {
      final providers = installFakeBindings();
      for (final provider in providers.values) {
        provider.overviewUnsupported = true;
        provider.comics = const [_FakeComic('same-work', '刷新前作品')];
      }
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '哔咔');
      await tapChip(tester, '推荐');

      final pica = providers['picacg']!;
      final before = pica.comicsRequests.length;
      final hostFinder = find.byType(CoverMotionPageHost);
      final revisionBefore =
          tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey;
      expect(find.text('从头刷新'), findsOneWidget);

      pica.comics = const [_FakeComic('same-work', '刷新后作品')];
      await tester.tap(find.text('从头刷新'));
      await tester.pumpAndSettle();

      expect(pica.comicsRequests, hasLength(before + 1));
      expect(find.text('刷新后作品'), findsOneWidget);
      expect(
        tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey,
        isNot(revisionBefore),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('下拉刷新失败不推进展示周期', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final hostFinder = find.byType(CoverMotionPageHost);
      final revisionBefore =
          tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey;
      final pending = Completer<ExploreResult<ExploreOverview>>();
      providers['jm']!.pendingOverview = pending;

      await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
      await tester.pump();
      pending.complete(const ExploreFailure<ExploreOverview>(
        ExploreError(ExploreErrorCode.network, '刷新请求失败'),
      ));
      await tester.pumpAndSettle();

      expect(find.text('刷新请求失败'), findsOneWidget);
      expect(
        tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey,
        revisionBefore,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('慢请求期间切源，迟到结果只更新原源', (tester) async {
      final providers = installFakeBindings();
      providers['picacg']!.overviewSections = const [
        ExploreSection(
          id: 'pica',
          title: '哔咔内容',
          entryId: 'picacg.home',
          items: [_FakeComic('pica', '目标源内容')],
        )
      ];
      await pumpExplorePage(tester);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final pending = Completer<ExploreResult<ExploreOverview>>();
      providers['jm']!.pendingOverview = pending;
      // 闸门必须有兜底释放：中途任何断言失败都不能把这发慢请求永远挂着，
      // 否则后续 `pumpAndSettle` 之类会一直等它（红的位置还会漂到别的用例）。
      void releaseGate() {
        if (pending.isCompleted) return;
        pending.complete(const ExploreSuccess(
            ExploreOverview(sourceKey: 'jm', entryId: 'jm.home', sections: [
          ExploreSection(
              id: 'late',
              title: '迟到分区',
              entryId: 'jm.home',
              items: [_FakeComic('late', '迟到源内容')]),
        ])));
      }

      try {
        await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
        await tester.pump(const Duration(seconds: 1));
        await tester.ensureVisible(sourceTab('哔咔'));
        await tester.tap(sourceTab('哔咔'));
        // 这里原来的 `pump(1s) + pump()` 是**固定延时**：`pump(1s)` 只跑**一帧**，
        // `TabController` 的 300ms 动画在这一帧里直接跳到终点（于是 `index` 立刻
        // 变成 1），但 `_warpToSelection` 里的 `animateToPage` 是**这一帧才开始**的
        // 一个 ticker，它还没被 tick 过 ⇒ `PageView.page` 仍是 0。这不代表产品错位，
        // 只代表"断言时动画还没跑"。改成有界谓词等待——等事实成立、不等时间过去：
        // 目标内容真的进了视口，且物理页已落到 `TabBar` 报告的下标。
        // 这里不能用 `pumpAndSettle`：下拉刷新的 `RefreshIndicator` 在请求挂起期间
        // 一直在转，永远不会收敛。40 帧 ≈ 2 × `kTabScrollDuration`(300ms)。
        await pumpUntil(tester, () {
          final index =
              tester.widget<TabBar>(find.byType(TabBar)).controller!.index;
          return find.text('目标源内容').evaluate().isNotEmpty &&
              (sourcePager(tester).page! - index).abs() < 1e-6;
        }, rounds: 40);
        expect(find.text('目标源内容'), findsOneWidget);
        // 强回归：切源后"选择 / 页签下标 / 物理页"三者必须一致。
        // 旧写法只 `pump(1s)` 一帧就断言内容可见，于是"页签已指向哔咔、物理页
        // 还停在禁漫"这种真实错位读不出来（目标内容确实被预览实体化过，文案是绿的）。
        final tabIndex =
            tester.widget<TabBar>(find.byType(TabBar)).controller!.index;
        expect(selectedSourceLabel(tester), '哔咔', reason: '必须真的切到了哔咔');
        expect(sourcePager(tester).page, closeTo(tabIndex.toDouble(), 1e-6),
            reason: '物理页必须停在 `TabBar` 报告的源，不能停在旧页');
        releaseGate();
        await tester.pumpAndSettle();
        expect(find.text('迟到源内容'), findsNothing);
        expect(find.text('目标源内容'), findsOneWidget);
        final before = providers['jm']!.overviewRequests.length;
        await tapSourceTab(tester, '禁漫');
        expect(find.text('迟到源内容'), findsOneWidget);
        expect(providers['jm']!.overviewRequests, hasLength(before));
        expect(tester.takeException(), isNull);
      } finally {
        releaseGate();
      }
    });

    testWidgets('普通字号推荐与榜单控制条不超过52dp，榜期仍可操作', (tester) async {
      installFakeBindings();
      await pumpExplorePage(tester, size: const Size(360, 640));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final toolbar = find.byKey(const ValueKey('explore-toolbar'));
      expect(tester.getSize(toolbar).height, lessThanOrEqualTo(52));
      await tapChip(tester, '榜单');
      expect(tester.getSize(toolbar).height, lessThanOrEqualTo(52));
      await selectOption(tester, '月排行');
      // 强回归：窄屏上"打开榜期菜单 → 选一项"同样不得把来源页滑走。
      // 曾经的 `selectOption` 先 `ensureVisible(menu)`，而入口胶囊右对齐、左边缘在
      // 360 宽下约 258 ⇒ `getOffsetToReveal(…, 0)` 要求走 0.72 页，`PageScrollPhysics`
      // 归到第 1 页并提交选择 —— 于是这里读完榜期文案后来源已经错了。
      expect(selectedSourceLabel(tester), '禁漫', reason: '换榜期不得改变选中来源');
      expect(find.text('月排行'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    /// 胶囊最外层的 `DecoratedBox` —— 浮层的**背景就画在它身上**
    /// （不是 `Ink.decoration`，见 `_FloatingCapsule` 的注释）。
    DecoratedBox capsuleBox(WidgetTester tester, Finder capsule) =>
        tester.widget<DecoratedBox>(find
            .descendant(of: capsule, matching: find.byType(DecoratedBox))
            .first);

    BoxDecoration capsuleDecor(WidgetTester tester, Finder capsule) =>
        capsuleBox(tester, capsule).decoration as BoxDecoration;

    /// 停泊区高度：拿**同一个首项**在两个状态下比 —— 滚到避让归零时首项离内容
    /// 区顶部只有一个列表自身的 `padding`，顶端时多出来的那块就是停泊区。
    double contentTopGap(WidgetTester tester) =>
        tester.getTopLeft(find.text('示例条目 0')).dy -
        tester.getTopLeft(find.byKey(const ValueKey('explore-toolbar'))).dy -
        tester.getSize(find.byKey(const ValueKey('explore-toolbar'))).height;

    testWidgets('顶部停泊区避让：滚下去归零、回顶恢复', (tester) async {
      installFakeBindings(overviewSections: [
        ExploreSection(
          id: 'many',
          title: '推荐内容',
          entryId: 'jm.home',
          items: List.generate(20, (i) => _FakeComic('item-$i', '示例条目 $i')),
        )
      ]);
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapChip(tester, '推荐');

      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      final toolbar = find.byKey(const ValueKey('explore-toolbar'));
      // 定位页签时可能带出一点滚动，先明确回到顶部再量停泊区。
      controller.jumpTo(0);
      await tester.pumpAndSettle();

      // ① 顶部：首行必须在浮层**下方**开始（不能像现状那样被按钮压住）。
      final itemTopAtTop = tester.getTopLeft(find.text('示例条目 0')).dy;
      expect(
          itemTopAtTop, greaterThanOrEqualTo(tester.getBottomLeft(toolbar).dy),
          reason: '顶端内容首行必须从停泊区下方开始，不能被浮层压住');
      final dock = contentTopGap(tester);
      expect(dock, greaterThanOrEqualTo(28), reason: '顶端要留出停泊区');

      // ② 向下滚：避让同步归零（027 被推翻的是"固定占位"，这里必须收干净）。
      controller.jumpTo(200);
      await tester.pumpAndSettle();
      final scrolledTop =
          tester.getTopLeft(find.byType(OnlineComicListItem).first).dy;
      expect(scrolledTop, lessThan(itemTopAtTop), reason: '滚下去之后停泊区归零，内容整体顶上去');

      // ③ 回顶：避让恢复，首行回到原位。
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      expect(
          tester.getTopLeft(find.text('示例条目 0')).dy, closeTo(itemTopAtTop, 0.5),
          reason: '回滚到顶要恢复停泊区');
      expect(contentTopGap(tester), closeTo(dock, 0.5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('靠近顶部无条件显示浮层（不用真滚到顶）', (tester) async {
      installFakeBindings(overviewSections: [
        ExploreSection(
          id: 'many',
          title: '推荐内容',
          entryId: 'jm.home',
          items: List.generate(40, (i) => _FakeComic('item-$i', '示例条目 $i')),
        )
      ]);
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapChip(tester, '推荐');

      // 先用**手势**滚下去（程序化滚动不会驱动浮层进度）。
      await tester.drag(find.byType(ListView), const Offset(0, -400));
      await tester.pumpAndSettle();
      final toolbar = find.byKey(const ValueKey('explore-toolbar'));
      expect(tester.getRect(toolbar).height, lessThan(32),
          reason: '滚下去之后浮层应该是缩小/淡出态');

      // 再往回滚到**顶附近**（不要求正好回到 0）：浮层必须已经完整露出来。
      await tester.drag(find.byType(ListView), const Offset(0, 400));
      await tester.pumpAndSettle();
      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      expect(controller.position.pixels, lessThan(32),
          reason: '用例前提：此时确实已经回到顶部附近');
      expect(tester.getRect(toolbar).height, closeTo(32, 0.5),
          reason: '靠近顶部要无条件完整显示（不是"必须滚到顶"才显示）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('浮层背景透明：未选中页签与入口按钮都不留底色', (tester) async {
      installFakeBindings(overviewSections: [
        ExploreSection(
          id: 'many',
          title: '推荐内容',
          entryId: 'jm.home',
          items: List.generate(12, (i) => _FakeComic('item-$i', '示例条目 $i')),
        )
      ]);
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '榜单');

      // 未选中页签：完全透明（无描边、无底色）。
      final unselected = capsuleDecor(tester, exploreTab('推荐'));
      expect(unselected.color, Colors.transparent);
      expect(unselected.border, isNull);
      expect(unselected.borderRadius, BorderRadius.circular(20));

      // 选中页签：主题色底 + 圆角 20（与右侧入口同一套）。
      final selected = capsuleDecor(tester, exploreTab('榜单'));
      expect(
          selected.color,
          Theme.of(tester.element(exploreTab('榜单')))
              .colorScheme
              .secondaryContainer);
      expect(selected.borderRadius, BorderRadius.circular(20));

      // 右侧入口按钮：默认透明（"收起后残留浅紫块"的直接来源）。
      // 只有榜单这类"多入口"页签才会渲染它。
      final entry = find.byType(PopupMenuButton<String>);
      expect(entry, findsOneWidget);
      expect(capsuleDecor(tester, entry).color, Colors.transparent,
          reason: '入口默认透明，只留文字 + 箭头');

      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      controller.jumpTo(200);
      await tester.pumpAndSettle();
      expect(capsuleDecor(tester, entry).color, Colors.transparent,
          reason: '滚下去后入口按钮不得留下浅紫色块');
      expect(tester.takeException(), isNull);
    });

    testWidgets('切源往返后入口按钮仍在且可弹出菜单（GlobalKey 不得跨源共用）', (tester) async {
      installFakeBindings();
      await pumpExplorePage(tester, size: const Size(430, 800));
      final entry = find.byType(PopupMenuButton<String>);

      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '榜单');
      expect(entry, findsOneWidget, reason: '首个源的入口按钮要在');

      // 探索页 keep-alive 会同时挂着多个源的 pane：入口按钮的反查 key 一旦
      // 跨源共用（`static const` GlobalKey），第二个源注册会失败并被整棵丢弃
      // ⇒ 按钮直接消失。这里来回切两次把它钉住。
      await tapSourceTab(tester, '哔咔');
      await tapChip(tester, '榜单');
      expect(entry, findsOneWidget, reason: '切到第二个源后入口按钮不能消失');
      await tapSourceTab(tester, '禁漫');
      expect(entry, findsOneWidget, reason: '切回来入口按钮也要还在');
      expect(tester.takeException(), isNull,
          reason: '不得出现重复 GlobalKey 之类的框架异常');

      // 而且真的能用：弹出菜单并选中另一个榜期。
      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, '月排行'));
      await tester.pumpAndSettle();
      expect(find.text('月排行'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('账号指纹变化在恢复时清掉旧内容并重载当前源', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final jm = providers['jm']!;
      final before = jm.overviewRequests.length;
      jm.accountVersion = 'account-2';
      jm.overviewSections = const [
        ExploreSection(
            id: 'new',
            title: '新账号推荐',
            entryId: 'jm.home',
            items: [_FakeComic('new', '新账号内容')])
      ];
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(jm.overviewRequests, hasLength(before + 1));
      expect(find.text('新账号内容'), findsOneWidget);
      expect(find.text('条目 1'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('账号变更后旧账号慢请求返回不会污染当前账号', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final jm = providers['jm']!;
      final pending = Completer<ExploreResult<ExploreOverview>>();
      jm.pendingOverview = pending;
      final before = jm.overviewRequests.length;
      await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 300));
      expect(jm.overviewRequests, hasLength(before + 1));
      jm.accountVersion = 'account-2';
      jm.pendingOverview = null;
      jm.overviewSections = const [
        ExploreSection(
            id: 'new',
            title: '新账号推荐',
            entryId: 'jm.home',
            items: [_FakeComic('new', '新账号内容')])
      ];
      pending.complete(const ExploreSuccess(
          ExploreOverview(sourceKey: 'jm', entryId: 'jm.home', sections: [
        ExploreSection(
            id: 'old',
            title: '旧账号推荐',
            entryId: 'jm.home',
            items: [_FakeComic('old', '禁止展示的旧账号结果')]),
      ])));
      await tester.pumpAndSettle();
      expect(find.text('禁止展示的旧账号结果'), findsNothing);
      expect(find.text('新账号内容'), findsOneWidget);
      expect(jm.overviewRequests, hasLength(before + 2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('320x640加2倍字体下三模式与榜期菜单都能操作', (tester) async {
      installFakeBindings();
      await pumpExplorePage(tester, size: const Size(320, 640), textScale: 2);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      await tapChip(tester, '榜单');
      await selectOption(tester, '月排行');
      expect(find.text('月排行'), findsOneWidget);
      await tapChip(tester, '分类');
      expect(find.text('目录项 1'), findsOneWidget);
      await tapSourceTab(tester, '哔咔');
      expect(chipSelected(tester, '分类'), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('大推荐分区按漫画行懒加载，不一次性构建整组', (tester) async {
      final comics = [
        for (var i = 0; i < 500; i++) _FakeComic('large-$i', '推荐条目 $i'),
      ];
      installFakeBindings(overviewSections: [
        ExploreSection(
            id: 'large', title: '大分区', entryId: 'jm.home', items: comics),
      ]);
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      expect(find.byType(OnlineComicListItem).evaluate().length,
          inInclusiveRange(1, 10));
      expect(find.text('推荐条目 499', skipOffstage: false), findsNothing);
      await tester.drag(find.byType(ListView), const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(find.byType(OnlineComicListItem).evaluate().length,
          lessThanOrEqualTo(12));
      expect(tester.takeException(), isNull);
    });

    testWidgets('切源有横向滑动过渡，动画帧不反复构建卡片', (tester) async {
      final providers = installFakeBindings();
      final comics = [
        _BuildProbeComic('jm-probe', '源一'),
        _BuildProbeComic('pica-probe', '源二')
      ];
      for (final entry in [('jm', comics[0]), ('picacg', comics[1])]) {
        providers[entry.$1]!.overviewSections = [
          ExploreSection(
              id: 'probe',
              title: '动画测试',
              entryId: '${entry.$1}.home',
              items: [entry.$2]),
        ];
      }
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      await tapSourceTab(tester, '哔咔');
      // 外层来源 PageView：过渡是否跟手就看它的 page。
      final pager = tester.widget<PageView>(find.byType(PageView)).controller!;
      expect(pager.page, 1.0);
      final requests = providers.values.fold(0, (sum, p) => sum + p.callCount);

      await tester.tap(sourceTab('禁漫'));
      // 过渡是内容区 PageView 横向滑动，不是淡入淡出：
      // 中途必须停在两页之间，否则就是"瞬切"。
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final mid = pager.page!;
      expect(mid, greaterThan(0.0), reason: '切源必须真的滑过去');
      expect(mid, lessThan(1.0), reason: '中途不得已经到位');

      final reads = comics.map((comic) => comic.titleReads).toList();
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(pager.page, 0.0, reason: '过渡结束必须落到目标页');
      expect(comics.map((comic) => comic.titleReads), reads,
          reason: '动画帧不得重建已经加载的卡片');
      expect(providers.values.fold(0, (sum, p) => sum + p.callCount), requests,
          reason: '过渡本身不得产生任何请求');
      expect(tester.takeException(), isNull);
    });

    testWidgets('菜单开合不重建已经加载的漫画卡片', (tester) async {
      final providers = installFakeBindings();
      final comic = _BuildProbeComic('probe', '重建探针');
      providers['jm']!.comics = [comic];
      useScreen(tester, const Size(430, 800));
      await tester.pumpWidget(_exploreApp(withShell: true));
      await tester.pumpAndSettle();
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '榜单');
      final reads = comic.titleReads;
      expect(reads, greaterThan(0));
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(comic.titleReads, reads, reason: '菜单的路由与焦点变化不应重建卡片');
      expect(tester.takeException(), isNull);
    });

    testWidgets('主导航内展开和关闭菜单不移动顶底栏、不刷新列表', (tester) async {
      final providers = installFakeBindings();
      useScreen(tester, const Size(430, 900));
      await tester.pumpWidget(_exploreApp(withShell: true));
      await tester.pumpAndSettle();
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '榜单');

      final menu = find.byType(PopupMenuButton<String>);
      final settings = find.byTooltip('设置').first;
      final settingsRect = tester.getRect(settings);
      final pageRect = tester.getRect(find.byType(ExplorePage));
      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller;
      final requestCount = providers['jm']!.callCount;

      Future<void> openMenu() async {
        await tester.tap(menu);
        // Cover the opening animation as well as the settled position.
        for (final duration in [16, 80, 160]) {
          await tester.pump(Duration(milliseconds: duration));
          expect(tester.getRect(settings), settingsRect);
          expect(tester.getRect(find.byType(ExplorePage)), pageRect);
        }
        await tester.pumpAndSettle();
        expect(find.text('禁漫 · 榜单范围'), findsOneWidget);
        expect(providers['jm']!.callCount, requestCount);
      }

      await openMenu();
      // Android's back action should only dismiss the popup.
      final navigator =
          tester.state<NavigatorState>(find.byType(Navigator).last);
      await navigator.maybePop();
      await tester.pumpAndSettle();
      expect(find.text('禁漫 · 榜单范围'), findsNothing);
      expect(settings.hitTestable(), findsOneWidget);

      await openMenu();
      await tester.tapAt(const Offset(16, 220));
      await tester.pumpAndSettle();
      expect(find.text('禁漫 · 榜单范围'), findsNothing);

      await openMenu();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('禁漫 · 榜单范围'), findsNothing);

      await openMenu();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, '总排行'));
      await tester.pumpAndSettle();
      expect(providers['jm']!.callCount, requestCount, reason: '选择当前入口也不得重载');
      expect(tester.widget<ListView>(find.byType(ListView)).controller,
          same(controller));
      expect(tester.getRect(settings), settingsRect);
      expect(tester.getRect(find.byType(ExplorePage)), pageRect);
      expect(tester.takeException(), isNull);
    });

    for (final brightness in Brightness.values) {
      testWidgets('窄屏大字号的${brightness.name}菜单可完整选择榜期', (tester) async {
        final providers = installFakeBindings();
        useScreen(tester, const Size(320, 700));
        await tester
            .pumpWidget(_exploreApp(textScale: 2, brightness: brightness));
        await tester.pumpAndSettle();
        await tapSourceTab(tester, '禁漫');
        await tapChip(tester, '榜单');
        await tester.tap(find.byType(PopupMenuButton<String>));
        await tester.pumpAndSettle();
        final option = find.widgetWithText(PopupMenuItem<String>, '月排行');
        expect(tester.getRect(option).left, greaterThanOrEqualTo(0));
        expect(tester.getRect(option).right, lessThanOrEqualTo(320));
        await tester.tap(option);
        await tester.pumpAndSettle();
        expect(providers['jm']!.comicsRequests.last.options.first, 'mv_m');
        expect(find.text('条目 mv_m-1'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  外层来源分页器（S4）：跟手横滑 / 邻页实体化 / 停用与重排
    // ─────────────────────────────────────────────────────────────────────────

    testWidgets('内容区横滑切源：跟手不改写选择，过半松手只落一页且不重复请求', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final jmBefore = providers['jm']!.overviewRequests.length;
      final pica = providers['picacg']!;

      final gesture =
          await tester.startGesture(tester.getCenter(find.byType(PageView)));
      await gesture.moveBy(const Offset(-40, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();

      final dragging = sourcePager(tester).page!;
      expect(dragging, greaterThan(0.05), reason: '内容必须真的跟手指走（不是松手后才换页）');
      expect(dragging, lessThan(0.5), reason: '用例前提：此时还没过半');
      expect(selectedSourceLabel(tester), '禁漫', reason: '拖动中不得改写选择');
      // 邻页已滑进视口 ⇒ 必须已经实体化，否则用户看到一整页空白。
      await pumpUntil(tester, () => pica.overviewRequests.isNotEmpty);
      expect(pica.overviewRequests, hasLength(1), reason: '邻页一开始滑入就要按正常路径首次加载');

      await gesture.moveBy(const Offset(-300, 0));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(selectedSourceLabel(tester), '哔咔', reason: '过半松手落到目标源');
      expect(sourcePager(tester).page, 1.0);
      expect(pica.overviewRequests, hasLength(1), reason: '落页不得再请求一次（实体化那次就够）');
      expect(providers['jm']!.overviewRequests, hasLength(jmBefore),
          reason: '滑走不得触发旧源重载');

      // 回切：不请求、内容还在。
      await tapSourceTab(tester, '禁漫');
      expect(selectedSourceLabel(tester), '禁漫');
      expect(providers['jm']!.overviewRequests, hasLength(jmBefore),
          reason: '已访源回切不得重新请求');
      expect(find.text('条目 1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('横滑取消：选择始终不变，已实体化的邻页留在保活里且不重复请求', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final jmBefore = providers['jm']!.overviewRequests.length;
      final pica = providers['picacg']!;

      final gesture =
          await tester.startGesture(tester.getCenter(find.byType(PageView)));
      await gesture.moveBy(const Offset(-40, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();
      await pumpUntil(tester, () => pica.overviewRequests.isNotEmpty);
      expect(pica.overviewRequests, hasLength(1));

      // 拖回去再松手：回弹到原页。
      await gesture.moveBy(const Offset(140, 0));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(selectedSourceLabel(tester), '禁漫', reason: '取消拖动不得留下选择');
      expect(sourcePager(tester).page, 0.0, reason: '必须回弹到原页');
      expect(providers['jm']!.overviewRequests, hasLength(jmBefore));
      expect(pica.overviewRequests, hasLength(1),
          reason: '取消不回滚已实体化的邻页，也不得重复请求');

      // 再真的滑过去：内容直接可用（不再多打一次请求）。
      await tester.drag(find.byType(PageView), const Offset(-320, 0));
      await tester.pumpAndSettle();
      expect(selectedSourceLabel(tester), '哔咔');
      expect(pica.overviewRequests, hasLength(1),
          reason: '取消时那次实体化就是它唯一一次首屏请求');
      expect(tester.takeException(), isNull);
    });

    testWidgets('预览过的邻源在真进入时用自己的内部页签，不继承当前源、也不多拉目录', (tester) async {
      // 这条用例钉的是**生产语义**，不是 helper 夹具：
      // ① 横滑把哔咔滑进来又回弹（`onNeighborVisible` 实体化 ⇒ 它就是"预览过"）；
      // ② 取消后仍停在禁漫，在**禁漫**上把页签切到「分类」—— 这一步过去会把
      //    「推荐」写进 `_sourceKinds['picacg']`（`_markVisited` 顺手
      //    `putIfAbsent(_storedKind())`），也可能让预览 pane 跟着重建成分类、
      //    白拉一次目录；
      // ③ 第一次真正进入哔咔：它必须落在**自己的**分类页签上，且目录只请求一次。
      //
      // 前置：会话选择必须先从真实 UI 摆到「禁漫·推荐」。上一条用例（横滑取消）
      // 最后真的滑进了哔咔，库级 `_sessionSourceKey` 会留成 `'picacg'` ——
      // 若不复位，本用例首帧就落在哔咔、`_buildPage` 的兜底重选当场把
      // `_sourceKinds['picacg']` 落成「推荐」，后面的"第一次真正进入哔咔"
      // 就变成了"回到已选择的源"，测的完全是另一件事。
      await primeSessionSelection(tester, source: '禁漫', chip: '推荐');
      final providers = installFakeBindings();
      final pica = providers['picacg']!;
      final jm = providers['jm']!;
      await pumpExplorePage(tester, size: const Size(430, 800));
      // 强断言"起点干净"：新装 registry 的哔咔从未被请求过，当前就是禁漫·推荐。
      expect(pica.overviewRequests, isEmpty, reason: '前置：哔咔还没被访问过');
      expect(pica.directoryRequests, isEmpty, reason: '前置：哔咔还没被访问过');
      expect(selectedSourceLabel(tester), '禁漫', reason: '前置：起始源是禁漫');
      expect(chipSelected(tester, '推荐'), isTrue, reason: '前置：起始页签是推荐');
      final jmOverviewBefore = jm.overviewRequests.length;

      final gesture =
          await tester.startGesture(tester.getCenter(find.byType(PageView)));
      await gesture.moveBy(const Offset(-40, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();
      // 前提：邻源已滑进视口并完成首屏预取（这条路径由生产代码的
      // `onNeighborVisible` 推动，不是测试手动激活的）。
      await pumpUntil(tester, () => pica.overviewRequests.isNotEmpty);
      expect(pica.overviewRequests, hasLength(1), reason: '预览必须实体化并首次加载');
      expect(selectedSourceLabel(tester), '禁漫', reason: '拖动中还没换源');

      // 回弹取消：选择始终留在禁漫。
      await gesture.moveBy(const Offset(140, 0));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(selectedSourceLabel(tester), '禁漫', reason: '取消预览不得留下选择');
      expect(sourcePager(tester).page, 0.0, reason: '必须回弹到原页');
      expect(pica.directoryRequests, isEmpty, reason: '预览态是推荐页，不该拉目录');

      // 在**禁漫**上切到「分类」：预览中的哔咔不得跟着变、更不得顺手拉目录。
      await tapChip(tester, '分类');
      await tester.pumpAndSettle();
      expect(selectedSourceLabel(tester), '禁漫', reason: '切内部页签不得换源');
      expect(pica.directoryRequests, isEmpty,
          reason: '自己没被选中时不得因为"隔壁切了页签"去拉目录');
      expect(pica.overviewRequests, hasLength(1),
          reason: '预览 pane 不得因当前源换页签而重建成分类');

      // 第一次真正进入哔咔：用自己的页签（分类），目录恰好一次。
      await tapSourceTab(tester, '哔咔');
      await tester.pumpAndSettle();
      expect(selectedSourceLabel(tester), '哔咔', reason: '必须真的切到了哔咔');
      expect(chipSelected(tester, '分类'), isTrue,
          reason: '首次进入该源要落定在「选择那一刻」的页签（分类），不能被预览期的推荐钉死');
      expect(pica.directoryRequests, hasLength(1), reason: '目录只请求一次');
      expect(find.text('目录项 1'), findsOneWidget);

      // 回切禁漫：不重新请求，也不重复拉目录。
      expect(jm.directoryRequests, hasLength(1), reason: '禁漫的分类目录只请求一次');
      await tapSourceTab(tester, '禁漫');
      expect(selectedSourceLabel(tester), '禁漫');
      expect(chipSelected(tester, '分类'), isTrue);
      expect(jm.directoryRequests, hasLength(1), reason: '已访源回切不得重新请求目录');
      expect(jm.overviewRequests, hasLength(jmOverviewBefore),
          reason: '禁漫推荐页只在最初加载一次（预览/切页签/回切都不得触发重载）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('页面重建仍记住会话选择：源与内部页签都不丢', (tester) async {
      // 这条守的是**运行时契约**本身：库级 `_sessionSourceKey` / `_sessionKind`
      // 存在的意义就是"切 tab、重建页面后回到上次看到的地方"。
      // [primeSessionSelection] 只断言"选择落到了指定位置"，随后就卸载页面；
      // 若将来有人为了隔离用例而把这两个库级变量改成"每次新建页面就清空"，
      // 上面那些用例照样绿，用户体验却退化成"每次都回到第一个源"。
      // 所以这里显式走一遍：选到「哔咔·分类」→ 卸载 → 重建，必须还在那儿。
      final providers = installFakeBindings();
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '哔咔');
      await tapChip(tester, '分类');
      expect(selectedSourceLabel(tester), '哔咔');
      expect(chipSelected(tester, '分类'), isTrue);
      expect(find.text('目录项 1'), findsOneWidget);

      // 卸载整棵页面（State 里的 `_visited` / `_sourceKinds` 全没了）。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(find.byType(TabBar), findsNothing);

      // 用**同一个** registry 重建页面：新 State，但库级会话选择还在。
      await pumpExplorePage(tester, size: const Size(430, 800));
      expect(selectedSourceLabel(tester), '哔咔', reason: '重建后必须回到上次的源');
      expect(chipSelected(tester, '分类'), isTrue, reason: '重建后必须回到上次的内部页签');
      expect(find.text('目录项 1'), findsOneWidget, reason: '重建后要能直接渲染上次的内容');
      expect(providers['picacg']!.directoryRequests, isNotEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('当前源被停用：按剩余有序源兜底到首个，并换掉旧 controller', (tester) async {
      // 前置：会话选择先摆到「禁漫·推荐」。上面两条用例会把库级会话留在
      // 「哔咔 / 分类」（横滑取消最后真的滑进了哔咔，预览用例又在禁漫上切过分类），
      // 那样本用例首帧就在哔咔·分类上，兜底后 `_storedKind` 给出 category ⇒
      // 哔咔发的是 **directory** 而不是 overview，"兜底后的源要真的加载"这条
      // overview 断言就成了假前提（实际失败信息是 overviewRequests == []）。
      await primeSessionSelection(tester, source: '禁漫', chip: '推荐');
      final disabled = <String>{};
      final providers = installFakeBindings(
        sourceEnabled: (key) => !disabled.contains(key),
      );
      await pumpExplorePage(tester, size: const Size(430, 800));
      // 强断言"起点干净"：哔咔未被访问过、当前就是禁漫·推荐。
      expect(providers['picacg']!.overviewRequests, isEmpty,
          reason: '前置：哔咔还没被访问过');
      expect(providers['picacg']!.directoryRequests, isEmpty,
          reason: '前置：哔咔还没被访问过');
      expect(selectedSourceLabel(tester), '禁漫', reason: '前置：起始源是禁漫');
      expect(chipSelected(tester, '推荐'), isTrue, reason: '前置：起始页签是推荐');
      final jmRequests = providers['jm']!.overviewRequests.length;
      final before = tester.widget<TabBar>(find.byType(TabBar)).controller!;

      // 停用当前源（生产里由设置页落盘后广播；这里直接走同一个通知入口）。
      disabled.add('jm');
      ComicSource.notifyAvailabilityChanged('jm');
      await tester.pumpAndSettle();

      expect(find.byType(Tab), findsNWidgets(3), reason: '停用的源必须从页签里消失');
      expect(find.text('禁漫'), findsNothing);
      expect(selectedSourceLabel(tester), '哔咔', reason: '选中源停用后按剩余有序源落到首个可用源');
      expect(sourcePager(tester).page, 0.0, reason: '下标是投影，必须跟着新顺序归零');
      expect(providers['picacg']!.overviewRequests, isNotEmpty,
          reason: '兜底后的源要真的加载');
      expect(providers['jm']!.overviewRequests, hasLength(jmRequests),
          reason: '停用之后不得再对被停用的源发请求');

      final after = tester.widget<TabBar>(find.byType(TabBar)).controller!;
      expect(identical(after, before), isFalse,
          reason: 'length 变了必须换 controller');
      expect(after.length, 3);
      expect(before.animation, isNull, reason: '旧 controller 必须被 dispose 释放');
      expect(tester.takeException(), isNull);
    });

    testWidgets('来源重排：下标重新投影到同一选中源，内容不串台', (tester) async {
      final order = <String>['jm', 'picacg', 'ehentai', 'nhentai'];
      final providers = installFakeBindings(
        orderSources: (sources) => <ExploreSourceDescriptor>[
          for (final key in order)
            ...sources.where((source) => source.sourceKey == key),
        ],
      );
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      expect(selectedSourceLabel(tester), '禁漫');
      expect(tester.widget<TabBar>(find.byType(TabBar)).controller!.index, 0);
      final before = tester.widget<TabBar>(find.byType(TabBar)).controller!;

      // 把禁漫挪到最后（生产里只在设置页发生）。
      order
        ..clear()
        ..addAll(const ['picacg', 'ehentai', 'nhentai', 'jm']);
      ComicSource.notifyAvailabilityChanged();
      await tester.pumpAndSettle();

      final tabs = tester.widget<TabBar>(find.byType(TabBar));
      expect([for (final tab in tabs.tabs) (tab as Tab).text],
          ['哔咔', 'E-Hentai（未登录）', 'Nhentai（未登录）', '禁漫']);
      expect(selectedSourceLabel(tester), '禁漫', reason: '重排只换位置，选中源必须还是同一个');
      expect(tabs.controller!.index, 3, reason: '下标必须按新顺序重新投影');
      expect(identical(tabs.controller, before), isFalse,
          reason: '顺序变了必须显式重建 controller');
      expect(before.animation, isNull, reason: '旧 controller 必须被释放');
      expect(find.text('条目 1'), findsOneWidget, reason: '内容必须还是禁漫的');
      expect(providers['jm']!.overviewRequests, isNotEmpty);
      expect(tester.takeException(), isNull);
    });

    for (final policy in [
      exploreCachePolicySession,
      exploreCachePolicyPersistent
    ]) {
      testWidgets('保活档 $policy：真实保存排序立即投影，账号失效与移除只影响目标源', (tester) async {
        SharedPreferences.setMockInitialValues({});
        final savedSlots = {
          comicSourceSettingsIndex: appdata.settings[comicSourceSettingsIndex],
          exploreCachePolicySettingIndex:
              appdata.settings[exploreCachePolicySettingIndex],
        };
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox());
          await tester.runAsync(() async {
            await ComicSourcePreferences.save(savedSlots);
            await ExploreSnapshotStore.instance.clearAll();
          });
        });
        ComicSource.sources.add(ComicSource.named(
          key: 'ehentai',
          name: 'E-Hentai',
          data: {'token': 'token-eh'},
        ));
        final providers = installFakeBindings(
          sourceEnabled: (key) =>
              ComicSourceSettings.fromSettings(appdata.settings).isEnabled(key),
          orderSources: (sources) =>
              ComicSourceSettings.fromSettings(appdata.settings)
                  .orderPages('sources', sources, (source) => source.sourceKey),
        );
        providers['ehentai']!.loggedIn = true;
        for (final entry in providers.entries) {
          entry.value.overviewSections = [
            ExploreSection(
                id: '${entry.key}-many',
                title: '${entry.key} 推荐',
                entryId: '${entry.key}.home',
                items: List.generate(
                    40,
                    (i) =>
                        _FakeComic('${entry.key}-$i', '${entry.key} 内容 $i'))),
          ];
        }
        final config = ComicSourceSettings(
          enabled: {for (final key in providers.keys) key: true},
          pageOrder: {
            'sources': ['jm', 'picacg', 'ehentai', 'nhentai']
          },
        );
        await tester.runAsync(() async {
          await ExploreSnapshotStore.instance.clearAll();
          await ComicSourcePreferences.save({
            comicSourceSettingsIndex: config.encode(),
            exploreCachePolicySettingIndex: policy,
          });
        });
        expect(appdata.settings[exploreCachePolicySettingIndex], policy);
        useScreen(tester, const Size(430, 800));
        await tester.pumpWidget(_exploreApp());

        // `ExploreKeepAliveSwitcher` 会用 `KeyedSubtree(key: children[i].key)`
        // 把每个内容页再包一层，key 与内容页**完全相同**；`_ExploreFeed` 自己也带
        // 着 `ValueKey('$key.home')`。于是 `find.byKey` 会同时命中「外壳」与「内容」，
        // `tester.state(...)` / 后代搜索就变成 "Too many elements"。
        // 这里排除 `KeyedSubtree` 外壳，只留真正的内容页；生产 key 一个字不改。
        Finder feed(String key) => find.byWidgetPredicate(
              (widget) =>
                  widget is! KeyedSubtree &&
                  widget.key == ValueKey('$key.home'),
              skipOffstage: false,
            );
        Finder pane(String key) => find.byKey(
            ValueKey<(ExploreRegistry, String, (String, bool)?)>((
              ExploreBindings.instance!.registry,
              key,
              (providers[key]!.contextFingerprint, providers[key]!.loggedIn),
            )),
            skipOffstage: false);
        Finder scroller(String key) => find.descendant(
            of: feed(key),
            matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Scrollable &&
                    axisDirectionToAxis(widget.axisDirection) == Axis.vertical,
                skipOffstage: false),
            skipOffstage: false);
        Future<void> selectReady(String key, String label) async {
          await tester.ensureVisible(sourceTab(label));
          await tester.tap(sourceTab(label));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
          await tester.ensureVisible(chipFinder('推荐'));
          await tester.tap(chipFinder('推荐'));
          for (var frame = 0; frame < 200; frame++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 2)));
            await tester.pump(const Duration(milliseconds: 16));
            if (scroller(key).evaluate().isNotEmpty) break;
          }
          expect(scroller(key), findsOneWidget,
              reason: '真实 $key feed 应加载并挂载滚动视口');
          await tester.pumpAndSettle();
          expect(selectedSourceLabel(tester), label);
        }

        await selectReady('jm', '禁漫');
        await tester.drag(scroller('jm'), const Offset(0, -250));
        await tester.pumpAndSettle();
        await selectReady('picacg', '哔咔');
        await tester.drag(scroller('picacg'), const Offset(0, -400));
        await tester.pumpAndSettle();
        await selectReady('ehentai', 'E-Hentai');
        final oldC = tester.state(pane('ehentai'));
        final oldCFeed = tester.state(feed('ehentai'));
        await selectReady('picacg', '哔咔');

        final initialStates = <String, (State, State)>{
          for (final key in ['jm', 'picacg'])
            key: (tester.state(pane(key)), tester.state(feed(key))),
        };
        final observedStates = <String, Set<State>>{
          for (final key in initialStates.keys)
            key: {initialStates[key]!.$1, initialStates[key]!.$2},
        };
        final positions = {
          for (final key in initialStates.keys)
            key: tester.state<ScrollableState>(scroller(key)).position,
        };
        final offsets = {
          for (final entry in positions.entries) entry.key: entry.value.pixels
        };
        final requests = {
          for (final key in initialStates.keys) key: providers[key]!.callCount
        };
        final generations = {
          for (final key in initialStates.keys)
            key: ComicSource.find(key)!.onlineGeneration
        };
        expect(offsets['jm'], greaterThan(100));
        expect(offsets['picacg'], greaterThan(100));
        void expectRetained() {
          for (final key in initialStates.keys) {
            final states = (tester.state(pane(key)), tester.state(feed(key)));
            observedStates[key]!
              ..add(states.$1)
              ..add(states.$2);
            expect(states.$1, same(initialStates[key]!.$1));
            expect(states.$2, same(initialStates[key]!.$2));
            expect(observedStates[key], hasLength(2),
                reason: '$key pane/feed 初始化实例数不能增加');
            expect(
                observedStates[key]!.where((state) => !state.mounted), isEmpty,
                reason: '$key 未失效，pane/feed 的 dispose 次数必须仍为 0');
            final position =
                tester.state<ScrollableState>(scroller(key)).position;
            expect(position, same(positions[key]));
            expect(position.pixels, closeTo(offsets[key]!, 1e-6),
                reason: '$key 非零滚动位置必须严格保持');
            expect(providers[key]!.callCount, requests[key],
                reason: '$key 不能因其他来源重排/失效而重请求');
            expect(ComicSource.find(key)!.onlineGeneration, generations[key]);
          }
          expect(selectedSourceLabel(tester), '哔咔');
        }

        final before = tester.widget<TabBar>(find.byType(TabBar)).controller!;
        config.pageOrder['sources'] = ['ehentai', 'nhentai', 'picacg', 'jm'];
        // 生产保存只改 pageOrder，contentChanged=false；不另发通知或手动触发重建。
        await tester.runAsync(() => ComicSourcePreferences.saveConfig(config));
        await tester.pumpAndSettle();
        final tabs = tester.widget<TabBar>(find.byType(TabBar));
        expect([for (final tab in tabs.tabs) (tab as Tab).text],
            ['E-Hentai', 'Nhentai（未登录）', '哔咔', '禁漫']);
        expect(tabs.controller!.index, 2);
        expect(sourcePager(tester).page, 2.0);
        expect(tabs.controller, isNot(same(before)));
        expect(before.animation, isNull);
        expectRetained();

        final cRequests = providers['ehentai']!.callCount;
        providers['ehentai']!.accountVersion = 'account-2';
        ComicSource.find('ehentai')!.data['token'] = 'token-eh-account-2';
        ComicSource.notifyAvailabilityChanged('ehentai');
        await tester.pumpAndSettle();
        expect(oldC.mounted, isFalse);
        expect(oldCFeed.mounted, isFalse, reason: '真正变化账号的旧 feed 必须销毁');
        expectRetained();
        await selectReady('ehentai', 'E-Hentai');
        final newC = tester.state(pane('ehentai'));
        expect(newC, isNot(same(oldC)));
        expect(providers['ehentai']!.callCount, greaterThan(cRequests),
            reason: '真正变化账号的来源必须按新身份重新加载');
        await selectReady('picacg', '哔咔');
        expectRetained();

        config.enabled['ehentai'] = false;
        await tester.runAsync(() => ComicSourcePreferences.saveConfig(config));
        await tester.pumpAndSettle();
        expect(find.text('E-Hentai'), findsNothing);
        expect(newC.mounted, isFalse);
        expectRetained();
        config.pageVisibility['sources/nhentai'] = false;
        await tester.runAsync(() => ComicSourcePreferences.saveConfig(config));
        await tester.pumpAndSettle();
        expect(find.byType(Tab), findsNWidgets(2));
        expectRetained();
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('已访源在后台被账号变更判废：迟到结果不得冒出来，回切按新账号重拉', (tester) async {
      final providers = installFakeBindings();
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final jm = providers['jm']!;

      // 让禁漫挂着一个"旧账号"的慢请求，然后滑到哔咔 —— 禁漫进保活、请求仍在飞。
      final pending = Completer<ExploreResult<ExploreOverview>>();
      jm.pendingOverview = pending;
      await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 300));
      // 刷新圈还在转（请求挂着），这一段**不能用 `pumpAndSettle`**：它会一直不收敛。
      await tester.drag(find.byType(PageView), const Offset(-320, 0));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      expect(selectedSourceLabel(tester), '哔咔');

      // 后台换账号并广播：禁漫被判废（虽然它现在不可见）。
      jm.accountVersion = 'account-2';
      jm.pendingOverview = null;
      jm.overviewSections = const [
        ExploreSection(
            id: 'new',
            title: '新账号推荐',
            entryId: 'jm.home',
            items: [_FakeComic('new', '新账号内容')])
      ];
      ComicSource.notifyAvailabilityChanged('jm');
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      expect(selectedSourceLabel(tester), '哔咔', reason: '后台源判废不得改变当前选择');

      // 旧账号的响应此刻才回来：必须被丢弃（连隐藏页里都不许留）。
      pending.complete(const ExploreSuccess(
          ExploreOverview(sourceKey: 'jm', entryId: 'jm.home', sections: [
        ExploreSection(
            id: 'old',
            title: '旧账号推荐',
            entryId: 'jm.home',
            items: [_FakeComic('old', '禁止展示的旧账号结果')]),
      ])));
      await tester.pumpAndSettle();
      expect(find.text('禁止展示的旧账号结果', skipOffstage: false), findsNothing,
          reason: '判废后的迟到结果不得写回任何一层（含保活页）');

      // 回切：必须按新账号重新拉一次，展示新内容。
      final before = jm.overviewRequests.length;
      await tapSourceTab(tester, '禁漫');
      expect(jm.overviewRequests.length, greaterThan(before),
          reason: '判废的源回切必须重新请求（不是复用旧 pane）');
      expect(find.text('新账号内容'), findsOneWidget);
      expect(find.text('禁止展示的旧账号结果', skipOffstage: false), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('全部源停用：显示既有空态，不渲染页签也不崩', (tester) async {
      final disabled = <String>{};
      installFakeBindings(sourceEnabled: (key) => !disabled.contains(key));
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapSourceTab(tester, '禁漫');

      disabled.addAll(const ['jm', 'picacg', 'ehentai', 'nhentai']);
      ComicSource.notifyAvailabilityChanged();
      await tester.pumpAndSettle();

      expect(find.text('没有可用的探索源'), findsOneWidget);
      expect(find.byType(TabBar), findsNothing,
          reason: '没有来源时不得渲染空的分页器（TabController.length 必须 ≥ 1）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('单源：只有一个页签，横滑不产生任何切换', (tester) async {
      final disabled = <String>{'picacg', 'ehentai', 'nhentai'};
      final providers = installFakeBindings(
        sourceEnabled: (key) => !disabled.contains(key),
      );
      await pumpExplorePage(tester, size: const Size(430, 800));
      await tapChip(tester, '推荐');

      expect(find.byType(Tab), findsOneWidget);
      expect(selectedSourceLabel(tester), '禁漫');
      final requests = providers['jm']!.overviewRequests.length;

      await tester.drag(find.byType(PageView), const Offset(-300, 0));
      await tester.pumpAndSettle();

      expect(selectedSourceLabel(tester), '禁漫');
      expect(sourcePager(tester).page, 0.0, reason: '单源没有邻页可去');
      expect(providers['jm']!.overviewRequests, hasLength(requests));
      expect(tester.takeException(), isNull);
    });

    testWidgets('长来源名 + 320x640 + 2 倍字号：页签横向滚动可选中且不溢出', (tester) async {
      final providers = installFakeBindings();
      // 挂在**第二个**源上：首个源的长页签本来就贴左沿，测不到"必须先滚动"。
      // 用已登录的 picacg，页签文案不带「（未登录）」后缀。
      const longName = '一个特别特别长的来源名字用来验证横向滚动与省略';
      providers['picacg']!.descriptor = _descriptorFor('picacg', longName);
      await pumpExplorePage(tester, size: const Size(320, 640), textScale: 2);
      // 显式落到首个源：`_sessionSourceKey` 是跨用例保留的库级变量，不点一次
      // 就可能停在上一个用例选中的源上，页签条也会跟着被滚到别处。
      await tapSourceTab(tester, '禁漫');

      expect(tester.takeException(), isNull,
          reason: '320x640 + 2 倍字号不得 overflow');
      final tabBar = find.byType(TabBar);
      expect(tester.getRect(tabBar).width, lessThanOrEqualTo(320),
          reason: '页签条不得撑出屏幕');
      expect(tester.getRect(find.byType(PageView)).height, greaterThan(0),
          reason: '内容区必须还有可用高度');

      // 长名字必须能滚到并点中（不是被裁掉后无法触达）。
      final target = sourceTab(longName);
      final beforeDx = tester.getTopLeft(target).dx;
      expect(beforeDx, greaterThan(0), reason: '用例前提：该页签一开始被前面的页签挤到右边');
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      final rect = tester.getRect(target);
      expect(rect.left, lessThan(beforeDx), reason: '页签条必须先横向滚过去');
      expect(rect.left, greaterThanOrEqualTo(-0.5));
      // 超长页签本身可能比屏幕还宽，所以点它的**可见部分**而不是几何中心。
      final tapX = rect.left + 16;
      expect(tapX, lessThan(320), reason: '可见部分必须落在屏内');
      await tester.tapAt(Offset(tapX, rect.center.dy));
      await tester.pumpAndSettle();
      expect(selectedSourceLabel(tester), longName);
      expect(tester.takeException(), isNull);
    });

    testWidgets('横屏 720x360 大字号：页签与内容区几何都不为负、不重叠', (tester) async {
      installFakeBindings();
      await pumpExplorePage(tester, size: const Size(720, 360), textScale: 1.5);
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');

      final tabBar = tester.getRect(find.byType(TabBar));
      final view = tester.getRect(find.byType(PageView));
      expect(tabBar.height, inInclusiveRange(40, 56),
          reason: '页签条高度沿用既有 42dp 页签（+指示器），不随字号膨胀');
      expect(view.top, greaterThanOrEqualTo(tabBar.bottom - 0.5),
          reason: '内容区必须在页签下方，不得压上去');
      expect(view.height, greaterThan(200), reason: '横屏下内容区仍要够高');
      expect(view.bottom, lessThanOrEqualTo(360 + 0.5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('手势优先级：斜向拖动只滚列表、不换源；页签条横向拖动只滚页签', (tester) async {
      installFakeBindings(overviewSections: [
        ExploreSection(
            id: 'many',
            title: '推荐内容',
            entryId: 'jm.home',
            items: List.generate(30, (i) => _FakeComic('item-$i', '示例条目 $i'))),
      ]);
      await pumpExplorePage(tester, size: const Size(320, 640));
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      final list = tester.widget<ListView>(find.byType(ListView)).controller!;
      expect(list.offset, 0);

      // 主要朝上的斜向拖动：内层竖向列表先消费，页面不得跟着换源。
      await tester.drag(find.byType(ListView), const Offset(-30, -200));
      await tester.pumpAndSettle();
      expect(list.offset, greaterThan(0), reason: '竖向列表必须真的滚起来');
      expect(selectedSourceLabel(tester), '禁漫', reason: '斜向拖动不得被外层当成换源');
      expect(sourcePager(tester).page, 0.0);

      // 页签条自身的横向拖动：只滚页签，不换源（窄屏上 4 个页签一定超宽）。
      final longTab = sourceTab('E-Hentai（未登录）');
      final beforeDx = tester.getTopLeft(longTab).dx;
      await tester.drag(find.byType(TabBar), const Offset(-120, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(longTab).dx, lessThan(beforeDx),
          reason: '页签条必须先消费横向手势（滚动而不是切页）');
      expect(selectedSourceLabel(tester), '禁漫', reason: '滚页签不得改写选择');
      expect(sourcePager(tester).page, 0.0, reason: '滚页签不得带动内容区');
      expect(tester.takeException(), isNull);
    });

    const qaDirectory = String.fromEnvironment('EXPLORE_QA_DIR');
    testWidgets('中性数据视觉验收截图', (tester) async {
      final previousShadows = debugDisableShadows;
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = previousShadows);
      await tester.runAsync(() async {
        final bytes = await File('C:/Windows/Fonts/msyh.ttc').readAsBytes();
        await (FontLoader('ExploreQA')
              ..addFont(Future.value(ByteData.sublistView(bytes))))
            .load();
        final icons =
            await File('build/unit_test_assets/fonts/MaterialIcons-Regular.otf')
                .readAsBytes();
        await (FontLoader('MaterialIcons')
              ..addFont(Future.value(ByteData.sublistView(icons))))
            .load();
      });
      final providers = installFakeBindings(overviewSections: const [
        ExploreSection(id: 'sketch', title: '今日推荐', entryId: 'jm.home', items: [
          _FakeComic('1001', '山间写生与城市速写'),
          _FakeComic('1002', '周末旅行手记')
        ]),
        ExploreSection(
            id: 'latest',
            title: '最近更新',
            entryId: 'jm.home',
            items: [_FakeComic('1003', '植物观察图鉴')]),
      ]);
      for (final provider in providers.values) {
        provider.loggedIn = true;
        final descriptor = provider.descriptor;
        provider.descriptor = ExploreSourceDescriptor(
            sourceKey: descriptor.sourceKey,
            name: descriptor.name,
            entries: [
              ExploreEntry(
                  id: '${descriptor.sourceKey}.home',
                  label: '主页推荐',
                  kind: ExploreSectionKind.recommend),
              ...descriptor.entries.where((e) => !e.id.endsWith('.home')),
              ExploreEntry(
                  id: '${descriptor.sourceKey}.latest',
                  label: '最新',
                  kind: ExploreSectionKind.recommend),
              ExploreEntry(
                  id: '${descriptor.sourceKey}.week',
                  label: '每周推荐',
                  kind: ExploreSectionKind.recommend),
            ]);
        provider.directoryGroups = [
          ExploreCategoryGroup(id: 'types', title: '分类', items: [
            for (final label in [
              '大家都在看',
              '最近更新',
              '编辑推荐',
              '全彩',
              '长篇',
              '短篇',
              '原创',
              '同人',
              '插画',
              '冒险',
              '日常',
              '奇幻'
            ])
              ExploreCategoryItem(
                  id: label,
                  label: label,
                  route: ExploreCategoryTarget(kind: 'native', value: label)),
          ]),
          ExploreCategoryGroup(
              id: 'themes',
              title: '主题',
              isSearch: true,
              items: [
                for (final label in [
                  '旅行',
                  '城市',
                  '自然',
                  '植物',
                  '艺术',
                  '历史',
                  '科学',
                  '生活'
                ])
                  ExploreCategoryItem(
                      id: label,
                      label: label,
                      isSearch: true,
                      route:
                          ExploreCategoryTarget(kind: 'search', value: label)),
              ]),
        ];
      }
      useScreen(tester, const Size(430, 900));
      final captureKey = GlobalKey();
      await tester
          .pumpWidget(_exploreApp(captureKey: captureKey, withShell: true));
      await tester.pumpAndSettle();
      await tapSourceTab(tester, '禁漫');
      await tapChip(tester, '推荐');
      Future<void> capture(String fileName) async {
        final boundary = captureKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          final file = File('$qaDirectory/$fileName');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }

      await capture('探索-首页.png');
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await capture('探索-入口菜单.png');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tapChip(tester, '分类');
      await capture('探索-分类.png');
      expect(tester.takeException(), isNull);
      debugDisableShadows = previousShadows;
    }, skip: qaDirectory.isEmpty);
  });
}
