/// 「搬一条」引擎（89 §15.5–§15.7 / §15.10 T5）的集成测试。
///
/// 全部用真实临时目录 + 真实 SQLite（本应用 `PixivLibrary.openDownloads` 的
/// download 表，由 `VeneraImportStaging.build` 按 T2 归一规则写入），不 mock
/// 文件系统；普通 `test()`（非 testWidgets —— FakeAsync 里真实异步 IO 不会完成）。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart'
    show isMigrationPartialName;
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart'
    show debugFastCopyInvocationCount;
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:picakeep/foundation/venera_move.dart';
import 'package:picakeep/foundation/venera_unified_identity.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

/// `OnlineDownloadManager.jsDownloadId` 的公式（独立于被测实现）。
String _jsDownloadId(String prefixedSourceKey, String comicId) =>
    'js_${sha256.convert(utf8.encode('$prefixedSourceKey:$comicId'))}';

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
  late String stagingRoot;
  late String targetRoot;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_venera_move_');
    stagingRoot = p.join(workspace.path, 'venera_root');
    targetRoot = p.join(workspace.path, 'app_download');
    await Directory(stagingRoot).create(recursive: true);
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 SQLite 句柄偶尔延迟释放；残留交给系统临时目录清理。
    }
  });

  VeneraCoveredItem covered(
    String sourceKey,
    String comicId,
    String title, {
    String? author,
    List<String> tags = const <String>[],
  }) =>
      VeneraCoveredItem(
        sourceKey: sourceKey,
        comicId: comicId,
        title: title,
        author: author,
        tags: tags,
      );

  Map<String, VeneraCoveredItem> coverageOf(
    List<VeneraCoveredItem> items,
  ) =>
      <String, VeneraCoveredItem>{
        for (final item in items) veneraDirectoryName(item.title): item,
      };

  /// 在暂存根下造一个作品目录（keys 是相对该目录的路径）。
  Future<void> writeSource(
    String directory,
    Map<String, List<int>> files, {
    List<String> emptyDirs = const <String>[],
  }) async {
    final root = p.join(stagingRoot, directory);
    await Directory(root).create(recursive: true);
    for (final entry in files.entries) {
      final file = File(p.join(root, entry.key));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(entry.value, flush: true);
    }
    for (final sub in emptyDirs) {
      await Directory(p.join(root, sub)).create(recursive: true);
    }
  }

  /// 读某个根 `download` 表的行（按插入顺序）。
  List<Map<String, Object?>> readRows(String root) {
    final dbPath = p.join(root, 'download.db');
    if (!File(dbPath).existsSync()) return const <Map<String, Object?>>[];
    final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    try {
      final has = db.select(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'download' "
        'LIMIT 1',
      ).isNotEmpty;
      if (!has) return const <Map<String, Object?>>[];
      return <Map<String, Object?>>[
        for (final row in db.select(
          'SELECT id, title, subtitle, time, directory, size, json '
          'FROM download ORDER BY rowid',
        ))
          <String, Object?>{
            'id': row['id'],
            'title': row['title'],
            'subtitle': row['subtitle'],
            'time': row['time'],
            'directory': row['directory'],
            'size': row['size'],
            'json': row['json'],
          },
      ];
    } finally {
      db.dispose();
    }
  }

  /// 读暂存根 `venera_import_marks` 表（不存在 → 空）。
  List<Map<String, Object?>> readMarks(String root) {
    final dbPath = p.join(root, 'download.db');
    if (!File(dbPath).existsSync()) return const <Map<String, Object?>>[];
    final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    try {
      final has = db.select(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
        <Object?>[VeneraImportStaging.marksTable],
      ).isNotEmpty;
      if (!has) return const <Map<String, Object?>>[];
      return <Map<String, Object?>>[
        for (final row in db.select(
          'SELECT id, covered, source_key, comic_id, title '
          'FROM "${VeneraImportStaging.marksTable}" ORDER BY id',
        ))
          <String, Object?>{
            'id': row['id'],
            'covered': row['covered'],
            'source_key': row['source_key'],
            'comic_id': row['comic_id'],
            'title': row['title'],
          },
      ];
    } finally {
      db.dispose();
    }
  }

  List<String> listNames(String root) {
    final dir = Directory(root);
    if (!dir.existsSync()) return const <String>[];
    return dir.listSync().map((e) => p.basename(e.path)).toList()..sort();
  }

  group('纯函数', () {
    test('isMovableVeneraStagingRow：统一 id 行可搬、venera_ 行不搬', () {
      final nhJson = jsonEncode(<String, Object?>{
        'sourceKey': 'nhentai',
        'comicId': '687575',
      });
      expect(
        isMovableVeneraStagingRow(id: 'nhentai687575', jsonText: nhJson),
        isTrue,
      );

      final jsId = unifiedDownloadIdFor('custom_js_wnacg', '651234')!;
      expect(jsId, startsWith('js_'));
      expect(jsId, _jsDownloadId('custom_js_wnacg', '651234'));
      expect(
        isMovableVeneraStagingRow(
          id: jsId,
          jsonText: jsonEncode(<String, Object?>{
            'sourceKey': 'custom_js_wnacg',
            'comicId': '651234',
          }),
        ),
        isTrue,
      );

      expect(
        isMovableVeneraStagingRow(
          id: 'venera_0123456789abcdef',
          jsonText: jsonEncode(<String, Object?>{
            'sourceKey': 'venera_import',
            'comicId': '',
          }),
        ),
        isFalse,
        reason: '未归一行（venera_ 开头）不搬',
      );
      expect(
        isMovableVeneraStagingRow(
          id: 'venera_0123456789abcdef',
          jsonText: nhJson,
        ),
        isFalse,
        reason: '即便 json 有线索，id 是 venera_ 也不在可搬口径里（T2 才归一）',
      );
      expect(
        isMovableVeneraStagingRow(id: '  ', jsonText: nhJson),
        isFalse,
      );
      expect(
        isMovableVeneraStagingRow(id: 'nhentai687575', jsonText: '不是 json'),
        isTrue,
        reason: '非 venera_ 开头的统一 id 行按「可搬」口径（json 损坏由后续解析兜底）',
      );
    });

    test('isSafeVeneraMoveDirectoryName：只接受单段目录名', () {
      expect(isSafeVeneraMoveDirectoryName('归一作品'), isTrue);
      expect(isSafeVeneraMoveDirectoryName('作品 (1)'), isTrue);
      expect(isSafeVeneraMoveDirectoryName('a/b'), isFalse);
      expect(isSafeVeneraMoveDirectoryName(r'a\b'), isFalse);
      expect(isSafeVeneraMoveDirectoryName('..'), isFalse);
      expect(isSafeVeneraMoveDirectoryName('.'), isFalse);
      expect(isSafeVeneraMoveDirectoryName(''), isFalse);
      expect(isSafeVeneraMoveDirectoryName('   '), isFalse);
      expect(
        isSafeVeneraMoveDirectoryName('x.__picakeep_partial__'),
        isFalse,
      );
      expect(isSafeVeneraMoveDirectoryName('.pk_partial_12345678'), isFalse);
      expect(isSafeVeneraMoveDirectoryName('a\u0000b'), isFalse);
    });

    test('构造：空根 / 相同根 / 嵌套根 → ArgumentError', () {
      expect(
        () => VeneraMoveEngine(stagingRoot: '', targetRoot: targetRoot),
        throwsArgumentError,
      );
      expect(
        () => VeneraMoveEngine(stagingRoot: stagingRoot, targetRoot: '  '),
        throwsArgumentError,
      );
      expect(
        () => VeneraMoveEngine(stagingRoot: stagingRoot, targetRoot: stagingRoot),
        throwsArgumentError,
      );
      expect(
        () => VeneraMoveEngine(
          stagingRoot: stagingRoot,
          targetRoot: p.join(stagingRoot, 'inner'),
        ),
        throwsArgumentError,
      );
      expect(
        () => VeneraMoveEngine(
          stagingRoot: p.join(targetRoot, 'inner'),
          targetRoot: targetRoot,
        ),
        throwsArgumentError,
      );
    });

    test('VeneraMoveProgress：fraction / currentEntryFraction / isComplete', () {
      const empty = VeneraMoveProgress(
        totalEntries: 0,
        doneEntries: 0,
        movedEntries: 0,
        skippedEntries: 0,
        failedEntries: 0,
      );
      expect(empty.fraction, 1);
      expect(empty.isComplete, isTrue);

      const half = VeneraMoveProgress(
        totalEntries: 4,
        doneEntries: 2,
        movedEntries: 1,
        skippedEntries: 1,
        failedEntries: 0,
      );
      expect(half.fraction, 0.5);
      expect(half.isComplete, isFalse);
      expect(half.currentEntryFraction, 0);

      const byBytes = VeneraMoveProgress(
        totalEntries: 2,
        doneEntries: 0,
        movedEntries: 0,
        skippedEntries: 0,
        failedEntries: 0,
        totalBytes: 100,
        doneBytes: 40,
      );
      expect(byBytes.currentEntryFraction, 0.4);

      const byFiles = VeneraMoveProgress(
        totalEntries: 2,
        doneEntries: 0,
        movedEntries: 0,
        skippedEntries: 0,
        failedEntries: 0,
        totalFiles: 4,
        doneFiles: 3,
      );
      expect(byFiles.currentEntryFraction, 0.75);
    });
  });

  group('moveAll：整目录 rename 快路径', () {
    test('目录 + 行 + 标记一起搬到本应用下载根；两处 .nomedia；进度帧完整', () async {
      await writeSource('归一作品A', <String, List<int>>{
        '1.jpg': <int>[1, 2, 3],
        '第2话/1.jpg': <int>[4, 5, 6, 7],
        '第2话/2.jpg': <int>[8],
      });
      await writeSource('归一作品B', <String, List<int>>{
        'cover.png': <int>[9, 10],
      });
      final coverage = coverageOf(<VeneraCoveredItem>[
        covered('nhentai', '687575', '归一作品A', author: '作者甲', tags: <String>['t1']),
        covered('custom_wnacg', '651234', '归一作品B'),
      ]);
      final build = await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverage,
      );
      expect(build.normalized, 2);

      final jsId = unifiedDownloadIdFor('custom_js_wnacg', '651234')!;
      final beforeRows = readRows(stagingRoot);
      expect(beforeRows.map((r) => r['id']), <String>['nhentai687575', jsId]);
      expect(readMarks(stagingRoot), hasLength(2));

      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      final frames = <VeneraMoveProgress>[];
      final result = await engine.moveAll(onProgress: frames.add);

      expect(result.moved, 2);
      expect(result.skipped, 0);
      expect(result.failed, 0);
      expect(result.stopped, isFalse);
      expect(result.totalEntries, 2);
      expect(result.entries.every((e) => e.moved && e.viaRename), isTrue);
      expect(result.warnings, isEmpty);
      expect(result.remainingIds, isEmpty);

      // 进度：0/total 起，total/total 终。
      expect(frames, isNotEmpty);
      expect(frames.first.doneEntries, 0);
      expect(frames.first.totalEntries, 2);
      expect(frames.last.doneEntries, 2);
      expect(frames.last.totalEntries, 2);
      expect(frames.last.movedEntries, 2);
      expect(frames.last.isComplete, isTrue);

      // 源目录没了、目标目录在且内容一致。
      for (final name in <String>['归一作品A', '归一作品B']) {
        expect(await Directory(p.join(stagingRoot, name)).exists(), isFalse);
        expect(await Directory(p.join(targetRoot, name)).exists(), isTrue);
      }
      expect(
        await File(p.join(targetRoot, '归一作品A', '第2话', '2.jpg'))
            .readAsBytes(),
        <int>[8],
      );
      expect(
        await File(p.join(targetRoot, '归一作品A', '第2话', '1.jpg'))
            .readAsBytes(),
        <int>[4, 5, 6, 7],
      );

      // 暂存行 + 标记都没了。
      expect(readRows(stagingRoot), isEmpty);
      expect(readMarks(stagingRoot), isEmpty);

      // 目标行与源行逐列一致（id/title/subtitle/time/size/directory/json）。
      final after = readRows(targetRoot);
      expect(after, hasLength(2));
      for (final row in after) {
        final before = beforeRows.firstWhere((r) => r['id'] == row['id']);
        for (final key in <String>[
          'id',
          'title',
          'subtitle',
          'time',
          'directory',
          'size',
          'json',
        ]) {
          expect(row[key], before[key], reason: '$key 应原样保留');
        }
      }
      final aRow = after.firstWhere((r) => r['id'] == 'nhentai687575');
      expect(aRow['directory'], '归一作品A');
      final parsed = CustomDownloadedItem.fromJson(
        jsonDecode(aRow['json']! as String) as Map<String, dynamic>,
      );
      expect(parsed.id, 'nhentai687575');
      expect(parsed.sourceKey, 'nhentai');
      expect(parsed.comicId, '687575');
      expect(parsed.tags, <String>['t1']);
      expect(parsed.subTitle, '作者甲');

      // 两处根都有 .nomedia。
      expect(File(p.join(targetRoot, '.nomedia')).existsSync(), isTrue);
      expect(File(p.join(stagingRoot, '.nomedia')).existsSync(), isTrue);
    });

    test('listMovableEntries 只读：不建目标根、不写 .nomedia', () async {
      await writeSource('作品', <String, List<int>>{
        '1.jpg': <int>[1],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '1', '作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      final entries = await engine.listMovableEntries();
      expect(entries, hasLength(1));
      expect(entries.single.id, 'nhentai1');
      expect(Directory(targetRoot).existsSync(), isFalse);
      expect(File(p.join(stagingRoot, '.nomedia')).existsSync(), isFalse);
    });

    test('moveById：只搬指定一条；重复 / 未归一 / 不存在返回 failed 原因', () async {
      await writeSource('作品甲', <String, List<int>>{
        '1.jpg': <int>[1],
      });
      await writeSource('作品乙', <String, List<int>>{
        '1.jpg': <int>[2],
      });
      await writeSource('无未归', <String, List<int>>{
        '1.jpg': <int>[3],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '111', '作品甲'),
          covered('jm', '222', '作品乙'),
        ]),
      );
      final raw = readRows(stagingRoot).firstWhere(
        (r) => (r['id']! as String).startsWith('venera_'),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );

      final moved = await engine.moveById('nhentai111');
      expect(moved.moved, isTrue);
      expect(moved.viaRename, isTrue);
      expect(readRows(stagingRoot).map((r) => r['id']), contains('jm222'));
      expect(readRows(stagingRoot).map((r) => r['id']), contains(raw['id']));
      expect(readRows(targetRoot).map((r) => r['id']), <String>['nhentai111']);

      final again = await engine.moveById('nhentai111');
      expect(again.failed, isTrue);
      expect(again.reason, contains('没有这条下载记录'));

      final notNormalized = await engine.moveById(raw['id']! as String);
      expect(notNormalized.failed, isTrue);
      expect(notNormalized.reason, contains('尚未归一'));

      final empty = await engine.moveById('  ');
      expect(empty.failed, isTrue);
      expect(empty.reason, contains('id 为空'));

      final missing = await engine.moveById('nope');
      expect(missing.failed, isTrue);

      final movedSecond = await engine.moveById('jm222');
      expect(movedSecond.moved, isTrue);
      expect(
        readRows(targetRoot).map((r) => r['id']).toSet(),
        <String>{'nhentai111', 'jm222'},
      );
      await engine.moveAll();
      // 未归一那条仍然留在暂存根。
      expect(
        await Directory(p.join(stagingRoot, '无未归')).exists(),
        isTrue,
      );
      expect(readRows(stagingRoot).single['id'], raw['id']);
    });

    test('未归一 venera_ 行不搬（留给匹配）', () async {
      await writeSource('未归作品', <String, List<int>>{
        '1.jpg': <int>[1],
      });
      await writeSource('归一作品', <String, List<int>>{
        '1.jpg': <int>[2],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '222', '归一作品'),
        ]),
      );
      final rows = readRows(stagingRoot);
      final raw = rows.firstWhere((r) => r['directory'] == '未归作品');
      expect(raw['id'], startsWith('venera_'));

      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      final movable = await engine.listMovableEntries();
      expect(movable.map((e) => e.directory), <String>['归一作品']);

      final result = await engine.moveAll();
      expect(result.totalEntries, 1);
      expect(result.moved, 1);
      expect(await Directory(p.join(stagingRoot, '未归作品')).exists(), isTrue);
      expect(
        readRows(stagingRoot).map((r) => r['id']),
        contains(raw['id']),
      );
      expect(readRows(targetRoot).map((r) => r['id']), <String>['nhentai222']);
      expect(
        await Directory(p.join(targetRoot, '未归作品')).exists(),
        isFalse,
      );
    });
  });

  group('撞车（B3：跳过 + 告警）', () {
    test('目标目录已存在 → skip：源、暂存行、目标目录内容都不动', () async {
      await writeSource('撞车作品', <String, List<int>>{
        '1.jpg': <int>[1, 2, 3],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '111', '撞车作品'),
        ]),
      );
      await Directory(p.join(targetRoot, '撞车作品')).create(recursive: true);
      await File(p.join(targetRoot, '撞车作品', 'existing.jpg'))
          .writeAsBytes(<int>[9, 9]);
      final targetDb = PixivLibrary.openDownloads(targetRoot);
      try {
        targetDb.execute(
          'INSERT INTO download(id, title, subtitle, time, directory, size, json) '
          'VALUES(?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            'other1',
            '别的作品',
            '',
            1,
            '别的作品',
            0.01,
            '{"sourceKey":"nhentai","id":"other1","name":"别的作品"}',
          ],
        );
      } finally {
        targetDb.dispose();
      }

      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      final result = await engine.moveAll();
      expect(result.skipped, 1);
      expect(result.moved, 0);
      expect(result.failed, 0);
      expect(result.entries.single.skipped, isTrue);
      expect(result.skippedNames, <String>['撞车作品']);
      expect(result.entries.single.reason, contains('目标目录已存在'));
      expect(result.warnings.any((w) => w.contains('已跳过 1 条')), isTrue);

      // 源目录 / 暂存行 / 标记都在。
      expect(
        await File(p.join(stagingRoot, '撞车作品', '1.jpg')).readAsBytes(),
        <int>[1, 2, 3],
      );
      expect(readRows(stagingRoot).single['id'], 'nhentai111');
      expect(readMarks(stagingRoot), hasLength(1));

      // 目标目录原内容不动、目标库没有新增该作品行。
      expect(
        await File(p.join(targetRoot, '撞车作品', 'existing.jpg'))
            .readAsBytes(),
        <int>[9, 9],
      );
      expect(
        await File(p.join(targetRoot, '撞车作品', '1.jpg')).exists(),
        isFalse,
      );
      expect(readRows(targetRoot).map((r) => r['id']), <String>['other1']);
    });

    test('目标库已有同 id 行（无同名目录）→ skip：目标原行不动、源不动', () async {
      await writeSource('库撞作品', <String, List<int>>{
        '1.jpg': <int>[1],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('jm', '333', '库撞作品'),
        ]),
      );
      await Directory(targetRoot).create(recursive: true);
      final targetDb = PixivLibrary.openDownloads(targetRoot);
      try {
        targetDb.execute(
          'INSERT INTO download(id, title, subtitle, time, directory, size, json) '
          'VALUES(?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            'jm333',
            '已有记录',
            '',
            12345,
            '旧目录名',
            1.5,
            '{"sourceKey":"jm","id":"jm333","name":"已有记录","comicId":"333"}',
          ],
        );
      } finally {
        targetDb.dispose();
      }
      final targetBefore = readRows(targetRoot);

      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      final result = await engine.moveAll();
      expect(result.skipped, 1);
      expect(result.entries.single.reason, contains('本应用下载库已有同作品'));
      expect(result.warnings.any((w) => w.contains('已跳过 1 条')), isTrue);

      expect(
        await Directory(p.join(stagingRoot, '库撞作品')).exists(),
        isTrue,
      );
      expect(readRows(stagingRoot).single['id'], 'jm333');
      expect(readMarks(stagingRoot), hasLength(1));
      expect(readRows(targetRoot), targetBefore);
      expect(
        await Directory(p.join(targetRoot, '库撞作品')).exists(),
        isFalse,
      );
    });
  });

  group('copy 路径（rename 不可用）', () {
    test('复用 runFastCopy：复制 + 独立校验 + 删源 + 删暂存行；无 partial 残留', () async {
      await writeSource(
        '复制作品',
        <String, List<int>>{
          '1.jpg': <int>[1, 2, 3],
          'sub/2.jpg': <int>[4, 5, 6, 7],
          'sub/深/3.jpg': <int>[8, 9],
        },
        emptyDirs: <String>['空目录'],
      );
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('jm', '350234', '复制作品'),
        ]),
      );
      final beforeRows = readRows(stagingRoot);
      final beforeCopyCalls = debugFastCopyInvocationCount;
      var renameAttempts = 0;

      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        hooks: VeneraMoveHooks(
          beforeStep: (step, path) async {
            if (step == VeneraMoveSteps.beforeRename) {
              renameAttempts++;
              throw FileSystemException('模拟 rename 不可用（跨卷）', path);
            }
          },
        ),
      );
      final result = await engine.moveAll();
      expect(renameAttempts, 1);
      expect(result.moved, 1);
      expect(result.failed, 0);
      expect(result.entries.single.viaRename, isFalse);
      expect(
        debugFastCopyInvocationCount,
        greaterThan(beforeCopyCalls),
        reason: 'copy 路径必须复用 runFastCopy 内核，而不是自己重写复制',
      );

      expect(await Directory(p.join(targetRoot, '复制作品')).exists(), isTrue);
      expect(
        await File(p.join(targetRoot, '复制作品', 'sub', '深', '3.jpg'))
            .readAsBytes(),
        <int>[8, 9],
      );
      expect(
        await File(p.join(targetRoot, '复制作品', 'sub', '2.jpg'))
            .readAsBytes(),
        <int>[4, 5, 6, 7],
      );
      expect(
        await Directory(p.join(targetRoot, '复制作品', '空目录')).exists(),
        isTrue,
      );
      expect(await Directory(p.join(stagingRoot, '复制作品')).exists(), isFalse);
      expect(
        listNames(targetRoot).where(isMigrationPartialName),
        isEmpty,
        reason: 'partial 暂存目录不应残留',
      );
      expect(readRows(stagingRoot), isEmpty);
      expect(readMarks(stagingRoot), isEmpty);
      final after = readRows(targetRoot);
      expect(after.single['id'], 'jm350234');
      expect(after.single['json'], beforeRows.single['json']);
      expect(File(p.join(targetRoot, '.nomedia')).existsSync(), isTrue);
    });

    test('复制后（校验/发布前）失败 → 清 partial、保留源与暂存行、不写目标行', () async {
      await writeSource('复制失败作品', <String, List<int>>{
        '1.jpg': <int>[1, 2, 3],
        'sub/2.jpg': <int>[4],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '444', '复制失败作品'),
        ]),
      );

      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        hooks: VeneraMoveHooks(
          beforeStep: (step, path) async {
            if (step == VeneraMoveSteps.beforeRename) {
              throw FileSystemException('模拟 rename 不可用', path);
            }
            if (step == VeneraMoveSteps.afterCopy) {
              throw StateError('模拟复制校验失败');
            }
          },
        ),
      );
      final result = await engine.moveAll();
      expect(result.failed, 1);
      expect(result.moved, 0);
      expect(result.skipped, 0);
      expect(result.failures.single.reason, contains('复制失败'));
      expect(result.failures.single.reason, contains('模拟复制校验失败'));

      // 源完整、暂存行 + 标记还在。
      expect(
        await File(p.join(stagingRoot, '复制失败作品', 'sub', '2.jpg'))
            .readAsBytes(),
        <int>[4],
      );
      expect(readRows(stagingRoot).single['id'], 'nhentai444');
      expect(readMarks(stagingRoot), hasLength(1));

      // 目标无作品目录、无 partial 残留、无行。
      expect(
        await Directory(p.join(targetRoot, '复制失败作品')).exists(),
        isFalse,
      );
      expect(listNames(targetRoot).where(isMigrationPartialName), isEmpty);
      expect(readRows(targetRoot), isEmpty);

      // 去掉注入后重跑：正常搬完（幂等重试）。
      final retry = await VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      ).moveAll();
      expect(retry.moved, 1);
      expect(readRows(targetRoot).single['id'], 'nhentai444');
    });

    test('写目标行失败（copy 路径）→ 删已发布目标目录、保留源与暂存行', () async {
      await writeSource('写行失败作品', <String, List<int>>{
        '1.jpg': <int>[1],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '555', '写行失败作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        hooks: VeneraMoveHooks(
          beforeStep: (step, path) async {
            if (step == VeneraMoveSteps.beforeRename) {
              throw FileSystemException('模拟 rename 不可用', path);
            }
            if (step == VeneraMoveSteps.beforeWriteRow) {
              throw StateError('模拟写库失败');
            }
          },
        ),
      );
      final result = await engine.moveAll();
      expect(result.failed, 1);
      expect(result.failures.single.reason, contains('写入本应用下载库失败'));

      expect(
        await File(p.join(stagingRoot, '写行失败作品', '1.jpg')).readAsBytes(),
        <int>[1],
      );
      expect(readRows(stagingRoot).single['id'], 'nhentai555');
      expect(readMarks(stagingRoot), hasLength(1));
      expect(
        await Directory(p.join(targetRoot, '写行失败作品')).exists(),
        isFalse,
      );
      expect(listNames(targetRoot).where(isMigrationPartialName), isEmpty);
      expect(readRows(targetRoot), isEmpty);
    });

    test('删源失败（copy 路径）→ 仍算搬成功 + warning；重跑不再搬（暂存行已删）', () async {
      await writeSource('删源失败作品', <String, List<int>>{
        '1.jpg': <int>[1, 2],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '666', '删源失败作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        hooks: VeneraMoveHooks(
          beforeStep: (step, path) async {
            if (step == VeneraMoveSteps.beforeRename) {
              throw FileSystemException('模拟 rename 不可用', path);
            }
            if (step == VeneraMoveSteps.beforeDeleteSource) {
              throw FileSystemException('模拟源目录被占用', path);
            }
          },
        ),
      );
      final result = await engine.moveAll();
      expect(result.moved, 1);
      expect(result.failed, 0);
      expect(result.warnings.any((w) => w.contains('源目录未能完全删除')), isTrue);

      // 目标完整 + 行在；暂存行 / 标记已删；源目录还在（待手动清理）。
      expect(
        await File(p.join(targetRoot, '删源失败作品', '1.jpg')).readAsBytes(),
        <int>[1, 2],
      );
      expect(readRows(targetRoot).single['id'], 'nhentai666');
      expect(readRows(stagingRoot), isEmpty);
      expect(await Directory(p.join(stagingRoot, '删源失败作品')).exists(), isTrue);

      // 重跑：暂存行没了 → 不再搬（不会重复 / 撞车告警）。
      final again = await VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      ).moveAll();
      expect(again.totalEntries, 0);
      expect(again.moved, 0);
      expect(readRows(targetRoot).single['id'], 'nhentai666');
    });
  });

  group('失败回滚（rename 路径）', () {
    test('写目标行失败 → 目标 rename 回源、目标无残留、暂存行/标记都在', () async {
      await writeSource('写行回滚作品', <String, List<int>>{
        '1.jpg': <int>[1, 2, 3],
        'sub/2.jpg': <int>[4],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '777', '写行回滚作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        hooks: VeneraMoveHooks(
          beforeStep: (step, path) async {
            if (step == VeneraMoveSteps.beforeWriteRow) {
              throw StateError('模拟写库失败');
            }
          },
        ),
      );
      final result = await engine.moveAll();
      expect(result.failed, 1);
      expect(result.entries.single.viaRename, isTrue);
      expect(result.failures.single.reason, contains('写入本应用下载库失败'));

      // 源回来了（rename 回滚）、目标目录没了、目标行没写。
      expect(
        await File(p.join(stagingRoot, '写行回滚作品', 'sub', '2.jpg'))
            .readAsBytes(),
        <int>[4],
      );
      expect(
        await Directory(p.join(targetRoot, '写行回滚作品')).exists(),
        isFalse,
      );
      expect(readRows(targetRoot), isEmpty);
      expect(readRows(stagingRoot).single['id'], 'nhentai777');
      expect(readMarks(stagingRoot), hasLength(1));

      // 去掉注入重跑成功。
      final retry = await VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      ).moveAll();
      expect(retry.moved, 1);
      expect(readRows(targetRoot).single['id'], 'nhentai777');
      expect(await Directory(p.join(stagingRoot, '写行回滚作品')).exists(), isFalse);
    });

    test('afterWriteRow 失败 → 删刚写入的目标行并回滚文件', () async {
      await writeSource('写后回滚作品', <String, List<int>>{
        '1.jpg': <int>[5],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '778', '写后回滚作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        hooks: VeneraMoveHooks(
          beforeStep: (step, path) async {
            if (step == VeneraMoveSteps.afterWriteRow) {
              throw StateError('模拟写行后异常');
            }
          },
        ),
      );
      final result = await engine.moveAll();
      expect(result.failed, 1);
      expect(readRows(targetRoot), isEmpty, reason: '刚写的目标行必须回滚');
      expect(
        await Directory(p.join(targetRoot, '写后回滚作品')).exists(),
        isFalse,
      );
      expect(
        await File(p.join(stagingRoot, '写后回滚作品', '1.jpg')).readAsBytes(),
        <int>[5],
      );
      expect(readRows(stagingRoot).single['id'], 'nhentai778');
      expect(readMarks(stagingRoot), hasLength(1));
    });

    test('删暂存行失败 → 回滚目标行与目标目录、源与暂存行/标记保持原样', () async {
      await writeSource('删行回滚作品', <String, List<int>>{
        '1.jpg': <int>[6],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '779', '删行回滚作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        hooks: VeneraMoveHooks(
          beforeStep: (step, path) async {
            if (step == VeneraMoveSteps.beforeDeleteStagingRow) {
              throw StateError('模拟删暂存行失败');
            }
          },
        ),
      );
      final result = await engine.moveAll();
      expect(result.failed, 1);
      expect(result.failures.single.reason, contains('删除 venera 暂存记录失败'));

      expect(readRows(targetRoot), isEmpty);
      expect(
        await Directory(p.join(targetRoot, '删行回滚作品')).exists(),
        isFalse,
      );
      expect(
        await File(p.join(stagingRoot, '删行回滚作品', '1.jpg')).readAsBytes(),
        <int>[6],
      );
      expect(readRows(stagingRoot).single['id'], 'nhentai779');
      expect(readMarks(stagingRoot), hasLength(1));

      // 重跑成功。
      final retry = await VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      ).moveAll();
      expect(retry.moved, 1);
    });
  });

  group('取消与幂等', () {
    test('取消：条目边界停、已搬保留、未搬留源、remainingIds 正确、可续跑', () async {
      await writeSource('A作品', <String, List<int>>{
        '1.jpg': <int>[1],
      });
      await writeSource('B作品', <String, List<int>>{
        '1.jpg': <int>[2],
      });
      await writeSource('C作品', <String, List<int>>{
        '1.jpg': <int>[3],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '11', 'A作品'),
          covered('nhentai', '22', 'B作品'),
          covered('nhentai', '33', 'C作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      var stopCalls = 0;
      final frames = <VeneraMoveProgress>[];
      final result = await engine.moveAll(
        onProgress: frames.add,
        shouldStop: () => stopCalls++ >= 1,
      );

      expect(result.stopped, isTrue);
      expect(result.totalEntries, 3);
      expect(result.moved, 1);
      expect(result.entries, hasLength(1));
      expect(result.entries.single.name, 'A作品');
      expect(result.remainingIds, <String>['nhentai22', 'nhentai33']);
      expect(frames.last.doneEntries, 1);
      expect(frames.last.totalEntries, 3);
      expect(frames.last.movedEntries, 1);

      // 已搬的保留；未搬的源 + 暂存行还在。
      expect(await Directory(p.join(targetRoot, 'A作品')).exists(), isTrue);
      expect(readRows(targetRoot).map((r) => r['id']), <String>['nhentai11']);
      expect(await Directory(p.join(stagingRoot, 'B作品')).exists(), isTrue);
      expect(await Directory(p.join(stagingRoot, 'C作品')).exists(), isTrue);
      expect(
        readRows(stagingRoot).map((r) => r['id']).toSet(),
        <String>{'nhentai22', 'nhentai33'},
      );

      // 续跑：不取消再跑一次 → 剩下两条搬完。
      final again = await VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      ).moveAll();
      expect(again.totalEntries, 2);
      expect(again.moved, 2);
      expect(readRows(stagingRoot), isEmpty);
      expect(
        readRows(targetRoot).map((r) => r['id']).toSet(),
        <String>{'nhentai11', 'nhentai22', 'nhentai33'},
      );
    });

    test('幂等：全部搬完后再跑一次 → 空清单，不重复动作、不改目标', () async {
      await writeSource('幂等作品', <String, List<int>>{
        '1.jpg': <int>[1, 2],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '999', '幂等作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      final first = await engine.moveAll();
      expect(first.moved, 1);
      final targetRowsBefore = readRows(targetRoot);
      final targetNamesBefore = listNames(targetRoot);

      final second = await engine.moveAll();
      expect(second.totalEntries, 0);
      expect(second.moved, 0);
      expect(second.skipped, 0);
      expect(second.failed, 0);
      expect(second.entries, isEmpty);
      expect(second.stopped, isFalse);
      expect(readRows(targetRoot), targetRowsBefore);
      expect(listNames(targetRoot), targetNamesBefore);
      expect(readRows(stagingRoot), isEmpty);
    });

    test('shouldStop 一开始就是 true → 一条不搬，全部留源', () async {
      await writeSource('保留作品', <String, List<int>>{
        '1.jpg': <int>[1],
      });
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('nhentai', '1001', '保留作品'),
        ]),
      );
      final engine = VeneraMoveEngine(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      final result = await engine.moveAll(shouldStop: () => true);
      expect(result.stopped, isTrue);
      expect(result.moved, 0);
      expect(result.entries, isEmpty);
      expect(result.remainingIds, <String>['nhentai1001']);
      expect(await Directory(p.join(stagingRoot, '保留作品')).exists(), isTrue);
      expect(readRows(stagingRoot).single['id'], 'nhentai1001');
      // 预检已建好目标根（`.nomedia` / 空 `download.db`），但没有任何作品
      // 目录被搬过去、目标库没有行。
      expect(
        await Directory(p.join(targetRoot, '保留作品')).exists(),
        isFalse,
      );
      expect(readRows(targetRoot), isEmpty);
    });
  });
}
