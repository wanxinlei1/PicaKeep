/// 「手动选择已下载清单」+ 真实同步 / 匹配写回的集成测试（89 §14.14）。
///
/// 页面交互链路（点选 → 拍基线快照 → 合并索引 → `syncFromStaging(replace)` →
/// 清除回滚）由 `venera_match_page_test.dart` 用假 sync 断言调用形状；本文件用
/// **真实** `VeneraMatchStore` / `VeneraMatchSyncer` / `VeneraMatchWriter` /
/// `VeneraMatchRunner` 跑完整的「选夹 → 线索 → 匹配写回新夹 → 换夹清旧线索并
/// 回滚基线 → 清除回滚基线」状态机。
///
/// 为什么是纯 `test()` 而不是 `testWidgets`：`syncFromStaging` 会真实
/// `Directory(root).exists()` 异步 IO，widget 测试的 FakeAsync 里永不完成；
/// 这里不用 pump，直接 await。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/local_favorites.dart'
    show FavoriteItem, FavoriteType;
import 'package:picakeep/foundation/online_comic_detail.dart';
import 'package:picakeep/foundation/venera_import_marker.dart' show VeneraMark;
import 'package:picakeep/foundation/venera_import_matcher.dart'
    show VeneraCoveredItem;
import 'package:picakeep/foundation/venera_import_staging.dart'
    show VeneraImportStaging;
import 'package:picakeep/foundation/venera_manual_download_list.dart';
import 'package:picakeep/foundation/venera_match_runner.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_sync.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  late Directory workspace;
  late String root;
  late VeneraMatchStore store;
  late VeneraMatchWriter writer;
  late VeneraMatchSyncer syncer;
  late VeneraMatchRunner runner;
  late Map<String, VeneraMark> marks;
  late Set<String> live;
  late Map<String, String> titles;
  late List<Map<String, Object?>> favoriteWrites;
  late String id1;
  late String id2;
  late String id3;

  /// 同步造出 `download.db` 的 download 行（回放写回需要）。与
  /// `venera_match_page_test.dart` 同一套最小表结构。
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
    String? favoriteFolder,
    String? favoriteTarget,
    int? favoriteType,
  }) async {
    final id = VeneraImportStaging.workIdForDirectory(name);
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

  Future<VeneraMatchEntry> rowOf(String id) async =>
      (await store.entry(rootPath: root, entryId: id))!;

  Future<VeneraMatchSyncResult> runSync({
    Map<String, VeneraCoveredItem>? coverageIndex,
    bool replaceFavoriteClues = false,
    bool exactFavoriteClues = false,
  }) {
    return syncer.syncFromStaging(
      rootPath: root,
      coverageIndex: coverageIndex,
      replaceFavoriteClues: replaceFavoriteClues,
      exactFavoriteClues: exactFavoriteClues,
      marks: marks,
      liveEntryIds: live,
      downloadTitles: titles,
    );
  }

  /// 复刻管理页的选夹：首次拍下线索基线 → 存选择 → 合并「新夹优先 + 基线」→
  /// `replaceFavoriteClues: true` 同步。
  Future<void> selectFolder(
    String folder,
    List<VeneraManualFolderEntry> entries,
  ) async {
    var baseline = await loadVeneraManualClueSnapshot(rootPath: root);
    if (baseline == null) {
      baseline = VeneraManualClueSnapshot.fromEntries(
        rootPath: root,
        entries: await store.listEntries(rootPath: root),
      );
      await saveVeneraManualClueSnapshot(baseline);
    }
    await saveVeneraManualDownloadListSelection(
      VeneraManualDownloadListSelection(
        rootPath: root,
        folderName: folder,
        entryCount: entries.length,
        source: veneraManualDownloadListSourceLocal,
      ),
    );
    final manualIndex = buildVeneraManualFolderCoverageIndex(
      folderName: folder,
      entries: entries,
    );
    final merged = mergeVeneraManualCoverageIndex(
      manualIndex: manualIndex,
      baseline: baseline,
    );
    final result = await runSync(
      coverageIndex: merged,
      replaceFavoriteClues: true,
    );
    expect(result.status, VeneraMatchSyncStatus.synced);
  }

  /// 复刻管理页的清除：读快照 → 删选择 → 按快照回滚 → 删快照。
  Future<void> clearSelection() async {
    final baseline = await loadVeneraManualClueSnapshot(rootPath: root);
    expect(baseline, isNotNull, reason: '生效过的选择应留有基线快照');
    expect(
      await clearVeneraManualDownloadListSelection(rootPath: root),
      isTrue,
    );
    final result = await runSync(
      coverageIndex: buildVeneraManualClueSnapshotCoverageIndex(baseline!),
      replaceFavoriteClues: true,
      exactFavoriteClues: true,
    );
    expect(result.status, VeneraMatchSyncStatus.synced);
    await clearVeneraManualClueSnapshot();
  }

  const entriesA = <VeneraManualFolderEntry>[
    VeneraManualFolderEntry(name: '下载一', target: '401', typeKey: 2),
    VeneraManualFolderEntry(name: '下载二', target: '402', typeKey: 2),
  ];
  const entriesB = <VeneraManualFolderEntry>[
    VeneraManualFolderEntry(name: '下载二', target: '502', typeKey: 2),
  ];

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace = await Directory.systemTemp.createTemp(
      'pk_venera_manual_integration_',
    );
    root = p.join(workspace.path, 'venera_root');
    await Directory(root).create(recursive: true);
    prepareRoot(<String>['下载一', '下载二', '下载三']);

    store = VeneraMatchStore(
      dbPath: p.join(workspace.path, 'data', VeneraMatchStore.fileName),
    );
    id1 = await addEntry(
      name: '下载一',
      covered: true,
      sourceKey: 'jm',
      comicId: '301',
      favoriteFolder: '旧收藏',
      favoriteTarget: 'old-301',
      favoriteType: 2,
    );
    id2 = await addEntry(
      name: '下载二',
      covered: true,
      sourceKey: 'jm',
      comicId: '302',
    );
    id3 = await addEntry(
      name: '下载三',
      covered: true,
      sourceKey: 'jm',
      comicId: '303',
      favoriteFolder: '旧收藏',
      favoriteTarget: 'old-303',
      favoriteType: 2,
    );

    // 注入 marks / 现实集合，避开真实 staging 构建；同步、对账与回放本身都是真的。
    marks = <String, VeneraMark>{
      id1: const VeneraMark(
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
        title: '下载一',
      ),
      id2: const VeneraMark(
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
        title: '下载二',
      ),
      id3: const VeneraMark(
        covered: true,
        sourceKey: 'jm',
        comicId: '303',
        title: '下载三',
      ),
    };
    live = <String>{id1, id2, id3};
    titles = <String, String>{id1: '下载一', id2: '下载二', id3: '下载三'};

    favoriteWrites = <Map<String, Object?>>[];
    writer = VeneraMatchWriter(
      favoriteLookup: (folder) async => folder == '甲夹'
          ? <FavoriteItem>[
              FavoriteItem(
                target: '402',
                name: '旧名',
                coverPath: '',
                author: '',
                type: const FavoriteType(2),
                tags: const <String>[],
              ),
            ]
          : const <FavoriteItem>[],
      favoriteUpdater: ({
        required String folder,
        required String target,
        required int typeKey,
        String? name,
        String? author,
        List<String>? tags,
        String? coverPath,
      }) async {
        favoriteWrites.add(<String, Object?>{
          'folder': folder,
          'target': target,
          'typeKey': typeKey,
          'name': name,
        });
        return true;
      },
    );
    syncer = VeneraMatchSyncer(store: store, writer: writer);
    runner = VeneraMatchRunner(
      store: store,
      writer: writer,
      detailFetcher: (sourceKey, target) async {
        return OnlineComicDetailFetchResult.success(
          OnlineComicDetail(
            sourceKey: sourceKey,
            target: target,
            id: target,
            title: '标题',
            tags: const <String>['标签'],
            fetchedAt: DateTime.fromMillisecondsSinceEpoch(0),
          ),
        );
      },
      searchSourceUsable: (_) => false,
      sourceEnabled: (_) => true,
      jsSourceInstalled: (_) => true,
      sourceDisplayName: (key) => '源-$key',
      retryBaseDelay: Duration.zero,
    );
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 句柄延迟释放；残留交给系统临时目录清理。
    }
  });

  test('选夹 → 写线索 → 匹配写回新夹 → 换夹清旧线索并回滚 → 清除回滚基线', () async {
    // 基线（导入期自动线索）：下载一 / 下载三 → 旧收藏；下载二无线索。
    expect((await rowOf(id1)).favoriteFolder, '旧收藏');
    expect((await rowOf(id2)).favoriteFolder, isNull);
    expect((await rowOf(id3)).favoriteFolder, '旧收藏');

    // ── 选甲夹：下载一 / 下载二 → 甲夹；下载三（旧夹独有）保留基线旧收藏 ──
    await selectFolder('甲夹', entriesA);
    expect((await rowOf(id1)).favoriteFolder, '甲夹');
    expect((await rowOf(id1)).favoriteTarget, '401');
    expect((await rowOf(id2)).favoriteFolder, '甲夹');
    expect((await rowOf(id2)).favoriteTarget, '402');
    expect((await rowOf(id3)).favoriteFolder, '旧收藏');
    expect((await rowOf(id3)).favoriteTarget, 'old-303');

    final baseline = await loadVeneraManualClueSnapshot(rootPath: root);
    expect(baseline, isNotNull);
    expect(
      baseline!.rows.map((row) => row.directoryName).toSet(),
      <String>{'下载一', '下载三'},
      reason: '基线快照只记首次选夹前带线索的行',
    );

    // ── 匹配下载二：真实 runner + writer 按新线索写回「甲夹」 ──
    final matched = await runner.matchEntry(rootPath: root, entryId: id2);
    expect(matched.outcome, VeneraMatchOutcome.success);
    final matchedRow = await rowOf(id2);
    expect(matchedRow.state, VeneraMatchState.matched);
    expect(matchedRow.favoriteWriteState, VeneraFavoriteWriteState.updated);
    expect(favoriteWrites, hasLength(1));
    expect(favoriteWrites.single['folder'], '甲夹');
    expect(favoriteWrites.single['target'], '402');
    expect(favoriteWrites.single['typeKey'], 2);

    // ── 换乙夹：下载二 → 乙夹（旧线索不残留）；下载一回到基线旧收藏 ──
    await selectFolder('乙夹', entriesB);
    expect((await rowOf(id2)).favoriteFolder, '乙夹');
    expect((await rowOf(id2)).favoriteTarget, '502');
    expect(
      (await rowOf(id2)).favoriteWriteState,
      isNull,
      reason: '线索换夹后旧写回状态作废；matched 结果本身保留',
    );
    expect((await rowOf(id2)).state, VeneraMatchState.matched);
    expect((await rowOf(id1)).favoriteFolder, '旧收藏');
    expect((await rowOf(id1)).favoriteTarget, 'old-301');
    expect((await rowOf(id3)).favoriteFolder, '旧收藏');
    expect(
      (await loadVeneraManualClueSnapshot(rootPath: root))!
          .rows
          .map((row) => row.directoryName)
          .toSet(),
      <String>{'下载一', '下载三'},
      reason: '换夹复用首次拍下的基线，不把甲夹线索当基线',
    );

    // ── 清除：线索按首次选夹前的备份回滚；选择 / 备份都删掉 ──
    await clearSelection();
    expect((await rowOf(id1)).favoriteFolder, '旧收藏');
    expect((await rowOf(id1)).favoriteTarget, 'old-301');
    expect((await rowOf(id2)).favoriteFolder, isNull);
    expect((await rowOf(id2)).favoriteTarget, isNull);
    expect((await rowOf(id2)).favoriteType, isNull);
    expect((await rowOf(id3)).favoriteFolder, '旧收藏');
    expect((await rowOf(id3)).favoriteTarget, 'old-303');
    expect(await loadVeneraManualClueSnapshot(rootPath: root), isNull);
    expect(await loadVeneraManualDownloadListSelection(rootPath: root), isNull);
    // 清除后已匹配行的 matched 结果仍在（线索回滚不改匹配）。
    expect((await rowOf(id2)).state, VeneraMatchState.matched);
  });

  test('清除后再次选夹：按回滚后的线索重新拍基线，换夹/清除同样成立', () async {
    await selectFolder('甲夹', entriesA);
    await clearSelection();
    expect((await rowOf(id1)).favoriteFolder, '旧收藏');
    expect((await rowOf(id2)).favoriteFolder, isNull);

    // 第二次选夹：重新拍基线（此时下载二无线索，下载一/三仍旧收藏）。
    await selectFolder('乙夹', entriesB);
    expect((await rowOf(id1)).favoriteFolder, '旧收藏',
        reason: '新夹不含下载一 → 回滚到基线');
    expect((await rowOf(id2)).favoriteFolder, '乙夹');
    expect((await rowOf(id3)).favoriteFolder, '旧收藏');
    final snapshot = await loadVeneraManualClueSnapshot(rootPath: root);
    expect(snapshot, isNotNull);
    expect(
      snapshot!.rows.map((row) => row.directoryName).toSet(),
      <String>{'下载一', '下载三'},
    );

    await clearSelection();
    expect((await rowOf(id1)).favoriteFolder, '旧收藏');
    expect((await rowOf(id2)).favoriteFolder, isNull);
    expect((await rowOf(id3)).favoriteFolder, '旧收藏');
    expect(await loadVeneraManualClueSnapshot(rootPath: root), isNull);
  });
}
