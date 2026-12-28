/// 052 · 历史页点击 → 三档打开方式的 Widget 层契约测试。
///
/// 只验"点击历史项后执行了哪个动作 / 把哪个页面交给 push"，**不真正构造阅读器**：
/// `ComicReadingPage` 构造会 `StateController.put`、按来源派生会话内翻页方式
/// （不写 `settings[9]`）并 `unawaited` 观察器（comic_reading_page.dart）。因此用两个既有接缝
/// （`debugHistoryPagePusher` / `debugResolveDownloadedItem`）加本轮新增的
/// `debugHistoryOpenActionObserver` 判定落点。
///
/// 「直接阅读」档会真的调用 `ensureHistoryBeforeRead` 写内存 DB —— 这是**故意**
/// 的：同时验证"迁移而不是复制"（旧 target 行删除、新下载 id 行保留 ep/page）。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/pages/history_open.dart';
import 'package:picakeep/pages/history_page.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';

const _insertSql = 'INSERT INTO history VALUES(?,?,?,?,?,?,?,?,?,?)';

/// 列序与 `History.fromRow` 一致：
/// target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page
void _seed(
  Database db,
  String target, {
  int time = 1,
  required int type,
  int ep = 1,
  int page = 5,
  int maxPage = 10,
}) {
  db.execute(_insertSql, [
    target,
    '标题$target',
    '作者',
    '',
    time,
    type,
    ep,
    page,
    '',
    maxPage,
  ]);
}

Finder _tiles() => find.byWidgetPredicate((w) => w is DownloadedComicTile);

Widget _app() => MaterialApp(
      navigatorKey: App.navigatorKey,
      home: const HistoryPage(),
    );

void main() {
  setUpAll(() {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
          '${Directory.current.path}/windows/sqlite3.dll',
        ),
      );
    }
    // 测试进程内 `ComicSource.sources` 是空表；不注册则 `comicSourceForHistory`
    // 恒为 null，在线分支用例必然退化成"未找到在线来源"。
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    // 本文件验证「怎么去」（详情页 / 直接阅读 / 每次询问），不是 R18 可见性。
    // 默认设置里 R18 内置源隐藏，会让在线分支走到降级提示，与本文件目标无关。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
  });

  tearDownAll(() {
    ComicSource.sources.clear();
    appdata.settings[comicSourceSettingsIndex] = '';
  });

  late Database primary;
  late HistoryManager manager;
  late HistoryManager? savedCache;
  late List<HistoryOpenAction> observed;

  setUp(() {
    primary = sqlite3.openInMemory();
    manager = HistoryManager.withDatabasesForTesting(primary);
    savedCache = HistoryManager.cache;
    HistoryManager.cache = manager;
    SharedPreferences.setMockInitialValues({});
    appdata.settings[50] = 'zh';
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    App.mainNavigatorKey = null;
    debugHistoryPagePusher = null;
    debugResolveDownloadedItem = null;
    debugHistoryOpenActionObserver = null;
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeDetailFirst;
    observed = <HistoryOpenAction>[];
    debugHistoryOpenActionObserver = observed.add;
  });

  tearDown(() {
    debugHistoryPagePusher = null;
    debugResolveDownloadedItem = null;
    debugHistoryOpenActionObserver = null;
    App.mainNavigatorKey = null;
    HistoryManager.cache = savedCache;
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeDetailFirst;
    primary.dispose();
  });

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(_app());
    // `initState` 里 `_loadHistoryItems()` 有 await，多 pump 几帧让它落地。
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> tapFirst(WidgetTester tester) async {
    await tester.tap(_tiles().first);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  /// 底部菜单入场/退场动画；历史页有异步加载，不能用 `pumpAndSettle`。
  Future<void> pumpSheet(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  Future<void> tapSheetItem(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  testWidgets('默认档保持 044：本地命中进 LocalComicDetailPage，DB 零改写',
      (tester) async {
    _seed(primary, '1472970', type: HistoryType.jmComic.value);
    final local = DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: const [0, 1],
      epNames: const ['第1话', '第2话', '第3话'],
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => local;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(observed.last, isA<HistoryOpenShowDetail>());
    expect(captured, isNotNull, reason: '默认档必须 push 详情页');
    expect(captured!(), isA<LocalComicDetailPage>());
    expect(manager.findSync('1472970'), isNotNull,
        reason: '默认档不得改写历史 target');
    expect(manager.findSync('jm1472970'), isNull,
        reason: '默认档不得执行 ensureHistoryBeforeRead');
  });

  testWidgets('直接阅读：进阅读器并落在历史 ep/page，历史行迁移到下载 id',
      (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeDirectRead;
    _seed(primary, '1472970', type: HistoryType.jmComic.value, ep: 2);
    final local = DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: const [0, 1],
      epNames: const ['第1话', '第2话', '第3话'],
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => local;

    await pumpPage(tester);
    await tapFirst(tester);
    // ensureHistoryBeforeRead 含异步落库，补几帧。
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }

    expect(observed.last, isA<HistoryOpenReadNow>());
    final read = observed.last as HistoryOpenReadNow;
    expect(read.ep, 2);
    expect(read.page, 5);
    expect(read.item, same(local));
    expect(captured, isNotNull, reason: '直读档必须 push 阅读页构造器');

    final migrated = manager.findSync('jm1472970');
    expect(migrated, isNotNull, reason: '必须先确保本地 id 那一行存在');
    expect(migrated!.ep, 2);
    expect(migrated.page, 5);
    expect(manager.findSync('1472970'), isNull, reason: '迁移应删除旧 target 行');
    expect(manager.getAll().length, 1, reason: '迁移而不是复制');
  });

  testWidgets('直接阅读：在线未下载 EH 历史退回在线详情，不构造阅读器',
      (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeDirectRead;
    const link = 'https://e-hentai.org/g/2009163/61926e092e/';
    _seed(primary, link, type: HistoryType.ehentai.value);
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(observed.any((a) => a is HistoryOpenReadNow), isFalse,
        reason: '在线未下载条目不可能直读');
    expect(captured, isNotNull);
    final page = captured!();
    expect(page, isA<EhentaiComicPageV2>());
    expect((page as EhentaiComicPageV2).link, link);
  });

  testWidgets('直接阅读：目标话未下载时钳到可读位置（ep=5 → 1）', (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeDirectRead;
    _seed(primary, '1472970', type: HistoryType.jmComic.value, ep: 5);
    final local = DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: const [0],
      epNames: const ['第1话', '第2话', '第3话'],
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => local;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(observed.last, isA<HistoryOpenReadNow>());
    expect((observed.last as HistoryOpenReadNow).ep, 1);
    expect(captured, isNotNull);
  });

  testWidgets('每次询问：继续阅读 → ReadNow(2,5) 并 push', (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeAsk;
    _seed(primary, '1472970', type: HistoryType.jmComic.value, ep: 2);
    final local = DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: const [0, 1],
      epNames: const ['第1话', '第2话', '第3话'],
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => local;

    await pumpPage(tester);
    await tapFirst(tester);
    await pumpSheet(tester);

    expect(find.text('进入详情页'), findsOneWidget);
    expect(find.text('继续阅读'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    await tapSheetItem(tester, '继续阅读');

    expect(observed.last, isA<HistoryOpenReadNow>());
    final read = observed.last as HistoryOpenReadNow;
    expect(read.ep, 2);
    expect(read.page, 5);
    expect(captured, isNotNull);
  });

  testWidgets('每次询问：进入详情页 → LocalComicDetailPage', (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeAsk;
    _seed(primary, '1472970', type: HistoryType.jmComic.value);
    final local = DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: const [0, 1],
      epNames: const ['第1话', '第2话', '第3话'],
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => local;

    await pumpPage(tester);
    await tapFirst(tester);
    await pumpSheet(tester);
    await tapSheetItem(tester, '进入详情页');

    expect(observed.last, isA<HistoryOpenShowDetail>());
    expect(captured, isNotNull);
    expect(captured!(), isA<LocalComicDetailPage>());
  });

  testWidgets('每次询问：取消 → 不跳转、无提示', (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeAsk;
    _seed(primary, '1472970', type: HistoryType.jmComic.value);
    final local = DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: const [0, 1],
      epNames: const ['第1话', '第2话', '第3话'],
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => local;

    await pumpPage(tester);
    await tapFirst(tester);
    await pumpSheet(tester);
    await tapSheetItem(tester, '取消');
    await tester.pump(const Duration(milliseconds: 300));

    expect(captured, isNull);
    expect(find.byType(SnackBar), findsNothing);
    expect(observed.last, isA<HistoryOpenAsk>());
  });

  testWidgets('每次询问：在线条目只有「进入详情页」，没有「继续阅读」',
      (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeAsk;
    const link = 'https://e-hentai.org/g/2009163/61926e092e/';
    _seed(primary, link, type: HistoryType.ehentai.value);
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);
    await pumpSheet(tester);

    expect(find.text('进入详情页'), findsOneWidget);
    expect(find.text('继续阅读'), findsNothing);
    expect(find.text('取消'), findsOneWidget);

    await tapSheetItem(tester, '进入详情页');
    expect(captured, isNotNull);
    expect(captured!(), isA<EhentaiComicPageV2>());
  });

  testWidgets('每次询问：失效条目不弹菜单，只提示', (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeAsk;
    _seed(primary, '12345', type: HistoryType.hitomi.value);
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('取消'), findsNothing, reason: '失效条目不得弹菜单');
    // hitomi 没有内置实现，且测试环境未装同站点 JS 源 → 候选链给「JS 源未安装」。
    // 改造前这里硬编码「本版本没有该来源」，会让装了 JS 源的用户也永远打不开。
    expect(find.text('JS 源「hitomi」未安装'), findsOneWidget);
    expect(captured, isNull);
    expect(observed.last, isA<HistoryOpenTellUnavailable>());
  });

  testWidgets('脏值 9：回落详情页优先', (tester) async {
    appdata.settings[historyOpenModeSettingIndex] = '9';
    _seed(primary, '1472970', type: HistoryType.jmComic.value);
    final local = DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: const [0, 1],
      epNames: const ['第1话', '第2话', '第3话'],
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => local;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(captured, isNotNull);
    expect(captured!(), isA<LocalComicDetailPage>());
    expect(observed.any((a) => a is HistoryOpenReadNow), isFalse);
  });
}
