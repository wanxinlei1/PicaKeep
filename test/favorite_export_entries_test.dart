// 26 计划 F7 定向验收：本地收藏的「导出清单」入口（C3）与字段页跳转（C4）。
//
// ## 覆盖什么
//
// 1. **C3 入口接入**：夹内漫画多选后打开「…」，卡片面板里的操作行顺序必须是
//    下载选中 → 更新信息 → 导出清单（多一项、少一项或顺序颠倒都算回归）。
//    2026-11-29 起该入口由 `PopupMenuButton`（系统下拉菜单）换成与引导页主题
//    弹窗同款的圆角卡片面板（共享 `LibraryViewSelectorPanelBody` /
//    `LibraryViewSelectorTile` 行）。2026-11-30 真机反馈「面板固定贴屏幕右上角、
//    与『更多』按钮错位」后，定位改走 `showLibraryCommandMenu`（`showMenu` 锚点
//    路由）；本文件同时钉住「贴按钮定位」与「不再自建 `Dialog`」两条换型回归。
// 2. **0 选中禁用**：多选态里把唯一选中项取消后，「导出清单」必须保持
//    `enabled == false`——这是 `_selectedNum == 0` 时的保护分支，否则空清单会
//    被推去字段页。禁用行点了既不执行也不关闭面板（该行 `onTap` 被置空）。
// 3. **C4 跳转**：有选中时点「导出清单」必须打开 `DownloadExportFieldConfigPage`，
//    且选中条目已被快照成导出请求（用字段页实际持有的 requests 断言长度）。
//
// ## 为什么第 3 条用「预置选中」而不是长按
//
// 第 1、2 条走真实用户链路（长按进多选 → 点卡片取消选中）。第 3 条不依赖
// 「批量下载准备」是否做完：面板里「导出清单」的 `enabled` 含
// `!_batchDownloadSession.isPreparing`，而 prepare 是真实 IO + 网络/本地库链路，
// 在 fake-async 里完成时机不可控。生产宿主 `main_favorites_page.dart` 本来就把
// 自己持有的 `_selectedComics` 交给本组件（L2072-2081），重建/切夹后非空列表即
// 恢复多选态；因此这里直接预置一条与库内条目相等（`FavoriteItem` 按
// target+type 判等）的选中项，既覆盖真实的「恢复多选」路径，又让断言确定。
//
// ## 不覆盖
//
// - **网络收藏**（`NetworkFavoriteWidget`）的导出入口：本文件只测本地收藏页。
//   网络页「底栏按钮 → `_exportSelectedFavoritesManifest` → 字段页」的页面级
//   链路**未在这里验证**；其组件入口与请求转换分别由
//   `batch_download_action_bar_export_test.dart`、`favorite_export_adapter_test.dart`
//   覆盖，但那是另一处入口，不能据此说网络页接线已被覆盖。
// - 真正的清单生成 / 分享（`DownloadExportProgressPage`）：F7 只验入口，导出
//   核心与投递由 `download_export_page_test.dart` 等既有测试负责。
//
// 环境照抄 `test/local_favorites_selection_frame_test.dart`：真实
// `LocalFavoritesManager`（隔离临时根 + 真实 sqlite）+ 真实页面。首屏和异步跳转
// 统一用 `_until` + `_flush`（`runAsync` 让真实事件循环跑一会儿），**不要**用
// `pumpAndSettle` 等它们；只有面板/路由的有限时长进出场动画才用 `pumpAndSettle`。
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/download_export/download_export_page.dart';
import 'package:picakeep/components/library_view_selector.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// 与库内条目判等（target+type）的夹具；type 9999 是未知来源，批量下载准备会
/// 很快落到「该条目没有本地下载，且其来源暂不支持在线打开」的失败分支，不产生
/// 真实网络请求。
FavoriteItem _item(String target) => FavoriteItem(
      target: target,
      name: '收藏条目 $target',
      coverPath: '',
      author: '',
      type: const FavoriteType(9999),
      tags: const <String>[],
    );

Widget _app(Widget body) => MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: ThemeData(colorSchemeSeed: Colors.purple),
      home: Scaffold(body: body),
    );

Future<void> _flush(WidgetTester tester, [int count = 1]) async {
  for (var i = 0; i < count; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _until(
    WidgetTester tester, bool Function() ready, String reason) async {
  for (var i = 0; i < 350 && !ready(); i++) {
    await _flush(tester);
  }
  expect(ready(), isTrue, reason: reason);
}

/// 打开「…」卡片面板并等它完成进场动画。
Future<void> _openMoreMenu(WidgetTester tester) async {
  await tester.tap(find.byIcon(Icons.more_horiz));
  await tester.pumpAndSettle();
}

/// 点面板外的遮罩关闭面板（与既有收藏页测试同一做法）。
///
/// 面板走 `showMenu` 锚点路由：`_PopupMenuRoute` 的遮罩 `barrierColor` 为 null、
/// `barrierDismissible` 为 true，所以点面板外与旧弹出菜单/透明 `Dialog` 一样会关闭。
Future<void> _dismissMenu(WidgetTester tester) async {
  await tester.tapAt(const Offset(8, 8));
  await tester.pumpAndSettle();
}

/// 按面板里从上到下的顺序读出每个操作行的文字与可用状态。
///
/// 用共享行组件 `LibraryViewSelectorTile` 自身而不是 y 坐标判序：面板进场动画 /
/// 窗口缩放都不影响树序，而 y 坐标会。页面里的行泛型是私有枚举，测试按
/// `LibraryViewSelectorTile<Object?>` 做 `is` 判定即可命中（Dart 泛型协变）。
List<({String label, bool enabled})> _morePanelRows(WidgetTester tester) {
  final finder = find.byWidgetPredicate(
    (widget) => widget is LibraryViewSelectorTile<Object?>,
  );
  return [
    for (final tile
        in tester.widgetList<LibraryViewSelectorTile<Object?>>(finder))
      (label: tile.entry.label, enabled: tile.entry.enabled),
  ];
}

/// 「更多操作」面板的矩形。
///
/// 面板走 `showMenu` 锚点路由：整张卡片放在**一个** `PopupMenuItem`
/// （`enabled: false`，自身不参与选中）里，取它的矩形就等于面板矩形。页面里的
/// 命令枚举是私有的，测试不能写 `PopupMenuItem<私有枚举>`，所以用 predicate 按
/// 类型判断（`is PopupMenuItem` 对任意泛型实参都成立）。
Rect _morePanelRect(WidgetTester tester) => tester.getRect(
      find.byWidgetPredicate((widget) => widget is PopupMenuItem),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final manager = LocalFavoritesManager();
  final oldPaths = PathProviderPlatform.instance;
  late Directory workspace;
  late Directory root;
  late Directory downloadRoot;
  late List<String> settings;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
      );
    }
    workspace =
        await Directory.systemTemp.createTemp('pk26_f7_export_workspace_');
    // 页面链路会读 `App.dataPath`；widget 测试没有 path_provider 插件通道，
    // 用假实现 + `App.init(dataPathOverride:)` 把它指到临时目录。
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    await ComicSource.init();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = oldPaths;
    // App 单例（local_favorite.db / 本地库缓存）会继续持有该目录下的文件句柄，
    // Windows 上删除会抛 PathAccessException；临时目录交给系统清理即可。
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } on FileSystemException {
      // ignore: avoid_print
      print('[F7] workspace 仍被 App 单例占用，跳过删除：${workspace.path}');
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    settings = List<String>.of(appdata.settings);
    // 固定成英文，避免标签翻译给卡片带来额外的真实异步与文本差异。
    appdata.settings[50] = 'en';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '{}';
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    root = await Directory(p.join(
            workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    downloadRoot = await Directory(p.join(workspace.path, 'dl')).create();
    // 让页面链路里的 `resolveCurrentDownloadPath()` 指到空目录
    // （不落到 path_provider，也不去扫真实下载）。
    appdata.settings[22] = downloadRoot.path;
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    await LocalFavoriteGroupService.instance.debugReset();
    await manager.init(dataRoots: [root.path]);
    // 建夹/加条目都是持久完成 Future，必须 await，否则断言跑在写入之前。
    await manager.createFolder('t');
    await manager.addComic('t', _item('1472970'));
  });

  tearDown(() async {
    // 顺序是硬约束：先让组服务 settle 在飞操作并关库，再关 legacy 句柄。
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    // 封面账本只关本次真的开过的那份（不存在就不新建）。
    if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
        .exists()) {
      await closeCoverLifecycleFixture();
    }
    setManagedDataRootOverride(null);
    appdata.settings
      ..clear()
      ..addAll(settings);
    if (await root.exists()) await root.delete(recursive: true);
  });

  testWidgets('本地收藏多选「更多」面板行顺序为下载选中、更新信息、导出清单', (tester) async {
    final selected = <FavoriteItem>[];
    await tester.pumpWidget(
        _app(ComicsPageView(folder: 't', selectedComics: selected)));
    await _until(tester, () => find.text('收藏条目 1472970').evaluate().isNotEmpty,
        '本地收藏条目应真实渲染');

    await tester.longPress(find.text('收藏条目 1472970'));
    await _flush(tester, 20);
    expect(selected, hasLength(1), reason: '长按应进入多选并选中该条目');
    expect(find.byIcon(Icons.more_horiz), findsOneWidget,
        reason: '多选工具栏的「更多」入口应出现');

    await _openMoreMenu(tester);
    final rows = _morePanelRows(tester);
    expect([for (final row in rows) row.label], ['下载选中', '更新信息', '导出清单'],
        reason: '26 计划 C3：导出清单必须接在「更新信息」之后，且不得增项/减项');

    await _dismissMenu(tester);
    expect(find.byType(LibraryViewSelectorPanelBody), findsNothing,
        reason: '点遮罩应关闭面板');
    expect(tester.takeException(), isNull);
  });

  testWidgets('点「更多操作」弹出卡片面板：标题 + 三行，且不再是下拉菜单', (tester) async {
    final selected = <FavoriteItem>[];
    await tester.pumpWidget(
        _app(ComicsPageView(folder: 't', selectedComics: selected)));
    await _until(tester, () => find.text('收藏条目 1472970').evaluate().isNotEmpty,
        '本地收藏条目应真实渲染');

    await tester.longPress(find.text('收藏条目 1472970'));
    await _flush(tester, 20);
    expect(selected, hasLength(1), reason: '长按应进入多选');
    expect(find.byType(LibraryViewSelectorPanelBody), findsNothing,
        reason: '未点「更多」前不应有面板');

    await _openMoreMenu(tester);
    // 换型的硬契约：与引导页主题弹窗同款观感的圆角卡片面板（共享内容组件 +
    // `showMenu` 锚点路由），而不是系统尖角下拉菜单。
    expect(find.byType(LibraryViewSelectorPanelBody), findsOneWidget,
        reason: '点「更多操作」必须弹出共享卡片面板');
    expect(find.text('更多操作'), findsOneWidget,
        reason: '面板需要「更多操作」标题行（12px / onSurfaceVariant）');
    expect(_morePanelRows(tester), hasLength(3),
        reason: '面板必须完整列出三项操作，不因禁用而隐藏');

    // 视觉契约（用户点名「照引导页主题弹窗」）：面板 = 圆角 18、`surface` 底色、
    // 浮起 3；行高 ≥ 52；标题 12px / `onSurfaceVariant` / `w500`；行内图标 19。
    // 数值一旦被改回系统菜单样式，用户会立刻看出来，所以钉在测试里。
    //
    // 面板外壳现在由 `showMenu` 路由的 `Material` 承担（不再自建 `Dialog`），
    // 这里按共享内容组件的最近 `Material` 祖先取它，断言与档位面板同一套常量。
    final panelBody = find.byType(LibraryViewSelectorPanelBody);
    final colors = Theme.of(tester.element(panelBody)).colorScheme;
    final panelMaterial = tester.widget<Material>(
      find.ancestor(of: panelBody, matching: find.byType(Material)).first,
    );
    expect(
      (panelMaterial.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(libraryViewSelectorPanelRadius),
      reason: '面板圆角必须是 18（引导页主题弹窗同款）',
    );
    // 「灰灰的没有质感」的根因契约：M3 菜单/`Dialog` 默认底色偏灰，与行内图标块
    // 的 `surfaceContainerHighest` 几乎同色，整块会糊成一片灰板。`showMenu` 传的
    // `color` 必须是 `surface`；浮起高度与档位面板（M3 菜单默认 elevation 3）一致。
    expect(panelMaterial.color, colors.surface,
        reason: '面板底色必须是 surface，不能用菜单默认的偏灰底色');
    expect(panelMaterial.elevation, libraryViewSelectorPanelElevation,
        reason: '浮起高度必须是 3（与档位面板一致）');

    // 定位契约（2026-11-30 用户真机反馈的原始症状）：面板必须贴住「更多」按钮，
    // 而不是固定贴屏幕右上角。期望值用与锚点无关的布局事实算：多选工具条是满宽
    // `Row`（关闭 + Expanded 计数 + 移动 + 复制 + 更多 + 删除），每个按钮 48dp；
    // 「更多」右边还有「删除」⇒ 面板右边缘 = 屏宽 − 48。旧实现（`Alignment
    // .topRight` + right inset 12）会是屏宽 − 12，比按钮右移 36dp —— 用户看到的
    // 就是「面板跑到右上角、和按钮错位」。
    final moreButton = tester.getRect(
      find.widgetWithIcon(IconButton, Icons.more_horiz),
    );
    final panelRect = _morePanelRect(tester);
    expect(
      panelRect.top,
      closeTo(moreButton.bottom + libraryViewSelectorPanelAnchorGap, 1),
      reason: '面板顶边必须贴在实际「更多」按钮下方（+4），而不是固定在屏顶',
    );
    expect(panelRect.right, closeTo(moreButton.right, 1),
        reason: '面板右边缘必须水平对齐「更多」按钮');
    final screenWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    expect(panelRect.right, closeTo(screenWidth - 48, 1),
        reason: '「更多」右边还有一个 48dp 的删除按钮 ⇒ 按钮右边缘 = 屏宽 − 48');
    expect(panelRect.right, lessThan(screenWidth - 20),
        reason: '面板不得固定贴屏幕右侧（真机反馈的错位症状）');
    final title = tester.widget<Text>(find.text('更多操作'));
    expect(title.style?.fontSize, 12, reason: '标题行 12px');
    expect(title.style?.fontWeight, FontWeight.w500, reason: '标题行 w500');
    expect(title.style?.color, colors.onSurfaceVariant,
        reason: '标题行 onSurfaceVariant');

    final rowFinder = find.byWidgetPredicate(
      (widget) => widget is LibraryViewSelectorTile<Object?>,
    );
    // 命令菜单不是单选项：所有行都必须按未选中渲染（透明底、无勾）。一旦有人
    // 图省事传 `selected: true`，每一行都会铺 `secondaryContainer`，面板又回到
    // 「一块块灰底」的老观感。
    expect(
      tester
          .widgetList<LibraryViewSelectorTile<Object?>>(rowFinder)
          .every((tile) => !tile.selected),
      isTrue,
      reason: '「更多操作」是命令菜单，没有当前选中项，行必须全部 selected=false',
    );
    expect(
      find.descendant(
        of: rowFinder,
        matching: find.byIcon(Icons.check_circle_rounded),
      ),
      findsNothing,
      reason: '命令面板不得出现选中勾',
    );
    // 行外框宽度 = 面板宽（面板里 `Column` 是 stretch）；行内边距由共享行
    // `LibraryViewSelectorTile` 自己负责，不在本文件重复。
    //
    // 2026-11-30 用户真机反馈「更多操作」固定 280 太宽、要求「宽度减少一半」：
    // 面板宽度已改为按内容实测（公共算式 title/labels）。三个四字命令在默认字号
    // 下行宽 = 112 固定件 + 56 标签 + 8 呼吸 = 176；140 放不下四字（行固定件已占
    // 112，只剩 28），所以 176 就是「能放下四字 + 呼吸」的最小值。这里用同一算式
    // 算期望值，钉住面板真的等于算出来的宽度。
    final rowContext = tester.element(rowFinder.first);
    final expectedPanelWidth = libraryViewSelectorPanelWidthForLabels(
      context: rowContext,
      title: '更多操作',
      labels: const <String>['下载选中', '更新信息', '导出清单'],
    );
    expect(expectedPanelWidth, inInclusiveRange(170, 185),
        reason: '四字命令的实测宽度应落在 170–185（280 太宽、140 会折行）');
    expect(
        tester.getSize(rowFinder.first).width, closeTo(expectedPanelWidth, 0.5),
        reason: '面板/行宽度必须等于按内容实测的宽度');
    for (var i = 0; i < 3; i++) {
      expect(tester.getSize(rowFinder.at(i)).height,
          greaterThanOrEqualTo(libraryViewSelectorTileMinHeight),
          reason: '第 $i 行高不得低于 `libraryViewSelectorTileMinHeight`');
    }
    final rowIcons = tester.widgetList<Icon>(
        find.descendant(of: rowFinder.first, matching: find.byType(Icon)));
    expect(rowIcons.first.size, libraryViewSelectorIconSize,
        reason: '行内图标尺寸必须引用 `libraryViewSelectorIconSize`');
    expect(tester.takeException(), isNull);

    await _dismissMenu(tester);
    expect(find.byType(LibraryViewSelectorPanelBody), findsNothing,
        reason: '点面板外遮罩应关闭面板');
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地收藏 0 选中时「导出清单」面板行禁用且点了不关闭面板', (tester) async {
    final selected = <FavoriteItem>[];
    await tester.pumpWidget(
        _app(ComicsPageView(folder: 't', selectedComics: selected)));
    await _until(tester, () => find.text('收藏条目 1472970').evaluate().isNotEmpty,
        '本地收藏条目应真实渲染');

    await tester.longPress(find.text('收藏条目 1472970'));
    await _flush(tester, 20);
    expect(selected, hasLength(1), reason: '长按应进入多选');

    // 再点一次同一条目 = 取消选中；多选态本身保留（工具栏还在），只是选中数归零。
    // 53 号计划 C1 起，多选会同时出现同标题的队列通知胶囊；按卡片 Key 点击，避免
    // `find.text` 命中胶囊正文产生歧义。
    await tester.tap(find.byKey(const ValueKey('9999_1472970')));
    await _flush(tester, 20);
    expect(selected, isEmpty, reason: '再次点击应取消选中');
    expect(find.byIcon(Icons.more_horiz), findsOneWidget,
        reason: '取消选中后仍停留在多选态，才能验证 0 选中面板');

    await _openMoreMenu(tester);
    final rows = _morePanelRows(tester);
    final exportRow = rows.singleWhere((row) => row.label == '导出清单');
    expect(exportRow.enabled, isFalse, reason: '未选中任何条目时「导出清单」必须禁用（否则会推空清单）');
    // 同状态下另两项的禁用守卫一起守住，避免只改一项时漏掉一致性问题。
    expect(rows.singleWhere((row) => row.label == '更新信息').enabled, isFalse,
        reason: '0 选中时「更新信息」同样应禁用');
    expect(rows.singleWhere((row) => row.label == '下载选中').enabled, isFalse,
        reason: '0 选中时「下载选中」同样应禁用');

    // 禁用行视觉：文字与图标都降到 38% 透明度（共享行 `LibraryViewSelectorTile`
    // 的禁用渲染，与引导页/档位面板一致），不是只靠「点了没反应」让用户猜。
    final exportRowFinder = find.ancestor(
      of: find.text('导出清单'),
      matching: find.byWidgetPredicate(
        (widget) => widget is LibraryViewSelectorTile<Object?>,
      ),
    );
    final disabledTitle = tester.widget<Text>(
        find.descendant(of: exportRowFinder, matching: find.text('导出清单')));
    expect(
        disabledTitle.style?.color?.a, moreOrLessEquals(0.38, epsilon: 0.001),
        reason: '禁用行文字必须降透明度');
    final disabledIcon = tester.widget<Icon>(find
        .descendant(of: exportRowFinder, matching: find.byType(Icon))
        .first);
    expect(disabledIcon.color?.a, moreOrLessEquals(0.38, epsilon: 0.001),
        reason: '禁用行图标必须降透明度');

    // 禁用行的点击语义：不可执行、也不关闭面板（行 `onTap` 为 null）。若误关闭，
    // 用户点了没反应又得重新打开一次，等于把"禁用"变成了"消失"。
    await tester.tap(find.text('导出清单'));
    await tester.pumpAndSettle();
    expect(find.byType(LibraryViewSelectorPanelBody), findsOneWidget,
        reason: '点禁用行必须无反应：面板保持打开');
    expect(find.byType(DownloadExportFieldConfigPage), findsNothing,
        reason: '点禁用行不得把空清单推进导出字段页');

    await _dismissMenu(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('有选中时点「导出清单」打开导出字段配置页', (tester) async {
    // 生产宿主（main_favorites_page）重建/切夹时会把非空 selectedComics 交回
    // 本组件；这里等价复现该恢复路径，不依赖「批量下载准备」的完成时机。
    final selected = <FavoriteItem>[_item('1472970')];
    await tester.pumpWidget(
        _app(ComicsPageView(folder: 't', selectedComics: selected)));
    await _until(tester, () => find.text('收藏条目 1472970').evaluate().isNotEmpty,
        '本地收藏条目应真实渲染');
    await _until(tester, () => find.byIcon(Icons.more_horiz).evaluate().isNotEmpty,
        '非空选中列表应在多选态恢复工具栏');

    await _openMoreMenu(tester);
    final exportRow =
        _morePanelRows(tester).singleWhere((row) => row.label == '导出清单');
    expect(exportRow.enabled, isTrue, reason: '有选中时「导出清单」应可用');

    // 点可用行 → 面板先 `Navigator.pop` → 再 push 导出字段配置页（顺序是硬约束，
    // 否则被关掉的可能是新页面）。
    await tester.tap(find.text('导出清单'));
    await _until(
        tester,
        () => find.byType(DownloadExportFieldConfigPage).evaluate().isNotEmpty,
        '点击「导出清单」应 push 导出字段配置页');
    // 顺序硬约束：面板先关，再执行命令；否则 `Navigator.pop` 关掉的会是新页面。
    // 面板的退场动画要先跑完才会从树里移除，所以这里等它（不要用
    // `pumpAndSettle`：导出字段页内的动画不在本文件的允许等待范围内）。
    await _until(tester, () => find.byType(LibraryViewSelectorPanelBody).evaluate().isEmpty,
        '点可用行后面板必须先关闭（退场动画结束后不在树里）');
    final page = tester.widget<DownloadExportFieldConfigPage>(
        find.byType(DownloadExportFieldConfigPage));
    expect(page.requests, hasLength(1),
        reason: '选中条目必须被快照成一条导出请求（这里只有 1 条）');
    expect(page.requests.single.descriptor.id, '1472970',
        reason: '请求内容必须来自当前选中的收藏条目（清单 ID = FavoriteItem.target）');

    // C4 文档承诺「导出不退出多选」：返回后选中列表与多选工具栏必须还在，
    // 否则用户导出一次就被踢出多选，连续操作会断。
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(DownloadExportFieldConfigPage), findsNothing);
    expect(selected, hasLength(1), reason: '导出不得清空选中列表');
    expect(find.byIcon(Icons.more_horiz), findsOneWidget,
        reason: '返回后仍应停留在多选态');
    expect(tester.takeException(), isNull);
  });
}
