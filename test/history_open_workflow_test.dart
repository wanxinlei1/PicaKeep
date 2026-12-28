/// 044 · 历史页点击 → 统一打开入口的 Widget 层契约测试。
///
/// 只验"点击历史项把哪个页面交给 push"，**不真正挂载详情页**：
/// EH/NH/JM/Pixiv 详情页 `initState` 会发网络请求，挂载会引入超时/网络桩噪音。
/// 因此通过 `debugHistoryPagePusher` 接缝捕获页面构造器；
/// 本地命中分支通过 `debugResolveDownloadedItem` 接缝伪造，避免真实文件 IO。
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
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/pages/history_open.dart';
import 'package:picakeep/pages/history_page.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/komiic_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';

const _insertSql = 'INSERT INTO history VALUES(?,?,?,?,?,?,?,?,?,?)';

/// 列序与 `History.fromRow` 一致：
/// target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page
void _seed(Database db, String target, {int time = 1, required int type}) {
  db.execute(_insertSql, [
    target,
    '标题$target',
    '作者',
    '',
    time,
    type,
    1,
    5,
    '',
    10,
  ]);
}

Finder _tiles() => find.byWidgetPredicate((w) => w is DownloadedComicTile);

Widget _app() => MaterialApp(
      navigatorKey: App.navigatorKey,
      home: const HistoryPage(),
    );

void main() {
  setUpAll(() {
    // 测试进程内 `ComicSource.sources` 是空表；不注册则 `comicSourceForHistory`
    // 恒为 null，在线分支用例必然退化成"未找到在线来源"。
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
          '${Directory.current.path}/windows/sqlite3.dll',
        ),
      );
    }
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    // 本文件验证的是「点击 → 打开/提示」的路由行为，不是 R18 可见性。
    // 默认设置里 R18 内置源是隐藏的（`r18SourcesVisible == false`），会让
    // picacg/jm/ehentai/nhentai 走到「R18 开关未打开」的降级提示分支，
    // 与本文件要断言的行为无关，故显式打开可见性。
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
  });

  tearDown(() {
    debugHistoryPagePusher = null;
    debugResolveDownloadedItem = null;
    App.mainNavigatorKey = null;
    HistoryManager.cache = savedCache;
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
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

  testWidgets('EH 历史 → 捕获 EhentaiComicPageV2（完整画廊 URL）', (tester) async {
    const link = 'https://e-hentai.org/g/2009163/61926e092e/';
    _seed(primary, link, type: HistoryType.ehentai.value);
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(captured, isNotNull, reason: '点击后必须调用 push 入口');
    final page = captured!();
    expect(page, isA<EhentaiComicPageV2>());
    expect((page as EhentaiComicPageV2).link, link);
  });

  testWidgets('NH 历史 → 捕获 NhentaiComicPageV2', (tester) async {
    _seed(primary, '605366', type: HistoryType.nhentai.value);
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(captured, isNotNull);
    final page = captured!();
    expect(page, isA<NhentaiComicPageV2>());
    expect((page as NhentaiComicPageV2).comicId, '605366');
  });

  testWidgets('JM 历史 → 捕获 JmComicPageV2', (tester) async {
    _seed(primary, '1472970', type: HistoryType.jmComic.value);
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(captured, isNotNull);
    final page = captured!();
    expect(page, isA<JmComicPageV2>());
    expect((page as JmComicPageV2).comicId, '1472970');
  });

  testWidgets('Komiic 历史（大写 hashCode）→ 捕获 KomiicComicPageV2', (tester) async {
    _seed(
      primary,
      'abcd1234',
      type: HistoryType('Komiic'.hashCode).value,
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(captured, isNotNull);
    final page = captured!();
    expect(page, isA<KomiicComicPageV2>());
    expect((page as KomiicComicPageV2).comicId, 'abcd1234');
  });

  testWidgets('hitomi 历史 → 提示 JS 源未安装且不 push（不再硬拒「本版本没有」）',
      (tester) async {
    _seed(primary, '12345', type: HistoryType.hitomi.value);
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);
    // SnackBar 入场动画。
    await tester.pump(const Duration(milliseconds: 300));

    // 本仓确实没有 hitomi 内置实现，但用户可能装了同站点 JS 源；改造前的
    // 硬编码「本版本没有该来源」会让这条路永远走不通，现在改走统一候选链。
    expect(captured, isNull, reason: '未装 JS 源时不得 push 页面');
    expect(find.text('JS 源「hitomi」未安装'), findsOneWidget);
  });

  testWidgets('本地命中 → 捕获 LocalComicDetailPage（不再直接进阅读页）',
      (tester) async {
    _seed(primary, '1472970', type: HistoryType.jmComic.value);
    final local = DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: const [0],
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => local;

    await pumpPage(tester);
    await tapFirst(tester);

    expect(captured, isNotNull);
    final page = captured!();
    expect(page, isA<LocalComicDetailPage>());
    expect((page as LocalComicDetailPage).comic, same(local));
  });

  testWidgets('声明式历史 + 安装身份不存在 → 提示「安装已不可用」且不 push',
      (tester) async {
    _seed(
      primary,
      'declarative:inst-missing:comic-9',
      type: HistoryType.other.value,
    );
    Widget Function()? captured;
    debugHistoryPagePusher = (builder) async => captured = builder;
    debugResolveDownloadedItem = (_) async => null;

    await pumpPage(tester);
    await tapFirst(tester);
    await tester.pump(const Duration(milliseconds: 300));

    expect(captured, isNull);
    expect(
      find.text('原自定义源安装已不可用，无法打开该条目'),
      findsOneWidget,
    );
  });
}
