import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_list_reader.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/lost_downloads.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/pages/download_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

final class _NoUiFiles extends IOOverrides {
  @override
  File createFile(String path) => throw StateError('UI opened file: $path');

  @override
  Directory createDirectory(String path) =>
      throw StateError('UI opened directory: $path');

  @override
  FileStat statSync(String path) => throw StateError('UI stat: $path');
}

final class _RootListings extends IOOverrides {
  _RootListings(this.root);
  final String root;
  int listings = 0;
  int probes = 0;

  @override
  Directory createDirectory(String path) {
    final actual = super.createDirectory(path);
    if (p.equals(path, root)) {
      return _DirectoryProbe(actual, () => listings++, () => probes++);
    }
    probes++;
    return actual;
  }
}

class _DirectoryProbe implements Directory {
  _DirectoryProbe(this.actual, this.onList, this.onExists);
  final Directory actual;
  final void Function() onList;
  final void Function() onExists;

  @override
  List<FileSystemEntity> listSync(
      {bool recursive = false, bool followLinks = true}) {
    onList();
    return actual.listSync(recursive: recursive, followLinks: followLinks);
  }

  @override
  bool existsSync() {
    onExists();
    return actual.existsSync();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
  }
  late Directory workspace;
  late Directory root;
  final manager = DownloadManager();
  final savedSettings = List<String>.of(appdata.settings);
  var fixture = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_download_list_');
    await App.init(
        dataPathOverride: p.join(workspace.path, 'app'),
        cachePathOverride: p.join(workspace.path, 'cache'));
    SharedPreferences.setMockInitialValues({});
  });

  setUp(() async {
    root =
        await Directory(p.join(workspace.path, 'root-${fixture++}')).create();
    appdata.settings[22] = root.path;
    await manager.init();
  });

  tearDown(manager.dispose);

  tearDownAll(() async {
    // 列表加载可能异步登记封面，先排空任务并关闭账本再删除临时根。
    await closeCoverLifecycleFixture();
    LocalTrashStore.instance.dispose();
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    await workspace.delete(recursive: true);
  });

  void record(String id, String directory,
      {String? json, String? databaseRoot}) {
    final db = sqlite3.open(p.join(databaseRoot ?? root.path, 'download.db'));
    try {
      db.execute('insert into download values (?,?,?,?,?,?,?)', [
        id,
        id,
        '',
        1700000000000,
        directory,
        1.0,
        json ??
            jsonEncode({
              'sourceKey': 'local',
              'id': id,
              'name': id,
              'comicId': id,
              'title': id,
              'chapters': {'1': 'Chapter'},
              'downloadedChapters': [0],
              'size': 1.0,
            }),
      ]);
    } finally {
      db.dispose();
    }
  }

  Future<void> trash(String key,
          {String itemId = '',
          String originalPath = '',
          String sourceDbId = '',
          String sourceDirectory = ''}) =>
      LocalTrashStore.instance.upsert(LocalTrashRecordData(
          id: '${root.path}::$key',
          state: localTrashStateTrashed,
          itemKind: 'managed_download',
          itemId: itemId,
          title: key,
          subtitle: '',
          cover: '',
          sourceLabel: '',
          originalPath: originalPath,
          trashedPath: '',
          deletedAtMillis: 0,
          sizeBytes: 0,
          snapshotJson: '{}',
          sourceDbPath: p.join(root.path, 'download.db'),
          sourceDbId: sourceDbId,
          sourceDirectory: sourceDirectory));

  test('后台 getAll 不在 UI 打开文件、目录或同步探测文件，保持原始目录', () async {
    await Directory(p.join(root.path, 'Book')).create();
    record('book', 'book');
    final items =
        await IOOverrides.runWithIOOverrides(manager.getAllAsync, _NoUiFiles());
    expect(items.single.id, 'book');
    expect(items.single.directory, 'book', reason: '目录解析只用于隐藏和去重');
  });

  test('缺失与大小写目录统一枚举一次，不逐项 stat 或重复枚举根', () async {
    await Directory(p.join(root.path, 'Book')).create();
    record('first', 'book');
    for (var i = 0; i < 80; i++) {
      record('missing$i', 'absent$i');
    }
    final probe = _RootListings(root.path);
    final snapshot = IOOverrides.runWithIOOverrides(
        () => readDownloadListHere(
            root: root.path,
            databasePath: p.join(root.path, 'download.db'),
            trashDatabasePath: LocalTrashStore.instance.databasePath),
        probe);
    expect(snapshot.rows, hasLength(81));
    expect(snapshot.directoryListings, 1);
    expect(probe.listings, 1);
    expect(probe.probes, 0);
  });

  test('后台列表保持回收站四种隐藏键、目录去重优先级和解析失败规则', () async {
    await Directory(p.join(root.path, 'Shared')).create();
    record('alias', 'shared');
    record('canonical-id', 'Shared');
    record('keep', 'missing');
    record('hidden-item', 'item');
    record('hidden-db-id', 'db-id');
    record('hidden-db-dir', 'db-directory');
    record('hidden-path', 'path');
    record('broken', 'broken', json: '{bad json');
    await trash('item', itemId: 'hidden-item');
    await trash('db-id', sourceDbId: 'hidden-db-id');
    await trash('db-directory', sourceDirectory: 'db-directory');
    await trash('path', originalPath: p.join(root.path, 'path'));
    final expected = manager.getAll();
    final actual = await manager.getAllAsync();
    expect(actual.map((item) => (item.id, item.directory)).toList(),
        expected.map((item) => (item.id, item.directory)).toList());
    expect(actual.map((item) => item.id).toSet(), {'canonical-id', 'keep'});
  });

  test('切根后过期后台结果直接作废，不污染新根的数据或目录缓存', () async {
    record('old', 'old-directory');
    final pending = manager.getAllAsync();
    manager.dispose();
    final next = await Directory(p.join(workspace.path, 'new-root')).create();
    appdata.settings[22] = next.path;
    await manager.init();
    root = next;
    record('new', 'new-directory');
    expect(await pending, isEmpty);
    expect(manager.path, next.path);
    expect((await manager.getAllAsync()).single.id, 'new');
    expect(manager.getDirectory('new'), 'new-directory');
  });

  test('已丢失候选使用后台列表而不逐项查询 getDirectory', () async {
    record('missing', 'missing-directory');
    final candidates = await collectLostDownloadCandidates();
    expect(candidates.single.id, 'missing');
    expect(candidates.single.absoluteDirectory,
        p.normalize(p.join(root.path, 'missing-directory')));
  });

  test('已丢失候选读取途中同路径重开后重读，不把作废查询当成空库', () async {
    record('current', 'missing-directory');
    final pending = collectLostDownloadCandidates();
    // Join the init that collection already started. Its continuation enters
    // the real background list before this joined caller resumes.
    await manager.init();
    manager.dispose();
    await manager.init();

    final candidates = await pending;
    expect(candidates.single.id, 'current');
    expect(candidates.single.absoluteDirectory,
        p.normalize(p.join(root.path, 'missing-directory')));
  });

  test('已丢失候选读取途中切根后读取新库并使用新根路径', () async {
    record('old', 'old-directory');
    final next =
        await Directory(p.join(workspace.path, 'candidate-new-root')).create();
    await File(p.join(root.path, 'download.db'))
        .copy(p.join(next.path, 'download.db'));
    final nextDb = sqlite3.open(p.join(next.path, 'download.db'));
    nextDb.execute('delete from download');
    nextDb.dispose();
    record('new', 'new-directory', databaseRoot: next.path);
    final pending = collectLostDownloadCandidates();
    await manager.init();
    manager.dispose();
    appdata.settings[22] = next.path;
    await manager.init();
    root = next;

    final candidates = await pending;
    expect(candidates.map((item) => item.id).toList(), ['new']);
    expect(candidates.single.absoluteDirectory,
        p.normalize(p.join(next.path, 'new-directory')));
  });

  test('已丢失候选重读后保留显式downloadRoot的路径语义', () async {
    record('current', 'directory');
    final override = p.join(workspace.path, 'explicit-root');
    final pending = collectLostDownloadCandidates(downloadRoot: override);
    await manager.init();
    manager.dispose();
    await manager.init();

    final candidates = await pending;
    expect(candidates.single.id, 'current');
    expect(candidates.single.absoluteDirectory,
        p.normalize(p.join(override, 'directory')));
  });

  test('原路径关库重开同样使正在读取的旧结果失效', () async {
    record('current', 'directory');
    final before = manager.databaseReadGeneration;
    final pending = manager.getAllAsync();
    manager.dispose();
    await manager.init();
    expect(manager.databaseReadGeneration, greaterThan(before));
    expect(await pending, isEmpty);
    expect((await manager.getAllAsync()).single.id, 'current');
  });

  test('主线程模型构造超过时间片时让事件队列运行，不连续阻塞全部条目', () async {
    var built = 0;
    int? observed;
    Timer.run(() => observed = built);
    final result = await buildDownloadListWithFrameBudget<int>(
      rows: [{}, {}, {}],
      isCurrent: () => true,
      build: (_) {
        built++;
        final expensiveModel = Stopwatch()..start();
        while (expensiveModel.elapsedMicroseconds < 9000) {}
        return built;
      },
    );
    expect(result, [1, 2, 3]);
    expect(observed, 1, reason: '处理第一个昂贵条目后事件回调就应运行，不能等整批构造完成');
  });

  test('模型分块让出后切根，不继续构造或发布旧根的部分结果', () async {
    var current = true;
    var built = 0;
    Timer.run(() => current = false);
    final result = await buildDownloadListWithFrameBudget<int>(
      rows: [{}, {}, {}],
      isCurrent: () => current,
      build: (_) {
        built++;
        final expensiveModel = Stopwatch()..start();
        while (expensiveModel.elapsedMicroseconds < 9000) {}
        return built;
      },
    );
    expect(result, isEmpty);
    expect(built, 1, reason: '切根后不再处理上一批剩余条目');
  });

  test('新目录去边界空白和控制字符，保留合法标点和完整码点', () {
    for (final name in ['', '  \t\r\n', '.', ' .. ']) {
      expect(sanitizeNewDownloadDirectoryName(name), 'unknown');
    }
    expect(sanitizeNewDownloadDirectoryName(' \t书【一】 A\r\nB:C\u0000 '),
        '书【一】 A__B_C_');
    expect(sanitizeDownloadDirectoryName(' \t书【一】 A\r\nB:C\u0000 '),
        '书_一_ A__B_C_');
    final prefix = 'x' * 237;
    expect(sanitizeNewDownloadDirectoryName('$prefix🪴'), prefix);
    expect(sanitizeNewDownloadDirectoryName('$prefix   末'), prefix);
    expect(sanitizeNewDownloadDirectoryName('$prefix书末'), '$prefix书');
    expect(sanitizeNewDownloadDirectoryName('🪴' * 61), '🪴' * 60);
  });

  test('同步与后台列表共用目录清理和优先级，保持原值与历史修复规则', () async {
    for (final name in ['Book_Name', ' Book', 'Book']) {
      await Directory(p.join(root.path, name)).create();
    }
    record('jm1', 'Book:Name');
    record('jm2', ' Book');
    record('jm3', 'Book');
    record(' NaN ', 'numeric');
    final expected = manager.getAll();
    final actual = await manager.getAllAsync();
    expect(actual.firstWhere((item) => item.id == 'jm2').directory, ' Book');
    expect(actual.map((item) => (item.id, item.directory)).toList(),
        expected.map((item) => (item.id, item.directory)).toList());
    expect(sanitizeDownloadDirectoryName('Book:Name'), 'Book_Name');
    expect(utf8.encode(sanitizeDownloadDirectoryName('日' * 100)).length, 240);
    expect(downloadRowPriority(' NaN ', 'NaN'), 1,
        reason: '数字判断必须沿用旧double.tryParse语义');
  });

  // 45 号计划 Step 1：下载页搜索统一走 `local_search_core`，本地与远程 item
  // 必须共用同一匹配函数；远程条目的 displayId/remotePath（旧实现单独补的
  // term）仍需可检索。
  group('下载页搜索匹配统一（45 号 Step 1）', () {
    test('本地与远程条目共用 matchesLocalDownloadedItem，远程标识仍可检索', () async {
      final savedAddress = appdata.settings[remoteServerAddressSettingIndex];
      appdata.settings[remoteServerAddressSettingIndex] = 'http://127.0.0.1:1';
      try {
        final local = NhentaiDownloadedComic(
          comicID: 'nh-1',
          title: '本地作品',
          tagList: const ['character:mari iochi'],
        );
        final remote = RemoteLibraryComicItem(
          client: RemoteLibraryClient.fromCurrentSettings(),
          remoteId: 'remote-1',
          rootId: 'current_download',
          title: '远程作品',
          sourceTitle: 'src',
          remotePath: '/library/remote-1/book',
          coverUrl: '',
          detailUrl: '',
          episodesData: const <RemoteLibraryEpisode>[],
          imageCount: 0,
          totalBytes: 0,
          displayId: 'display-9',
          metadataTags: const ['character:mari iochi'],
        );
        final logic = DownloadPageLogic();
        logic.baseComics = <DownloadedItem>[local, remote];

        logic.keyword = 'Characters:"mari iochi"';
        logic.find();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(logic.comics, <DownloadedItem>[local, remote]);

        logic.keyword = 'display-9';
        logic.find();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(logic.comics, <DownloadedItem>[remote]);

        logic.keyword = 'book';
        logic.find();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(logic.comics, <DownloadedItem>[remote]);
      } finally {
        appdata.settings[remoteServerAddressSettingIndex] = savedAddress;
      }
    });
  });
}
