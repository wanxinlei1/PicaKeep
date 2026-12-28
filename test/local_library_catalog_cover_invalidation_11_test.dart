import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

class _CatalogPaths extends PathProviderPlatform {
  _CatalogPaths(this.support, this.cache);

  final String support;
  final String cache;

  @override
  Future<String?> getApplicationSupportPath() async => support;

  @override
  Future<String?> getApplicationCachePath() async => cache;
}

/// 仅阻塞指定旧根的数据库读取，目录解析和封面加载仍走生产实现。
final class _CatalogReadGate extends IOOverrides {
  _CatalogReadGate(this.databasePath);

  final String databasePath;
  final entered = Completer<void>();
  final released = Completer<void>();

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.equals(path, databasePath) ? _GatedCatalogFile(file, this) : file;
  }
}

final class _GatedCatalogFile implements File {
  _GatedCatalogFile(this.file, this.gate);

  final File file;
  final _CatalogReadGate gate;

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<Uint8List> readAsBytes() async {
    final bytes = await file.readAsBytes();
    if (!gate.entered.isCompleted) gate.entered.complete();
    await gate.released.future;
    return bytes;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('未预期的数据库文件调用：${invocation.memberName}');
}

Future<List<int>> _seedJm(String downloads, String number, int red) async {
  final id = 'jm$number';
  final dir = await Directory(p.join(downloads, id)).create(recursive: true);
  final image = img.Image(width: 3, height: 4)
    ..clear(img.ColorRgba8(red, 40, 80, 255));
  final bytes = img.encodePng(image);
  await File(p.join(dir.path, 'cover.png')).writeAsBytes(bytes);
  final db = sqlite3.open(p.join(downloads, 'download.db'));
  try {
    db.execute('CREATE TABLE IF NOT EXISTS download(id TEXT PRIMARY KEY,title TEXT,'
        'subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
    db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
      id, id, 'Fixture', 1710000000000, id, 1.0,
      jsonEncode({
        'comicId': number,
        'name': id,
        'downloadedChapters': [0],
        'epNames': ['第一章'],
      }),
    ]);
  } finally {
    db.dispose();
  }
  return bytes;
}

String _localId(String number) => 'local_download::current_download::jm$number';

Future<ImageProvider<Object>?> _resolve(String number) => resolveWorkCover(
      candidates: [_localId(number)],
      exactLocalId: _localId(number),
      headersBuilder: (_) => null,
    );

Future<List<int>> _bytesOf(ImageProvider<Object>? provider) async {
  expect(provider, isNotNull);
  final result = await loadWorkCoverProvider(provider);
  return result.stream.expand((chunk) => chunk).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final paths = PathProviderPlatform.instance;
  final settings = List<String>.of(appdata.settings);
  final mode = managedDataSourceMode;
  final quota = ImageDiskQuota.overrideForTesting;
  late Directory root, caseRoot;
  late ImageDiskQuota fixtureQuota;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('catalog_cover_11_');
    final support = p.join(root.path, 'app');
    final cache = p.join(root.path, 'cache');
    configureCoverLifecycleSqlite();
    SharedPreferences.setMockInitialValues({});
    PathProviderPlatform.instance = _CatalogPaths(support, cache);
    await App.init(dataPathOverride: support, cachePathOverride: cache);
    fixtureQuota = installTaskDiskQuota(() => [support, cache]);
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[22] = p.join(root.path, 'idle_download');
    appdata.settings[originalDownloadDirSettingIndex] = '';
    appdata.settings[localComicPathsSettingIndex] = '[]';
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
  });

  setUp(() async {
    final previousDownloadRoot = appdata.settings[22];
    caseRoot = await root.createTemp('case_');
    appdata.settings[22] = p.join(caseRoot.path, 'download');
    addTearDown(() {
      appdata.settings[22] = previousDownloadRoot;
    });
  });

  tearDownAll(() async {
    await CoverCache.instance.flush();
    await fixtureQuota.drain();
    await closeCoverLifecycleFixture();
    LocalTrashStore.instance.dispose();
    ImageDiskQuota.overrideForTesting = quota;
    PathProviderPlatform.instance = paths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(mode);
    appdata.settings
      ..clear()
      ..addAll(settings);
    await root.delete(recursive: true);
  });

  test('冷目录与封面查询保持原托管键，资料通知后能解析新增 JM 候选', () async {
    final downloads = appdata.settings[22];
    final original = await _seedJm(downloads, '1001', 220);
    final library = LocalLibraryManager();
    final item = (await library.getManagedDownloads(cacheSnapshot: true)).single;
    expect(item.id, _localId('1001'));
    ImageProvider<Object> managedCover() =>
        library.coverImageProviderForItem(item)!;
    expect(await _bytesOf(managedCover()), original);
    final before = await managedCover().obtainKey(ImageConfiguration.empty);
    expect(library.isLoaded, isFalse, reason: '列表已加载，但全库目录仍须是真冷');

    // 同一时段发起详情的推荐池和封面查询；封面不提供兜底路径。
    final all = library.getAll();
    final resolved = _resolve('1001');
    expect((await all).map((item) => item.id), [_localId('1001')]);
    expect(await _bytesOf(await resolved), original);
    final afterColdRead =
        await managedCover().obtainKey(ImageConfiguration.empty);

    expect(await _resolve('1002'), isNull);
    final added = await _seedJm(downloads, '1002', 20);
    expect(added, isNot(original));
    App.notifyLocalDataChanged();
    expect(await _bytesOf(await _resolve('1002')), added,
        reason: '真实通知后不可沿用旧目录，且必须读到新候选自身的图');
    expect(await _bytesOf(await _resolve('1001')), original);
    expect(afterColdRead, before,
        reason: '只准备目录与解析详情，未改来源，不应使暖托管封面换 SDK key');
  });

  test('旧目录扫描阻塞时换根，前后发起的目录和封面查询只返回新根', () async {
    final oldRoot = appdata.settings[22];
    final newRoot = p.join(caseRoot.path, 'new_download');
    final oldBytes = await _seedJm(oldRoot, '1001', 220);
    await _seedJm(oldRoot, '1003', 120);
    final newBytes = await _seedJm(newRoot, '1001', 20);
    expect(newBytes, isNot(oldBytes));

    final library = LocalLibraryManager();
    final gate = _CatalogReadGate(p.join(oldRoot, 'download.db'));
    final oldQuery = IOOverrides.runWithIOOverrides(library.getAll, gate);
    try {
      await gate.entered.future.timeout(const Duration(seconds: 10));
      final oldCover = _resolve('1001');
      // 只切换实际目录配置；不发额外通知来掩盖旧扫描的版本检查。
      appdata.settings[22] = newRoot;
      final newQuery = library.getAll();
      final newCover = _resolve('1001');
      final allRequests = (oldQuery, newQuery, oldCover, newCover).wait;
      gate.released.complete();

      final (beforeItems, afterItems, beforeCover, afterCover) = await allRequests;
      for (final items in [beforeItems, afterItems]) {
        expect(items.map((item) => item.id), [_localId('1001')]);
        expect(items.single.fileSystemPath, p.join(newRoot, 'jm1001'));
      }
      expect(await _bytesOf(beforeCover), newBytes);
      expect(await _bytesOf(afterCover), newBytes);
      expect(await _resolve('1003'), isNull, reason: '旧根独有的条目不可再命中');
    } finally {
      if (!gate.released.isCompleted) {
        gate.released.complete();
        await oldQuery;
      }
    }
  });

  test('运行时版本切换不等待旧托管读取，旧结果不能覆盖新快照', () async {
    final downloads = appdata.settings[22];
    final dbPath = p.join(downloads, 'download.db');
    await _seedJm(downloads, '1001', 220);

    final library = LocalLibraryManager();
    Future<List<LocalLibraryComicItem>> read() =>
        library.getManagedDownloads(cacheSnapshot: true);
    final gate = _CatalogReadGate(dbPath);
    final oldQuery = IOOverrides.runWithIOOverrides(read, gate);
    late final List<LocalLibraryComicItem> current, obsolete;
    try {
      await gate.entered.future.timeout(const Duration(seconds: 10));
      // 旧请求已持有旧库字节。保留旧实体，只替换同根 DB 中的可见条目。
      await _seedJm(downloads, '1002', 20);
      final db = sqlite3.open(dbPath);
      try {
        db.execute('DELETE FROM download WHERE id = ?', ['jm1001']);
      } finally {
        db.dispose();
      }
      App.notifyServiceRuntimeChanged();

      current = await read().timeout(const Duration(seconds: 10), onTimeout: () {
        throw TimeoutException('新托管读取等待了仍被阻塞的旧请求');
      });
      expect(current.single.id, _localId('1002'));
    } finally {
      gate.released.complete();
      obsolete = await oldQuery;
    }

    expect(obsolete.single.id, _localId('1001'), reason: '旧任务确实以旧数据完成');
    expect((await read()).single, same(current.single),
        reason: '旧任务晚到后仍应复用已经发布的新快照');
  });
}
