/// venera 暂存库写入收藏标签（89 §14.19）。
///
/// 真机症状：venera 导入 NH 的已下载条目本地详情页没有标签（收藏页条目有）。
/// 根因是 `VeneraImportStaging._downloadJson` 把 `tags` 固定写成空列表；命中
/// 覆盖项（`VeneraCoveredItem.tags`，来自收藏夹条目）其实有标签。
///
/// 这里用真实 `build()` 落一个 `download.db`，再从库里读回 json 验证：
/// - 命中覆盖项的目录：json 的 `tags` = 命中收藏标签（去空白/空项/去重）；
/// - 未覆盖目录：仍是空列表；
/// - 重复构建幂等，标签不会丢。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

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
    workspace = await Directory.systemTemp.createTemp('pk_venera_staging_tags_');
    root = p.join(workspace.path, 'venera_root');
    await Directory(p.join(root, '标签作品')).create(recursive: true);
    await File(p.join(root, '标签作品', '1.jpg')).writeAsBytes(<int>[1, 2, 3]);
    await Directory(p.join(root, '未覆盖作品')).create(recursive: true);
    await File(p.join(root, '未覆盖作品', '1.jpg')).writeAsBytes(<int>[4, 5]);
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 SQLite 句柄偶尔延迟释放；残留交给系统临时目录清理。
    }
  });

  /// 目录名 → 覆盖项；标题必须与目录名一致（暂存库用目录名查覆盖索引）。
  Map<String, VeneraCoveredItem> coverage() => <String, VeneraCoveredItem>{
        veneraDirectoryName('标签作品'): const VeneraCoveredItem(
          sourceKey: 'nhentai',
          comicId: '687575',
          title: '标签作品',
          tags: <String>[
            'language:chinese',
            ' artist:someone ',
            'language:chinese', // 重复项应被去重
            '', // 空项应被过滤
          ],
        ),
      };

  Map<String, Map<String, dynamic>> readRows() {
    final db = sqlite3.open(
      p.join(root, 'download.db'),
      mode: OpenMode.readOnly,
    );
    try {
      final rows = db.select('SELECT title, json FROM download');
      return <String, Map<String, dynamic>>{
        for (final row in rows)
          row['title'] as String:
              jsonDecode(row['json'] as String) as Map<String, dynamic>,
      };
    } finally {
      db.dispose();
    }
  }

  test('命中覆盖项：下载行 json 写入清洗后的收藏标签，可被 CustomDownloadedItem 读回',
      () async {
    final result = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage(),
    );
    expect(result.total, 2);
    expect(result.covered, 1);
    expect(result.uncovered, 1);

    final rows = readRows();
    final hitJson = rows['标签作品']!;
    expect(
      hitJson['tags'],
      <String>['language:chinese', 'artist:someone'],
      reason: '命中覆盖项的标签必须写入下载行 json（去空白、空项、重复项）',
    );
    expect(hitJson['id'], 'nhentai687575',
        reason: '89 §15 T2：标题完全一致命中 → 统一 download id');
    expect(hitJson['sourceKey'], 'nhentai');
    expect(hitJson['comicId'], '687575');

    final item = CustomDownloadedItem.fromJson(hitJson);
    expect(item.id, 'nhentai687575');
    expect(item.tags, <String>['language:chinese', 'artist:someone']);
    expect(item.sourceKey, 'nhentai');
    expect(item.comicId, '687575');
  });

  test('未覆盖目录：tags 仍为空列表', () async {
    await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: coverage(),
    );
    final rows = readRows();
    expect(
      rows['未覆盖作品']!['id'],
      VeneraImportStaging.workIdForDirectory('未覆盖作品'),
      reason: '未覆盖目录仍按旧口径 venera_<sha1> 登记',
    );
    expect(rows['未覆盖作品']!['tags'], isEmpty);
    expect(rows['未覆盖作品']!['sourceKey'], 'venera_import');
  });

  test('重复构建幂等：标签不丢失也不残留旧值', () async {
    await VeneraImportStaging.build(rootPath: root, coverageIndex: coverage());
    await VeneraImportStaging.build(rootPath: root, coverageIndex: coverage());
    final rows = readRows();
    expect(rows['标签作品']!['tags'], <String>[
      'language:chinese',
      'artist:someone',
    ]);
    expect(rows['未覆盖作品']!['tags'], isEmpty);
  });
}
