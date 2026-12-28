/// venera 导入暂存区作为「受管下载源」接入本地库扫描的契约测试。
///
/// 覆盖：
/// - `readVeneraStagingRoot()` 的未配置 / 空白 / 去空格语义；
/// - `_buildSources`（经公开入口 `getSources()`）在暂存根配置后多出一个
///   `venera_staging` 源，并能在 `getManagedDownloads()` 里扫描到暂存作品；
/// - 未配置 / 目录不存在 / 与「本应用下载目录」重合 / 仅原应用目录模式
///   四种不应加源的场景。
///
/// 为什么走 `getSources()`：`_buildSources` 是私有方法，而 `getSources()` 是它
/// 唯一无损的公开投影（同一个扩展方法内直接 `List.from(await _buildSources())`），
/// 比通过 `rescan()` 间接观察少掉整段目录扫描的干扰。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/venera_import_marker.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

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

  // 生产代码与测试里的 fixture 都直接用 `package:sqlite3`；Windows 测试机必须
  // 把原生库指到仓库自带的 DLL，否则 `sqlite3.open` 抛 DynamicLibrary not found。
  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  final savedSettings = List<String>.of(appdata.settings);
  final savedMode = managedDataSourceMode;
  final savedPaths = PathProviderPlatform.instance;
  late Directory workspace;
  var fixture = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_venera_staging_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(
      dataPathOverride: p.join(workspace.path, 'data'),
      cachePathOverride: p.join(workspace.path, 'cache'),
    );
  });

  setUp(() async {
    // 每个用例一个独立的「本应用下载目录」，避免源列表互相影响。
    final current =
        await Directory(p.join(workspace.path, 'download_${fixture++}'))
            .create(recursive: true);
    appdata.settings[22] = current.path;
    appdata.settings[originalDownloadDirSettingIndex] = '';
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDownAll(() async {
    LocalTrashStore.instance.dispose();
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 SQLite 句柄偶尔延迟释放；残留交给系统临时目录清理。
    }
  });

  Future<List<LocalLibrarySource>> sources() =>
      LocalLibraryManager().getSources();

  group('readVeneraStagingRoot', () {
    test('未配置 / 空白 → null', () async {
      expect(await readVeneraStagingRoot(), isNull);

      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: '   ',
      });
      expect(await readVeneraStagingRoot(), isNull);
    });

    test('配置路径 → 去掉首尾空白后返回', () async {
      final root = p.join(workspace.path, 'staging_trim');
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: '  $root  ',
      });
      expect(await readVeneraStagingRoot(), root);
    });
  });

  group('_buildSources 接入 venera 暂存区', () {
    test('S1 暂存根配置且真实存在：多出 venera_staging 源并可扫描到暂存作品', () async {
      final stagingRoot = p.join(workspace.path, 'staging_s1');
      final work = Directory(p.join(stagingRoot, '暂存作品'));
      await work.create(recursive: true);
      await File(p.join(work.path, '1.jpg')).writeAsBytes(<int>[1, 2, 3]);

      // 用生产构建器造真实的 download.db：download 表 1 行 + 标记表 1 行。
      final built = await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: {},
      );
      expect(built.total, 1);
      expect(built.uncovered, 1);

      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: stagingRoot,
      });

      final stagingSources =
          (await sources()).where((source) => source.id == 'venera_staging');
      expect(stagingSources, hasLength(1));
      final source = stagingSources.single;
      expect(source.title, 'venera 导入暂存区');
      expect(source.path, stagingRoot);
      expect(source.kind, LocalLibrarySourceKind.currentDownload);
      expect(source.isManagedDownload, isTrue,
          reason: '必须复用 currentDownload 链路，列表 / 详情 / 删除才直接可用');

      // 公开的「已下载」列表是最终消费面：暂存记录必须真的被扫出来。
      final managed = await LocalLibraryManager().getManagedDownloads();
      expect(managed.map((item) => item.name), contains('暂存作品'));
    });

    test('S2 暂存根未配置：不出现暂存源，也不报错', () async {
      final result = await sources();
      expect(result.where((source) => source.id == 'venera_staging'), isEmpty);
      expect(result.any((source) => source.title == 'venera 导入暂存区'), isFalse);
    });

    test('S3 暂存根指向不存在的目录：静默跳过，不报错', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: p.join(workspace.path, 'missing_staging'),
      });

      final result = await sources();
      expect(result.where((source) => source.id == 'venera_staging'), isEmpty);
    });

    test('S4 暂存根等于本应用下载目录：不重复加源', () async {
      final currentPath = appdata.settings[22];
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: currentPath,
      });

      final result = await sources();
      expect(
        result.where((source) => p.equals(source.path, currentPath)),
        hasLength(1),
        reason: '同一目录挂两遍会让已下载列表出现重复条目',
      );
      expect(result.where((source) => source.id == 'venera_staging'), isEmpty);
    });

    test('S5 仅原应用目录模式：暂存区属于本应用侧，不出现', () async {
      final stagingRoot = p.join(workspace.path, 'staging_s5');
      await Directory(stagingRoot).create(recursive: true);
      final original = await Directory(p.join(workspace.path, 'original_s5'))
          .create(recursive: true);
      appdata.settings[originalDownloadDirSettingIndex] = original.path;
      setManagedDataSourceMode(managedDataSourceModeOriginalOnly);
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: stagingRoot,
      });

      final result = await sources();
      expect(result.where((source) => source.id == 'venera_staging'), isEmpty);
      expect(result.map((source) => source.id), contains('original_download'));
    });
  });
}
