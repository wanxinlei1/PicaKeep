/// venera 匹配管理页（89 §14.5 / §14.6 T8.1–T8.2）的 widget 测试。
///
/// 用真实 `VeneraMatchStore`（临时库）+ 真实 `VeneraMatchRunner`（假详情 / 假搜索）
/// 注入页面；暂存根读取与 warm-up 同步用假函数，避免真实文件与网络。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

import 'package:picakeep/comic_source/comic_source.dart'
    show ComicSource, SearchPageData;
import 'package:picakeep/components/option_chip.dart' show OptionChip;
import 'package:picakeep/foundation/online_comic_detail.dart';
import 'package:picakeep/foundation/online_detail_info.dart'
    show clearOnlineDetailInfoCache;
import 'package:picakeep/foundation/venera_manual_download_list.dart';
import 'package:picakeep/foundation/venera_import_marker.dart'
    show VeneraMark;
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:picakeep/foundation/venera_match_runner.dart';
import 'package:picakeep/foundation/venera_match_precheck.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_sync.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';
import 'package:picakeep/foundation/venera_move.dart';
import 'package:picakeep/foundation/venera_move_controller.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/venera_import_management_page.dart';
import 'package:picakeep/pages/venera_match_manual_specify_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeComic extends BaseComic {
  const _FakeComic({
    required this.title,
    required this.id,
    this.subTitle = '',
  });

  @override
  final String title;
  @override
  final String id;
  @override
  final String subTitle;
  @override
  String get cover => '';
  @override
  List<String> get tags => const <String>[];
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'id': id, 'title': title};
}

class _ThrowingRepository implements VeneraMatchRepository {
  @override
  Future<Map<VeneraMatchState, int>> counts({required String rootPath}) async =>
      throw StateError('库坏了');
  @override
  Future<List<VeneraMatchEntry>> listEntries({
    required String rootPath,
    VeneraMatchState? state,
  }) async =>
      throw StateError('库坏了');
  @override
  Future<VeneraMatchEntry?> entry({
    required String rootPath,
    required String entryId,
  }) async =>
      throw StateError('库坏了');
  @override
  Future<bool> markIgnored({
    required String rootPath,
    required String entryId,
  }) async =>
      false;
  @override
  Future<bool> restoreIgnored({
    required String rootPath,
    required String entryId,
  }) async =>
      false;
  @override
  Future<bool> resetToBaseline({
    required String rootPath,
    required String entryId,
  }) async =>
      false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => ffi.DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  late Directory workspace;
  late String root;
  late VeneraMatchStore store;
  late VeneraMatchWriter writer;
  var tick = 0;

  /// 同步造出 `download.db` 的 download 行（全同步 SQLite：widget 测试的
  /// FakeAsync 里不能做 `Directory.create` / `root.list()` 这类真实异步 IO，
  /// 否则它们永不完成 → pumpAndSettle 挂死）。写回器只要 download 行存在即可。
  void prepareRoot(List<String> names) {
    final db = sqlite3.open(p.join(root, 'download.db'));
    try {
      db.execute(
        'CREATE TABLE IF NOT EXISTS download (id TEXT PRIMARY KEY, title TEXT, '
        'subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)',
      );
      for (final name in names) {
        final id = VeneraImportStaging.workIdForDirectory(name);
        db.execute(
          'INSERT OR REPLACE INTO download(id, title, subtitle, time, directory, size, json) '
          'VALUES(?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            id,
            name,
            '',
            0,
            name,
            0.0,
            jsonEncode(<String, Object?>{
              'sourceKey': 'venera_import',
              'id': id,
              'name': name,
              'subTitle': '',
              'tags': <String>[],
              'downloadedEps': <int>[],
              'chapters': <String, String>{},
              'sourceName': 'Venera 导入',
              'comicId': '',
              'comicSize': 0.0,
            }),
          ],
        );
      }
    } finally {
      db.dispose();
    }
  }

  Future<String> addEntry({
    required String name,
    bool covered = true,
    String? sourceKey,
    String? comicId,
    String? entryId,
    String? favoriteFolder,
    String? favoriteTarget,
    int? favoriteType,
  }) async {
    final id = entryId ?? VeneraImportStaging.workIdForDirectory(name);
    await store.insertBaselineEntry(
      rootPath: root,
      entryId: id,
      directoryName: name,
      covered: covered,
      sourceKey: sourceKey,
      comicId: comicId,
      title: name,
      favoriteFolder: favoriteFolder,
      favoriteTarget: favoriteTarget,
      favoriteType: favoriteType,
    );
    return id;
  }

  /// 测试用「支持关键词搜索」的源：页面按 `searchPageData != null` 判定可搜。
  ComicSource namedSearchSource(
    String key,
    String name, {
    bool requiresLogin = false,
  }) =>
      ComicSource.named(
        key: key,
        name: name,
        requiresLogin: requiresLogin,
        searchPageData: SearchPageData(
          loadPage: (keyword, page, option) async =>
              const Res<List<BaseComic>>(<BaseComic>[]),
        ),
      );

  OnlineComicDetail detailFor({
    required String sourceKey,
    required String target,
  }) {
    return OnlineComicDetail(
      sourceKey: sourceKey,
      target: target,
      id: target,
      title: '标题',
      tags: const <String>['标签'],
      fetchedAt: DateTime.fromMillisecondsSinceEpoch(0),
    );
  }

  VeneraMatchRunner makeRunner({
    OnlineComicDetailFetcher? detailFetcher,
    VeneraMatchSearchFetcher? searchFetcher,
    VeneraMatchSearchSourceUsable? searchSourceUsable,
    bool Function(String detailSourceKey)? sourceEnabled,
    bool Function(String prefixedSourceKey)? jsSourceInstalled,
  }) {
    return VeneraMatchRunner(
      store: store,
      writer: writer,
      detailFetcher: detailFetcher ??
          (sourceKey, target) async => OnlineComicDetailFetchResult.success(
                detailFor(sourceKey: sourceKey, target: target),
              ),
      searchFetcher: searchFetcher,
      searchSourceUsable: searchSourceUsable ?? (_) => false,
      sourceEnabled: sourceEnabled ?? (_) => true,
      jsSourceInstalled: jsSourceInstalled ?? (_) => true,
      sourceDisplayName: (key) => '源-$key',
      retryBaseDelay: Duration.zero,
    );
  }

  VeneraImportManagementPage makePage({
    VeneraMatchRepository? repository,
    VeneraMatchRunner? runner,
    Future<String?> Function()? readRoot,
    Future<VeneraMatchSyncResult> Function({
      String? rootPath,
      Map<String, VeneraCoveredItem>? coverageIndex,
      bool replaceFavoriteClues,
      bool exactFavoriteClues,
    })? sync,
    Future<Map<String, VeneraMark>> Function()? loadMarks,
    List<ComicSource>? manualSources,
    VeneraManualMatchSearchFetcher? manualSearchFetcher,
    Future<List<VeneraDownloadListFolderOption>> Function()? manualFolderOptions,
    Future<List<VeneraManualFolderEntry>> Function(String folderName)?
        manualFolderEntries,
    VeneraMatchPrecheckProbe? precheckProbe,
    VeneraMoveController? moveController,
    Future<List<VeneraMoveEntry>> Function()? listMovableEntries,
    WidgetBuilder? moveProgressPageBuilder,
  }) {
    return VeneraImportManagementPage(
      repository: repository ?? store,
      runner: runner ?? makeRunner(),
      readStagingRoot: readRoot ?? () async => root,
      syncStaging: sync ??
          ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async => VeneraMatchSyncResult(
                status: VeneraMatchSyncStatus.synced,
                rootPath: rootPath,
              ),
      loadMarks: loadMarks,
      manualSources: manualSources ?? const <ComicSource>[],
      manualSearchFetcher: manualSearchFetcher,
      manualFolderOptions: manualFolderOptions,
      manualFolderEntries: manualFolderEntries,
      precheckProbe: precheckProbe,
      moveController: moveController,
      // 既有用例默认「没有可搬条目」（也不触发真实 SQLite / 文件 IO）。
      listMovableEntries: listMovableEntries ??
          () async => const <VeneraMoveEntry>[],
      moveProgressPageBuilder: moveProgressPageBuilder,
    );
  }

  Future<void> pumpPage(WidgetTester tester, Widget page) async {
    await tester.binding.setSurfaceSize(const Size(820, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: page));
    await tester.pumpAndSettle();
  }

  setUp(() async {
    clearOnlineDetailInfoCache();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace =
        await Directory.systemTemp.createTemp('pk_venera_match_page_');
    root = p.join(workspace.path, 'venera_root');
    await Directory(root).create(recursive: true);
    tick = 0;
    store = VeneraMatchStore(
      dbPath: p.join(workspace.path, 'data', VeneraMatchStore.fileName),
      now: () => DateTime.fromMillisecondsSinceEpoch(1700000000000 + tick++),
    );
    writer = VeneraMatchWriter(
      favoriteLookup: (_) async => const [],
      favoriteUpdater: ({
        required String folder,
        required String target,
        required int typeKey,
        String? name,
        String? author,
        List<String>? tags,
        String? coverPath,
      }) async =>
          true,
    );
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 句柄延迟释放；残留交给系统临时目录清理。
    }
  });

  group('三档视图、计数与空态（T8.1）', () {
    testWidgets('warm-up 传根 + 三档切换 + 计数条 + 已忽略入口', (tester) async {
      prepareRoot(<String>['覆盖一', '覆盖二', '未覆盖一']);
      final matchedId = await addEntry(
        name: '覆盖一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final coveredId = await addEntry(
        name: '覆盖二',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      final uncoveredId = await addEntry(name: '未覆盖一', covered: false);
      await store.markMatched(
        rootPath: root,
        entryId: matchedId,
        matchedSourceKey: 'jm',
        matchedTarget: '301',
        matchedComicId: '301',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: const VeneraMatchMeta(title: '覆盖一').encode(),
      );

      final syncCalls = <String?>[];
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            syncCalls.add(rootPath);
            return VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
        ),
      );

      expect(syncCalls, <String?>[root]);
      // 三段签与计数条。
      expect(find.text('覆盖 1'), findsOneWidget);
      expect(find.text('未覆盖 1'), findsOneWidget);
      expect(find.text('已匹配 1'), findsOneWidget);
      // 覆盖/未覆盖数字已在分段签上，下面不再重复一行「覆盖 N 条 / 未覆盖 M 条」。
      expect(find.text('覆盖 1 条 / 未覆盖 1 条'), findsNothing);
      expect(find.textContaining('覆盖 1 条'), findsNothing);
      expect(find.text('已忽略 0 条'), findsOneWidget);

      // 默认 covered 档：只显示覆盖档未匹配的那一条。
      expect(find.byKey(ValueKey('venera-match-row-$coveredId')), findsOneWidget);
      expect(
        find.byKey(ValueKey('venera-match-row-$matchedId')),
        findsNothing,
      );
      expect(find.textContaining('来源：'), findsOneWidget);

      // 切到未覆盖档。
      await tester.tap(find.text('未覆盖 1'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('venera-match-row-$uncoveredId')),
        findsOneWidget,
      );
      expect(find.text('未匹配到任何源'), findsOneWidget);

      // 切到已匹配档。
      await tester.tap(find.text('已匹配 1'));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('venera-match-row-$matchedId')), findsOneWidget);
      expect(find.textContaining('导入来源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('未配置暂存根 → 空态；不调 sync', (tester) async {
      var syncCalls = 0;
      await pumpPage(
        tester,
        makePage(
          readRoot: () async => null,
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            syncCalls++;
            return const VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.noRoot,
            );
          },
        ),
      );
      expect(syncCalls, 0);
      expect(find.byKey(const ValueKey('venera-match-empty')), findsOneWidget);
      expect(find.textContaining('还没有可匹配的下载记录'), findsOneWidget);
      expect(find.byKey(const ValueKey('venera-match-run-all')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('同步返回空快照且库里无数据 → 空态；同步返回 rootMissing → 空态文案', (tester) async {
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async => const VeneraMatchSyncResult(
            status: VeneraMatchSyncStatus.rootMissing,
          ),
        ),
      );
      expect(find.byKey(const ValueKey('venera-match-empty')), findsOneWidget);
      expect(
        find.textContaining('找不到上次导入的下载目录'),
        findsWidgets,
        reason: '顶部提示与空态文案都会提到',
      );
    });

    testWidgets('空快照护栏：marks 空但已有匹配数据 → 显示数据 + 顶部提示', (tester) async {
      prepareRoot(<String>['护栏作品']);
      final id = await addEntry(
        name: '护栏作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async => const VeneraMatchSyncResult(
            status: VeneraMatchSyncStatus.skippedEmpty,
            existingCount: 1,
          ),
        ),
      );
      expect(find.byKey(ValueKey('venera-match-row-$id')), findsOneWidget);
      expect(find.byKey(const ValueKey('venera-match-notice')), findsOneWidget);
      expect(find.textContaining('保持现有匹配状态不动'), findsOneWidget);
    });

    testWidgets('空档文案按档区分', (tester) async {
      prepareRoot(<String>['只有覆盖']);
      await addEntry(
        name: '只有覆盖',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await pumpPage(tester, makePage());

      await tester.tap(find.text('未覆盖 0'));
      await tester.pumpAndSettle();
      expect(find.text('未覆盖档还没有条目'), findsOneWidget);

      await tester.tap(find.text('已匹配 0'));
      await tester.pumpAndSettle();
      expect(find.text('还没有已匹配的条目'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('匹配库读取失败 → 错误态 + 重试按钮，不崩', (tester) async {
      await pumpPage(
        tester,
        makePage(repository: _ThrowingRepository()),
      );
      expect(find.text('读取匹配列表失败'), findsOneWidget);
      expect(find.textContaining('库坏了'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('venera-match-reload')));
      await tester.pumpAndSettle();
      expect(find.text('读取匹配列表失败'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('行副标题：覆盖档失败原因 / 未覆盖 noMatch / 已匹配相似度与 via', (tester) async {
      prepareRoot(<String>['失败覆盖', '未找到未覆盖', '自动匹配']);
      final failedCovered = await addEntry(
        name: '失败覆盖',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final noMatch = await addEntry(name: '未找到未覆盖', covered: false);
      final auto = await addEntry(
        name: '自动匹配',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: failedCovered,
        outcome: VeneraMatchOutcome.failed,
        message: '详情获取失败：超时',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: noMatch,
        outcome: VeneraMatchOutcome.noMatch,
        message: '未找到相似的作品，需手动指定',
      );
      await store.markMatched(
        rootPath: root,
        entryId: auto,
        matchedSourceKey: 'jm',
        matchedTarget: '302',
        matchedComicId: '302',
        matchVia: VeneraMatchVia.auto,
        similarity: 0.92,
        matchedMetaJson: const VeneraMatchMeta(title: '自动匹配').encode(),
      );

      await pumpPage(tester, makePage());
      // covered 档：失败原因 + 重试按钮。
      expect(find.textContaining('来源：jm'), findsOneWidget);
      expect(find.textContaining('详情获取失败：超时'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(ValueKey('venera-match-row-$failedCovered')),
          matching: find.text('重试'),
        ),
        findsOneWidget,
      );

      // uncovered 档：未匹配到任何源 + noMatch 文案。
      await tester.tap(find.text('未覆盖 1'));
      await tester.pumpAndSettle();
      expect(find.textContaining('未匹配到任何源'), findsOneWidget);
      expect(find.textContaining('未找到相似的作品'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(ValueKey('venera-match-row-$noMatch')),
          matching: find.text('重试'),
        ),
        findsOneWidget,
      );

      // matched 档：源 · id · 自动搜索 · 相似度。
      await tester.tap(find.text('已匹配 1'));
      await tester.pumpAndSettle();
      final matchedRow = find.byKey(ValueKey('venera-match-row-$auto'));
      expect(matchedRow, findsOneWidget);
      expect(
        find.descendant(of: matchedRow, matching: find.textContaining('自动搜索')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: matchedRow, matching: find.textContaining('相似度 0.92')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('逐条与批量交互（T8.2）', () {
    testWidgets('单条匹配：点「匹配」→ 成功 → 该行从覆盖档消失、进入已匹配档', (tester) async {
      prepareRoot(<String>['单条作品']);
      final id = await addEntry(
        name: '单条作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final fetched = <String>[];
      final runner = makeRunner(
        detailFetcher: (sourceKey, target) async {
          fetched.add('$sourceKey|$target');
          return OnlineComicDetailFetchResult.success(
            detailFor(sourceKey: sourceKey, target: target),
          );
        },
      );
      await pumpPage(tester, makePage(runner: runner));

      await tester.tap(find.byKey(ValueKey('venera-match-run-$id')));
      await tester.pumpAndSettle();

      expect(fetched, <String>['jm|301']);
      // 覆盖档清空、已匹配计数变 1。
      expect(find.text('覆盖 0'), findsOneWidget);
      expect(find.text('已匹配 1'), findsOneWidget);
      expect(find.text('覆盖档还没有条目'), findsOneWidget);

      await tester.tap(find.text('已匹配 1'));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('venera-match-row-$id')), findsOneWidget);
      expect(find.textContaining('导入来源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('重新匹配：已匹配行点「重新匹配」→ 重新拉详情（不走缓存）→ 仍已匹配', (tester) async {
      prepareRoot(<String>['重匹配作品']);
      final id = await addEntry(
        name: '重匹配作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await store.markMatched(
        rootPath: root,
        entryId: id,
        matchedSourceKey: 'jm',
        matchedTarget: '301',
        matchedComicId: '301',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: const VeneraMatchMeta(title: '重匹配作品').encode(),
      );
      var fetchCalls = 0;
      final runner = makeRunner(
        detailFetcher: (sourceKey, target) async {
          fetchCalls++;
          return OnlineComicDetailFetchResult.success(
            detailFor(sourceKey: sourceKey, target: target),
          );
        },
      );
      await pumpPage(tester, makePage(runner: runner));
      await tester.tap(find.text('已匹配 1'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(ValueKey('venera-match-rematch-$id')));
      await tester.pumpAndSettle();

      expect(fetchCalls, 1, reason: '重新匹配强制不走详情缓存');
      expect(find.text('已匹配 1'), findsOneWidget);
      expect(find.byKey(ValueKey('venera-match-row-$id')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('手动指定：独立页面按来源 chip 选源 → 自动按条目名搜索 → 点结果回传 runner', (tester) async {
      prepareRoot(<String>['手动作品']);
      final id = await addEntry(
        name: '手动作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final sources = <ComicSource>[
        namedSearchSource('pixiv', 'Z 漫画'),
        namedSearchSource('picacg', 'Alpha 漫画'),
        namedSearchSource('custom_js_hitomi', 'M 漫画'),
      ];
      final fetched = <String>[];
      final searches = <String>[];
      final runner = makeRunner(
        detailFetcher: (sourceKey, target) async {
          fetched.add('$sourceKey|$target');
          return OnlineComicDetailFetchResult.success(
            detailFor(sourceKey: sourceKey, target: target),
          );
        },
      );
      await pumpPage(
        tester,
        makePage(
          runner: runner,
          manualSources: sources,
          manualSearchFetcher: (source, keyword) async {
            searches.add('${source.key}|$keyword');
            if (source.key == 'picacg' && keyword == '手动作品') {
              return const Res<List<BaseComic>>(<BaseComic>[
                _FakeComic(
                  title: 'Alpha 结果',
                  id: '777',
                  subTitle: '作者甲',
                ),
              ]);
            }
            return const Res<List<BaseComic>>(<BaseComic>[]);
          },
        ),
      );

      await tester.tap(find.byKey(ValueKey('venera-match-menu-$id')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动指定'));
      await tester.pumpAndSettle();

      // 独立页面（不是底部弹层）：页面标题 + 条目名预填为关键词。
      expect(find.byType(VeneraMatchManualSpecifyPage), findsOneWidget);
      expect(find.text('1. 选择来源'), findsOneWidget);
      final keywordField = tester.widget<TextField>(
        find.byKey(const ValueKey('venera-manual-keyword')),
      );
      expect(keywordField.controller!.text, '手动作品');

      // 选源复用在线搜索同款 OptionChip：显示名排序 Alpha → M → Z。
      final chipLabels = tester
          .widgetList<OptionChip>(find.byType(OptionChip))
          .map((chip) => chip.label)
          .toList();
      expect(chipLabels.take(3).toList(),
          <String>['Alpha 漫画', 'M 漫画', 'Z 漫画']);

      // 未选来源点搜索 → 可读提示。
      await tester.tap(find.byKey(const ValueKey('venera-manual-search')));
      await tester.pumpAndSettle();
      expect(find.text('请先选择来源'), findsOneWidget);
      expect(searches, isEmpty);

      // 选 picacg → 自动用条目名搜索 → 结果带标题 / 作者。
      await tester.tap(find.byKey(const ValueKey('venera-manual-source-picacg')));
      await tester.pumpAndSettle();
      expect(searches, <String>['picacg|手动作品']);
      expect(find.text('Alpha 结果'), findsOneWidget);
      expect(find.text('作者甲'), findsOneWidget);
      expect(
        find.text('在「Alpha 漫画」搜索「手动作品」的结果（1 条）'),
        findsOneWidget,
      );

      // 点一条结果 → 回管理页并按既有 manualMatch 流程执行。
      await tester.tap(find.byKey(const ValueKey('venera-manual-result-777')));
      await tester.pumpAndSettle();
      expect(find.byType(VeneraMatchManualSpecifyPage), findsNothing);
      expect(fetched, <String>['picacg|777']);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.manual);
      expect(entry.matchedSourceKey, 'picacg');
      expect(entry.matchedTarget, '777');
      expect(tester.takeException(), isNull);
    });

    testWidgets('手动指定：页内切换到「按 id 或链接」仍可用；空输入有提示', (tester) async {
      prepareRoot(<String>['手动作品']);
      final id = await addEntry(
        name: '手动作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final sources = <ComicSource>[
        namedSearchSource('picacg', 'Alpha 漫画'),
      ];
      final fetched = <String>[];
      final runner = makeRunner(
        detailFetcher: (sourceKey, target) async {
          fetched.add('$sourceKey|$target');
          return OnlineComicDetailFetchResult.success(
            detailFor(sourceKey: sourceKey, target: target),
          );
        },
      );
      await pumpPage(
        tester,
        makePage(
          runner: runner,
          manualSources: sources,
          // 只有一个候选源 → 自动选中并自动按条目名搜索一次。
          manualSearchFetcher: (source, keyword) async =>
              const Res<List<BaseComic>>(<BaseComic>[]),
        ),
      );

      await tester.tap(find.byKey(ValueKey('venera-match-menu-$id')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动指定'));
      await tester.pumpAndSettle();

      // 单源自动搜索后的空结果提示。
      expect(find.byKey(const ValueKey('venera-manual-empty')), findsOneWidget);
      expect(find.text('没有找到相关作品，换个关键词再试'), findsOneWidget);

      // 切到「按 id 或链接」。
      await tester
          .tap(find.byKey(const ValueKey('venera-manual-mode-target')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('venera-manual-keyword')), findsNothing);
      expect(find.byKey(const ValueKey('venera-manual-target')), findsOneWidget);

      // 空 target → 提示。
      await tester.tap(find.byKey(const ValueKey('venera-manual-confirm')));
      await tester.pumpAndSettle();
      expect(find.text('请输入作品 id 或链接'), findsOneWidget);

      // 填 target → 确认 → 走既有 manualMatch。
      await tester.enterText(
        find.byKey(const ValueKey('venera-manual-target')),
        'abc-1',
      );
      await tester.tap(find.byKey(const ValueKey('venera-manual-confirm')));
      await tester.pumpAndSettle();

      expect(fetched, <String>['picacg|abc-1']);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.manual);
      expect(entry.matchedSourceKey, 'picacg');
      expect(entry.matchedTarget, 'abc-1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('不需要匹配 → 移入已忽略；已忽略弹层可「重新加入匹配」', (tester) async {
      prepareRoot(<String>['忽略作品']);
      final id = await addEntry(
        name: '忽略作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await pumpPage(tester, makePage());
      expect(find.text('已忽略 0 条'), findsOneWidget);

      await tester.tap(find.byKey(ValueKey('venera-match-menu-$id')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('不需要匹配'));
      await tester.pumpAndSettle();

      expect(find.text('已忽略 1 条'), findsOneWidget);
      expect(find.text('覆盖 0'), findsOneWidget);
      expect(find.text('覆盖档还没有条目'), findsOneWidget);

      // 打开已忽略弹层 → 恢复。
      await tester.tap(find.byKey(const ValueKey('venera-match-ignored')));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('venera-ignored-row-$id')), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('venera-ignored-restore-$id')));
      await tester.pumpAndSettle();

      expect(find.text('覆盖 1'), findsOneWidget);
      expect((await store.entry(rootPath: root, entryId: id))!.state,
          VeneraMatchState.covered);
      expect(tester.takeException(), isNull);
    });

    testWidgets('批量：「匹配覆盖档」只跑当前覆盖档 → 摘要与计数刷新', (tester) async {
      prepareRoot(<String>['批量一', '批量二', '批量三']);
      await addEntry(name: '批量一', covered: true, sourceKey: 'jm', comicId: '301');
      await addEntry(name: '批量二', covered: true, sourceKey: 'jm', comicId: '302');
      await addEntry(name: '批量三', covered: false);

      final runner = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              _FakeComic(title: keyword, id: '999'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
      );
      await pumpPage(tester, makePage(runner: runner));

      // 覆盖档：按钮只报覆盖档条数（2），不再写「全部未匹配（3）」。
      expect(find.text('匹配覆盖档（2）'), findsOneWidget);
      expect(find.text('匹配全部未匹配（3）'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('venera-match-run-all')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('venera-match-report')), findsOneWidget);
      expect(find.text('成功 2 / 未找到 0 / 不支持 0 / 失败 0 / 取消 0'), findsOneWidget);
      expect(find.text('已匹配 2'), findsOneWidget);
      expect(find.text('覆盖 0'), findsOneWidget);
      expect(find.text('未覆盖 1'), findsOneWidget);
      expect((await store.counts(rootPath: root))[VeneraMatchState.matched], 2);
      expect((await store.counts(rootPath: root))[VeneraMatchState.uncovered], 1);

      // 切到未覆盖档：按钮跟着变成「匹配未覆盖档（1）」，只跑未覆盖那一条。
      await tester.tap(find.text('未覆盖 1'));
      await tester.pumpAndSettle();
      expect(find.text('匹配未覆盖档（1）'), findsOneWidget);
      expect(find.text('匹配覆盖档（0）'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('venera-match-run-all')));
      await tester.pumpAndSettle();
      expect(find.text('已匹配 3'), findsOneWidget);
      expect((await store.counts(rootPath: root))[VeneraMatchState.matched], 3);

      // 已匹配档没有待匹配项：不显示主匹配按钮（不留「匹配全部未匹配（0）」）。
      await tester.tap(find.text('已匹配 3'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('venera-match-run-all')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('批量进度与停止：运行中显示进度，点停止后已完成保留、其余取消', (tester) async {
      prepareRoot(<String>['进度一', '进度二']);
      final firstId = await addEntry(
        name: '进度一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final secondId = await addEntry(
        name: '进度二',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      final gate = Completer<void>();
      var calls = 0;
      final runner = makeRunner(
        detailFetcher: (sourceKey, target) async {
          calls++;
          if (target == '301') await gate.future;
          return OnlineComicDetailFetchResult.success(
            detailFor(sourceKey: sourceKey, target: target),
          );
        },
      );
      await pumpPage(tester, makePage(runner: runner));

      await tester.tap(find.byKey(const ValueKey('venera-match-run-all')));
      // 点击后 setState 已标脏：pump 一帧显示进度；此时第一个 fetcher 已挂起
      // （同源串行 → 第二条仍在排队）。
      await tester.pump();
      expect(calls, 1);
      expect(find.byKey(const ValueKey('venera-match-progress')), findsOneWidget);
      expect(find.textContaining('已完成 0 / 2'), findsOneWidget);
      expect(find.byKey(const ValueKey('venera-match-cancel')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('venera-match-cancel')));
      await tester.pump();
      expect(runner.isCancelled, isTrue);
      gate.complete();
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('venera-match-progress')), findsNothing);
      expect(find.byKey(const ValueKey('venera-match-report')), findsOneWidget);
      expect(find.textContaining('成功 1'), findsOneWidget);
      expect(find.textContaining('取消 1'), findsOneWidget);
      expect((await store.entry(rootPath: root, entryId: firstId))!.state,
          VeneraMatchState.matched);
      expect((await store.entry(rootPath: root, entryId: secondId))!.state,
          VeneraMatchState.covered);
      expect(runner.isRunning, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('「仅重试失败」出现并可重试 failed 行', (tester) async {
      prepareRoot(<String>['重试失败行']);
      final id = await addEntry(
        name: '重试失败行',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: id,
        outcome: VeneraMatchOutcome.failed,
        message: '超时',
      );
      final runner = makeRunner();
      await pumpPage(tester, makePage(runner: runner));

      expect(find.text('仅重试失败（1）'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('venera-match-retry-failed')));
      await tester.pumpAndSettle();

      expect((await store.entry(rootPath: root, entryId: id))!.state,
          VeneraMatchState.matched);
      expect(find.text('已匹配 1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('匹配前预检（89 §14.16）', () {
    VeneraMatchPrecheckProbe clearProbe({
      bool Function(String detailSourceKey)? sourceEnabled,
      VeneraMatchNhentaiStatus? Function()? nhentaiStatus,
    }) =>
        VeneraMatchPrecheckProbe(
          sourceEnabled: sourceEnabled ?? (_) => true,
          nhentaiStatus: nhentaiStatus ?? () => null,
        );

    testWidgets('源未启用：弹窗列出问题与建议；取消不跑；仍然匹配才跑', (tester) async {
      prepareRoot(<String>['源停用条目']);
      final id = await addEntry(
        name: '源停用条目',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      var fetchCalls = 0;
      final runner = makeRunner(
        detailFetcher: (sourceKey, target) async {
          fetchCalls++;
          return OnlineComicDetailFetchResult.success(
            detailFor(sourceKey: sourceKey, target: target),
          );
        },
      );
      await pumpPage(
        tester,
        makePage(
          runner: runner,
          precheckProbe: clearProbe(sourceEnabled: (key) => key != 'jm'),
        ),
      );

      await tester.tap(find.byKey(const ValueKey('venera-match-run-all')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('venera-match-precheck-dialog')),
        findsOneWidget,
      );
      expect(find.text('匹配前预检'), findsOneWidget);
      expect(find.text('有来源未启用或不可用'), findsOneWidget);
      expect(find.textContaining('设置 → 漫画源'), findsOneWidget);
      expect(fetchCalls, 0);

      // 取消：不跑、条目不动、无报告。
      await tester
          .tap(find.byKey(const ValueKey('venera-match-precheck-cancel')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('venera-match-precheck-dialog')),
        findsNothing,
      );
      expect(fetchCalls, 0);
      expect(find.byKey(const ValueKey('venera-match-report')), findsNothing);
      expect((await store.entry(rootPath: root, entryId: id))!.state,
          VeneraMatchState.covered);

      // 再次点击 → 仍弹 → 「仍然匹配」才开跑。
      await tester.tap(find.byKey(const ValueKey('venera-match-run-all')));
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(const ValueKey('venera-match-precheck-proceed')));
      await tester.pumpAndSettle();
      expect(fetchCalls, 1);
      expect(find.byKey(const ValueKey('venera-match-report')), findsOneWidget);
      expect((await store.entry(rootPath: root, entryId: id))!.state,
          VeneraMatchState.matched);
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有问题：不弹窗，直接开始匹配', (tester) async {
      prepareRoot(<String>['正常条目']);
      final id = await addEntry(
        name: '正常条目',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await pumpPage(tester, makePage(precheckProbe: clearProbe()));

      await tester.tap(find.byKey(const ValueKey('venera-match-run-all')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('venera-match-precheck-dialog')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('venera-match-report')), findsOneWidget);
      expect((await store.entry(rootPath: root, entryId: id))!.state,
          VeneraMatchState.matched);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置 NH 未登录 → 弹窗提示登录/过盾；取消不跑', (tester) async {
      prepareRoot(<String>['NH 条目']);
      final id = await addEntry(
        name: 'NH 条目',
        covered: true,
        sourceKey: 'nhentai',
        comicId: '301',
      );
      await pumpPage(
        tester,
        makePage(
          precheckProbe: clearProbe(
            nhentaiStatus: () => const VeneraMatchNhentaiStatus(
              loggedIn: false,
              hasClearance: false,
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const ValueKey('venera-match-run-all')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('venera-match-precheck-dialog')),
        findsOneWidget,
      );
      expect(find.text('内置 Nhentai 未登录'), findsOneWidget);
      expect(find.textContaining('cf_clearance'), findsWidgets);
      expect(find.textContaining('在线搜索 → 账号'), findsOneWidget);

      await tester
          .tap(find.byKey(const ValueKey('venera-match-precheck-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('venera-match-report')), findsNothing);
      expect((await store.entry(rootPath: root, entryId: id))!.state,
          VeneraMatchState.covered);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置 NH 已登录但缺少过盾凭证 → 弹窗提示缺少凭证', (tester) async {
      prepareRoot(<String>['NH 条目']);
      await addEntry(
        name: 'NH 条目',
        covered: true,
        sourceKey: 'nhentai',
        comicId: '301',
      );
      await pumpPage(
        tester,
        makePage(
          precheckProbe: clearProbe(
            nhentaiStatus: () => const VeneraMatchNhentaiStatus(
              loggedIn: true,
              hasClearance: false,
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const ValueKey('venera-match-run-all')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('venera-match-precheck-dialog')),
        findsOneWidget,
      );
      expect(find.text('内置 Nhentai 缺少过盾凭证'), findsOneWidget);
      expect(find.textContaining('重新登录内置 Nhentai'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('最近被 Cloudflare 403 / 429 拦过 → 「仅重试失败」前弹窗列出两类问题', (tester) async {
      prepareRoot(<String>['被拦一', '被限流二']);
      final a = await addEntry(
        name: '被拦一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final b = await addEntry(
        name: '被限流二',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: a,
        outcome: VeneraMatchOutcome.failed,
        message: 'NH 返回 Cloudflare 人机验证页',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: b,
        outcome: VeneraMatchOutcome.failed,
        message: '服务端返回异常状态（HTTP 429）：请求过于频繁',
      );
      await pumpPage(tester, makePage(precheckProbe: clearProbe()));

      expect(find.text('仅重试失败（2）'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('venera-match-retry-failed')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('venera-match-precheck-dialog')),
        findsOneWidget,
      );
      expect(find.text('最近被 Cloudflare 拦截过'), findsOneWidget);
      expect(find.text('最近被站点限流'), findsOneWidget);
      expect(find.textContaining('Cloudflare 人机验证页'), findsWidgets);
      expect(find.textContaining('最近一次匹配有 1 条收到 HTTP 429'), findsOneWidget);
      expect(find.textContaining('被拦一'), findsWidgets);

      // 取消不跑：两条都仍是 covered（last_error 保留）。
      await tester
          .tap(find.byKey(const ValueKey('venera-match-precheck-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('venera-match-report')), findsNothing);
      expect((await store.entry(rootPath: root, entryId: a))!.state,
          VeneraMatchState.covered);
      expect((await store.entry(rootPath: root, entryId: b))!.state,
          VeneraMatchState.covered);

      // 仍然匹配 → 真正重试并成功。
      await tester.tap(find.byKey(const ValueKey('venera-match-retry-failed')));
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(const ValueKey('venera-match-precheck-proceed')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('venera-match-report')), findsOneWidget);
      expect((await store.entry(rootPath: root, entryId: a))!.state,
          VeneraMatchState.matched);
      expect((await store.entry(rootPath: root, entryId: b))!.state,
          VeneraMatchState.matched);
      expect(tester.takeException(), isNull);
    });
  });
  group('手动选择已下载清单收藏夹（89 §14.14）', () {
    Future<void> chooseFolder(WidgetTester tester, String folder) async {
      await tester
          .tap(find.byKey(const ValueKey('venera-match-manual-download-list')));
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(ValueKey('venera-manual-folder-option-$folder')));
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(const ValueKey('venera-manual-folder-confirm')));
      await tester.pumpAndSettle();
    }

    Future<void> clearManualSelection(WidgetTester tester) async {
      await tester.tap(
        find.byKey(const ValueKey('venera-match-manual-download-list-clear')),
      );
      await tester.pumpAndSettle();
    }

    /// 假 sync 的「会写线索」版本：`replaceFavoriteClues` 为 true 时按
    /// `coverageIndex` 把命中的 `favorite_*` 写进真实匹配表（模拟真实
    /// `syncFromStaging` 的线索结果），让页面随后的 `_reload()` 能按真实行现算
    /// 命中数。
    Future<VeneraMatchSyncResult> writeCluesSync({
      String? rootPath,
      Map<String, VeneraCoveredItem>? coverageIndex,
      bool replaceFavoriteClues = false,
      bool exactFavoriteClues = false,
    }) async {
      final normalized = normalizeVeneraMatchRoot(rootPath ?? root);
      final db = sqlite3.open(
        p.join(workspace.path, 'data', VeneraMatchStore.fileName),
      );
      try {
        if (replaceFavoriteClues) {
          db.execute(
            'UPDATE $veneraMatchEntriesTable SET favorite_folder = NULL, '
            'favorite_target = NULL, favorite_type = NULL, '
            'favorite_write_state = NULL WHERE root_path = ?',
            <Object?>[normalized],
          );
        }
        if (coverageIndex != null) {
          final rows = db.select(
            'SELECT entry_id, directory_name FROM $veneraMatchEntriesTable '
            'WHERE root_path = ?',
            <Object?>[normalized],
          );
          for (final row in rows) {
            final directoryName = row['directory_name'] as String;
            final clue = matchVeneraDirectory(directoryName, coverageIndex);
            if (clue == null || !clue.hasFavoriteClue) continue;
            db.execute(
              'UPDATE $veneraMatchEntriesTable SET favorite_folder = ?, '
              'favorite_target = ?, favorite_type = ? '
              'WHERE root_path = ? AND entry_id = ?',
              <Object?>[
                clue.favoriteFolder,
                clue.favoriteTarget,
                clue.favoriteType,
                normalized,
                row['entry_id'],
              ],
            );
          }
        }
      } finally {
        db.dispose();
      }
      return VeneraMatchSyncResult(
        status: VeneraMatchSyncStatus.synced,
        rootPath: normalized,
      );
    }

    testWidgets('AppBar 入口：选本地夹 → 顶部显示清单（N 条）→ 带 coverageIndex 刷新线索并写 prefs',
        (tester) async {
      prepareRoot(<String>['下载一', '下载二', '下载三']);
      await addEntry(
        name: '下载一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
        favoriteFolder: '旧收藏',
        favoriteTarget: 'old-301',
        favoriteType: 2,
      );
      await addEntry(
        name: '下载三',
        covered: true,
        sourceKey: 'jm',
        comicId: '303',
        favoriteFolder: '旧收藏',
        favoriteTarget: 'old-303',
        favoriteType: 2,
      );
      final syncCoverage = <Map<String, VeneraCoveredItem>?>[];
      final syncReplace = <bool>[];
      final entriesAsked = <String>[];
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            syncCoverage.add(coverageIndex);
            syncReplace.add(replaceFavoriteClues);
            return VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(folderName: '普通收藏', entryCount: 1),
            VeneraDownloadListFolderOption(folderName: '我的下载', entryCount: 2),
          ],
          manualFolderEntries: (folderName) async {
            entriesAsked.add(folderName);
            return const <VeneraManualFolderEntry>[
              VeneraManualFolderEntry(name: '下载一', target: '301', typeKey: 2),
              VeneraManualFolderEntry(name: '下载二', target: '302', typeKey: 2),
            ];
          },
        ),
      );

      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list')),
        findsOneWidget,
        reason: 'AppBar 入口始终可点（含空态）',
      );
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
        findsNothing,
        reason: '还没选时没有已选清单条',
      );
      await tester
          .tap(find.byKey(const ValueKey('venera-match-manual-download-list')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('venera-manual-folder-option-我的下载')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('venera-manual-folder-option-普通收藏')),
        findsOneWidget,
      );
      expect(find.text('2 条'), findsOneWidget);

      // 不选就确认 → 提示，不关闭弹层。
      await tester
          .tap(find.byKey(const ValueKey('venera-manual-folder-confirm')));
      await tester.pumpAndSettle();
      expect(find.text('请选择一个收藏夹'), findsOneWidget);

      await tester
          .tap(find.byKey(const ValueKey('venera-manual-folder-option-我的下载')));
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(const ValueKey('venera-manual-folder-confirm')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
        findsOneWidget,
      );
      expect(
        find.text('手动选择的已下载清单：我的下载（收藏夹 2 条 · 命中 0 条）'),
        findsOneWidget,
        reason: '假 sync 不写线索 → 匹配表里没有该夹线索行，命中 0（N 来自选项）',
      );
      expect(entriesAsked, <String>['我的下载']);

      // 第一次是 warm-up（不带 coverageIndex）；第二次是选夹后的线索刷新。
      expect(syncCoverage.length, 2);
      expect(syncReplace, <bool>[false, true]);
      expect(syncCoverage.first, isNull);
      final index = syncCoverage.last;
      expect(index, isNotNull);
      final clue = index![veneraDirectoryName('下载一')];
      expect(clue, isNotNull);
      expect(clue!.favoriteFolder, '我的下载');
      expect(clue.favoriteTarget, '301');
      expect(clue.favoriteType, 2);
      expect(clue.hasFavoriteClue, isTrue);
      expect(index[veneraDirectoryName('下载二')]?.favoriteTarget, '302');
      // 新夹不含的「下载三」：用首次选夹前拍下的基线线索回填（不残留旧夹、也不丢自动线索）。
      final kept = index[veneraDirectoryName('下载三')];
      expect(kept, isNotNull);
      expect(kept!.favoriteFolder, '旧收藏');
      expect(kept.favoriteTarget, 'old-303');
      expect(kept.favoriteType, 2);

      final prefs = await SharedPreferences.getInstance();
      final saved = VeneraManualDownloadListSelection.tryParse(
        prefs.getString(kVeneraManualDownloadListPrefsKey),
      );
      expect(saved, isNotNull);
      expect(saved!.rootPath, normalizeVeneraMatchRoot(root));
      expect(saved.folderName, '我的下载');
      expect(saved.entryCount, 2);
      expect(saved.source, veneraManualDownloadListSourceLocal);

      // 首次选夹生效前：拍下了当前线索基线（下载一/下载三 → 旧收藏）。
      final snapshot = await loadVeneraManualClueSnapshot(
        rootPath: normalizeVeneraMatchRoot(root),
      );
      expect(snapshot, isNotNull);
      expect(
        snapshot!.rows.map((row) => row.directoryName).toSet(),
        <String>{'下载一', '下载三'},
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('已保存的手动选择：同根读回并显示', (tester) async {
      prepareRoot(<String>['读回一']);
      await addEntry(
        name: '读回一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraManualDownloadListPrefsKey: VeneraManualDownloadListSelection(
          rootPath: normalizeVeneraMatchRoot(root),
          folderName: '已存清单',
          entryCount: 4,
          source: veneraManualDownloadListSourcePackage,
        ).encode(),
      });
      await pumpPage(tester, makePage());
      expect(
        find.text('手动选择的已下载清单：已存清单（收藏夹 4 条 · 命中 0 条）'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('已保存的手动选择：根不同 → 不显示', (tester) async {
      prepareRoot(<String>['别的根一']);
      await addEntry(
        name: '别的根一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraManualDownloadListPrefsKey: VeneraManualDownloadListSelection(
          rootPath: normalizeVeneraMatchRoot('${root}_other'),
          folderName: '别的根的清单',
          entryCount: 9,
        ).encode(),
      });
      await pumpPage(tester, makePage());
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
        findsNothing,
      );
      expect(find.textContaining('别的根的清单'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('无暂存根（空态）：拒绝选夹并提示先完成导入，不读候选也不存 prefs', (tester) async {
      var optionsAsked = 0;
      await pumpPage(
        tester,
        makePage(
          readRoot: () async => null,
          manualFolderOptions: () async {
            optionsAsked++;
            return const <VeneraDownloadListFolderOption>[];
          },
        ),
      );
      expect(find.byKey(const ValueKey('venera-match-empty')), findsOneWidget);
      await tester
          .tap(find.byKey(const ValueKey('venera-match-manual-download-list')));
      await tester.pumpAndSettle();
      expect(optionsAsked, 0, reason: '没有暂存根时直接拒绝，不读候选');
      expect(
        find.text('还没有导入记录，先完成一次导入再手动选择收藏夹'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('venera-manual-folder-empty')),
        findsNothing,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraManualDownloadListPrefsKey), isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('有根但无候选：弹层提示「没有可选的收藏夹」，可取消', (tester) async {
      prepareRoot(<String>['空候选']);
      await addEntry(
        name: '空候选',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await pumpPage(
        tester,
        makePage(
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[],
        ),
      );
      await tester
          .tap(find.byKey(const ValueKey('venera-match-manual-download-list')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('venera-manual-folder-empty')),
        findsOneWidget,
      );
      expect(find.text('没有可选的收藏夹'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('venera-manual-folder-confirm')),
        findsNothing,
      );
      await tester
          .tap(find.byKey(const ValueKey('venera-manual-folder-cancel')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('venera-manual-folder-empty')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('选夹后刷新线索失败：选择仍保存并展示，只给提示', (tester) async {
      prepareRoot(<String>['线索失败一']);
      await addEntry(
        name: '线索失败一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            if (coverageIndex != null) throw StateError('同步挂了');
            return VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(folderName: '失败夹', entryCount: 1),
          ],
          manualFolderEntries: (folderName) async =>
              const <VeneraManualFolderEntry>[
            VeneraManualFolderEntry(name: '线索失败一', target: '301', typeKey: 2),
          ],
        ),
      );
      await tester
          .tap(find.byKey(const ValueKey('venera-match-manual-download-list')));
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(const ValueKey('venera-manual-folder-option-失败夹')));
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(const ValueKey('venera-manual-folder-confirm')));
      await tester.pumpAndSettle();

      expect(
        find.text('手动选择的已下载清单：失败夹（收藏夹 1 条 · 命中 0 条）'),
        findsOneWidget,
        reason: '线索刷新失败也结束「统计中」，按匹配表现状给命中数',
      );
      expect(find.textContaining('刷新匹配线索失败'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('加载中：AppBar 入口禁用；加载完成后恢复可点（防先存空根竞态）', (tester) async {
      prepareRoot(<String>['加载一']);
      await addEntry(
        name: '加载一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final pending = Completer<VeneraMatchSyncResult>();
      await tester.binding.setSurfaceSize(const Size(820, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: makePage(
            sync: ({
              String? rootPath,
              Map<String, VeneraCoveredItem>? coverageIndex,
              bool replaceFavoriteClues = false,
              bool exactFavoriteClues = false,
            }) =>
                pending.future,
          ),
        ),
      );
      await tester.pump();
      IconButton manualButton() => tester.widget<IconButton>(
            find.byKey(const ValueKey('venera-match-manual-download-list')),
          );
      expect(manualButton().onPressed, isNull);
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
        findsNothing,
      );

      pending.complete(
        const VeneraMatchSyncResult(status: VeneraMatchSyncStatus.synced),
      );
      await tester.pumpAndSettle();
      expect(manualButton().onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('选夹同步返回 skippedEmpty：提示「未生效」，不提示「线索已刷新」', (tester) async {
      prepareRoot(<String>['空快照一']);
      await addEntry(
        name: '空快照一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            if (coverageIndex != null) {
              return const VeneraMatchSyncResult(
                status: VeneraMatchSyncStatus.skippedEmpty,
                existingCount: 1,
              );
            }
            return VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(folderName: '没生效的夹', entryCount: 1),
          ],
          manualFolderEntries: (folderName) async =>
              const <VeneraManualFolderEntry>[
            VeneraManualFolderEntry(name: '空快照一', target: '301', typeKey: 2),
          ],
        ),
      );
      await chooseFolder(tester, '没生效的夹');
      expect(find.textContaining('未生效'), findsOneWidget);
      expect(find.textContaining('还没有可用的导入记录'), findsOneWidget);
      expect(find.textContaining('匹配线索已刷新'), findsNothing);
      expect(
        find.text('手动选择的已下载清单：没生效的夹（收藏夹 1 条 · 命中 0 条）'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('选夹同步返回 rootMissing：提示「未生效」及原因，不提示成功', (tester) async {
      prepareRoot(<String>['根没了']);
      await addEntry(
        name: '根没了',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            return VeneraMatchSyncResult(
              status: coverageIndex != null
                  ? VeneraMatchSyncStatus.rootMissing
                  : VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(folderName: '根没了夹', entryCount: 1),
          ],
          manualFolderEntries: (folderName) async =>
              const <VeneraManualFolderEntry>[
            VeneraManualFolderEntry(name: '根没了', target: '301', typeKey: 2),
          ],
        ),
      );
      await chooseFolder(tester, '根没了夹');
      expect(find.textContaining('未生效'), findsOneWidget);
      expect(find.textContaining('找不到上次导入的下载目录'), findsOneWidget);
      expect(find.textContaining('匹配线索已刷新'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('清除（无备份，引导页选的包内夹）：删 prefs、隐藏顶部条、不动线索', (tester) async {
      prepareRoot(<String>['清除一']);
      await addEntry(
        name: '清除一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
        favoriteFolder: '自动收藏',
        favoriteTarget: 'auto-1',
        favoriteType: 2,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraManualDownloadListPrefsKey: VeneraManualDownloadListSelection(
          rootPath: normalizeVeneraMatchRoot(root),
          folderName: '包内夹',
          entryCount: 4,
          source: veneraManualDownloadListSourcePackage,
        ).encode(),
      });
      final syncCoverage = <Map<String, VeneraCoveredItem>?>[];
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            syncCoverage.add(coverageIndex);
            return VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
        ),
      );
      expect(
        find.text('手动选择的已下载清单：包内夹（收藏夹 4 条 · 命中 0 条）'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-clear')),
        findsOneWidget,
      );
      await clearManualSelection(tester);

      expect(find.textContaining('包内夹'), findsNothing);
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
        findsNothing,
      );
      expect(find.text('已清除手动选择'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraManualDownloadListPrefsKey), isNull);
      expect(
        syncCoverage,
        <Map<String, VeneraCoveredItem>?>[null],
        reason: '没有线索备份（引导页选夹不动线索）就不触发替换同步，warm-up 之外无调用',
      );
      final row = (await store.entry(
        rootPath: root,
        entryId: VeneraImportStaging.workIdForDirectory('清除一'),
      ))!;
      expect(row.favoriteFolder, '自动收藏');
      expect(row.favoriteTarget, 'auto-1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('暂存根被删（rootMissing）：拒绝选夹并提示重新导入，不读候选', (tester) async {
      var optionsAsked = 0;
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async =>
              VeneraMatchSyncResult(
            status: VeneraMatchSyncStatus.rootMissing,
            rootPath: rootPath,
          ),
          manualFolderOptions: () async {
            optionsAsked++;
            return const <VeneraDownloadListFolderOption>[];
          },
        ),
      );
      expect(find.byKey(const ValueKey('venera-match-empty')), findsOneWidget);
      await tester
          .tap(find.byKey(const ValueKey('venera-match-manual-download-list')));
      await tester.pumpAndSettle();
      expect(optionsAsked, 0);
      expect(
        find.text('找不到上次导入的下载目录，重新导入后再手动选择收藏夹'),
        findsOneWidget,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraManualDownloadListPrefsKey), isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('清除回滚同步返回 rootMissing：提示「线索未能恢复」并保留备份', (tester) async {
      prepareRoot(<String>['清除备份一']);
      await addEntry(
        name: '清除备份一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
        favoriteFolder: '旧收藏',
        favoriteTarget: 'old-1',
        favoriteType: 2,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraManualDownloadListPrefsKey: VeneraManualDownloadListSelection(
          rootPath: normalizeVeneraMatchRoot(root),
          folderName: '已选夹',
          entryCount: 1,
          source: veneraManualDownloadListSourceLocal,
        ).encode(),
        kVeneraManualClueSnapshotPrefsKey: VeneraManualClueSnapshot(
          rootPath: normalizeVeneraMatchRoot(root),
          rows: const <VeneraManualClueSnapshotRow>[
            VeneraManualClueSnapshotRow(
              entryId: 'e1',
              directoryName: '清除备份一',
              folder: '旧收藏',
              target: 'old-1',
              type: 2,
            ),
          ],
        ).encode(),
      });
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async =>
              VeneraMatchSyncResult(
            status: replaceFavoriteClues
                ? VeneraMatchSyncStatus.rootMissing
                : VeneraMatchSyncStatus.synced,
            rootPath: rootPath,
          ),
        ),
      );
      expect(
        find.text('手动选择的已下载清单：已选夹（收藏夹 1 条 · 命中 0 条）'),
        findsOneWidget,
      );
      await clearManualSelection(tester);

      expect(find.textContaining('线索未能恢复'), findsOneWidget);
      expect(find.textContaining('找不到上次导入的下载目录'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
        findsNothing,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraManualDownloadListPrefsKey), isNull);
      expect(
        prefs.getString(kVeneraManualClueSnapshotPrefsKey),
        isNotNull,
        reason: '回滚没成功就保留备份：下次选夹 / 清除继续用它做基线',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('选夹命中数（部分命中）：收藏夹 3 条里 2 条命中下载目录，banner 显示 3 与 2',
        (tester) async {
      prepareRoot(<String>['下载一', '下载二', '其他下载']);
      final hit1 = await addEntry(
        name: '下载一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final hit2 = await addEntry(
        name: '下载二',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      final miss = await addEntry(
        name: '其他下载',
        covered: true,
        sourceKey: 'jm',
        comicId: '303',
      );
      await pumpPage(
        tester,
        makePage(
          sync: writeCluesSync,
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(folderName: '我的下载', entryCount: 3),
          ],
          manualFolderEntries: (folderName) async =>
              const <VeneraManualFolderEntry>[
            VeneraManualFolderEntry(name: '下载一', target: '301', typeKey: 2),
            VeneraManualFolderEntry(name: '下载二', target: '302', typeKey: 2),
            VeneraManualFolderEntry(name: '下载三', target: '303', typeKey: 2),
          ],
        ),
      );
      await chooseFolder(tester, '我的下载');

      expect(
        find.text('手动选择的已下载清单：我的下载（收藏夹 3 条 · 命中 2 条）'),
        findsOneWidget,
        reason: '收藏夹 3 条（下载一/二/三）；下载三没有对应下载目录，只算 2 条命中',
      );
      // 线索真的写进了匹配表：命中的两行带夹名，未命中的「其他下载」不受影响。
      expect(
        (await store.entry(rootPath: root, entryId: hit1))!.favoriteFolder,
        '我的下载',
      );
      expect(
        (await store.entry(rootPath: root, entryId: hit2))!.favoriteFolder,
        '我的下载',
      );
      expect(
        (await store.entry(rootPath: root, entryId: miss))!.favoriteFolder,
        isNull,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('选夹命中数：全命中 2/2；换到零命中夹后刷新为 0/3（不残留上一夹命中）',
        (tester) async {
      prepareRoot(<String>['全一', '全二', '零外']);
      final all1 = await addEntry(
        name: '全一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final all2 = await addEntry(
        name: '全二',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      await addEntry(
        name: '零外',
        covered: true,
        sourceKey: 'jm',
        comicId: '303',
      );
      await pumpPage(
        tester,
        makePage(
          sync: writeCluesSync,
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(folderName: '全命中夹', entryCount: 2),
            VeneraDownloadListFolderOption(folderName: '零命中夹', entryCount: 3),
          ],
          manualFolderEntries: (folderName) async {
            if (folderName == '全命中夹') {
              return const <VeneraManualFolderEntry>[
                VeneraManualFolderEntry(name: '全一', target: '301', typeKey: 2),
                VeneraManualFolderEntry(name: '全二', target: '302', typeKey: 2),
              ];
            }
            return const <VeneraManualFolderEntry>[
              VeneraManualFolderEntry(name: '没下载一', target: '401', typeKey: 2),
              VeneraManualFolderEntry(name: '没下载二', target: '402', typeKey: 2),
              VeneraManualFolderEntry(name: '没下载三', target: '403', typeKey: 2),
            ];
          },
        ),
      );

      await chooseFolder(tester, '全命中夹');
      expect(
        find.text('手动选择的已下载清单：全命中夹（收藏夹 2 条 · 命中 2 条）'),
        findsOneWidget,
      );
      expect(
        (await store.entry(rootPath: root, entryId: all1))!.favoriteFolder,
        '全命中夹',
      );
      expect(
        (await store.entry(rootPath: root, entryId: all2))!.favoriteFolder,
        '全命中夹',
      );

      await chooseFolder(tester, '零命中夹');
      expect(
        find.text('手动选择的已下载清单：零命中夹（收藏夹 3 条 · 命中 0 条）'),
        findsOneWidget,
        reason: '零命中也显示 0，而不是沿用上一夹的命中数',
      );
      expect(
        (await store.entry(rootPath: root, entryId: all1))!.favoriteFolder,
        isNull,
        reason: '换夹后旧夹线索被清掉，不再算命中',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('下拉刷新进行中：整页 chrome 保留、入口/顶部条/行内/批量禁用；完成按最新 prefs 回填',
        (tester) async {
      prepareRoot(<String>['刷新一', '刷新二']);
      final refreshedId = await addEntry(
        name: '刷新一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
        favoriteFolder: '刷新夹',
        favoriteTarget: '301',
        favoriteType: 2,
      );
      await addEntry(
        name: '刷新二',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraManualDownloadListPrefsKey: VeneraManualDownloadListSelection(
          rootPath: normalizeVeneraMatchRoot(root),
          folderName: '刷新夹',
          entryCount: 2,
          source: veneraManualDownloadListSourceLocal,
        ).encode(),
      });
      final refreshGate = Completer<VeneraMatchSyncResult>();
      var syncCalls = 0;
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) {
            syncCalls++;
            // 第 1 次是打开页面的 warm-up（立即成功）；之后的下拉刷新挂起。
            if (syncCalls == 1) {
              return Future<VeneraMatchSyncResult>.value(
                VeneraMatchSyncResult(
                  status: VeneraMatchSyncStatus.synced,
                  rootPath: rootPath,
                ),
              );
            }
            return refreshGate.future;
          },
        ),
      );
      expect(syncCalls, 1, reason: '打开页面只做一次 warm-up');
      expect(
        find.text('手动选择的已下载清单：刷新夹（收藏夹 2 条 · 命中 1 条）'),
        findsOneWidget,
      );

      final indicator =
          tester.widget<RefreshIndicator>(find.byType(RefreshIndicator));
      final refreshFuture = indicator.onRefresh();
      await tester.pump();

      // 刷新中：chrome 与列表仍在（不因刷新置 _loading 而整页隐藏），但所有
      // 会改匹配库 / 同步的操作都禁用。
      expect(syncCalls, 2);
      expect(
        find.byKey(const ValueKey('venera-match-run-all')),
        findsOneWidget,
        reason: '刷新中保留整页 chrome 与列表',
      );
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('venera-match-manual-download-list')),
            )
            .onPressed,
        isNull,
        reason: '刷新中 AppBar 选夹入口禁用',
      );
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('venera-match-run-all')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<TextButton>(
              find.byKey(
                const ValueKey('venera-match-manual-download-list-change'),
              ),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<TextButton>(
              find.byKey(
                const ValueKey('venera-match-manual-download-list-clear'),
              ),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<TextButton>(
              find.byKey(ValueKey('venera-match-run-$refreshedId')),
            )
            .onPressed,
        isNull,
        reason: '刷新中行内「匹配」禁用',
      );

      // 刷新期间 prefs 被别处更新：刷新结束（这里的读 prefs 在 sync 之后）按
      // 最新值回填，不停在旧选择上。
      final latest = VeneraManualDownloadListSelection(
        rootPath: normalizeVeneraMatchRoot(root),
        folderName: '刷新后的新夹',
        entryCount: 5,
        source: veneraManualDownloadListSourceLocal,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kVeneraManualDownloadListPrefsKey, latest.encode());

      refreshGate.complete(
        VeneraMatchSyncResult(
          status: VeneraMatchSyncStatus.synced,
          rootPath: normalizeVeneraMatchRoot(root),
        ),
      );
      await tester.pumpAndSettle();
      await refreshFuture;

      expect(
        find.text('手动选择的已下载清单：刷新后的新夹（收藏夹 5 条 · 命中 0 条）'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('venera-match-manual-download-list')),
            )
            .onPressed,
        isNotNull,
        reason: '刷新结束入口恢复可点',
      );
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('venera-match-run-all')),
            )
            .onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<TextButton>(
              find.byKey(ValueKey('venera-match-run-$refreshedId')),
            )
            .onPressed,
        isNotNull,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '选夹 / 应用线索进行中（_manualBusy）：行内匹配/重试与批量按钮禁用、下拉刷新被忽略',
        (tester) async {
      prepareRoot(<String>['忙一', '忙二']);
      final busyId = await addEntry(
        name: '忙一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final failedId = await addEntry(
        name: '忙二',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: failedId,
        outcome: VeneraMatchOutcome.failed,
        message: '超时',
      );
      final applyGate = Completer<void>();
      var syncCalls = 0;
      await pumpPage(
        tester,
        makePage(
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            syncCalls++;
            if (coverageIndex != null) await applyGate.future;
            return VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(folderName: '忙夹', entryCount: 1),
          ],
          manualFolderEntries: (folderName) async =>
              const <VeneraManualFolderEntry>[
            VeneraManualFolderEntry(name: '忙一', target: '301', typeKey: 2),
          ],
        ),
      );
      TextButton runButton() => tester.widget<TextButton>(
            find.byKey(ValueKey('venera-match-run-$busyId')),
          );
      FilledButton runAllButton() => tester.widget<FilledButton>(
            find.byKey(const ValueKey('venera-match-run-all')),
          );
      OutlinedButton retryButton() => tester.widget<OutlinedButton>(
            find.byKey(const ValueKey('venera-match-retry-failed')),
          );
      IconButton manualButton() => tester.widget<IconButton>(
            find.byKey(const ValueKey('venera-match-manual-download-list')),
          );
      expect(runButton().onPressed, isNotNull);
      expect(runAllButton().onPressed, isNotNull);
      expect(retryButton().onPressed, isNotNull);

      // ① 选夹弹层打开中（_manualBusy=true）：底下的行内 / 批量按钮全禁用。
      await tester
          .tap(find.byKey(const ValueKey('venera-match-manual-download-list')));
      await tester.pumpAndSettle();
      expect(
        runButton().onPressed,
        isNull,
        reason: '选夹进行中不可并发行内匹配 / 重试',
      );
      expect(runAllButton().onPressed, isNull);
      expect(retryButton().onPressed, isNull);

      // ② 确认选夹 → 应用线索的同步挂起：仍禁用，顶部条显示「命中统计中…」。
      await tester.tap(
        find.byKey(const ValueKey('venera-manual-folder-option-忙夹')),
      );
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(const ValueKey('venera-manual-folder-confirm')));
      await tester.pumpAndSettle();
      expect(
        find.text('手动选择的已下载清单：忙夹（收藏夹 1 条 · 命中统计中…）'),
        findsOneWidget,
      );
      expect(runButton().onPressed, isNull);
      expect(runAllButton().onPressed, isNull);
      expect(retryButton().onPressed, isNull);
      expect(manualButton().onPressed, isNull);

      // ③ 应用线索进行中下拉刷新被忽略：不发起并发同步、不打断选夹。
      final callsBeforeRefresh = syncCalls;
      final refreshFuture = tester
          .widget<RefreshIndicator>(find.byType(RefreshIndicator))
          .onRefresh();
      await tester.pump();
      expect(syncCalls, callsBeforeRefresh);
      expect(find.textContaining('命中统计中'), findsOneWidget);
      await refreshFuture;

      applyGate.complete();
      await tester.pumpAndSettle();

      expect(
        find.text('手动选择的已下载清单：忙夹（收藏夹 1 条 · 命中 0 条）'),
        findsOneWidget,
        reason: '线索应用结束（成功或失败）后都要结束「统计中」，给出命中数',
      );
      expect(runButton().onPressed, isNotNull);
      expect(runAllButton().onPressed, isNotNull);
      expect(retryButton().onPressed, isNotNull);
      expect(manualButton().onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '清除：选夹后 marks 基线变化（重导）→ 跳过回滚、删快照、提示基线已变化',
        (tester) async {
      prepareRoot(<String>['重导一']);
      await addEntry(
        name: '重导一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
        favoriteFolder: '旧收藏',
        favoriteTarget: 'old-1',
        favoriteType: 2,
      );
      // 模拟导入基线：可变 Map，测试中途改成「重导后的新基线」。
      var marks = <String, VeneraMark>{
        'e1': const VeneraMark(
          covered: true,
          sourceKey: 'jm',
          comicId: '301',
          title: '重导一',
        ),
      };
      final replaceCalls = <bool>[];
      await pumpPage(
        tester,
        makePage(
          loadMarks: () async => marks,
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            replaceCalls.add(replaceFavoriteClues);
            return VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(
                folderName: '我的下载', entryCount: 1),
          ],
          manualFolderEntries: (_) async => const <VeneraManualFolderEntry>[
            VeneraManualFolderEntry(name: '重导一', target: '301', typeKey: 2),
          ],
        ),
      );
      await chooseFolder(tester, '我的下载');
      // 让选夹成功的提示条先消失，否则清除的提示会排在它后面、此处看不到。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      // 选夹生效后重导：marks 基线换了（comicId 变了 → 指纹变）。
      marks = <String, VeneraMark>{
        'e1': const VeneraMark(
          covered: true,
          sourceKey: 'jm',
          comicId: '999',
          title: '重导一',
        ),
      };
      replaceCalls.clear();
      await clearManualSelection(tester);

      expect(
        find.textContaining('导入基线已变化'),
        findsOneWidget,
        reason: '基线变了要如实提示旧线索不再回滚',
      );
      expect(
        find.text('已清除手动选择，收藏夹线索已恢复'),
        findsNothing,
        reason: '过期快照不按旧线索回滚',
      );
      expect(
        replaceCalls.where((v) => v).isEmpty,
        isTrue,
        reason: '过期快照 → 不触发 replaceFavoriteClues 回滚同步',
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraManualDownloadListPrefsKey), isNull);
      expect(
        prefs.getString(kVeneraManualClueSnapshotPrefsKey),
        isNull,
        reason: '过期快照应删除',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '清除：marks 未变 → 照旧回滚；换夹仍走 (1) 回退、清除回滚走精确命中',
        (tester) async {
      prepareRoot(<String>['稳定一']);
      await addEntry(
        name: '稳定一',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
        favoriteFolder: '旧收藏',
        favoriteTarget: 'old-1',
        favoriteType: 2,
      );
      final marks = <String, VeneraMark>{
        'e1': const VeneraMark(
          covered: true,
          sourceKey: 'jm',
          comicId: '301',
          title: '稳定一',
        ),
      };
      final replacementExact = <bool>[];
      await pumpPage(
        tester,
        makePage(
          loadMarks: () async => marks,
          sync: ({
            String? rootPath,
            Map<String, VeneraCoveredItem>? coverageIndex,
            bool replaceFavoriteClues = false,
            bool exactFavoriteClues = false,
          }) async {
            if (replaceFavoriteClues) {
              replacementExact.add(exactFavoriteClues);
            }
            return VeneraMatchSyncResult(
              status: VeneraMatchSyncStatus.synced,
              rootPath: rootPath,
            );
          },
          manualFolderOptions: () async =>
              const <VeneraDownloadListFolderOption>[
            VeneraDownloadListFolderOption(
                folderName: '我的下载', entryCount: 1),
          ],
          manualFolderEntries: (_) async => const <VeneraManualFolderEntry>[
            VeneraManualFolderEntry(name: '稳定一', target: '301', typeKey: 2),
          ],
        ),
      );
      await chooseFolder(tester, '我的下载');
      expect(
        replacementExact.last,
        isFalse,
        reason: '换夹/选夹仍走 matchVeneraDirectory（含 (1) 回退）',
      );
      // 让选夹成功的提示条先消失，避免清除提示排在后面看不到。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      replacementExact.clear();
      await clearManualSelection(tester);

      expect(find.text('已清除手动选择，收藏夹线索已恢复'), findsOneWidget);
      expect(
        replacementExact.every((v) => v),
        isTrue,
        reason: '清除回滚走精确命中（exactFavoriteClues: true）',
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraManualDownloadListPrefsKey), isNull);
      expect(prefs.getString(kVeneraManualClueSnapshotPrefsKey), isNull);
      expect(tester.takeException(), isNull);
    });
  });

  group('124.4 布局整理：信息去重、来源统一、窄屏层级、按档按钮', () {
    testWidgets('360dp 窄屏：横幅紧凑、无重复计数、标题独占宽度且操作在标题下方', (tester) async {
      const longName = '一个特别特别长的目录名用来验证窄屏下标题不再被操作按钮挤成两三个字';
      prepareRoot(<String>[longName, '第二条', '第三条']);
      final longId = await addEntry(
        name: longName,
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      await addEntry(name: '第二条', covered: false);
      await addEntry(name: '第三条', covered: true, sourceKey: 'jm', comicId: '302');
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraManualDownloadListPrefsKey: VeneraManualDownloadListSelection(
          rootPath: normalizeVeneraMatchRoot(root),
          folderName: '我收藏的已下载清单',
          entryCount: 50,
          source: veneraManualDownloadListSourceLocal,
        ).encode(),
      });
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: makePage()));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull, reason: '360dp 下不应有溢出/布局异常');
      final banner = tester.getSize(
        find.byKey(const ValueKey('venera-match-manual-download-list-banner')),
      );
      expect(banner.height, lessThan(56), reason: '横幅收紧为紧凑一条');
      expect(
        find.byKey(const ValueKey('venera-match-manual-download-list-text')),
        findsOneWidget,
      );
      // 覆盖/未覆盖数字只在分段签出现一次；已忽略入口保留。
      expect(find.textContaining('覆盖 2 条 / 未覆盖 1 条'), findsNothing);
      expect(find.text('已忽略 0 条'), findsOneWidget);

      final title = tester.getRect(find.text(longName));
      expect(title.width, greaterThan(300), reason: '标题独占整行，不再被操作按钮挤窄');
      final run = tester.getRect(
        find.byKey(ValueKey('venera-match-run-$longId')),
      );
      expect(run.top, greaterThanOrEqualTo(title.bottom),
          reason: '操作行位于标题下方');
      final row = tester.getRect(
        find.byKey(ValueKey('venera-match-row-$longId')),
      );
      expect(run.right, lessThanOrEqualTo(row.right));
      expect(run.left, greaterThan(row.left));
    });

    testWidgets('来源显示名统一：custom_wnacg 基线与 custom_js_wnacg 匹配都显示「绅士漫画」', (tester) async {
      ComicSource.sources.add(
        ComicSource.named(key: 'custom_js_wnacg', name: '绅士漫画'),
      );
      addTearDown(() {
        ComicSource.sources.removeWhere((s) => s.key == 'custom_js_wnacg');
      });
      prepareRoot(<String>['绅士作品一', '绅士作品二']);
      final coveredId = await addEntry(
        name: '绅士作品一',
        covered: true,
        sourceKey: 'custom_wnacg',
        comicId: '398920',
      );
      final matchedId = await addEntry(
        name: '绅士作品二',
        covered: true,
        sourceKey: 'custom_wnacg',
        comicId: '398921',
      );
      await store.markMatched(
        rootPath: root,
        entryId: matchedId,
        matchedSourceKey: 'custom_js_wnacg',
        matchedTarget: '398921',
        matchedComicId: '398921',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: const VeneraMatchMeta(title: '绅士作品二').encode(),
      );
      await pumpPage(tester, makePage());

      expect(coveredId, isNotEmpty);
      expect(find.textContaining('来源：绅士漫画 · 待匹配'), findsOneWidget);
      expect(find.textContaining('custom_wnacg'), findsNothing);
      await tester.tap(find.text('已匹配 1'));
      await tester.pumpAndSettle();
      expect(find.textContaining('绅士漫画 · 398921 · 导入来源'), findsOneWidget);
      expect(find.textContaining('custom_js_wnacg'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('底部主按钮随档位：覆盖档只报覆盖数、已匹配档不显示、未覆盖 0 时禁用', (tester) async {
      prepareRoot(<String>['覆盖甲', '已匹配乙']);
      final coveredId = await addEntry(
        name: '覆盖甲',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final matchedId = await addEntry(
        name: '已匹配乙',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      await store.markMatched(
        rootPath: root,
        entryId: matchedId,
        matchedSourceKey: 'jm',
        matchedTarget: '302',
        matchedComicId: '302',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: const VeneraMatchMeta(title: '已匹配乙').encode(),
      );
      await pumpPage(tester, makePage());

      expect(coveredId, isNotEmpty);
      expect(find.text('匹配覆盖档（1）'), findsOneWidget);
      expect(find.byKey(const ValueKey('venera-match-run-all')), findsOneWidget);

      await tester.tap(find.text('已匹配 1'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('venera-match-run-all')),
        findsNothing,
        reason: '已匹配档没有待匹配项，不显示主匹配按钮',
      );

      await tester.tap(find.text('未覆盖 0'));
      await tester.pumpAndSettle();
      expect(find.text('匹配未覆盖档（0）'), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.byKey(const ValueKey('venera-match-run-all')),
      );
      expect(button.onPressed, isNull, reason: '未覆盖 0 条时按钮禁用');
      expect(tester.takeException(), isNull);
    });
  });
}
