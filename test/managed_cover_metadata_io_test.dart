import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

final class _MetadataIO extends IOOverrides {
  _MetadataIO(this.path, {this.failWrites = false});
  final String path;
  final bool failWrites;
  int reads = 0, writes = 0;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.equals(path, this.path) ? _MetadataFile(file, this) : file;
  }
}

class _MetadataFile implements File {
  _MetadataFile(this.file, this.observer);
  final File file;
  final _MetadataIO observer;
  @override
  String get path => file.path;
  @override
  Directory get parent => file.parent;
  @override
  bool existsSync() => file.existsSync();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) {
    observer.reads++;
    return file.readAsString(encoding: encoding);
  }

  @override
  Future<File> writeAsString(String contents,
      {FileMode mode = FileMode.write,
      Encoding encoding = utf8,
      bool flush = false}) {
    observer.writes++;
    if (observer.failWrites) {
      throw FileSystemException('注入来源索引写入失败', path);
    }
    return file.writeAsString(contents,
        mode: mode, encoding: encoding, flush: flush);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('非预期的来源索引 I/O：${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedMode = managedDataSourceMode;
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final manager = LocalLibraryManager();
  late Directory workspace, currentRoot, originalRoot;
  var sequence = 0;

  File metadataFile(String source) =>
      File(p.join(workspace.path, 'local_library_cache', '$source.json'));

  String entryKey(String id, String path) => 'id::$id::path::$path';

  Future<void> writeMetadata(String source, Map<String, Object?> items) async {
    final file = metadataFile(source);
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode({'version': 2, 'items': items}));
  }

  Future<Map<String, dynamic>> readMetadata(String source) async =>
      Map<String, dynamic>.from(
          (jsonDecode(await metadataFile(source).readAsString())
              as Map)['items'] as Map);

  Future<File> addDownload(Directory root, String id) async {
    final directory = await Directory(p.join(root.path, id)).create();
    final cover =
        await File(p.join(directory.path, 'cover.png')).writeAsBytes([1, 2, 3]);
    final db = sqlite3.open(p.join(root.path, 'download.db'));
    try {
      db.execute('CREATE TABLE IF NOT EXISTS download(id TEXT PRIMARY KEY,'
          'title TEXT,subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
      db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
        id,
        id,
        '作者',
        1710000000000,
        id,
        1.0,
        jsonEncode({
          'comicId': id.substring(2),
          'name': id,
          'author': '作者',
          'downloadedChapters': [0],
          'epNames': ['第一章'],
        }),
      ]);
    } finally {
      db.dispose();
    }
    return cover;
  }

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    SharedPreferences.setMockInitialValues({});
    workspace = await Directory.systemTemp.createTemp('managed_metadata_io_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    setManagedDataRootOverride(workspace.path);
  });

  setUp(() async {
    final root =
        await Directory(p.join(workspace.path, 'case-${sequence++}')).create();
    currentRoot = await Directory(p.join(root.path, 'current')).create();
    originalRoot = await Directory(p.join(root.path, 'original')).create();
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[22] = currentRoot.path;
    appdata.settings[originalDownloadDirSettingIndex] = '';
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    appdata.settings[localComicPathsSettingIndex] = '[]';
    await writeMetadata('current_download', {});
    await writeMetadata('original_download', {});
  });

  tearDownAll(() async {
    await ImageDiskQuota.shared.drain();
    LocalTrashStore.instance.dispose();
    await closeCoverLifecycleFixture();
    ImageDiskQuota.overrideForTesting = savedQuota;
    PathProviderPlatform.instance = savedPaths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    await workspace.delete(recursive: true);
  });

  test('新卡沿用已读来源路径，不重复读取或改写整表，也不覆盖外部新增项', () async {
    final covers = <File>[];
    final entries = <String, Object?>{};
    for (final id in ['jm123', 'jm124', 'jm125']) {
      final cover = await addDownload(currentRoot, id);
      covers.add(cover);
      entries[entryKey(id, cover.parent.path)] = {
        'coverPath': cover.path,
        'episodeFiles': <String, Object?>{},
      };
    }
    await writeMetadata('current_download', entries);
    final items = await manager.getManagedDownloads(forceRefresh: true);
    expect(items, hasLength(3));
    expect(items.map((item) => item.localCoverPath),
        unorderedEquals(covers.map((cover) => cover.path)));

    entries['external'] = {'coverPath': '外部新增', 'episodeFiles': {}};
    await writeMetadata('current_download', entries);
    final observed = _MetadataIO(metadataFile('current_download').path);
    await IOOverrides.runWithIOOverrides(() async {
      for (final item in items) {
        expect(
            await manager.resolveCoverPathForItem(item), item.localCoverPath);
      }
    }, observed);
    expect(observed.reads, 0, reason: '已有路径的新卡不能逐卡重读来源整表');
    expect(observed.writes, 0);
    expect((await readMetadata('current_download'))['external'],
        entries['external']);
  });

  test('强制刷新读取外部改动，真实路径变更仍补写且保留其他条目', () async {
    final cover = await addDownload(currentRoot, 'jm123');
    final key = entryKey('jm123', cover.parent.path);
    await writeMetadata('current_download', {
      key: {'coverPath': cover.path, 'episodeFiles': {}}
    });
    final first = await manager.getManagedDownloads(forceRefresh: true);
    expect(first.single.localCoverPath, cover.path);

    final stale = p.join(cover.parent.path, 'removed.png');
    await writeMetadata('current_download', {
      key: {'coverPath': stale, 'episodeFiles': {}},
      'external': {'coverPath': '保留', 'episodeFiles': {}}
    });
    final refreshed = await manager.getManagedDownloads(forceRefresh: true);
    expect(refreshed.single.localCoverPath, stale);
    final observed = _MetadataIO(metadataFile('current_download').path);
    expect(
        await IOOverrides.runWithIOOverrides(
            () => manager.resolveCoverPathForItem(refreshed.single), observed),
        cover.path);
    expect(observed.reads, 1);
    expect(observed.writes, 1);
    final persisted = await readMetadata('current_download');
    expect((persisted[key] as Map)['coverPath'], cover.path);
    expect((persisted['external'] as Map)['coverPath'], '保留');
  });

  test('新来源无路径提示时写入自己的索引，不复用另一下载根', () async {
    final current = await addDownload(currentRoot, 'jm123');
    final original = await addDownload(originalRoot, 'jm123');
    await writeMetadata('current_download', {
      entryKey('jm123', current.parent.path): {
        'coverPath': current.path,
        'episodeFiles': {}
      }
    });
    setManagedDataSourceMode(managedDataSourceModeCurrentAndOriginal);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentAndOriginal;
    appdata.settings[originalDownloadDirSettingIndex] = originalRoot.path;
    final items = await manager.getManagedDownloads(forceRefresh: true);
    final item = items.singleWhere(
        (item) => p.equals(item.fileSystemPath!, original.parent.path));
    expect(item.localCoverPath, isNull);
    final observed = _MetadataIO(metadataFile('original_download').path);
    expect(
        await IOOverrides.runWithIOOverrides(
            () => manager.resolveCoverPathForItem(item), observed),
        original.path);
    expect(observed.reads, 1);
    expect(observed.writes, 1);
    expect(
        ((await readMetadata('original_download'))[
            entryKey('jm123', original.parent.path)] as Map)['coverPath'],
        original.path);
    expect(
        ((await readMetadata('current_download'))[
            entryKey('jm123', current.parent.path)] as Map)['coverPath'],
        current.path);
  });

  test('来源索引保存失败后，运行时路径回写不阻止下一次补写', () async {
    final cover = await addDownload(currentRoot, 'jm123');
    final items = await manager.getManagedDownloads(forceRefresh: true);
    final item = items.single;
    final failed =
        _MetadataIO(metadataFile('current_download').path, failWrites: true);
    expect(
        await IOOverrides.runWithIOOverrides(
            () => manager.resolveCoverPathForItem(item), failed),
        cover.path);
    expect(failed.writes, 1);
    expect(item.localCoverPath, cover.path);
    expect(await readMetadata('current_download'), isEmpty);

    final retry = _MetadataIO(metadataFile('current_download').path);
    expect(
        await IOOverrides.runWithIOOverrides(
            () => manager.resolveCoverPathForItem(item), retry),
        cover.path);
    expect(retry.reads, 1);
    expect(retry.writes, 1);
    expect(
        ((await readMetadata('current_download'))[
            entryKey('jm123', cover.parent.path)] as Map)['coverPath'],
        cover.path);
  });
}
