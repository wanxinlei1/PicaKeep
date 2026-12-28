/// 来源分页器的真实组件测试（TabController + TabBar + 按来源 key 保活的 PageView）。
///
/// 这里压的是**手感和保活**这两件最容易被"看起来能用"骗过去的事：
/// - 横滑必须真的跟手（内容跟手指走、顶部指示器同步位移），松手才吸附；
/// - 拖动中不得改写选择，取消拖动不得产生任何选择回调；
/// - 滑走的页必须保活（State 不重建、滚动位置不丢），回切不重新加载；
/// - 过渡期邻页虽然可见，但还没被选中：不吃命中、不进语义。
///
/// 全部用真实手势与真实 PageView，不打桩滚动逻辑。
library;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/explore/explore_source_pager.dart';

/// 记录"被建过几次 / 被销毁过几次"的内容页，用来证明保活是否真的生效。
class _Probe extends StatefulWidget {
  const _Probe({super.key, required this.label});

  final String label;

  static final Map<String, int> inits = <String, int>{};
  static final Map<String, int> disposes = <String, int>{};

  static void reset() {
    inits.clear();
    disposes.clear();
  }

  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _Probe.inits.update(widget.label, (v) => v + 1, ifAbsent: () => 1);
  }

  @override
  void dispose() {
    _Probe.disposes.update(widget.label, (v) => v + 1, ifAbsent: () => 1);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 每个内容页都给足高度，才能验证"滚动位置随保活一起回来"。
    return ListView.builder(
      controller: _scroll,
      itemCount: 60,
      itemBuilder: (_, i) =>
          SizedBox(height: 40, child: Text('${widget.label} 行 $i')),
    );
  }
}

/// 一直在动的内容页：用来验证"隐藏源不吃 tick"。
///
/// 刻意**不用** `AnimationController`：这里要证明的是"回调真的每帧被调用"，
/// 而不是某个属性看起来像在动。直接用 `TickerProvider.createTicker` 数真实回调，
/// `TickerMode(enabled: false)` 会把这个 ticker mute 掉，计数立刻停住。
class _TickingProbe extends StatefulWidget {
  const _TickingProbe({super.key});

  @override
  State<_TickingProbe> createState() => _TickingProbeState();
}

class _TickingProbeState extends State<_TickingProbe>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;

  /// 真实 tick 回调次数：只增不减，由测试比较"推进前后是否增长"来判定。
  int ticks = 0;

  @override
  void initState() {
    super.initState();
    // 必须在 initState 里就启动：测试的第一条断言是"确实有帧在调度"，
    // 惰性到首次读取才启动会让那条断言读到 0 帧。
    _ticker = createTicker(_onTick)..start();
  }

  void _onTick(Duration _) {
    if (!mounted) return;
    ticks++;
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const Text('ticking');
}

/// 极简宿主：只做「选中项 + 顺序」两件事，模拟页面把 `selectedKey` 投影给分页器。
class _Host extends StatelessWidget {
  const _Host({
    required this.order,
    required this.selected,
    this.onSelected,
    this.onNeighborVisible,
    this.disableAnimations = false,
    this.tickingKeys = const <String>{},
  });

  final List<String> order;
  final ValueNotifier<String> selected;

  /// 只做**观察**（断言回调次数与内容），采纳与否由 [_Host] 自己完成。
  final ValueChanged<String>? onSelected;
  final ValueChanged<String>? onNeighborVisible;
  final bool disableAnimations;

  /// 用"一直在动"的探针代替普通内容页的来源集合。
  final Set<String> tickingKeys;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(disableAnimations: disableAnimations),
        child: child!,
      ),
      home: Scaffold(
        body: ValueListenableBuilder<String>(
          valueListenable: selected,
          builder: (context, selectedKey, _) => ExploreSourcePager(
            sources: [
              for (final key in order)
                ExploreSourceTabData(sourceKey: key, label: key.toUpperCase()),
            ],
            selectedKey: selectedKey,
            // 宿主必须**采纳**这次选择（生产里就是页面 `setState` 改 `_sourceKey`）：
            // 只记录不采纳，分页器就永远不会走"外部选择回投影"的那条路，
            // "采纳后不得重建 controller / 不得再跳页"这条关键不变量也就测不到。
            onSelected: (key) {
              onSelected?.call(key);
              if (selected.value != key) selected.value = key;
            },
            onNeighborVisible: onNeighborVisible,
            itemBuilder: (_, key) => tickingKeys.contains(key)
                ? _TickingProbe(key: ValueKey('page-$key'))
                : _Probe(key: ValueKey('page-$key'), label: key),
          ),
        ),
      ),
    );
  }
}

void main() {
  setUp(_Probe.reset);

  PageView pageView(WidgetTester tester) =>
      tester.widget<PageView>(find.byType(PageView));

  /// 分页器内部那把 `PageView` 的 controller —— 拖动"跟手"与否只看它。
  PageController pageController(WidgetTester tester) =>
      pageView(tester).controller!;

  TabController tabController(WidgetTester tester) =>
      tester.widget<TabBar>(find.byType(TabBar)).controller!;

  /// 当前选中页签的文案：证明"选中的确实是那个源"，而不只是下标数字对。
  String selectedTabLabel(WidgetTester tester) {
    final bar = tester.widget<TabBar>(find.byType(TabBar));
    return (bar.tabs[tabController(tester).index] as Tab).text!;
  }

  Future<void> pumpHost(
    WidgetTester tester, {
    List<String> order = const ['a', 'b', 'c'],
    String selected = 'a',
    ValueNotifier<String>? notifier,
    ValueChanged<String>? onSelected,
    ValueChanged<String>? onNeighborVisible,
    bool disableAnimations = false,
    Set<String> tickingKeys = const <String>{},
    Size size = const Size(800, 600),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final selection = notifier ?? ValueNotifier<String>(selected);
    if (notifier == null) addTearDown(selection.dispose);
    await tester.pumpWidget(_Host(
      order: order,
      selected: selection,
      onSelected: onSelected ?? (_) {},
      onNeighborVisible: onNeighborVisible,
      disableAnimations: disableAnimations,
      tickingKeys: tickingKeys,
    ));
    if (tickingKeys.isEmpty) {
      await tester.pumpAndSettle();
    } else {
      // 探针的 ticker 永远在调度帧，`pumpAndSettle` 会一路空转到超时报错。
      // 这里只需要"首帧 + 一次布局"落地，用固定帧数代替。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  testWidgets('单源：一个页签、内容可渲染，点它不产生选择回调', (tester) async {
    final selections = <String>[];
    await pumpHost(tester,
        order: const ['a'], selected: 'a', onSelected: selections.add);

    expect(find.byType(Tab), findsOneWidget);
    expect(find.text('a 行 0'), findsOneWidget);
    await tester.tap(find.widgetWithText(Tab, 'A'));
    await tester.pumpAndSettle();
    expect(selections, isEmpty, reason: '点已选中的源是 no-op');
    expect(tester.takeException(), isNull);
  });

  testWidgets('点页签：选择回调恰好一次，内容跟到目标页', (tester) async {
    final selections = <String>[];
    await pumpHost(tester, onSelected: selections.add);
    final before = tabController(tester);

    await tester.tap(find.widgetWithText(Tab, 'B'));
    await tester.pumpAndSettle();

    expect(selections, ['b']);
    expect(tabController(tester).index, 1);
    expect(pageController(tester).page, 1.0);
    expect(find.text('b 行 0'), findsOneWidget);
    // 页面采纳这次选择后（`selectedKey` 变成 b）不得把 controller 再换一遍：
    // 那会让内容 PageView 再跳一次页，动画半路被掐断。
    expect(identical(tabController(tester), before), isTrue,
        reason: '选择被采纳后下标已对齐，不得重建 controller');
    expect(tester.takeException(), isNull);
  });

  testWidgets('外部改选择（不经手势）：换 controller 把内容带到目标页，且不回调', (tester) async {
    final selection = ValueNotifier<String>('a');
    addTearDown(selection.dispose);
    final selections = <String>[];
    await pumpHost(tester, notifier: selection, onSelected: selections.add);
    final before = tabController(tester);

    // 模拟页面侧的兜底重选（例如原选中源被停用后落到别的源）：只改权威值，
    // 不经过任何页签/手势。分页器必须自己把下标与内容投影过去。
    selection.value = 'c';
    await tester.pumpAndSettle();

    expect(tabController(tester).index, 2);
    expect(pageController(tester).page, 2.0, reason: '内容必须跟着权威选择走');
    expect(find.text('c 行 0'), findsOneWidget);
    expect(selectedTabLabel(tester), 'C');
    expect(identical(tabController(tester), before), isFalse);
    expect(before.animation, isNull, reason: '旧 controller 必须被释放');
    expect(selections, isEmpty, reason: '外部改选择不得反向再回调一次');
    expect(tester.takeException(), isNull);
  });

  testWidgets('横滑跟手：拖动中内容与指示器一起位移、且不改写选择；过半松手才落页', (tester) async {
    final selections = <String>[];
    await pumpHost(tester, onSelected: selections.add);
    final controller = pageController(tester);
    expect(controller.page, 0.0);

    final gesture =
        await tester.startGesture(tester.getCenter(find.byType(PageView)));
    await gesture.moveBy(const Offset(-40, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(-200, 0));
    await tester.pump();

    final dragging = controller.page!;
    expect(dragging, greaterThan(0.05), reason: '内容必须真的跟手指走（不是松手后才换页）');
    expect(dragging, lessThan(0.95), reason: '还没到一半，此时不该已经换页');
    expect(tabController(tester).offset, greaterThan(0.05),
        reason: '顶部指示器必须同步位移（同一份动画值）');
    expect(tabController(tester).index, 0, reason: '拖动过程中选择不得被改写');
    expect(selections, isEmpty, reason: '拖动中不得回调选择');
    // 邻页此时已经滑进视口，内容必须已经在（否则用户看到一整页空白）。
    expect(find.text('b 行 0'), findsOneWidget);

    await gesture.moveBy(const Offset(-300, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(selections, ['b'], reason: '松手过半只回调一次');
    expect(pageController(tester).page, 1.0);
    expect(tabController(tester).index, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('拖动取消：未过半松手回弹，零选择回调', (tester) async {
    final selections = <String>[];
    await pumpHost(tester, onSelected: selections.add);
    final controller = pageController(tester);

    final gesture =
        await tester.startGesture(tester.getCenter(find.byType(PageView)));
    await gesture.moveBy(const Offset(-40, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(-160, 0));
    await tester.pump();
    expect(controller.page, greaterThan(0.0));

    await gesture.up();
    await tester.pumpAndSettle();

    expect(selections, isEmpty, reason: '取消拖动不得留下选择');
    expect(controller.page, 0.0, reason: '必须回弹到原来的页');
    expect(tabController(tester).index, 0);
    expect(find.text('a 行 0'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已访页回切：State 不重建、滚动位置保留、不重新初始化', (tester) async {
    await pumpHost(tester);
    expect(_Probe.inits['a'], 1);
    expect(_Probe.inits['b'], isNull, reason: '未访问的源不得被构建（惰性）');

    // 把 A 滚下去一段，回切后这段位置必须还在。
    await tester.drag(find.text('a 行 0'), const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.text('a 行 0'), findsNothing);

    await tester.tap(find.widgetWithText(Tab, 'B'));
    await tester.pumpAndSettle();
    expect(_Probe.inits['b'], 1);

    await tester.tap(find.widgetWithText(Tab, 'A'));
    await tester.pumpAndSettle();

    expect(_Probe.inits['a'], 1, reason: '回切不得重新 init（保活）');
    expect(_Probe.disposes['a'], isNull, reason: '滑走不得销毁已访页');
    expect(find.text('a 行 0'), findsNothing, reason: '滚动位置必须原样保留');
    expect(find.text('a 行 20'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('过渡期邻页可见但未选中：不吃命中、不进语义；落页后才放开', (tester) async {
    final selections = <String>[];
    await pumpHost(tester, onSelected: selections.add);
    final semantics = tester.ensureSemantics();

    // 按**槽位 key**（= `sourceKey`）钻进每个来源页自己的四道闸。
    // 一律 `skipOffstage: false`：滑走的页已进 keep-alive bucket，默认搜索会跳过它，
    // 而"它有没有闭闸"正是要断言的。
    Finder gate<T extends Widget>(String key) => find
        .descendant(
          of: find.byKey(ValueKey<String>(key), skipOffstage: false),
          matching: find.byType(T, skipOffstage: false),
          skipOffstage: false,
        )
        .first;
    bool ignoring(String key) =>
        tester.widget<IgnorePointer>(gate<IgnorePointer>(key)).ignoring;
    bool excluding(String key) =>
        tester.widget<ExcludeSemantics>(gate<ExcludeSemantics>(key)).excluding;

    final gesture =
        await tester.startGesture(tester.getCenter(find.byType(PageView)));
    await gesture.moveBy(const Offset(-40, 0));
    await tester.pump();
    // 累计必须**真的过半页**：视口宽 800，`PageScrollPhysics` 要过半才翻页，
    // 否则松手后 ballistic 会弹回第 0 页、`selections` 恒为空 —— 那是夹具没拖够，
    // 不是选择提交坏了。-40 + -500 = 540px ≈ 0.675 页，稳定越过分页阈值。
    await gesture.moveBy(const Offset(-500, 0));
    await tester.pump();

    // 邻页确实已经可见（内容在树上、且落在视口内）。
    final neighbor = find.text('b 行 0');
    expect(neighbor, findsOneWidget);
    expect(tester.getTopLeft(neighbor).dx, greaterThan(0),
        reason: '邻页应已滑进视口右侧');
    expect(ignoring('a'), isFalse, reason: '当前页必须可点');
    expect(excluding('a'), isFalse, reason: '当前页必须可读');
    expect(ignoring('b'), isTrue, reason: '还没被选中的邻页不得吃掉点击');
    expect(excluding('b'), isTrue, reason: '还没被选中的邻页不得进入语义树');
    expect(find.bySemanticsLabel('b 行 0'), findsNothing,
        reason: '过渡期邻页还不是选择，不得进入读屏顺序');
    expect(selections, isEmpty);

    await gesture.up();
    await tester.pumpAndSettle();
    // 落页之后它就是"选择"了：闸门必须放开，否则内容永远点不动。
    expect(selections, ['b']);
    expect(ignoring('b'), isFalse, reason: '选中后必须可点');
    expect(excluding('b'), isFalse, reason: '选中后必须可读');
    expect(ignoring('a'), isTrue, reason: '滑走的页必须闭闸');
    expect(excluding('a'), isTrue, reason: '滑走的页必须退出语义树');
    semantics.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('隐藏源不吃 tick：滑走的内容页不得继续驱动动画帧', (tester) async {
    await pumpHost(tester, tickingKeys: const {'a'});
    // 先确认探针真的在动（否则后面的"不动"毫无意义）。
    await tester.pump(const Duration(milliseconds: 16));
    expect(tester.binding.transientCallbackCount, greaterThan(0));

    await tester.tap(find.widgetWithText(Tab, 'B'));
    // 页签切换的 300ms 过渡 + 水波纹淡出都要跑完，否则"没有 tick"会被
    // 残留的动画帧冒充成功。800ms 足够把两者都耗干。
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(tester.binding.transientCallbackCount, 0,
        reason: '隐藏源必须停止 tick（否则后台白烧帧）');
    expect(find.text('ticking'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('非相邻跳转过渡：真实可见的两页在 tick，被换位的隐藏页不 tick', (tester) async {
    // 三页都放会动的探针：A/C 是"真正可见的两页"，B 用来验证"物理槽位被换到
    // 视口外后必须停 tick"。这正是按下标判可见时会错的那一格。
    // `disableAnimations: false` 是**前提**而不是巧合：本用例要证明的就是真实
    // 300ms 过渡期间的 tick 归属，系统若把动画时长压到 0，就连过渡中段都不存在了。
    await pumpHost(tester,
        tickingKeys: const {'a', 'b', 'c'}, disableAnimations: false);

    // 探针的 ticker 永远在调度帧，`pumpAndSettle` 会一直空转到超时；
    // 这里用定量推进（800ms 足够跑完 300ms 过渡与页签水波纹的余波）。
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    _TickingProbeState probeOf(String key) => tester.state<_TickingProbeState>(
        find.byKey(ValueKey('page-$key'), skipOffstage: false));

    // "在动"一律用**真实回调增量**证明，不看任何属性。
    // `pump` 一次 16ms（约一帧），计数涨/不涨就是"有没有出帧"的直接证据。
    Future<void> expectTicking(String key, {required bool expected}) async {
      final before = probeOf(key).ticks;
      await tester.pump(const Duration(milliseconds: 16));
      final grew = probeOf(key).ticks > before;
      expect(grew, expected,
          reason: expected ? '$key 必须每帧出帧' : '$key 必须停止出帧（否则后台白烧帧）');
    }

    // 先确认当前可见的 A 真的在动，否则后面的判断没有意义。
    // 此刻 B 还没被访问过，`PageView` 的 cacheExtent 为 0，它连 element 都不存在。
    await expectTicking('a', expected: true);
    expect(
        find.byKey(const ValueKey('page-b'), skipOffstage: false), findsNothing,
        reason: '未访问的中间页不得被预先建出来');

    // 让 B 也成为"已访问的隐藏页"，再回到 A：这样 B 有活跃 State、
    // 却不在视口里，正是按下标判可见时会被误判成"可见"的那一页。
    await tester.tap(find.widgetWithText(Tab, 'B'));
    await settle();
    expect(pageController(tester).page, 1.0);
    await tester.tap(find.widgetWithText(Tab, 'A'));
    await settle();
    expect(pageController(tester).page, 0.0);
    await expectTicking('b', expected: false);

    // 点 C：非相邻跳转。与 SDK 同一手法，A 被物理搬到 C 旁边再动画过去。
    await tester.tap(find.widgetWithText(Tab, 'C'));
    await tester.pump();

    // **必须抓到真实的过渡中段**，不能用"动画跑完后"的状态冒充：位移动画起步前
    // `page` 仍停在邻位，所以要一帧帧推进直到它真的落在两个槽位之间。
    // 取 (1.1, 1.7) 这段安全带：离两端都留够余量，后面再推进几毫秒也不会落页。
    double? midPage;
    for (var i = 0; i < 60 && midPage == null; i++) {
      await tester.pump(const Duration(milliseconds: 5));
      final page = pageController(tester).page;
      if (page != null && page > 1.1 && page < 1.7) midPage = page;
    }
    expect(midPage, isNotNull, reason: '必须观察到真实的过渡中段（page 在 1.1..1.7）');
    final pageMid = midPage!;

    // 可见页由真实视口位置决定：`page` 落在哪两格之间，就是哪两页在屏幕上。
    // 这里刻意复用生产判据（`|page - slot| < 1`）来取槽位，避免测试自己另立一套。
    // `PageView` 不暴露 `children`，但它的 delegate 就是 `SliverChildListDelegate`，
    // 那份列表才是此刻真正的物理顺序。
    final slots =
        (pageView(tester).childrenDelegate as SliverChildListDelegate).children;
    final visibleSlots = <int>{
      for (var slot = 0; slot < slots.length; slot++)
        if ((pageMid - slot).abs() < 1) slot,
    };
    // 物理槽位 → 页身份：面板的 key 就是槽位的 key（等于 `sourceKey`）。
    String keyAt(int slot) =>
        ((slots[slot] as Semantics).child!.key! as ValueKey<String>).value;

    expect({for (final slot in visibleSlots) keyAt(slot)}, {'a', 'c'},
        reason: '过渡期屏幕上就是 A 与 C 两页（A 已被搬到 C 前一位）');

    // 核心：屏幕上那两页必须都在出帧；被换到视口外的 B 必须停。
    // 三页共用**同一次** 16ms 推进（约一帧），避免逐页各推一次把过渡推完，
    // 让"过渡期还在动"变成"落页后还在动"，从而失去"过渡期"的含义。
    final ticksMid = {
      for (final k in ['a', 'b', 'c']) k: probeOf(k).ticks
    };
    await tester.pump(const Duration(milliseconds: 16));
    expect(probeOf('a').ticks, greaterThan(ticksMid['a']!),
        reason: 'A 还占着半屏，tick 不能被停（停了就是"转圈卡住"）');
    expect(probeOf('c').ticks, greaterThan(ticksMid['c']!),
        reason: 'C 正在滑入，必须 tick');
    expect(probeOf('b').ticks, ticksMid['b'],
        reason: 'B 已被换到视口外，即使它的来源下标还在中间也不得 tick');

    // 过渡结束：只剩 C 在动。
    await settle();
    expect(pageController(tester).page, 2.0);
    await expectTicking('c', expected: true);
    await expectTicking('a', expected: false);
    await expectTicking('b', expected: false);
    expect(tester.takeException(), isNull);
  });

  testWidgets('顺序变化：换掉 controller 并释放旧的，内容按新顺序、不串台', (tester) async {
    final selection = ValueNotifier<String>('b');
    addTearDown(selection.dispose);
    await pumpHost(tester, notifier: selection);
    await tester.tap(find.widgetWithText(Tab, 'A'));
    await tester.pumpAndSettle();
    final aState = tester.state(find.byKey(const ValueKey('page-a')));
    await tester.tap(find.widgetWithText(Tab, 'B'));
    await tester.pumpAndSettle();
    final bState = tester.state(find.byKey(const ValueKey('page-b')));
    final bScroll = tester.widget<ListView>(find.byType(ListView)).controller!;
    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tester.pumpAndSettle();
    final offset = bScroll.offset;
    expect(offset, greaterThan(100));
    final before = tabController(tester);
    expect(before.index, 1);

    // 换顺序（同一个选中源）：b 从下标 1 挪到下标 2。
    await tester.pumpWidget(_Host(
      order: const ['c', 'a', 'b'],
      selected: selection,
      onSelected: (value) => selection.value = value,
    ));
    await tester.pumpAndSettle();

    final after = tabController(tester);
    expect(identical(after, before), isFalse, reason: '顺序变了必须换 controller');
    expect(after.length, 3);
    expect(after.index, 2, reason: '下标必须重新按新顺序投影到选中源');
    expect(pageController(tester).page, 2.0);
    expect(tester.state(find.byKey(const ValueKey('page-b'))), same(bState));
    expect(
        tester.state(find.byKey(const ValueKey('page-a'), skipOffstage: false)),
        same(aState));
    expect(bScroll.offset, closeTo(offset, 1e-6));
    expect(_Probe.inits['a'], 1);
    expect(_Probe.inits['b'], 1);
    expect(_Probe.disposes['a'], isNull);
    expect(_Probe.disposes['b'], isNull);
    expect(selectedTabLabel(tester), 'B', reason: '内容必须跟着选中源走');
    expect(tester.takeException(), isNull);
  });

  testWidgets('非相邻页签点击只过渡旧页与目标页，不初始化中间来源', (tester) async {
    await pumpHost(tester);
    final aState = tester.state(find.byKey(const ValueKey('page-a')));
    await tester.tap(find.widgetWithText(Tab, 'C'));
    await tester.pumpAndSettle();
    expect(selectedTabLabel(tester), 'C');
    expect(pageController(tester).page, 2);
    expect(_Probe.inits['a'], 1);
    expect(_Probe.inits['b'], isNull);
    expect(_Probe.inits['c'], 1);
    expect(
        tester.state(find.byKey(const ValueKey('page-a'), skipOffstage: false)),
        same(aState));
    expect(_Probe.disposes['a'], isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('系统关闭动画时点页签直接到位，不做横移动画', (tester) async {
    final selections = <String>[];
    await pumpHost(tester, onSelected: selections.add, disableAnimations: true);

    await tester.tap(find.widgetWithText(Tab, 'C'));
    await tester.pump();
    await tester.pump();

    expect(selections, ['c']);
    expect(pageController(tester).page, 2.0, reason: '无动画时应直接跳到目标页');
    expect(tester.takeException(), isNull);
  });
}
