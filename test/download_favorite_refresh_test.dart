import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/pages/download_page.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

FavoriteItem favorite(String id) => FavoriteItem(
    target: id,
    name: 'Fixture $id',
    coverPath: '',
    author: 'Author',
    type: FavoriteType.jm,
    tags: []);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));
  final manager = LocalFavoritesManager();
  final paths = PathProviderPlatform.instance;
  final mode = managedDataSourceMode;
  late List<String> settings;
  late Directory workspace;
  late Directory root;
  var serial = 0;
  setUpAll(() async {
    settings = List.of(appdata.settings);
    workspace = await Directory.systemTemp.createTemp('pk04_refresh_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });
  setUp(() async {
    root = await Directory('${workspace.path}/${serial++}').create();
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[downloadedLibraryViewSettingIndex] = 'local';
    appdata.settings[22] = '${root.path}/downloads';
    appdata.settings[72] = '1';
    appdata.settings[73] = '0';
    await Directory(appdata.settings[22]).create();
    // 收藏写入口经组服务串行队列；组库与 pending 索引显式钉到本用例临时目录，
    // 不能落到 ambient 根或 `App.dataPath`。
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('A');
    await manager.createFolder('B');
  });
  tearDown(() async {
    downloadManager.dispose();
    // 顺序是硬约束：先让组服务 settle 在飞操作并关 sidecar，再关 legacy 句柄，
    // 最后复位单例，下一个用例才能重新 init。
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });
  tearDownAll(() {
    PathProviderPlatform.instance = paths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(mode);
    appdata.settings
      ..clear()
      ..addAll(settings);
  });
  Future<void> fixture({int count = 2}) async {
    final dir = await Directory('${appdata.settings[22]}/Fixture').create();
    await File('${dir.path}/cover.png')
        .writeAsBytes(image.encodePng(image.Image(width: 3, height: 2)));
    await File('${dir.path}/1.png')
        .writeAsBytes(image.encodePng(image.Image(width: 3, height: 2)));
    final db = sqlite3.open('${appdata.settings[22]}/download.db');
    db.execute(
        'CREATE TABLE download(id TEXT PRIMARY KEY,title TEXT,subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
    for (var i = 0; i < count; i++) {
      // Different directory identities let the real loader retain the whole list.
      final name = 'Fixture$i';
      await Directory('${appdata.settings[22]}/$name').create();
      await File('${dir.path}/cover.png')
          .copy('${appdata.settings[22]}/$name/cover.png');
      await File('${dir.path}/1.png')
          .copy('${appdata.settings[22]}/$name/1.png');
      db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
        'jm${123 + i}',
        'Fixture ${123 + i}',
        'Author',
        1710000000000 + i,
        name,
        1.0,
        jsonEncode({
          'comicId': '${123 + i}',
          'name': 'Fixture ${123 + i}',
          'author': 'Author',
          'downloadedChapters': [0],
          'epNames': ['First']
        })
      ]);
    }
    db.dispose();
  }

  Future<DownloadPageLogic> launch(WidgetTester tester, {int count = 2}) async {
    await tester.runAsync(() => fixture(count: count));
    await tester.runAsync(() async {
      await tester.pumpWidget(const MaterialApp(home: DownloadPage()));
      for (var i = 0;
          i < 500 && StateController.find<DownloadPageLogic>().loading;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    final logic = StateController.find<DownloadPageLogic>();
    expect(logic.loading, isFalse);
    expect(logic.baseComics, hasLength(count));
    return logic;
  }

  Finder tiles() => find.byWidgetPredicate((w) => w is DownloadedComicTile);
  DownloadedComicTile tile(WidgetTester tester, String id) => tester
      .widgetList<DownloadedComicTile>(tiles())
      .singleWhere((w) => w.comicID == id);

  /// 写库是真实 IO + 组服务串行队列：`testWidgets` 的假时钟不会推进它，必须借
  /// `runAsync` 让真实事件循环跑完这次持久提交。提交完成后**不**在这里 pump，
  /// 让调用方按原有节奏 `notify`，从而保留"通知合并/16ms 窗口"的既有断言口径。
  Future<void> mutate(
      WidgetTester tester, Future<void> Function() action) async {
    await tester.runAsync(action);
  }

  Future<void> notify(WidgetTester tester) async {
    await tester.pump();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump(const Duration(milliseconds: 20));
    await tester.pump();
  }

  testWidgets(
      'mounted real VM updates false true false without reloading or losing selection',
      (tester) async {
    final logic = await launch(tester);
    expect(tile(tester, 'jm123').isFavoriteOverride, isFalse);
    final original = tile(tester, 'jm123');
    logic.selecting = true;
    logic.selected[0] = true;
    logic.selectedNum = 1;
    logic.keyword = 'kept';
    final selected = List.of(logic.selected);
    final base = logic.baseComics;
    final comics = logic.comics;
    LogManager.clear();
    await mutate(tester, () => manager.addComic('A', favorite('123')));
    await notify(tester);
    expect(tile(tester, 'jm123').isFavoriteOverride, isTrue);
    expect(find.byIcon(Icons.bookmark_rounded), findsOneWidget);
    await mutate(tester, () async {
      await manager.addComic('B', favorite('123'));
      await manager.deleteComicWithTarget('A', '123', FavoriteType.jm);
    });
    await notify(tester);
    expect(tile(tester, 'jm123').isFavoriteOverride, isTrue);
    await mutate(tester,
        () => manager.deleteComicWithTarget('B', '123', FavoriteType.jm));
    await notify(tester);
    expect(tile(tester, 'jm123').isFavoriteOverride, isFalse);
    expect(find.byIcon(Icons.bookmark_rounded), findsNothing);
    expect(StateController.find<DownloadPageLogic>(), same(logic));
    expect(logic.baseComics, same(base));
    expect(logic.comics, same(comics));
    expect(logic.keyword, 'kept');
    expect(logic.selected, selected);
    expect(logic.selectedNum, 1);
    expect(logic.selecting, isTrue);
    final latest = tile(tester, 'jm123');
    expect(latest.author, original.author);
    expect(latest.imageProvider, same(original.imageProvider));
    expect(
        latest.readingHistoryOverride, same(original.readingHistoryOverride));
    expect(
        LogManager.logs.where((l) => l.content.startsWith('reload ')), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    LogManager.clear();
    await mutate(tester, () => manager.addComic('A', favorite('123')));
    await notify(tester);
    expect(
        LogManager.logs.where((l) => l.content.startsWith('favorites.refresh')),
        isEmpty);
  });

  testWidgets('1100 items coalesce 100 changes and retain lazy list/scroll',
      (tester) async {
    final logic = await launch(tester, count: 1100);
    expect(tiles().evaluate().length, lessThan(1100));
    final scroll =
        tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    scroll.jumpTo(400);
    await tester.pumpAndSettle();
    expect(scroll.pixels, greaterThan(0));
    final offset = scroll.pixels;
    LogManager.clear();
    // 100 次单条写入 = 100 次文件夹通知；期间不 pump，16ms 窗口不会开，因此它们
    // 必须合并成**一次**刷新。每条都是持久完成 Future，逐个 await 保证真落盘。
    await mutate(tester, () async {
      for (var i = 0; i < 100; i++) {
        await manager.addComic('A', favorite('${123 + i}'));
      }
    });
    await notify(tester);
    final refreshes = LogManager.logs
        .where((l) => l.content.startsWith('favorites.refresh'))
        .toList();
    expect(refreshes, hasLength(1));
    expect(refreshes.single.content, contains('items=1100'));
    // ignore: avoid_print
    print(
        'PERF ${refreshes.single.content} mountedTiles=${tiles().evaluate().length} scroll=$offset/${scroll.pixels}');
    expect(scroll.pixels, offset);
    expect(logic.baseComics, hasLength(1100));
    expect(
        LogManager.logs.where((l) => l.content.startsWith('reload ')), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
      'load-time changes drain after commit and binding stays idempotent',
      (tester) async {
    final logic = await launch(tester);
    logic.bindLocalDataRefresh();
    logic.bindLocalDataRefresh();
    await tester.runAsync(() async {
      final loading = logic.reload();
      // 变更必须在 reload 在飞时发起（原语义：提交后的排空）；写入本身是持久完成
      // Future，所以先拿到它、等 reload 结束再确认它完成，顺序不变。
      final adding = manager.addComic('A', favorite('123'));
      await loading;
      await adding;
    });
    await notify(tester);
    expect(tile(tester, 'jm123').isFavoriteOverride, isTrue);
    LogManager.clear();
    await mutate(tester,
        () => manager.deleteComicWithTarget('A', '123', FavoriteType.jm));
    await notify(tester);
    expect(
        LogManager.logs.where((l) => l.content.startsWith('favorites.refresh')),
        hasLength(1));
    expect(tile(tester, 'jm123').isFavoriteOverride, isFalse);
    // Queue a refresh then destroy the page before the 16ms window expires.
    await mutate(tester, () => manager.addComic('A', favorite('123')));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    LogManager.clear();
    await notify(tester);
    expect(
        LogManager.logs.where((l) => l.content.startsWith('favorites.refresh')),
        isEmpty);
    await tester.runAsync(() async {
      await tester.pumpWidget(const MaterialApp(home: DownloadPage()));
      for (var i = 0;
          i < 100 && StateController.find<DownloadPageLogic>().loading;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await notify(tester);
    final next = StateController.find<DownloadPageLogic>();
    expect(next, isNot(same(logic)));
    LogManager.clear();
    await mutate(tester,
        () => manager.deleteComicWithTarget('A', '123', FavoriteType.jm));
    await notify(tester);
    expect(
        LogManager.logs.where((l) => l.content.startsWith('favorites.refresh')),
        hasLength(1));
    expect(tile(tester, 'jm123').isFavoriteOverride, isFalse);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
      'badge disabled skips refresh and existing settings reload restores latest state',
      (tester) async {
    appdata.settings[72] = '0';
    final logic = await launch(tester);
    LogManager.clear();
    await mutate(tester, () => manager.addComic('A', favorite('123')));
    await notify(tester);
    expect(find.byIcon(Icons.bookmark_rounded), findsNothing);
    expect(
        LogManager.logs.where((l) => l.content.startsWith('favorites.refresh')),
        isEmpty);
    appdata.settings[72] = '1';
    await tester.runAsync(() => logic.reload());
    await tester.pumpAndSettle();
    await notify(tester);
    expect(tile(tester, 'jm123').isFavoriteOverride, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
      'covered page receives favorites and pure remote page skips local query',
      (tester) async {
    final logic = await launch(tester);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Detail route'))));
    await tester.pumpAndSettle();
    await mutate(tester, () => manager.addComic('A', favorite('123')));
    await notify(tester);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(StateController.find<DownloadPageLogic>(), same(logic));
    expect(tile(tester, 'jm123').isFavoriteOverride, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.pumpWidget(
          const MaterialApp(home: DownloadPage(remoteRootId: 'fixture-root')));
      for (var i = 0;
          i < 100 && StateController.find<DownloadPageLogic>().loading;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    LogManager.clear();
    await mutate(tester,
        () => manager.deleteComicWithTarget('A', '123', FavoriteType.jm));
    await notify(tester);
    expect(
        LogManager.logs.where((l) => l.content.startsWith('favorites.refresh')),
        isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  /// 对话框/批量提交要等真实持久完成：借 `runAsync` 推进真实事件循环，再有界
  /// pump。上限只用于防挂死，不是等待时长；条件不达成即判失败。
  Future<void> until(WidgetTester tester, bool Function() ready,
      {int maxRounds = 300, String? reason}) async {
    for (var i = 0; i < maxRounds && !ready(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    // 条件可能在上一帧 build 之后才成立；补一帧让收尾的提示/overlay 真正上屏。
    await tester.pump();
  }

  Future<void> openBatch(WidgetTester tester, DownloadPageLogic logic) async {
    logic.selecting = true;
    logic.selected = List.filled(logic.comics.length, true);
    logic.selectedNum = logic.comics.length;
    logic.update();
    await tester.pump();
    await tester.tap(find.byIcon(Icons.more_horiz).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加至本地收藏'));
    await tester.pumpAndSettle();
  }

  /// 面板的列表在 800×600 测试视口下比手机矮：新建区在列表末尾，先滚到它。
  Future<void> scrollToCreateFolderInput(WidgetTester tester) async {
    await tester.scrollUntilVisible(
      find.text('新建并选中'),
      120,
      scrollable: find
          .descendant(
            of: find.byType(BottomSheet),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
      'real menu two books two folders completes selection; cancel preserves it',
      (tester) async {
    final logic = await launch(tester);
    await openBatch(tester, logic);
    expect(find.byType(BottomSheet), findsOneWidget,
        reason: '2026-12-19 真机反馈后：已下载页复用本地收藏「复制到收藏夹」同一底部面板');
    expect(find.byType(AlertDialog), findsNothing, reason: '旧单选圆圈对话框已替换');
    await scrollToCreateFolderInput(tester);
    await tester.enterText(find.byType(TextField), 'Staged');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    // 新面板没有「取消」按钮：点遮罩关闭（与本地收藏复制面板同一交互）。
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(logic.selecting, isTrue);
    expect(logic.selectedNum, 2);
    expect(manager.folderNames, isNot(contains('Staged')));
    await openBatch(tester, logic);
    await tester.tap(find.text('A'));
    await tester.pump();
    await tester.tap(find.text('B'));
    await tester.pump();
    await tester.tap(find.text('添加到 2 个收藏夹'));
    // 面板提交现在要等真实持久完成：借 runAsync 推进，再有界 pump 到面板关闭。
    await until(tester, () => find.byType(BottomSheet).evaluate().isEmpty,
        reason: '提交必须真实落盘后才关闭面板');
    expect(logic.selecting, isFalse);
    expect(logic.selectedNum, 0);
    expect(logic.selected, everyElement(false));
    expect(find.byType(DownloadPage), findsOneWidget);
    expect(manager.getAllComics('A'), hasLength(2));
    expect(manager.getAllComics('B'), hasLength(2));
    expect(find.text('已添加 4 本到 2 个收藏夹'), findsOneWidget,
        reason: '新汇总口径按关系数报入（2 个收藏夹 × 2 本 = 4）');
    expect(find.byType(SnackBar), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
  testWidgets(
      'real menu partial failure keeps selection; retry and all-existing finish it',
      (tester) async {
    final logic = await launch(tester);
    final db = sqlite3.open('${root.path}/local_favorite.db');
    db.execute(
        "CREATE TRIGGER reject BEFORE INSERT ON B WHEN NEW.target = '123' BEGIN SELECT RAISE(ABORT,'fixture failure'); END;");
    await openBatch(tester, logic);
    await tester.tap(find.text('A'));
    await tester.pump();
    await tester.tap(find.text('B'));
    await tester.pump();
    await tester.tap(find.text('添加到 2 个收藏夹'));
    await until(
        tester, () => find.textContaining('失败 1 本').evaluate().isNotEmpty,
        reason: '失败必须在真实落盘之后才回报');
    expect(logic.selecting, isTrue);
    expect(logic.selectedNum, 2);
    expect(logic.selected, everyElement(true));
    expect(find.textContaining('失败 1 本'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(manager.getAllComics('A'), hasLength(2));
    expect(manager.getAllComics('B'), hasLength(1));
    db.execute('DROP TRIGGER reject');
    db.dispose();
    await openBatch(tester, logic);
    await tester.tap(find.text('A'));
    await tester.pump();
    await tester.tap(find.text('B'));
    await tester.pump();
    await tester.tap(find.text('添加到 2 个收藏夹'));
    await until(tester, () => find.byType(BottomSheet).evaluate().isEmpty,
        reason: '重试必须真实落盘后才关闭面板');
    expect(logic.selecting, isFalse);
    expect(manager.getAllComics('B'), hasLength(2));
    await openBatch(tester, logic);
    await tester.tap(find.text('A'));
    await tester.pump();
    await tester.tap(find.text('B'));
    await tester.pump();
    await tester.tap(find.text('添加到 2 个收藏夹'));
    await until(tester, () => find.byType(BottomSheet).evaluate().isEmpty,
        reason: '全部已存在也必须真正走完提交');
    expect(logic.selecting, isFalse);
    expect(logic.selectedNum, 0);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
  testWidgets(
      'selection replaced while dialog is open does not clear a new session',
      (tester) async {
    final logic = await launch(tester);
    await openBatch(tester, logic);
    logic.selected = List.filled(logic.comics.length, false);
    logic.selected[0] = true;
    logic.selectedNum = 1;
    await tester.tap(find.text('A'));
    await tester.pump();
    await tester.tap(find.text('添加到 1 个收藏夹'));
    await until(tester, () => find.byType(BottomSheet).evaluate().isEmpty,
        reason: '提交必须真实落盘后才关闭面板');
    expect(manager.getAllComics('A'), hasLength(2));
    expect(logic.selecting, isTrue);
    expect(logic.selectedNum, 1);
    expect(logic.selected.where((s) => s), hasLength(1));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
      'destroying page while dialog awaits does not update old logic or pop new root',
      (tester) async {
    final logic = await launch(tester);
    await openBatch(tester, logic);
    await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Replacement'))));
    await tester.pumpAndSettle();
    expect(find.text('Replacement'), findsOneWidget);
    expect(logic.selecting, isTrue);
    expect(logic.selectedNum, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载完成新增条目后动效范围键保持不变', (tester) async {
    final logic = await launch(tester, count: 2);
    final hostFinder = find.byType(CoverMotionPageHost);
    final scopeKeyBefore =
        tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey;
    expect(scopeKeyBefore, isNotNull);

    // 模拟一本漫画刚下载完成：真实写库 + 新目录，再发本地资料变更通知。
    await tester.runAsync(() async {
      final dir = await Directory('${appdata.settings[22]}/Finished').create();
      final bytes = image.encodePng(image.Image(width: 3, height: 2));
      await File('${dir.path}/cover.png').writeAsBytes(bytes);
      await File('${dir.path}/1.png').writeAsBytes(bytes);
      final db = sqlite3.open('${appdata.settings[22]}/download.db');
      try {
        db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
          'jm999',
          'Finished',
          'Author',
          1710000009999,
          'Finished',
          1.0,
          jsonEncode({
            'comicId': '999',
            'name': 'Finished',
            'author': 'Author',
            'downloadedChapters': [0],
            'epNames': ['First']
          })
        ]);
      } finally {
        db.dispose();
      }
      App.notifyLocalDataChanged();
    });
    await tester.runAsync(() async {
      for (var i = 0;
          i < 500 && !logic.baseComics.any((item) => item.name == 'Finished');
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();

    expect(logic.baseComics.any((item) => item.name == 'Finished'), isTrue,
        reason: '下载完成通知应把新条目带进列表（复现触发条件）');
    expect(tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey,
        scopeKeyBefore,
        reason: '列表内容变化不应被当成换动效范围；否则 resetPlayed 会让已显示卡重播入场');
    expect(tester.takeException(), isNull);
  });
}
