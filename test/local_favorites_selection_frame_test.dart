/// 065 · 收藏夹两处选中框迁移到 `ComicSelectionFrame` 后的**页面级**回归。
///
/// `local_favorite_tile_display_test.dart` 只直接构建 `LocalFavoriteTile`，
/// **不经过**页面里的选中容器；本文件补上这一层：
/// 真实 `LocalFavoritesManager`（隔离的临时 root + 真实 sqlite）→ `createFolder`
/// → `addComic` → pump 页面 → 长按选中 → 断言装饰参数。
///
/// 守的三条：
/// 1. 两处都是 `ComicSelectionFrame`：radius 12、margin 2/4、
///    border 1.2@75%、fill .14、无阴影无渐变；
/// 2. 选中后**卡片 Rect 不变**（旧 `AnimatedContainer` 的 `decoration` 会叠
///    1.2px padding，选中时内容被挤窄 1.2/边 —— 迁移后消失，这是修复不是回归）；
/// 3. 第二处（`LocalFavoritesFolder` 的 `ReorderableBuilder`）保留
///    `Key('${type.key}_${target}')` 挂在 `ComicSelectionFrame` 根上 —— 该包
///    强转 `key as ValueKey`，丢了会运行期 TypeError。
///
/// ⚠️ 不用 `pumpAndSettle`：页面 `_loading` 期的 `CircularProgressIndicator` 是
/// 无限动画，而真实 IO（sqlite/目录扫描）在 fake-async 里不会自己推进 ——
/// 这里统一用 [`_until`] + [`_flush`]（`runAsync` 让真实事件循环跑一会儿）。
library;

import 'dart:ffi';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/library_view_selector.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_sort.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/search_location.dart';
import 'package:picakeep/pages/share_plaza/plaza_picker.dart';
import 'package:picakeep/pages/share_plaza/plaza_store.dart';
import 'package:picakeep/pages/online_comic/chapter_download_selection.dart';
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

class _PicacgAdapter implements HttpClientAdapter {
  _PicacgAdapter(this.comicId);

  final String comicId;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    final path = options.uri.path;
    late final Object body;
    late final int status;
    if (path == '/comics/$comicId') {
      status = 200;
      body = {
        'data': {
          'comic': {
            '_id': comicId,
            'title': '批量选章作品',
            'epsCount': 2,
            'pagesCount': 0,
            'thumb': <String, String>{},
          },
        },
      };
    } else if (path == '/comics/$comicId/eps') {
      status = 200;
      body = {
        'data': {
          'eps': {
            'pages': 1,
            'docs': [
              {'title': '第一章'},
              {'title': '第二章'},
            ],
          },
        },
      };
    } else if (path == '/comics/$comicId/recommendation') {
      status = 200;
      body = {
        'data': {'comics': <Object>[]},
      };
    } else {
      status = 404;
      body = {'error': 'fixture endpoint not found'};
    }
    return ResponseBody.fromString(jsonEncode(body), status, headers: {
      'content-type': ['application/json'],
    });
  }

  @override
  void close({bool force = false}) {}
}

FavoriteItem _item(String target, {FavoriteType? type}) => FavoriteItem(
      target: target,
      name: '收藏条目 $target',
      coverPath: '',
      author: '',
      type: type ?? FavoriteType.jm,
      tags: const <String>[],
    );

Future<void> _flush(WidgetTester tester, [int count = 1]) async {
  for (var i = 0; i < count; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _tapIO(WidgetTester tester, Finder control) =>
    tester.runAsync(() => tester.tap(control));

Future<void> _until(
    WidgetTester tester, bool Function() ready, String reason) async {
  for (var i = 0; i < 350 && !ready(); i++) {
    await _flush(tester);
  }
  expect(ready(), isTrue, reason: reason);
}

BoxDecoration _frameDecoration(WidgetTester tester, Finder frame) {
  final box = tester.widget<DecoratedBox>(frame);
  return box.decoration as BoxDecoration;
}

Finder _frameDecorationOf(Finder frame) =>
    find.descendant(of: frame, matching: find.byType(DecoratedBox)).first;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
    );
  }

  final manager = LocalFavoritesManager();
  final oldPaths = PathProviderPlatform.instance;
  late Directory workspace;
  late Directory root;
  late Directory downloadRoot;
  late List<String> settings;

  setUpAll(() async {
    workspace =
        await Directory.systemTemp.createTemp('pk065_fav_frame_workspace_');
    // 页面链路会读 `App.dataPath`（Pixiv 目录探测）；widget 测试没有 path_provider
    // 的插件通道，用假实现 + `App.init(dataPathOverride:)` 把它指到临时目录。
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    await ComicSource.init();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = oldPaths;
    // App 单例（local_favorite.db / 本地库缓存）会继续持有该目录下的文件句柄，
    // Windows 上删除会抛 PathAccessException；临时目录交给系统清理即可，
    // 这里不把"删不掉"当成测试失败。
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } on FileSystemException {
      // ignore: avoid_print
      print('[065] workspace 仍被 App 单例占用，跳过删除：${workspace.path}');
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    settings = List<String>.of(appdata.settings);
    // 固定成英文，避免标签翻译带来的额外异步与文本差异。
    appdata.settings[50] = 'en';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '{}';
    // Pixiv 专属下载目录留空（默认位置），落在 `App.dataPath` 下的临时目录。
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    root = await Directory(p.join(
            workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    downloadRoot = await Directory(p.join(workspace.path, 'dl')).create();
    // 让页面里的 `resolveCurrentDownloadPath()` 指到空目录
    // （不落到 path_provider，也不去扫真实下载）。
    appdata.settings[22] = downloadRoot.path;
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    // 只为跨用例初始化：正常路径上一条 tearDown 已经复位过；这里再复位一次是为了
    // 把「上一例在 tearDown 中途失败/抛异常」留下的 `_disposed` 残留清掉，
    // 不动任何业务状态，也不碰 group journal。
    await LocalFavoriteGroupService.instance.debugReset();
    await manager.init(dataRoots: [root.path]);
    // 建夹与加条目都是持久完成 Future：测试也必须 await，否则断言会跑在
    // 写入之前（旧同步签名掩盖过这一点）。
    await manager.createFolder('t');
    await manager.addComic('t', _item('1472970'));
  });

  tearDown(() async {
    PicacgNetwork().dioFactoryOverride = null;
    // 顺序是硬约束：页面链路会让组服务在本例的 `root` 下开 sidecar（含 WAL），
    // 必须先让它 settle 在飞操作并**关库**，再关 legacy 句柄，最后复位单例。
    // `dispose()` 之后 `init()` 会直接以「收藏分组服务已关闭」失败，而下一例
    // 的 setUp 还要再 init，所以复位不能省。
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    // 封面侧只关**本次真的开过**的账本。`closeCoverLifecycleFixture()` 内部的
    // `CoverLifecycleStore.forCurrentRoot()` 会顺手把
    // `App.dataPath/cover_lifecycle/ledger.db` 打开（不存在就新建），无条件调用
    // 等于给没发布过封面的用例凭空造一份 DB 和句柄。这里按账本文件存在性判定，
    // 关的动作仍走 support，不复制它的收尾逻辑。
    if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
        .exists()) {
      await closeCoverLifecycleFixture();
    }
    setManagedDataRootOverride(null);
    appdata.settings
      ..clear()
      ..addAll(settings);
    // 不吞 `FileSystemException`：上面有任何句柄没关干净，就该让本例红在
    // 这一步并显示阶段，而不是靠 try/catch 洗成绿。
    if (await root.exists()) await root.delete(recursive: true);
  });

  testWidgets('主入口：选中后装饰符合设计规范，且卡片 Rect 不因选中变化', (tester) async {
    await tester.runAsync(() async {
      await manager.deleteComic('t', _item('1472970'));
      await manager.addComic(
        't',
        _item('1472970', type: const FavoriteType(9999)),
      );
    });
    final selected = <FavoriteItem>[];
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.purple),
      home: Scaffold(
        body: ComicsPageView(folder: 't', selectedComics: selected),
      ),
    ));
    await _until(
      tester,
      () => find.byType(ComicSelectionFrame).evaluate().isNotEmpty,
      '主入口必须用共享选中框组件（ComicSelectionFrame）',
    );

    final frame = find.byType(ComicSelectionFrame);
    expect(frame, findsOneWidget);

    // 未选中：装饰层常在但颜色透明（R13：不要用 findsNothing 判断未选中）。
    final idle = _frameDecoration(tester, _frameDecorationOf(frame));
    expect(idle.color!.a, 0);
    expect((idle.border! as Border).top.color.a, 0);
    expect((idle.border! as Border).top.width, 1.2,
        reason: '描边宽度必须常驻，否则选中瞬间会跳布局');

    final sizeBefore = tester.getSize(frame);
    expect(find.text('整理收藏'), findsNothing, reason: '长按直接进入原选择工具栏后不再需要独立整理入口');
    await tester.longPress(find.text('收藏条目 1472970'));
    await _flush(tester, 20);
    expect(selected.length, 1, reason: '长按必须真实选中该条目');
    expect(find.byIcon(Icons.drive_file_move_outline), findsOneWidget,
        reason: '新增下载入口不得移除原批量移动能力');
    expect(find.byIcon(Icons.copy_all_outlined), findsOneWidget,
        reason: '新增下载入口不得移除原批量复制能力');
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    expect(find.text('下载选中'), findsOneWidget);
    expect(find.text('更新信息'), findsOneWidget);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();

    final decoration = _frameDecoration(tester, _frameDecorationOf(frame));
    expect(decoration.borderRadius, BorderRadius.circular(12),
        reason: '收藏夹卡片圆角 12，框必须同心');
    final border = decoration.border! as Border;
    expect(border.top.width, 1.2);
    expect(border.top.color.a, moreOrLessEquals(0.75, epsilon: 0.001));
    expect(decoration.color!.a, moreOrLessEquals(0.14, epsilon: 0.001));
    expect(decoration.gradient, isNull, reason: '收藏夹选中框无渐变');
    expect(decoration.boxShadow, isNull, reason: '收藏夹选中框无阴影');

    // 选中不再挤压内容：旧 AnimatedContainer 会因 decoration 的 1.2px 把内容
    // 挤窄 1.2/边，迁移到 DecoratedBox 后卡片尺寸应逐像素不变。
    // （只比 Size：进多选态后顶部选择栏出现，整块会下移，但**尺寸**不得变化。）
    expect(tester.getSize(frame), sizeBefore,
        reason: '选中前后卡片尺寸必须完全相等（065 明确修掉的 1.2px 副作用）');

    expect(tester.takeException(), isNull);
  });

  testWidgets('右键提供选择入口，不可下载项仍可整理且选择可取消', (tester) async {
    final unsupported = _item(
      'local-only-unsupported',
      type: const FavoriteType(9999),
    );
    await tester.runAsync(() => manager.addComic('t', unsupported));
    final selected = <FavoriteItem>[];
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: Scaffold(
        body: ComicsPageView(folder: 't', selectedComics: selected),
      ),
    ));
    await _until(
      tester,
      () => find.text('收藏条目 local-only-unsupported').evaluate().isNotEmpty,
      '未知本地收藏应显示在内容列表中',
    );

    final tile = find.text('收藏条目 local-only-unsupported');
    await tester.tap(tile, buttons: kSecondaryMouseButton);
    await _flush(tester, 20);
    expect(find.text('多选下载'), findsOneWidget, reason: '普通态右键菜单提供与长按相同的下载选择入口');
    await tester.tap(find.text('多选下载'));
    await _flush(tester, 20);
    expect(selected, contains(unsupported), reason: '未知来源不能入队，但仍可移动、复制或删除');
    expect(find.byIcon(Icons.drive_file_move_outline), findsOneWidget);
    expect(find.byIcon(Icons.copy_all_outlined), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close).first);
    await tester.pumpAndSettle();
    expect(selected, isEmpty, reason: '关闭选择工具栏应清空当前选中项');
    await _flush(tester, 20);
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地收藏多章作品延后选章：取消保留选择，确认后入队', (tester) async {
    tester.view.physicalSize = const ui.Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const comicId = 'local-batch-chapter-fixture';
    final comic = _item(comicId, type: FavoriteType.picacg);
    await tester.runAsync(() => manager.addComic('t', comic));

    final source = ComicSource.require('picacg');
    final oldToken = source.data['token'];
    final oldSettings = List<String>.of(appdata.settings);
    // 本用例验证「多章作品延后选章」的下载入口；picacg 属于 R18 内置源，
    // 可见性开关默认关闭时会被候选链判为「R18 开关未打开」而不可用。
    // 显式打开可见性，保持用例关注点不变。
    final sourceSettings = ComicSourceSettings.fromSettings(appdata.settings)
      ..enabled['picacg'] = true
      ..r18SourcesVisible = true;
    sourceSettings.writeTo(appdata.settings);
    source.data['token'] = 'fixture-token';
    final adapter = _PicacgAdapter(comicId);
    PicacgNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;
    final downloads = OnlineDownloadManager.instance;

    try {
      final selected = <FavoriteItem>[];
      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        home: Scaffold(
          body: ComicsPageView(folder: 't', selectedComics: selected),
        ),
      ));
      await _until(
        tester,
        () => find.text('收藏条目 $comicId').evaluate().isNotEmpty,
        'Picacg 收藏应显示在本地列表',
      );

      await tester.longPress(find.text('收藏条目 $comicId'));
      expect(
        selected,
        contains(comic),
        reason: '长按只进入多选并选中作品',
      );
      expect(
        find.byType(ChapterDownloadSelection),
        findsNothing,
        reason: '选择作品时不应提前打开章节选择器',
      );

      final sessionFinder = find.byWidgetPredicate(
        (widget) =>
            widget is AnimatedBuilder &&
            widget.animation is BatchDownloadSession,
      );
      BatchDownloadSession session() =>
          tester.widget<AnimatedBuilder>(sessionFinder.first).animation
              as BatchDownloadSession;
      // 「更多操作」自 2026-11-29 起是 `IconButton` + 卡片面板（换掉了
      // `PopupMenuButton`，见 `local_favorites.dart` 的 `_showMoreActionsPanel`）。
      // 面板行用共享的 `LibraryViewSelectorTile` 渲染，所以这里按该组件取行、
      // 读 `entry.enabled`——断言语义与改版前一致：准备完成后「下载选中」可用。
      final moreActions = find.byIcon(Icons.more_horiz);
      final downloadRow = find.ancestor(
        of: find.text('下载选中'),
        matching: find.byWidgetPredicate(
          (widget) => widget is LibraryViewSelectorTile<Object?>,
        ),
      );
      bool downloadRowEnabled() => tester
          .widget<LibraryViewSelectorTile<Object?>>(downloadRow.first)
          .entry
          .enabled;

      Future<void> submitDownload() async {
        await _until(
          tester,
          () => session().selections.any((selection) =>
              selection.state == BatchDownloadPreparationState.ready),
          '作品信息准备完成后下载入口应可用',
        );
        await tester.pump(const Duration(milliseconds: 600));
        await tester.tap(moreActions.first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _until(
          tester,
          () => downloadRow.evaluate().isNotEmpty && downloadRowEnabled(),
          '下载选中面板行应处于可用状态',
        );
        await tester.tap(downloadRow);
        await tester.pump();
        await _until(
          tester,
          () => find.byType(ChapterDownloadSelection).evaluate().isNotEmpty,
          '提交后打开章节选择器',
        );
      }

      await submitDownload();
      await _until(
        tester,
        () =>
            find.text('第一章').evaluate().isNotEmpty &&
            find.text('第二章').evaluate().isNotEmpty,
        '受控详情应加载两章供选择',
      );
      await _flush(tester, 20);
      expect(
        downloads.tasks.where((task) => task.taskId == comicId),
        isEmpty,
        reason: '打开选择器不能提前入队',
      );

      await _tapIO(tester, find.text('取消').last);
      await _flush(tester, 20);
      expect(selected, contains(comic), reason: '取消选章应保留当前作品选择');
      expect(
        downloads.tasks.where((task) => task.taskId == comicId),
        isEmpty,
        reason: '取消章节选择后仍不能入队',
      );

      await submitDownload();
      await _until(
        tester,
        () => find.byType(ChapterDownloadSelection).evaluate().isNotEmpty,
        '再次提交应沿用原作品计划并重新打开章节选择器',
      );
      await _until(
        tester,
        () =>
            find.text('第一章').evaluate().isNotEmpty &&
            find.text('第二章').evaluate().isNotEmpty,
        '章节选项应完成加载',
      );
      await _flush(tester, 20);
      await _tapIO(tester, find.text('第一章'));
      await _tapIO(tester, find.text('第二章'));
      await tester.pump();
      await _tapIO(tester, find.text('暂存所选（2）'));
      await _until(
        tester,
        () => downloads.tasks.any((task) => task.taskId == comicId),
        '确认章节后由本次最终操作加入原下载队列',
      );
      final task =
          downloads.tasks.singleWhere((task) => task.taskId == comicId);
      expect(task.requestedChapters, [0, 1]);
    } finally {
      downloads.pauseAll();
      downloads.removeAll([comicId]);
      source.data.remove('token');
      if (oldToken != null) source.data['token'] = oldToken;
      appdata.settings
        ..clear()
        ..addAll(oldSettings);
      PicacgNetwork().dioFactoryOverride = null;
    }
  });

  for (final standalone in [true, false]) {
    testWidgets('收藏排序和详情翻页共用快照，保持库内原序（独立夹 $standalone）',
        (tester) async {
      await tester.runAsync(() => manager.addComic('t', _item('bbbb')));
      final original = manager.getAllComics('t').map((e) => e.target).toList();
      final sort = original.first == 'bbbb'
          ? LocalFavoritesSort.nameAsc
          : LocalFavoritesSort.nameDesc;
      SharedPreferences.setMockInitialValues(
          {localFavoritesSortPrefKey: sort.name});
      final expected = original.reversed.toList();
      final selected = <FavoriteItem>[];
      await tester.pumpWidget(MaterialApp(
        home: standalone
            ? const LocalFavoritesFolder(folderName: 't')
            : Scaffold(
                body: ComicsPageView(
                  folder: 't',
                  selectedComics: selected,
                  sort: sort,
                ),
              ),
      ));
      List<LocalFavoriteTile> tiles() => tester
          .widgetList<LocalFavoriteTile>(find.byType(LocalFavoriteTile))
          .toList();
      await _until(tester, () => tiles().length == 2 &&
          tiles().first.comic.target == expected.first, '切换到与原序相反的展示顺序');
      final visible = tiles();
      expect(visible.map((e) => e.comic.target), expected);
      expect(visible.first.detailEntries!.map((e) => e.target), expected);
      expect(visible.last.detailEntries, same(visible.first.detailEntries));
      expect(manager.getAllComics('t').map((e) => e.target), original);
      if (standalone) {
        await _flush(tester, 20);
        await tester.longPress(find.text('收藏条目 ${expected.first}'));
        await _flush(tester, 20);
        final frames = tester.widgetList<ComicSelectionFrame>(
            find.byType(ComicSelectionFrame));
        expect(frames.map((e) => e.selected), [true, false]);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('独立夹多选后重排：选择跟随原条目，删除只删该条目', (tester) async {
    addTearDown(DownloadManager().dispose);
    await tester.runAsync(() async {
      await manager.addComic('t', _item('bbbb'));
      await DownloadManager().init();
    });
    final original = manager.getAllComics('t').map((e) => e.target).toList();
    final selectedTarget = original.first;
    final otherTarget = original.last;
    SharedPreferences.setMockInitialValues(<String, Object>{
      localFavoritesSortPrefKey: LocalFavoritesSort.downloadedFirst.name,
    });
    await tester.pumpWidget(const MaterialApp(
      home: LocalFavoritesFolder(folderName: 't'),
    ));
    List<LocalFavoriteTile> tiles() => tester
        .widgetList<LocalFavoriteTile>(find.byType(LocalFavoriteTile))
        .toList();
    List<ComicSelectionFrame> frames() => tester
        .widgetList<ComicSelectionFrame>(find.byType(ComicSelectionFrame))
        .toList();

    await _until(tester, () => tiles().length == 2, '加载两本本地收藏');
    await _flush(tester, 20); // 排序偏好在 initState 中异步读取。
    expect(tiles().map((e) => e.comic.target), original);

    await tester.longPress(find.text('收藏条目 $selectedTarget'));
    await _flush(tester, 20);
    expect(frames().map((e) => e.selected), <bool>[true, false]);

    // 只改下载库记录（不触发 App.localDataVersion，因此不会走 _loadComics
    // 清空选择）。「已下载优先」下另一本会排到第一位，原选择必须仍跟着
    // selectedTarget——旧实现按展示下标保存选择，此时选中会落到 otherTarget 上。
    await tester.runAsync(() async {
      DownloadManager().upsertDbRecordOnly(
        CustomDownloadedItem(
          downloadedEps: const <int>[1],
          id: otherTarget,
          name: '已下载作品 $otherTarget',
          subTitle: '作者',
          tags: const <String>[],
          sourceKey: 'jm',
          sourceName: 'JM',
          cover: '',
          comicId: otherTarget,
        ),
        'fixture-downloads',
      );
    });
    await tester.pumpWidget(const MaterialApp(
      home: LocalFavoritesFolder(folderName: 't'),
    ));
    await _flush(tester, 5);

    expect(
      tiles().map((e) => e.comic.target),
      <String>[otherTarget, selectedTarget],
      reason: '下载状态变化后，已下载的条目应排到展示顺序第一位',
    );
    expect(
      frames().map((e) => e.selected),
      <bool>[false, true],
      reason: '重排后选中框必须仍落在原选中的条目上，而不是停在原下标',
    );

    await tester.tap(find.byIcon(Icons.delete_outline));
    await _flush(tester, 5);
    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    await tester
        .tap(find.descendant(of: dialog, matching: find.byType(TextButton)).last);
    await _until(
      tester,
      () => manager.getAllComics('t').length == 1,
      '确认删除后应只剩一条收藏',
    );
    expect(
      manager.getAllComics('t').map((e) => e.target),
      <String>[otherTarget],
      reason: '删除的必须是原选中的条目，不能是重排后占了原位置的那条',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('128：添加作品使用本机收藏分组，清单回传不改收藏库', (tester) async {
    List<PlazaJson>? selected;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () async => selected = await pickPlazaItems(context),
          child: const Text('进入选择页'),
        ),
      )),
    ));
    await tester.tap(find.text('进入选择页'));
    await _flush(tester, 30);
    await tester.tap(find.byIcon(Icons.download_outlined).last);
    await _flush(tester, 22);
    await tester.tap(find.byIcon(Icons.bookmark_outline));
    await _until(tester, () => find.text('t').hitTestable().evaluate().isNotEmpty,
        '应显示真实分组下的 t 收藏夹');
    await _flush(tester, 20);
    await tester.tap(find.text('t'));
    const title = '收藏条目 1472970';
    await _until(tester, () => find.text(title).hitTestable().evaluate().isNotEmpty,
        '夹内应可选取数据库中的条目');
    await tester.tap(find.text(title));
    await _flush(tester, 10);
    await tester.tap(find.text('添加 1 部作品'));
    await _until(tester, () => selected != null, '确认后返回编辑器');
    expect(selected!.single['title'], title);
    expect(selected!.single['sourceComicId'], '1472970');
    expect(manager.count('t'), 1);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：独立夹按排序定位屏外目标，跳过失效项，重建不重播', (tester) async {
    SharedPreferences.setMockInitialValues({
      localFavoritesSortPrefKey: LocalFavoritesSort.nameAsc.name,
    });
    await tester.runAsync(() async {
      await manager.addComicsToFolders(
        ['t'],
        [for (var i = 0; i < 28; i++) _item((1000000 + i).toString())],
      );
    });
    final session = SearchLocationSession(const [
      SearchLocationTarget.favorite('t', 2, '1472970'),
      // 同一 target 的另一来源不存在，不能把上一条误算成第二个定位目标。
      SearchLocationTarget.favorite('t', 3, '1472970'),
      SearchLocationTarget.favorite('t', 2, '1000000'),
    ])..step(1);
    addTearDown(session.dispose);
    var missing = 0;
    session.onMissing = () => missing++;
    await tester.pumpWidget(MaterialApp(
      home: ListenableBuilder(
        listenable: session,
        builder: (context, _) =>
            LocalFavoritesFolder(folderName: 't', location: session),
      ),
    ));
    await _until(tester, () => !session.busy, '定位应等排序就绪并滚到最后一行');
    await _flush(tester, 5);
    final highlight = find.byType(OperationQueueItemHighlight);
    final controller =
        tester.widget<OperationQueueItemHighlight>(highlight).controller;
    expect(controller.token, 1);
    expect(find.text('收藏条目 1472970').hitTestable(), findsOneWidget);
    expect(find.text('1/3'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.checklist));
    await _flush(tester, 5);
    expect(find.byType(SearchLocationNavigation), findsNothing);
    await tester.tap(find.byIcon(Icons.close).last);
    await _flush(tester, 5);
    expect(find.text('1/3'), findsOneWidget);
    expect(controller.token, 1, reason: '进出多选导致重建，已完成定位不能重播');

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await _until(tester, () => !session.busy, '跳过错误来源，回顶定位第一行');
    await _flush(tester, 5);
    expect(missing, 1);
    expect(find.text('2/2'), findsOneWidget);
    expect(find.text('收藏条目 1000000').hitTestable(), findsOneWidget);
    expect(controller.token, 2);
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await _until(tester, () => !session.busy, '同夹再次循环到最后一行');
    await _flush(tester, 5);
    expect(find.text('1/2'), findsOneWidget);
    expect(find.text('收藏条目 1472970').hitTestable(), findsOneWidget);
    expect(controller.token, 3);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：夹页单条定位支持延迟闪烁、问号重闪与多选打断不卡死', (tester) async {
    final session = SearchLocationSession(const [
      SearchLocationTarget.favorite('t', 2, '1472970'),
    ])
      ..step(1);
    addTearDown(session.dispose);
    await tester.pumpWidget(MaterialApp(
      home: LocalFavoritesFolder(folderName: 't', location: session),
    ));
    await _until(
      tester,
      () => find.byKey(const Key('2_1472970')).hitTestable().evaluate().isNotEmpty,
      '夹页应滚到目标条目',
    );
    // 滚动到位后立刻检查：尚未到 250ms，不应该提前闪烁。
    final controller = tester
        .widget<OperationQueueItemHighlight>(
            find.byType(OperationQueueItemHighlight))
        .controller;
    expect(controller.token, 0);
    await _until(tester, () => !session.busy, '延迟 250ms 后完成闪烁并结束 busy');
    expect(controller.token, 1);

    final relocateFab =
        find.byKey(const ValueKey('search-location-relocate-fab'));
    expect(relocateFab, findsOneWidget);
    final scroll =
        tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    scroll.jumpTo(0);
    await _flush(tester, 5);

    await tester.tap(relocateFab);
    await _until(tester, () => !session.busy, '点击问号后重新滚动并闪烁');
    expect(controller.token, greaterThan(1));
    expect(find.text('收藏条目 1472970').hitTestable(), findsOneWidget);

    // 延迟中途进入多选：必须取消闪烁并结束 session.busy（不卡死）。
    await tester.tap(relocateFab);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byIcon(Icons.checklist));
    await _flush(tester, 5);
    expect(relocateFab, findsNothing);
    expect(session.busy, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('第二处：ReorderableBuilder 的 item Key 移到组件根上', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      theme: null,
      home: LocalFavoritesFolder(folderName: 't'),
    ));
    await _until(
      tester,
      () => find.byType(ComicSelectionFrame).evaluate().isNotEmpty,
      '第二处也必须用共享选中框组件',
    );
    // `ReorderableBuilder` 用 `AnimatedPositioned` 摆放 children：首帧只是
    // "创建"，位置要几帧后才稳定。少了这段，长按会打到滚动层空白处
    // （读到的文本坐标是 NEEDS-PAINT 的陈旧位置）。
    await _flush(tester, 30);

    // `ReorderableBuilder._wrapChildren` 会 `child.key as ValueKey`；
    // Key 若随被删掉的 `Padding` 一起消失，这里会 TypeError。
    // Key 形态是 `'${type.key}_${target}'`，jm 的 `type.key` 是 int 2。
    final itemKey = find.byKey(const Key('2_1472970'));
    expect(itemKey, findsOneWidget,
        reason: 'item Key 必须仍在树里，且挂在 ComicSelectionFrame 根上');
    expect(tester.widget(itemKey), isA<ComicSelectionFrame>(),
        reason: 'Key 必须原样移到 ComicSelectionFrame（ReorderableBuilder 硬依赖）');

    final sizeBefore = tester.getSize(itemKey);

    await tester.longPress(find.text('收藏条目 1472970'));
    await _flush(tester, 20);

    final decoration = _frameDecoration(tester, _frameDecorationOf(itemKey));
    expect(decoration.borderRadius, BorderRadius.circular(12));
    final border = decoration.border! as Border;
    expect(border.top.width, 1.2);
    expect(border.top.color.a, moreOrLessEquals(0.75, epsilon: 0.001));
    expect(decoration.color!.a, moreOrLessEquals(0.14, epsilon: 0.001));
    expect(decoration.gradient, isNull);
    expect(decoration.boxShadow, isNull);

    expect(tester.getSize(itemKey), sizeBefore, reason: '选中前后卡片尺寸必须完全相等');
    expect(tester.takeException(), isNull);
  });
}
