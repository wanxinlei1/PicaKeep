import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:picakeep/pages/online_comic/pixiv_detail_pager.dart';
import 'package:picakeep/pages/pixiv_local_detail_card.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_loader;
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

// ─────────────────────────────────────────────────────────────────────────────
//  068 · 本地详情推荐按来源隔离 —— widget 层
//
//  只看**推荐区**：卡片数 / 标题 / 空态 / 点击落到哪个 pager。
//
//  ⚠️ 夹具约束（068 §9 R13 / A5b），违者会把「恰好 N 条」变成假红：
//     ① 名字必须是「共享词 + 分隔符 + 差异部分」（用「催眠 上 / 催眠 下」），
//        否则 `_nameTopics` 的中文贪婪正则会抽出整串、topic 交集为空；
//     ② 同源两条的作者串必须相同（JM 用 author、自定义源用 subTitle）；
//     ③ 至少共享 1 个 tag；
//     ④ Pixiv 三条的 authorId 全不写（null → 作者横排不渲染）。
//
//  ⚠️ Pixiv 当前项会走两条真实 IO 路径（`_loadPixivPages` 读本地图片、
//     `pixivLocalFavoriteFolders` 读本地收藏库），读不到是**预期降级**，
//     所以**不要**写 `expect(tester.takeException(), isNull)` 这种全局断言。
// ─────────────────────────────────────────────────────────────────────────────

/// 本地库行（managed 扫描产物）。
LocalLibraryComicItem _localRow({
  required String originalId,
  required String name,
  DownloadType type = DownloadType.other,
  String subTitle = '',
  List<String> tags = const <String>[],
  String sourceDisplayName = '本地扫描',
  String? sourceRowJson,
  String? itemId,
}) {
  return LocalLibraryComicItem(
    itemId: itemId ?? 'local_download::current_download::$originalId',
    originalId: originalId,
    type: type,
    name: name,
    subTitle: subTitle,
    tags: tags,
    sourceDisplayName: sourceDisplayName,
    fileSystemPath: '',
    episodeFiles: const <int, List<String>>{},
    downloadedEps: const <int>[0],
    eps: const <String>['EP 1'],
    localCoverPath: null,
    localStorageExists: true,
    canDelete: false,
    aliases: const <String>[],
    sourceRowJson: sourceRowJson,
  );
}

CustomDownloadedItem _custom({
  required String id,
  required String sourceKey,
  String sourceName = '',
  String name = '作品',
  String subTitle = '同一作者',
  List<String> tags = const <String>['催眠'],
  String comicId = '1',
}) {
  return CustomDownloadedItem(
    id: id,
    name: name,
    subTitle: subTitle,
    tags: tags,
    sourceKey: sourceKey,
    sourceName: sourceName.isEmpty ? sourceKey : sourceName,
    cover: '',
    comicId: comicId,
    downloadedEps: const <int>[0],
  );
}

/// JM 行：`author` 走 json（`resolveDownloadedAuthors` 认 `author`），
/// subTitle 也写同一个值，两条作者链都指向「同一作者」。
LocalLibraryComicItem _jm({
  required String comicId,
  required String name,
  String author = '同一作者',
  List<String> tags = const <String>['催眠'],
}) {
  return _localRow(
    originalId: 'jm$comicId',
    itemId: 'local_download::current_download::jm$comicId',
    type: DownloadType.jm,
    name: name,
    subTitle: author,
    tags: tags,
    sourceDisplayName: '禁漫',
    sourceRowJson: jsonEncode(<String, dynamic>{
      'comicId': comicId,
      'name': name,
      'author': author,
      'tagList': tags,
      'downloadedChapters': const <int>[0],
    }),
  );
}

/// 图集行。
LocalLibraryComicItem _albumRow({
  required String originalId,
  required String name,
}) {
  return _localRow(
    originalId: originalId,
    itemId: 'local_album::$originalId',
    name: name,
    sourceDisplayName: '图集',
  );
}

/// NH 行（跨源干扰项）。
LocalLibraryComicItem _nhentai({
  required String comicId,
  required String name,
}) {
  return _localRow(
    originalId: 'nhentai$comicId',
    itemId: 'local_download::current_download::nhentai$comicId',
    type: DownloadType.nhentai,
    name: name,
    subTitle: '同一作者',
    tags: const <String>['催眠'],
    sourceDisplayName: 'NHentai',
  );
}

/// Pixiv 本地行（现网形态：`sourceRowJson` 可解析）。**不写 authorId**
/// （068 §5 M6-b：三条共用同一 authorId 会让作者横排额外渲染卡片）。
LocalLibraryComicItem _pixivRow({
  required String comicId,
  required String name,
}) {
  final record = _custom(
    id: 'pixiv$comicId',
    sourceKey: 'pixiv',
    sourceName: 'Pixiv',
    name: name,
    subTitle: '同一作者',
    tags: const <String>['催眠'],
    comicId: comicId,
  );
  return _localRow(
    originalId: 'pixiv$comicId',
    itemId: 'local_download::current_download::pixiv$comicId',
    name: name,
    subTitle: '同一作者',
    tags: const <String>['催眠'],
    sourceDisplayName: 'Pixiv',
    sourceRowJson: jsonEncode(record.toJson()),
  );
}

/// Komiic 本地行：写入侧的真实形态是 `sourceKey: 'Komiic'`（大写 K）。
LocalLibraryComicItem _komiicRow({
  required String comicId,
  required String name,
  String sourceKey = 'Komiic',
}) {
  final record = _custom(
    id: 'komiic$comicId',
    sourceKey: sourceKey,
    sourceName: 'Komiic',
    name: name,
    subTitle: '同一作者',
    tags: const <String>['催眠'],
    comicId: comicId,
  );
  return _localRow(
    originalId: 'komiic$comicId',
    itemId: 'local_download::current_download::komiic$comicId',
    name: name,
    subTitle: '同一作者',
    tags: const <String>['催眠'],
    sourceDisplayName: 'Komiic',
    sourceRowJson: jsonEncode(record.toJson()),
  );
}

RemoteLibraryComicItem _remote({required String remoteId, String title = '远程作品'}) {
  final client = RemoteLibraryClient.fromCurrentSettings();
  return RemoteLibraryComicItem(
    client: client,
    remoteId: remoteId,
    rootId: 'root',
    title: title,
    sourceTitle: 'src',
    remotePath: '/$remoteId',
    coverUrl: '',
    detailUrl: '',
    // 给足 detail payload（`hasUsableDetailPayload`）：否则页面会走
    // `_loadRemoteDetailIfNeeded` 发一次真实请求，在测试里既慢又是噪音。
    episodesData: const <RemoteLibraryEpisode>[
      RemoteLibraryEpisode(
        index: 1,
        title: 'ep1',
        path: '/ep1',
        imageCount: 1,
        totalBytes: 0,
        coverUrl: '',
        pages: <String>['u1'],
      ),
    ],
    imageCount: 1,
    totalBytes: 0,
    metadataTags: const <String>['tag'],
  );
}

/// 只找**推荐区**里的标题文本（页面别处也可能有同名文本，这里按字符串精确匹配）。
Finder _text(String value) => find.text(value);

/// `path_provider` 的测试替身（`App.init` 需要 cache/support 目录）。
class _Paths extends PathProviderPlatform {
  _Paths(this.path);

  final String path;

  @override
  Future<String?> getApplicationCachePath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 把页面滚到底部：推荐区（含「下一组推荐」按钮）是 lazy sliver，
/// 视口外的部分不会被 build，不滚到位就 `find` 不到。
Future<void> _scrollToBottom(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    final scrollables = find.byType(Scrollable, skipOffstage: false);
    if (scrollables.evaluate().isEmpty) return;
    final position = tester
        .state<ScrollableState>(scrollables.first)
        .position;
    if (position.pixels >= position.maxScrollExtent) return;
    position.jumpTo(
        (position.pixels + 300).clamp(0.0, position.maxScrollExtent));
    await tester.pump();
  }
}

Future<void> _pump(
  WidgetTester tester,
  DownloadedItem comic,
  List<DownloadedItem> pool, {
  double height = 1400,
}) async {
  tester.view.physicalSize = Size(420, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    navigatorKey: App.navigatorKey,
    home: LocalComicDetailPage(comic: comic, debugLocalItems: pool),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  late Directory temp;
  late List<String> originalSettings;
  late Database historyDb;
  late HistoryManager? savedHistory;
  late List<DownloadedItem> Function() poolHolder;
  final paths = PathProviderPlatform.instance;

  setUpAll(() async {
    // 本地详情页会读历史（`appdata.history.find`）与本地收藏（Pixiv 分支的
    // `pixivLocalFavoriteFolders`）。仓库自带 `windows/sqlite3.dll`，显式
    // override 后用内存库即可跑页面级测试。
    if (Platform.isWindows) {
      sqlite_loader.open.overrideFor(
        sqlite_loader.OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'),
      );
    }
    temp = await Directory.systemTemp.createTemp('pk-068-isolation-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
    historyDb = sqlite3.openInMemory();
    savedHistory = HistoryManager.cache;
    HistoryManager.cache = HistoryManager.withDatabasesForTesting(historyDb);
    await LocalFavoritesManager().init(dataRoots: [temp.path]);
    // 远程夹具需要一个可解析地址（`fromCurrentSettings` 对空地址会抛）。
    // 指向本机不可用端口，全程不会真的请求。
    appdata.settings[remoteServerAddressSettingIndex] = 'http://127.0.0.1:1';
  });

  tearDownAll(() async {
    appdata.settings[remoteServerAddressSettingIndex] = '';
    HistoryManager.cache = savedHistory;
    LocalFavoritesManager().dispose();
    historyDb.dispose();
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    try {
      await temp.delete(recursive: true);
    } on FileSystemException {
      // 收藏库在 Windows 上可能还有句柄，删不掉只留临时目录，不该让套件变红。
    }
  });

  setUp(() {
    originalSettings = List<String>.of(appdata.settings);
    // 每个用例显式写推荐模式：**不依赖默认值**（同源过滤是纯筛选，若模式被
    // 改成 '4' 且夹具没有共享标签，就会 0 条假红）。
    appdata.settings[localDetailRecommendationSettingIndex] = '0';
    App.mainNavigatorKey = null;
    poolHolder = () => const <DownloadedItem>[];
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() {
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    App.mainNavigatorKey = null;
  });

  group('A2 · 本地漫画详情不出 Pixiv 推荐', () {
    testWidgets('JM 详情注入含 Pixiv + 图集的池子：推荐区只剩 1 条同源 jm', (tester) async {
      final current = _jm(comicId: '1000', name: '催眠 上');
      final sameSource = _jm(comicId: '2000', name: '催眠 下');
      final pixiv = _pixivRow(comicId: '9001', name: '催眠 插画');
      final album = _albumRow(originalId: 'album1', name: '催眠 图集');
      poolHolder = () => [sameSource, pixiv, album];

      await _pump(tester, current, poolHolder());

      // 推荐区只有 1 条（同源 jm）。
      expect(_text('催眠 下'), findsOneWidget);
      // 跨源条目一条都不该出现。
      expect(find.byType(PixivLocalDetailCard), findsNothing);
      expect(_text('催眠 插画'), findsNothing);
      expect(_text('催眠 图集'), findsNothing);
      expect(_text('相关推荐'), findsOneWidget);
    });

    testWidgets("settings[95] = '5' 时整块隐藏（两个分支都不出标题与空态）", (tester) async {
      appdata.settings[localDetailRecommendationSettingIndex] = '5';
      final current = _jm(comicId: '1000', name: '催眠 上');
      poolHolder = () => [_jm(comicId: '2000', name: '催眠 下')];

      await _pump(tester, current, poolHolder());

      expect(_text('相关推荐'), findsNothing);
      expect(_text('暂无可推荐的本地漫画'), findsNothing);
      expect(_text('催眠 下'), findsNothing);
      expect(_text('下一组推荐'), findsNothing);
    });

    testWidgets("settings[95] = '5' 时 Pixiv 分支同样整块隐藏", (tester) async {
      appdata.settings[localDetailRecommendationSettingIndex] = '5';
      final current = _pixivRow(comicId: '8000', name: '催眠 作品 A');
      poolHolder = () => [_pixivRow(comicId: '8001', name: '催眠 作品 B')];

      await _pump(tester, current, poolHolder());

      expect(_text('相关作品'), findsNothing);
      expect(_text('暂无可推荐的本地插画'), findsNothing);
      expect(find.byType(PixivLocalDetailCard), findsNothing);
      expect(_text('下一组推荐'), findsNothing);
    });
  });

  group('A3/A4 · Pixiv 本地详情的相关作品只出 pixiv 且点击进 pager', () {
    testWidgets('池 [pixiv B, pixiv C, jm]：卡片恰好 2、jm 不出现', (tester) async {
      // 当前项 A **不进池**（自排除会让它消失，断言就不能写成「= 池中 Pixiv 数」）。
      final current = _pixivRow(comicId: '8000', name: '催眠 作品 A');
      final b = _pixivRow(comicId: '8001', name: '催眠 作品 B');
      final c = _pixivRow(comicId: '8002', name: '催眠 作品 C');
      final jm = _jm(comicId: '1000', name: '催眠 作品 JM');
      poolHolder = () => [b, c, jm];

      await _pump(tester, current, poolHolder());

      expect(_text('相关作品'), findsOneWidget);
      expect(find.byType(PixivLocalDetailCard), findsNWidgets(2));
      expect(_text('催眠 作品 JM'), findsNothing);
      // Pixiv 当前项不走 `_emptyRecommendationMessage()`，空态不出现。
      expect(_text('暂无可推荐的本地插画'), findsNothing);
    });

    testWidgets('点击 Pixiv 推荐卡 → PixivDetailPager(scope: related)，entries 数 = 池中 Pixiv 数',
        (tester) async {
      final current = _pixivRow(comicId: '8000', name: '催眠 作品 A');
      final b = _pixivRow(comicId: '8001', name: '催眠 作品 B');
      final c = _pixivRow(comicId: '8002', name: '催眠 作品 C');
      poolHolder = () => [b, c, _jm(comicId: '1000', name: '催眠 作品 JM')];

      await _pump(tester, current, poolHolder());

      await tester.tap(find.byType(PixivLocalDetailCard).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 不要用「LocalComicDetailPage 数量是否增加」反证降级：pager 内部本来
      // 就会 build 一个 LocalComicDetailPage，数它必然假阳性。
      expect(find.byType(PixivDetailPager), findsOneWidget);
      final pager = tester.widget<PixivDetailPager>(find.byType(PixivDetailPager));
      expect(pager.session.scope, PixivDetailScope.related);
      expect(pager.session.entries.length, 2);
    });

    testWidgets('池里只有非 Pixiv → 空态「暂无可推荐的本地插画」', (tester) async {
      final current = _pixivRow(comicId: '8000', name: '催眠 作品 A');
      poolHolder = () => [
            _jm(comicId: '1000', name: '催眠 作品 JM'),
            _albumRow(originalId: 'album1', name: '催眠 图集'),
          ];

      await _pump(tester, current, poolHolder());

      expect(_text('暂无可推荐的本地插画'), findsOneWidget);
      expect(find.byType(PixivLocalDetailCard), findsNothing);
      expect(_text('下一组推荐'), findsNothing);
    });
  });

  group('A5 · 空态与分页按 scope 命中', () {
    testWidgets('① JM 当前项 + 池内无同源候选 → 本地漫画空态、无翻页按钮', (tester) async {
      final current = _jm(comicId: '1000', name: '催眠 上');
      // 池里含当前项自己（按 id 自排除）+ 三条跨源。**不放任何第二条 jm**。
      poolHolder = () => [
            current,
            _pixivRow(comicId: '9001', name: '催眠 插画'),
            _albumRow(originalId: 'album1', name: '催眠 图集'),
            _nhentai(comicId: '7001', name: '催眠 NH'),
          ];

      await _pump(tester, current, poolHolder());

      expect(_text('暂无可推荐的本地漫画'), findsOneWidget);
      expect(_text('下一组推荐'), findsNothing);
      expect(find.byType(PixivLocalDetailCard), findsNothing);
    });

    testWidgets('② 远程当前项 + 空池 → 「暂无可推荐的远程内容」', (tester) async {
      final current = _remote(remoteId: 'r1');

      await _pump(tester, current, const <DownloadedItem>[]);

      expect(_text('暂无可推荐的远程内容'), findsOneWidget);
      expect(_text('暂无可推荐的本地漫画'), findsNothing);
    });

    testWidgets('③ 当前项 + 11 条同源 jm → 翻页后仍有卡片且不出现空态（取模分页）',
        (tester) async {
      final current = _jm(comicId: '1000', name: '催眠 上');
      // 收敛后 total == 11 → 池共 12 条（含当前项）。
      poolHolder = () => [
            current,
            for (var i = 1; i <= 11; i++)
              _jm(comicId: '${2000 + i}', name: '催眠 分页$i'),
          ];

      await _pump(tester, current, poolHolder());
      await _scrollToBottom(tester);

      expect(_text('下一组推荐'), findsOneWidget);

      final button = find.text('下一组推荐');
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // start = 10 % 11 = 10 → 剩 1 条：**不能**出现「总数 > 0 但当前页空」。
      // 只断言「仍有 ≥1 条推荐卡 + 无空态」，不钉具体是哪一条（评分相同，
      // 顺序由打分与时间决定，钉子会把用例变成假红）。
      await _scrollToBottom(tester);
      expect(_text('暂无可推荐的本地漫画'), findsNothing);
      expect(find.textContaining('催眠 分页'), findsWidgets);
    });

    testWidgets('图集当前项 → 空态为「暂无可推荐的本地图集」', (tester) async {
      final current = _albumRow(originalId: 'album0', name: '催眠 图集甲');
      poolHolder = () => [_jm(comicId: '1000', name: '催眠 上')];

      await _pump(tester, current, poolHolder());

      expect(_text('暂无可推荐的本地图集'), findsOneWidget);
      expect(_text('暂无可推荐的本地漫画'), findsNothing);
    });
  });

  group('P0 硬性① 老 Pixiv 行不进漫画推荐', () {
    testWidgets('JM 详情：退化 Pixiv 行（null / 坏 JSON）一条都不出现', (tester) async {
      final current = _jm(comicId: '1000', name: '催眠 上');
      final sameSource = _jm(comicId: '2000', name: '催眠 下');
      final legacyNull = _localRow(
        originalId: 'pixiv79837313',
        name: '催眠 老插画 null',
        sourceDisplayName: 'Pixiv',
      );
      final legacyBad = _localRow(
        originalId: 'pixiv79837314',
        name: '催眠 老插画 坏JSON',
        sourceDisplayName: 'Pixiv',
        sourceRowJson: 'not-json{',
      );
      poolHolder = () => [sameSource, legacyNull, legacyBad];

      await _pump(tester, current, poolHolder());

      // 推荐区仍只有同源 jm 一条。
      expect(_text('催眠 下'), findsOneWidget);
      expect(find.byType(PixivLocalDetailCard), findsNothing);
      expect(_text('催眠 老插画 null'), findsNothing);
      expect(_text('催眠 老插画 坏JSON'), findsNothing);
    });
  });

  group('P0 硬性② Komiic 同源推荐', () {
    testWidgets('Komiic(Komiic) 详情：推荐区非空且恰好 1 条同源，jm/pixiv 不出现',
        (tester) async {
      final current = _komiicRow(comicId: '3000', name: '催眠 上');
      final sameSource =
          _komiicRow(comicId: '3001', name: '催眠 下', sourceKey: 'komiic');
      poolHolder = () => [
            sameSource,
            _jm(comicId: '1000', name: '催眠 JM'),
            _pixivRow(comicId: '9001', name: '催眠 插画'),
          ];

      await _pump(tester, current, poolHolder());

      // **必须断言非空**：只断言「不含 jm/pixiv」在恒空时也会通过，等于没测。
      expect(_text('催眠 下'), findsOneWidget);
      expect(_text('暂无可推荐的本地漫画'), findsNothing);
      expect(_text('催眠 JM'), findsNothing);
      expect(_text('催眠 插画'), findsNothing);
      expect(find.byType(PixivLocalDetailCard), findsNothing);
    });
  });

  group('归类与过滤口径（与纯逻辑层对齐）', () {
    test('注入缝默认 null（真实加载路径不变）', () {
      // 钉住「`debugLocalItems` 默认 null」这一契约：若改成默认空列表，
      // 生产页面会永远拿到空候选池（推荐区恒空），而且不报错。
      final page = LocalComicDetailPage(comic: _dummy());
      expect(page.debugLocalItems, isNull);
    });
  });
}

/// 仅用于构造一个占位条目（不会被渲染）。
DownloadedItem _dummy() => _jm(comicId: '0', name: '占位');
