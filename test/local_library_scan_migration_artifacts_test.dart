/// 078 §P0-3 / §P0-4：扫描器不列迁移残留；`cleaning` 阶段不读旧根。
///
/// 两种根形态必须**分开**验收：
/// - 无 `download.db`：走目录回退（`_scanDirectoryOnlyDownloadSource`），
///   过滤逻辑在这里才有意义；
/// - 有 `download.db`：走 db 驱动（`_scanDownloadSource` /
///   `_loadManagedDownloadSourceMetadata`），残留本不会列，除非历史 bug 把它
///   写进了 db —— 所以这条要专门构造"db 行指向残留名"。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')));

  late Directory workspace;
  late Directory root;
  late List<String> savedSettings;
  late String savedMode;
  late PathProviderPlatform savedPaths;
  final manager = LocalLibraryManager();
  var fixture = 0;

  setUpAll(() async {
    savedSettings = List.of(appdata.settings);
    savedMode = managedDataSourceMode;
    savedPaths = PathProviderPlatform.instance;
    workspace = await Directory.systemTemp.createTemp('pk078_scan_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
  });

  setUp(() async {
    root = await Directory(p.join(workspace.path, 'root_${fixture++}'))
        .create(recursive: true);
    appdata.settings[22] = root.path;
    appdata.settings[localLibraryShowAllDatabaseRecordsSettingIndex] = '0';
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    // 清掉上一个用例可能留下的根迁移 journal，避免守卫误伤。
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    if (journal.existsSync()) await journal.delete();
    final locations = File(p.join(App.dataPath, 'pixiv_library_locations.json'));
    if (locations.existsSync()) await locations.delete();
  });

  tearDownAll(() async {
    LocalTrashStore.instance.dispose();
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    await workspace.delete(recursive: true);
  });

  Future<void> image(String dirName) async {
    final dir = Directory(p.join(root.path, dirName));
    await dir.create(recursive: true);
    await File(p.join(dir.path, '1.jpg')).writeAsBytes([1, 2, 3]);
  }

  Future<List<String>> names() async {
    await manager.refresh();
    return (await manager.getAll()).map((item) => item.name).toList();
  }

  group('078 P0-3：无 download.db 的根（目录回退）', () {
    test('残留目录不列出，合法 .conflict_2 仍可见', () async {
      await image('正常作品');
      await image('旧残留$kDownloadMigrationPartialSuffix');
      await image('${kDownloadMigrationShortPartialPrefix}deadbeef');
      await image('旧冲突.conflict_1730000000000');
      await image('旧冲突带序号.conflict_1730000000000_2');
      await image('旧临时.pixiv_pending_123e4567-e89b-12d3-a456-426614174000');
      await image('合法名字.conflict_2');

      final result = await names();

      expect(result, contains('正常作品'));
      expect(result, contains('合法名字.conflict_2'),
          reason: '只有 13 位毫秒冲突名才算残留，不能误伤用户起的名字');
      expect(result.any((name) => name.contains(kDownloadMigrationPartialSuffix)),
          isFalse);
      expect(
          result.any((name) => name.startsWith(kDownloadMigrationShortPartialPrefix)),
          isFalse,
          reason: '超长名字用的短暂存名（.pk_partial_<hash>）同样不是作品');
      expect(result.any((name) => name.contains('.pixiv_pending_')), isFalse);
      expect(result.any((name) => name.contains('.conflict_1730000000000')),
          isFalse);
    });
  });

  group('078 P0-3：有 download.db 的根（db 驱动）', () {
    Future<void> record(String directory, {String id = 'jm1'}) async {
      final db = sqlite3.open(p.join(root.path, 'download.db'));
      try {
        db.execute(
            'CREATE TABLE IF NOT EXISTS download (id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)');
        db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)', [
          id,
          directory,
          '',
          1710000000000,
          directory,
          1.0,
          jsonEncode(<String, Object?>{
            'galleryTitle': directory,
            'link': 'https://e-hentai.org/g/1/a/',
            'pageCount': 1,
          }),
        ]);
      } finally {
        db.dispose();
      }
    }

    test('db 行指向残留名（历史 bug）→ 扫描与已下载元数据都不列出', () async {
      await image('正常作品');
      await image('旧残留$kDownloadMigrationPartialSuffix');
      await record('正常作品', id: 'jm-ok');
      await record('旧残留$kDownloadMigrationPartialSuffix', id: 'jm-bad');
      await record('${kDownloadMigrationShortPartialPrefix}cafebabe', id: 'jm-short');

      final all = await names();
      expect(all, contains('正常作品'));
      expect(all.any((name) => name.contains(kDownloadMigrationPartialSuffix)),
          isFalse);
      expect(
          all.any((name) => name.startsWith(kDownloadMigrationShortPartialPrefix)),
          isFalse);

      // `_loadManagedDownloadSourceMetadata` 是「已下载」页的入口，必须同样过滤。
      await manager.refresh();
      final managed =
          (await manager.getManagedDownloads()).map((e) => e.name).toList();
      expect(managed, contains('正常作品'));
      expect(
          managed.any((name) => name.contains(kDownloadMigrationPartialSuffix)),
          isFalse);
      expect(
          managed
              .any((name) => name.startsWith(kDownloadMigrationShortPartialPrefix)),
          isFalse);
    });
  });

  group('078 P0-4：cleaning 阶段扫描不读旧根', () {
    test('journal stage=cleaning 时旧根里的哨兵作品不出现在扫描结果里', () async {
      // 旧根 = 当前下载根（settings[22]）；放一个哨兵作品。
      await image('哨兵作品');
      final target = p.join(workspace.path, 'target_${fixture++}');
      await Directory(target).create(recursive: true);
      await File(p.join(target, '新作品', '1.jpg'))
          .create(recursive: true)
          .then((file) => file.writeAsBytes([1, 2, 3]));

      final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
      journal.parent.createSync(recursive: true);
      journal.writeAsStringSync(jsonEncode(<String, Object?>{
        'from': root.path,
        'to': target,
        'temporary': '$target.pixiv_pending_123e4567-e89b-12d3-a456-426614174000',
        'stage': 'cleaning',
        'libraryId': 'lib-1',
      }));

      final result = await names();
      expect(result, isNot(contains('哨兵作品')),
          reason: 'cleaning 阶段旧根正在被删，扫描不得再读它');
      expect(result, isNot(contains('新作品')),
          reason: 'roots 还没切到新根（P0-4 后移到 cleaned），扫描看不到它是预期');

      // journal 消失（cleaned/rebased 后）→ 恢复正常扫描。
      journal.deleteSync();
      expect(await names(), contains('哨兵作品'));
    });
  });
}
