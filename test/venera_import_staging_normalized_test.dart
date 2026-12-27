/// venera 暂存库导入时归一（89 §15.4 / §15.13 T2）的单测。
///
/// 用真实 `VeneraImportStaging.build` 落临时目录的 `download.db`，再从库里读回
/// `download` 与 `venera_import_marks` 两张表，验证：
/// - 命中线索且标题归一后完全一致 → 统一 id / sourceKey / tags / author / cover；
/// - venera 旧口径 `custom_<key>` → 统一 `custom_js_<key>` 与 jsDownloadId；
/// - 未命中 / 标题不完全一致（`(1)` 回退、` (1)` 回退）/ 未知源 → 保持 venera_；
/// - 同统一 id 冲突：第一条归一，其余不归一 + warning；
/// - 归一统计（`normalized` / `normalizationConflicts`）与幂等。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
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
  late String root;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_venera_normalize_');
    root = p.join(workspace.path, 'venera_root');
    await Directory(root).create(recursive: true);
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 SQLite 句柄偶尔延迟释放；残留交给系统临时目录清理。
    }
  });

  Future<void> makeDirs(List<String> names) async {
    for (final name in names) {
      final dir = Directory(p.join(root, name));
      await dir.create(recursive: true);
      await File(p.join(dir.path, '1.jpg')).writeAsBytes(<int>[1, 2, 3]);
    }
  }

  VeneraCoveredItem item({
    required String sourceKey,
    required String comicId,
    required String title,
    String? author,
    List<String> tags = const <String>[],
    String? coverPath,
  }) {
    return VeneraCoveredItem(
      sourceKey: sourceKey,
      comicId: comicId,
      title: title,
      author: author,
      tags: tags,
      coverPath: coverPath,
    );
  }

  /// 覆盖索引的键就是目录名归一后的结果（`_putCoverage` 的真实口径）。
  Map<String, VeneraCoveredItem> coverageOf(List<VeneraCoveredItem> items) {
    return <String, VeneraCoveredItem>{
      for (final item in items) veneraDirectoryName(item.title): item,
    };
  }

  Map<String, Map<String, dynamic>> readDownloadRows() {
    final db =
        sqlite3.open(p.join(root, 'download.db'), mode: OpenMode.readOnly);
    try {
      final rows = db.select(
        'SELECT id, title, subtitle, time, directory, size, json FROM download',
      );
      return <String, Map<String, dynamic>>{
        for (final row in rows)
          row['id'] as String: <String, dynamic>{
            'id': row['id'],
            'title': row['title'],
            'subtitle': row['subtitle'],
            'time': row['time'],
            'directory': row['directory'],
            'size': row['size'],
            'json': jsonDecode(row['json'] as String) as Map<String, dynamic>,
          },
      };
    } finally {
      db.dispose();
    }
  }

  Map<String, Map<String, dynamic>> readMarkRows() {
    final db =
        sqlite3.open(p.join(root, 'download.db'), mode: OpenMode.readOnly);
    try {
      final rows = db.select(
        'SELECT id, covered, source_key, comic_id, title '
        'FROM "${VeneraImportStaging.marksTable}"',
      );
      return <String, Map<String, dynamic>>{
        for (final row in rows)
          row['id'] as String: <String, dynamic>{
            'id': row['id'],
            'covered': row['covered'],
            'source_key': row['source_key'],
            'comic_id': row['comic_id'],
            'title': row['title'],
          },
      };
    } finally {
      db.dispose();
    }
  }

  /// 按目录名找 download 行（行按 id 存，测试里按目录定位更直观）。
  Map<String, dynamic> rowForDirectory(String directory) {
    final rows = readDownloadRows().values.where(
      (row) => row['directory'] == directory,
    );
    expect(rows, hasLength(1), reason: '目录 "$directory" 应恰好一行');
    return rows.single;
  }

  test('命中线索且标题归一后完全一致：统一 id / sourceKey / name / tags / author / cover，marks 同 id',
      () async {
    await makeDirs(<String>['归一作品']);
    final coverage = coverageOf(<VeneraCoveredItem>[
      item(
        sourceKey: 'nhentai',
        comicId: '687575',
        title: '归一作品',
        author: '作者甲',
        tags: const <String>[
          'language:chinese',
          ' artist:someone ',
          'language:chinese',
          '',
        ],
        coverPath: 'https://example.com/cover.jpg',
      ),
    ]);

    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage,
    );
    expect(result.total, 1);
    expect(result.covered, 1);
    expect(result.uncovered, 0);
    expect(result.normalized, 1);
    expect(result.normalizationConflicts, 0);
    expect(result.warnings, isEmpty);

    final downloads = readDownloadRows();
    expect(downloads.keys, <String>['nhentai687575'],
        reason: '归一后主键是统一 download id，不再有 venera_ 行');
    final row = downloads['nhentai687575']!;
    expect(row['title'], '归一作品', reason: 'title 列仍是磁盘目录名');
    expect(row['directory'], '归一作品');
    expect(row['size'], isNotNull);
    expect(row['time'], isNotNull);

    final json = row['json']! as Map<String, dynamic>;
    expect(json['id'], 'nhentai687575');
    expect(json['sourceKey'], 'nhentai');
    expect(json['sourceName'], 'nhentai');
    expect(json['comicId'], '687575');
    expect(json['name'], '归一作品');
    expect(json['subTitle'], '作者甲', reason: '作者写进 CustomDownloadedItem.subTitle');
    expect(json['tags'], <String>['language:chinese', 'artist:someone']);
    expect(json['cover'], 'https://example.com/cover.jpg');
    expect(json['downloadedEps'], isEmpty);
    expect(json['chapters'], isEmpty);

    final parsed = CustomDownloadedItem.fromJson(json);
    expect(parsed.id, 'nhentai687575');
    expect(parsed.name, '归一作品');
    expect(parsed.subTitle, '作者甲');
    expect(parsed.sourceKey, 'nhentai');
    expect(parsed.comicId, '687575');
    expect(parsed.tags, <String>['language:chinese', 'artist:someone']);
    expect(parsed.cover, 'https://example.com/cover.jpg');

    final marks = readMarkRows();
    expect(marks.keys, <String>['nhentai687575']);
    expect(marks['nhentai687575']!['covered'], 1);
    expect(marks['nhentai687575']!['source_key'], 'nhentai');
    expect(marks['nhentai687575']!['comic_id'], '687575');
    expect(marks['nhentai687575']!['title'], '归一作品');
  });

  test('venera 旧口径 custom_wnacg → 统一 JS sourceKey 与 jsDownloadId', () async {
    await makeDirs(<String>['绅士作品']);
    final coverage = coverageOf(<VeneraCoveredItem>[
      item(
        sourceKey: 'custom_wnacg',
        comicId: '651234',
        title: '绅士作品',
        // author / cover 缺省：subTitle 写空串、cover 键省略。
      ),
    ]);

    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage,
    );
    expect(result.normalized, 1);
    expect(result.normalizationConflicts, 0);

    final expectedId = _jsDownloadId('custom_js_wnacg', '651234');
    final row = rowForDirectory('绅士作品');
    expect(row['id'], expectedId);
    final json = row['json']! as Map<String, dynamic>;
    expect(json['id'], expectedId);
    expect(json['sourceKey'], 'custom_js_wnacg');
    expect(json['sourceName'], 'custom_js_wnacg');
    expect(json['comicId'], '651234');
    expect(json['subTitle'], '');
    expect(json.containsKey('cover'), isFalse, reason: 'cover 为空则省略键');
    final parsed = CustomDownloadedItem.fromJson(json);
    expect(parsed.cover, '');
    expect(parsed.comicId, '651234');

    final marks = readMarkRows();
    expect(marks.keys, <String>[expectedId]);
    expect(marks[expectedId]!['source_key'], 'custom_js_wnacg');
    expect(marks[expectedId]!['comic_id'], '651234');
  });

  test('未命中线索：保持 venera_<sha1> / venera_import / comicId 空 / tags 空', () async {
    await makeDirs(<String>['无主目录']);
    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: const <String, VeneraCoveredItem>{},
    );
    expect(result.total, 1);
    expect(result.covered, 0);
    expect(result.uncovered, 1);
    expect(result.normalized, 0);
    expect(result.normalizationConflicts, 0);

    final rawId = VeneraImportStaging.workIdForDirectory('无主目录');
    final downloads = readDownloadRows();
    expect(downloads.keys, <String>[rawId]);
    final json = downloads[rawId]!['json']! as Map<String, dynamic>;
    expect(json['id'], rawId);
    expect(json['sourceKey'], 'venera_import');
    expect(json['sourceName'], 'Venera 导入');
    expect(json['comicId'], '');
    expect(json['name'], '无主目录');
    expect(json['subTitle'], '');
    expect(json['tags'], isEmpty);
    expect(json.containsKey('cover'), isFalse);

    final marks = readMarkRows();
    expect(marks[rawId]!['covered'], 0);
    expect(marks[rawId]!['source_key'], isNull);
    expect(marks[rawId]!['comic_id'], isNull);
    expect(marks[rawId]!['title'], '无主目录');
  });

  test('(1) / ` (1)` 后缀回退命中只当线索：不归一，保留 venera_ 与旧口径 marks 线索',
      () async {
    await makeDirs(<String>['作品甲', '作品甲(1)', '作品甲 (1)']);
    final hint = item(
      sourceKey: 'jm',
      comicId: '350234',
      title: '作品甲',
      author: '作者甲',
      tags: const <String>['标签A'],
      coverPath: 'https://example.com/c.jpg',
    );
    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverageOf(<VeneraCoveredItem>[hint]),
    );
    // 三条都命中线索（精确 1 + 后缀回退 2），但只有精确目录名归一出统一 id。
    expect(result.total, 3);
    expect(result.covered, 3);
    expect(result.uncovered, 0);
    expect(result.normalized, 1);
    expect(result.normalizationConflicts, 0);
    expect(result.warnings, isEmpty);

    // 精确命中的目录：归一。
    final normalized = rowForDirectory('作品甲');
    expect(normalized['id'], 'jm350234');
    expect((normalized['json']! as Map<String, dynamic>)['sourceKey'], 'jm');

    for (final suffixDir in <String>['作品甲(1)', '作品甲 (1)']) {
      final rawId = VeneraImportStaging.workIdForDirectory(suffixDir);
      final row = rowForDirectory(suffixDir);
      expect(row['id'], rawId, reason: '"$suffixDir" 标题不完全一致，不归一');
      final json = row['json']! as Map<String, dynamic>;
      expect(json['id'], rawId);
      expect(json['sourceKey'], 'venera_import');
      expect(json['comicId'], '');
      expect(json['tags'], isEmpty, reason: '未归一行不写收藏 tags');
      expect(json['subTitle'], '');
      final marks = readMarkRows();
      expect(marks[rawId]!['covered'], 1, reason: '回退命中仍算「覆盖」线索');
      expect(marks[rawId]!['source_key'], 'jm');
      expect(marks[rawId]!['comic_id'], '350234');
      expect(marks[rawId]!['title'], suffixDir);
    }
  });

  test('(2) 后缀但 base 目录不存在（下载失败自动跳号，唯一一份）→ 视为完全一致，可归一',
      () async {
    await makeDirs(<String>['作品乙(2)']);
    final hint = item(
      sourceKey: 'jm',
      comicId: '350235',
      title: '作品乙',
      author: '作者乙',
      tags: const <String>['标签B'],
      coverPath: 'https://example.com/b.jpg',
    );
    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverageOf(<VeneraCoveredItem>[hint]),
    );
    expect(result.total, 1);
    expect(result.covered, 1);
    expect(result.normalized, 1,
        reason: 'base 目录不存在 → 是唯一跳号（不是重名两份）→ 当完全一致可归一');

    final row = rowForDirectory('作品乙(2)');
    expect(row['id'], 'jm350235');
    final json = row['json']! as Map<String, dynamic>;
    expect(json['sourceKey'], 'jm');
    expect(json['comicId'], '350235');
    expect(json['tags'], contains('标签B'));
  });

  test('同统一 id 冲突：第一条归一，其余不归一 + 记 warning', () async {
    await makeDirs(<String>['A作品', 'B作品']);
    // 两条不同标题的线索（不同目录名）指向同一个 jm 350234：都命中且标题一致。
    final coverage = coverageOf(<VeneraCoveredItem>[
      item(sourceKey: 'jm', comicId: '350234', title: 'A作品'),
      item(sourceKey: 'jm', comicId: '350234', title: 'B作品', tags: const <String>['标签B']),
    ]);

    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage,
    );
    expect(result.total, 2);
    expect(result.covered, 2);
    expect(result.normalized, 1, reason: '第一条（目录名排序 A 在前）归一');
    expect(result.normalizationConflicts, 1, reason: 'B 统一 id 与 A 冲突');
    expect(result.warnings, hasLength(1));
    expect(result.warnings.single, contains('冲突'));
    expect(result.warnings.single, contains('B作品'));
    expect(result.warnings.single, contains('A作品'));
    expect(result.warnings.single, contains('jm350234'));

    final downloads = readDownloadRows();
    final rowA = rowForDirectory('A作品');
    expect(rowA['id'], 'jm350234');
    expect((rowA['json']! as Map<String, dynamic>)['sourceKey'], 'jm');

    final rawB = VeneraImportStaging.workIdForDirectory('B作品');
    final rowB = rowForDirectory('B作品');
    expect(rowB['id'], rawB);
    final jsonB = rowB['json']! as Map<String, dynamic>;
    expect(jsonB['sourceKey'], 'venera_import');
    expect(jsonB['comicId'], '');
    expect(jsonB['tags'], isEmpty);
    expect(downloads.containsKey(rawB), isTrue);
    expect(downloads.containsKey('jm350234'), isTrue);

    final marks = readMarkRows();
    expect(marks.keys.toSet(), <String>{'jm350234', rawB});
    expect(marks[rawB]!['covered'], 1);
    expect(marks[rawB]!['source_key'], 'jm',
        reason: '不归一只放弃统一 id，旧口径线索仍写 marks 供后续匹配');
    expect(marks[rawB]!['comic_id'], '350234');
  });

  test('未知源（本应用无原生下载实现）命中也不归一：保留 venera_ 与旧线索', () async {
    await makeDirs(<String>['未实现源作品']);
    final coverage = coverageOf(<VeneraCoveredItem>[
      item(
        sourceKey: 'hitomi',
        comicId: '999',
        title: '未实现源作品',
        tags: const <String>['标签'],
        coverPath: 'https://example.com/c.jpg',
      ),
    ]);

    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage,
    );
    expect(result.covered, 1);
    expect(result.normalized, 0);
    expect(result.normalizationConflicts, 0);
    expect(result.warnings, isEmpty);

    final rawId = VeneraImportStaging.workIdForDirectory('未实现源作品');
    final row = rowForDirectory('未实现源作品');
    expect(row['id'], rawId);
    final json = row['json']! as Map<String, dynamic>;
    expect(json['sourceKey'], 'venera_import');
    expect(json['comicId'], '');
    expect(json['tags'], isEmpty);
    final marks = readMarkRows();
    expect(marks[rawId]!['covered'], 1);
    expect(marks[rawId]!['source_key'], 'hitomi');
    expect(marks[rawId]!['comic_id'], '999');
  });

  test('归一行的 name：hit.title 非空用 hit.title，空标题回退目录名；归一标题比较用 veneraDirectoryName',
      () async {
    // '作品?名' 落盘成 '作品 名'（? 替换成空格）；归一后两边都是 '作品 名' → 一致。
    await makeDirs(<String>['作品 名', 'untitled']);
    final coverage = <String, VeneraCoveredItem>{
      veneraDirectoryName('作品?名'): item(
        sourceKey: 'jm',
        comicId: '100',
        title: '作品?名',
      ),
      veneraDirectoryName(''): item(
        sourceKey: 'jm',
        comicId: '101',
        title: '',
      ),
    };

    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage,
    );
    expect(result.normalized, 2);
    expect(result.warnings, isEmpty);

    final row1 = rowForDirectory('作品 名');
    expect(row1['id'], 'jm100');
    expect(row1['title'], '作品 名', reason: 'title 列仍是磁盘目录名');
    expect((row1['json']! as Map<String, dynamic>)['name'], '作品?名',
        reason: 'name 用 hit.title 原值（非空）');

    final row2 = rowForDirectory('untitled');
    expect(row2['id'], 'jm101');
    expect((row2['json']! as Map<String, dynamic>)['name'], 'untitled',
        reason: 'hit.title 为空 → name 回退目录名');
  });

  test('重复构建幂等：归一结果不漂移、不新增行、不产生冲突告警', () async {
    await makeDirs(<String>['归一作品', '无主目录']);
    final coverage = coverageOf(<VeneraCoveredItem>[
      item(
        sourceKey: 'ehentai',
        comicId: 'https://e-hentai.org/g/1234567/abcdef1234/',
        title: '归一作品',
        author: '作者甲',
        tags: const <String>['标签1'],
        coverPath: 'https://example.com/cover.jpg',
      ),
    ]);

    final first = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage,
    );
    expect(first.normalized, 1);
    final before = readDownloadRows();

    final second = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage,
    );
    expect(second.normalized, 1);
    expect(second.normalizationConflicts, 0);
    expect(second.warnings, isEmpty);
    final after = readDownloadRows();
    expect(after.keys.toSet(), before.keys.toSet());
    expect(after.keys.toSet(), <String>{
      '1234567-abcdef1234',
      VeneraImportStaging.workIdForDirectory('无主目录'),
    });
    expect(
      (after['1234567-abcdef1234']!['json']! as Map<String, dynamic>)['sourceKey'],
      'ehentai',
    );
  });

  test('重导旧库：旧 venera_ 行 / marks 被统一行替换；线索消失时旧统一行也被替换', () async {
    await makeDirs(<String>['重导作品']);
    final legacyId = VeneraImportStaging.workIdForDirectory('重导作品');

    // 旧版本（或未带线索）先写入 venera_ 行与 marks。
    await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: const <String, VeneraCoveredItem>{},
    );
    expect(readDownloadRows().keys, <String>[legacyId]);
    expect(readMarkRows().keys, <String>[legacyId]);

    // 带线索重导：统一行替换旧 venera_ 行（不保留旧 alias）。
    final coverage = coverageOf(<VeneraCoveredItem>[
      item(sourceKey: 'nhentai', comicId: '687575', title: '重导作品'),
    ]);
    final normalized = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage,
    );
    expect(normalized.normalized, 1);
    expect(readDownloadRows().keys, <String>['nhentai687575']);
    expect(readMarkRows().keys, <String>['nhentai687575']);

    // 线索消失（换数据包 / 不再命中）重导：回到 venera_ 行，旧统一行不残留。
    final back = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: const <String, VeneraCoveredItem>{},
    );
    expect(back.normalized, 0);
    expect(readDownloadRows().keys, <String>[legacyId]);
    expect(readMarkRows().keys, <String>[legacyId]);
  });
}
