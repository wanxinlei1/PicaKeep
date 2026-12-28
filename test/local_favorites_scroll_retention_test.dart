/// 收藏页滚动保留与组/夹全流程回归（真实 SQLite + 真实页面）。
///
/// 结构变更说明（06 · 收藏分组）：本地收藏夹不再列在抽屉里，而是由
/// 「组页签 + 组内容页」承载。本文件因此**同时**守住两件事：
///
/// 1. 旧的滚动保留契约没有退化：同夹数据刷新/从详情返回后滚动位置不变；
///    不同夹各自独立保存位置。
/// 2. 新增的组契约：点页签与横滑都改同一个权威 groupId；切组不重读两库、
///    不全量 refresh；每组的夹网格滚动位置独立保留；删除当前组回到默认组。
///
/// ⚠️ 不用 `pumpAndSettle`：页面 `_loading` 期的 `CircularProgressIndicator`
/// 是无限动画，而真实 IO（sqlite/目录扫描）在 fake-async 里不会自己推进 ——
/// 统一用 [`tick`] + [`until`]（`runAsync` 让真实事件循环跑一会儿）。
///
/// ⚠️ 门禁（[`holdFavoriteWrites`]）的放行必须**同步**完成，且 tearDown 里绝不
/// `await` 队列 Future：`runExclusive` 把动作放进 `Zone.root`，而
/// `Completer()` 建的 Future 归调用方（fake-async）Zone。用它去唤醒 root-zone
/// 的 `await`，续体会被排进 fake 队列 —— 用例失败/超时之后不再有 pump，队列项
/// 就永久卡住；`_queueTail`/`_queueDepth` 是**单例字段**且没有重置入口，
/// `settleQueue()` 与后续用例的 `init()` 会全部陪葬（本文件 case3/case4 的
/// 10 分钟超时与随后的整体挂死即此机制）。详见
/// `build/06-fixes/ds-u-hang/SUMMARY.md`。
library;

import 'dart:async';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/pages/favorites/favorite_group_folder_tile.dart';
import 'package:picakeep/pages/favorites/favorite_group_pager.dart';
import 'package:picakeep/pages/favorites/favorite_group_tab_strip.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final paths = PathProviderPlatform.instance;
  final settings = List<String>.of(appdata.settings);
  final sources = List<ComicSource>.of(ComicSource.sources);
  final mode = managedDataSourceMode;
  final innerNavigator = App.mainNavigatorKey;
  final manager = LocalFavoritesManager();
  final groups = LocalFavoriteGroupService.instance;
  const sourceKey = 'custom_scroll_fixture';
  final type = FavoriteType(sourceKey.hashCode);
  late Directory workspace;
  late String folderA;
  late String folderB;
  late String folderC;
  late String groupBName;
  var serial = 0;

  FavoriteItem item(String id) => FavoriteItem(
        target: id,
        name: '收藏 $id',
        author: '',
        coverPath: '',
        type: type,
        tags: [],
      );

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('favorites-scroll-');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });

  setUp(() async {
    // 重置跨页面实例保留的会话状态（夹 / 组 / 开合）。
    //
    // 167 实测：上一条用例停在夹内时 `_FavoritesPageSession.currentFolder` 会残留，
    // 新页面挂载即在 `initState` 里还原成"在夹里" ⇒ `_drawerVisible == false`
    // ⇒ 抽屉被 `AnimatedSlide` 整体平移 -100% 视口高（chip 的 y 从 157 变成 -595）
    // ⇒ 分组 chip 被移出视口。更致命的是此内容区的 `maxScrollExtent` 为 0，
    // `ensureVisible` **没有位移可做**，再怎么滚都救不回来。
    // 生产里"切到别的 tab 再回来仍在原夹"是刻意行为，所以只给测试一个显式重置入口，
    // 不改还原逻辑。
    MainFavoritesPage.debugResetSession();
    final root =
        await Directory(p.join(workspace.path, 'case-${serial++}')).create();
    folderA = '收藏夹 A $serial';
    folderB = '收藏夹 B $serial';
    folderC = '收藏夹 C $serial';
    groupBName = '第二组 $serial';
    appdata.settings[22] = p.join(root.path, 'downloads');
    appdata.settings[44] = '0,1.0';
    appdata.settings[52] = '0';
    appdata.settings[androidRootModeSettingIndex] = '0';
    appdata.settings[androidShizukuModeSettingIndex] = '0';
    appdata.settings[favoritesLibraryViewSettingIndex] = 'local';
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    App.mainNavigatorKey = null;
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: sourceKey,
        name: '滚动回归来源',
        requiresLogin: false,
        comicPageBuilder: (comic) => Scaffold(
          appBar: AppBar(title: Text('详情 ${comic.id}')),
          body: Column(children: [
            const TextButton(
              onPressed: App.notifyLocalDataChanged,
              child: Text('刷新资料'),
            ),
            TextButton(
              onPressed: () async {
                await manager.updateComicInfo(folderA, comic.id, type.key,
                    name: '更新 ${comic.id}');
                await manager.deleteComic(folderA, item('A-79'));
              },
              child: const Text('修改收藏'),
            ),
          ]),
        ),
      ));
    await manager.init();
    // 组服务与 manager 共用同一组根：测试里显式注入临时路径，不触碰真实数据。
    await groups.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.createFolder(folderA);
    await manager.createFolder(folderB);
    await manager.createFolder(folderC);
    for (final folder in [folderA, folderB]) {
      final prefix = folder == folderA ? 'A' : 'B';
      for (var i = 0; i < 80; i++) {
        await manager.addComic(folder, item('$prefix-$i'), i);
      }
    }
    // C 夹放进第二个组，用来验证跨组与"每页独立滚动"。
    final secondGroupId = await groups.createGroup(groupBName);
    await groups.moveFolders(
      folders: [folderC],
      targetGroupId: secondGroupId,
    );
    App.notifyLocalDataChanged();
    // **冷/热差异的预热（test-only 时序）**：`resolveOpenTarget` 冷路径首次调用
    // 要走 `LocalLibraryManager.ensureLoaded()` → `_refreshInternal`（真实文件
    // 扫描）与 `DownloadManager.init()`（真实 sqlite + 建目录）。这些续体在
    // widget 测试的 fake Zone 里推进不动，表现为「打完 `[Privileged] current
    // downloads path=…` 后 open 一直 pending」——125 诊断实测：冷路径 2s 超时
    // 未完成（coldDone=false），**热路径立即完成**（warmDone=true），
    // `deleteGroup` 也能完成 ⇒ 不是产品悬挂，是首次真实 IO 的时序。
    // `setUp` 不在 fake-async 内，可以安全 await 真实 Future：在这里把缓存
    // 预热成热态，用例体里的首次点击就不再走冷路径。
    await OpenFavoriteComicHelper.resolveOpenTarget(item('A-0'));
  });

  tearDown(() async {
    // 收尾全部加超时：用例一旦被判失败/超时，`runExclusive` 的队列项可能还挂在
    // root Zone 上，无界 await 会把整条链拖死（118 实测：case7 之后 case9 直接
    // 挂死、组服务 unavailable 传染后续用例）。超时只是「不再等」，不改变任何
    // 业务断言，也不会替悬挂的队列项伪造成功。
    Future<void> bounded(Future<void> Function() body) async {
      try {
        await body().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }

    await bounded(() => LocalLibraryManager().ensureLoaded());
    await bounded(() => groups.dispose());
    manager.dispose();
    downloadManager.dispose();
    await bounded(closeCoverLifecycleFixture);
    LocalTrashStore.instance.dispose();
    // 组服务是跨用例共用的单例：`dispose()` 之后再 `init()` 会直接以
    // 「收藏分组服务已关闭」失败，只有 `debugReset()` 复位 `_disposed`。
    // 少了这一步，本文件只有第一条用例能跑，其余全挂在 setUp。
    await bounded(() => groups.debugReset());
  });

  tearDownAll(() async {
    await groups.dispose();
    manager.dispose();
    await closeCoverLifecycleFixture();
    LocalTrashStore.instance.dispose();
    PathProviderPlatform.instance = paths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(mode);
    App.mainNavigatorKey = innerNavigator;
    ComicSource.sources
      ..clear()
      ..addAll(sources);
    appdata.settings
      ..clear()
      ..addAll(settings);
    await workspace.delete(recursive: true);
  });

  Future<void> tick(WidgetTester tester) async {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }

  /// [hintOf] 是**惰性**的：它只在断言失败那一刻求值，所以能把当时的真实
  /// 现值打出来；写成 `hint:`（字符串）会在调用时就求值，永远是等待前的旧值。
  Future<void> until(WidgetTester tester, bool Function() ready,
      {String? hint, String Function()? hintOf, int attempts = 300}) async {
    for (var i = 0; i < attempts && !ready(); i++) {
      await tick(tester);
    }
    expect(ready(), isTrue, reason: hintOf?.call() ?? hint);
    expect(tester.takeException(), isNull);
  }

  /// 占住真实收藏串行写队列，直到测试显式放行。
  ///
  /// [release] 刻意是 `Completer.sync()`：`runExclusive` 的队列项在 `Zone.root`
  /// 里 `await release.future`，而普通 `Completer()` 的 Future 归**创建它的**
  /// （fake-async）Zone。`release.complete()` 只会把 root-zone 续体排进 fake
  /// 微任务队列，必须靠下一次 pump 才推进；用例一旦在此之前失败或被超时判死，
  /// 就再没有 pump —— 队列项永远不完成，`_queueTail` 永久悬挂（单例字段、无重置
  /// 入口），`settleQueue()` 与后续用例的 `setUp` 全部陪葬。`sync()` 让放行同步
  /// 传播，不依赖任何 Zone 的微任务泵。
  Future<Completer<void>> holdFavoriteWrites(WidgetTester tester) async {
    // 两个 Completer 都必须是 sync：`entered` 在 `runAsync` 里被 await，若它是
    // 普通 Completer，`complete()` 只会把续体排进**调用方 fake 队列**（队列动作
    // 跑在 root zone），而 runAsync 期间没有任何 pump —— 第一行 await 就会死锁，
    // 用例只能报 `TimeoutException after 0:10:00`。
    final entered = Completer<void>.sync();
    final release = Completer<void>.sync();
    final blocker = manager.runExclusive(() async {
      entered.complete();
      await release.future;
    });
    await tester.runAsync(() => entered.future);
    expect(manager.hasQueuedWork, isTrue, reason: '真实收藏串行写队列已被占用');
    addTearDown(() {
      // 只放行，**绝不 await**：tearDown 在 fake-async 之外运行，await 一个
      // 创建的 fake-zone Future（`blocker` 的 Completer 建在用例 Zone 里）会
      // 永远不完成 —— 那正是 case3 报 `TimeoutException after 0:10:00`、
      // case4 连 setUp 都起不来的原因。错误在这里无关紧要：门禁本身不抛错。
      if (!release.isCompleted) release.complete();
      unawaited(blocker.then((_) {}, onError: (Object _) {}));
    });
    return release;
  }

  /// 等一层的路由转场（弹窗/菜单/页面）落地，**不用** `pumpAndSettle`。
  ///
  /// 文件头已写明：页面的 `CircularProgressIndicator` 是无限动画，`pumpAndSettle`
  /// 会一直等下去；弹窗转场只有 150ms 左右，两拍就够且不必假定"帧会静止"。
  Future<void> settleMenuRoute(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 放行门禁并等队列真正排空；必须在 fake-async 内调用（`runAsync` 推进真实
  /// 事件循环）。幂等：`finally` 里已放行也可以再调一次。
  Future<void> releaseWrites(
      WidgetTester tester, Completer<void> release) async {
    if (!release.isCompleted) release.complete();
    await tester.runAsync(() => manager.settleQueue());
    // 队列动作的收尾（折叠通知 / 封面属主同步）还要一拍才落到帧上。
    await tick(tester);
  }

  /// 点分组页签（不可见时先滚进可视区，**单次**）。
  ///
  /// **为什么必须先滚**：本轮把分组 chip 行搬到了网络源区 + 5 个操作按钮**之下**，
  /// 四段共用同一条 `CustomScrollView`。首屏（600×800）放不下四段 ⇒ chip 行不在
  /// 当前可视区 ⇒ `hitTestable()` 命中 0。这是"整体滚动、不分区"的必然几何结果，
  /// 不是 lib 缺陷。
  ///
  /// **只在不可见时才滚**（而不是无条件 `ensureVisible`）：需要保序的用例
  /// （如「整页单滚动流」那条要断言切组不改整页偏移）必须先记录偏移再切组，
  /// 无条件滚动会把它们记录的值冲掉。
  ///
  /// ## ⚠️ `alignment: 0.5` 是必需的（224 实测）
  ///
  /// `tester.ensureVisible` 默认 `alignment: 0.0`，会把目标**顶到视口最上边**。
  /// 而 `CustomScrollView` 的视口从 `y = 48`（二级顶栏高度）开始：页签被顶到
  /// `top == 48` 时，它的顶边正好压在滚动区的**裁剪边界**上，`hitTestable()`
  /// 判为不可命中（实测 `tabRect=Rect.fromLTRB(52, 48, 83, 69)`、
  /// `pageRect=Rect.fromLTRB(0, 48, 600, 800)` ⇒ `hit=0`，而 `ensureVisible`
  /// 也认为"已经可见"不再滚动，于是断言必然失败）。
  ///
  /// 改成 `alignment: 0.5` 后目标落在视口中央，离上下边界都远，命中稳定。
  ///
  /// **单次滚动就够，不要写成重试循环**：165a 实测把这里改成 300 拍"滚→pump→再滚"
  /// 的循环后，`详情修改收藏后显示新数据` 与 `删除含非空收藏夹的当前组` 反而回归
  /// （`revealTab` 里 `hitTestable` 恒 0），而 160a 的"单次 `ensureVisible` + `pump`"
  /// 是实测通过的版本。原因是循环里每拍都调 `ensureVisible` 会反复改动
  /// `_foldersScrollController` 的偏移，而这两条用例正处在"`launch` 之后内容区
  /// 还要重建"的时序上：滚动请求与随后一帧的布局互相打架，页签始终落不进视口；
  /// 单次滚动只发生一遍、之后不再干预，布局得以稳定收敛。
  ///
  /// 返回 `true` 表示这次调用**额外滚动了**页面（需要断言整页偏移的用例据此判断）。
  Future<bool> selectGroup(WidgetTester tester, String label) async {
    final tab = find.text(label).first;
    var scrolled = false;
    if (tab.hitTestable().evaluate().isEmpty) {
      // 分两步滚（`tester.ensureVisible` 没有 alignment 参数，且只滚**最近**的
      // `Scrollable` —— 页签最近的正是分组栏那条横向 `ListView`，只做水平滚动
      // 到不了外层垂直方向要的位置）：
      //
      // 1. 先用 `Scrollable.ensureVisible` **显式指定外层垂直滚动**的 context，
      //    并给 `alignment: 0.5` 把分组栏送到视口中央（默认 0.0 会顶到视口
      //    最上边 `y=48` 的裁剪边界上 ⇒ `hitTestable` 判不可命中）；
      // 2. 再让 `tester.ensureVisible` 兜住横向（组数多时目标页签可能在
      //    分组栏横向可视区之外）。
      final outer = find
          .byType(Scrollable)
          .evaluate()
          .map((e) => e)
          .firstWhere(
            (e) => (e.widget as Scrollable).axisDirection == AxisDirection.down,
          );
      await Scrollable.ensureVisible(outer, alignment: 0.5);
      await tester.pump();
      await Scrollable.ensureVisible(
        tester.element(tab),
        alignment: 0.5,
      );
      await tester.pump();
      scrolled = true;
    }
    expect(tab.hitTestable(), findsOneWidget, reason: '分组页签「$label」必须可以真实点击');
    await tester.tap(tab);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return scrolled;
  }
  /// 长按分组页签弹出**针对该组**的菜单（收藏页唯一的组管理入口）。
  ///
  /// 页签条右端那个「分组管理」按钮已按用户要求删除，所以这里不能再按 tooltip
  /// 找按钮，而是走真实用户手势。长按前先 `ensureVisible`：分组 chip 行在四段
  /// 滚动流的第三段，首屏不一定可见（`longPress` 是往控件中心发手势的）。
  ///
  /// **不用** `pumpAndSettle`（理由同 [settleMenuRoute]）。
  Future<void> openGroupMenu(WidgetTester tester, String label) async {
    final tab = find.text(label).first;
    if (tab.hitTestable().evaluate().isEmpty) {
      await tester.ensureVisible(tab);
      await tester.pump();
    }
    expect(tab.hitTestable(), findsOneWidget,
        reason: '分组页签「$label」必须可以真实长按');
    await tester.longPress(tab);
    await settleMenuRoute(tester);
  }

  Finder grid() => find.descendant(
      of: find.byType(ComicsPageView), matching: find.byType(GridView));

  ScrollController controller(WidgetTester tester) =>
      tester.widget<GridView>(grid()).controller!;

  /// 默认组的显示名（默认组允许改名，测试里按快照取，不硬编码「默认」）。
  String defaultGroupLabel() {
    final snapshot = groups.snapshot;
    return snapshot.groupById(snapshot.defaultGroupId)?.displayName ?? '默认';
  }

  /// 当前组页上某夹的卡片（组页网格里的那条）。
  Finder folderTile(String name) => find.ancestor(
        of: find.text(name),
        matching: find.byType(FavoriteGroupFolderTile),
      );

  /// 打开某夹：点组页里的夹卡片（真实用户路径）。
  ///
  /// [expectEmpty] 用于**空夹**：case8 打开的是 `_ComicsPageViewState`（由
  /// `main_favorites_page.dart` L1708 实例化），它的三态 body 在
  /// `local_favorites.dart` L1229-1235：`_loading` → 转圈；
  /// `_comics.isEmpty` → `Text('这里什么都没有'.tl)`；否则 GridView。
  /// 所以空夹就绪用**结构**判定（转圈消失 + 没有 GridView），不写死文案 ——
  /// 文案经过 `.tl` 可能被翻译，而 `'暂无漫画'` 是 L1553 另一个类
  /// （`_LocalFavoritesFolderState`）的文案，在本页永远命中 0（round6c 起等错）。
  Future<void> openFolder(WidgetTester tester, String folder,
      {bool expectEmpty = false}) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final tile = folderTile(folder);
    // 夹可能不在当前组页：先按组名切到它所在的组。
    if (tile.evaluate().isEmpty) {
      final targetGroup = folder == folderC ? groupBName : defaultGroupLabel();
      await selectGroup(tester, targetGroup);
    }
    final target = folderTile(folder);
    await tester.ensureVisible(target);
    await tester.pump();
    expect(target.hitTestable(), findsOneWidget,
        reason: '必须先滚到可见的夹卡片再点：${tester.getRect(target)}');
    await tester.tap(target);
    // **诊断采样（不加时间）**：case8 卡的不是"时间不够"（139 实测加 1.5s 真实
    // 时间后 empty 仍为 0，与 138 逐字相同）。真正的怀疑点在代际竞态：
    // `_ComicsPageViewState._loadComics`（`local_favorites.dart` L997-1012）在
    // `request != _loadRequest` 时**静默 return**，而 `_loading` 只在 L1008 置
    // false；`didUpdateWidget`（L986-988）只要 `refreshVersion` 变化就会再调一次
    // `_loadComics` 使 `_loadRequest` 递增。`refreshVersion` 来自
    // `MainFavoritesPage._contentVersion`（`main_favorites_page.dart` L1713）。
    // 这里连续采样十几帧，看 version 是否被反复递增、转圈是否一直不退。
    for (var sample = 0; sample < 12; sample++) {
      final views = find.byType(ComicsPageView).evaluate().toList();
      final version = views.length == 1
          ? '${(views.single.widget as ComicsPageView).refreshVersion}'
          : 'n/a';
      // ignore: avoid_print
      print('[ds-u] sample=$sample folder=$folder version=$version '
          'spinner=${find.byType(CircularProgressIndicator).evaluate().length} '
          'emptyText=${find.text('这里什么都没有').evaluate().length} '
          'grid=${grid().evaluate().length}');
      await tick(tester);
    }
    await until(tester, () {
      final contents = find.byType(ComicsPageView);
      if (contents.evaluate().isEmpty) return false;
      if (tester.widget<ComicsPageView>(contents).folder != folder) {
        return false;
      }
      // 空夹就绪 = 转圈消失 + 没有 GridView（见上：三态 body L1229-1235）。
      // 不写死文案：`.tl` 可能翻译，且 `'暂无漫画'` 根本不属这个页面。
      return expectEmpty
          ? find.byType(CircularProgressIndicator).evaluate().isEmpty &&
              grid().evaluate().isEmpty
          : grid().evaluate().isNotEmpty;
    }, hintOf: () {
      // 失败时才求值：把四个子条件的真实现值一次打出来，避免再出现
      // "只有 Expected true/Actual false、看不出卡在哪一条"（137 实测）。
      // 注意 `contents` 为空时不能 `tester.widget`，否则 hint 自己会抛。
      final views = find.byType(ComicsPageView).evaluate().toList();
      final folderMatch = views.length == 1
          ? '${(views.single.widget as ComicsPageView).folder == folder}'
          : 'n/a';
      final version = views.length == 1
          ? '${(views.single.widget as ComicsPageView).refreshVersion}'
          : 'n/a';
      return 'openFolder 未就绪 folder=$folder expectEmpty=$expectEmpty '
          'view=${views.length} folderMatch=$folderMatch version=$version '
          'spinner=${find.byType(CircularProgressIndicator).evaluate().length} '
          'empty=${find.text('暂无漫画').evaluate().length} '
          'grid=${grid().evaluate().length} '
          'tiles=${folderTile(folder).evaluate().length} '
          'groups=${groups.snapshot.groups.length}';
    });
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> launch(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: const Scaffold(body: MainFavoritesPage()),
    ));
    await until(tester, () => folderTile(folderA).evaluate().isNotEmpty);
    final defaultTab = find.text(defaultGroupLabel()).first;
    // 分组 chip 行在网络源区与 5 个操作按钮之下（同一条整页滚动流），
    // 600×800 首屏可能露不出来。**单次**滚动即可（160a 实测通过的写法）：
    // 不要改成重试循环，理由见 `selectGroup` 的注释（165a 实测循环会回归）。
    await until(tester, () => defaultTab.evaluate().isNotEmpty);
    if (defaultTab.hitTestable().evaluate().isEmpty) {
      await tester.ensureVisible(defaultTab);
      await tester.pump();
    }
    expect(defaultTab.hitTestable(), findsOneWidget, reason: '默认组页签必须可以真实点击');
    await tester.tap(defaultTab);
    await tester.pump();
    expect(folderTile(folderA).hitTestable(), findsOneWidget,
        reason: '本地组页初始 drawer 必须收起，夹卡片要可点');
  }

  Future<String> openVisibleDetail(WidgetTester tester) async {
    final name = find
        .byWidgetPredicate((widget) =>
            widget is Text && (widget.data?.startsWith('收藏 A-') ?? false))
        .hitTestable()
        .first;
    final tile = tester.widget<LocalFavoriteTile>(
        find.ancestor(of: name, matching: find.byType(LocalFavoriteTile)));
    final detail = '详情 ${tile.comic.target}';
    // 点击处理器里是**真实 IO**：`OpenFavoriteComicHelper.resolveOpenTarget`
    // 会先 `ensureLoaded()`、再 `DownloadManager().init()`，最后才 push 详情页。
    // 这里**不能**用「一个 runAsync 里只轮询」的写法：runAsync 期间不 pump，
    // 而点击回调的续体属于 fake Zone，`init()` 里 await 到的 Future 续体只有
    // pump 才推进 —— 118 实测表现就是打完 `[Privileged] current downloads path=…`
    // 后详情页永远不出现（open 一直 pending，连失败 SnackBar 都没有）。
    // 也不能像更早那样在 case 体内预热 `downloadManager.init()`（同样卡在真实 IO）。
    // 正确做法：`tick` 交替做两件事 —— 用真实延时推进 init 的真实 IO，再 pump
    // 推进 fake 续体；两步都必需，缺一个就只剩 pending。
    // 冷路径已在 `setUp` 预热成热态，这里回到默认 300 拍：不是"等得不够久"，
    // 而是首次真实 IO 的续体需要 pump 推进。留 900 会把真实信号泡进 45s 上界里。
    await tester.tap(name);
    await until(
      tester,
      () => find.text(detail).evaluate().isNotEmpty,
      hint: '详情页未出现。打开失败提示='
          '${find.textContaining('打开失败').evaluate().map((e) => (e.widget as Text).data).join(' | ')}',
    );
    await tester.pump(const Duration(milliseconds: 350));
    return tile.comic.target;
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  }

  testWidgets('组页签列出默认组与自建组，选中身份是 groupId', (tester) async {
    await launch(tester);
    expect(find.byType(FavoriteGroupTabStrip), findsOneWidget);
    expect(find.text(defaultGroupLabel()), findsWidgets);
    expect(find.text(groupBName), findsOneWidget);
    // 默认组带不可删标记。
    expect(find.byIcon(Icons.star_rounded), findsWidgets);

    // 用 `selectGroup`（内部按需把页签滚进可视区）：chip 行在整页滚动流里
    // 位置靠下，首屏可能不可见 —— 这不再是"页签坏了"，是整体滚动的几何结果。
    await selectGroup(tester, groupBName);
    expect(folderTile(folderC).hitTestable(), findsOneWidget,
        reason: '真实点击第二组页签后，夹卡片必须在未展开 drawer 时可点');

    await selectGroup(tester, defaultGroupLabel());
    expect(folderTile(folderA).hitTestable(), findsOneWidget);
    await close(tester);
  });

  testWidgets('详情返回与资料刷新保留当前收藏夹位置', (tester) async {
    await launch(tester);
    await openFolder(tester, folderA);
    final scroll = controller(tester);
    scroll.jumpTo(1800);
    await tester.pump();
    final offset = scroll.offset;
    final target = await openVisibleDetail(tester);
    await tester.tap(find.text('刷新资料'));
    await tick(tester);
    Navigator.of(tester.element(find.text('详情 $target'))).pop();
    await until(tester, () => grid().evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 350));
    expect(controller(tester), same(scroll));
    expect(scroll.offset, closeTo(offset, .01));
    expect(find.text('收藏 $target').hitTestable(), findsOneWidget);
    await close(tester);
  });

  testWidgets('详情修改收藏后显示新数据，且各收藏夹独立恢复位置', (tester) async {
    await launch(tester);
    await openFolder(tester, folderA);
    controller(tester).jumpTo(1800);
    await tester.pump();
    final offsetA = controller(tester).offset;
    final target = await openVisibleDetail(tester);
    await tester.tap(find.text('修改收藏'));
    await tick(tester);
    Navigator.of(tester.element(find.text('详情 $target'))).pop();
    await until(tester,
        () => find.text('更新 $target').hitTestable().evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 350));
    expect(controller(tester).offset, closeTo(offsetA, .01));
    expect(tester.widget<GridView>(grid()).childrenDelegate.estimatedChildCount,
        79);
    expect(manager.comicExists(folderA, 'A-79', type.key), isFalse);

    // 返回组页再进另一个夹：位置从头开始，回来仍各自保留。
    final breadcrumb =
        find.byKey(const ValueKey<String>('favorite-group-folder-breadcrumb'));
    expect(breadcrumb.hitTestable(), findsOneWidget, reason: '当前夹页面包屑必须实际可点');
    await tester.tap(breadcrumb);
    await until(tester, () => folderTile(folderB).evaluate().isNotEmpty);
    await openFolder(tester, folderB);
    expect(controller(tester).offset, 0);
    controller(tester).jumpTo(2500);
    await tester.pump();
    expect(breadcrumb.hitTestable(), findsOneWidget, reason: '当前夹页面包屑必须实际可点');
    await tester.tap(breadcrumb);
    await until(tester, () => folderTile(folderA).evaluate().isNotEmpty);
    await openFolder(tester, folderA);
    expect(controller(tester).offset, closeTo(offsetA, .01));
    expect(find.text('更新 $target').hitTestable(), findsOneWidget);
    await close(tester);
  });

  testWidgets('退出 Main 夹页后延迟取消收藏落库且不触发已销毁 State', (tester) async {
    await launch(tester);
    await openFolder(tester, folderA);
    const target = 'A-0';
    final release = await holdFavoriteWrites(tester);
    try {
      final tile = find.ancestor(
        of: find.text('收藏 $target'),
        matching: find.byType(LocalFavoriteTile),
      );
      tester.widget<LocalFavoriteTile>(tile).openMenu();
      await settleMenuRoute(tester);
      await tester.tap(find.text('取消收藏'));
      // 弹窗退场（约 150ms）也要走完：barrier 还在时面包屑/页面并不真正可点。
      await settleMenuRoute(tester);
      expect(manager.comicExists(folderA, target, type.key), isTrue,
          reason: '真实删除已排队但 SQLite 写队列仍被门禁占用');

      final breadcrumb = find.byKey(
        const ValueKey<String>('favorite-group-folder-breadcrumb'),
      );
      expect(breadcrumb.hitTestable(), findsOneWidget);
      await tester.tap(breadcrumb);
      await until(tester, () => folderTile(folderA).evaluate().isNotEmpty);
      expect(manager.comicExists(folderA, target, type.key), isTrue,
          reason: '离开夹页前持久 Future 尚未完成');
    } finally {
      if (!release.isCompleted) release.complete();
    }
    await releaseWrites(tester, release);
    await until(tester, () => !manager.comicExists(folderA, target, type.key));
    expect(manager.getAllComics(folderA), hasLength(79));
    expect(tester.takeException(), isNull,
        reason: '延迟完成的 onDelete 不得对已销毁 ComicsPageView 调用 setState');
    await close(tester);
  });

  testWidgets('退出 LocalFavoritesFolder 后延迟删除仍落库且回调忽略已销毁 State', (tester) async {
    await launch(tester);
    final route = App.navigatorKey.currentState!.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => LocalFavoritesFolder(folderName: folderA),
      ),
    );
    unawaited(route);
    await until(
        tester,
        () =>
            find.byType(LocalFavoritesFolder).evaluate().isNotEmpty &&
            find.text('收藏 A-0').evaluate().isNotEmpty);

    const target = 'A-0';
    final release = await holdFavoriteWrites(tester);
    try {
      final tile = find.ancestor(
        of: find.text('收藏 $target'),
        matching: find.byType(LocalFavoriteTile),
      );
      tester.widget<LocalFavoriteTile>(tile).openMenu();
      await settleMenuRoute(tester);
      await tester.tap(find.text('取消收藏'));
      // 弹窗退场（约 150ms）也要走完：barrier 还在时面包屑/页面并不真正可点。
      await settleMenuRoute(tester);
      expect(manager.comicExists(folderA, target, type.key), isTrue);

      App.navigatorKey.currentState!.pop();
      // pop 的退场动画走完才移除 route 条目；只推进 300ms 时旧页面仍在树上
      // （126 实测：`Found 1 widget LocalFavoritesFolder`）。这里按"等条件成立"
      // 来推进，而不是继续加时长：`until` 自带默认 300 拍，够了。
      await until(tester, () => find.byType(LocalFavoritesFolder).evaluate().isEmpty);
      expect(find.byType(LocalFavoritesFolder), findsNothing);
      expect(manager.comicExists(folderA, target, type.key), isTrue,
          reason: 'Pop 发生在延迟写入完成之前');
    } finally {
      if (!release.isCompleted) release.complete();
    }
    await releaseWrites(tester, release);
    await until(tester, () => !manager.comicExists(folderA, target, type.key));
    expect(manager.getAllComics(folderA), hasLength(79));
    expect(tester.takeException(), isNull,
        reason: '延迟完成的 _onDeleteOne 不得对已销毁 State 调用 setState');
    await close(tester);
  });

  testWidgets('排序保存受阻时双系统返回只排一次保存并只退出夹页', (tester) async {
    await launch(tester);
    final route = App.navigatorKey.currentState!.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => LocalFavoritesFolder(folderName: folderA),
      ),
    );
    unawaited(route);
    await until(
        tester,
        () =>
            find.byType(LocalFavoritesFolder).evaluate().isNotEmpty &&
            find.text('收藏 A-0').evaluate().isNotEmpty);

    final firstRelease = await holdFavoriteWrites(tester);
    // 与门禁同理：第二个队列项在 root zone 里 await 它，普通 Completer 的
    // 续体会被排进 fake 队列而永远没人 pump。
    final secondRelease = Completer<void>.sync();
    Future<void>? secondBlocker;
    try {
      final tile = find.ancestor(
        of: find.text('收藏 A-0'),
        matching: find.byType(LocalFavoriteTile),
      );
      tester.widget<LocalFavoriteTile>(tile).openMenu();
      await settleMenuRoute(tester);
      await tester.tap(find.text('取消收藏'));
      // 弹窗退场（约 150ms）也要走完：barrier 还在时面包屑/页面并不真正可点。
      await settleMenuRoute(tester);

      final entered = Completer<void>.sync();
      secondBlocker = manager.runExclusive(() async {
        entered.complete();
        await secondRelease.future;
      });
      firstRelease.complete();
      await tester.runAsync(() => entered.future);
      await until(tester, () => find.text('收藏 A-0').evaluate().isEmpty);

      await tester.binding.handlePopRoute();
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byType(LocalFavoritesFolder), findsOneWidget,
          reason: '排序持久 Future 未完成时页面必须保留，第二次返回不能先 pop');

      secondRelease.complete();
    } finally {
      if (!firstRelease.isCompleted) firstRelease.complete();
      if (!secondRelease.isCompleted) secondRelease.complete();
      // 不 await `secondBlocker`：它是用例 Zone 里的 Future，推进靠 pump；
      // 在 finally 里 await 它（或扔进 runAsync）都会互相等死。队列是否真的
      // 排空由 root-zone 的 `settleQueue()` 判定（见 [releaseWrites]）。
      final blocker = secondBlocker;
      if (blocker != null) {
        unawaited(blocker.then((_) {}, onError: (Object _) {}));
      }
    }
    await releaseWrites(tester, firstRelease);
    await until(
        tester, () => find.byType(LocalFavoritesFolder).evaluate().isEmpty);
    expect(find.byType(MainFavoritesPage), findsOneWidget,
        reason: '重复返回最多退出一个路由，不能连带 pop 收藏页');
    expect(manager.comicExists(folderA, 'A-0', type.key), isFalse);
    expect(manager.getAllComics(folderA), hasLength(79));
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('整页单滚动流：夹网格不再各自记忆偏移，切组回来落在目标组顶部', (tester) async {
    // ## 契约（08 结构改动之后，替换原「每组网格独立记忆滚动」契约）
    //
    // 夹网格现在 `shrinkWrap` + `NeverScrollableScrollPhysics`，**自己不滚**；
    // 整页只有抽屉那一条 `CustomScrollView` 可滚。因此：
    //
    // 1. 网格自身**不接受用户滚动**（本用例显式守住这一点，防止有人把滚动能力
    //    悄悄加回网格）：判据是 `shrinkWrap` + `NeverScrollableScrollPhysics`
    //    + `allowUserScrolling == false` 三条。
    //    ⚠️ **不要**改成断言 `maxScrollExtent == 0`：`shrinkWrap` 遇到调用方的紧
    //    约束时视口就等于给定高度，内容欠高时 `maxScrollExtent > 0` 是**合法**的
    //    （158c 实测 778）。拿它当 0 断，会把"调用方算错高度 → 夹被裁且拖不动"
    //    这个真缺陷判成绿；
    // 2. 整页可以真的滚动（外层 `maxScrollExtent > 0`）；
    // 3. **切组不按组记忆偏移**：`PageStorageKey` 已按计划删除，所以切走再切回
    //    不会恢复旧偏移 —— 断言方向是"与切组前的当前值一致"，而不是"回到 0"，
    //    因为整页 `ScrollPosition` 由外层 `ScrollController` 持有，切组只换
    //    sliver 内容、不重置 controller；"落在组顶部"是对**新组**而言的
    //    （内容变短时 position 会被 clamp 回顶部，那是几何结果，不是记忆）。
    await tester.runAsync(() async {
      for (var i = 0; i < 40; i++) {
        await manager.createFolder('滚动夹 $i');
      }
    });
    await launch(tester);
    final before = groups.snapshot.revision;

    // ① 整页只有一条滚动流，且它可以真的滚。
    //
    // ⚠️ `find.descendant(of: flow, matching: find.byType(Scrollable))` **不能**
    // 直接用：`CustomScrollView` 自身有一个 `Scrollable`，而它里面 `shrinkWrap`
    // 的夹网格也贡献一个后代 `Scrollable` ⇒ 命中 2 个、`.single` 抛
    // `Bad state: Too many elements`（158a 实测）。
    // 外层那条才是"整页滚动"，按 `.first` 取（`CustomScrollView` 的 `Scrollable`
    // 必先于其 sliver 里的子树出现）。
    final flow = find.byType(CustomScrollView);
    expect(flow, findsOneWidget, reason: '本地视图只该有一条滚动流（抽屉的 CustomScrollView）');
    final flowPosition = tester
        .state<ScrollableState>(
            find.descendant(of: flow, matching: find.byType(Scrollable)).first)
        .position;
    expect(flowPosition.maxScrollExtent, greaterThan(0),
        reason: '夹多时整页必须变长可滚，而不是被裁在屏幕内');

    // ② 网格自己**不接受**滚动：交回整页。
    //
    // ⚠️ 不要断言 `maxScrollExtent == 0`：`NeverScrollableScrollPhysics` 只禁手势，
    // 滚动范围仍按内容算（158c 实测 778，不是 0）。真正的契约是"用户拖不动它"，
    // 所以断 physics 类型 + `GridScrollPosition` 不接受用户偏移。
    final pager = find.byType(FavoriteGroupPager);
    expect(pager, findsOneWidget, reason: '分组 UI 必须只有一个实例');
    final grid = tester.widget<GridView>(
        find.descendant(of: pager, matching: find.byType(GridView)));
    expect(grid.shrinkWrap, isTrue, reason: '夹网格必须 shrinkWrap：默认组的行数由它自己决定');
    expect(grid.physics, isA<NeverScrollableScrollPhysics>(),
        reason: '夹网格必须交回整页滚动，不能自己接受拖拽');
    // `NeverScrollableScrollPhysics` 覆盖的是 `allowUserScrolling`
    // （基类那个以 ScrollMetrics 为参数的判定方法，第一行就因它短路返回 false），
    // 所以断这个 getter 才是"用户拖动不能被接住"的正确表述。
    expect(grid.physics!.allowUserScrolling, isFalse,
        reason: '用户拖动不能被网格接住（手势必须落到外层整页滚动流）');

    // ③ 整页滚到 60%，记录当时的真实偏移。
    final targetOffset = flowPosition.maxScrollExtent * 0.6;
    expect(targetOffset, greaterThan(0));
    flowPosition.jumpTo(targetOffset);
    await tester.pump();
    final movedTo = flowPosition.pixels;
    expect(movedTo, greaterThan(0));

    // 切到 B 组：页签可能在可视区外，`selectGroup` 会按需滚进可视区。
    // **切组前的基准偏移必须在滚动之后、点击之前取**，否则会把"为了露出
    // 页签而滚动"的位移误算成切组造成的位移（那正是本用例要区分的两件事）。
    final scrolledToReveal = await selectGroup(tester, groupBName);
    final offsetBeforeSwitch = flowPosition.pixels;
    if (scrolledToReveal) {
      expect(offsetBeforeSwitch, isNot(equals(movedTo)),
          reason: '若为露出页签滚过，切组基准偏移必然已不同于 jumpTo 的目标');
    }
    expect(folderTile(folderC), findsOneWidget);

    final secondGroup = groups.snapshot.groups.singleWhere(
      (group) => group.displayName == groupBName,
    );
    final renamedGroup = '$groupBName 更新';
    // `renameGroup` 是结构提交，走 `runExclusive`（root Zone）。125 诊断已证明
    // 这类入口在 `runAsync` 内能完成（deleteGroup inRunAsync=true），所以直接
    // 在真实事件循环里等它完成，再 pump 让页面吃到新快照 —— 不要在 fake 里裸
    // await（126 实测：该用例挂死、CPU delta 0）。
    await tester
        .runAsync(() => groups.renameGroup(secondGroup.groupId, renamedGroup));
    await tester.pump();
    await until(
        tester,
        () =>
            groups.snapshot.revision > before &&
            find.text(renamedGroup).evaluate().isNotEmpty);

    // ④ 切回默认组：整页仍只有一条滚动流，且不按组恢复旧偏移（新契约）。
    //
    // 基准取 `offsetBeforeSwitch`（切走前一刻的真实值），**不是** `movedTo`：
    // 为了露出页签的滚动是"整体滚动的正常代价"，与"切组是否按组记忆偏移"
    // 是两件事，必须分开量。
    await selectGroup(tester, defaultGroupLabel());
    expect(groups.snapshot.revision, greaterThan(before),
        reason: '整页滚动必须跨一次真实 SQLite snapshot revision 更新');
    expect(find.byType(CustomScrollView), findsOneWidget,
        reason: '切组后仍然只该有一条滚动流');
    final afterPosition = tester
        .state<ScrollableState>(find
            .descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable))
            .first)
        .position;
    // 注意断言方向：**不是** closeTo(原来的 400 附近)，也不是"回到 0"。
    // 整页 ScrollController 跨切组存活，所以位置保持在切走时的地方（除非
    // 新组内容更短、几何上被 clamp）—— 这里只要求它不擅自跳回某个"记忆值"。
    expect(afterPosition.pixels, lessThanOrEqualTo(offsetBeforeSwitch + 1),
        reason: '切组不该按组**恢复**到更大的旧偏移（PageStorageKey 已移除）；'
            '内容变短时被 clamp 回更小值是几何结果，允许');
    expect(afterPosition.maxScrollExtent, greaterThan(0),
        reason: '切回后整页仍应可滚（默认组夹数没变少）');
    await close(tester);
  });

  testWidgets('跨组：夹在第二组里也能从组页签打开，且顶栏显示所属组', (tester) async {
    await launch(tester);
    await selectGroup(tester, groupBName);
    // `folderC` 是**空夹**（fixture 只给 A/B 灌 80 部，见 setUp；case9 还断言
    // 它为空），所以这里只能等「暂无漫画」空态，不能等 GridView。
    await openFolder(tester, folderC, expectEmpty: true);
    final breadcrumb =
        find.byKey(const ValueKey<String>('favorite-group-folder-breadcrumb'));
    expect(breadcrumb.hitTestable(), findsOneWidget,
        reason: '跨组打开后面包屑必须实际可见可点');
    expect(
      find.descendant(
        of: breadcrumb,
        // 面包屑已删除，分组与夹名合并到顶栏显示，格式为「分组-收藏夹」。
        matching: find.text('$groupBName-$folderC'),
      ),
      findsOneWidget,
      reason: '顶栏必须显示所属组与夹名',
    );
    await close(tester);
  });

  testWidgets('删除含非空收藏夹的当前组后迁回默认组且漫画仍在 SQLite', (tester) async {
    final groupId = groups.snapshot.groups
        .singleWhere(
          (group) => group.displayName == groupBName,
        )
        .groupId;
    // ⚠️ 顺序有要求：`launch()` 的首屏断言是「默认组里能看到 folderA」
    // （`launch` 内 L403 的 `until`）。本用例后面会把 folderA 移进组 B，所以
    // **必须先把首屏挂起来、再移组**，否则默认组里没有 folderA、该 `until`
    // 永不成立（144 实测：Expected true/Actual false，栈指到 launch L403）。
    // `launch` 由 8 条用例共用，不在这里改它。
    await launch(tester);
    // ignore: avoid_print
    print('[ds-u] case9 C after-launch');
    // ignore: avoid_print
    print('[ds-u] case9 A before-moveFolders');
    // `moveFolders` 是结构提交，走 `runExclusive`（root Zone）。在 testWidgets 主体里
    // 裸 await 它，续体属 fake Zone、队列在 root Zone，等待期间既不 pump 也不推进
    // 真实事件循环 ⇒ 永不完成（143 实测：A 打印、B 未打印，停滞 9 分钟 CPU delta 0）。
    await tester.runAsync(
        () => groups.moveFolders(folders: [folderA], targetGroupId: groupId));
    await tester.pump();
    // ignore: avoid_print
    print('[ds-u] case9 B after-moveFolders '
        'groups=${groups.snapshot.groups.length}');
    await selectGroup(tester, groupBName);
    // ignore: avoid_print
    print('[ds-u] case9 D after-selectGroup');
    expect(folderTile(folderC), findsOneWidget);
    expect(folderTile(folderA), findsOneWidget);
    expect(manager.getAllComics(folderA), hasLength(80));

    // 通过长按分组页签弹出的**针对该组**菜单删除当前组（真实入口）。
    //
    // 断言变更（本轮交互调整）：原来点的是页签条右端 `byTooltip('分组管理')`
    // 那个按钮，用户要求删掉它、改成"长按分组就能出菜单并且还能具体到某个
    // 菜单"，所以入口换成真实的长按手势。删除语义本身逐字未放松。
    expect(find.byTooltip('分组管理'), findsNothing,
        reason: '页签条右端的「分组管理」按钮必须已经删除（长按才是唯一入口）');
    await openGroupMenu(tester, groupBName);
    // ignore: avoid_print
    print('[ds-u] case9 after-manage-sheet groups=${groups.snapshot.groups.length} '
        'deleteEntry=${find.text('删除分组').evaluate().length}');
    await tester.tap(find.text('删除分组'));
    await settleMenuRoute(tester);
    // ignore: avoid_print
    print('[ds-u] case9 after-confirm-dialog groups=${groups.snapshot.groups.length} '
        'confirmBtn=${find.widgetWithText(FilledButton, '删除分组').evaluate().length} '
        'migrateText=${find.textContaining('迁回').evaluate().length}');
    expect(find.textContaining('迁回'), findsOneWidget,
        reason: '确认框必须说明收藏夹会迁回默认组');
    await tester.tap(find.widgetWithText(FilledButton, '删除分组'));
    // ignore: avoid_print
    print('[ds-u] case9 after-delete-tap groups=${groups.snapshot.groups.length}');
    await tester.pump();
    // ignore: avoid_print
    print('[ds-u] case9 after-pump groups=${groups.snapshot.groups.length}');
    // ⚠️ **不要在这里再调一次 `groups.deleteGroup(groupId)`**。
    // 上面那次点击已经通过真实 UI 入口发起了一次结构提交；`deleteGroup` 走
    // `_runStructural` → `manager.runExclusive`（串行队列，见
    // `local_favorite_group_service.dart` L2952-2966）。第二次调用会排在第一次
    // 后面，而 `runAsync` 期间不 pump，第一次提交的 fake-zone 续体推进不了、
    // 队列尾永不释放 → 第二次永远不开始 → `runAsync` 永不返回 →
    // 整条用例 10 分钟超时（137 实测；125 只单独调一次所以 inRunAsync=true，
    // 两者并不矛盾）。
    // 正确做法：让 UI 发起的那一次自己推进完 —— `until` 的 tick 交替
    // 「真实延时（推进 sqlite/IO）+ pump（推进 fake 续体）」。
    await until(tester, () => groups.snapshot.groups.length == 1);
    await tester.pump(const Duration(milliseconds: 400));

    final defaultId = groups.snapshot.defaultGroupId;
    expect(groups.snapshot.groupIdOfFolder(folderA), defaultId);
    expect(groups.snapshot.groupIdOfFolder(folderC), defaultId);
    expect(folderTile(folderA), findsOneWidget, reason: '删组后非空收藏夹必须迁回默认组');
    expect(manager.getAllComics(folderA), hasLength(80),
        reason: '删组只迁归属，真实 SQLite 中的 80 部漫画必须保留');
    expect(manager.comicExists(folderA, 'A-0', type.key), isTrue);
    expect(manager.comicExists(folderA, 'A-79', type.key), isTrue);
    expect(manager.getAllComics(folderC), isEmpty);
    await close(tester);
  });

  testWidgets('切组不重读两库：夹数量与 groupId 来自同一份已提交快照', (tester) async {
    await launch(tester);
    final before = groups.snapshot.revision;
    final countBefore = groups.snapshot.folders.length;
    await selectGroup(tester, groupBName);
    await selectGroup(tester, defaultGroupLabel());
    expect(groups.snapshot.revision, before,
        reason: '切组只是显示切换，不应触发结构提交（revision 变化）');
    expect(groups.snapshot.folders.length, countBefore);
    await close(tester);
  });

  // ───────────────────────── 定位用诊断（round4） ─────────────────────────
  //
  // ⚠️ 这两个用例是**诊断**，不是回归契约：它们只回答一个问题 ——
  // `OpenFavoriteComicHelper.resolveOpenTarget` / `service.deleteGroup` 这类
  // 「产品里会走真实 IO」的异步入口，**在 `runAsync`（真实事件循环）里能否
  // 在有限时间内完成**。
  //
  //   能在 runAsync 内完成 → 挂点在「fake Zone 里的点击回调」，属测试推进方式；
  //   在 runAsync 内也完不成 → 挂点在产品侧（内部等回了 fake Zone 才能推进的
  //   续体，如 `LocalLibraryManager._refreshTask` 跨用例缓存、普通 `Completer`
  //   等），测试侧治不了，须转生产排查。
  //
  // 结论待 B 实测；此处只断言"有限时间内返回"，不带任何业务期望。

  /// 真实 IO 入口的可完成性探针：返回是否在 [timeout] 内完成。
  Future<bool> probeCompletes(
    WidgetTester tester,
    Future<void> Function() body, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    var done = false;
    await tester.runAsync(() async {
      try {
        await body().timeout(timeout);
        done = true;
      } catch (error, stack) {
        // 打印而不失败：诊断要的是"完成/未完成"，不是业务结果。
        // ignore: avoid_print
        print('[ds-u-hang] probe 未在 $timeout 内完成: $error\n$stack');
      }
    });
    return done;
  }

  // 保留为诊断工具，但**默认 skip**：125 已给出结论（冷路径超时 / 热路径完成），
  // 它们是取证用途，不应参与回归计数。需要复现时临时去掉 skip 或按 -n 过滤。
  testWidgets('[诊断] resolveOpenTarget 能否在 runAsync 内完成', (tester) async {
    await launch(tester);
    await openFolder(tester, folderA);
    final comic = item('A-0');
    // 先探一次冷路径：此时 `_refreshTask` 可能还是上一个用例留下的实例。
    final cold = await probeCompletes(
      tester,
      () async {
        final target = await OpenFavoriteComicHelper.resolveOpenTarget(comic);
        // ignore: avoid_print
        print('[ds-u-hang] resolveOpenTarget(冷) = ${target.runtimeType}');
      },
    );
    // 再探一次热路径：若第一次把内部缓存填好了，第二次应能完成。
    final warm = await probeCompletes(
      tester,
      () async {
        final target = await OpenFavoriteComicHelper.resolveOpenTarget(comic);
        // ignore: avoid_print
        print('[ds-u-hang] resolveOpenTarget(热) = ${target.runtimeType}');
      },
    );
    // ignore: avoid_print
    print('[ds-u-hang] resolveOpenTarget coldDone=$cold warmDone=$warm');
    // 诊断断言：真热路径必须能完成（否则产品侧确有跨 Zone 悬挂）。
    expect(warm, isTrue,
        reason: 'resolveOpenTarget 在 runAsync 内 2s 未完成 → 产品侧存在 fake-Zone 悬挂；'
            'coldDone=$cold');
    await close(tester);
  }, skip: true);

  testWidgets('[诊断] deleteGroup 能否在 runAsync 内完成', (tester) async {
    final groupId = groups.snapshot.groups
        .singleWhere((group) => group.displayName == groupBName)
        .groupId;
    final done = await probeCompletes(
      tester,
      () async {
        await groups.deleteGroup(groupId);
        // ignore: avoid_print
        print('[ds-u-hang] deleteGroup done, groups=${groups.snapshot.groups.length}');
      },
      timeout: const Duration(seconds: 5),
    );
    // ignore: avoid_print
    print('[ds-u-hang] deleteGroup inRunAsync=$done');
    expect(done, isTrue,
        reason: 'deleteGroup（runExclusive/root Zone）在 runAsync 内 5s 未完成');
  }, skip: true);
}
