/// 库视图「档位」选择器的**真实渲染契约**（36 号）。
///
/// ## 为什么要有这个文件
///
/// 用户要求「所有页的这个三档切换都改成和刚刚图集页的那个样式一样」，
/// 于是 4 个页面（已下载 / 图片收藏 / 图库 / 回收站）改用同一个
/// `components/library_view_selector.dart`。样式数值本身只是观感，但下面几条是
/// **行为契约**，改坏了用户会立刻看出来：
///
/// 1. 面板里**列出全部档位**（包括当前不可选的那些）—— 36 号真机反馈的原始症状
///    就是"档位不见了"，所以"禁用但仍在列表里"必须钉住；
/// 2. 禁用项**点不动**且写明原因，而不是静默无反应；
/// 3. 选中项有对勾，用户要能看出自己停在哪一档；
/// 4. `LibraryViewSelectorAction` 在**只有一项时也照常显示** —— 一旦改成
///    "没得选就隐藏"，用户又会看到按钮消失。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/library_view_selector.dart';

enum _Tier { local, aggregate, remote }

List<LibraryViewSelectorEntry<_Tier>> _entries({
  bool remoteEnabled = true,
}) =>
    <LibraryViewSelectorEntry<_Tier>>[
      const LibraryViewSelectorEntry<_Tier>(
        value: _Tier.local,
        label: '本地图集',
        icon: Icons.folder_outlined,
      ),
      LibraryViewSelectorEntry<_Tier>(
        value: _Tier.aggregate,
        label: '聚合',
        icon: Icons.layers_outlined,
        enabled: remoteEnabled,
        disabledReason: '远程服务不可用',
      ),
      LibraryViewSelectorEntry<_Tier>(
        value: _Tier.remote,
        label: '远程 · 图集',
        icon: Icons.cloud_outlined,
        enabled: remoteEnabled,
        disabledReason: '远程服务不可用',
      ),
    ];

void main() {
  /// 只为了拿一个真实 `BuildContext` 的主机：宽度测量需要 `MediaQuery`
  /// （字号设置）与 `Directionality`，直接用 `tester.element` 拿不到干净的默认值。
  Widget contextHost(
    void Function(BuildContext) onContext, {
    double textScale = 1,
  }) {
    return MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home: Builder(
        builder: (context) {
          onContext(context);
          return const SizedBox.expand();
        },
      ),
    );
  }

  Widget anchoredHost({
    required GlobalKey buttonKey,
    required double top,
    required List<_Tier?> picked,
    double textScale = 1,
    double panelWidth = libraryViewSelectorPanelMaxWidth,
  }) {
    return MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => Stack(
            children: [
              Positioned(
                top: top,
                right: 12,
                width: 56,
                height: 82,
                child: TextButton(
                  key: buttonKey,
                  onPressed: () async {
                    picked.add(await showLibraryViewSelector<_Tier>(
                      context: context,
                      anchorContext: buttonKey.currentContext,
                      title: '收藏 · 档位',
                      entries: _entries(),
                      selected: _Tier.local,
                      panelWidth: panelWidth,
                    ));
                  },
                  child: const Text('open'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  group('抽屉工具栏的实际按钮锚点', () {
    for (final top in <double>[160, 420]) {
      testWidgets('按钮在 $top 时菜单紧贴按钮下方并可选档', (tester) async {
        tester.view.physicalSize = const Size(393, 850);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final buttonKey = GlobalKey();
        final picked = <_Tier?>[];
        await tester.pumpWidget(
          anchoredHost(buttonKey: buttonKey, top: top, picked: picked),
        );
        final button = tester.getRect(find.byKey(buttonKey));
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        final popup = tester.getRect(find.byType(PopupMenuItem<_Tier>));
        expect(popup.top, closeTo(button.bottom + 4, 1));
        expect(popup.right, closeTo(button.right, 1));
        await tester.tap(find.text('远程 · 图集'));
        await tester.pumpAndSettle();
        expect(picked, [_Tier.remote]);
        expect(find.text('收藏 · 档位'), findsNothing);
        expect(find.text('open'), findsOneWidget);
      });
    }

    testWidgets('窄屏大字按钮靠下时菜单保持在安全区且返回只关闭菜单', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 30);
      addTearDown(tester.view.reset);
      final picked = <_Tier?>[];
      await tester.pumpWidget(anchoredHost(
        buttonKey: GlobalKey(),
        top: 520,
        picked: picked,
        textScale: 1.8,
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final popup = tester.getRect(find.byType(PopupMenuItem<_Tier>));
      expect(popup.left, greaterThanOrEqualTo(8));
      expect(popup.right, lessThanOrEqualTo(312));
      expect(popup.top, greaterThanOrEqualTo(32));
      expect(popup.bottom, lessThanOrEqualTo(602));
      expect(tester.takeException(), isNull);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(picked, [null]);
      expect(find.text('收藏 · 档位'), findsNothing);
      expect(find.text('open'), findsOneWidget);
    });
  });

  /// 直接走 [showLibraryViewSelector] 的宿主；返回值写进 [picked]。
  Widget panelHost({
    required List<_Tier?> picked,
    bool remoteEnabled = true,
    _Tier selected = _Tier.local,
    double panelWidth = libraryViewSelectorPanelMaxWidth,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                picked.add(
                  await showLibraryViewSelector<_Tier>(
                    context: context,
                    title: '测试 · 档位',
                    entries: _entries(remoteEnabled: remoteEnabled),
                    selected: selected,
                    panelWidth: panelWidth,
                  ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
  }

  group('面板：列出全部档位', () {
    testWidgets('标题 + 三项 + 图标块都在场', (tester) async {
      await tester.pumpWidget(panelHost(picked: <_Tier?>[]));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('测试 · 档位'), findsOneWidget);
      for (final label in <String>['本地图集', '聚合', '远程 · 图集']) {
        expect(find.text(label), findsOneWidget, reason: '$label 应列出');
      }
      // 图标块（每项一个）。
      expect(find.byIcon(Icons.folder_outlined), findsOneWidget);
      expect(find.byIcon(Icons.layers_outlined), findsOneWidget);
      expect(find.byIcon(Icons.cloud_outlined), findsOneWidget);
    });

    testWidgets('选中项打勾，且只有一个对勾', (tester) async {
      await tester
          .pumpWidget(panelHost(picked: <_Tier?>[], selected: _Tier.remote));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    });

    testWidgets('点某一项 → 面板关闭并回传该值', (tester) async {
      final picked = <_Tier?>[];
      await tester.pumpWidget(panelHost(picked: picked));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('聚合'));
      await tester.pumpAndSettle();

      expect(picked.single, _Tier.aggregate);
      expect(find.text('测试 · 档位'), findsNothing, reason: '选完应关闭面板');
    });

    testWidgets('点面板外部（barrier）取消 → 回传 null', (tester) async {
      final picked = <_Tier?>[];
      await tester.pumpWidget(panelHost(picked: picked));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tapAt(const Offset(20, 300));
      await tester.pumpAndSettle();

      expect(picked.single, isNull);
      expect(find.text('测试 · 档位'), findsNothing);
    });
  });

  group('禁用项：仍在列表里，但点不动', () {
    testWidgets('远程不可用 → 两项仍在场，并各写明一次原因', (tester) async {
      // **这是 33 号与 36 号最关键的行为差异**：33 号在远程不可用时把档位
      // 整块隐藏，用户因此以为功能被删了。
      await tester.pumpWidget(
        panelHost(picked: <_Tier?>[], remoteEnabled: false),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('聚合'), findsOneWidget);
      expect(find.text('远程 · 图集'), findsOneWidget);
      expect(find.text('远程服务不可用'), findsNWidgets(2));
    });

    testWidgets('点禁用项不动：既不关面板，也不回传值', (tester) async {
      final picked = <_Tier?>[];
      await tester.pumpWidget(
        panelHost(picked: picked, remoteEnabled: false),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('聚合'));
      await tester.pumpAndSettle();

      expect(find.text('测试 · 档位'), findsOneWidget, reason: '禁用项不该关闭面板');
      expect(picked, isEmpty, reason: '禁用项不该回传任何值');
    });

    testWidgets('可用的那一项照常能选（不能用"整块禁用"图省事）', (tester) async {
      final picked = <_Tier?>[];
      await tester.pumpWidget(
        panelHost(picked: picked, remoteEnabled: false),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // 本地档已经选中，改选……只有本地可用，因此这里验证它**点得动**
      // （点已选中项同样会关闭面板并回传该值，属于正常语义）。
      await tester.tap(find.text('本地图集'));
      await tester.pumpAndSettle();

      expect(picked.single, _Tier.local);
    });

    testWidgets('启用的项不显示禁用原因（文案不能常驻）', (tester) async {
      await tester.pumpWidget(panelHost(picked: <_Tier?>[]));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('远程服务不可用'), findsNothing);
    });
  });

  group('工具栏按钮 LibraryViewSelectorAction', () {
    Widget actionHost({
      required List<_Tier> picked,
      bool remoteEnabled = true,
      _Tier selected = _Tier.local,
      int entryCount = 3,
    }) {
      return MaterialApp(
        home: Scaffold(
          appBar: AppBar(
            actions: <Widget>[
              LibraryViewSelectorAction<_Tier>(
                title: '已下载 · 档位',
                entries: _entries(remoteEnabled: remoteEnabled)
                    .take(entryCount)
                    .toList(),
                selected: selected,
                onSelected: picked.add,
              ),
            ],
          ),
        ),
      );
    }

    testWidgets('图标 = 当前档，tooltip = 标题', (tester) async {
      await tester.pumpWidget(
        actionHost(picked: <_Tier>[], selected: _Tier.remote),
      );
      expect(find.byIcon(Icons.cloud_outlined), findsOneWidget);
      expect(find.byTooltip('已下载 · 档位'), findsOneWidget);
    });

    testWidgets('点击 → 打开面板；选中另一档 → 回调收到它', (tester) async {
      final picked = <_Tier>[];
      await tester.pumpWidget(actionHost(picked: picked));
      await tester.tap(find.byTooltip('已下载 · 档位'));
      await tester.pumpAndSettle();
      // 面板标题就是按钮传进来的那个（`find.byTooltip` 找的是 Tooltip 的
      // message，不是 Text，所以这里的 findsOneWidget 只会命中面板标题）。
      expect(find.text('已下载 · 档位'), findsOneWidget);

      await tester.tap(find.text('聚合'));
      await tester.pumpAndSettle();
      expect(picked.single, _Tier.aggregate);
    });

    testWidgets('选中当前档 → 不触发回调（避免白跑一次重载）', (tester) async {
      final picked = <_Tier>[];
      await tester.pumpWidget(actionHost(picked: picked));
      await tester.tap(find.byTooltip('已下载 · 档位'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('本地图集'));
      await tester.pumpAndSettle();

      expect(picked, isEmpty);
    });

    testWidgets('**只有一项时按钮仍在**（不能因为"没得选"就消失）', (tester) async {
      // 远程不可用 + 只有一个可选档位时，按钮一旦消失，用户就会以为档位功能
      // 被删了 —— 这正是 36 号第一轮真机反馈的原始症状。
      await tester.pumpWidget(
        actionHost(picked: <_Tier>[], entryCount: 1),
      );
      expect(find.byTooltip('已下载 · 档位'), findsOneWidget);
    });

    testWidgets('完全没有档位时才让位（entries 为空 → 不挂按钮）', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              actions: <Widget>[
                LibraryViewSelectorAction<_Tier>(
                  title: '已下载 · 档位',
                  entries: const <LibraryViewSelectorEntry<_Tier>>[],
                  selected: _Tier.local,
                  onSelected: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      expect(find.byTooltip('已下载 · 档位'), findsNothing);
      expect(find.byType(IconButton), findsNothing);
    });
  });

  /// 工具栏按钮的锚点定位契约。
  ///
  /// 2026-11-30 真机反馈：所有档位面板（回收站两处、下载页、图片收藏、本地收藏
  /// 共 5 个调用点）都固定贴**屏幕右上角**、与触发按钮错位。它们用的是同一个
  /// [LibraryViewSelectorAction]，所以定位修复也只需这一处生效——这里钉住它。
  ///
  /// 期望值刻意用**与锚点无关的布局事实**算，避免"按钮矩形和面板位置都来自同一个
  /// `RenderBox`"这种自证：
  /// - 水平：AppBar 的 trailing 右对齐，动作后再跟一个固定宽 100 的占位
  ///   → 按钮右边缘 = 屏宽 − 100；旧行为（固定 `Alignment.topRight` + right
  ///   inset 12）会是屏宽 − 12，差 88dp，肉眼就是"面板跑到右上角"；
  /// - 垂直：工具栏 56dp、按钮 48dp 上下各留 4 → 面板顶边 = 按钮底边 + 4
  ///   = AppBar 底边。
  group('工具栏按钮 LibraryViewSelectorAction：面板贴按钮', () {
    Widget anchoredActionHost({
      required List<_Tier> picked,
      double trailingWidth = 100,
      double panelWidth = libraryViewSelectorPanelMaxWidth,
    }) {
      return MaterialApp(
        home: Scaffold(
          appBar: AppBar(
            actions: <Widget>[
              LibraryViewSelectorAction<_Tier>(
                title: '已下载 · 档位',
                entries: _entries(),
                selected: _Tier.local,
                onSelected: picked.add,
                panelWidth: panelWidth,
              ),
              SizedBox(width: trailingWidth),
            ],
          ),
        ),
      );
    }

    testWidgets('面板顶边贴按钮底边 +4、右边缘对齐按钮右边缘（不贴屏幕右边）',
        (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(anchoredActionHost(picked: <_Tier>[]));
      final appBar = tester.getRect(find.byType(AppBar));
      final button = tester.getRect(
        find.widgetWithIcon(IconButton, Icons.folder_outlined),
      );

      await tester.tap(find.byTooltip('已下载 · 档位'));
      await tester.pumpAndSettle();

      final panel = tester.getRect(find.byType(PopupMenuItem<_Tier>));
      expect(
        panel.top,
        closeTo(button.bottom + libraryViewSelectorPanelAnchorGap, 1),
        reason: '面板顶边必须贴按钮底边 + 公共间距，不能固定在屏顶',
      );
      expect(panel.top, closeTo(appBar.bottom, 1),
          reason: '工具栏 56、按钮 48 上下各留 4：按钮底边 + 4 正好是 AppBar 底边');
      expect(panel.right, closeTo(412 - 100, 1),
          reason: '右边缘必须对齐按钮右边缘（屏宽 − trailing 100），不是屏幕右边');
      expect(panel.right, closeTo(button.right, 1));
      expect(panel.right, lessThan(412 - 40),
          reason: '面板不得固定贴屏幕右侧（真机反馈的错位症状）');
      expect(find.byType(Dialog), findsNothing,
          reason: '有按钮锚点时不得再走固定右上角的 Dialog 路径');
      expect(tester.takeException(), isNull);
    });

    testWidgets('按钮紧贴屏幕右边缘时面板仍夹在安全区内', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              actions: <Widget>[
                LibraryViewSelectorAction<_Tier>(
                  title: '已下载 · 档位',
                  entries: _entries(),
                  selected: _Tier.local,
                  onSelected: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('已下载 · 档位'));
      await tester.pumpAndSettle();

      final panel = tester.getRect(find.byType(PopupMenuItem<_Tier>));
      // 唯一 action 紧贴屏幕右缘：`showMenu` 把面板右边缘夹到「屏宽 − 8」的安全
      // 边距，既不会越界，也不会把 left/right 算成负数。
      expect(panel.right, lessThanOrEqualTo(320 - 8 + 0.01));
      expect(panel.left, greaterThanOrEqualTo(8 - 0.01));
      expect(tester.takeException(), isNull);
    });
  });

  /// 命令菜单（收藏页「更多操作」改用的公共 API）。
  ///
  /// 与档位面板走**同一条**锚点/外壳/行渲染路径，区别只是没有「当前选中档」：
  /// 所有行都按未选中渲染（无铺底、无勾），点可用行 `pop` 回传该命令。
  group('命令菜单 showLibraryCommandMenu：同样贴按钮、无选中态', () {
    Widget commandHost({
      required List<_Tier?> picked,
      bool remoteEnabled = true,
      double trailingWidth = 60,
    }) {
      return MaterialApp(
        home: Scaffold(
          appBar: AppBar(
            actions: <Widget>[
              // 与 `LibraryViewSelectorAction` 同一种取锚点方式：Builder 的
              // context 是按钮自己的子树，`findRenderObject()` 落到按钮渲染盒。
              Builder(
                builder: (buttonContext) => IconButton(
                  tooltip: '更多操作',
                  icon: const Icon(Icons.more_horiz),
                  onPressed: () async {
                    picked.add(
                      await showLibraryCommandMenu<_Tier>(
                        context: buttonContext,
                        anchorContext: buttonContext,
                        title: '更多操作',
                        entries: _entries(remoteEnabled: remoteEnabled),
                      ),
                    );
                  },
                ),
              ),
              SizedBox(width: trailingWidth),
            ],
          ),
        ),
      );
    }

    testWidgets('面板贴按钮下方/右边缘，且没有选中铺底与勾', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(commandHost(picked: <_Tier?>[]));
      final appBar = tester.getRect(find.byType(AppBar));
      final button = tester.getRect(
        find.widgetWithIcon(IconButton, Icons.more_horiz),
      );

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();

      final panel = tester.getRect(find.byType(PopupMenuItem<_Tier>));
      expect(panel.top,
          closeTo(button.bottom + libraryViewSelectorPanelAnchorGap, 1));
      expect(panel.top, closeTo(appBar.bottom, 1));
      expect(panel.right, closeTo(button.right, 1));
      expect(panel.right, closeTo(412 - 60, 1),
          reason: '右边缘对齐按钮右边缘（命令菜单也不能固定贴屏幕右边）');
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('更多操作'), findsOneWidget, reason: '面板标题行应在场');
      // 命令菜单没有「当前选中项」：无对勾、每行都按未选中渲染。
      expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
      expect(
        tester
            .widgetList<LibraryViewSelectorTile<Object?>>(
              find.byWidgetPredicate(
                (widget) => widget is LibraryViewSelectorTile<Object?>,
              ),
            )
            .every((tile) => !tile.selected),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('点可用行回传该命令；点禁用行不回传也不关面板', (tester) async {
      final picked = <_Tier?>[];
      await tester.pumpWidget(commandHost(
        picked: picked,
        remoteEnabled: false,
      ));
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();

      // 禁用的两档（聚合 / 远程）点了既不回传、也不关闭面板。
      await tester.tap(find.text('聚合'));
      await tester.pumpAndSettle();
      expect(picked, isEmpty, reason: '禁用行不得回传命令');
      expect(find.text('更多操作'), findsOneWidget, reason: '禁用行不得关闭面板');

      // 可用的那一项点一下就回传该命令并关闭面板。
      await tester.tap(find.text('本地图集'));
      await tester.pumpAndSettle();
      expect(picked, <_Tier?>[_Tier.local]);
      expect(find.text('更多操作'), findsNothing);
    });

    testWidgets('点面板外取消 → 回传 null 并关闭', (tester) async {
      final picked = <_Tier?>[];
      await tester.pumpWidget(commandHost(picked: picked));
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();

      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();

      expect(picked, <_Tier?>[null]);
      expect(find.text('更多操作'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  /// 面板宽度可收窄（收藏页只有「本地 / 远程」两项，280 会留下近一半空白）。
  ///
  /// 这里守的是**两条路径都要真的变窄**：
  /// 1. 有锚点时面板走 `showMenu`（收藏页就是这个路径）：宽度由
  ///    `constraints.maxWidth` + `PopupMenuItem` 里的 `SizedBox` 一起钉住；
  /// 2. 没有锚点时走 `Dialog`：`Dialog` **自带默认约束 `minWidth: 280`**，只改
  ///    内层 `ConstrainedBox(maxWidth:)` 会被外层 minWidth 顶回 280，所以必须
  ///    同时覆盖 `Dialog.constraints` —— 这条断言就是防这个坑回归的。
  group('面板宽度按内容收窄', () {
    double dialogPanelWidth(WidgetTester tester) {
      final material = find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(Material),
      );
      return tester.getSize(material.first).width;
    }

    testWidgets('Dialog 路径：panelWidth = 220 时面板真的 220 宽', (tester) async {
      await tester.pumpWidget(panelHost(picked: <_Tier?>[], panelWidth: 220));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(dialogPanelWidth(tester), closeTo(220, 1),
          reason: 'Dialog 默认 minWidth 280 未被覆盖时这里会是 280');
      expect(find.text('测试 · 档位'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 底色/阴影契约：`Dialog` 的 M3 默认底色是 `surfaceContainerHigh`（偏灰）
      // 且没有阴影，与有锚点时走 `showMenu` 的 `surface` + elevation 3 观感不同；
      // 两条路径必须显式对齐，否则同一面板换条路径就"变灰"。
      final dialog = tester.widget<Dialog>(find.byType(Dialog));
      final colors =
          Theme.of(tester.element(find.byType(Dialog))).colorScheme;
      expect(dialog.backgroundColor, colors.surface,
          reason: '面板底色必须是 surface（不能用 M3 默认的偏灰 surfaceContainerHigh）');
      expect(dialog.elevation, libraryViewSelectorPanelElevation);
      expect(dialog.shadowColor, colors.shadow);
      expect(dialog.surfaceTintColor, Colors.transparent);
    });

    testWidgets('Dialog 路径：不传 panelWidth 时仍是 280（其他页不受影响）',
        (tester) async {
      await tester.pumpWidget(panelHost(picked: <_Tier?>[]));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(dialogPanelWidth(tester), closeTo(280, 1));
    });

    testWidgets('锚点按钮路径（收藏页走的这条）：收窄后菜单宽 = panelWidth',
        (tester) async {
      tester.view.physicalSize = const Size(393, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final picked = <_Tier?>[];
      // 170 = 收藏页紧凑宽度在默认字号下的实测值（下限）；这条路径不能因为
      // `showMenu` 自带的最小宽度把它顶宽。
      await tester.pumpWidget(anchoredHost(
        buttonKey: GlobalKey(),
        top: 160,
        picked: picked,
        panelWidth: 170,
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      final popup = tester.getSize(find.byType(PopupMenuItem<_Tier>));
      expect(popup.width, closeTo(170, 1));

      // 收窄只改宽度，不改任何选择行为。
      await tester.tap(find.text('聚合'));
      await tester.pumpAndSettle();
      expect(picked, <_Tier?>[_Tier.aggregate]);
    });

    testWidgets('LibraryViewSelectorAction 透传 panelWidth（按钮锚点 → showMenu）',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          appBar: AppBar(
            actions: <Widget>[
              LibraryViewSelectorAction<_Tier>(
                title: '收藏 · 档位',
                entries: _entries(),
                selected: _Tier.local,
                onSelected: (_) {},
                panelWidth: 220,
              ),
            ],
          ),
        ),
      ));
      await tester.tap(find.byTooltip('收藏 · 档位'));
      await tester.pumpAndSettle();

      // 按钮把自己的 context 当锚点后走 `showMenu`：宽度由菜单项里的
      // `SizedBox(width: panelWidth)` + `constraints.maxWidth` 一起钉住。
      expect(find.byType(Dialog), findsNothing,
          reason: '有按钮锚点时不得再走固定右上角的 Dialog 路径');
      expect(tester.getSize(find.byType(PopupMenuItem<_Tier>)).width,
          closeTo(220, 1));
    });
  });

  /// 收藏页的紧凑宽度：按内容实测、夹在 170–200。
  ///
  /// 这是用户两轮真机反馈的收口（280 → 220 → 自适应）：既不能回退成固定 220
  /// （用户仍嫌宽），也不能收得太死——应用内字号调大后面板必须跟着长，否则
  /// 「本地 / 远程」两字标签 + 图标块 + 勾位会挤在一起。
  group('收藏页紧凑宽度（按内容自适应）', () {
    testWidgets('默认字号：落在 170–200，且比上一轮固定 220 更窄', (tester) async {
      late BuildContext captured;
      await tester.pumpWidget(contextHost((context) => captured = context));
      final width = libraryViewSelectorCompactPanelWidth(
        context: captured,
        title: '收藏 · 档位',
        labels: const <String>['本地', '远程'],
      );
      expect(width, inInclusiveRange(170, 200));
      expect(width, lessThan(220), reason: '不能回退成上一轮固定的 220');
    });

    testWidgets('2 倍字号：不小于 1 倍字号时的宽度，且不超过 200', (tester) async {
      late BuildContext normal;
      await tester.pumpWidget(contextHost((context) => normal = context));
      final normalWidth = libraryViewSelectorCompactPanelWidth(
        context: normal,
        title: '收藏 · 档位',
        labels: const <String>['本地', '远程'],
      );

      late BuildContext scaled;
      await tester.pumpWidget(
        contextHost((context) => scaled = context, textScale: 2),
      );
      final scaledWidth = libraryViewSelectorCompactPanelWidth(
        context: scaled,
        title: '收藏 · 档位',
        labels: const <String>['本地', '远程'],
      );
      expect(scaledWidth, greaterThanOrEqualTo(normalWidth),
          reason: '调大字号后不能反而更窄（会挤坏文字）');
      expect(scaledWidth, lessThanOrEqualTo(200));
    });
  });

  /// 公共宽度函数 `libraryViewSelectorPanelWidthForLabels` 的行为契约。
  ///
  /// 这些数字不是观感，而是"面板多宽"的算式本身：偏大 → 一侧空半屏（用户两轮
  /// 反馈的原始问题）；偏小 → 四字 / 长标签被折行。测试环境是 Ahem 字体
  /// （每个字符宽 = 字号），默认字号下 4 字 = 56、两字 = 28；算式里的固定件 112
  /// 是 `LibraryViewSelectorTile` 的真实拆解（行外 8×2 + 行内 12×2 + 图标 32 +
  /// 图标/标签间距 12 + 标签/勾位间距 8 + 勾位 20）。
  group('按标签实测面板宽度（公共函数）', () {
    testWidgets('默认字号下四字命令 = 176：140 放不下四字，176 = 标签 + 固定件 + 呼吸',
        (tester) async {
      late BuildContext context;
      await tester.pumpWidget(contextHost((ctx) => context = ctx));
      final width = libraryViewSelectorPanelWidthForLabels(
        context: context,
        title: '更多操作',
        labels: const <String>['下载选中', '更新信息', '导出清单'],
      );
      // 112 固定件 + 4×14 标签 + 8 呼吸 = 176。
      expect(width, moreOrLessEquals(176, epsilon: 0.5));
      expect(width, inInclusiveRange(170, 185),
          reason: '用户要求「约 280 的一半」；140 放不下四字，取能放下四字 + 呼吸的最小值');
    });

    testWidgets('同构的两字档位（本地收藏 / 图片收藏 / 回收站两种）宽度完全一致', (tester) async {
      late BuildContext context;
      await tester.pumpWidget(contextHost((ctx) => context = ctx));
      final widths = <double>[
        libraryViewSelectorCompactPanelWidth(
          context: context,
          title: '收藏 · 档位',
          labels: const <String>['本地', '远程'],
        ),
        // 图片收藏与本地收藏同构：只有「本地 / 远程」两项，必须同宽。
        libraryViewSelectorCompactPanelWidth(
          context: context,
          title: '图片收藏 · 档位',
          labels: const <String>['本地', '远程'],
        ),
        libraryViewSelectorCompactPanelWidth(
          context: context,
          title: '回收站 · 来源',
          labels: const <String>['本地', '远程'],
        ),
        libraryViewSelectorCompactPanelWidth(
          context: context,
          title: '回收站 · 内容类型',
          labels: const <String>['漫画', '图集'],
        ),
      ];
      expect(widths.toSet(), hasLength(1), reason: '同构两字档位必须同宽，不能各处写死不同数字而分叉');
      expect(widths.first, moreOrLessEquals(170, epsilon: 0.5));
    });

    testWidgets('长标签（已下载档位）走默认 280 上限：短档位版会封顶 200 而折行', (tester) async {
      late BuildContext context;
      await tester.pumpWidget(contextHost((ctx) => context = ctx));
      const title = '已下载 · 档位';
      const labels = <String>['本地已下载', '聚合', '远程 · 已下载'];
      final full = libraryViewSelectorPanelWidthForLabels(
        context: context,
        title: title,
        labels: labels,
      );
      final compact = libraryViewSelectorCompactPanelWidth(
        context: context,
        title: title,
        labels: labels,
      );
      // Ahem 下「远程 · 已下载」8 个字符 ×14 = 112，加固定件 112 + 呼吸 8 = 232。
      expect(full, greaterThan(compact),
          reason: '长标签必须按实测宽度，不能套短档位版的 200 上限（会折行）');
      expect(full, lessThanOrEqualTo(libraryViewSelectorPanelMaxWidth));
      expect(
          compact,
          moreOrLessEquals(libraryViewSelectorPanelCompactMaxWidth,
              epsilon: 0.5));
    });

    testWidgets('大字号：面板跟着变宽；再大也不超过标准面板宽 280', (tester) async {
      late BuildContext normal;
      await tester.pumpWidget(contextHost((ctx) => normal = ctx));
      final normalWidth = libraryViewSelectorPanelWidthForLabels(
        context: normal,
        title: '更多操作',
        labels: const <String>['下载选中', '更新信息', '导出清单'],
      );

      late BuildContext scaled;
      await tester.pumpWidget(
        contextHost((ctx) => scaled = ctx, textScale: 3.2),
      );
      final scaledWidth = libraryViewSelectorPanelWidthForLabels(
        context: scaled,
        title: '更多操作',
        labels: const <String>['下载选中', '更新信息', '导出清单'],
      );
      expect(scaledWidth, greaterThan(normalWidth),
          reason: '调大字号后不能反而更窄（会挤坏文字）');
      // 3.2 倍字号下 4 字标签 = 179，加固定件 112 + 呼吸 8 超过 280 → 封顶 280。
      expect(scaledWidth,
          moreOrLessEquals(libraryViewSelectorPanelMaxWidth, epsilon: 0.5));
    });

    /// 真实渲染回归：按算式给出的宽度挂真正的 `LibraryViewSelectorTile` 时，
    /// 最长标签必须单行。
    ///
    /// 为什么不能只断言数字：测量用的是裸 `TextStyle`，而真实渲染的 `Text` 会
    /// 继承主题 `DefaultTextStyle`（M3 `bodyMedium` 带 `letterSpacing: 0.25`），
    /// 长标签因此会比测量值宽 1–2dp。呼吸留白就是为这点差准备的——这条测试用
    /// `RenderParagraph` 的实际高度验证"真的没折行"，而不是"算式看起来对"。
    Future<void> expectPanelLabelsSingleLine(
      WidgetTester tester, {
      required String title,
      required List<String> labels,
      required String longestLabel,
    }) async {
      late BuildContext context;
      await tester.pumpWidget(contextHost((ctx) => context = ctx));
      final width = libraryViewSelectorPanelWidthForLabels(
        context: context,
        title: title,
        labels: labels,
      );
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(colorSchemeSeed: Colors.purple),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: width,
              child: LibraryViewSelectorPanelBody(
                title: title,
                children: <Widget>[
                  for (final label in labels)
                    LibraryViewSelectorTile<_Tier>(
                      entry: LibraryViewSelectorEntry<_Tier>(
                        value: _Tier.local,
                        label: label,
                        icon: Icons.folder_outlined,
                      ),
                      selected: false,
                      onTap: () {},
                    ),
                ],
              ),
            ),
          ),
        ),
      ));
      // 单行高度 ≈ 14px × 主题行高 1.43 ≈ 20；折行会翻倍到 40 左右。
      expect(tester.getSize(find.text(longestLabel)).height, lessThan(30),
          reason: '「$longestLabel」在实测宽度 $width 下必须单行（折行说明呼吸没留够）');
      expect(tester.takeException(), isNull);
    }

    testWidgets('四字命令面板：实测宽度下真实渲染单行不折行', (tester) async {
      await expectPanelLabelsSingleLine(
        tester,
        title: '更多操作',
        labels: const <String>['下载选中', '更新信息', '导出清单'],
        longestLabel: '下载选中',
      );
    });

    testWidgets('「远程 · 已下载」长标签：实测宽度下真实渲染单行不折行', (tester) async {
      await expectPanelLabelsSingleLine(
        tester,
        title: '已下载 · 档位',
        labels: const <String>['本地已下载', '聚合', '远程 · 已下载'],
        longestLabel: '远程 · 已下载',
      );
    });
  });
}
