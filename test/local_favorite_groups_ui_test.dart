/// 组页签条 + 夹网格卡片的**纯组件预览与几何断言**（不依赖数据库/组服务）。
///
/// 这个文件守的是"一旦组 UI 接上真实数据就会立刻看到错"的那几条布局契约：
///
/// 1. 页签条高 42 dp、与探索页来源页签同高；页签在窄屏横向溢出时可滚，不折行；
/// 2. 组名超长时**页签不变形**（省略号），组数很多时也不会把 trailing 入口挤出屏；
/// 3. 组页签「选中」不改变任何布局量（宽度/高度逐像素不变），否则点击时页签会跳；
/// 4. 夹卡片最小 48 dp 高（网格行高再按字号抬升，见
///    `FavoriteGroupFolderTile.heightFor`）、菜单入口是长按而非 ⋮ 按钮；
/// 5. 320 dp 窄屏 + 2.0 大字号下，页签条与卡片都不溢出（`tester.takeException` 为空）；
/// 6. 横屏（800×360）下夹网格列数随宽度增加，不把卡片压成一条缝。
///
/// 出图落在 `build/06-group-ui-preview/`（**不是**真机截图，仅组件渲染）。
library;

import 'dart:async';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/favorite_group_actions.dart';
import 'package:picakeep/pages/favorites/favorite_group_folder_tile.dart';
import 'package:picakeep/pages/favorites/favorite_group_pager.dart';
import 'package:picakeep/pages/favorites/favorite_group_tab_strip.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';
import 'package:picakeep/pages/favorites/network_sources_reorder_list.dart';
import 'package:picakeep/pages/favorites/network_sources_toggle_fab.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'support/cover_lifecycle_fixture.dart';

/// 测试用 path_provider：把支持目录指到临时根（只在 setUpAll 设一次）。
class _GroupPaths extends PathProviderPlatform {
  _GroupPaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// 组页签条高度（与探索页来源页签一致）。
const double _tabHeight = FavoriteGroupTabStrip.tabHeight;

/// 触控目标下限（Material 48 dp / Apple 44 pt，取本项目常用的 44）。
const double _minTap = 44;

const List<FavoriteGroupTab> _tabs = <FavoriteGroupTab>[
  FavoriteGroupTab(
      groupId: 'g-default', label: '默认分组', isDefault: true, folderCount: 3),
  FavoriteGroupTab(groupId: 'g-jm', label: '禁漫', folderCount: 12),
  FavoriteGroupTab(groupId: 'g-pixiv', label: 'Pixiv 收藏', folderCount: 0),
  FavoriteGroupTab(
      groupId: 'g-long', label: '一个非常非常长的分组名字用来验证省略号与不变形', folderCount: 7),
];

/// 把逻辑宽度/高度固定给测试视图。
void _size(WidgetTester tester, Size size, {double dpr = 2}) {
  tester.view.physicalSize = size * dpr;
  tester.view.devicePixelRatio = dpr;
  addTearDown(tester.view.reset);
}

Widget _host(Widget child, {double textScale = 1, ThemeData? theme}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme:
        theme ?? ThemeData(colorSchemeSeed: Colors.purple, useMaterial3: true),
    builder: (context, inner) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: inner!,
    ),
    home: Scaffold(body: child),
  );
}

/// 把组件树渲染成 PNG，供人工看形态（不是真机截图）。
Future<void> _shoot(WidgetTester tester, GlobalKey key, String name) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final output = File('build/06-group-ui-preview/$name.png');
    await output.parent.create(recursive: true);
    await output.writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  group('组页签条', () {
    testWidgets('页签条高 42 dp，页签水平排布且不折行', (tester) async {
      _size(tester, const Size(360, 640));
      String? tapped;
      await tester.pumpWidget(_host(
        Builder(
          builder: (context) => Column(
            children: [
              FavoriteGroupTabStrip(
                groups: _tabs,
                selectedGroupId: 'g-jm',
                onSelected: (id) => tapped = id,
              ),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final strip = find.byType(FavoriteGroupTabStrip);
      expect(tester.getSize(strip).height, _tabHeight,
          reason: '页签条高度必须与探索页来源页签一致（42 dp）');

      // 四个页签的垂直中心必须一致 —— 折行会差出整整一行。
      final firstCenter = tester.getCenter(find.text('默认分组')).dy;
      for (final label in ['禁漫', 'Pixiv 收藏']) {
        expect(tester.getCenter(find.text(label)).dy, closeTo(firstCenter, 1),
            reason: '「$label」与前一个页签不在同一行');
      }

      await tester.tap(find.text('禁漫'));
      await tester.pumpAndSettle();
      expect(tapped, isNull, reason: '点击当前选中组不应重复上报（上层无需处理 no-op）');

      await tester.tap(find.text('Pixiv 收藏'));
      await tester.pumpAndSettle();
      expect(tapped, 'g-pixiv', reason: '点击必须回传 groupId，不是下标');
      expect(tester.takeException(), isNull);
    });

    testWidgets('桌面端右键分组页签等价长按（弹组菜单）', (tester) async {
      _size(tester, const Size(360, 640));
      FavoriteGroupTab? menuGroup;
      Offset? menuPosition;
      await tester.pumpWidget(_host(
        FavoriteGroupTabStrip(
          groups: _tabs,
          selectedGroupId: 'g-jm',
          onSelected: (_) {},
          onLongPressGroup: (group, position) {
            menuGroup = group;
            menuPosition = position;
          },
        ),
      ));
      await tester.pumpAndSettle();

      // 桌面端（Windows / Linux / macOS）没有"长按"这个直觉：右键必须与长按
      // 走**同一个** `onLongPressGroup` 回调，菜单在鼠标落点弹出。
      await tester.tap(find.text('Pixiv 收藏'), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      expect(menuGroup?.groupId, 'g-pixiv',
          reason: '右键必须弹对应分组的菜单（不能被忽略，否则桌面端没有组管理入口）');
      expect(menuPosition, isNotNull, reason: '右键要给出落点坐标，菜单靠它定位');
      expect(tester.takeException(), isNull);
    });

    testWidgets('选中态不改变页签尺寸（点击时不会跳）', (tester) async {
      _size(tester, const Size(360, 640));
      Widget build(String selectedId) => _host(
            FavoriteGroupTabStrip(
              groups: _tabs,
              selectedGroupId: selectedId,
              onSelected: (_) {},
            ),
          );

      await tester.pumpWidget(build('g-default'));
      await tester.pumpAndSettle();
      final before = <String, Size>{
        for (final tab in _tabs)
          tab.groupId: tester.getSize(
            find.ancestor(
                of: find.text(tab.label, skipOffstage: false),
                matching: find.byType(AnimatedContainer, skipOffstage: false)),
          )
      };

      await tester.pumpWidget(build('g-pixiv'));
      await tester.pumpAndSettle();
      for (final tab in _tabs) {
        final after = tester.getSize(find.ancestor(
            of: find.text(tab.label, skipOffstage: false),
            matching: find.byType(AnimatedContainer, skipOffstage: false)));
        expect(after, before[tab.groupId],
            reason: '「${tab.label}」在切换选中后尺寸变了：描边/内边距必须在两种状态'
                '下完全相同（与 ComicSelectionFrame 同一教训）');
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('组数很多时横向可滚，trailing 入口仍留在屏内', (tester) async {
      _size(tester, const Size(360, 640));
      final many = <FavoriteGroupTab>[
        for (var i = 0; i < 12; i++)
          FavoriteGroupTab(groupId: 'g$i', label: '分组 $i', folderCount: i),
      ];
      await tester.pumpWidget(_host(
        FavoriteGroupTabStrip(
          groups: many,
          selectedGroupId: 'g0',
          onSelected: (_) {},
          trailing: IconButton(
            tooltip: '管理分组',
            onPressed: () {},
            icon: const Icon(Icons.tune),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final manage = find.byTooltip('管理分组');
      expect(manage, findsOneWidget);
      expect(tester.getSize(manage).width, greaterThanOrEqualTo(_minTap),
          reason: '「管理分组」入口的可点宽度必须 ≥ 44 dp');
      expect(tester.getRect(manage).right, lessThanOrEqualTo(360),
          reason: '固定入口不能被横滚区挤出屏幕');

      // 横向确实溢出（12 个页签在 360 dp 内放不下），且不抛溢出异常。
      expect(find.text('分组 0'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('超长组名省略显示，页签宽度有上限', (tester) async {
      _size(tester, const Size(360, 640));
      await tester.pumpWidget(_host(
        FavoriteGroupTabStrip(
          groups: _tabs,
          selectedGroupId: 'g-long',
          onSelected: (_) {},
        ),
      ));
      await tester.pumpAndSettle();

      // 超长组名是第 4 个页签，360 dp 宽下已经滚出可视区。`find.text` 默认
      // `skipOffstage: true`，而横向 `ListView` 的子项在视口外时会被
      // `debugVisitOnstageChildren` 判成 offstage，直接查会得到
      // `Bad state: No element`——这不是组件没建出来，是 finder 自己把树剪了。
      // 关掉 skipOffstage 后仍量**真实尺寸**（断言原样保留），不取 `.first`。
      final longTab = find.ancestor(
          of: find.text('一个非常非常长的分组名字用来验证省略号与不变形', skipOffstage: false),
          matching: find.byType(AnimatedContainer, skipOffstage: false));
      expect(tester.getSize(longTab).width, lessThan(360),
          reason: '超长组名不能把页签拉成整屏宽');
      expect(tester.takeException(), isNull);
    });

    testWidgets('默认组带不可删标记，且有独立语义标签', (tester) async {
      _size(tester, const Size(360, 640));
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(_host(
        FavoriteGroupTabStrip(
          groups: _tabs,
          selectedGroupId: 'g-default',
          onSelected: (_) {},
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.star_rounded), findsOneWidget,
          reason: '只有默认组带星标，用来提示它不可删除');
      expect(find.bySemanticsLabel('默认分组，默认组，3 个收藏夹'), findsOneWidget,
          reason: '读屏要能听出"默认组"这层不可删语义');
      handle.dispose();
      expect(tester.takeException(), isNull);
    });
  });

  group('夹网格卡片', () {
    testWidgets('最小高度 48 dp，长按弹出菜单（⋮ 按钮已移除）', (tester) async {
      _size(tester, const Size(360, 640));
      String? menuOpenedFor;
      await tester.pumpWidget(_host(
        Center(
          child: SizedBox(
            width: 336,
            child: FavoriteGroupFolderTile(
              folderName: '我的收藏夹',
              count: 128,
              onTap: () {},
              onLongPress: () {},
              onMenu: (_) => menuOpenedFor = '我的收藏夹',
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final tile = find.byType(FavoriteGroupFolderTile);
      expect(tester.getSize(tile).height,
          greaterThanOrEqualTo(FavoriteGroupFolderTile.minHeight));

      // ⋮ 已删：菜单没有可见按钮入口，只剩长按/右键。
      expect(find.byTooltip('收藏夹操作'), findsNothing,
          reason: '⋮ 按钮必须已经移除（它把 48 的行高顶到 64）');

      // 长按卡片必须真的弹出菜单（这里以回调被触发为证）。
      await tester.longPress(tile);
      await tester.pumpAndSettle();
      expect(menuOpenedFor, '我的收藏夹', reason: '长按必须成为菜单入口（去掉 ⋮ 后不能再没有入口）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('选中态不改变卡片尺寸', (tester) async {
      _size(tester, const Size(360, 640));
      Widget build(bool selected) => _host(
            Center(
              child: SizedBox(
                width: 336,
                child: FavoriteGroupFolderTile(
                  folderName: '我的收藏夹',
                  count: 3,
                  selected: selected,
                  onTap: () {},
                  onLongPress: () {},
                  onMenu: (_) {},
                ),
              ),
            ),
          );
      await tester.pumpWidget(build(false));
      await tester.pumpAndSettle();
      final before = tester.getSize(find.byType(AnimatedContainer).first);
      await tester.pumpWidget(build(true));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(AnimatedContainer).first), before,
          reason: '选中不能挤压卡片内容（对照 065 的 1.2px 教训）');
      expect(tester.takeException(), isNull);
    });
  });

  group('组内容页（页签 + 夹网格）', () {
    List<FavoriteGroupSection> sections() => [
          FavoriteGroupSection(
            groupId: 'g-default',
            label: '默认分组',
            isDefault: true,
            folders: [
              for (var i = 0; i < 6; i++)
                FavoriteGroupFolder(folderName: '默认夹 $i', count: i * 3),
            ],
          ),
          const FavoriteGroupSection(
            groupId: 'g-jm',
            label: '禁漫',
            isDefault: false,
            folders: [],
          ),
          const FavoriteGroupSection(
            groupId: 'g-pixiv',
            label: 'Pixiv',
            isDefault: false,
            folders: [
              FavoriteGroupFolder(folderName: 'Pixiv 夹', count: 9),
            ],
          ),
        ];

    testWidgets('点页签与横滑都回传同一个权威 groupId', (tester) async {
      _size(tester, const Size(400, 720));
      final reported = <String>[];
      String selected = 'g-default';
      await tester.pumpWidget(_host(
        StatefulBuilder(
          builder: (context, setState) => FavoriteGroupPager(
            sections: sections(),
            selectedGroupId: selected,
            onGroupSelected: (id) {
              reported.add(id);
              setState(() => selected = id);
            },
            onOpenFolder: (_) {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // 点击页签
      await tester.tap(find.text('Pixiv').first);
      await tester.pumpAndSettle();
      expect(reported, ['g-pixiv']);

      // 横滑回上一個组（内容 pager 跟手）
      await tester.drag(find.byType(PageView), const Offset(400, 0));
      await tester.pumpAndSettle();
      expect(reported.last, 'g-jm', reason: '横滑必须上报目标页对应的 groupId，不是页码');
      expect(find.text('这个分组还没有收藏夹'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('外部把选中组改成默认组时，pager 会自己翻过去', (tester) async {
      _size(tester, const Size(400, 720));
      String selected = 'g-pixiv';
      late StateSetter setOuter;
      await tester.pumpWidget(_host(
        StatefulBuilder(
          builder: (context, setState) {
            setOuter = setState;
            return FavoriteGroupPager(
              sections: sections(),
              selectedGroupId: selected,
              onGroupSelected: (id) => setState(() => selected = id),
              onOpenFolder: (_) {},
            );
          },
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Pixiv 夹'), findsOneWidget);

      // 模拟"删掉当前组后回到默认组"：只改权威状态，不碰 pager。
      setOuter(() => selected = 'g-default');
      await tester.pumpAndSettle();
      expect(find.text('默认夹 0'), findsOneWidget,
          reason: '权威 groupId 变了，内容页必须跟着翻页');
      expect(tester.takeException(), isNull);
    });

    testWidgets('多选：长按进选择栏，移动/复制/删除入口可点', (tester) async {
      _size(tester, const Size(400, 720));
      // 旧契约是"点移动 → 立刻回调 onMoveFolders"。189 起改成**就地选目标**：
      // 点移动只进入选目标态，选好目标组 + 点「确定」才回调 `onMoveFoldersTo`。
      // 因此这里记录的是 To 版本（参数含目标组与原分组），旧桩保留不删（其它
      // 入口仍可能用），但不再作为本用例的执行断言对象。
      final moved = <(List<String>, String, String?)>[];
      final copied = <(List<String>, String, String?)>[];
      await tester.pumpWidget(_host(
        FavoriteGroupPager(
          sections: sections(),
          selectedGroupId: 'g-default',
          onGroupSelected: (_) {},
          onOpenFolder: (_) {},
          // 本用例**就是要多选态**：长按弹菜单 → 用户点首项「多选」。
          // 桩直接返回该项，等价于"用户在菜单里点了多选"，pager 会
          // `_enterSelection`，下面的「已选择 1 个收藏夹 / 移动 / 复制」才成立。
          onFolderMenu: (_, __) async => FolderMenuAction.multiSelect,
          onMoveFolders: (_) {},
          onCopyFolders: (_) {},
          onMoveFoldersTo: (names, target, origin) =>
              moved.add((names, target, origin)),
          onCopyFoldersTo: (names, target, origin) =>
              copied.add((names, target, origin)),
          onDeleteFolders: (_) {},
        ),
      ));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('默认夹 1'));
      await tester.pumpAndSettle();
      expect(find.text('已选择 1 个收藏夹'), findsOneWidget);

      // ── 移动：进入选目标态 ────────────────────────────────────────────────
      //
      // **必须用 `pump` 而不是 `pumpAndSettle`**：选目标态下分组栏跑的是**永续**
      // 呼吸动画（`repeat(reverse: true)`，永远到不了静止），`pumpAndSettle`
      // 会一直空转到超时。见 `GroupTabBar` 与 `FavoriteGroupTabStrip` 的
      // 「永续动画」注释。
      await tester.tap(find.text('移动'));
      await tester.pump();
      expect(find.text('点上方分组选择目标'), findsOneWidget,
          reason: '点「移动」应进入就地选目标态，不弹任何面板');
      // 选目标前「确定」必须禁用：不让用户在没选目标时提交。
      expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '移动'))
              .onPressed,
          isNull,
          reason: '还没选目标组时「确定」必须禁用');
      expect(moved, isEmpty, reason: '进入选目标态本身不得触发执行');

      // 选目标组「禁漫」（g-jm）：点分组栏里的组名。
      await tester.tap(find.text('禁漫'));
      await tester.pump();
      expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '移动'))
              .onPressed,
          isNotNull,
          reason: '选好目标组后「确定」必须可用');

      await tester.tap(find.widgetWithText(FilledButton, '移动'));
      await tester.pump();
      expect(moved.length, 1, reason: '点「确定」必须**恰好**执行一次');
      expect(moved.single.$1, ['默认夹 1'], reason: '传入的必须是选中的夹名');
      expect(moved.single.$2, 'g-jm', reason: '目标组必须是用户点的那个组');
      expect(moved.single.$3, 'g-default', reason: '原分组 = 进入选目标前的当前组');
      // 执行后退出选目标态，回到普通多选（选中集合已清）。
      expect(find.text('点上方分组选择目标'), findsNothing);

      // ── 复制：同样一遍（先回到多选态再点复制）────────────────────────────
      await tester.longPress(find.text('默认夹 1'));
      await tester.pumpAndSettle();
      expect(find.text('已选择 1 个收藏夹'), findsOneWidget);

      await tester.tap(find.text('复制'));
      await tester.pump();
      expect(find.text('点上方分组选择目标'), findsOneWidget, reason: '点「复制」同样进入就地选目标态');
      expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '复制'))
              .onPressed,
          isNull,
          reason: '复制态还没选目标时「确定」必须禁用');

      await tester.tap(find.text('Pixiv'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '复制'));
      await tester.pump();
      expect(copied.length, 1, reason: '点「确定」必须**恰好**执行一次');
      expect(copied.single.$1, ['默认夹 1']);
      expect(copied.single.$2, 'g-pixiv');
      expect(copied.single.$3, 'g-default');
      expect(tester.takeException(), isNull);
    });

    testWidgets('选目标态横滑换组：底栏保留、来源组固定、确认按来源执行', (tester) async {
      _size(tester, const Size(400, 720));
      final moved = <(List<String>, String, String?)>[];
      final copied = <(List<String>, String, String?)>[];
      String selected = 'g-default';
      await tester.pumpWidget(_host(
        StatefulBuilder(
          builder: (context, setState) => FavoriteGroupPager(
            sections: sections(),
            selectedGroupId: selected,
            onGroupSelected: (id) => setState(() => selected = id),
            onOpenFolder: (_) {},
            // 长按菜单直接选「移动到分组」→ 进入选中该夹的选目标态。
            onFolderMenu: (_, __) async => FolderMenuAction.move,
            onMoveFolders: (_) {},
            onCopyFolders: (_) {},
            onMoveFoldersTo: (names, target, origin) =>
                moved.add((names, target, origin)),
            onCopyFoldersTo: (names, target, origin) =>
                copied.add((names, target, origin)),
            onDeleteFolders: (_) {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('默认夹 1'));
      await tester.pump();
      await tester.pump();
      expect(find.text('点上方分组选择目标'), findsOneWidget);
      expect(find.text('已选择 1 个收藏夹'), findsNothing);

      // 选目标态下横滑到「禁漫」：只是看别的组，不能把选目标清掉。
      // 呼吸动画是永续的，不能 pumpAndSettle；按时间推进让 PageView 落位。
      await tester.drag(find.byType(PageView), const Offset(-400, 0));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(selected, 'g-jm', reason: '横滑应切到下一个分组');
      expect(find.text('这个分组还没有收藏夹'), findsOneWidget);
      expect(find.text('点上方分组选择目标'), findsOneWidget,
          reason: '选目标态横滑换组后紫色底栏必须保留、不能卡住');
      expect(find.text('已选择 1 个收藏夹'), findsNothing,
          reason: '不能因为滑动退回普通多选栏');
      expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '移动'))
              .onPressed,
          isNull,
          reason: '横滑只是浏览，不算选了目标');

      // 来源组（进入选目标时所在的默认组）不可当目标：确认仍禁用。
      await tester.tap(find.text('默认分组'));
      await tester.pump();
      expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '移动'))
              .onPressed,
          isNull,
          reason: '来源组不可当目标');

      // 选 Pixiv 为目标；确认时 origin 仍是进入时的默认组，不是横滑后浏览的禁漫。
      await tester.tap(find.text('Pixiv'));
      await tester.pump();
      expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '移动'))
              .onPressed,
          isNotNull);
      await tester.tap(find.widgetWithText(FilledButton, '移动'));
      await tester.pump();
      expect(moved, hasLength(1));
      expect(moved.single.$1, ['默认夹 1']);
      expect(moved.single.$2, 'g-pixiv');
      expect(moved.single.$3, 'g-default',
          reason: 'origin 必须是进入选目标时的组，不是横滑后浏览的组');
      expect(copied, isEmpty);
      expect(find.text('点上方分组选择目标'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('返回先取消选目标回多选，再返回才清多选', (tester) async {
      _size(tester, const Size(400, 720));
      final selection = PagerSelectionController();
      final selectionChanges = <bool>[];
      final moved = <(List<String>, String, String?)>[];
      await tester.pumpWidget(_host(
        FavoriteGroupPager(
          sections: sections(),
          selectedGroupId: 'g-default',
          selectionController: selection,
          onGroupSelected: (_) {},
          onOpenFolder: (_) {},
          onEnterSelectionChanged: selectionChanges.add,
          onFolderMenu: (_, __) async => FolderMenuAction.move,
          onMoveFolders: (_) {},
          onCopyFolders: (_) {},
          onMoveFoldersTo: (names, target, origin) =>
              moved.add((names, target, origin)),
          onDeleteFolders: (_) {},
        ),
      ));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('默认夹 1'));
      await tester.pump();
      await tester.pump();
      expect(find.text('点上方分组选择目标'), findsOneWidget);
      expect(selectionChanges, [true]);

      // 第一下返回：取消本次移动/复制，回到普通多选并保留选中。
      selection.requestExit();
      await tester.pump();
      expect(find.text('点上方分组选择目标'), findsNothing);
      expect(find.text('已选择 1 个收藏夹'), findsOneWidget,
          reason: '第一次返回只取消选目标，回到普通多选并保留选中');
      expect(selectionChanges, [true], reason: '仍处于多选，不应通知上层已退出');
      expect(moved, isEmpty);

      // 第二下返回：才退出多选。
      selection.requestExit();
      await tester.pump();
      expect(find.text('已选择 1 个收藏夹'), findsNothing);
      expect(selectionChanges, [true, false]);
      expect(moved, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('TickerMode 关闭（切走主 tab）时取消选目标、回到普通多选', (tester) async {
      _size(tester, const Size(400, 720));
      var tickerEnabled = true;
      late StateSetter setOuter;
      final selection = PagerSelectionController();
      await tester.pumpWidget(_host(
        StatefulBuilder(builder: (context, setState) {
          setOuter = setState;
          return TickerMode(
            enabled: tickerEnabled,
            child: FavoriteGroupPager(
              sections: sections(),
              selectedGroupId: 'g-default',
              selectionController: selection,
              onGroupSelected: (_) {},
              onOpenFolder: (_) {},
              onFolderMenu: (_, __) async => FolderMenuAction.move,
              onMoveFolders: (_) {},
              onCopyFolders: (_) {},
              onDeleteFolders: (_) {},
            ),
          );
        }),
      ));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('默认夹 1'));
      await tester.pump();
      await tester.pump();
      expect(find.text('点上方分组选择目标'), findsOneWidget);

      // 主 tab 保活宿主用 TickerMode(enabled: false) 隐藏旧页；切走后应取消选目标。
      setOuter(() => tickerEnabled = false);
      await tester.pump();
      await tester.pump();
      expect(find.text('点上方分组选择目标'), findsNothing,
          reason: '切走后选目标态必须被取消，回来不能停在 pick 模式');
      expect(find.text('已选择 1 个收藏夹'), findsOneWidget,
          reason: '取消选目标只回到普通多选，不丢已选夹');
      expect(tester.takeException(), isNull);
    });

    testWidgets('320 dp + 2.0 大字号：页签与卡片都不溢出，按钮仍 ≥ 44 dp', (tester) async {
      _size(tester, const Size(320, 640));
      await tester.pumpWidget(_host(
        FavoriteGroupPager(
          sections: sections(),
          selectedGroupId: 'g-default',
          onGroupSelected: (_) {},
          onOpenFolder: (_) {},
          // 本用例同样**要进多选**：它要量的是"多选栏在 320dp/2x 下换行后
          // 会不会把网格裁掉"，没有多选态就没有多选栏可量。
          onFolderMenu: (_, __) async => FolderMenuAction.multiSelect,
          onMoveFolders: (_) {},
          onCopyFolders: (_) {},
          onDeleteFolders: (_) {},
        ),
        textScale: 2,
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull,
          reason: '320 dp + 2 倍字号下不允许出现 RenderFlex overflow');

      await tester.longPress(find.text('默认夹 2'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull,
          reason: '多选栏在大字号下会挤压 —— 必须能换行或省略，不能溢出');
      // 选择栏里的每个动作都必须仍可点到。
      for (final label in ['移动', '复制', '删除']) {
        final finder = find.text(label);
        expect(finder, findsOneWidget, reason: '「$label」在 320 dp/2x 下被挤没了');
        expect(tester.getSize(finder).height, greaterThan(0));
      }

      // 多选栏换行后**不能把网格裁掉**：网格是 `NeverScrollableScrollPhysics`
      // （拖不动），一旦被裁，被挡住的夹既滚不出来也点不到——这是可达的
      // 无障碍缺陷。所以这里实测"网格视口 ≥ 它需要的内容高度"。
      //
      // 需要的内容高 = 上 8 + R 行 × 行高 + (R-1) × 8 + 下 16（与
      // `favorite_group_pager.dart` 的网格 padding/mainAxisSpacing 一致）。
      final gridFinder = find.descendant(
        of: find.byType(FavoriteGroupPager),
        matching: find.byType(GridView),
      );
      expect(gridFinder, findsOneWidget, reason: '多选态下当前组的网格仍在');
      final grid = tester.widget<GridView>(gridFinder);
      final delegate =
          grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      final tileCount = sections().first.folders.length;
      final rows = (tileCount / delegate.crossAxisCount).ceil();
      final needed = 8 + rows * delegate.mainAxisExtent! + (rows - 1) * 8 + 16;
      final viewport = tester.getSize(gridFinder).height;
      expect(viewport, greaterThanOrEqualTo(needed),
          reason: '多选栏换行长高后，网格被裁到 $viewport < 需要的 $needed：'
              '网格不可滚，被挡住的夹再也点不到');
    });

    testWidgets('横屏 800×360：夹网格按宽度加列，卡片不被压扁', (tester) async {
      _size(tester, const Size(800, 360));
      await tester.pumpWidget(_host(
        FavoriteGroupPager(
          sections: sections(),
          selectedGroupId: 'g-default',
          onGroupSelected: (_) {},
          onOpenFolder: (_) {},
        ),
      ));
      await tester.pumpAndSettle();

      final grid = tester.widget<GridView>(find.byType(GridView).first);
      final delegate =
          grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      expect(delegate.crossAxisCount, greaterThanOrEqualTo(2),
          reason: '800 dp 宽时一列横条会浪费一半宽度');
      expect(delegate.mainAxisExtent,
          greaterThanOrEqualTo(FavoriteGroupFolderTile.minHeight));
      expect(tester.takeException(), isNull);
    });

    testWidgets('夹网格自身不再滚动（交回整页），切组只换内容不保留每页偏移', (tester) async {
      // ## 契约（08 结构改动之后）
      //
      // `FavoriteGroupPager` 里的夹网格已是 `shrinkWrap` +
      // `NeverScrollableScrollPhysics`：它**没有**滚动范围，滚动归外层整页。
      // 原来的「每个组的滚动位置独立保留（切回不回到顶部）」随 `PageStorageKey`
      // 一起作废，这里改成守新契约的两条可测事实：
      //
      // 1. 网格自身**不接受用户滚动**：`shrinkWrap` + `NeverScrollableScrollPhysics`
      //    + `allowUserScrolling == false` 三条判据（有人把滚动能力加回网格就会红）。
      //    ⚠️ **不要**改成断言 `maxScrollExtent == 0`：`shrinkWrap` 遇到调用方的紧
      //    约束时视口就等于给定高度，内容欠高时 `maxScrollExtent > 0` 是**合法**的
      //    （158c 实测 778）。拿它当 0 断，会把"调用方算错高度 → 夹被裁且拖不动"
      //    这个真缺陷判成绿；
      // 2. 切到 B 组再切回 A 组，网格仍不接受滚动、仍显示 A 组内容。
      _size(tester, const Size(400, 720));
      final many = <FavoriteGroupSection>[
        FavoriteGroupSection(
          groupId: 'g-a',
          label: 'A 组',
          isDefault: true,
          folders: [
            for (var i = 0; i < 40; i++)
              FavoriteGroupFolder(folderName: 'A 夹 $i', count: i),
          ],
        ),
        FavoriteGroupSection(
          groupId: 'g-b',
          label: 'B 组',
          isDefault: false,
          folders: [
            for (var i = 0; i < 40; i++)
              FavoriteGroupFolder(folderName: 'B 夹 $i', count: i),
          ],
        ),
      ];
      String selected = 'g-a';
      await tester.pumpWidget(_host(
        // 整页滚动流的最小复现：pager 放进一条可滚的 CustomScrollView，
        // 与收藏页抽屉里的层级一致（pager 由 SizedBox 给高度，内部两处
        // `Expanded` 才不会因高度无界抛错）。
        StatefulBuilder(
          builder: (context, setState) => CustomScrollView(
            slivers: [
              SliverToBoxAdapter(
                child: SizedBox(
                  height: 720,
                  child: FavoriteGroupPager(
                    sections: many,
                    selectedGroupId: selected,
                    onGroupSelected: (id) => setState(() => selected = id),
                    onOpenFolder: (_) {},
                  ),
                ),
              ),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // ⚠️ 不要用 `find.byType(GridView).first`：那会命中宿主/别的可滚 GridView
      // （158c 实测它量到 778）。以 `FavoriteGroupPager` 为锚点取它内部那个网格。
      //
      // ⚠️ 也不要断言 `maxScrollExtent == 0`：`NeverScrollableScrollPhysics` 只禁
      // 手势，滚动范围仍会按内容算出来。真正的契约是"用户拖不动网格、手势落到
      // 外层整页滚动"，所以断 physics 类型与它的 `allowUserScrolling`。
      GridView pagerGrid() => tester.widget<GridView>(find.descendant(
          of: find.byType(FavoriteGroupPager),
          matching: find.byType(GridView)));

      void expectGridNotScrollable(String when) {
        final grid = pagerGrid();
        expect(grid.shrinkWrap, isTrue, reason: '$when：夹网格必须 shrinkWrap');
        expect(grid.physics, isA<NeverScrollableScrollPhysics>(),
            reason: '$when：夹网格必须交回整页滚动');
        // `NeverScrollableScrollPhysics` 覆盖的是 `allowUserScrolling`
        // （基类那个以 ScrollMetrics 为参数的判定方法因它短路），断这个才正确。
        expect(grid.physics!.allowUserScrolling, isFalse,
            reason: '$when：用户拖动不能被网格接住');
      }

      expectGridNotScrollable('切组前');
      expect(tester.takeException(), isNull);

      // 切到 B 组再切回 A 组：网格依然不接受滚动，且回到 A 组的内容。
      await tester.tap(find.text('B 组'));
      await tester.pumpAndSettle();
      expect(find.text('B 夹 0'), findsOneWidget, reason: '切组后必须换成目标组内容');
      expectGridNotScrollable('切到 B 组后');

      await tester.tap(find.text('A 组'));
      await tester.pumpAndSettle();
      expect(find.text('A 夹 0'), findsOneWidget, reason: '切回必须换回原组内容');
      expectGridNotScrollable('切回 A 组后');
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实组件渲染出图（非真机截图）', (tester) async {
      _size(tester, const Size(400, 720));
      final boundaryKey = GlobalKey();
      await tester.pumpWidget(_host(
        RepaintBoundary(
          key: boundaryKey,
          child: FavoriteGroupPager(
            sections: sections(),
            selectedGroupId: 'g-default',
            onGroupSelected: (_) {},
            onOpenFolder: (_) {},
            // 出图用例：桩回 null 等于"菜单被取消"，不改任何渲染结果。
            onFolderMenu: (_, __) async => null,
            manageEntry: IconButton(
              tooltip: '管理分组',
              onPressed: () {},
              icon: const Icon(Icons.tune),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await _shoot(tester, boundaryKey, 'favorite-groups-400x720');
      expect(tester.takeException(), isNull);
    });
  });

  group('真实 SQLite 组库 + 真实页面全流程', () {
    final service = LocalFavoriteGroupService.instance;
    final manager = LocalFavoritesManager();
    final originalPaths = PathProviderPlatform.instance;
    final originalSettings = List<String>.of(appdata.settings);
    final originalMode = managedDataSourceMode;
    late Directory workspace;
    late String rootPath;
    late String folderA;
    late String folderB;

    FavoriteItem item(String target) => FavoriteItem(
          target: target,
          name: '条目 $target',
          author: '',
          coverPath: '',
          type: FavoriteType.jm,
          tags: const <String>[],
        );

    setUpAll(() async {
      if (Platform.isWindows) {
        open.overrideFor(
            OperatingSystem.windows,
            () => DynamicLibrary.open(
                '${Directory.current.path}/windows/sqlite3.dll'));
      }
      workspace = await Directory.systemTemp.createTemp('favorite-groups-ui-');
      PathProviderPlatform.instance = _GroupPaths(workspace.path);
      SharedPreferences.setMockInitialValues(<String, Object>{});
      // App.dataPath 一次性固定，之后各用例只换受管根（不改 App 路径）。
      await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    });

    tearDownAll(() async {
      await service.dispose();
      await closeCoverLifecycleFixture();
      PathProviderPlatform.instance = originalPaths;
      setManagedDataRootOverride(null);
      setManagedDataSourceMode(originalMode);
      appdata.settings
        ..clear()
        ..addAll(originalSettings);
      try {
        if (await workspace.exists()) await workspace.delete(recursive: true);
      } on FileSystemException {
        // App 单例仍持有句柄时不强删。
      }
    });

    setUp(() async {
      // 重置跨页面实例保留的会话状态（夹 / 组 / 开合 / 网络源展开态）。
      // 上一条用例停在展开态时若不清，下一条一挂载就会先还原成展开，
      // 既有"折叠态/本地视图恒展开"类断言会被前序用例污染。
      MainFavoritesPage.debugResetSession();
      final root = await Directory(p.join(
              workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
          .create();
      appdata.settings[22] = p.join(root.path, 'downloads');
      appdata.settings[44] = '0,1.0';
      appdata.settings[52] = '0';
      appdata.settings[androidRootModeSettingIndex] = '0';
      appdata.settings[androidShizukuModeSettingIndex] = '0';
      appdata.settings[favoritesLibraryViewSettingIndex] = 'local';
      appdata.settings[managedDataSourceModeSettingIndex] =
          managedDataSourceModeCurrentOnly;
      appdata.settings[pixivDownloadDirSettingIndex] = '';
      rootPath = root.path;
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      // manager.init 会按默认目录初始化组库。先绑定与重开阶段一致的数据库。
      await service.init(
        dataRoots: [root.path],
        groupRootPath: p.join(root.path, 'groups'),
        contextIndexDirectory: p.join(root.path, 'pending-context'),
      );
      await manager.init(dataRoots: [root.path]);
      // 每个用例都要 await 到就绪再构造页面：未就绪时快照为 null，页面会转圈。
      await service.ensureReady();
      folderA = 'A 夹 ${DateTime.now().microsecondsSinceEpoch}';
      folderB = 'B 夹 ${DateTime.now().microsecondsSinceEpoch}';
      await service.createFolder(folderA);
      await service.createFolder(folderB);
      await service.addComicAsync(folderA, item('101'));
      await service.addComicAsync(folderA, item('102'));
      await service.addComicAsync(folderB, item('201'));
    });

    tearDown(() async {
      // 先关服务再关 manager：服务持有 sidecar 句柄与待完成协调。
      await service.dispose();
      manager.dispose();
      await closeCoverLifecycleFixture();
      // 单例是跨用例共用的：`dispose()` 之后 `init()` 会直接以
      // `group_unavailable`「收藏分组服务已关闭」失败（见
      // `local_favorite_group_service.dart` 的 `_disposed` 守卫），只有
      // `debugReset()` 会把 `_disposed` 复位。少了这一步，本文件只有**第一条**
      // 用例能跑，其后全部挂在 setUp，红得看不出真实原因。
      await service.debugReset();
    });

    Future<void> flush(WidgetTester tester, [int count = 1]) async {
      for (var i = 0; i < count; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    Future<void> until(WidgetTester tester, bool Function() ready,
        {String? reason}) async {
      for (var i = 0; i < 300 && !ready(); i++) {
        await flush(tester);
      }
      expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    }

    /// 直接 `await` 真实 IO 的 service 调用会让用例**静默挂死**。
    ///
    /// `createGroup`/`copyFolder`/`dispose`/`init` 都经
    /// `LocalFavoritesManager.runExclusive`：动作本身被放进 `Zone.root`，而用例
    /// 自己的 async 函数属于 fake-async Zone。动作里的真实 IO 只在 `runAsync`
    /// 推进时才会走完，而结果 Future 的续体又只会被排进 **fake 微任务队列**；
    /// 用例一旦 `await` 它，就没有任何代码再 pump —— 事件循环空转、CPU delta 0，
    /// 直到 10 分钟超时（本文件"真实组库：复制夹创建独立副本"挂死即此机制，
    /// 与 `clearAllFolders` 上方的注释是同一条规则）。
    Future<T> realIo<T>(
        WidgetTester tester, Future<T> Function() action) async {
      final result = await tester.runAsync(action);
      return result as T;
    }

    /// 长按某个分组页签，弹出**针对该组**的菜单。
    ///
    /// 页签条右端那个「分组管理」按钮已按用户要求删除（用户原话「哪一个分组栏
    /// 右边的按钮就不用了，直接长按分组就能出菜单并且还能具体到某个菜单」），
    /// 所以这里不再按 tooltip 找按钮，而是走真实用户手势。
    ///
    /// 先 `ensureVisible`：收藏页是"整页一条滚动流"，chip 行在操作区之下，
    /// 长按要落在页签真实位置上才有效（`longPress` 是往控件中心发手势的）。
    ///
    /// 声明在 [launch] 之前：`launch` 自己就用它验"管理入口真的能开菜单"，
    /// 局部函数不能先引用后声明。
    Future<void> openGroupMenu(WidgetTester tester, String label) async {
      // 必须限定在页签条内：同一个组名也会出现在顶栏与菜单头部，`.first`
      // 会落到顶栏上，长按它就什么都不弹。
      final tab = find.descendant(
        of: find.byType(FavoriteGroupTabStrip),
        matching: find.text(label),
      );
      expect(tab, findsOneWidget, reason: '分组页签「$label」必须存在');
      await tester.ensureVisible(tab);
      await tester.pump();
      await tester.longPress(tab);
      await tester.pumpAndSettle();
    }

    Future<void> launch(WidgetTester tester,
        {Size size = const Size(420, 780), bool expectFolders = true}) async {
      _size(tester, size);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        home: const Scaffold(body: MainFavoritesPage()),
      ));
      await until(tester,
          () => find.byType(FavoriteGroupTabStrip).evaluate().isNotEmpty,
          reason: '组页签条必须出现（真实快照驱动）');
      final defaultName = service.snapshot
          .groupById(service.snapshot.defaultGroupId)!
          .displayName;
      final defaultTab = find.text(defaultName).first;
      await until(tester, () => defaultTab.hitTestable().evaluate().isNotEmpty,
          reason: '本地组页首次进入时默认组页签必须可点');
      await tester.tap(defaultTab);
      await tester.pump();

      // 组管理入口：**长按分组页签**（页签条右端的「分组管理」按钮已按用户要求
      // 删除，长按是收藏页唯一的组管理入口，见 `_showGroupMenu` 的注释）。
      expect(find.byTooltip('分组管理'), findsNothing, reason: '页签条右端的管理按钮必须已经删除');
      await openGroupMenu(tester, defaultName);
      expect(find.text('分组排序'), findsOneWidget, reason: '长按分组的菜单必须真实打开');
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      if (expectFolders) {
        expect(find.byType(FavoriteGroupFolderTile).first.hitTestable(),
            findsOneWidget,
            reason: '默认组夹卡片必须可点，不能只是存在于 widget tree');
      }
    }

    Finder folderTile(String name) => find.ancestor(
          of: find.text(name),
          matching: find.byType(FavoriteGroupFolderTile),
        );

    /// 长按夹卡片打开它的菜单。
    ///
    /// ⋮ 按钮已经移除（它把 48 的行高顶到 64），**长按是唯一入口**，所以这里
    /// 不再按 tooltip 找按钮，而是走真实用户手势。
    ///
    /// 先 `ensureVisible`：收藏页是"整页一条滚动流"，夹网格可能在首屏之下，
    /// 长按要落在卡片真实位置上才有效（`longPress` 是往卡片中心发手势的）。
    /// 这里只断"卡片在树里"，**不断 hitTestable** —— 那是各用例自己的事：
    /// 有的用例本来就允许卡片在滚动视口外（原来只查 `IconButton` 是否存在）。
    Future<void> openFolderMenu(WidgetTester tester, Finder tile) async {
      expect(tile, findsOneWidget, reason: '夹卡片必须存在');
      await tester.ensureVisible(tile);
      await tester.pump();
      await tester.longPress(tile);
      await tester.pumpAndSettle();
    }

    /// 关掉当前弹出的菜单（点菜单外的空白处，与页面上真实的取消路径一致）。
    Future<void> dismissFolderMenu(WidgetTester tester) async {
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
    }

    /// 把本地库清成"一个夹都没有"的真实空库。
    ///
    /// 按**当前真实夹名**逐个删，而不是写死 `folderA`/`folderB`：这样"库是空的"
    /// 这个前提对任何前序状态都成立——包括 `setUp` 以后新增的夹，以及
    /// `_FavoritesPageSession`（跨用例静态状态）可能残留的"上次开着的夹"。
    ///
    /// 删除是结构操作，走真实 IO/isolate，必须在 `runAsync` 里 await——直接
    /// await 会卡在 FakeAsync 的时钟上。
    Future<void> clearAllFolders(WidgetTester tester) async {
      await tester.runAsync(() async {
        for (final name in List<String>.from(manager.visibleFolderNames)) {
          await service.deleteFolder(name);
        }
      });
      expect(manager.visibleFolderNames, isEmpty);
    }

    testWidgets('空库（没有本地夹）也能点管理、组页签与新建收藏夹，不被 drawer 挡住', (tester) async {
      // 真实空库：本地一个夹都没有，页签只有默认组。
      await clearAllFolders(tester);

      await launch(tester, expectFolders: false);
      expect(find.byType(FavoriteGroupFolderTile), findsNothing,
          reason: '空库不该有夹卡片');

      // ① 组页签仍可真实点击（切到自己不该抛）。
      final defaultName = service.snapshot
          .groupById(service.snapshot.defaultGroupId)!
          .displayName;
      expect(find.text(defaultName).first.hitTestable(), findsOneWidget,
          reason: '空库时默认组页签也必须可点');

      // ② 空态要给出可执行的下一步，不是一个死页面。
      expect(find.byType(FavoriteGroupEmptyState), findsOneWidget);
      final create = find.widgetWithText(FilledButton, '新建收藏夹');
      expect(create.hitTestable(), findsOneWidget, reason: '空库必须能从组页空态直接新建收藏夹');
      expect(find.widgetWithText(OutlinedButton, '移入收藏夹'), findsNothing,
          reason: '全库都没有夹时「移入」没有意义，不该给死按钮');

      // ③ 管理入口在空库下同样可达且真的打开菜单 —— 现在是**长按默认组页签**。
      expect(find.byTooltip('分组管理'), findsNothing, reason: '页签条右端的管理按钮必须已经删除');
      await openGroupMenu(tester, defaultName);
      expect(find.text('新建分组'), findsOneWidget);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();

      // ④ 透过空态真实建一个夹：产品语义是新建后**直接打开**它。
      await tester.tap(create);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '空库新建');
      await tester.tap(find.widgetWithText(FilledButton, '新建'));
      final breadcrumb = find
          .byKey(const ValueKey<String>('favorite-group-folder-breadcrumb'));
      await until(tester, () => breadcrumb.hitTestable().evaluate().isNotEmpty,
          reason: '新建后必须真的进入该夹（面包屑出现）');
      // 用 `snapshot.folders` 直接查，不用 `groupIdOfFolder`：后者查不到时会
      // 回落成默认组，断不出"夹根本没进快照"。
      expect(
        service.snapshot.folders.any(
          (folder) =>
              folder.folderName == '空库新建' &&
              folder.groupId == service.snapshot.defaultGroupId,
        ),
        isTrue,
        reason: '空态里新建的夹必须落在默认组并进入快照',
      );
      expect(manager.visibleFolderNames, contains('空库新建'));

      // 回到组页：新建的夹必须出现在网格里（不是只写进库）。
      await tester.tap(breadcrumb);
      await until(
          tester, () => folderTile('空库新建').hitTestable().evaluate().isNotEmpty,
          reason: '返回组页后必须能看到刚建的夹卡片');
      expect(tester.takeException(), isNull);
    });

    void installOfflineFavoriteSource() {
      final savedSources = List.of(ComicSource.sources);
      addTearDown(() {
        ComicSource.sources
          ..clear()
          ..addAll(savedSources);
      });
      ComicSource.sources
        ..clear()
        ..add(ComicSource.named(
          // key 故意不用内置源名：`jm`/`pixiv` 之类会被下载管理、翻译表预热、
          // Pixiv 瀑布流等按 key 分派的代码当成真源。这里只要一个"有网络收藏
          // 能力"的源，用独立 key 把影响面压到最小。
          key: 'offline-favorite-fixture',
          name: '离线收藏源',
          data: const {'token': 'offline-account'},
          favoriteData: FavoriteData(
            key: 'offline-favorite-fixture',
            title: '平台收藏',
            multiFolder: true,
            allFavoritesId: '0',
            loadFolders: () async => const Res({'9': '离线文件夹甲', '8': '离线文件夹乙'}),
            loadComic: (page, [folder]) async =>
                const Res<List<BaseComic>>([], subData: 1),
          ),
        ));
    }

    testWidgets('空库下网络收藏仍有独立可达入口：顶栏 → 抽屉「网络」→ 源列表', (tester) async {
      // 这一条守的是"网络收藏不能只藏在本地夹列表里"：本地库空着的时候，
      // 抽屉里没有任何本地夹，用户必须仍能从这里进到网络收藏。
      await clearAllFolders(tester);
      installOfflineFavoriteSource();

      await launch(tester, expectFolders: false);

      // ## 契约（08 结构改动之后）：本地视图**恒展开**，四段同一条滚动流
      //
      // 抽屉不再是"顶栏点一下才展开"的浮层：本地视图下它就是整页滚动流，
      // 网络源区 → 5 个操作按钮 → 分组 chip 行 → 夹网格从上到下依次排列。
      // 因此原先「抽屉初始收起 / 点顶栏展开 / 找不到『未选择』」三条断言全部
      // 作废（顶栏也不再显示「未选择」，改为显示当前组名）。
      //
      // 这里改守新契约：四段同时可见（hitTestable）且纵向 y 单调递增。
      final networkHeader = find.text('网络');
      expect(networkHeader.hitTestable(), findsOneWidget,
          reason: '本地视图恒展开：网络源区必须直接可见，不用点顶栏展开');
      final actionRow = find.byType(FavoritesActionRow);
      expect(actionRow.hitTestable(), findsOneWidget,
          reason: '操作按钮区必须与网络区同一条流，不能是另一层浮层');
      final strip = find.byType(FavoriteGroupTabStrip);
      expect(strip.hitTestable(), findsOneWidget,
          reason: '分组 chip 行必须在同一条流里可见');
      final emptyState = find.byType(FavoriteGroupEmptyState);
      expect(emptyState.hitTestable(), findsOneWidget,
          reason: '空库时也必须渲染分组 UI 与空分组空态（条件是只看视图，'
              '不再用 folders.isNotEmpty 把整块藏掉）');

      final networkY = tester.getTopLeft(networkHeader).dy;
      final actionY = tester.getTopLeft(actionRow).dy;
      final stripY = tester.getTopLeft(strip).dy;
      final emptyY = tester.getTopLeft(emptyState).dy;
      expect(networkY, lessThan(actionY), reason: '网络区必须在操作区之上');
      expect(actionY, lessThan(stripY), reason: '操作区必须在 chip 行之上');
      expect(stripY, lessThan(emptyY), reason: 'chip 行必须在夹网格/空态之上');

      // 空态给出的可执行入口仍然可点（它现在位于抽屉那条流里，不是内容区）。
      final emptyCreate = find.widgetWithText(FilledButton, '新建收藏夹');
      expect(emptyCreate.hitTestable(), findsOneWidget,
          reason: '空分组空态的新建入口必须真实可点');

      // 顶栏不再承担展开，但必须仍在且显示当前组名（不是「未选择」）。
      final defaultName = service.snapshot
          .groupById(service.snapshot.defaultGroupId)!
          .displayName;
      expect(find.text('未选择'), findsNothing,
          reason: '本地视图恒展开，顶栏不该再显示「未选择」这种未定态措辞');
      expect(find.text(defaultName), findsWidgets,
          reason: '顶栏与 chip 行都要显示当前组名');

      final sourceTile = find.text('平台收藏');
      expect(sourceTile.hitTestable(), findsOneWidget,
          reason: '网络源必须是真实可点条目，不是只在 widget tree 里');

      // 选中网络源 → 内容换成该源的收藏，分组流整体退出。
      //
      // 这里**不能** `pumpAndSettle`：源的文件夹列表在首帧是
      // `CircularProgressIndicator`（永不停止的动画），settle 会一直等下去。
      await tester.tap(sourceTile);
      await tester.pump();
      expect(find.byType(FavoriteGroupPager), findsNothing,
          reason: '选中网络源时分组流必须整体退出');
      await until(tester, () => find.text('离线文件夹甲').evaluate().isNotEmpty,
          reason: '选中源后必须真的载入该源的收藏夹');
      expect(find.text('离线文件夹甲').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实组库：页签来自 SQLite，默认组带星标且夹数量正确', (tester) async {
      await launch(tester);
      final snapshot = service.snapshot;
      final defaultName =
          snapshot.groupById(snapshot.defaultGroupId)!.displayName;
      expect(find.text(defaultName), findsWidgets);
      expect(find.byIcon(Icons.star_rounded), findsWidgets);
      // 两个夹都在默认组（未创建自定义组）。
      expect(folderTile(folderA), findsOneWidget);
      expect(folderTile(folderB), findsOneWidget);
      // 数量来自快照预计算（A 夹 2 本、B 夹 1 本）。
      expect(
        find.descendant(of: folderTile(folderA), matching: find.text('2')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: folderTile(folderB), matching: find.text('1')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实组库：新建分组 → 切到新组 → 空态 → 移入夹 → 重启后仍在新组', (tester) async {
      await launch(tester);
      // 入口改动：点页签条右端按钮 → 长按默认组页签（管理按钮已按用户要求删除）。
      final defaultName = service.snapshot
          .groupById(service.snapshot.defaultGroupId)!
          .displayName;
      await openGroupMenu(tester, defaultName);
      await tester.tap(find.text('新建分组'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '新组 UI');
      // 这一档走的是单字段的名称对话框（`_createGroup` → `showFavoriteGroupNameDialog`），
      // 主按钮是它的 `confirmLabel`「新建」，不是两档弹层里的「新建分组」。
      await tester.tap(find.widgetWithText(FilledButton, '新建'));
      // 页签更新不代表内容已切换，必须看到空态，旧组的卡片也应退出。
      await until(tester, () => find.text('这个分组还没有收藏夹').evaluate().isNotEmpty,
          reason: '新建后应自动切到新组并显示该组的空态');

      // 新组是空的：显示可执行空态，不是"这里什么都没有"。
      expect(find.text('这个分组还没有收藏夹'), findsOneWidget);
      expect(folderTile(folderA).hitTestable(), findsNothing);
      expect(folderTile(folderB).hitTestable(), findsNothing);
      expect(find.widgetWithText(FilledButton, '新建收藏夹'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '移入收藏夹'), findsOneWidget);

      // 移入 A 夹。
      await tester.tap(find.widgetWithText(OutlinedButton, '移入收藏夹'));
      await tester.pumpAndSettle();
      expect(find.text(folderA), findsOneWidget, reason: '选择器必须列出全库夹');
      await tester.tap(find.text(folderA));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确定（1）'));
      await until(tester, () => folderTile(folderA).evaluate().isNotEmpty,
          reason: '移入后 A 夹应出现在当前组');
      await flush(tester, 5);

      // 落库校验：重启服务后归属仍是新组。
      // 固定上下文参数（测试里显式给的），不要在 dispose 之后再去读 service.context
      // ——它随后会被清空。
      final groupId = service.snapshot.groupIdOfFolder(folderA);
      expect(groupId, isNot(service.snapshot.defaultGroupId));
      expect(service.snapshot.groupById(groupId)!.displayName, '新组 UI');
      // 关闭/重开都是真实 IO（要 drain 队列、关 sidecar），必须走 runAsync；
      // 直接在 fake-async 里 await 会挂死（见 [realIo]）。
      await tester.runAsync(() async {
        await service.dispose();
        // "重启"必须仿真成「先复位再 init」：`dispose()` 之后 `init()` 会按
        // `_disposed` 守卫直接报「收藏分组服务已关闭」，不 reset 就永远重开不了。
        await service.debugReset();
        await service.init(
          dataRoots: [rootPath],
          groupRootPath: p.join(rootPath, 'groups'),
          contextIndexDirectory: p.join(rootPath, 'pending-context'),
        );
        await service.ensureReady();
      });
      expect(service.snapshot.groupIdOfFolder(folderA), groupId,
          reason: '移动必须持久完成，重启后归属不变');
      expect(manager.getAllComics(folderA).length, 2, reason: '移动只改归属，夹内漫画不变');
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实组库：复制夹创建独立副本（不覆盖源，重试不造第二份）', (tester) async {
      await launch(tester);
      final newGroupId =
          await realIo(tester, () => service.createGroup('复制目标'));
      await flush(tester, 5);

      final token = LocalFavoriteOperationToken();
      final opId =
          'ui-test-copy-folder-${DateTime.now().microsecondsSinceEpoch}';
      final first = await realIo(
          tester,
          () => service.copyFolder(
                folderA,
                targetGroupId: newGroupId,
                opId: opId,
                token: token,
              ));
      expect(first.reusedExisting, isFalse);
      expect(first.folderName, isNot(folderA), reason: '副本必须有独立夹名');
      expect(first.insertedRows, 2);

      // 同 opId 重试：幂等复用，不产生第二份副本。
      final retry = await realIo(
          tester,
          () => service.copyFolder(
                folderA,
                targetGroupId: newGroupId,
                opId: opId,
              ));
      expect(retry.reusedExisting, isTrue);
      expect(retry.folderName, first.folderName);

      final names = service.snapshot.folders.map((f) => f.folderName).toList();
      expect(names.where((n) => n == first.folderName).length, 1,
          reason: '重试不能造出第二份副本');
      expect(manager.getAllComics(folderA).length, 2, reason: '源夹内容不变');
      expect(service.snapshot.countOf(first.folderName), 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实组库：删当前组阻塞时页面仍可用，失败不谎报成功', (tester) async {
      await launch(tester);
      final groupId = await realIo(tester, () => service.createGroup('待删组'));
      await flush(tester, 5);

      await tester.tap(find.text('待删组').last);
      await flush(tester, 3);
      // 入口改动：长按「待删组」页签 —— 菜单是**针对这一组**的，所以删除项直接
      // 作用于它（不再依赖"先选中当前组再开全局管理菜单"）。
      await openGroupMenu(tester, '待删组');
      await tester.tap(find.text('删除分组'));
      await tester.pumpAndSettle();
      // 删组只走结构写队列，不经过复制操作的 prepared 钩子。
      // 在真实队列前端占位，确保确认弹窗已提交但数据库尚未执行删除。
      late Completer<void> gate;
      await tester.runAsync(() async {
        gate = Completer<void>();
        unawaited(manager.runExclusive(() => gate.future));
      });
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });

      await tester.tap(find.widgetWithText(FilledButton, '删除分组'));
      await flush(tester, 5);

      // 门禁未放行：组还在，界面没有被"已删除"污染。
      expect(service.snapshot.groupById(groupId), isNotNull);
      expect(find.text('待删组'), findsWidgets);

      gate.complete();
      await until(tester, () => service.snapshot.groupById(groupId) == null,
          reason: '放行后删除才真正提交');
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实组库：默认组不能删除（菜单无入口 + 业务拒绝）', (tester) async {
      await launch(tester);
      final defaultName = service.snapshot
          .groupById(service.snapshot.defaultGroupId)!
          .displayName;
      // 选中默认组后长按它开菜单：不应出现「删除分组」。
      await tester.tap(find.text(defaultName).first);
      await flush(tester, 3);
      await openGroupMenu(tester, defaultName);
      expect(find.text('删除分组'), findsNothing, reason: '默认组的删除入口本身就不该出现');

      // 真实队列上的异常也在真实异步环境里接收，避免等待 fake 微任务。
      final id = service.snapshot.defaultGroupId;
      await tester.runAsync(() async {
        await expectLater(service.deleteGroup(id),
            throwsA(isA<LocalFavoriteGroupProtectedException>()));
      });
      expect(service.snapshot.groupById(id), isNotNull);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('空组「移入收藏夹」直接进当前组，不再二次询问目标', (tester) async {
      await launch(tester);
      // 造一个空组并切过去（入口：长按默认组页签 → 「新建分组」）。
      final defaultName = service.snapshot
          .groupById(service.snapshot.defaultGroupId)!
          .displayName;
      await openGroupMenu(tester, defaultName);
      await tester.tap(find.text('新建分组'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '空组移入');
      await tester.tap(find.widgetWithText(FilledButton, '新建'));
      await until(tester, () => find.text('这个分组还没有收藏夹').evaluate().isNotEmpty,
          reason: '新组应为空并显示空态');

      final emptyGroupId = service.snapshot.groups
          .firstWhere((g) => g.displayName == '空组移入')
          .groupId;

      await tester.tap(find.widgetWithText(OutlinedButton, '移入收藏夹'));
      await tester.pumpAndSettle();
      // 选择器只列**其它组**的夹（当前组是空的，列它没有意义）。
      expect(find.text(folderA), findsOneWidget);
      await tester.tap(find.text(folderA));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确定（1）'));
      await until(tester, () => folderTile(folderA).evaluate().isNotEmpty,
          reason: '移入后应直接出现在当前组，中间不应再弹目标组选择器');

      // 没有第二次"选择目标分组"的底部面板。
      expect(find.text('移动「$folderA」到'), findsNothing,
          reason: '「移入收藏夹」入口本身已表达目标，不应二次询问');
      expect(service.snapshot.groupIdOfFolder(folderA), emptyGroupId,
          reason: '夹必须真的落到当前组');
      expect(tester.takeException(), isNull);
    });

    testWidgets('pending 新夹不可见：由数据层过滤，UI 不做第二套筛选', (tester) async {
      // 这条守的是"界面不许自己藏夹"：pending 期间的可见性必须由数据层的
      // `visibleFolderNames` / 快照决定。UI 若自行按名字或状态过滤，就会出现
      // "恢复后夹突然冒出来"或"明明建好了却看不到"。
      await launch(tester);
      final visible = manager.visibleFolderNames;
      expect(visible, contains(folderA));
      expect(visible, contains(folderB));
      // 页面上出现的夹必须与数据层的可见集合一致（不多不少）。
      final shown = service.snapshot.folders.map((f) => f.folderName).toSet();
      expect(shown.difference(visible.toSet()), isEmpty,
          reason: '快照里不能出现数据层认为不可见的夹');
      expect(folderTile(folderA), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('取消时序：prepare 前取消不写；prepare 后拒绝取消并完成', (tester) async {
      await launch(tester);
      final targetGroupId =
          await realIo(tester, () => service.createGroup('取消时序组'));
      await flush(tester, 5);

      var preparedHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase == LocalFavoriteGroupJournalPhase.prepared) preparedHits++;
      });
      addTearDown(() => LocalFavoriteGroupService.debugSetOperationGate(null));

      final cancelledToken = LocalFavoriteOperationToken();
      final cancelledOpId =
          'ui-cancel-before-${DateTime.now().microsecondsSinceEpoch}';
      expect(cancelledToken.cancel(), isTrue);
      // 取消异常由真实 IO 之后抛出：`expectLater` 的监听器挂在用例的 fake Zone
      // 上，异常要经 fake 微任务才送达，而用例此时已经没有任何 pump —— 会挂死。
      // 改成在 runAsync 里捕获同一个异常再断言类型（断言强度不变）。
      Object? cancelFailure;
      await tester.runAsync(() async {
        try {
          await service.copyFolder(
            folderA,
            targetGroupId: targetGroupId,
            opId: cancelledOpId,
            token: cancelledToken,
          );
        } catch (error) {
          cancelFailure = error;
        }
      });
      expect(cancelFailure, isA<LocalFavoriteGroupCancelledException>(),
          reason: 'prepare 前取消必须抛出取消异常');
      expect(preparedHits, 0, reason: 'prepare 前取消不能进入 prepared gate');
      final journalDb = sql.sqlite3.open(
        service.context!.sidecarPath,
        mode: sql.OpenMode.readOnly,
      );
      try {
        expect(
          journalDb.select(
              'SELECT op_id FROM group_ops WHERE op_id = ?', [cancelledOpId]),
          isEmpty,
          reason: 'prepare 前取消不能创建 durable journal',
        );
      } finally {
        journalDb.dispose();
      }
      expect(
          service.snapshot.folders
              .where((folder) => folder.groupId == targetGroupId),
          isEmpty,
          reason: 'prepare 前取消不能在组快照中留下副本');
      expect(
          manager.legacyFolderNamesAt(0).where((name) => name.contains('（副本')),
          isEmpty,
          reason: 'prepare 前取消不能创建 legacy SQLite 副本表');

      // 两个门禁和复制操作都要在真实 Zone 中创建，等待期间不会推进 fake 微任务。
      await tester.runAsync(() async {
        final prepared = Completer<void>.sync();
        final release = Completer<void>.sync();
        LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
          if (phase != LocalFavoriteGroupJournalPhase.prepared) return;
          if (!prepared.isCompleted) prepared.complete();
          await release.future;
        });
        final committedToken = LocalFavoriteOperationToken();
        final committedOpId =
            'ui-cancel-after-${DateTime.now().microsecondsSinceEpoch}';
        try {
          final pending = service.copyFolder(
            folderA,
            targetGroupId: targetGroupId,
            opId: committedOpId,
            token: committedToken,
          );
          await prepared.future.timeout(const Duration(seconds: 30));
          expect(committedToken.canCancel, isFalse,
              reason: 'durable prepare 后 token 必须转为不可取消');
          expect(committedToken.cancel(), isFalse,
              reason: 'prepare 后取消不能中断持久操作');
          release.complete();
          final result = await pending;
          expect(result.reusedExisting, isFalse);
          expect(service.snapshot.countOf(result.folderName), 2);
          expect(service.snapshot.groupIdOfFolder(result.folderName),
              targetGroupId);
        } finally {
          if (!release.isCompleted) release.complete();
          LocalFavoriteGroupService.debugSetOperationGate(null);
        }
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('重试语义：同 opId 失败后重试不多造副本，且源夹与目标组都正确', (tester) async {
      await launch(tester);
      final targetGroupId =
          await realIo(tester, () => service.createGroup('重试组'));
      await flush(tester, 5);

      final opId = 'ui-retry-${DateTime.now().microsecondsSinceEpoch}';
      // 第一次：目标组存在 → 成功。
      final first = await realIo(
          tester,
          () => service.copyFolder(folderB,
              targetGroupId: targetGroupId, opId: opId));
      expect(first.reusedExisting, isFalse);
      final copiedName = first.folderName;

      // 第二次：同一 opId（模拟用户"重试"按钮）→ 幂等，不产生第二份。
      final again = await realIo(
          tester,
          () => service.copyFolder(folderB,
              targetGroupId: targetGroupId, opId: opId));
      expect(again.reusedExisting, isTrue);
      expect(again.folderName, copiedName);
      final all = service.snapshot.folders.map((f) => f.folderName).toList();
      expect(all.where((n) => n == copiedName).length, 1);

      // 目标组里能看到副本，且条目数与源一致。
      expect(service.snapshot.groupIdOfFolder(copiedName), targetGroupId);
      expect(service.snapshot.countOf(copiedName), 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('组管理入口在大字号与窄屏下仍可达且不溢出', (tester) async {
      // 320 dp + 2 倍字号：组页签条必须仍可点，**长按页签**必须仍能出菜单
      // （页签条右端的管理按钮已删除，长按是唯一组管理入口）。
      _size(tester, const Size(320, 640));
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: const Scaffold(body: MainFavoritesPage()),
      ));
      await until(tester,
          () => find.byType(FavoriteGroupTabStrip).evaluate().isNotEmpty,
          reason: '大字号下组页签条仍要出现');
      expect(tester.takeException(), isNull,
          reason: '320dp/2x 下不允许 RenderFlex overflow');

      expect(find.byTooltip('分组管理'), findsNothing, reason: '页签条右端的管理按钮必须已经删除');
      final defaultName = service.snapshot
          .groupById(service.snapshot.defaultGroupId)!
          .displayName;
      // 大字号下页签仍是 42 dp 高、宽度按文字撑开，可点区域由
      // `FavoriteGroupTabStrip.minTabWidth`(48) 保底 —— 这里顺带守住"不小于 44"。
      final tab = find.descendant(
        of: find.byType(FavoriteGroupTabStrip),
        matching: find.text(defaultName),
      );
      expect(tab, findsOneWidget);
      // `.first` = **最近**的那个 `AnimatedContainer`，也就是页签自己的那一层；
      // 全页还有 `_buildGroupFlow` 那个管高度过渡的 AnimatedContainer，不加
      // 限定会命中两个而 `getSize` 抛 `Bad state: Too many elements`。
      expect(
          tester
              .getSize(find
                  .ancestor(of: tab, matching: find.byType(AnimatedContainer))
                  .first)
              .width,
          greaterThanOrEqualTo(44));
      await openGroupMenu(tester, defaultName);
      expect(find.text('新建分组'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    /// 走真实的「复制到分组」用户路径，把 [sourceFolder] 复制到 [targetName] 组。
    ///
    /// ## 218 起的新契约：就地选目标（pick 模式），不弹底部选择器
    ///
    /// 夹菜单的「复制到分组」现在会让分组栏进入 `pick` 模式并预选该夹，底栏变成
    /// 「✕ 点上方分组选择目标 ＋ 确定」。于是这个 helper 有两点与旧版不同：
    ///
    /// 1. **不能用 `pumpAndSettle`**：pick 态跑的是**永续**呼吸动画
    ///    （`repeat(reverse: true)`，永远到不了静止），settle 会空转到超时。
    ///    与 192 那条「移动 → 就地选目标」用例同一口径，改固定时长 `pump`。
    /// 2. **选好目标后要点「确定」**才真正执行复制。确认按钮是 `FilledButton`，
    ///    文案取 `_PickAction.copy.verb` = 「复制」（见 `favorite_group_pager.dart`
    ///    的 `_buildPickBar`）。
    ///
    /// [pumpAfterTarget] 控制"点完确认后是否再 pump 一帧"：`false` 用于验证
    /// "操作在进度 route 首帧 build 之前就被拒绝"那条用例。
    Future<void> openCopyToTarget(
      WidgetTester tester,
      String targetName, {
      String? sourceFolder,
      bool pumpAfterTarget = true,
    }) async {
      final folder = sourceFolder == null
          ? find.byType(FavoriteGroupFolderTile).first
          : folderTile(sourceFolder);
      // 长按是唯一菜单入口（⋮ 已移除），helper 里已断过"卡片可点"。
      await openFolderMenu(tester, folder);
      final copyAction = find.text('复制到分组');
      expect(copyAction.hitTestable(), findsOneWidget);
      await tester.tap(copyAction);
      // pick 态有永续呼吸动画 ⇒ 禁用 `pumpAndSettle`（原因见上面的方法注释）。
      await tester.pump(const Duration(milliseconds: 300));

      final target = find.text(targetName).last;
      expect(target.hitTestable(), findsOneWidget, reason: '目标组选择项必须实际可点');
      await tester.tap(target);
      await tester.pump(const Duration(milliseconds: 300));

      // 新契约：点目标只是"选中目标"，还要点底栏确认才执行（以前是选完即复制）。
      final confirm = find.widgetWithText(FilledButton, '复制');
      expect(confirm, findsOneWidget,
          reason: 'pick 态底栏必须有确认按钮（文案 = `_PickAction.copy.verb`）');
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull,
          reason: '选好目标后确认按钮必须可用（未选目标 / 选原分组时它是禁用的）');
      await tester.tap(confirm);
      if (pumpAfterTarget) await tester.pump();
    }

    Future<void> dragReorderItem(
      WidgetTester tester,
      Finder item,
      Finder target,
    ) async {
      final gesture = await tester.startGesture(tester.getCenter(item));
      await tester.pump(const Duration(milliseconds: 200));
      await gesture.moveTo(tester.getCenter(target));
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.up();
      await tester.pumpAndSettle();
    }

    testWidgets('分组排序页系统返回仍保存拖动顺序', (tester) async {
      await realIo(tester, () => service.createGroup('系统返回排序组'));
      await launch(tester);
      final before =
          service.snapshot.groups.map((group) => group.groupId).toList();
      // 入口改动：长按某个组页签开菜单（右端按钮已删除）。
      final firstName = service.snapshot.groups.first.displayName;
      final secondName = service.snapshot.groups[1].displayName;

      await openGroupMenu(tester, firstName);
      await tester.tap(find.text('分组排序'));
      await tester.pumpAndSettle();
      await dragReorderItem(
        tester,
        find.text(firstName).last,
        find.text(secondName).last,
      );
      await tester.binding.handlePopRoute();
      await until(
          tester,
          () =>
              service.snapshot.groups
                  .map((group) => group.groupId)
                  .toList()
                  .join(',') !=
              before.join(','),
          reason: '系统返回必须把拖动后的 groupId 顺序交回并持久化');
      expect(tester.takeException(), isNull);
    });

    testWidgets('夹排序页系统返回仍保存拖动顺序', (tester) async {
      await launch(tester);
      final defaultGroupId = service.snapshot.defaultGroupId;
      final before = service.snapshot
          .foldersOf(defaultGroupId)
          .map((folder) => folder.folderName)
          .toList();
      expect(before, hasLength(greaterThanOrEqualTo(2)));

      // 入口改动：长按默认组页签开菜单；组内排序项现在叫「在组内排序收藏夹」
      // （菜单已经"具体到某个组"，不再需要括号里标注「当前分组」）。
      final defaultName =
          service.snapshot.groupById(defaultGroupId)!.displayName;
      await openGroupMenu(tester, defaultName);
      await tester.tap(find.text('在组内排序收藏夹'));
      await tester.pumpAndSettle();
      await dragReorderItem(
        tester,
        find.text(before[0]).last,
        find.text(before[1]).last,
      );
      await tester.binding.handlePopRoute();
      await until(
          tester,
          () =>
              service.snapshot
                  .foldersOf(defaultGroupId)
                  .map((folder) => folder.folderName)
                  .toList()
                  .join(',') !=
              before.join(','),
          reason: '系统返回必须把拖动后的收藏夹顺序交回并持久化');
      expect(tester.takeException(), isNull);
    });

    testWidgets('130 长列表：从网络源上滑展开，从本地夹上滑翻页', (tester) async {
      // 两倍像素密度下，16 物理像素对应 8 逻辑像素。每次移动 3dp，
      // 避免一次大跳同时跨过设备阈值和 Flutter 的默认阈值。
      tester.view.gestureSettings =
          const ui.GestureSettings(physicalTouchSlop: 16);
      installOfflineFavoriteSource();
      // 两列显示三行，另有一个源只有展开后才能点到。
      for (var i = 2; i <= 7; i++) {
        final key = 'offline-source-$i';
        ComicSource.sources.add(ComicSource.named(
          key: key,
          name: '离线源$i',
          favoriteData: FavoriteData(
            key: key,
            title: '离线源$i',
            loadComic: (page, [folder]) async => const Res([]),
          ),
          requiresLogin: false,
        ));
      }
      await realIo(tester, () async {
        for (var i = 0; i < 26; i++) {
          await service.createFolder('长列表夹 $i');
        }
      });
      _size(tester, const Size(360, 680));
      // 留出主导航标题的空间，从默认行向上滑动时手指仍在屏幕内。
      await tester.pumpWidget(_host(const Padding(
        padding: EdgeInsets.only(top: 56),
        child: MainFavoritesPage(),
      )));
      await until(tester,
          () => find.byType(FavoriteGroupFolderTile).evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      final tile = find.text('离线源6');
      expect(find.text('离线源7').hitTestable(), findsNothing);
      expect(tile.hitTestable(), findsOneWidget);
      final sources = find.byType(NetworkSourcesReorderList);
      final outer =
          find.ancestor(of: tile, matching: find.byType(CustomScrollView));
      // 展开时切换外层 physics 会替换 ScrollPosition，始终读当前控制器。
      final controller = tester.widget<CustomScrollView>(outer).controller!;
      expect(controller.position.maxScrollExtent, greaterThan(60));
      expect(controller.offset, 0);
      expect(MediaQuery.gestureSettingsOf(tester.element(tile)).touchSlop, 8);
      final height = tester.getSize(sources).height;
      Future<void> move(TestGesture finger, double dy, int frames) async {
        for (var i = 0; i < frames; i++) {
          await finger.moveBy(Offset(0, dy));
          await tester.pump(const Duration(milliseconds: 16));
        }
      }

      final drag = await tester.startGesture(tester.getCenter(tile));
      await move(drag, -3, 5);
      expect(tester.getSize(sources).height, greaterThan(height),
          reason: '上滑 15dp 应已跟手，不能让可滚动的外层列表抢先接管');
      await move(drag, -3, 30);
      await drag.up();
      await tester.pumpAndSettle();
      expect(find.text('收起').hitTestable(), findsOneWidget);
      expect(find.text('离线源7').hitTestable(), findsOneWidget);
      expect(controller.offset, 0);
      await tester.tap(find.text('收起'));
      await tester.pumpAndSettle();
      expect(tester.getSize(sources).height, height);

      // 橙框下方的收藏夹仍可正常向上翻页，网络区不应接管。
      final firstFolder = find.byType(FavoriteGroupFolderTile).hitTestable().first;
      final up = await tester.startGesture(tester.getCenter(firstFolder));
      await move(up, -3, 16);
      expect(controller.offset, greaterThan(0), reason: '从本地夹上滑仍可滚动整页');
      await up.up();
      await tester.pumpAndSettle();

      final header = find.descendant(
        of: find.byKey(const ValueKey('network-sources-pull-header')),
        matching: find.text(service.snapshot
            .groupById(service.snapshot.defaultGroupId)!
            .displayName),
      );
      final offset = controller.offset;
      expect(offset, greaterThan(0));
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(controller.offset, offset, reason: '点按默认行不应滚回页首');
      expect(
          tester.widget<NetworkSourcesReorderList>(sources).expanded, isFalse);
      final headerDrag = await tester.startGesture(tester.getCenter(header));
      await move(headerDrag, -3, 21);
      await headerDrag.up();
      await tester.pumpAndSettle();
      expect(controller.offset, 0, reason: '从默认行上滑展开时才回到网络区');
      expect(find.text('收起').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('分组 chip 点击收起网络源展开态并同时切组', (tester) async {
      // 展开时本地分组页签保持可见，点击另一组应同时收起来源区并切组。
      installOfflineFavoriteSource();
      final targetGroupId =
          await realIo(tester, () => service.createGroup('展开态切组目标'));
      await launch(tester);
      final targetName =
          service.snapshot.groupById(targetGroupId)!.displayName;

      // 离线源提供真实的列表和展开入口。
      final fab = find.byKey(networkSourcesToggleFabKey);
      expect(fab, findsOneWidget, reason: '收藏页必须有网络源展开按钮');
      await tester.tap(fab);
      // 等抽屉动画 + `ReorderableBuilder` 首帧登记（不能用 pumpAndSettle：
      // 组快照未就绪时的加载指示器会让它一直等）。
      await tester.pump();
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final sources = find.byType(NetworkSourcesReorderList);
      bool expanded() => tester.widget<NetworkSourcesReorderList>(sources).expanded;
      expect(expanded(), isTrue, reason: '点按钮后必须铺满网络源列表');
      expect(find.byType(FavoritesActionRow), findsOneWidget);
      expect(find.byType(FavoriteGroupTabStrip), findsOneWidget);

      final tab = find.descendant(
        of: find.byType(FavoriteGroupTabStrip),
        matching: find.text(targetName),
      );
      // 130：只有操作区整行接收上滑，不能把分组页签也算进去。
      await tester.drag(tab, const Offset(0, -160));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(expanded(), isTrue, reason: '在页签上滑不应收起网络源');
      expect(tab.hitTestable(), findsOneWidget, reason: '展开时目标组页签必须可点');
      await tester.tap(tab);
      await tester.pump();
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      // 目标组是空组 ⇒ 空态出现，说明真的切过去了（顶栏组名也会变）。
      expect(find.byType(FavoriteGroupEmptyState), findsOneWidget,
          reason: '点 chip 必须真的切到目标组（空组显示空态）');
      expect(expanded(), isFalse, reason: '切组后必须同时收起来源区');
      expect(tester.takeException(), isNull);
    });

    testWidgets('名称对话框退场时二次确认只关闭一层且不早释控制器', (tester) async {
      await launch(tester);
      // 入口改动：长按默认组页签开菜单（右端按钮已删除）。
      final defaultName = service.snapshot
          .groupById(service.snapshot.defaultGroupId)!
          .displayName;
      await openGroupMenu(tester, defaultName);
      await tester.tap(find.text('新建分组'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '取消退场检查');
      final confirm = find.widgetWithText(FilledButton, '新建');
      await tester.tap(confirm);
      await tester.tap(confirm);
      await tester.pump();
      expect(tester.takeException(), isNull,
          reason: '名称弹窗退场期间二次确认不能重复 pop 底层路由');
      await until(
        tester,
        () =>
            service.snapshot.groups
                .where((group) => group.displayName == '取消退场检查')
                .length ==
            1,
      );
      expect(find.byType(MainFavoritesPage), findsOneWidget,
          reason: '连续确认最多关闭名称弹窗，不应弹出收藏页面');
      // 上面的 `until(group 落库)` 在数据侧可能**立即为真** ⇒ 它一次都不 pump
      // （`until` 的循环是 `for (i < n && !ready()) tick();`，谓词一进循环就真
      // 则零帧推进）。此时对话框还停在退场动画里、`TextField` 仍在树上，下面的
      // `findsNothing` 会假红 —— 这不是产品缺陷（上面那条
      // `MainFavoritesPage` 断言已证明 `_dismissed` 守卫有效、没有多关一层）。
      // 补一次 settle 让退场落定，再断"文本框真的没了"。
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('prepared 后可关闭进度层继续后台复制并反馈真实结果', (tester) async {
      final targetGroupId =
          await realIo(tester, () => service.createGroup('后台复制目标'));
      final prepared = Completer<String>.sync();
      final release = Completer<void>.sync();
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase != LocalFavoriteGroupJournalPhase.prepared) return;
        if (!prepared.isCompleted) prepared.complete(opId);
        await release.future;
      });
      addTearDown(() => LocalFavoriteGroupService.debugSetOperationGate(null));

      await launch(tester);
      await openCopyToTarget(tester, '后台复制目标');
      await tester.runAsync(() => prepared.future);
      await until(tester, () => find.text('继续在后台').evaluate().isNotEmpty,
          reason: '真实 prepared gate 命中后必须显示可用的后台继续动作');
      expect(await tester.runAsync(() => prepared.future), isNotEmpty);

      await tester.tap(find.text('继续在后台'));
      await tester.pumpAndSettle();
      expect(find.byType(FavoriteGroupProgressDialog), findsNothing);
      expect(find.textContaining('已复制到「后台复制目标」'), findsNothing,
          reason: '进度层关闭不能抢先谎报持久化成功');
      // busy 的新可观测信号：长按**不弹菜单**（tile 的 `onLongPressStart` 在
      // `busy` 时被摘掉）。⋮ 删除后不再有 `IconButton.onPressed` 可断。
      //
      // 这里不直接用 `openFolderMenu`：本用例要断的是"**没有**弹出"，所以
      // 手势与等待都写开，避免 helper 名字（open…）让人误读成"应当弹出来"。
      final busyTile = folderTile(folderA);
      await tester.ensureVisible(busyTile);
      await tester.pump();
      await tester.longPress(busyTile);
      await tester.pumpAndSettle();
      expect(find.text('多选'), findsNothing,
          reason: '后台 copy Future 未完成时必须阻止再次发起同夹操作（菜单不该弹出）');
      expect(find.text('移动到分组'), findsNothing, reason: '菜单整体不该出现：其它菜单项也不能有');

      release.complete();
      await until(
          tester,
          () =>
              service.snapshot.folders
                  .where((folder) =>
                      folder.groupId == targetGroupId &&
                      folder.folderName != folderA)
                  .length ==
              1);
      final copied = service.snapshot.folders.singleWhere((folder) =>
          folder.groupId == targetGroupId && folder.folderName != folderA);
      expect(manager.getAllComics(copied.folderName), hasLength(2));
      await until(tester,
          () => find.textContaining('已复制到「后台复制目标」').evaluate().isNotEmpty);
      expect(manager.getAllComics(folderA), hasLength(2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('copy 在首帧前快速拒绝会移除自身进度 route 并释放 busy', (tester) async {
      const emptyFolder = '首帧前拒绝源夹';
      final targetGroupId =
          await realIo(tester, () => service.createGroup('首帧拒绝目标'));
      await realIo(tester, () => service.createFolder(emptyFolder));
      await flush(tester, 5);
      await launch(tester);

      await openCopyToTarget(
        tester,
        '首帧拒绝目标',
        sourceFolder: emptyFolder,
        pumpAfterTarget: false,
      );
      await tester.runAsync(() => manager.settleQueue());
      await tester.pump();
      await until(
          tester,
          () =>
              find.textContaining('复制「$emptyFolder」失败').evaluate().isNotEmpty);

      expect(find.byType(FavoriteGroupProgressDialog, skipOffstage: false),
          findsNothing,
          reason: '操作在进度 route 首次 build 前拒绝时不能留下挂层');
      final abandon = find.widgetWithText(TextButton, '放弃');
      expect(abandon.hitTestable(), findsOneWidget);
      await tester.tap(abandon);
      await tester.pumpAndSettle();
      expect(
          service.snapshot.folders
              .where((folder) => folder.groupId == targetGroupId),
          isEmpty);
      // busy 已释放的新信号：长按能真的弹出菜单（旧的 ⋮ 已删除）。
      // 用首项「多选」判定：它恒在（「移动到分组」要 groups.length > 1 才渲染）。
      await openFolderMenu(tester, folderTile(emptyFolder));
      expect(find.text('多选'), findsOneWidget,
          reason: '快速失败后结构 busy 必须已经释放，长按应能弹菜单');
      await dismissFolderMenu(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('copy 结束时被覆盖的 progress route 只移除自身', (tester) async {
      final targetGroupId =
          await realIo(tester, () => service.createGroup('覆盖路由复制目标'));
      final prepared = Completer<void>.sync();
      final release = Completer<void>.sync();
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase != LocalFavoriteGroupJournalPhase.prepared) return;
        if (!prepared.isCompleted) prepared.complete();
        await release.future;
      });
      addTearDown(() {
        if (!release.isCompleted) release.complete();
        LocalFavoriteGroupService.debugSetOperationGate(null);
      });

      await launch(tester);
      await openCopyToTarget(tester, '覆盖路由复制目标', sourceFolder: folderA);
      await tester.runAsync(() => prepared.future);
      await until(tester,
          () => find.byType(FavoriteGroupProgressDialog).evaluate().isNotEmpty);

      final pageContext = tester.element(find.byType(MainFavoritesPage));
      unawaited(Navigator.of(pageContext).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('保持覆盖路由')),
        ),
      ));
      await tester.pumpAndSettle();
      release.complete();
      await until(
          tester,
          () => service.snapshot.folders.any((folder) =>
              folder.groupId == targetGroupId && folder.folderName != folderA));
      await until(
        tester,
        () => find
            .byType(FavoriteGroupProgressDialog, skipOffstage: false)
            .evaluate()
            .isEmpty,
        reason: '复制完成必须真正移除被覆盖的进度 route，不能只让它 offstage',
      );
      expect(find.text('保持覆盖路由'), findsOneWidget,
          reason: '关闭被覆盖的 progress route 不能 pop 顶层业务路由');

      Navigator.of(tester.element(find.text('保持覆盖路由'))).pop();
      await tester.pumpAndSettle();
      // 复制成功后页面已切到目标组，源夹不在当前组页；busy 是**页面级**状态
      // （`structureBusy: _groupStructureBusy` 传给整个 pager），所以断当前可见
      // 的任一夹即可，不能假定源夹还在。
      //
      // ## busy 释放的判定改成长按（⋮ 已删除，没有 `IconButton.onPressed` 可断）
      //
      // 保留原来的**轮询意图**：先等页面把切组翻页动画走完，再循环"长按当前
      // 任一可见卡片 → 菜单是否弹出"。busy 期间长按不弹菜单，条件为 false 继续
      // 等；busy 释放后第一次成功就关掉菜单并置 true。
      //
      // 这里**不能**把"长按 → 看菜单"塞进 `until` 的 `bool Function()`：它要求
      // 同步谓词，而长按是异步手势。所以自己写同构的轮询循环（同样 300 次、
      // 同样用 `flush` 推进 fake 时钟），语义与原 `until` 完全一致。
      //
      // 关闭菜单用「点空白处」而不是 `Navigator.pop`：菜单路由由 `showMenu`
      // 自己持有，点外面是它最真实、也最不会 pop 错层的退出路径。
      Future<bool> menuOpensOnAnyTile() async {
        final tiles = find.byType(FavoriteGroupFolderTile);
        if (tiles.evaluate().isEmpty) return false;
        final tile = tiles.first;
        // 卡片可能在滚动视口外：先滚进来，否则长按落在屏幕外不生效。
        await tester.ensureVisible(tile);
        await tester.pump();
        await tester.longPress(tile);
        await tester.pump();
        if (find.text('多选').evaluate().isEmpty) return false;
        // 弹出来了：关掉菜单再返回，避免它挡住后续断言与 teardown。
        await dismissFolderMenu(tester);
        return true;
      }

      // 先让 `_selectGroup` 的 260ms 翻页动画走完，否则会拿到上一组正在销毁
      // 的卡片。用有界的 flush 循环，不用 `pumpAndSettle`：SnackBar 之类的
      // 常驻动画会让 settle 一直等下去。
      await flush(tester, 30);
      var menuFreed = false;
      for (var i = 0; i < 300 && !menuFreed; i++) {
        menuFreed = await menuOpensOnAnyTile();
        if (!menuFreed) await flush(tester);
      }
      expect(menuFreed, isTrue, reason: 'copy Future 结束后 busy 必须释放（长按应能弹菜单）');
      expect(find.byType(FavoriteGroupProgressDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实 prepared 失败后点击重试复用 opId 与夹名，SQLite 只有一份副本', (tester) async {
      final targetGroupId =
          await realIo(tester, () => service.createGroup('重试目标'));
      final operationIds = <String>[];
      var injected = false;
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase != LocalFavoriteGroupJournalPhase.prepared) return;
        operationIds.add(opId);
        if (!injected) {
          injected = true;
          throw StateError('注入 prepared 后失败');
        }
      });
      addTearDown(() => LocalFavoriteGroupService.debugSetOperationGate(null));

      await launch(tester);
      await openCopyToTarget(tester, '重试目标');
      // ## 为什么把「重试」限定到 AlertDialog
      //
      // 屏上可能**同时有两个**「重试」：
      // 1. `favorite_group_pager.dart` 的 loadIssue 面板 —— `FilledButton.icon`
      //    （label 是 `Text('重试')`，且不在任何 `AlertDialog` 里）；
      // 2. `main_favorites_page.dart` 的 `_askRetryCopy()` ——
      //    `AlertDialog(title: '复制「…」未完成')` 里的 `FilledButton('重试')`。
      //
      // 裸 `find.widgetWithText(FilledButton, '重试')` 会命中 2 个，`tap()` 直接抛
      // `ambiguously found multiple matching widgets`，retry 流程根本没被执行
      // （历史遗留红）。所以这里按**容器**限定到 `AlertDialog`，不要用
      // `.first`/`.last` —— 那只是把歧义藏起来，下次还会踩。
      //
      // 额外用「放弃」锚定弹窗：它是 `_askRetryCopy` 独有的按钮（全库仅此一处）。
      // 不直接拿 `find.byType(AlertDialog)` 当容器，是因为**进度层**
      // （`FavoriteGroupProgressDialog`）内层也是一个 `AlertDialog`
      // （`favorite_group_actions.dart` L397），退场期间两者可能同时挂在树上；
      // 锚定「放弃」才能唯一确定"这就是继续同一操作的那个弹窗"。
      Finder askRetryCopyDialog() => find.ancestor(
            of: find.widgetWithText(TextButton, '放弃'),
            matching: find.byType(AlertDialog),
          );
      final retryInDialog = find.descendant(
        of: askRetryCopyDialog(),
        matching: find.widgetWithText(FilledButton, '重试'),
      );
      await until(
          tester,
          () =>
              askRetryCopyDialog().evaluate().isNotEmpty &&
              retryInDialog.evaluate().isNotEmpty,
          reason: 'prepared 写入失败必须由 _askRetryCopy 弹窗显示可点击重试');
      expect(injected, isTrue, reason: '失败必须来自真实 prepared phase gate');
      expect(operationIds, hasLength(1));

      // 弹窗内「重试」必须唯一，且不与该弹窗里的其它按钮混淆。
      expect(retryInDialog, findsOneWidget,
          reason: '重试按钮必须唯一落在 _askRetryCopy 的 AlertDialog 内');
      await tester.tap(retryInDialog);
      await until(
          tester,
          () =>
              service.snapshot.folders
                  .where((folder) =>
                      folder.groupId == targetGroupId &&
                      folder.folderName != folderA)
                  .length ==
              1,
          reason: '点击重试后必须恢复原 prepared 操作并提交到 SQLite');
      final copies = service.snapshot.folders
          .where((folder) =>
              folder.groupId == targetGroupId && folder.folderName != folderA)
          .toList();
      expect(copies, hasLength(1), reason: '同一 opId 重试不能分配第二个夹名');
      final physicalCopies = manager
          .legacyFolderNamesAt(0)
          .where((name) => name.startsWith('$folderA（副本'))
          .toList();
      expect(physicalCopies, hasLength(1),
          reason: '真实 legacy SQLite 中只能有一个固定副本名的物理夹表');
      expect(operationIds.toSet(), hasLength(1), reason: '真实重试必须复用同一 opId');
      expect(manager.getAllComics(copies.single.folderName), hasLength(2));
      expect(manager.getAllComics(folderA), hasLength(2));
      await until(tester,
          () => find.textContaining('已复制到「重试目标」').evaluate().isNotEmpty);
      expect(tester.takeException(), isNull);
    });
  });
}
