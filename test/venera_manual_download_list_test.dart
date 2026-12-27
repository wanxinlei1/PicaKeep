/// `venera_manual_download_list.dart`（89 §14.14）的契约测试。
///
/// 覆盖：手动选择的清除守卫（根 / 夹名 / 来源）、拒绝空根、线索快照
/// （`VeneraManualClueSnapshot`：只记完整线索行、往返、按根隔离）与
/// 「新夹优先 + 其余回滚基线」的索引合成规则。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:picakeep/foundation/venera_import_matcher.dart'
    show VeneraCoveredItem, veneraDirectoryName;
import 'package:picakeep/foundation/venera_manual_download_list.dart';
import 'package:picakeep/foundation/venera_match_store.dart';

const String _rootA = r'D:\data\manual_root_a';
const String _rootB = r'D:\data\manual_root_b';

VeneraMatchEntry _entry({
  required String id,
  required String dir,
  String? folder,
  String? target,
  int? type,
}) {
  return VeneraMatchEntry(
    rootPath: _rootA,
    entryId: id,
    directoryName: dir,
    baselineCovered: true,
    favoriteFolder: folder,
    favoriteTarget: target,
    favoriteType: type,
    state: VeneraMatchState.covered,
    updatedAt: 0,
  );
}

VeneraManualClueSnapshotRow _row({
  String entryId = 'e1',
  String directoryName = '作品甲',
  String folder = '旧收藏',
  String target = 'old-1',
  int type = 2,
}) {
  return VeneraManualClueSnapshotRow(
    entryId: entryId,
    directoryName: directoryName,
    folder: folder,
    target: target,
    type: type,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('手动选择：清除守卫（89 §14.14）', () {
    test('未存选择 → 清除返回 true；保存后可读回；按根清除后读不到', () async {
      expect(await clearVeneraManualDownloadListSelection(), isTrue);

      await saveVeneraManualDownloadListSelection(
        const VeneraManualDownloadListSelection(
          rootPath: _rootA,
          folderName: '我的下载',
          entryCount: 2,
          source: veneraManualDownloadListSourceLocal,
        ),
      );
      final loaded = await loadVeneraManualDownloadListSelection();
      expect(loaded, isNotNull);
      expect(loaded!.folderName, '我的下载');
      expect(loaded.rootPath, normalizeVeneraMatchRoot(_rootA));

      expect(
        await clearVeneraManualDownloadListSelection(rootPath: _rootA),
        isTrue,
      );
      expect(await loadVeneraManualDownloadListSelection(), isNull);
    });

    test('根不一致 / 夹名不一致 / 来源不一致 → 不删（引导页旧展示不误删匹配页选择）', () async {
      await saveVeneraManualDownloadListSelection(
        const VeneraManualDownloadListSelection(
          rootPath: _rootA,
          folderName: '匹配页选的夹',
          entryCount: 3,
          source: veneraManualDownloadListSourceLocal,
        ),
      );

      expect(
        await clearVeneraManualDownloadListSelection(rootPath: _rootB),
        isFalse,
      );
      expect(
        await clearVeneraManualDownloadListSelection(
          rootPath: _rootA,
          folderName: '引导页旧夹',
        ),
        isFalse,
      );
      expect(
        await clearVeneraManualDownloadListSelection(
          rootPath: _rootA,
          folderName: '匹配页选的夹',
          source: veneraManualDownloadListSourcePackage,
        ),
        isFalse,
      );
      expect(
        await loadVeneraManualDownloadListSelection(rootPath: _rootA),
        isNotNull,
        reason: '三次不匹配的清除都不该删掉现有选择',
      );

      expect(
        await clearVeneraManualDownloadListSelection(
          rootPath: _rootA,
          folderName: '匹配页选的夹',
          source: veneraManualDownloadListSourceLocal,
        ),
        isTrue,
      );
      expect(await loadVeneraManualDownloadListSelection(), isNull);
    });

    test('save 拒绝空根：抛 ArgumentError 且不写 prefs', () async {
      await expectLater(
        saveVeneraManualDownloadListSelection(
          const VeneraManualDownloadListSelection(
            rootPath: '   ',
            folderName: '夹',
            entryCount: 1,
          ),
        ),
        throwsArgumentError,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraManualDownloadListPrefsKey), isNull);
    });
  });

  group('线索快照：拍下 / 往返 / 存取', () {
    test('fromEntries 只记带完整线索的行；encode/tryParse 往返字段一致', () {
      final snapshot = VeneraManualClueSnapshot.fromEntries(
        rootPath: _rootA,
        entries: <VeneraMatchEntry>[
          _entry(
            id: 'e1',
            dir: '作品甲',
            folder: '旧收藏',
            target: 'f-1',
            type: 2,
          ),
          _entry(id: 'e2', dir: '无线索'),
          _entry(
            id: 'e3',
            dir: '作品乙(1)',
            folder: '旧收藏',
            target: 'f-2',
            type: 9,
          ),
          _entry(id: 'e4', dir: '缺 target', folder: '旧收藏', target: '  ', type: 2),
        ],
      );
      expect(snapshot.rootPath, normalizeVeneraMatchRoot(_rootA));
      expect(
        snapshot.rows.map((row) => row.directoryName).toList(),
        <String>['作品甲', '作品乙(1)'],
      );

      final parsed = VeneraManualClueSnapshot.tryParse(snapshot.encode());
      expect(parsed, isNotNull);
      expect(parsed!.rootPath, snapshot.rootPath);
      expect(parsed.rows.length, 2);
      expect(parsed.rows.first.entryId, 'e1');
      expect(parsed.rows.first.directoryName, '作品甲');
      expect(parsed.rows.first.folder, '旧收藏');
      expect(parsed.rows.first.target, 'f-1');
      expect(parsed.rows.first.type, 2);
      expect(parsed.rows.last.directoryName, '作品乙(1)');

      expect(VeneraManualClueSnapshot.tryParse(null), isNull);
      expect(VeneraManualClueSnapshot.tryParse(''), isNull);
      expect(VeneraManualClueSnapshot.tryParse('not json'), isNull);
      expect(
        VeneraManualClueSnapshot.tryParse('{"rows":[]}'),
        isNull,
        reason: '缺 rootPath 视为坏快照',
      );

      // 坏行跳过，好行保留。
      final partial = VeneraManualClueSnapshot.tryParse(
        '{"rootPath":${_jsonString(snapshot.rootPath)},'
        '"rows":[{"directoryName":"x"},'
        '{"entryId":"e9","directoryName":"好行","folder":"F","target":"T","type":2,"extra":1}]}',
      );
      expect(partial, isNotNull);
      expect(partial!.rows.map((row) => row.directoryName), <String>['好行']);
    });

    test('marksFingerprint：往返保留；未传 / 旧数据缺字段 → null（兼容）', () {
      final withFp = VeneraManualClueSnapshot.fromEntries(
        rootPath: _rootA,
        entries: <VeneraMatchEntry>[
          _entry(id: 'e1', dir: '作品甲', folder: '旧收藏', target: 'f-1', type: 2),
        ],
        marksFingerprint: 'fp-abc',
      );
      expect(withFp.marksFingerprint, 'fp-abc');
      final parsed = VeneraManualClueSnapshot.tryParse(withFp.encode());
      expect(parsed, isNotNull);
      expect(parsed!.marksFingerprint, 'fp-abc');
      expect(parsed.rootPath, withFp.rootPath);
      expect(parsed.rows.single.directoryName, '作品甲');

      // 未传指纹 → null；encode 不写该字段，tryParse 仍为 null。
      final noFp = VeneraManualClueSnapshot.fromEntries(
        rootPath: _rootA,
        entries: const <VeneraMatchEntry>[],
      );
      expect(noFp.marksFingerprint, isNull);
      expect(
        VeneraManualClueSnapshot.tryParse(noFp.encode())!.marksFingerprint,
        isNull,
      );

      // 旧版 JSON（没有 marksFingerprint 字段）→ null（兼容旧数据）。
      final legacy = VeneraManualClueSnapshot.tryParse(
        '{"rootPath":${_jsonString(normalizeVeneraMatchRoot(_rootA))},"rows":[]}',
      );
      expect(legacy, isNotNull);
      expect(legacy!.marksFingerprint, isNull);
    });

    test('save / load 按根隔离；clear 后读不到；load 空根返回 null', () async {
      final snapshot = VeneraManualClueSnapshot(
        rootPath: _rootA,
        rows: <VeneraManualClueSnapshotRow>[_row(directoryName: '作品甲')],
      );
      await saveVeneraManualClueSnapshot(snapshot);

      final same = await loadVeneraManualClueSnapshot(rootPath: _rootA);
      expect(same, isNotNull);
      expect(same!.rows.single.directoryName, '作品甲');
      expect(await loadVeneraManualClueSnapshot(rootPath: _rootB), isNull);
      expect(await loadVeneraManualClueSnapshot(rootPath: '  '), isNull);

      await clearVeneraManualClueSnapshot();
      expect(await loadVeneraManualClueSnapshot(rootPath: _rootA), isNull);
    });

    test('快照索引：键用行当时的目录名（含重名后缀原样命中）', () {
      final snapshot = VeneraManualClueSnapshot(
        rootPath: _rootA,
        rows: <VeneraManualClueSnapshotRow>[
          _row(entryId: 'e1', directoryName: '作品甲', folder: '旧收藏', target: 'f-1'),
          _row(
            entryId: 'e2',
            directoryName: '作品乙(1)',
            folder: '旧收藏',
            target: 'f-2',
            type: 9,
          ),
        ],
      );
      final index = buildVeneraManualClueSnapshotCoverageIndex(snapshot);
      expect(index.keys, containsAll(<String>['作品甲', '作品乙(1)']));
      final hit = index['作品乙(1)']!;
      expect(hit.favoriteFolder, '旧收藏');
      expect(hit.favoriteTarget, 'f-2');
      expect(hit.favoriteType, 9);
      expect(hit.hasFavoriteClue, isTrue);
    });
  });

  group('索引合成：新夹优先 + 其余回滚基线', () {
    test('新夹覆盖同名；旧夹独有行按快照恢复；新夹能后缀回退命中时不恢复基线', () {
      final manualIndex = buildVeneraManualFolderCoverageIndex(
        folderName: '新夹',
        entries: const <VeneraManualFolderEntry>[
          VeneraManualFolderEntry(name: '作品甲', target: 'n-1', typeKey: 2),
          VeneraManualFolderEntry(name: '作品乙', target: 'n-2', typeKey: 2),
        ],
      );
      final snapshot = VeneraManualClueSnapshot(
        rootPath: _rootA,
        rows: <VeneraManualClueSnapshotRow>[
          _row(entryId: 'e1', directoryName: '作品甲', folder: '旧收藏', target: 'old-1'),
          _row(entryId: 'e2', directoryName: '旧夹独有', folder: '旧收藏', target: 'old-2'),
          _row(
            entryId: 'e3',
            directoryName: '作品乙(1)',
            folder: '旧收藏',
            target: 'old-3',
          ),
        ],
      );
      final merged = mergeVeneraManualCoverageIndex(
        manualIndex: manualIndex,
        baseline: snapshot,
      );

      final renamed = merged[veneraDirectoryName('作品甲')]!;
      expect(renamed.favoriteFolder, '新夹');
      expect(renamed.favoriteTarget, 'n-1');

      final restored = merged['旧夹独有']!;
      expect(restored.favoriteFolder, '旧收藏');
      expect(restored.favoriteTarget, 'old-2');

      expect(
        merged.containsKey('作品乙(1)'),
        isFalse,
        reason: '新夹索引的「作品乙」能经 (1) 后缀回退命中该行，不应再恢复基线',
      );
      expect(merged[veneraDirectoryName('作品乙')]!.favoriteFolder, '新夹');
    });

    test('无基线快照 → 只保留新夹索引；空快照 → 也只保留新夹索引', () {
      final manualIndex = <String, VeneraCoveredItem>{
        '作品甲': const VeneraCoveredItem(
          sourceKey: '',
          comicId: 'n-1',
          title: '作品甲',
          favoriteFolder: '新夹',
          favoriteTarget: 'n-1',
          favoriteType: 2,
        ),
      };
      expect(mergeVeneraManualCoverageIndex(manualIndex: manualIndex), manualIndex);
      final merged = mergeVeneraManualCoverageIndex(
        manualIndex: manualIndex,
        baseline: const VeneraManualClueSnapshot(rootPath: _rootA, rows: []),
      );
      expect(merged.keys, <String>['作品甲']);
    });
  });

  group('命中数统计：countVeneraManualFavoriteHits', () {
    test('全命中 / 部分命中 / 零命中；只数带完整线索且夹名相同的行', () {
      final rows = <VeneraMatchEntry>[
        _entry(id: 'e1', dir: '甲', folder: '我的下载', target: '301', type: 2),
        _entry(id: 'e2', dir: '乙', folder: '我的下载', target: '302', type: 9),
        _entry(id: 'e3', dir: '丙', folder: '别的夹', target: '303', type: 2),
        _entry(id: 'e4', dir: '丁', folder: '我的下载', target: '  ', type: 2),
        _entry(id: 'e5', dir: '戊', folder: '我的下载', target: '305', type: null),
        _entry(id: 'e6', dir: '己'),
      ];
      expect(
        countVeneraManualFavoriteHits(folderName: '我的下载', entries: rows),
        2,
        reason: 'partial：缺 target / 缺 type 的行不算完整线索，别的夹不算',
      );
      expect(
        countVeneraManualFavoriteHits(
          folderName: ' 我的下载 ',
          entries: rows,
        ),
        2,
        reason: '夹名 trim 后比较',
      );
      expect(
        countVeneraManualFavoriteHits(folderName: '别的夹', entries: rows),
        1,
      );
      expect(
        countVeneraManualFavoriteHits(folderName: '没选的夹', entries: rows),
        0,
      );
      expect(
        countVeneraManualFavoriteHits(folderName: '   ', entries: rows),
        0,
      );
      expect(
        countVeneraManualFavoriteHits(
          folderName: '我的下载',
          entries: const <VeneraMatchEntry>[],
        ),
        0,
      );

      final full = <VeneraMatchEntry>[
        _entry(id: 'f1', dir: '甲', folder: '全部', target: '1', type: 2),
        _entry(id: 'f2', dir: '乙', folder: '全部', target: '2', type: 2),
      ];
      expect(
        countVeneraManualFavoriteHits(folderName: '全部', entries: full),
        2,
      );
    });
  });
}

String _jsonString(String value) => '"${value.replaceAll('\\', '\\\\')}"';
