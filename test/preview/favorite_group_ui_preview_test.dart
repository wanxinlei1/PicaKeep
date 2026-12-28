// 收藏页「分组 UI 改版」的真实组件 PNG 预览生成器。
//
// 目的：在不改 lib、不跑真机的前提下，把「现状空态」和两个候选方案按手机宽度
// 渲染成 PNG，让用户直接看图当面调细节。
//
// 生成命令（未传开关时本测试第一行就 return，不产出任何文件）：
//
//   flutter test test/preview/favorite_group_ui_preview_test.dart `
//     --dart-define=FAVORITE_GROUP_PREVIEW=true `
//     --plain-name "renders favorite group ui previews"
//
// 输出：build/favorite-group-ui-preview/preview-{A,B,C,D}-*.png
//
// ## 哪些是真实组件，哪些是测试容器
//
// 真实：`FavoriteGroupTabStrip`、`FavoriteGroupFolderTile`、
// `FavoriteGroupEmptyState`、`FavoritesActionRow` / `FavoritesActionItem`、
// 项目默认主题（`ColorScheme.fromSeed(seedColor: Colors.blue)`，与
// main.dart 里 settings 未指定时的 `_getSeedColor()` 一致）。
//
// 复刻：网络源那一行在收藏页里是私有类 `_NetworkSourceTile`
// （main_favorites_page.dart:2173），测试无法引用，这里按它的实现逐项复刻
// 了 `_NetworkSourceRow`，仅用于"顶部这块保持不动"的对照背景。
//
// 因此本篇是**真实组件渲染的预览**，不是真机截图，也不构成业务验收。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/favorites/favorite_group_folder_tile.dart';
import 'package:picakeep/pages/favorites/favorite_group_tab_strip.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';

/// 出图开关。必须写成 const：`bool.fromEnvironment` 只有在常量上下文里才读得到
/// `--dart-define`，普通 `final` 会恒为 false、永远不出图。
const bool _previewEnabled = bool.fromEnvironment('FAVORITE_GROUP_PREVIEW');

/// 可选中文字体覆盖（其他机器没有微软雅黑时用）。
const String _cjkFontOverride =
    String.fromEnvironment('FAVORITE_GROUP_PREVIEW_FONT');

/// 画布逻辑宽（手机宽）。导出倍率 2，所以 PNG 宽 780。
const double _canvasWidth = 390;

/// 画布最小逻辑高。现状图用它撑出"下面全空"的观感，其余场景不足时也补到这么高，
/// 四张图并排看起来高度一致、便于比较。
const double _canvasHeight = 700;

/// 导出倍率：每个逻辑像素 2×2 物理像素。
const double _pixelRatio = 2;

const String _outputDir = 'build/favorite-group-ui-preview';

/// 与 main.dart 的默认主题一致：未指定主题色时 seed 就是 `Colors.blue`。
///
/// `visualDensity` 显式钉成 standard：`flutter_test` 跑在桌面目标下，
/// `ThemeData` 的密度会退回 `compact`（-2），图标按钮会被压小，
/// 出图就不再代表手机上的真实疏密。
final ThemeData _previewTheme = ThemeData(
  colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
  useMaterial3: true,
  fontFamily: 'PreviewCjk',
  visualDensity: VisualDensity.standard,
);

/// 分组样例。刻意包含默认组、空组和超长组名：
/// - 默认组要能看到星标与"不可删"的视觉区别；
/// - 空组用来验证 chip 上 0 的角标；
/// - 超长组名验证 chip 内的省略号不会把页签条拉成整屏宽。
const List<FavoriteGroupTab> _groupTabs = <FavoriteGroupTab>[
  // 默认组的初始显示名就是 localFavoriteDefaultGroupName（'默认'），可改名。
  FavoriteGroupTab(
    groupId: 'g-default',
    label: '默认',
    isDefault: true,
    folderCount: 7,
  ),
  FavoriteGroupTab(groupId: 'g-jm', label: '禁漫', folderCount: 6),
  FavoriteGroupTab(groupId: 'g-eh', label: 'E-Hentai', folderCount: 3),
  FavoriteGroupTab(groupId: 'g-pixiv', label: 'Pixiv', folderCount: 0),
  FavoriteGroupTab(
    groupId: 'g-long',
    label: '这是一个特别长的分组名字用来验证省略号',
    folderCount: 2,
  ),
];

/// 网络源顺序照用户原话里的排列。
const List<String> _networkSourceLabels = <String>[
  'Picacg',
  'E-Hentai',
  '禁漫',
  'Nhentai',
  'Pixiv',
  'Komiic',
];

/// 双列网格的样例夹：7 个，最后一个故意超长，用来观察省略号落点。
const List<String> _gridFolderNames = <String>[
  '全部收藏',
  '单行本',
  '同人志',
  'Cosplay',
  'Pixiv 插画',
  '已下载',
  'Nhentai 收藏 · 单行本与同人志合集（2024 归档）',
];

const List<int> _gridFolderCounts = <int>[42, 18, 7, 3, 126, 9, 1];

/// 单列对照用的夹：只取 4 个，否则导出图会高到看不清整屏对比。
/// 保留超长夹名，用来和双列里被截断的同一串字直接比。
const List<String> _listFolderNames = <String>[
  '全部收藏',
  '单行本',
  'Nhentai 收藏 · 单行本与同人志合集（2024 归档）',
  'Pixiv 插画',
];

const List<int> _listFolderCounts = <int>[42, 18, 1, 126];

void main() {
  testWidgets('renders favorite group ui previews', (tester) async {
    if (!_previewEnabled) {
      // 没传 --dart-define=FAVORITE_GROUP_PREVIEW=true：直接返回。
      // 因此普通 `flutter test` 不会写 build 目录，也不会因为缺字体而失败。
      return;
    }

    // 视口给足高度：场景 C 的单列布局比 700 高，Center 传下去的 maxHeight
    // 不够会直接 overflow。宽固定 390，导出只看 RepaintBoundary 的内容高度。
    tester.view.physicalSize = const Size(_canvasWidth, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // 字体、图片导出、写文件都是真异步，必须脱离 widget test 的 fakeAsync。
    await tester.runAsync(_loadPreviewFonts);

    final scenarios = <_PreviewScenario>[
      const _PreviewScenario(
        fileName: 'preview-A-current.png',
        builder: _buildCurrentDrawer,
      ),
      const _PreviewScenario(
        fileName: 'preview-B-proposal.png',
        builder: _buildProposalDrawer,
      ),
      const _PreviewScenario(
        fileName: 'preview-C-variant.png',
        builder: _buildVariantDrawer,
      ),
      const _PreviewScenario(
        fileName: 'preview-D-manage-and-empty.png',
        builder: _buildManageAndEmptyDrawer,
      ),
    ];

    for (final scenario in scenarios) {
      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _previewApp(boundaryKey, Builder(builder: scenario.builder)),
      );
      await tester.pumpAndSettle();
      await _shoot(tester, boundaryKey, scenario.fileName);
      expect(
        tester.takeException(),
        isNull,
        reason: '${scenario.fileName} 渲染期间抛异常',
      );
    }
  });
}

/// 一个出图场景：输出文件名 + 该场景的组件树。
class _PreviewScenario {
  const _PreviewScenario({required this.fileName, required this.builder});

  final String fileName;
  final Widget Function(BuildContext context) builder;
}

/// 手机宽度 + 收紧到内容高度的画布。
///
/// `RepaintBoundary` 只包住内容，所以导出的 PNG 高度 = 组件实际高度 × 2，
/// 不是整个测试视口（与参考文档里"导出范围是 RepaintBoundary"一致）。
Widget _previewApp(Key boundaryKey, Widget child) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _previewTheme,
    home: Scaffold(
      body: Center(
        child: RepaintBoundary(
          key: boundaryKey,
          child: ColoredBox(
            color: _previewTheme.colorScheme.surface,
            // minHeight 让内容不满一屏时也补到 700，四张图高度一致好评图。
            // 不设 maxHeight：场景 C 的单列布局本来就更高，硬压会 overflow。
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: _canvasHeight),
              child: SizedBox(width: _canvasWidth, child: child),
            ),
          ),
        ),
      ),
    ),
  );
}

// ─────────────────────────── 场景 A：现状 ───────────────────────────

/// 现状复现：抽屉里网络区 + 操作区 + **只有一行提示文字**，下面全空。
///
/// 这一屏对应真机上"分组页签和收藏夹都没显示出来"的观感：本地分支在
/// main_favorites_page.dart:1587-1596 只渲染那句提示，本地夹格子被
/// `else if (_isRemoteView)`（1632 行）限定在远程视图；真正的分组 UI
/// （`FavoriteGroupPager`）画在内容层，被抽屉这一层不透明 Material 盖住。
Widget _buildCurrentDrawer(BuildContext context) {
  final theme = Theme.of(context);
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      ..._networkSection(context),
      const Divider(height: 1),
      const SizedBox(height: 8),
      _actionRow(),
      const SizedBox(height: 8),
      // ── 现状就是这一行字 ──────────────────────────────────────────────
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: Text(
          '本地收藏夹已按分组显示在下方；点分组页签切换',
          style: theme.textTheme.bodySmall,
        ),
      ),
      // 这段空白是真实存在的：分组页签与收藏夹本该落在这里。
      const SizedBox(height: 320),
    ],
  );
}

// ─────────────────────── 场景 B：胶囊 chip + 双列 ───────────────────────

/// 方案 B：网络区不动，下方换成
/// 1. `FavoriteGroupTabStrip`（项目现成的分组页签条，42 dp 高、可横滑、
///    左对齐起排，与探索页来源页签同一套高度与滚入可视区行为）；
/// 2. 当前分组的收藏夹双列网格，用真实 `FavoriteGroupFolderTile`，
///    不挂 ⋮（用户要的是"文件夹图标 + 夹名 + 右侧数量徽标"三件套）。
Widget _buildProposalDrawer(BuildContext context) {
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      ..._networkSection(context),
      const Divider(height: 1),
      const SizedBox(height: 8),
      _actionRow(),
      const SizedBox(height: 4),
      // 真实组件：分组页签条。
      const FavoriteGroupTabStrip(
        groups: _groupTabs,
        selectedGroupId: 'g-default',
        onSelected: _ignoreGroupSelected,
      ),
      // 真实组件：当前分组的夹网格。双列、无菜单按钮。
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
        child: _folderGrid(
          context,
          names: _gridFolderNames,
          counts: _gridFolderCounts,
          columns: 2,
        ),
      ),
    ],
  );
}

// ─────────────────── 场景 C：下划线 TabBar + 单列横条 ───────────────────

/// 备选 C：把分组条换成探索页 `TabBar` 本体（`explore_source_pager.dart`
/// 第 263-281 行：`isScrollable: true` + `tabAlignment: start` + `Tab(height: 42)`，
/// M3 默认下划线指示器），夹网格改成单列横条。
///
/// 两个变量一起变是**故意**的：B 的双列在 179 dp 一格里，扣掉图标、数量徽标与
/// 内边距后夹名只剩 ~86 dp，长名字必然省略；单列给你看"信息完整时是什么样"。
/// 如果只想要其中一项，告诉 B 要哪个即可。
Widget _buildVariantDrawer(BuildContext context) {
  return DefaultTabController(
    length: _groupTabs.length,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ..._networkSection(context),
        const Divider(height: 1),
        const SizedBox(height: 8),
        _actionRow(),
        const SizedBox(height: 4),
        // 探索页来源条的原样参数，只是把"来源"换成"分组"。
        // 高度交给 `TabBar.preferredSize`（M3 是 42 + 1 dp 分隔线 = 47），
        // 外面再套死高度会在 1 dp 上溢出。
        TabBar(
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: <Widget>[
            for (final group in _groupTabs) Tab(height: 42, text: group.label),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 16),
          child: _folderGrid(
            context,
            names: _listFolderNames,
            counts: _listFolderCounts,
            columns: 1,
          ),
        ),
      ],
    ),
  );
}

// ─────────────── 场景 D：chip 右侧带管理入口 + 空分组空态 ───────────────

/// 场景 D：在 B 的基础上补两个还没定的事——
/// 1. 页签条右端固定的「分组管理」入口（`FavoriteGroupTabStrip.trailing`，
///    收藏页里实际挂的是 `PopupMenuButton` + `Icons.tune`）；
/// 2. 选中一个**没有收藏夹**的分组时，用真实 `FavoriteGroupEmptyState`
///    给出"新建 / 移入"两个出口，而不是一片空白。
Widget _buildManageAndEmptyDrawer(BuildContext context) {
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      ..._networkSection(context),
      const Divider(height: 1),
      const SizedBox(height: 8),
      _actionRow(),
      const SizedBox(height: 4),
      FavoriteGroupTabStrip(
        groups: _groupTabs,
        selectedGroupId: 'g-pixiv',
        onSelected: _ignoreGroupSelected,
        trailing: SizedBox(
          // 页签条只有 42 dp 高，而 `PopupMenuButton` 的默认触控目标是 48 dp
          // （`tapTargetSize: padded`）。不收口的话它在 Row 里会纵向溢出
          // 6 dp，整张图直接失败。生产代码
          // （main_favorites_page.dart:1791 `_buildGroupManageEntry`）挂的是
          // 同一个按钮，实施时这里需要一并确认——预览只保证不中断出图。
          width: FavoriteGroupTabStrip.trailingMinWidth,
          height: FavoriteGroupTabStrip.tabHeight,
          child: PopupMenuButton<int>(
            tooltip: '分组管理',
            icon: const Icon(Icons.tune),
            onSelected: _ignoreMenuIndex,
            itemBuilder: (context) => const <PopupMenuEntry<int>>[
              PopupMenuItem<int>(
                value: 0,
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.create_new_folder_outlined),
                  title: Text('新建分组'),
                ),
              ),
              PopupMenuItem<int>(
                value: 1,
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.reorder),
                  title: Text('分组排序'),
                ),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 8),
      // 真实组件：空分组的空态。高度由外层给定，内部本来就是 Center +
      // 可滚动的兜底；给到 200 才不会把"新建 / 移入"两个按钮挤进滚动区。
      const SizedBox(
        height: 200,
        child: FavoriteGroupEmptyState(
          onCreateFolder: _ignoreTap,
          onMoveFolder: _ignoreTap,
        ),
      ),
      const SizedBox(height: 16),
    ],
  );
}

// ─────────────────────────── 公共积木 ───────────────────────────

/// 复刻收藏页抽屉里的网络收藏区（私有 `_NetworkSourceTile`，无法直接引用）。
///
/// 参数逐项对齐 main_favorites_page.dart:1480-1522：标题 `labelMedium` +
/// 左右 20 内边距、格子 `maxCrossAxisExtent: 320 / mainAxisExtent: 48 /
/// spacing 6·12`、行内 `cloud_outlined` 24 + 名称 15 + `chevron_right` 20。
List<Widget> _networkSection(BuildContext context) {
  final theme = Theme.of(context);
  return <Widget>[
    const SizedBox(height: 8),
    Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
      child: Text('网络', style: theme.textTheme.labelMedium),
    ),
    Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        padding: EdgeInsets.zero,
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 320,
          mainAxisExtent: 48,
          mainAxisSpacing: 6,
          crossAxisSpacing: 12,
        ),
        itemCount: _networkSourceLabels.length,
        itemBuilder: (context, index) =>
            _NetworkSourceRow(label: _networkSourceLabels[index]),
      ),
    ),
  ];
}

/// 收藏页操作区（真实组件 `FavoritesActionRow` + `FavoritesActionItem`）。
///
/// 本地视图这一排是 5 个：新建 / 搜索 / 排序 / 更新信息 / 档位，与
/// main_favorites_page.dart:1530-1575 同序同名。
Widget _actionRow() {
  return const Padding(
    padding: EdgeInsets.symmetric(horizontal: 12),
    child: FavoritesActionRow(
      actions: <FavoritesActionItem>[
        FavoritesActionItem(
          icon: Icons.create_new_folder_outlined,
          label: '新建',
          onTap: _ignoreTap,
        ),
        FavoritesActionItem(
          icon: Icons.search,
          label: '搜索',
          onTap: _ignoreTap,
        ),
        FavoritesActionItem(
          icon: Icons.reorder,
          label: '排序',
          tooltip: '分组与收藏夹排序',
          onTap: _ignoreTap,
        ),
        FavoritesActionItem(
          icon: Icons.cloud_sync_outlined,
          label: '更新信息',
          tooltip: '更新卡片信息',
          onTap: _ignoreTap,
        ),
        FavoritesActionItem(
          icon: Icons.grid_view_rounded,
          label: '档位',
          onTap: _ignoreTap,
        ),
      ],
    ),
  );
}

/// 夹网格。行高一律取 `FavoriteGroupFolderTile.heightFor`，
/// 与真实 pager 用同一个函数算 `mainAxisExtent`（写死 56 在 2 倍字号下会裁切）。
///
/// 不挂 `onMenu`：用户要的是"文件夹图标 + 夹名 + 右侧数量徽标"三件套，
/// 尾部 ⋮ 会在双列里吃掉 44 dp，把夹名压到只剩两三个字（见报告里的待定项）。
Widget _folderGrid(
  BuildContext context, {
  required List<String> names,
  required List<int> counts,
  required int columns,
}) {
  return GridView.builder(
    shrinkWrap: true,
    physics: const NeverScrollableScrollPhysics(),
    padding: EdgeInsets.zero,
    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: columns,
      mainAxisSpacing: 8,
      crossAxisSpacing: 8,
      mainAxisExtent: FavoriteGroupFolderTile.heightFor(context),
    ),
    itemCount: names.length,
    itemBuilder: (context, index) => FavoriteGroupFolderTile(
      folderName: names[index],
      count: counts[index],
      onTap: _ignoreTap,
      onLongPress: _ignoreTap,
    ),
  );
}

/// 网络源行：复刻 `_NetworkSourceTile` 的视觉（不是真实组件）。
class _NetworkSourceRow extends StatelessWidget {
  const _NetworkSourceRow({required this.label});

  final String label;
  final bool selected = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: _ignoreTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: selected ? colors.surfaceContainerHigh : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: <Widget>[
            Icon(Icons.cloud_outlined, size: 24, color: colors.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15),
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: colors.outline),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────── 字体与导出 ───────────────────────────

/// 加载中文字体与 Material 图标字体。
///
/// `flutter test` 里不能假定系统字体或图标字体自动可用：不加载时中文缺字、
/// 图标全变方框（参考文档第 4 节的实测结论）。字体只在本预览里加载，
/// 不复制进项目、不打包。
Future<void> _loadPreviewFonts() async {
  final cjkPath = await _firstExisting(<String>[
    if (_cjkFontOverride.isNotEmpty) _cjkFontOverride,
    'C:/Windows/Fonts/msyh.ttc',
  ]);
  if (cjkPath == null) {
    // 明确失败，不悄悄输出缺字图片。
    throw StateError(
      '找不到中文字体。请用 --dart-define=FAVORITE_GROUP_PREVIEW_FONT='
      '<本机中文字体路径> 指定一个存在的 ttf/ttc。',
    );
  }
  await _loadFontFile('PreviewCjk', cjkPath);

  final iconCandidates = <String>[
    'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
    'build/flutter_assets/fonts/MaterialIcons-Regular.otf',
  ];
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null && flutterRoot.isNotEmpty) {
    iconCandidates.add(
      '$flutterRoot/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
    );
  }
  final iconPath = await _firstExisting(iconCandidates);
  if (iconPath == null) {
    throw StateError(
      '找不到 MaterialIcons-Regular.otf，图标会变成方框。'
      '已尝试：${iconCandidates.join(' / ')}',
    );
  }
  await _loadFontFile('MaterialIcons', iconPath);
}

Future<String?> _firstExisting(List<String> candidates) async {
  for (final path in candidates) {
    if (await File(path).exists()) return path;
  }
  return null;
}

Future<void> _loadFontFile(String family, String path) async {
  final bytes = await File(path).readAsBytes();
  final loader = FontLoader(family)
    ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
  await loader.load();
}

/// 把 `RepaintBoundary` 的内容导出成 PNG 并写盘。
///
/// 必须放在 `tester.runAsync` 里：`toImage` 与写文件是真实的异步 I/O，
/// 在 widget test 的 fakeAsync 环境里会挂住不返回。
Future<void> _shoot(WidgetTester tester, GlobalKey key, String fileName) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: _pixelRatio);
    final pixelWidth = image.width;
    final pixelHeight = image.height;
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final output = File('$_outputDir/$fileName');
    await output.parent.create(recursive: true);
    await output.writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
    // 打印出来方便执行方核对实际落盘位置与尺寸（宽 780 = 390 × 2）。
    // ignore: avoid_print
    print('preview written: ${output.absolute.path} '
        '($pixelWidth x $pixelHeight px @${_pixelRatio}x)');
  });
}

// ─────────────────────── 预览专用空回调 ───────────────────────
//
// 预览里所有交互都不产生副作用：既不发请求，也不改数据。

void _ignoreTap() {}

void _ignoreGroupSelected(String groupId) {}

void _ignoreMenuIndex(int index) {}
