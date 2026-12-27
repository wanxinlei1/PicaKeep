// 89 §15 T8：本地已下载详情页「更新信息」支持 JS 源（统一详情路径）。
//
// 覆盖三层：
// 1. 纯函数 `resolveLocalDetailUpdateInfoPlan` / `supportsLocalItemUpdateInfo`：
//    JS `custom_js_<key>` / 旧口径 `custom_<key>` / 归一后的内置源行 → 统一详情入参；
//    未安装 / 已停用 / 缺 id / EH 非完整链接 → 可读原因（不是崩）。
// 2. 写回纯函数 `buildUpdatedCustomDownloadedRecord`：`OnlineComicDetail` → download
//    行 json 的 name / subTitle / tags / cover / uploader / pageCount，结构字段保留。
// 3. widget 测试（注入 fetcher + 写回，不联网不碰真实 sqlite）：菜单出现「更新信息」→
//    成功显示「信息已更新」并写出新 json；取数失败显示原因；JS 源未装给可读原因。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites_update.dart'
    show sanitizeFavoriteTags;
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

const String _jsKey = 'jstest';
const String _jsSourceKey = 'custom_js_jstest';
const String _jsSourceName = 'JS测试源';

CustomDownloadedItem _jsRecord({
  String id = 'js_abc',
  String sourceKey = _jsSourceKey,
  String sourceName = _jsSourceName,
  String comicId = 'work-1',
  String name = '旧标题',
  String subTitle = '旧作者',
  List<String> tags = const <String>['旧标签'],
  String cover = 'https://x.invalid/old-cover.jpg',
  String uploader = '旧上传者',
  int? pageCount = 12,
}) =>
    CustomDownloadedItem(
      id: id,
      name: name,
      subTitle: subTitle,
      tags: List<String>.from(tags),
      sourceKey: sourceKey,
      sourceName: sourceName,
      cover: cover,
      comicId: comicId,
      downloadedEps: const <int>[0],
      chapters: const <String, String>{'1': '第一话'},
      pageCount: pageCount,
      uploader: uploader,
    );

LocalLibraryComicItem _wrapped(
  CustomDownloadedItem record, {
  String itemId = 'local_download::current_download::js_abc',
}) =>
    LocalLibraryComicItem(
      itemId: itemId,
      originalId: record.id,
      type: DownloadType.other,
      name: record.name,
      subTitle: record.subTitle,
      tags: record.tags,
      sourceDisplayName: record.sourceName,
      fileSystemPath: '',
      episodeFiles: const <int, List<String>>{},
      downloadedEps: record.downloadedEps,
      eps: const <String>['第一话'],
      localCoverPath: null,
      localStorageExists: true,
      canDelete: false,
      aliases: const <String>[],
      sourceDbPath: '/tmp/pk_t8_fake_download.db',
      sourceDbId: record.id,
      sourceRowJson: jsonEncode(record.toJson()),
    );

OnlineComicDetail _onlineDetail({
  String sourceKey = _jsSourceKey,
  String target = 'js:custom_js_jstest:work-1',
  String? title = '新标题',
  String? author = '新作者',
  String? subTitle = '新副标题',
  String? uploader = '新上传者',
  String? coverUrl = 'https://x.invalid/new-cover.jpg',
  List<String> tags = const <String>['新标签1', '新标签2'],
  int? pageCount = 42,
}) =>
    OnlineComicDetail(
      sourceKey: sourceKey,
      target: target,
      id: 'work-1',
      title: title,
      subTitle: subTitle,
      author: author,
      authors: author == null ? const <String>[] : <String>[author],
      uploader: uploader,
      coverUrl: coverUrl,
      tags: tags,
      pageCount: pageCount,
      fetchedAt: DateTime(2026, 12, 22),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('resolveLocalDetailUpdateInfoPlan · JS 源与归一内置源行走统一详情', () {
    test('JS 源 custom_js_<key>：sourceKey 原样保留大小写 + canonical target', () {
      final plan = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(),
        jsSourceInstalled: (_) => true,
        sourceEnabled: (_) => true,
      );
      expect(plan.supported, isTrue);
      expect(plan.isReady, isTrue);
      expect(plan.errorMessage, isNull);
      expect(plan.sourceKey, _jsSourceKey);
      expect(plan.target, 'js:custom_js_jstest:work-1');
    });

    test('旧口径 custom_<key> 归一成 custom_js_<key>（含 _2 碰撞回退）', () {
      final direct = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(sourceKey: 'custom_oldkey'),
        jsSourceInstalled: (_) => true,
        sourceEnabled: (_) => true,
      );
      expect(direct.isReady, isTrue);
      expect(direct.sourceKey, 'custom_js_oldkey');
      expect(direct.target, 'js:custom_js_oldkey:work-1');

      // 碰撞回退 `custom_<key>_2`：只有 `custom_js_<key>` 已装时剥 `_2` 归一。
      final fallback = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(sourceKey: 'custom_oldkey_2'),
        jsSourceInstalled: (key) => key == 'custom_js_oldkey',
        sourceEnabled: (_) => true,
      );
      expect(fallback.isReady, isTrue);
      expect(fallback.sourceKey, 'custom_js_oldkey');
      expect(fallback.target, 'js:custom_js_oldkey:work-1');
    });

    test('JS 源未安装 → supported=true 但带可读「未安装」原因（不发请求）', () {
      final plan = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(),
        jsSourceInstalled: (_) => false,
      );
      expect(plan.supported, isTrue);
      expect(plan.isReady, isFalse);
      expect(plan.sourceKey, isNull);
      expect(plan.errorMessage, contains('未安装'));
      expect(plan.errorMessage, contains(_jsKey));
    });

    test('JS 源已停用 → 可读「已停用」原因', () {
      final plan = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(),
        jsSourceInstalled: (_) => true,
        sourceEnabled: (_) => false,
      );
      expect(plan.supported, isTrue);
      expect(plan.isReady, isFalse);
      expect(plan.errorMessage, contains('已停用'));
      // 未注册源时显示名回退裸 jsKey（已注册时用 source.name）。
      expect(plan.errorMessage, contains(_jsKey));
    });

    test('内置源写回行（nhentai / ehentai）也走统一详情', () {
      final nh = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(
          sourceKey: 'nhentai',
          sourceName: 'NHentai',
          comicId: '123456',
          id: 'nhentai123456',
        ),
        sourceEnabled: (_) => true,
      );
      expect(nh.isReady, isTrue);
      expect(nh.sourceKey, 'nhentai');
      expect(nh.target, '123456');

      const link = 'https://e-hentai.org/g/220980/abc123def/';
      final eh = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(
          sourceKey: 'ehentai',
          sourceName: 'E-Hentai',
          comicId: link,
          id: 'eh_row',
        ),
        sourceEnabled: (_) => true,
      );
      expect(eh.isReady, isTrue);
      expect(eh.sourceKey, 'ehentai');
      expect(eh.target, link);
    });

    test('EH 的 comicId 不是完整画廊链接 → 可读「在线链接」原因', () {
      final plan = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(
          sourceKey: 'ehentai',
          sourceName: 'E-Hentai',
          comicId: '220980-abc123def',
          id: 'eh_row',
        ),
        sourceEnabled: (_) => true,
      );
      expect(plan.supported, isTrue);
      expect(plan.isReady, isFalse);
      expect(plan.errorMessage, contains('在线链接'));
    });

    test('缺 comicId 的 JS 行不拿 js_<hash> 当作品 id → 可读缺在线ID原因', () {
      final plan = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(comicId: ''),
        jsSourceInstalled: (_) => true,
        sourceEnabled: (_) => true,
      );
      expect(plan.supported, isTrue);
      expect(plan.isReady, isFalse);
      expect(plan.errorMessage, contains('在线ID'));
    });

    test('老内置行缺 comicId 时从下载 id 剥源前缀（nhentai123456 → 123456）', () {
      final plan = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(
          sourceKey: 'nhentai',
          sourceName: 'NHentai',
          comicId: '',
          id: 'nhentai123456',
        ),
        sourceEnabled: (_) => true,
      );
      expect(plan.isReady, isTrue);
      expect(plan.sourceKey, 'nhentai');
      expect(plan.target, '123456');
    });

    test('未知 / hitomi / 未归一 venera_import / 未注册声明式 key → 不支持', () {
      for (final key in const <String>[
        'hitomi',
        'htmanga',
        'venera_import',
        'copy_manga',
        '',
      ]) {
        final plan = resolveLocalDetailUpdateInfoPlan(
          _jsRecord(sourceKey: key, sourceName: key),
        );
        expect(plan.supported, isFalse, reason: 'sourceKey="$key"');
      }
      // 非自定义源的具体类（旧四源原生行）不归本路径（由旧分支处理）。
      final jm = DownloadedJmComic(
        comicId: '1228705',
        name: 'JM',
        downloadedChapters: const <int>[0],
      );
      expect(resolveLocalDetailUpdateInfoPlan(jm).supported, isFalse);
    });

    test('已注册的 custom_<key> 声明式源 → 不支持；未注册时按旧口径给未安装提示', () {
      final declared = ComicSource.named(
        key: 'custom_decl',
        name: '声明式源',
        requiresLogin: false,
      );
      ComicSource.sources.add(declared);
      addTearDown(() => ComicSource.sources.remove(declared));
      // 已注册的声明式源（key 就是 custom_<key>）：统一详情入口不支持。
      final plan = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(sourceKey: 'custom_decl'),
      );
      expect(plan.supported, isFalse);

      // 未注册的 custom_<key> 可能是 venera 旧口径（对应 custom_js_<key> 未装）：
      // 给可读未安装原因（入口可见、点击提示），不误判成声明式源。
      ComicSource.sources.remove(declared);
      final legacy = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(sourceKey: 'custom_decl'),
        jsSourceInstalled: (_) => false,
      );
      expect(legacy.supported, isTrue);
      expect(legacy.isReady, isFalse);
      expect(legacy.errorMessage, contains('未安装'));
    });

    test('LocalLibraryComicItem 包装层（sourceRowJson）与直接 CustomDownloadedItem 同结果', () {
      final direct = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(),
        jsSourceInstalled: (_) => true,
        sourceEnabled: (_) => true,
      );
      final wrapped = resolveLocalDetailUpdateInfoPlan(
        _wrapped(_jsRecord()),
        jsSourceInstalled: (_) => true,
        sourceEnabled: (_) => true,
      );
      expect(wrapped.supported, isTrue);
      expect(wrapped.isReady, isTrue);
      expect(wrapped.sourceKey, direct.sourceKey);
      expect(wrapped.target, direct.target);
    });
  });

  group('supportsLocalItemUpdateInfo · 入口可见性', () {
    test('旧四源原生行仍为 true（supportsUpdateInfo 语义不变）', () {
      expect(
        supportsLocalItemUpdateInfo(DownloadedJmComic(
          comicId: '1228705',
          name: 'JM',
          downloadedChapters: const <int>[0],
        )),
        isTrue,
      );
      expect(
        supportsLocalItemUpdateInfo(NhentaiDownloadedComic(
          comicID: '123456',
          title: 'NH',
        )),
        isTrue,
      );
      expect(supportsLocalItemUpdateInfo(DownloadedGallery(
        galleryTitle: 'EH',
        link: 'https://e-hentai.org/g/220980/abc123def/',
      )), isTrue);
      // 原 `supportsUpdateInfo(DownloadType)` 未变：其它 type 仍 false。
      expect(supportsUpdateInfo(DownloadType.other), isFalse);
      expect(supportsUpdateInfo(DownloadType.pixiv), isFalse);
    });

    test('JS 源行可见（含未安装——点击给可读原因，不悄悄隐藏）', () {
      final installed = resolveLocalDetailUpdateInfoPlan(
        _jsRecord(),
        jsSourceInstalled: (_) => true,
        sourceEnabled: (_) => true,
      );
      expect(installed.isReady, isTrue);
      // 默认环境测试：不注册 JS 源 → 未安装原因，但 supported 仍 true。
      final plan = resolveLocalDetailUpdateInfoPlan(_jsRecord());
      expect(plan.supported, isTrue);
      expect(plan.errorMessage, contains('未安装'));
      expect(supportsLocalItemUpdateInfo(_jsRecord()), isTrue);
    });

    test('未知来源 / 未归一行 / 无 sourceRowJson 的 managed 行不可见', () {
      expect(
        supportsLocalItemUpdateInfo(_jsRecord(sourceKey: 'venera_import')),
        isFalse,
      );
      expect(
        supportsLocalItemUpdateInfo(_jsRecord(sourceKey: 'hitomi')),
        isFalse,
      );
      final noRow = LocalLibraryComicItem(
        itemId: 'local_download::current_download::x',
        originalId: 'x',
        type: DownloadType.other,
        name: 'x',
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: '',
        fileSystemPath: '',
        episodeFiles: const <int, List<String>>{},
        downloadedEps: const <int>[0],
        eps: const <String>['EP 1'],
        localCoverPath: null,
        localStorageExists: true,
        canDelete: false,
        aliases: const <String>[],
      );
      expect(supportsLocalItemUpdateInfo(noRow), isFalse);
    });
  });

  group('buildUpdatedCustomDownloadedRecord · 统一详情写回 download 行口径', () {
    test('覆盖 name/subTitle/tags/cover/uploader/pageCount，保留结构身份字段', () {
      final existing = CustomDownloadedItem(
        installationId: 'inst-1',
        comicSize: 88.5,
        downloadedEps: const <int>[0, 1],
        chapters: const <String, String>{'1': '第一话', '2': '第二话'},
        id: 'js_abc',
        name: '旧标题',
        subTitle: '旧作者',
        tags: const <String>['旧标签'],
        sourceKey: _jsSourceKey,
        sourceName: _jsSourceName,
        cover: 'https://x.invalid/old-cover.jpg',
        comicId: 'work-1',
        width: 1000,
        height: 1400,
        pageCount: 12,
        authorId: 'author-9',
        uploader: '旧上传者',
      );
      final updated = buildUpdatedCustomDownloadedRecord(
        existing,
        _onlineDetail(),
      );
      expect(updated.name, '新标题');
      expect(updated.subTitle, '新作者', reason: 'CustomDownloadedItem.subTitle 是作者展示位');
      expect(updated.tags, ['新标签1', '新标签2']);
      expect(updated.cover, 'https://x.invalid/new-cover.jpg');
      expect(updated.uploader, '新上传者');
      expect(updated.pageCount, 42);
      // 结构 / 身份字段原样保留。
      expect(updated.id, 'js_abc');
      expect(updated.sourceKey, _jsSourceKey);
      expect(updated.sourceName, _jsSourceName);
      expect(updated.comicId, 'work-1');
      expect(updated.chapters, const <String, String>{'1': '第一话', '2': '第二话'});
      expect(updated.downloadedEps, const <int>[0, 1]);
      expect(updated.comicSize, 88.5);
      expect(updated.installationId, 'inst-1');
      expect(updated.width, 1000);
      expect(updated.height, 1400);
      expect(updated.authorId, 'author-9');
      // JSON 往返仍是 CustomDownloadedItem（download.db 读回形态）。
      final parsed = parseDownloadedItemRecordJson(
        'js_abc',
        jsonEncode(updated.toJson()),
      );
      expect(parsed, isA<CustomDownloadedItem>());
      final roundTrip = parsed as CustomDownloadedItem;
      expect(roundTrip.name, '新标题');
      expect(roundTrip.subTitle, '新作者');
      expect(roundTrip.tags, ['新标签1', '新标签2']);
      expect(roundTrip.pageCount, 42);
    });

    test('tags 经 sanitizeFavoriteTags（去纯数字/重复/空白），全空保留原值', () {
      final existing = _jsRecord();
      final sanitized = buildUpdatedCustomDownloadedRecord(
        existing,
        _onlineDetail(tags: const <String>['  好标签 ', '123', '好标签', '']),
      );
      expect(sanitized.tags, ['好标签']);

      final allInvalid = buildUpdatedCustomDownloadedRecord(
        existing,
        _onlineDetail(tags: const <String>['123', ' ', '456']),
      );
      expect(allInvalid.tags, ['旧标签'], reason: '清洗为空 → 保留原值');
    });

    test('详情字段为空 / pageCount 为 null 或 0 → 保留原值（写回幂等不丢信息）', () {
      final existing = _jsRecord();
      final updated = buildUpdatedCustomDownloadedRecord(
        existing,
        _onlineDetail(
          title: null,
          author: null,
          subTitle: null,
          uploader: null,
          coverUrl: null,
          tags: const <String>[],
          pageCount: null,
        ),
      );
      expect(updated.name, '旧标题');
      expect(updated.subTitle, '旧作者');
      expect(updated.uploader, '旧上传者');
      expect(updated.cover, 'https://x.invalid/old-cover.jpg');
      expect(updated.tags, ['旧标签']);
      expect(updated.pageCount, 12);

      final zeroPage = buildUpdatedCustomDownloadedRecord(
        existing,
        _onlineDetail(pageCount: 0),
      );
      expect(zeroPage.pageCount, 12);
    });

    test('作者为空但 subTitle 有值 → subTitle 回退 detail.subTitle', () {
      final updated = buildUpdatedCustomDownloadedRecord(
        _jsRecord(),
        _onlineDetail(author: null, subTitle: '只有副标题'),
      );
      expect(updated.subTitle, '只有副标题');
    });

    test('buildUpdatedDownloadedRecord 接入 online 结果；类型不匹配返回 null', () {
      final existing = _jsRecord();
      final updated = buildUpdatedDownloadedRecord(
        existing,
        UpdateInfoFetchResult.online(_onlineDetail()),
      );
      expect(updated, isA<CustomDownloadedItem>());
      expect(updated!.name, '新标题');

      final jm = DownloadedJmComic(
        comicId: '1228705',
        name: 'JM',
        downloadedChapters: const <int>[0],
      );
      expect(
        buildUpdatedDownloadedRecord(
          jm,
          UpdateInfoFetchResult.online(_onlineDetail()),
        ),
        isNull,
      );
      expect(sanitizeFavoriteTags(const <String>['a', '1', 'a']), ['a']);
    });
  });

  // ── widget 级：菜单入口 + 注入 fetcher / 写回 ─────────────────────────────
  group('本地详情页「更新信息」widget（JS 源，注入 fetcher 不联网）', () {
    late Directory workspace;
    late List<ComicSource> savedSources;
    late List<String> baseSettings;
    late PathProviderPlatform savedPaths;
    late bool savedRecording;

    setUpAll(() async {
      configureCoverLifecycleSqlite();
      savedPaths = PathProviderPlatform.instance;
      savedRecording = LogManager.recordingEnabled;
      workspace = await Directory.systemTemp.createTemp('pk_t8_detail_js_');
      PathProviderPlatform.instance = _Paths(workspace.path);
      await App.init(dataPathOverride: p.join(workspace.path, 'app'));
      baseSettings = List<String>.of(appdata.settings);
    });

    tearDownAll(() async {
      PathProviderPlatform.instance = savedPaths;
      appdata.settings
        ..clear()
        ..addAll(baseSettings);
      LogManager.recordingEnabled = savedRecording;
      try {
        await workspace.delete(recursive: true);
      } catch (_) {
        // Windows 偶发临时目录占用，不影响结论。
      }
    });

    setUp(() {
      savedSources = List<ComicSource>.of(ComicSource.sources);
      appdata.settings
        ..clear()
        ..addAll(baseSettings);
      // 只保留内置源（没有 JS 源 → 默认未安装）；需要已装时用例内再加。
      ComicSource.sources
        ..clear()
        ..addAll(ComicSource.builtIn);
    });

    tearDown(() {
      ComicSource.sources
        ..clear()
        ..addAll(savedSources);
    });

    void installFakeJsSource() {
      ComicSource.sources.add(ComicSource.named(
        key: _jsSourceKey,
        name: _jsSourceName,
        requiresLogin: false,
      ));
      addTearDown(() {
        ComicSource.sources.removeWhere((s) => s.key == _jsSourceKey);
      });
    }

    Future<void> pumpPage(
      WidgetTester tester,
      LocalLibraryComicItem item, {
      required OnlineComicDetailFetcher fetcher,
      LocalDetailUpdateInfoWriter? writer,
    }) async {
      tester.view.physicalSize = const Size(430, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: LocalComicDetailPage(
          comic: item,
          debugLocalItems: const <DownloadedItem>[],
          debugFavoriteTagsLoader: (_) async => const <String>[],
          debugOnlineComicDetailFetcher: fetcher,
          debugUpdateSourceDbRowMetadata: writer ??
              ({required sourceDbPath, required sourceDbId, required newTitle, required newSubtitle, required newJson}) async =>
                  true,
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> openUpdateInfoMenuItem(WidgetTester tester) async {
      await tester.tap(find.byTooltip('更多'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('更新信息'), findsOneWidget,
          reason: 'JS 源下载行应出现「更新信息」菜单项');
      await tester.tap(find.text('更新信息'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('JS 源行：统一详情成功 → 写回新 json 并提示「信息已更新」', (tester) async {
      installFakeJsSource();
      final record = _jsRecord();
      final item = _wrapped(record);
      final fetchCalls = <(String, String)>[];
      String? writtenJson;
      String? writtenTitle;
      String? writtenSubtitle;

      Future<OnlineComicDetailFetchResult> fetcher(
        String sourceKey,
        String target,
      ) async {
        fetchCalls.add((sourceKey, target));
        return OnlineComicDetailFetchResult.success(
          _onlineDetail(sourceKey: sourceKey, target: target),
        );
      }

      await pumpPage(tester, item, fetcher: fetcher,
          writer: ({
            required sourceDbPath,
            required sourceDbId,
            required newTitle,
            required newSubtitle,
            required newJson,
          }) async {
        writtenTitle = newTitle;
        writtenSubtitle = newSubtitle;
        writtenJson = newJson;
        return true;
      });

      await openUpdateInfoMenuItem(tester);

      expect(fetchCalls, <(String, String)>[
        (_jsSourceKey, 'js:custom_js_jstest:work-1'),
      ]);
      expect(find.text('信息已更新'), findsOneWidget);
      expect(writtenJson, isNotNull, reason: '必须写回 download 行 json');
      expect(writtenTitle, '新标题');
      expect(writtenSubtitle, '新作者');
      final written = jsonDecode(writtenJson!) as Map<String, dynamic>;
      expect(written['name'], '新标题');
      expect(written['subTitle'], '新作者');
      expect(written['tags'], ['新标签1', '新标签2']);
      expect(written['cover'], 'https://x.invalid/new-cover.jpg');
      expect(written['uploader'], '新上传者');
      expect(written['pageCount'], 42);
      // 身份 / 结构字段不被动。
      expect(written['id'], 'js_abc');
      expect(written['sourceKey'], _jsSourceKey);
      expect(written['sourceName'], _jsSourceName);
      expect(written['comicId'], 'work-1');
      expect(written['chapters'], {'1': '第一话'});
      expect(written['downloadedEps'], [0]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('统一详情取数失败 → 提示「更新信息失败：原因」，不写库', (tester) async {
      installFakeJsSource();
      final item = _wrapped(_jsRecord());
      var writerCalled = false;

      Future<OnlineComicDetailFetchResult> fetcher(
        String sourceKey,
        String target,
      ) async =>
          OnlineComicDetailFetchResult.failure(
            OnlineComicDetailFailureKind.failed,
            errorMessage: '网络炸了',
          );

      await pumpPage(tester, item, fetcher: fetcher,
          writer: ({
            required sourceDbPath,
            required sourceDbId,
            required newTitle,
            required newSubtitle,
            required newJson,
          }) async {
        writerCalled = true;
        return true;
      });

      await openUpdateInfoMenuItem(tester);

      expect(find.text('更新信息失败：网络炸了'), findsOneWidget);
      expect(writerCalled, isFalse, reason: '取数失败不得写回');
      expect(tester.takeException(), isNull);
    });

    testWidgets('JS 源未安装 → 菜单仍可见，点击给可读原因，不发请求不写库', (tester) async {
      // 不注册 JS 源 → defaultVeneraJsSourceInstalled false。
      final item = _wrapped(_jsRecord());
      var fetchCalled = false;
      var writerCalled = false;

      Future<OnlineComicDetailFetchResult> fetcher(
        String sourceKey,
        String target,
      ) async {
        fetchCalled = true;
        return OnlineComicDetailFetchResult.failure(
          OnlineComicDetailFailureKind.failed,
          errorMessage: '不该被调用',
        );
      }

      await pumpPage(tester, item, fetcher: fetcher,
          writer: ({
            required sourceDbPath,
            required sourceDbId,
            required newTitle,
            required newSubtitle,
            required newJson,
          }) async {
        writerCalled = true;
        return true;
      });

      await openUpdateInfoMenuItem(tester);

      expect(fetchCalled, isFalse);
      expect(writerCalled, isFalse);
      expect(find.textContaining('未安装'), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });
}
