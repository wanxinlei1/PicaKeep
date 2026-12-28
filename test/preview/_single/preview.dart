// 收藏操作界面（design/favorite-ops-light，13 屏）的**真实 Flutter 组件** PNG 预览。
//
// 目的：把设计稿的 13 屏按「应用真实主题 + 真实组件」渲染成图片，供用户逐屏对比指导。
// 这是**预览**，不是实施：不改 lib/、不改现有 test、不改设计稿。
//
// 生成命令（未传开关时每个用例第一行就 return，不产出任何文件）：
//
//   flutter test test/preview/favorite_ops_dart_preview_test.dart `
//     --dart-define=FAVORITE_OPS_PREVIEW=true --concurrency=1 -r expanded
//
// 只跑单屏：在上面加 `--plain-name "screen: panel-local"`。
//
// 输出：build/favorite-ops-dart-preview/<设计稿同名>.png（390×844 逻辑像素 × 2 = 780×1688）。
//
// ## 哪些是真实组件，哪些是预览原型
//
// 真实（直接 import lib）：`PlatformFavoritePanel`（网络/本地双页签面板）、
// `showFavoriteGroupTargetPicker`（移动到 / 复制到分组选择器）、
// `showFavoriteFolderPicker`（复制到收藏夹选择器）、`FavoriteGroupPager` + 多选栏、
// `FavoriteGroupTabStrip`、`FavoriteGroupFolderTile`、`FavoriteGroupEmptyState`、
// `FavoritesActionRow` / `FavoritesActionItem`、以及 `showMenu` / `AlertDialog` /
// `TabBar` / `CheckboxListTile` 等 Material 真控件。
//
// 原型（`// PROTOTYPE:` 标注，未落 lib）：收藏面板的分组栏 + 勾选行 + 常驻新建区
// （panel-local / panel-empty）、两个本地收藏对话框的分组栏版（dialog-single /
// dialog-batch）、新建收藏夹对话框的归属行（new-folder）、四种背景页。
//
// 因此本篇是真实组件渲染的预览，不是真机截图，也不构成业务验收。

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/favorites/favorite_group_actions.dart';
import 'package:picakeep/pages/favorites/favorite_group_folder_tile.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';
import 'package:picakeep/pages/online_comic/platform_favorite_panel.dart';

/// 出图开关。必须是 const：`bool.fromEnvironment` 只在常量上下文里读得到
/// `--dart-define`，写成 `final` 会恒为 false、永远不出图。
const bool _previewEnabled = bool.fromEnvironment('FAVORITE_OPS_PREVIEW');

/// 可选中文字体覆盖（别的机器没有微软雅黑时用）。
const String _fontOverride = String.fromEnvironment('FAVORITE_OPS_PREVIEW_FONT');

/// 画布逻辑尺寸，与设计稿一致（390×844，iPhone 15）。
const Size _canvasSize = Size(390, 844);

/// 导出倍率：1 逻辑像素 → 2×2 物理像素，PNG 780×1688。
const double _pixelRatio = 2;

const String _outputDir = 'build/favorite-ops-dart-preview';

/// 应用真实浅色主题。
///
/// 与 `lib/main.dart` 的 `ThemeData(colorScheme: ColorScheme.fromSeed(seedColor:
/// _getSeedColor()), useMaterial3: true)` 同源：主题设置为空时 `_getSeedColor()`
/// 回落到 `Colors.blue`（settings[27] 未设置 → index 0 → blue）。
///
/// 两处测试专用修正，都不改变视觉契约：
/// - `fontFamily: 'PreviewCjk'`：`flutter test` 里没有系统字体，中文会整块缺字；
/// - `visualDensity: standard`：桌面目标（含 flutter_test）默认是 compact(-2)，
///   图标按钮与列表会被压小，出图就不代表手机上的真实疏密。
final ThemeData _previewTheme = ThemeData(
  colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
  useMaterial3: true,
  fontFamily: 'PreviewCjk',
  visualDensity: VisualDensity.standard,
);

// ───────────────────────────── 统一数据（BRIEF §10）─────────────────────────────
//
// 4 个分组、9 个收藏夹，夹名全局唯一。所有原型屏共用这一份，避免各屏数据打架。

class _FolderSpec {
  const _FolderSpec(this.name, this.count);

  final String name;
  final int count;
}

class _GroupSpec {
  const _GroupSpec(this.id, this.label, this.folders, {this.isDefault = false});

  final String id;
  final String label;
  final bool isDefault;
  final List<_FolderSpec> folders;
}

const String _gDefault = 'g-default';
const String _gJm = 'g-jm';
const String _gZj = 'g-zj';
const String _gEh = 'g-eh';

const List<_GroupSpec> _groups = <_GroupSpec>[
  _GroupSpec(_gDefault, '默认', <_FolderSpec>[
    _FolderSpec('全部收藏', 42),
    _FolderSpec('单行本', 18),
  ], isDefault: true),
  _GroupSpec(_gJm, '禁漫', <_FolderSpec>[
    _FolderSpec('同人志', 7),
    _FolderSpec('Cosplay', 3),
  ]),
  _GroupSpec(_gZj, '自建', <_FolderSpec>[
    _FolderSpec('Pixiv 插画', 126),
    _FolderSpec('已下载', 9),
  ]),
  _GroupSpec(_gEh, 'E-Hentai', <_FolderSpec>[
    _FolderSpec('同人 CG', 12),
    _FolderSpec('画集', 8),
    _FolderSpec('写真集', 5),
  ]),
];

_GroupSpec _groupOf(String id) =>
    _groups.firstWhere((group) => group.id == id, orElse: () => _groups.first);

int get _totalFolderCount =>
    _groups.fold<int>(0, (sum, group) => sum + group.folders.length);

// ───────────────────────────── 用例 ─────────────────────────────

void testMain() {
  testWidgets('screen: panel-local', (tester) async {
    if (!_previewEnabled) return;
    final key = await _boot(tester, const _ProtoPanelPage());
    await _shoot(tester, key, 'panel-local.png');
  });

  testWidgets('screen: panel-network', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _DetailBackdrop(), scrimmed: false),
      capture: (value) => context = value,
    );
    unawaited(showPlatformFavoritePanel(
      context,
      sourceTitle: 'Picacg',
      localItem: _onlineItem,
      isFavorite: false,
      canFavorite: true,
      folders: const <FavoriteFolderOption>[
        FavoriteFolderOption(id: 'fav', name: '我的收藏'),
        FavoriteFolderOption(id: 'later', name: '稍后再看'),
        FavoriteFolderOption(id: 'uncat', name: '未分类'),
      ],
      onSubmitPlatform: _acceptSubmit,
    ));
    await tester.pumpAndSettle();
    // 真实交互：点行即选中（面板本身是单选）。
    await tester.tap(find.byKey(const ValueKey('folder-fav')));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'panel-network.png');
  });

  testWidgets('screen: panel-login', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _DetailBackdrop(), scrimmed: false),
      capture: (value) => context = value,
    );
    // canFavorite=false → 真实面板的「未登录」分支。
    unawaited(showPlatformFavoritePanel(
      context,
      sourceTitle: 'Picacg',
      localItem: _onlineItem,
      isFavorite: false,
      canFavorite: false,
      onSubmitPlatform: _acceptSubmit,
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'panel-login.png');
  });

  testWidgets('screen: panel-empty', (tester) async {
    if (!_previewEnabled) return;
    final key = await _boot(tester, const _ProtoPanelPage(emptyLibrary: true));
    await _shoot(tester, key, 'panel-empty.png');
  });

  testWidgets('screen: dialog-single', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _DetailBackdrop(localComic: true)),
      capture: (value) => context = value,
    );
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _ProtoLocalFavoriteDialog(
        subtitle: 'チェンソーマン 第 2 部 · 第 1 话',
        initialGroupId: _gDefault,
        checkedFolders: <String>{'全部收藏', '单行本'},
      ),
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'dialog-single.png');
  });

  testWidgets('screen: dialog-batch', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _DownloadsBackdrop()),
      capture: (value) => context = value,
    );
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _ProtoLocalFavoriteDialog(
        subtitle: '已选 3 本 · 将从下载列表加入',
        initialGroupId: _gJm,
        checkedFolders: <String>{'同人志', 'Pixiv 插画'},
      ),
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'dialog-batch.png');
  });

  testWidgets('screen: new-folder', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _FavoritesBackdrop()),
      capture: (value) => context = value,
    );
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _ProtoNewFolderDialog(),
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'new-folder.png');
  });

  testWidgets('screen: new-picker', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _FavoritesBackdrop()),
      capture: (value) => context = value,
    );
    // 设计稿 BRIEF §4.6：「分段控件留给对话框里的二选一（收藏夹 / 分组）」。
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _ProtoCreateSheet(),
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'new-picker.png');
  });

  testWidgets('screen: new-picker-group', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _FavoritesBackdrop()),
      capture: (value) => context = value,
    );
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _ProtoCreateSheet(),
    ));
    await tester.pumpAndSettle();
    // 真实交互：切到「分组」档，字段与主按钮文案都跟着变。
    await tester.tap(find.text('分组'));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'new-picker-group.png');
  });

  testWidgets('screen: folder-menu', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _FavoritesBackdrop(), scrimmed: true),
      capture: (value) => context = value,
    );
    // 真实菜单组件（应用收藏页就是用 `showMenu` 弹这个菜单）。
    unawaited(showMenu<void>(
      context: context,
      position: const RelativeRect.fromLTRB(228, 452, 12, 120),
      // 版式照设计稿 `.menu`：宽 216、圆角 16、内边距 6、柔和投影。
      //
      // 显式给 `elevation` + `shape` 有两个原因：
      // 1. M3 `PopupMenu` 默认 elevation 3，在 `flutter test` 的软件渲染里没有
      //    真实阴影模糊，会画成一圈**硬边深色描边**（出图里的黑色直角框）；
      // 2. 同时带 elevation 与 `surfaceTintColor` 时，M3 会把 surface 与
      //    primary 做色调混合，菜单底变灰、盖不住背景（这也是实测踩到的）。
      //    所以这里把 elevation 收到 2，并把 surfaceTint 关掉、底色钉成 surface。
      constraints: const BoxConstraints.tightFor(width: 216),
      elevation: 2,
      shadowColor: Colors.black.withValues(alpha: 0.12),
      surfaceTintColor: Colors.transparent,
      color: Theme.of(context).colorScheme.surface,
      menuPadding: const EdgeInsets.symmetric(vertical: 6),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      items: <PopupMenuEntry<void>>[
        _menuHeader('收藏夹 单行本 · 18 本'),
        _menuItem(Icons.edit_outlined, '重命名'),
        _menuItem(Icons.refresh, '更新卡片信息'),
        _menuItem(Icons.drive_file_move_outline, '移动到分组', hint: '3 个可选'),
        _menuItem(Icons.copy_all_outlined, '复制到分组'),
        const PopupMenuDivider(),
        _menuItem(Icons.delete_outline, '删除', danger: true),
      ],
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'folder-menu.png');
  });

  testWidgets('screen: group-menu', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _FavoritesBackdrop(), scrimmed: true),
      capture: (value) => context = value,
    );
    unawaited(showMenu<void>(
      context: context,
      position: const RelativeRect.fromLTRB(150, 396, 12, 200),
      // 版式照设计稿 `.menu`：宽 216、圆角 16、内边距 6、柔和投影。
      //
      // 必须显式给 `elevation` + `shape`：M3 `PopupMenu` 默认 elevation 是 3，
      // 而 `flutter test` 的软件渲染没有真实阴影模糊，会把 elevation 画成
      // 一圈**硬边深色描边**（本轮出图里的黑色直角框就是它），不是真机观感。
      constraints: const BoxConstraints.tightFor(width: 216),
      elevation: 8,
      shadowColor: Colors.black.withValues(alpha: 0.18),
      menuPadding: const EdgeInsets.symmetric(vertical: 6),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      items: <PopupMenuEntry<void>>[
        _menuHeader('分组管理 · $_totalFolderCountText'),
        _menuItem(Icons.add, '新建分组'),
        _menuItem(Icons.edit_outlined, '重命名分组'),
        _menuItem(Icons.reorder, '分组排序'),
        _menuItem(Icons.list_alt, '收藏夹排序'),
        const PopupMenuDivider(),
        _menuItem(Icons.delete_outline, '删除分组', danger: true),
        _menuNote('默认分组不可删除'),
      ],
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'group-menu.png');
  });

  // 现有产品的真实入口；就地选目标实施完成后此处应删除
  testWidgets('screen: move-picker', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _FavoritesBackdrop(), scrimmed: true),
      capture: (value) => context = value,
    );
    // 真实组件：收藏夹/分组菜单的「移动到分组」选择器。
    unawaited(showFavoriteGroupTargetPicker(
      context,
      groups: _targetGroups(),
      title: '移动到分组',
      currentGroupId: _gDefault,
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'move-picker.png');
  });

  // 现有产品的真实入口；就地选目标实施完成后此处应删除
  testWidgets('screen: copy-picker', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _FavoritesBackdrop(), scrimmed: true),
      capture: (value) => context = value,
    );
    unawaited(showFavoriteGroupTargetPicker(
      context,
      groups: _targetGroups(),
      title: '复制到分组',
      currentGroupId: _gDefault,
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'copy-picker.png');
  });

  testWidgets('screen: copy-to', (tester) async {
    if (!_previewEnabled) return;
    late BuildContext context;
    final key = await _boot(
      tester,
      const _BackdropOnly(backdrop: _FolderBackdrop()),
      capture: (value) => context = value,
    );
    // 真实组件：夹内「复制到收藏夹」的按组分区选择器。
    unawaited(showFavoriteFolderPicker(
      context,
      groups: _pickerGroups(),
      title: '复制到收藏夹',
      initiallySelected: const <String>{'同人志'},
      allowMultiple: false,
    ));
    await tester.pumpAndSettle();
    await _shoot(tester, key, 'copy-to.png');
  });

  testWidgets('screen: multi-select', (tester) async {
    if (!_previewEnabled) return;
    // 多选态是预设的（`_MultiSelectPageState._selected`）：卡片外观保持收藏页
    // 现状，选中只叠描边框。这里不再用真实 pager 的长按驱动——那条路径会把
    // 卡片换成蓝底 + check_circle，正是用户否掉的观感。
    final key = await _boot(tester, const _MultiSelectPage());
    await _shoot(tester, key, 'multi-select.png');
  });

  testWidgets('screen: pick-target', (tester) async {
    if (!_previewEnabled) return;
    // 「就地选目标」第一态：点了「移动」，分组条整体进入可选态、全部在呼吸，
    // 底部按钮变成「确定」（未选目标 → 禁用）。
    final key = await _boot(tester, const _MultiSelectPage());
    await tester.tap(find.text('移动'));
    // 呼吸是 AnimationController 驱动的真实动画（不是动图）；PNG 只能定格一帧。
    //
    // 采样点固定在 **phase = 1.0**（`pump(1300ms)`，即 controller 单程走完的
    // 那一刻）：此时 `cos(π·1.0) = −1` → breath = 1 → 描边取呼吸区间最浓端
    // alpha = 0.60。挑这一帧是因为它是呼吸的极值、帧间驻留感最强，最能代表
    // "框在那里"的样子；取样在 0.5 附近则正好落在最淡区、像没画框。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1300));
    await _shoot(tester, key, 'pick-target.png');
  });

  testWidgets('screen: pick-target-selected', (tester) async {
    if (!_previewEnabled) return;
    // 「就地选目标」第二态：点中「自建」后该组描边常亮 + 浅主色底，
    // 其余停止呼吸，底部「确定」变为可用。
    final key = await _boot(tester, const _MultiSelectPage());
    await tester.tap(find.text('移动'));
    await tester.pump();
    await tester.tap(find.text('自建'));
    // 不能用 pumpAndSettle：呼吸动画是 repeat 的无限动画，永远等不到静止。
    // 固定推进到动画终点（选中后 `_pulse` 已 stop，两帧内就稳定）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await _shoot(tester, key, 'pick-target-selected.png');
  });

  // 呼吸动画的帧序列：单独把「分组条 + 多选栏」这一小条按时间推进逐帧导出，
  // 之后由 `build/favorite-ops-dart-preview/breathing-group-bar.gif` 所用帧合成。
  //
  // 为什么单独出这一条：整屏截图做 GIF 体积大、也没必要看整屏在动；
  // 呼吸效果只需要看分组条那 42dp 高的一条。
  // ── 两套宽度算法的一致性验证 ──────────────────────────────────────────
  //
  // 分组条在两种状态下由**两套布局**实现：
  //   · 常规态：`TabBar`（内部自己算页签宽度）
  //   · 选目标态：自绘 `ListView`（`TextPainter` 量文字宽 + 两端 16）
  //
  // 只要两边算出的每枚页签 x / width 有差，切换模式时分组条就会跳。
  // 这个用例把两态的 rect 都量出来、逐组相减，并在差 > 0.5 时直接判失败。
  testWidgets('check: group bar geometry is stable across modes', (tester) async {
    if (!_previewEnabled) return;

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _ensureFonts(tester);

    /// 取当前树里四枚页签的 rect（按 `_groups` 顺序）。
    List<Rect> measure(WidgetTester tester) {
      return <Rect>[
        for (final group in _groups)
          tester.getRect(
            find.byKey(_ProtoPickableGroupBar.tabKeyFor(group.id)),
          ),
      ];
    }

    Future<void> pumpWith({required bool picking}) async {
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _previewTheme,
          home: Material(
            type: MaterialType.transparency,
            child: Scaffold(
              body: Column(
                children: <Widget>[
                  _ProtoPickableGroupBar(
                    selectedGroupId: _gEh,
                    picking: picking,
                    targetGroupId: null,
                    // 呼吸态不显示指示条，这里给一个静止的 0 值即可。
                    pulse: const AlwaysStoppedAnimation<double>(0),
                    onPick: _ignoreString,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
    }

    // 常规态
    await pumpWith(picking: false);
    final idle = measure(tester);

    // 选目标态
    await pumpWith(picking: true);
    final pickingRects = measure(tester);

    // 输出表格（贴进报告用）。
    final buffer = StringBuffer()
      ..writeln('| 分组 | 常规态 x | 常规态 w | 选目标 x | 选目标 w | Δx | Δw |')
      ..writeln('| --- | --- | --- | --- | --- | --- | --- |');
    var worst = 0.0;
    for (var i = 0; i < _groups.length; i++) {
      final a = idle[i];
      final b = pickingRects[i];
      final dx = b.left - a.left;
      final dw = b.width - a.width;
      if (dx.abs() > worst) worst = dx.abs();
      if (dw.abs() > worst) worst = dw.abs();
      buffer.writeln(
        '| ${_groups[i].label} | ${a.left.toStringAsFixed(2)} | '
        '${a.width.toStringAsFixed(2)} | ${b.left.toStringAsFixed(2)} | '
        '${b.width.toStringAsFixed(2)} | ${dx.toStringAsFixed(2)} | '
        '${dw.toStringAsFixed(2)} |',
      );
    }
    buffer.writeln();
    buffer.writeln('最大偏差 = ${worst.toStringAsFixed(2)} px');
    // ignore: avoid_print
    print('GROUP BAR GEOMETRY\n$buffer');

    // 判据：全 0 或 ≤0.5px 通过；>1px 必须统一算法。
    expect(
      worst,
      lessThanOrEqualTo(0.5),
      reason: '两套布局算法算出的页签 rect 不一致，切换模式时会跳：\n$buffer',
    );
  });

  testWidgets('frames: breathing group bar', (tester) async {
    if (!_previewEnabled) return;
    tester.view.physicalSize = const Size(390, 240);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    debugDisableShadows = false;
    await _ensureFonts(tester);

    final boundaryKey = GlobalKey();
    // 直接复用多选页的**选目标态**整块（分组条 + 多选栏），只把网格去掉，
    // 这样动图展示的就是真实组件在该状态下的样子。
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundaryKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _previewTheme,
          home: const Material(
            type: MaterialType.transparency,
            child: _ProtoBreathingBarPreview(),
          ),
        ),
      ),
    );
    await tester.pump();

    // 呼吸一个完整往返 = 2 × 1300ms = 2600ms。取 26 帧 × 100ms，
    // 恰好覆盖一个周期、并且首尾能无缝循环（第 26 帧回到起始相位）。
    // 100ms/帧 = 10 帧/秒，配合 sin 曲线足够平滑。
    const int frameCount = 26;
    const Duration step = Duration(milliseconds: 100);
    for (var index = 0; index < frameCount; index++) {
      await _shoot(
        tester,
        boundaryKey,
        'frame-$index.png',
        subdir: 'frames',
      );
      await tester.pump(step);
    }
    debugDisableShadows = true;
  });
}

// ───────────────────────── 真实组件用的数据 ─────────────────────────

/// 在线漫画详情页的那一本（样例数据，不是真实收藏）。
final FavoriteItem _onlineItem = FavoriteItem(
  target: '101',
  name: '葬送のフリーレン',
  coverPath: '',
  author: '山田鐘人 / アベツカサ',
  type: FavoriteType.picacg,
  tags: const <String>['奇幻', '冒险'],
);

const String _totalFolderCountText = '4 个分组';

/// 收藏页网络源的固定顺序（与真实收藏页一致）。
const List<String> _networkSourceLabels = <String>[
  'Picacg',
  'E-Hentai',
  '禁漫',
  'Nhentai',
  'Pixiv',
  'Komiic',
];

Future<PlatformFavoriteSubmitResult> _acceptSubmit({
  String? folderId,
  required bool favorite,
}) async =>
    const PlatformFavoriteSubmitResult.ok();

/// `showFavoriteGroupTargetPicker` 的入参形态（真实签名的 record 写法）。
List<({String groupId, String displayName, bool isDefault})> _targetGroups() =>
    <({String groupId, String displayName, bool isDefault})>[
      for (final group in _groups)
        (
          groupId: group.id,
          displayName: group.label,
          isDefault: group.isDefault,
        ),
    ];

/// `showFavoriteFolderPicker` 的入参形态（真实签名的 record 写法）。
List<
    ({
      String groupId,
      String displayName,
      bool isDefault,
      List<({String folderName, int count})> folders,
    })> _pickerGroups() =>
    <({
      String groupId,
      String displayName,
      bool isDefault,
      List<({String folderName, int count})> folders,
    })>[
      for (final group in _groups)
        (
          groupId: group.id,
          displayName: group.label,
          isDefault: group.isDefault,
          folders: <({String folderName, int count})>[
            for (final folder in group.folders)
              (folderName: folder.name, count: folder.count),
          ],
        ),
    ];

// ───────────────────────── 出图脚手架 ─────────────────────────

/// 准备画布、加载字体、构建组件树，返回导出用的 boundary key。
///
/// [capture] 用于拿到 MaterialApp 下方的 `BuildContext`——真实浮层（面板/对话框/
/// 菜单）都要先有一个位于 Navigator 之内的 context 才能弹出来。
Future<GlobalKey> _boot(
  WidgetTester tester,
  Widget home, {
  void Function(BuildContext context)? capture,
}) async {
  tester.view.physicalSize = _canvasSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  // `flutter test` 默认 `debugDisableShadows = true`：为了跑得快，它把所有
  // `BoxShadow`/elevation **替换成画一圈实心 outline**（见 SDK
  // `proxy_box.dart` 的 `debugDisableShadows` 分支）。出图时这圈 outline 就是
  // 菜单/面板周围那圈「不要的描边」。真机是模糊阴影，所以预览里要关掉这个开关。
  //
  // 恢复必须在**测试体结束前**完成：`addTearDown` 晚于
  // `debugAssertAllPaintingVarsUnset` 的校验，会把测试判成失败。
  // 因此由 `_restoreShadowDebug` 在 shoot 之后显式调用（见各用例的 try/finally
  // 包装），这里只负责置位。
  debugDisableShadows = false;

  await _ensureFonts(tester);

  final boundaryKey = GlobalKey();
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundaryKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _previewTheme,
        // `MaterialApp` 的 `home` 不会自动套 `Material`：背景页里的
        // `IconButton` / `InkWell` / `TextField` 都要求 Material 祖先。
        // 透明 Material 只提供 ink 层，不改变任何配色。
        home: Material(
          type: MaterialType.transparency,
          child: capture == null
              ? home
              : Builder(
                  builder: (context) {
                    capture(context);
                    return home;
                  },
                ),
        ),
      ),
    ),
  );
  // 不用 pumpAndSettle：多选页里有 repeat 的呼吸动画（无限动画），
  // pumpAndSettle 会一直等不到静止并超时。固定推进几帧足以完成首帧布局。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 32));
  return boundaryKey;
}

/// 导出 `RepaintBoundary` 为 PNG 并写盘。
///
/// `toImage` / `toByteData` / 写文件都是真异步，必须放在 `tester.runAsync` 里：
/// widget test 的 fakeAsync 时钟不会推进它们，裸 await 会挂住。
Future<void> _shoot(
  WidgetTester tester,
  GlobalKey key,
  String fileName, {
  String? subdir,
}) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: _pixelRatio);
    final pixelWidth = image.width;
    final pixelHeight = image.height;
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File(
      subdir == null ? '$_outputDir/$fileName' : '$_outputDir/$subdir/$fileName',
    );
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
    // ignore: avoid_print
    print('preview written: ${file.absolute.path} '
        '($pixelWidth x $pixelHeight px @${_pixelRatio}x)');
  });
  // 立刻还原阴影开关：框架在**测试体结束前**就会校验 painting debug 变量，
  // 放在 tearDown 里已经太晚（会判「The value of a painting debug variable
  // was changed by the test」）。每个用例照完相就恢复，是唯一稳妥的时机。
  debugDisableShadows = true;
}

// ───────────────────────── 字体 ─────────────────────────

bool _fontsLoaded = false;

/// 加载中文字体与 Material 图标字体（只加载一次）。
///
/// `flutter test` 里既没有系统字体也没有图标字体：不加载的话中文整块缺字、
/// 图标全变方框（见 `D:\Flutter_Projucts\Doc_skill\03-说明-Flutter真实组件图片预览.md` §4）。
Future<void> _ensureFonts(WidgetTester tester) async {
  if (_fontsLoaded) return;
  await tester.runAsync(() async {
    final cjkPath = await _firstExisting(<String>[
      if (_fontOverride.isNotEmpty) _fontOverride,
      'C:/Windows/Fonts/msyh.ttc',
    ]);
    if (cjkPath == null) {
      throw StateError(
        '找不到中文字体。请用 --dart-define=FAVORITE_OPS_PREVIEW_FONT='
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
  });
  _fontsLoaded = true;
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

// ───────────────────────── 背景页（原型）─────────────────────────
//
// 背景页只作场景说明，被遮罩压暗到看不清细节。封面一律用主题中性色块，
// 不搬设计稿的 8 色渐变（那是内容图，不是主题色）。

/// 场景外壳：背景页 +（可选）遮罩 + 浮层的位置留给调用方。
class _BackdropOnly extends StatelessWidget {
  const _BackdropOnly({required this.backdrop, this.scrimmed = true});

  final Widget backdrop;
  final bool scrimmed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        ColoredBox(color: scheme.surface, child: backdrop),
        if (scrimmed)
          // PROTOTYPE: 设计稿用统一遮罩压暗背景页；Flutter 的浮层除对话框/
          // 底部面板外（菜单）不自带 barrier，所以这里补一层，只为出图观感。
          ColoredBox(color: scheme.scrim.withValues(alpha: 0.45)),
      ],
    );
  }
}

/// 在线漫画详情页（设计稿 `.backdrop--detail` 的等价物）。
class _DetailBackdrop extends StatelessWidget {
  const _DetailBackdrop({this.localComic = false});

  /// 本地漫画（单本收藏对话框的背景）：标题改成「チェンソーマン 第 2 部」。
  final bool localComic;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final title = localComic ? 'チェンソーマン 第 2 部' : '葬送のフリーレン';
    final author = localComic ? '藤本タツキ' : '山田鐘人 / アベツカサ';
    final meta = localComic ? '第 1 话 · 已下载' : '全 138 话 · 评分 4.8';
    final tags = localComic
        ? const <String>['黑暗奇幻', '动作', '连载中']
        : const <String>['奇幻', '冒险', '连载中'];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Padding(
          padding: EdgeInsets.fromLTRB(4, 8, 4, 0),
          child: Row(
            children: <Widget>[
              IconButton(
                onPressed: _noop,
                icon: Icon(Icons.arrow_back),
                tooltip: '返回',
              ),
              Spacer(),
              IconButton(
                onPressed: _noop,
                icon: Icon(Icons.more_vert),
                tooltip: '更多',
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 抽象封面：主题中性色块 + 中间画一条描边，不做插画。
              Container(
                width: 104,
                height: 146,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                alignment: Alignment.center,
                padding: const EdgeInsets.all(8),
                child: Text(
                  title.replaceAll(' 第', '\n第'),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelMedium
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title, style: theme.textTheme.titleLarge),
                    const SizedBox(height: 8),
                    Text(
                      author,
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      meta,
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final tag in tags)
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainer,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              child: Text(tag,
                                  style: theme.textTheme.labelSmall
                                      ?.copyWith(color: scheme.onSurfaceVariant)),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16),
          child: FilledButton(
            onPressed: _noop,
            child: Text('开始阅读'),
          ),
        ),
      ],
    );
  }
}

/// 收藏页背景（设计稿 `.backdrop--favorites`）：用到 3 个真实组件。
///
/// - 操作区 `FavoritesActionRow` / `FavoritesActionItem`（真实）；
/// - 分组条 `FavoriteGroupTabStrip`（真实，chip 形态）；
/// - 夹卡片 `FavoriteGroupFolderTile`（真实）。
///
/// 网络源那一行在收藏页里是私有类 `_NetworkSourceTile`，测试无法引用，
/// 这里按它的视觉复刻（PROTOTYPE），只作背景氛围。
class _FavoritesBackdrop extends StatelessWidget {
  const _FavoritesBackdrop({this.showGrid = true, this.showTabStrip = true});

  final bool showGrid;

  /// 是否在背景页画分组条。多选页由 `FavoriteGroupPager` 自己画了一条，
  /// 背景再画会出现两行分组栏。
  final bool showTabStrip;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('收藏', style: theme.textTheme.headlineSmall),
              const SizedBox(height: 2),
              Text(
                '$_totalFolderCountText · $_totalFolderCount 个收藏夹',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: <Widget>[
              Text('网络', style: theme.textTheme.titleSmall),
              const Spacer(),
              Text('6 个平台',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant)),
            ],
          ),
        ),
        const SizedBox(height: 8),
        // 网络源：逐项照真实 `_NetworkSourceTile`（main_favorites_page.dart）
        // 与调用它的网格参数复刻——透明底、无描边、行高 48、max 320 / 间距 6·12，
        // 图标 24 + 名称 15 + chevron 20。**不按设计稿改这一块**（用户明确要求）。
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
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
        const SizedBox(height: 12),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 12),
          child: FavoritesActionRow(
            actions: <FavoritesActionItem>[
              FavoritesActionItem(
                icon: Icons.create_new_folder_outlined,
                label: '新建',
                onTap: _noop,
              ),
              FavoritesActionItem(
                icon: Icons.search,
                label: '搜索',
                onTap: _noop,
              ),
              FavoritesActionItem(
                icon: Icons.reorder,
                label: '排序',
                tooltip: '分组与收藏夹排序',
                onTap: _noop,
              ),
              FavoritesActionItem(
                icon: Icons.cloud_sync_outlined,
                label: '更新信息',
                tooltip: '更新卡片信息',
                onTap: _noop,
              ),
              FavoritesActionItem(
                icon: Icons.grid_view_rounded,
                label: '档位',
                onTap: _noop,
              ),
            ],
          ),
        ),
        if (showTabStrip)
          // 探索页同款的文字页签分组栏（原型，见 `_ProtoGroupTabBar`）。
          const _ProtoGroupTabBar(selectedGroupId: _gDefault),
        if (showGrid)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final folder in _groupOf(_gDefault).folders)
                  SizedBox(
                    width: (390 - 24 - 8) / 2,
                    // 收藏夹卡片用现状行样式（透明底 / 圆角 10 / 行高 48）。
                    child: _ProtoFolderRow(
                      folderName: folder.name,
                      count: folder.count,
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 网络源行：逐项复刻真实的私有类 `_NetworkSourceTile`
/// （`main_favorites_page.dart`）。**不是真实组件**（私有，测试无法引用），
/// 但视觉参数完全照抄：透明底、无描边、圆角 10、内边距 12、图标 24 主色、
/// 名称 15、右侧 chevron 20 outline。
class _NetworkSourceRow extends StatelessWidget {
  const _NetworkSourceRow({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: _noop,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          // 真实实现：未选中 -> Colors.transparent（不画底色、不画描边）。
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: <Widget>[
            Icon(Icons.cloud_outlined, size: 24, color: scheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15),
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: scheme.outline),
          ],
        ),
      ),
    );
  }
}

/// 下载页背景（设计稿 `.backdrop--downloads`）。
class _DownloadsBackdrop extends StatelessWidget {
  const _DownloadsBackdrop();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    const rows = <(String, String)>[
      ('チェンソーマン 第 2 部', '第 1 话 · 12.4 MB'),
      ('葬送のフリーレン 1', '第 1 话 · 8.6 MB'),
      ('SPY×FAMILY 1', '第 1 话 · 9.8 MB'),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Text('下载', style: theme.textTheme.headlineSmall),
        ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: SegmentedButton<int>(
            segments: const <ButtonSegment<int>>[
              ButtonSegment<int>(value: 0, label: Text('已下载')),
              ButtonSegment<int>(value: 1, label: Text('下载中')),
            ],
            selected: const <int>{0},
            onSelectionChanged: _ignoreIntSet,
          ),
        ),
        const SizedBox(height: 12),
        for (final row in rows)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Row(
              children: <Widget>[
                Container(
                  width: 52,
                  height: 72,
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(row.$1,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge),
                      const SizedBox(height: 4),
                      Text(row.$2,
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant)),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 夹内容页背景（设计稿 `.backdrop--folder`）。
class _FolderBackdrop extends StatelessWidget {
  const _FolderBackdrop();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('单行本', style: theme.textTheme.headlineSmall),
              const SizedBox(height: 2),
              Text('18 本 · 默认分组',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant)),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Wrap(
            spacing: 8,
            runSpacing: 12,
            children: <Widget>[
              for (var index = 1; index <= 4; index++)
                SizedBox(
                  width: (390 - 24 - 8) / 2,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      AspectRatio(
                        aspectRatio: 5 / 7,
                        child: Container(
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: scheme.outlineVariant),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            '葬送のフリーレン $index',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.labelSmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '葬送のフリーレン $index',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

// ─────────────────── 原型：收藏面板（panel-local / panel-empty）───────────────────
//
// PROTOTYPE: 仅供预览，未落 lib。
//
// 设计稿要给收藏面板的「本地」页签加三件现在没有的能力：
//   1. 分组栏（分组 → 收藏夹）；
//   2. 已勾选行整行浅主色底；
//   3. 常驻新建区 + 「将建在 N 分组」的显式归属。
// 真实 `PlatformFavoritePanel` 的本地页是扁平 `CheckboxListTile` 列表 + 内联输入框，
// 且它是 `DraggableScrollableSheet`，没有可注入分组栏的参数（也不允许为出图改 lib），
// 所以这里按设计稿把面板骨架原型化，但**内部尽量复用真实组件**：
//   - 分组栏 = 真实 `FavoriteGroupTabStrip`（应用现有的分组切换 UI）；
//   - 空态 = 真实 `FavoriteGroupEmptyState`；
//   - 勾选行 = 真实 Material `CheckboxListTile`；
//   - 页签 = 真实 `TabBar`；底部主按钮 = 真实 `FilledButton`。

class _ProtoPanelPage extends StatelessWidget {
  const _ProtoPanelPage({this.emptyLibrary = false});

  /// true = 本地面板还没有任何收藏夹（panel-empty）。
  final bool emptyLibrary;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        const _BackdropOnly(backdrop: _DetailBackdrop(), scrimmed: false),
        // 真实 `showModalBottomSheet` 的 barrier 观感（M3 默认 black54）。
        ColoredBox(color: scheme.scrim.withValues(alpha: 0.45)),
        Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(
            height: _canvasSize.height * (emptyLibrary ? 0.56 : 0.68),
            child: _ProtoSheet(
              child: emptyLibrary
                  ? const _ProtoPanelEmptyBody()
                  : const _ProtoPanelLocalBody(),
            ),
          ),
        ),
      ],
    );
  }
}

/// PROTOTYPE: 底部面板外壳（把手 + 顶部圆角 + 阴影），等价于设计稿的 `.sheet`。
class _ProtoSheet extends StatelessWidget {
  const _ProtoSheet({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // 用 `Material` 而不是 `DecoratedBox` 上底色：`CheckboxListTile` 的
    // `tileColor` 与 `InkWell` 水波都画在最近一层 Material 的 ink 上，
    // 没有不透明 Material 时「已勾选行整行浅主色底」根本不显示。
    return Material(
      color: scheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      clipBehavior: Clip.antiAlias,
      elevation: 8,
      shadowColor: Colors.black.withValues(alpha: 0.3),
      child: child,
    );
  }
}

/// 面板骨架里的公共件：拖拽把手 + 「网络 / 本地」页签。
class _ProtoSheetTabs extends StatelessWidget {
  const _ProtoSheetTabs({required this.initialIndex});

  final int initialIndex;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const SizedBox(height: 8),
        Container(
          width: 36,
          height: 4,
          decoration: BoxDecoration(
            color: scheme.outlineVariant,
            borderRadius: BorderRadius.circular(999),
          ),
        ),
        const SizedBox(height: 4),
        DefaultTabController(
          length: 2,
          initialIndex: initialIndex,
          child: const TabBar(
            tabs: <Widget>[Tab(text: '网络'), Tab(text: '本地')],
          ),
        ),
      ],
    );
  }
}

/// panel-local 的正体：分组栏 + 勾选行 + 常驻新建区 + 「完成」。
class _ProtoPanelLocalBody extends StatefulWidget {
  const _ProtoPanelLocalBody();

  @override
  State<_ProtoPanelLocalBody> createState() => _ProtoPanelLocalBodyState();
}

class _ProtoPanelLocalBodyState extends State<_ProtoPanelLocalBody> {
  final String _groupId = _gDefault;
  final Set<String> _checked = <String>{'全部收藏', '单行本'};
  final TextEditingController _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final group = _groupOf(_groupId);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const _ProtoSheetTabs(initialIndex: 1),
        // 探索页同款的文字页签分组栏（原型，见 `_ProtoGroupTabBar`）。
        _ProtoGroupTabBar(selectedGroupId: _groupId),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: Text(
            '勾选收藏夹后点「完成」生效',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        Expanded(
          child: ListView(
            // 设计稿 `.list { padding: 0 var(--gutter) }`：列表左右 16。
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            children: <Widget>[
              for (final folder in group.folders) _row(theme, folder),
            ],
          ),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: _name,
                // 还原应用真实的新建区口径（用户截图）：下划线输入框，不是
                // 描边方框；label 与真实面板一致为「新收藏夹名称」。
                decoration: InputDecoration(
                  labelText: '新收藏夹名称',
                  hintText: '例如：2024 冬 新刊',
                  suffixIcon: Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Center(
                      widthFactor: 1,
                      // 归属提示贴在输入框尾部：一眼看到会建在哪个分组。
                      child: Text(
                        '将建在 ${group.label} 分组',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ),
                ),
              ),
              // 真实面板里就是「+ 新建并选中」的文字按钮（不是整宽描边按钮）。
              // 水平居中（用户要求）：按钮本身保持文字按钮尺寸，不撑满。
              Align(
                alignment: Alignment.center,
                child: TextButton.icon(
                  onPressed: _noop,
                  icon: const Icon(Icons.create_new_folder_outlined),
                  label: const Text('新建并选中'),
                ),
              ),
            ],
          ),
        ),
        // 设计稿 `.sheet__footer`：padding 12 / 16 / 20 + 上边框 1px。
        //
        // 按用户要求去掉「新建区 ↔ 完成按钮」之间的分隔线：这两块同属面板底部
        // 的常驻区，加线会把它们切成两个独立区块，视觉上多余。
        Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
          child: FilledButton(
            onPressed: _noop,
            // 主按钮：比默认 40 高一档并撑满宽度（用户要「长一点点」）。
            //
            // 不要写 `textStyle: TextStyle(fontSize: ...)`：它是**叶子样式**，
            // 会整体替换按钮文字的继承样式（含 `fontFamily`），中文立刻变豆腐块
            // （本轮实测踩过）。字号交给主题的 labelLarge。
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(56),
            ),
            child: const Text('完成'),
          ),
        ),
      ],
    );
  }

  Widget _row(ThemeData theme, _FolderSpec folder) {
    final scheme = theme.colorScheme;
    final checked = _checked.contains(folder.name);
    // 还原应用「收藏面板 · 本地页签」的现状行样式（用户截图图一）：
    // 纯文字 + 右侧复选框 + 不整行换底色；文件夹图标（用户明确要保留）。
    // 全部用真实 `CheckboxListTile` 的默认口径，不写 tileColor / 不改选中配色。
    return CheckboxListTile(
      value: checked,
      onChanged: (value) => setState(() {
        if (value == true) {
          _checked.add(folder.name);
        } else {
          _checked.remove(folder.name);
        }
      }),
      // 设计稿 `--row-h: 44`（面板内夹行高），比 ListTile 默认 56 紧凑。
      visualDensity: const VisualDensity(vertical: -4),
      // 默认 `platform` 在 Android/桌面都解析成 trailing → 复选框在右侧。
      controlAffinity: ListTileControlAffinity.trailing,
      // 设计稿行内边距 `padding: 8px 12px`（左右 12）；外层列表已有 16，
      // 所以这里只留 4，两侧视觉合计 16，与 `.list` 的 gutter 对齐。
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      title: Row(
        children: <Widget>[
          Icon(
            checked ? Icons.folder : Icons.folder_outlined,
            size: 24,
            color: scheme.secondary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              folder.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyLarge,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '${folder.count}',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

/// panel-empty 的正体：提示行 + 真实空态 + 「完成」（无勾选时禁用）。
class _ProtoPanelEmptyBody extends StatelessWidget {
  const _ProtoPanelEmptyBody();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const _ProtoSheetTabs(initialIndex: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(
            '新建收藏夹后会自动勾选',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        // 真实组件：空分组 / 空库的空态（自带「新建收藏夹」入口）。
        const Expanded(
          child: FavoriteGroupEmptyState(
            onCreateFolder: _noop,
            onMoveFolder: _noop,
            hasAnyFolderElsewhere: false,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
          child: FilledButton(
            // 真实面板在没有任何变更时把「完成」置灰（`_canSubmit` 为 false）。
            onPressed: null,
            style: FilledButton.styleFrom(
              // 与 panel-local 同一档：加大并撑满（用户要「长一点点」）。
              // 同样不写 textStyle（会覆盖 fontFamily → 豆腐块）。
              minimumSize: const Size.fromHeight(56),
            ),
            child: const Text('完成'),
          ),
        ),
      ],
    );
  }
}

// ─────────── 原型：本地收藏对话框（dialog-single / dialog-batch）───────────
//
// PROTOTYPE: 仅供预览，未落 lib。
//
// 真实对话框（`local_favorite_actions.dart` 的私有 `_LocalFavoriteFolders`）是
// 「扁平夹名 CheckboxListTile 列表」，没有分组栏；这里把设计稿要的分组栏 +
// 当前组列表原型化，外壳仍用真实 `AlertDialog`，分组栏用真实 `TabBar`。

class _ProtoLocalFavoriteDialog extends StatelessWidget {
  const _ProtoLocalFavoriteDialog({
    required this.subtitle,
    required this.initialGroupId,
    required this.checkedFolders,
  });

  final String subtitle;
  final String initialGroupId;
  final Set<String> checkedFolders;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final group = _groupOf(initialGroupId);
    final initialIndex = _groups.indexWhere((item) => item.id == initialGroupId);

    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      title: const Text('添加到本地收藏'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              subtitle,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            DefaultTabController(
              length: _groups.length,
              initialIndex: initialIndex < 0 ? 0 : initialIndex,
              child: TabBar(
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                labelPadding: const EdgeInsets.symmetric(horizontal: 12),
                tabs: <Widget>[
                  for (final item in _groups) Tab(text: item.label),
                ],
              ),
            ),
            const SizedBox(height: 4),
            for (final folder in group.folders)
              _row(theme, folder, checkedFolders.contains(folder.name)),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _noop,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('新建收藏夹'),
              ),
            ),
          ],
        ),
      ),
      actions: const <Widget>[
        TextButton(onPressed: _noop, child: Text('取消')),
        FilledButton(onPressed: _noop, child: Text('添加到所选收藏夹')),
      ],
    );
  }

  Widget _row(ThemeData theme, _FolderSpec folder, bool checked) {
    final scheme = theme.colorScheme;
    // 与 panel-local 同一套现状行样式（图一）：复选框在右、不整行换底色、
    // 保留文件夹图标（用户明确要）。对话框内用 dense 收一档高度。
    return CheckboxListTile(
      value: checked,
      onChanged: _ignoreBool,
      controlAffinity: ListTileControlAffinity.trailing,
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      title: Row(
        children: <Widget>[
          Icon(
            checked ? Icons.folder : Icons.folder_outlined,
            size: 24,
            color: scheme.secondary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              folder.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '${folder.count}',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

// ─────────────── 原型：新建悬浮窗（收藏夹 / 分组 两档）───────────────
//
// PROTOTYPE: 仅供预览，未落 lib。
//
// 现状：收藏页操作区的「新建」直接走 `_createFolderInGroup()`，只能建收藏夹；
// 建分组要走分组管理菜单里的「新建分组」（`_createGroup()`）。两个入口分散在两处。
//
// 设计稿 BRIEF §4.6 的规定是**分段控件留给对话框里的二选一（如「收藏夹 / 分组」）**
// ——这一屏就是那句话的落地：一个「新建」悬浮窗，顶部用分段控件切两档，
// 下面的字段随档位变，主按钮文案也跟着变。
//
// 版式照设计稿：`.segmented`（容器色底 + 圆角 12 + 内边距 3 + 选中项白底轻阴影，
// 高 44）；字段区沿用真实 `showFavoriteGroupNameDialog` 的输入框口径
// （`maxLength: 60` + `OutlineInputBorder`）。

class _ProtoCreateSheet extends StatefulWidget {
  const _ProtoCreateSheet();

  @override
  State<_ProtoCreateSheet> createState() => _ProtoCreateSheetState();
}

class _ProtoCreateSheetState extends State<_ProtoCreateSheet> {
  /// 0 = 新建收藏夹，1 = 新建分组。
  int _mode = 0;

  final TextEditingController _name =
      TextEditingController(text: '2024 秋 新刊');

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  bool get _creatingFolder => _mode == 0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      title: const Text('新建'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // 设计稿 `.segmented`：两档等宽、容器色底、选中项白底轻阴影。
            _ProtoSegmented(
              labels: const <String>['收藏夹', '分组'],
              selectedIndex: _mode,
              onSelected: (index) => setState(() => _mode = index),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _name,
              maxLength: 60,
              // 不加 `autofocus`：真实对话框确实会聚焦输入框，但聚焦态在出图里
              // 会带出**文本选择手柄**（输入框下方那滴蓝色水滴），那不是设计元素，
              // 会干扰版式评审。预览只要静态形态，所以保持未聚焦。
              decoration: InputDecoration(
                labelText: _creatingFolder ? '收藏夹名称' : '分组名称',
                hintText: _creatingFolder ? '例如：2024 冬 新刊' : '例如：画集收藏',
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
            // 归属只在建收藏夹时才有意义：新建分组本身没有"属于哪个分组"。
            if (_creatingFolder)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.folder_outlined,
                        size: 18, color: scheme.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text.rich(
                        const TextSpan(
                          children: <InlineSpan>[
                            TextSpan(text: '将建在 '),
                            TextSpan(
                              text: '默认',
                              style: TextStyle(fontWeight: FontWeight.w600),
                            ),
                            TextSpan(text: ' 分组'),
                          ],
                        ),
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                    const TextButton(onPressed: _noop, child: Text('切换')),
                  ],
                ),
              ),
            if (_creatingFolder) const SizedBox(height: 8),
            Text(
              _creatingFolder
                  ? '收藏夹名不能与其它收藏夹重名'
                  : '分组名不能与其它分组重名',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        const TextButton(onPressed: _noop, child: Text('取消')),
        FilledButton(
          onPressed: _noop,
          child: Text(_creatingFolder ? '新建收藏夹' : '新建分组'),
        ),
      ],
    );
  }
}

/// PROTOTYPE: 仅供预览，未落 lib。
///
/// 设计稿 `.segmented` 的 Flutter 等价物（不用 `SegmentedButton`：M3 默认带
/// 图标位与勾选标记，与设计稿「纯文字、两档等宽、容器色底」的形态不同）。
class _ProtoSegmented extends StatelessWidget {
  const _ProtoSegmented({
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: <Widget>[
          for (var index = 0; index < labels.length; index++)
            Expanded(
              child: GestureDetector(
                onTap: () => onSelected(index),
                // 选中档用**主题色**，但取浅一档的 primaryContainer（不是实心
                // primary）：分档控件是"轻量状态"，实心主色会与主按钮抢焦点。
                // 未选中保持透明底 + 次一级文字色。
                child: Container(
                  height: 44,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: index == selectedIndex
                        ? scheme.primaryContainer
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(
                    labels[index],
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: index == selectedIndex
                          ? scheme.onPrimaryContainer
                          : scheme.onSurfaceVariant,
                      fontWeight: index == selectedIndex
                          ? FontWeight.w600
                          : FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ─────────────────── 原型：新建收藏夹对话框（new-folder）───────────────────
//
// PROTOTYPE: 仅供预览，未落 lib。
//
// 真实是 `showFavoriteGroupNameDialog(title:, nameLabel:, confirmLabel:)`，
// 只有标题 + 输入框 + 取消/新建；设计稿要的是**归属明确**（「将建在 默认 分组」+
// 「切换」+ 重名说明）。输入框配置（`maxLength: 60` + `OutlineInputBorder`）沿用
// 真实实现，便于将来一对一替换。

class _ProtoNewFolderDialog extends StatefulWidget {
  const _ProtoNewFolderDialog();

  @override
  State<_ProtoNewFolderDialog> createState() => _ProtoNewFolderDialogState();
}

class _ProtoNewFolderDialogState extends State<_ProtoNewFolderDialog> {
  final TextEditingController _controller =
      TextEditingController(text: '2024 秋 新刊');

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      title: const Text('新建收藏夹'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              controller: _controller,
              maxLength: 60,
              decoration: const InputDecoration(
                labelText: '收藏夹名称',
                hintText: '例如：2024 冬 新刊',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 4),
            // 归属行：设计稿屏 7 的视觉重心。
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: <Widget>[
                  Icon(Icons.folder_outlined,
                      size: 18, color: scheme.onSurfaceVariant),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text.rich(
                      const TextSpan(
                        children: <InlineSpan>[
                          TextSpan(text: '将建在 '),
                          TextSpan(
                            text: '默认',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          TextSpan(text: ' 分组'),
                        ],
                      ),
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                  const TextButton(onPressed: _noop, child: Text('切换')),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '收藏夹名不能与其它收藏夹重名',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: const <Widget>[
        TextButton(onPressed: _noop, child: Text('取消')),
        FilledButton(onPressed: _noop, child: Text('新建')),
      ],
    );
  }
}

// ───────────────────── 多选页（multi-select）─────────────────────
//
// 卡片外观**保持收藏页现状**（图一）：浅底 + 圆角 12 + 实心文件夹 + 夹名 +
// 数量胶囊。这由真实 `FavoriteGroupFolderTile` 在**未选中**态直接给出。
//
// 为什么不直接用 `FavoriteGroupPager`：pager 多选会把 `selected` / `selecting`
// 传进卡片，卡片随即整张换成 `secondaryContainer` 蓝底并把文件夹图标替换成
// `check_circle`（用户已明确否掉这个观感）。选中标记（设计稿新增能力）因此
// 只在外面叠一个角标，卡片本体仍是真实组件的原样渲染。

class _MultiSelectPage extends StatefulWidget {
  const _MultiSelectPage();

  @override
  State<_MultiSelectPage> createState() => _MultiSelectPageState();
}

/// 多选页的三个动作阶段。
enum _ProtoMoveStage {
  /// 常规多选：栏上是「移动 / 复制 / 删除」。
  selecting,

  /// 点了「移动」：分组条进入**选目标**态，栏变成「确定」。
  pickingMove,

  /// 点了「复制」：同上，只是语义不同。
  pickingCopy,
}

class _MultiSelectPageState extends State<_MultiSelectPage>
    with SingleTickerProviderStateMixin {
  /// 多选里的两个夹（E-Hentai 组 3 个中选 2 个，留 1 个未选中做对比）。
  static const Set<String> _selected = <String>{'同人 CG', '画集'};

  _ProtoMoveStage _stage = _ProtoMoveStage.selecting;

  /// 就地选中的目标分组。null = 还没选，此时所有分组都在闪。
  String? _targetGroupId;

  /// 呼吸动画：提示"这些分组都可以点"。单程 1300ms（往返 2600ms）。
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1300),
  );

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  bool get _picking => _stage != _ProtoMoveStage.selecting;

  void _enterPicking(_ProtoMoveStage stage) {
    setState(() {
      _stage = stage;
      _targetGroupId = null;
    });
    _pulse.repeat(reverse: true);
  }

  void _pickTarget(String groupId) {
    setState(() => _targetGroupId = groupId);
    // 选中即停闪（用户要求：选中了就不闪）。
    _pulse.stop();
    _pulse.value = 1;
  }

  void _cancelPicking() {
    setState(() {
      _stage = _ProtoMoveStage.selecting;
      _targetGroupId = null;
    });
    _pulse.stop();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final group = _groupOf(_gEh);
    return ColoredBox(
      color: scheme.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 背景页只到操作区，分组条与网格由本屏自己给（需要多选栏插在中间）。
          const _FavoritesBackdrop(showGrid: false, showTabStrip: false),
          // 分组条：常规态是「切换当前组」；选目标态就地变「选目标」，
          // 不再弹 move-picker / copy-picker 两个浮层。
          _ProtoPickableGroupBar(
            selectedGroupId: _gEh,
            picking: _picking,
            targetGroupId: _targetGroupId,
            pulse: _pulse,
            onPick: _pickTarget,
          ),
          _ProtoSelectionBar(
            count: _selected.length,
            stage: _stage,
            hasTarget: _targetGroupId != null,
            onMove: () => _enterPicking(_ProtoMoveStage.pickingMove),
            onCopy: () => _enterPicking(_ProtoMoveStage.pickingCopy),
            onCancelPicking: _cancelPicking,
          ),
          Padding(
            // 历史网格参数：maxCrossAxisExtent 360 / mainAxisExtent 48 / 间距 8，
            // 页面左右各 12。390 宽下正好两列。
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final folder in group.folders)
                  SizedBox(
                    width: (390 - 24 - 8) / 2,
                    child: _ProtoSelectableFolderCard(
                      folderName: folder.name,
                      count: folder.count,
                      selected: _selected.contains(folder.name),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// PROTOTYPE: 仅供预览，未落 lib。
///
/// 可「就地选目标」的分组条——用来**替代 `move-picker` / `copy-picker` 两个弹窗**。
///
/// 交互口径（用户提出）：
/// - 进入选目标态后，每一枚分组都带主题色描边；
/// - 还没选任何目标时，所有描边**闪烁**，提示"这里可以点"；
/// - 点中某组 → 该组描边常亮 + 浅主色底，其余停止闪烁降为半亮；
/// - 下方栏的动作按钮改为「确定」。
///
/// 形态沿用探索页 `TabBar`（isScrollable + start + 42 高），只在文字外包一层
/// 描边，所以常规态/选目标态**布局量不变**，切换时分组条不会跳。
class _ProtoPickableGroupBar extends StatelessWidget {
  const _ProtoPickableGroupBar({
    required this.selectedGroupId,
    required this.picking,
    required this.targetGroupId,
    required this.pulse,
    required this.onPick,
  });

  final String selectedGroupId;
  final bool picking;
  final String? targetGroupId;
  final Animation<double> pulse;
  final ValueChanged<String> onPick;

  /// 选目标态单枚页签的外层高度。
  ///
  /// 探索页 `Tab` 是 `height: 42`，文字在其中垂直居中，所以文字块上下各
  /// 约有 (42 − 20) / 2 = 11 的余量。呼吸框要比页签矮一点（留出"呼吸"的
  /// 空间感），取上下各 8；指示条压在页签底边、与呼吸框底边相接。
  ///
  /// 40 = 文字 20 + 框上下各 8 + 描边 2.8 之外，仍保留原 42 附近的观感。
  static const double _tabHeight = 42;

  /// 常规态的页签高度，与探索页 `TabBar` 的 `Tab(height: 42)` 一致。
  static const double _idleTabHeight = 42;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    // **两态共用同一套宽度算法**（验证用例 `check: group bar geometry is
    // stable across modes` 守着）：页签宽 = 文字宽（`TextPainter` 量、带 0.5
    // 安全余量）+ 两端各 16。常规态不再让 `TabBar` 自己按 `kTabLabelPadding`
    // 算（那会得到文字宽 + 32 的另一份等价但可能差亚像素的结果），而是把
    // `labelPadding` 归零、宽度由这里显式给出，于是两态 rect 逐像素一致、
    // 切换模式时分组条不跳。

    // 常规态：仍是探索页那套 `TabBar`（切换到当前分组），只是宽度由外层给。
    //
    // 两侧的 16 内边距必须**自己补**：`TabBar(padding:)` 的默认值只有
    // `isScrollable` 时才有非零值，而选目标态（`ListView`）用了
    // `EdgeInsets.symmetric(horizontal: 16)`。两边都给 16，两态 x 才对齐
    // （否则会有恒定 16px 的横移，切换模式时分组条会跳）。
    if (!picking) {
      final initialIndex = _groups.indexWhere((g) => g.id == selectedGroupId);
      return DefaultTabController(
        length: _groups.length,
        initialIndex: initialIndex < 0 ? 0 : initialIndex,
        child: TabBar(
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          // 宽度统一由 `_tabWidthOf` 给，TabBar 自己不再加 16+16。
          labelPadding: EdgeInsets.zero,
          indicatorAnimation: TabIndicatorAnimation.elastic,
          tabs: <Widget>[
            for (final group in _groups)
              Tab(
                height: _idleTabHeight,
                child: KeyedSubtree(
                  key: _tabKeyFor(group.id),
                  child: SizedBox(
                    width: _tabWidthOf(context, group),
                    child: Center(
                      child: Text(
                        group.label,
                        maxLines: 1,
                        softWrap: false,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    // 选目标态：**不能用 `TabBar`**。`TabBar` 会把页签包进它自己的 `Tab` 并
    // 消化点击（只切它自己的 controller），`onPick` 永远收不到；而且它会自己
    // 画下划线，与我们要的两条指示条叠成双线。这里改成等价的横向行布局，
    // 宽度用同一个 `_tabWidthOf`。
    //
    // 高度用固定值：`ListView` 是惰性视口，不能包 `IntrinsicHeight`
    // （会抛 "RenderViewport does not support returning intrinsic dimensions"）。
    // 计一条底边线（1dp）——`Container` 的 border 会占内部高度，所以外高
    // 要把这 1dp 算进去，否则页签内容会被压掉 1px 并抛 RenderFlex overflow。
    return Container(
      height: _tabHeight + 1,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
      ),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        // 左右 16 与探索页 `TabBar` 的 padding 对齐；组间 0（页签紧挨着排，
        // 间距由各自的宽度本身提供，与常规态一致）。
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: _groups.length,
        separatorBuilder: (_, __) => const SizedBox(width: 0),
        itemBuilder: (context, index) {
          final group = _groups[index];
          return GestureDetector(
            onTap: () => onPick(group.id),
            behavior: HitTestBehavior.opaque,
            // 与常规态同一个 Key、同一套宽度：测量用例据此做两态对比。
            child: KeyedSubtree(
              key: _tabKeyFor(group.id),
              child: _tab(context, group),
            ),
          );
        },
      ),
    );
  }

  /// 页签宽度（两态共用，唯一真相）。
  ///
  /// `TextPainter.width` 是精确排版宽度，容器内宽只要与它相等或差一个浮点
  /// 误差就会断行（此前实测「默认」被拆成两行），所以加 0.5 安全余量。
  static double _tabWidthOf(BuildContext context, _GroupSpec group) {
    final labelStyle =
        Theme.of(context).textTheme.bodyMedium ?? const TextStyle(fontSize: 14);
    final painter = TextPainter(
      text: TextSpan(text: group.label, style: labelStyle),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final width = painter.width + 0.5 + kTabLabelPaddingHorizontal * 2;
    painter.dispose();
    return width;
  }

  /// 探索页 `TabBar` 的页签左右内边距（`kTabLabelPadding` = horizontal 16）。
  static const double kTabLabelPaddingHorizontal = 16;

  /// 每枚页签的稳定 Key（两态共用），供 `testWidgets` 里的几何对比取 rect。
  static Key _tabKeyFor(String groupId) => ValueKey<String>('group-tab-$groupId');

  /// 对外暴露同一套 Key，供测量用例按 groupId 取 rect。
  static Key tabKeyFor(String groupId) => _tabKeyFor(groupId);

  Widget _tab(BuildContext context, _GroupSpec group) {
    final scheme = Theme.of(context).colorScheme;
    // 显式禁掉换行：`TextPainter` 量出的宽度是精确值，容器内宽只要少一点点
    // 就会把「默认」拆成两行。这里让文字永远单行，容器宽度按同一套样式给出。
    final label = Text(group.label, maxLines: 1, softWrap: false);
    // 常规态：就是普通页签文字，不加任何装饰。
    if (!picking) return label;

    final isTarget = group.id == targetGroupId;
    // 「原本所在的分组」= 进入选目标前的当前分组，它下面保留自己的指示条。
    final isOrigin = group.id == selectedGroupId;

    return AnimatedBuilder(
      animation: pulse,
      builder: (context, child) {
        // **呼吸**感（不是生硬的闪烁）：正弦曲线驱动描边不透明度，峰谷之间
        // 平滑过渡。pulse.value 是 0→1→0 的线性往返，套 sin 后两端速度
        // 自然放慢，观感接近"吸气-呼气"。
        //
        // 幅度取 0.25 → 0.60（不是 0.30–0.85）：选目标时用户要读清组名再
        // 决定点哪个，框太亮会抢文字的注意力。目标是"能看出在动，但不干扰
        // 阅读"。也不给底色做呼吸——那会让四个框像四个按钮在闪，更吵。
        //
        // 相位映射用 `cos(π)` 而不是 `cos(2π)`：controller 是
        // `repeat(reverse: true)`，相位本身已经走完 0→1→0，套 π 才是
        // 单程 1300ms 一次"淡→浓"、往返 2600ms 一个完整呼吸周期；
        // 套 2π 会在一次往返里明暗两次，感知周期缩成 1300ms。
        //
        // 与 `lib/components/group_tab_bar.dart` 的 `_breathAlphaOf` 同口径：
        // `0.5 − 0.5·cos(π·phase)`，2600ms 一次完整明暗。
        final breath = 0.5 - 0.5 * math.cos(pulse.value * math.pi);

        final bool breathing = targetGroupId == null;
        final double borderAlpha =
            breathing ? 0.25 + breath * 0.35 : 0.25;

        // 指示条：M3 TabBar 下划线的同一形态（3 高、主色）。
        // - **呼吸态（还没选目标）**：一个都不画。此时还没有任何选择，
        //   先画一条会与"请你选一个"自相矛盾；
        // - **选中之后**：目标组实心、原分组半亮，其余不画。
        final double indicatorAlpha = !breathing
            ? (isTarget
                ? 1
                : isOrigin
                    ? 0.45
                    : 0)
            : 0;

        // 框的规则（用户："有选中也就是有指示器的就闪烁直接常驻框选"）：
        // - 有指示条的组（目标 / 原分组）→ **常驻框选**，不参与呼吸；
        // - 看得到指示条就不再忽明忽暗，否则"已定"和"待选"会读混。
        final bool hasIndicator = indicatorAlpha > 0;
        final double effectiveBorderAlpha =
            hasIndicator ? 1 : borderAlpha;

        // 布局：宽度由外层 `_tabWidthOf` 统一给出（两态同源），这里只排
        // 呼吸框的位置与指示条。
        final double tabWidth = _tabWidthOf(context, group);

        // 探索页 TabBar 的页签内边距：`kTabLabelPadding` = horizontal 16。
        const double labelPadding = kTabLabelPaddingHorizontal;
        // 呼吸框的上下留白：比页签的居中余量略小，框看起来"装得住"文字。
        const double framePadV = 5;
        // 指示条高度（M3 下划线 3 dp）。
        const double indicatorHeight = 3;
        // 呼吸框在页签内的**左右内缩**：页签紧挨着（间距 0），每个页签都画
        // 边框时两个框会粘成一片。各缩 2 之后相邻两框之间有 4 的净空。
        const double frameInsetH = 2;

        // 结构（用户要求"指示条可以占到底下去、和底边重合"）：
        //   呼吸框      ← 垂直居中，四周都有余量
        //   指示条 3dp  ← 贴页签**底边**，与呼吸框底边之间不留缝
        //
        // 用 `Stack` 而不是 `Column`：框居中、条贴底，两者位置互相独立，
        // 不需要靠加减高度去凑（用 Column 时任何 1dp 误差都会挤爆）。
        return SizedBox(
          width: tabWidth,
          height: _tabHeight,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: <Widget>[
              // 呼吸框：方框**直角**（用户要求）。
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: labelPadding - frameInsetH,
                  vertical: framePadV,
                ),
                decoration: BoxDecoration(
                  border: Border.all(
                    width: 1.4,
                    color: scheme.primary
                        .withValues(alpha: effectiveBorderAlpha),
                  ),
                ),
                // 让文字居中且不被拉伸
                child: Center(widthFactor: 1, child: child),
              ),
              // 指示条：**只跟文字同宽**（短于呼吸框），水平居中、贴在底边。
              // 文字宽 = 页签宽 − 两端各 16（`kTabLabelPadding`）。
              Positioned(
                left: labelPadding,
                right: labelPadding,
                bottom: 0,
                child: Container(
                  height: indicatorHeight,
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: indicatorAlpha),
                  ),
                ),
              ),
            ],
          ),
        );
      },
      child: label,
    );
  }
}

/// PROTOTYPE: 仅供预览，未落 lib。
///
/// 「保留现状卡片外观 + 角上叠选中标记」的多选卡片。
/// 卡片本体是**真实** `FavoriteGroupFolderTile`（`selected`/`selecting` 恒为
/// false，外观与收藏页完全一致）；选中标记是设计稿要的新能力，按 `.folder__check`
/// 画在左上角：主色实心圆 + 白色对勾。
class _ProtoSelectableFolderCard extends StatelessWidget {
  const _ProtoSelectableFolderCard({
    required this.folderName,
    required this.count,
    required this.selected,
  });

  final String folderName;
  final int count;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    // 选中态用**真实组件** `ComicSelectionFrame`（收藏夹 / 已下载 / 下载管理器
    // 三页同款的统一选中框）：只描边、不换底色、不换图标、不画勾。
    return ComicSelectionFrame(
      selected: selected,
      // 收藏页夹卡片圆角 12 → 选中框也用 12（组件注释：框与卡片同心）。
      radius: 12,
      child: _ProtoFolderRow(folderName: folderName, count: count),
    );
  }
}

/// PROTOTYPE: 仅供预览，未落 lib。
///
/// 收藏夹行卡片的**现状样式**（还原自 git `1362e97` 的 `_FolderTile`，
/// 与用户截图一致）：透明底、圆角 10、无描边、横向内边距 12，
/// 实心 `folder` 图标 24（secondary）+ 夹名 15 + 数量胶囊（primaryContainer、
/// minWidth 28、内边距 8/3、字号 12）。行高 48（历史网格 mainAxisExtent）。
class _ProtoFolderRow extends StatelessWidget {
  const _ProtoFolderRow({required this.folderName, required this.count});

  final String folderName;
  final int count;

  /// 与历史网格参数一致的行高。
  static const double rowHeight = 48;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return SizedBox(
      height: rowHeight,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: _noop,
        onLongPress: _noop,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: <Widget>[
              Icon(Icons.folder, size: 24, color: scheme.secondary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  folderName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 15),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                constraints: const BoxConstraints(minWidth: 28),
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '$count',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// PROTOTYPE: 仅供预览，未落 lib（真实 pager 的多选栏是私有 `_buildSelectionBar`）。
///
/// 多选栏两种形态（用户提出的「就地选目标」方案）：
/// - 常规：`primaryContainer` 底 + 左侧计数 + 右侧「移动 / 复制 / 删除」；
/// - 选目标：同一栏就地变成提示 + 「确定」（未选目标时禁用）。
///
/// 变的是按钮组，栏高与底色不变，所以分组条和网格不会跳。
class _ProtoSelectionBar extends StatelessWidget {
  const _ProtoSelectionBar({
    required this.count,
    required this.stage,
    required this.hasTarget,
    required this.onMove,
    required this.onCopy,
    required this.onCancelPicking,
  });

  final int count;
  final _ProtoMoveStage stage;
  final bool hasTarget;
  final VoidCallback onMove;
  final VoidCallback onCopy;
  final VoidCallback onCancelPicking;

  bool get _picking => stage != _ProtoMoveStage.selecting;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final actionLabel = stage == _ProtoMoveStage.pickingCopy ? '复制' : '移动';
    return Material(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.only(right: 8, top: 4, bottom: 4),
        child: Row(
          children: <Widget>[
            IconButton(
              onPressed: _picking ? onCancelPicking : _noop,
              tooltip: _picking ? '取消选目标' : '退出多选',
              icon: const Icon(Icons.close),
              color: scheme.onPrimaryContainer,
              visualDensity: VisualDensity.standard,
            ),
            Expanded(
              child: Text(
                _picking
                    ? (hasTarget
                        ? '选择要$actionLabel到的分组'
                        : '点上方分组选择目标')
                    : '已选择 $count 个收藏夹',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: scheme.onPrimaryContainer),
              ),
            ),
            if (!_picking) ...<Widget>[
              for (final action in <(IconData, String, VoidCallback)>[
                (Icons.drive_file_move_outline, '移动', onMove),
                (Icons.copy_all_outlined, '复制', onCopy),
                (Icons.delete_outline, '删除', _noop),
              ])
                TextButton.icon(
                  onPressed: action.$3,
                  icon: Icon(action.$1, size: 20),
                  label: Text(action.$2),
                  style: TextButton.styleFrom(
                    foregroundColor: scheme.onPrimaryContainer,
                    minimumSize: const Size(0, 44),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    visualDensity: VisualDensity.standard,
                  ),
                ),
            ] else
              // 选目标态：主按钮变成「确定」，未选目标时禁用。
              //
              // 显式给主色底 + 白字：栏底本身就是 primaryContainer，
              // `FilledButton` 默认也取 primary，两层主色叠在一起会糊成一片、
              // 文字对比度不明。这里用实心 primary + onPrimary，与底部主按钮
              // 同一套语言，落在浅底上边界清楚。
              FilledButton(
                onPressed: hasTarget ? _noop : null,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(88, 40),
                  visualDensity: VisualDensity.standard,
                  backgroundColor: scheme.primary,
                  foregroundColor: scheme.onPrimary,
                  disabledBackgroundColor: scheme.primary.withValues(alpha: 0.12),
                  disabledForegroundColor:
                      scheme.onPrimaryContainer.withValues(alpha: 0.5),
                ),
                child: const Text('确定'),
              ),
          ],
        ),
      ),
    );
  }
}

/// PROTOTYPE: 仅供预览，未落 lib。
///
/// 呼吸动画的**独立预览条**：只含「分组条 + 多选栏」两块，用于导出 GIF 帧。
/// 复用的是 `_MultiSelectPageState` 里的同一套组件（`_ProtoPickableGroupBar`
/// + `_ProtoSelectionBar`），所以动图展示的就是真实状态下的样子，不是另画一份。
class _ProtoBreathingBarPreview extends StatefulWidget {
  const _ProtoBreathingBarPreview();

  @override
  State<_ProtoBreathingBarPreview> createState() =>
      _ProtoBreathingBarPreviewState();
}

class _ProtoBreathingBarPreviewState extends State<_ProtoBreathingBarPreview>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    // 呼吸单程 1300ms（往返 2600ms）。演变：800 → 1100（用户说太快）
    // → 1300（用户要求再慢 200ms）。与 `_MultiSelectPageState._pulse` 同步。
    duration: const Duration(milliseconds: 1300),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ColoredBox(
      color: scheme.surface,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _ProtoPickableGroupBar(
            selectedGroupId: _gEh,
            picking: true,
            // null = 还没选目标 → 全体呼吸（正是要展示的那个状态）。
            targetGroupId: null,
            pulse: _pulse,
            onPick: _ignoreString,
          ),
          const _ProtoSelectionBar(
            count: 2,
            stage: _ProtoMoveStage.pickingMove,
            hasTarget: false,
            onMove: _noop,
            onCopy: _noop,
            onCancelPicking: _noop,
          ),
        ],
      ),
    );
  }
}

// ───────────────────────── 菜单件（真实 showMenu）─────────────────────────

/// 菜单头：设计稿的 `.menu__head`（对象类型 + 名称 + 数量）。
/// 真实应用没有菜单头，本轮按设计稿原型补上（禁用项，不参与交互）。
PopupMenuEntry<void> _menuHeader(String text) {
  return PopupMenuItem<void>(
    enabled: false,
    height: 40,
    child: Builder(
      builder: (context) => SizedBox(
        width: 200,
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
      ),
    ),
  );
}

/// 菜单尾部小字（例如删除分组的后果）。
PopupMenuEntry<void> _menuNote(String text) {
  return PopupMenuItem<void>(
    enabled: false,
    height: 36,
    child: Builder(
      builder: (context) => SizedBox(
        width: 200,
        child: Text(
          text,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
      ),
    ),
  );
}

/// 菜单项：图标 18 + 文案 + 可选右侧说明；危险项用主题 error 色。
PopupMenuEntry<void> _menuItem(
  IconData icon,
  String label, {
  String? hint,
  bool danger = false,
}) {
  return PopupMenuItem<void>(
    height: 44,
    child: Builder(
      builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        final color = danger ? scheme.error : scheme.onSurface;
        return SizedBox(
          width: 200,
          child: Row(
            children: <Widget>[
              Icon(icon, size: 18, color: color),
              const SizedBox(width: 12),
              Text(label, style: TextStyle(fontSize: 14, color: color)),
              if (hint != null) ...<Widget>[
                const Spacer(),
                Text(
                  hint,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ],
          ),
        );
      },
    ),
  );
}

// ───────────────────── 分组栏（探索页同款，原型）─────────────────────
//
// PROTOTYPE: 仅供预览，未落 lib。
//
// 用户明确要求：分组栏用**探索页那种样式**（文字页签 + M3 下划线），不是收藏页
// 现在的胶囊 chip 条。这里直接照抄探索页来源页签的真实参数
// （`explore_source_pager.dart` L263-281）：
//
//   TabBar(isScrollable: true, tabAlignment: TabAlignment.start,
//          tabs: [Tab(height: 42, text: label)])
//
// 唯一差别是本原型不接 controller（只出静态选中态）。

class _ProtoGroupTabBar extends StatelessWidget {
  const _ProtoGroupTabBar({required this.selectedGroupId});

  final String selectedGroupId;

  @override
  Widget build(BuildContext context) {
    final initialIndex = _groups.indexWhere((g) => g.id == selectedGroupId);
    return DefaultTabController(
      length: _groups.length,
      initialIndex: initialIndex < 0 ? 0 : initialIndex,
      child: TabBar(
        isScrollable: true,
        tabAlignment: TabAlignment.start,
        tabs: <Widget>[
          for (final group in _groups) Tab(height: 42, text: group.label),
        ],
      ),
    );
  }
}



void _noop() {}

void _ignoreString(String _) {}

void _ignoreBool(bool? _) {}

void _ignoreIntSet(Set<int> _) {}

// ─────────────────────────────────────────────────────────────────────────────
// DSH「单文件预览」入口
//
// 这个文件是从 favorite_ops_dart_preview_test.dart 复制出来的**隔离副本**：
// 只把 main() 换成 runApp，渲染其中一屏；原来的 testWidgets 保留但不再被调用
// （改名 testMain，避免和新入口冲突）。
//
// 用法：flutter run -d windows -t test/preview/_single/preview.dart
// 换一屏：改下面的 home:。
// ─────────────────────────────────────────────────────────────────────────────
void main() => runApp(const MaterialApp(home: _ProtoPanelPage()));

