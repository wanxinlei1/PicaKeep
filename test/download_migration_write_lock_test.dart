import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

final class _BlockedQueueRead extends IOOverrides {
  _BlockedQueueRead(this.queuePath, this.entered, this.release);

  final String queuePath;
  final Completer<void> entered;
  final Completer<void> release;
  int reads = 0;

  @override
  File createFile(String path) {
    final actual = super.createFile(path);
    return p.equals(path, queuePath)
        ? _QueueFile(actual, () async {
            reads++;
            if (!entered.isCompleted) entered.complete();
            await release.future;
          })
        : actual;
  }
}

class _QueueFile implements File {
  _QueueFile(this.actual, this.beforeRead);

  final File actual;
  final Future<void> Function() beforeRead;

  @override
  String get path => actual.path;

  @override
  Future<bool> exists() => actual.exists();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    await beforeRead();
    return actual.readAsString(encoding: encoding);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

JmComicInfo _comic(String id) => JmComicInfo(
      id: id,
      title: 'Migration $id',
      authors: const [],
      description: '',
      likes: 0,
      views: 0,
      comments: 0,
      tags: const [],
      works: const [],
      actors: const [],
      series: const {1: '501'},
      epNames: const ['Chapter'],
      isFavourite: false,
      isLiked: false,
      coverUrl: '',
      relatedComics: const [],
    );

const _pixiv = PixivComicInfo(
    id: '42',
    title: 'Migration Pixiv',
    author: 'Author',
    authorId: '1',
    coverUrl: '',
    tags: [],
    description: '',
    pageCount: 2,
    illustType: 0,
    likeCount: 0,
    viewCount: 0,
    width: 12,
    height: 18,
    isOriginal: true,
    createDate: '',
    uploadDate: '',
    userId: '1');

Gallery _gallery() => Gallery(
      'Migration gallery',
      'doujinshi',
      '2026-10-13 00:00',
      'Author',
      4.5,
      '4.5',
      '',
      const {},
      const [],
      null,
      false,
      'https://e-hentai.org/g/1000002/abcdef123456/',
      '20',
      20,
      const [],
      'jpg',
      1200,
      null,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
  }

  late Directory workspace;
  late Directory source;
  late OnlineDownloadManager manager;
  Future<DownloadMigrationWriteLease>? pendingLease;
  Completer<void>? blockedWriter;
  final savedPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedRecording = LogManager.recordingEnabled;

  setUpAll(() async {
    workspace =
        await Directory.systemTemp.createTemp('download_migration_lock_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
  });

  setUp(() async {
    source = await Directory(p.join(
            workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    appdata.settings[22] = source.path;
    pendingLease = null;
    blockedWriter = null;
    manager = OnlineDownloadManager.forTesting(downloadRoot: source.path);
  });

  tearDown(() async {
    final writer = blockedWriter;
    if (writer != null && !writer.isCompleted) writer.complete();
    final pending = pendingLease;
    if (pending != null) {
      try {
        await (await pending).release();
      } catch (_) {}
    }
    manager.pauseAll();
    await manager.persistQueue();
    manager.version.dispose();
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = savedPaths;
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    LogManager.recordingEnabled = savedRecording;
    await closeCoverLifecycleFixture();
    await workspace.delete(recursive: true);
  });

  String getTarget() =>
      p.join(source.parent.path, '${p.basename(source.path)}-to');

  test('迁移先阻止新任务，等待正在写的任务完全退出，释放后保留暂停', () async {
    final entered = Completer<void>();
    blockedWriter = Completer<void>();
    var writes = 0;
    manager = OnlineDownloadManager.forTesting(
      downloadRoot: source.path,
      chapterLoader: (_, __, ___, ____) async =>
          const Res(<String>['https://offline.invalid/page.jpg']),
      chapterFileWriter: (_, __, file, ___) async {
        writes++;
        if (!entered.isCompleted) entered.complete();
        await blockedWriter!.future;
        await file.writeAsBytes(<int>[1, 2, 3], flush: true);
      },
    );
    expect((await manager.enqueueJm(_comic('1'))).error, isFalse);
    await entered.future.timeout(const Duration(seconds: 10));
    final first = manager.tasks.single;

    var acquired = false;
    pendingLease = manager
        .acquireDownloadMigration(from: source.path, to: getTarget())
        .then((lease) {
      acquired = true;
      return lease;
    });
    expect(manager.isDownloadMigrationLocked, isTrue);
    expect(first.paused, isTrue);
    manager.resumeOne(first.id);
    manager.resumeAll();
    manager.retry(first.id);
    expect(first.paused, isTrue);
    expect((await manager.enqueueJm(_comic('2'))).error, isTrue,
        reason: '迁移锁期间不能启动入队时的文件检查或建库');
    expect(manager.tasks, hasLength(1));
    expect(manager.tasks.every((task) => task.paused), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(acquired, isFalse);
    expect(writes, 1);

    blockedWriter!.complete();
    final lease = await pendingLease!.timeout(const Duration(seconds: 10));
    expect(first.chapterRoot, source.path);
    await lease.release();
    expect(manager.isDownloadMigrationLocked, isFalse);
    expect(manager.tasks.every((task) => task.paused), isTrue);
    expect(first.chapterRoot, source.path);
    expect(writes, 1);
  });

  test('仅成功切根后重定向属于源的章节任务，并持久化', () async {
    manager.pauseAll();
    expect((await manager.enqueueJm(_comic('1'))).error, isFalse);
    expect((await manager.enqueueJm(_comic('2'))).error, isFalse);
    final first = manager.tasks[0]..chapterRoot = source.path;
    final other = manager.tasks[1]
      ..chapterRoot = p.join(workspace.path, 'unrelated');
    final otherRoot = other.chapterRoot;
    pendingLease =
        manager.acquireDownloadMigration(from: source.path, to: getTarget());
    final lease = await pendingLease!;
    expect(first.chapterRoot, source.path);
    await lease.release(committed: true);
    await lease.release();

    expect(first.chapterRoot, getTarget());
    expect(other.chapterRoot, otherRoot);
    expect(manager.isDownloadMigrationLocked, isFalse);
    expect(manager.tasks.every((task) => task.paused), isTrue);
    final queue = jsonDecode(
        await File(p.join(source.path, 'download_queue.json'))
            .readAsString()) as List;
    expect(queue.map((row) => row['chapterRoot']), [getTarget(), otherRoot]);
    expect(queue.every((row) => row['paused'] == true), isTrue);
  });

  test('重复获取不会释放正在持有的迁移屏障', () async {
    pendingLease =
        manager.acquireDownloadMigration(from: source.path, to: getTarget());
    final lease = await pendingLease!;
    await expectLater(
      manager.acquireDownloadMigration(from: source.path, to: getTarget()),
      throwsStateError,
    );
    expect(manager.isDownloadMigrationLocked, isTrue);
    await lease.release();
    expect(manager.isDownloadMigrationLocked, isFalse);
  });

  test('启动正在加载队列时迁移等待同一次读取，不会把保存的任务覆盖为空', () async {
    manager.pauseAll();
    expect((await manager.enqueueJm(_comic('persisted'))).error, isFalse);
    await manager.persistQueue();
    manager.version.dispose();
    final queue = File(p.join(source.path, 'download_queue.json'));
    final original = await queue.readAsString();
    manager = OnlineDownloadManager.forTesting(downloadRoot: source.path);
    final entered = Completer<void>();
    final release = Completer<void>();
    final overrides = _BlockedQueueRead(queue.path, entered, release);
    await IOOverrides.runWithIOOverrides(() async {
      final startup = manager.loadQueue();
      await entered.future;
      expect(manager.tasks, isEmpty, reason: '模拟启动还没读到持久化任务');
      var acquired = false;
      pendingLease = manager
          .acquireDownloadMigration(from: source.path, to: getTarget())
          .then((lease) {
        acquired = true;
        return lease;
      });
      try {
        expect(manager.isDownloadMigrationLocked, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(acquired, isFalse, reason: '队列未读完时不能完成迁移前置');
        expect(await queue.readAsString(), original,
            reason: '尚未加载队列时绝不能把任务列表写为空');
      } finally {
        release.complete();
      }
      await startup;
      final lease = await pendingLease!;
      expect(overrides.reads, 1, reason: '启动和迁移必须共享同一次队列加载');
      expect(manager.tasks.single.id, 'jmpersisted');
      expect(manager.tasks.single.paused, isTrue);
      final stored = jsonDecode(await queue.readAsString()) as List;
      expect(stored, hasLength(1));
      await lease.release();
    }, overrides);
  });

  test('未加载的坏队列拒绝迁移，原始队列不会被覆盖', () async {
    final queue = File(p.join(source.path, 'download_queue.json'));
    const original = '{invalid queue';
    await queue.writeAsString(original);
    await manager.loadQueue(); // 启动路径容错不能让迁移按空队列继续。
    await expectLater(
      manager.acquireDownloadMigration(from: source.path, to: getTarget()),
      throwsA(isA<FormatException>()),
    );
    expect(manager.isDownloadMigrationLocked, isFalse);
    expect(await queue.readAsString(), original);
    expect(manager.tasks, isEmpty);
  });

  test('锁持有期间章节、画廊和 Pixiv 入队在访问文件前直接返回错误', () async {
    pendingLease =
        manager.acquireDownloadMigration(from: source.path, to: getTarget());
    final lease = await pendingLease!;
    final comic = _comic('new');
    final gallery = _gallery();
    final folder = PixivFolder(
        root: p.join(source.path, 'pixiv'),
        libraryId: 'unopened-library',
        id: 'root',
        name: 'Root',
        relativePath: '.');
    await IOOverrides.runZoned(() async {
      expect((await manager.enqueueJm(comic)).error, isTrue);
      expect((await manager.enqueueEhentai(gallery)).error, isTrue);
      expect(
          (await manager.enqueuePixiv(_pixiv, target: folder)).error, isTrue);
    }, createFile: (path) {
      throw StateError('迁移锁期间入队访问文件：$path');
    }, createDirectory: (path) {
      throw StateError('迁移锁期间入队访问目录：$path');
    });
    expect(manager.tasks, isEmpty);
    expect(await Directory(folder.root).exists(), isFalse);
    await lease.release();
  });

  test('锁获取等待已经开始的 Pixiv 初始化和队列持久化结束', () async {
    final library = PixivLibrary(p.join(source.path, 'pixiv'));
    await library.initialize();
    final folder = library.defaultFolder;
    final entered = Completer<void>();
    final unblock = Completer<void>();
    final held = library.exclusive(() async {
      entered.complete();
      await unblock.future;
    });
    await entered.future;
    final enqueue = manager.enqueuePixiv(_pixiv, target: folder);
    await Future<void>.delayed(Duration.zero);
    var acquired = false;
    pendingLease = manager
        .acquireDownloadMigration(from: source.path, to: getTarget())
        .then((lease) {
      acquired = true;
      return lease;
    });
    try {
      await Future<void>.delayed(Duration.zero);
      expect(manager.isDownloadMigrationLocked, isTrue);
      expect(acquired, isFalse, reason: '已在飞的 Pixiv 建库属于获取锁前必须排空的写入');
    } finally {
      unblock.complete();
    }
    await held;
    expect((await enqueue).error, isFalse);
    final lease = await pendingLease!;
    expect(manager.tasks.single.sourceKey, 'pixiv');
    expect(manager.tasks.single.paused, isTrue);
    final queue = jsonDecode(
        await File(p.join(source.path, 'download_queue.json'))
            .readAsString()) as List;
    expect(queue, hasLength(1));
    expect(queue.single['sourceKey'], 'pixiv');
    await lease.release();
  });

  test('队列文件被同名目录占用时保存失败，仍释放迁移锁', () async {
    await Directory(p.join(source.path, 'download_queue.json')).create();
    await expectLater(
      manager.acquireDownloadMigration(from: source.path, to: getTarget()),
      throwsA(isA<FileSystemException>()),
    );
    expect(manager.isDownloadMigrationLocked, isFalse);
    expect(manager.isGloballyPaused, isTrue,
        reason: 'File.exists对目录返回false；暂停后的严格保存失败仍须保留暂停');
  });
}
