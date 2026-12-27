// G 组回归：既有写入口适配（队列两阶段 fence、download/trash/export/
// 本地库扫描/封面/Venera/本地服务）在 Pixiv 库合并冻结期的拒绝/跳过/放行。
//
// 全部只用隔离临时目录，不触碰真实 App.dataPath 的用户数据。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_local_owners.dart'
    show downloadedCoverIdentity, isLocalCoverSourceRegistered;
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart'
    show coverOwnerDatabaseScope;
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_directory_migration.dart'
    show debugDownloadMigrationWriteDownloadRoot;
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/download_export/download_export_core.dart';
import 'package:picakeep/foundation/download_export/download_export_models.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/trash.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';
import 'package:picakeep/foundation/venera_move.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/server/server_app.dart';
import 'package:picakeep/server/server_config.dart';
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

class _RealHttpOverrides extends HttpOverrides {}

Future<({int status, String body})> _httpCall(
  HttpClient client,
  String method,
  String url, {
  Map<String, dynamic>? jsonBody,
}) async {
  try {
    final request = await client.openUrl(method, Uri.parse(url));
    if (jsonBody != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(jsonBody));
    }
    final response = await request.close().timeout(const Duration(seconds: 10));
    final text = await utf8.decoder.bind(response).join();
    return (status: response.statusCode, body: text);
  } catch (_) {
    // 路由内未捕获的拒绝异常可能由 shelf 直接断开连接：同样视为被拒。
    return (status: 0, body: '');
  }
}

class _AcceptingFence implements PixivLibraryMergeQueueFence {
  int acquired = 0;
  int released = 0;

  @override
  Future<void> acquirePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    acquired++;
  }

  @override
  Future<void> releasePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    released++;
  }
}

class _CapturingExportSink implements DownloadExportArtifactSink {
  int deliveries = 0;

  @override
  Future<DownloadExportDeliveryOutcome> deliver(
      DownloadExportArtifact artifact) async {
    deliveries++;
    return const DownloadExportDeliveryOutcome.delivered();
  }
}

class _PathAwareExportSink extends _CapturingExportSink
    implements DownloadExportPathAwareArtifactSink {
  _PathAwareExportSink(this.deliveryTargetPaths);

  @override
  final Iterable<String> deliveryTargetPaths;
}

/// 模拟队列读取被阻塞（in-flight load）的 IOOverrides（参考 download_migration_write_lock_test）。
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

JmComicInfo _jm(String id) => JmComicInfo(
      id: id,
      title: 'Merge $id',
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

PixivComicInfo _pixiv(String id) => PixivComicInfo(
      id: id,
      title: 'Pixiv $id',
      author: 'Author',
      authorId: '1',
      coverUrl: '',
      tags: const [],
      description: '',
      pageCount: 1,
      illustType: 0,
      likeCount: 0,
      viewCount: 0,
      width: 12,
      height: 18,
      isOriginal: true,
      createDate: '',
      uploadDate: '',
      userId: '1',
    );

DownloadedComic _downloadedComic(String id) => DownloadedComic(
      comicId: id,
      title: 'Comic $id',
      author: 'Author',
      chapters: const ['1'],
      downloadedChapters: const [0],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final originalPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  late Directory workspace;
  final tempDirs = <Directory>[];

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('pk_merge_g_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });

  Future<Directory> newCase(String name) async {
    final dir = await Directory.systemTemp.createTemp('pk_merge_g_${name}_');
    tempDirs.add(dir);
    return dir;
  }

  setUp(() async {
    PixivLibraryMergeGate.resetForTest(restoreAllowGuard: true);
    PixivLibraryMergeGate.registerQueueFence(null);
  });

  tearDown(() async {
    PixivLibraryMergeGate.resetForTest(restoreAllowGuard: true);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    DownloadManager.cache?.dispose();
    DownloadManager.cache = null;
    for (final dir in tempDirs) {
      try {
        if (dir.existsSync()) await dir.delete(recursive: true);
      } catch (_) {
        // Windows 上测试进程/防病毒占用临时目录时尽力清理，不掩盖真实断言。
      }
    }
    tempDirs.clear();
  });

  tearDownAll(() async {
    PixivLibraryMergeGate.resetForTest(restoreAllowGuard: true);
    PathProviderPlatform.instance = originalPaths;
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    try {
      await workspace.delete(recursive: true);
    } catch (_) {}
  });

  group('OnlineDownloadManager 两阶段队列 fence', () {
    test('静止夹具：success 路径不改任务/不写队列，release 只清自有状态', () async {
      final base = await newCase('fence_quiet');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      final manager = OnlineDownloadManager.forTesting(downloadRoot: other);
      manager.pauseAll();
      expect((await manager.enqueueJm(_jm('1'))).error, isFalse);
      final task = manager.tasks.single;
      final queueFile = File(p.join(other, 'download_queue.json'));
      final before = await queueFile.readAsBytes();
      final snapshot = (
        task.paused,
        task.completed,
        task.cancelled,
        task.error,
        task.chapterRoot,
        task.pixivTarget,
      );
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(manager);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source, to: target);
      final gate = PixivLibraryMergeGate.instance;
      expect(lease.isHoldActive, isTrue);
      expect(gate.isHoldActive, isTrue);
      expect(manager.tasks.single, same(task));
      expect(
          (
            task.paused,
            task.completed,
            task.cancelled,
            task.error,
            task.chapterRoot,
            task.pixivTarget,
          ),
          snapshot);
      expect(await queueFile.readAsBytes(), before,
          reason: 'fence 不得主动保存/改写队列');
      await lease.release();
      expect(gate.hasActiveLease, isFalse);
      expect(gate.isHoldActive, isFalse);
      expect(task.paused, isTrue);
      expect(task.completed, isFalse);
      expect(await queueFile.readAsBytes(), before);
      expect(manager.tasks.single, same(task));
    });

    test('相关未完成任务（paused/error/cancelled）立即无副作用中止', () async {
      final base = await newCase('fence_related');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      final manager = OnlineDownloadManager.forTesting(downloadRoot: other);
      manager.pauseAll();
      for (final id in ['paused', 'error', 'cancelled']) {
        expect((await manager.enqueueJm(_jm(id))).error, isFalse);
      }
      final tasks = manager.tasks;
      for (final task in tasks) {
        task.chapterRoot = source;
        task.chapterDirectory = 'w';
      }
      tasks[1].error = 'boom';
      tasks[2].cancelled = true;
      final queueFile = File(p.join(other, 'download_queue.json'));
      final before = await queueFile.readAsBytes();
      final states = tasks
          .map((t) => (
                t.id,
                t.paused,
                t.completed,
                t.cancelled,
                t.error,
                t.chapterRoot,
                t.chapterDirectory,
                t.pixivTarget,
              ))
          .toList();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(manager);
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
            from: source, to: target),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      final gate = PixivLibraryMergeGate.instance;
      expect(gate.hasActiveLease, isFalse);
      expect(gate.isAdmissionActive, isFalse);
      expect(gate.isHoldActive, isFalse);
      expect(
        manager.tasks
            .map((t) => (
                  t.id,
                  t.paused,
                  t.completed,
                  t.cancelled,
                  t.error,
                  t.chapterRoot,
                  t.chapterDirectory,
                  t.pixivTarget,
                ))
            .toList(),
        states,
        reason: 'fence 不得 pause/改 error/completed/cancelled/target/chapterRoot',
      );
      expect(await queueFile.readAsBytes(), before);
    });

    test('hold：相关入队被拒并给明确原因，无关普通任务/无关 Pixiv 库可继续', () async {
      final base = await newCase('fence_enqueue');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      final otherPixivRoot = p.join(base.path, 'other_pixiv');
      final otherLibrary = PixivLibrary(otherPixivRoot);
      await otherLibrary.initialize();
      final otherFolder = otherLibrary.defaultFolder;
      final manager = OnlineDownloadManager.forTesting(downloadRoot: other);
      manager.pauseAll();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(manager);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source, to: target);
      final relatedFolder = PixivFolder(
        root: source,
        libraryId: 'source-lib',
        id: 'root',
        name: '主目录',
        relativePath: '.',
        isDefault: true,
      );
      final blocked = await manager.enqueuePixiv(_pixiv('42'),
          target: relatedFolder);
      expect(blocked.error, isTrue);
      expect(blocked.errorMessage, contains('Pixiv 库正在合并'));
      expect(manager.tasks, isEmpty,
          reason: '相关入队在 library.initialize/写库/写队列前被同步拒绝');
      // 无关普通任务（其它下载根）在 hold 中正常入队/保存。
      final jm = await manager.enqueueJm(_jm('9'));
      expect(jm.error, isFalse);
      expect(manager.tasks.single.sourceKey, 'jm');
      // C 的 root 相关性 gate 生效后：无关 Pixiv 库入队/初始化照常；相关根已在
      // 上面被本 fence 的入口按根/目标判定拒绝。
      final pixiv = await manager.enqueuePixiv(_pixiv('43'),
          target: otherFolder);
      expect(pixiv.error, isFalse, reason: '无关 Pixiv 库不应被 merge 误拦');
      expect(manager.tasks.length, 2);
      final queued = jsonDecode(
              await File(p.join(other, 'download_queue.json')).readAsString())
          as List;
      expect(queued.length, 2);
      await lease.release();
      expect(PixivLibraryMergeGate.instance.hasActiveLease, isFalse);
    });

    test('hold：相关任务控制被拒、状态不变；无关任务可正常取消并保存', () async {
      final base = await newCase('fence_control');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      final manager = OnlineDownloadManager.forTesting(downloadRoot: other);
      manager.pauseAll();
      expect((await manager.enqueueJm(_jm('1'))).error, isFalse);
      final task = manager.tasks.single;
      final queueFile = File(p.join(other, 'download_queue.json'));
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(manager);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source, to: target);
      final before = await queueFile.readAsBytes();
      // 模拟该任务因共享根而变为 merge 相关（不发队列写）。
      task.chapterRoot = source;
      task.chapterDirectory = 'w';
      expect(() => manager.cancel(task.id),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(() => manager.resumeOne(task.id),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(() => manager.retry(task.id),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(() => manager.moveToFront(task.id),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(() => manager.removeAll([task.id]),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(task.paused, isTrue);
      expect(task.cancelled, isFalse);
      expect(task.completed, isFalse);
      expect(task.error, isNull);
      task.paused = false; // 测试预备：让 pauseOne/pauseSource 有可暂停状态。
      expect(() => manager.pauseOne(task.id),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(() => manager.pauseSource('jm'),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(task.paused, isFalse);
      task.paused = true;
      // 相关条目已变化：hold 锁定快照差异使队列保存被拒，文件字节不变。
      await manager.persistQueue();
      expect(await queueFile.readAsBytes(), before);
      // 回到无关根：保存/取消恢复正常（无关条目变化允许）。
      task.chapterRoot = other;
      task.chapterDirectory = 'w';
      manager.cancel(task.id);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(task.cancelled, isTrue);
      final after = jsonDecode(await queueFile.readAsString()) as List;
      expect(after, isEmpty,
          reason: '无关任务取消后队列正常保存（无进度不落盘）');
      // hold 仍有效；任务未被 fence 改写为 error/paused 以外状态。
      expect(PixivLibraryMergeGate.instance.isHoldActive, isTrue);
      expect(lease.isHoldActive, isTrue);
      await lease.release();
      expect(task.paused, isTrue);
      expect(task.completed, isFalse);
    });

    test('暂停/继续全部：存在相关任务时整体拒绝，不产生部分副作用', () async {
      final base = await newCase('fence_pause_all');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      final manager = OnlineDownloadManager.forTesting(downloadRoot: other);
      manager.pauseAll();
      expect((await manager.enqueueJm(_jm('1'))).error, isFalse);
      expect((await manager.enqueueJm(_jm('2'))).error, isFalse);
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(manager);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source, to: target);
      // hold 后模拟一个任务因共享根变为相关（fence 入队时它还是无关任务）。
      manager.tasks.first.chapterRoot = source;
      final second = manager.tasks.last;
      second.paused = false; // 仅测试预备：让 resumeAll 有可继续的无关任务。
      expect(() => manager.pauseAll(), throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(() => manager.resumeAll(), throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(second.paused, isFalse,
          reason: 'pauseAll 先整体重检：不得先暂停无关任务再被拒');
      expect(manager.tasks.first.paused, isTrue);
      await lease.release();
    });

    test('已在途的队列尾加载：先等待正常收尾，再同步升级 hold（无关任务）', () async {
      final base = await newCase('fence_tail_unrelated');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      await Directory(other).create(recursive: true);
      final writer = OnlineDownloadManager.forTesting(downloadRoot: other);
      writer.pauseAll();
      expect((await writer.enqueueJm(_jm('1'))).error, isFalse);
      await writer.persistQueue();
      writer.version.dispose();
      final queueFile = File(p.join(other, 'download_queue.json'));
      final queueBytes = await queueFile.readAsBytes();
      final loading = OnlineDownloadManager.forTesting(downloadRoot: other);
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(loading);
      final entered = Completer<void>();
      final release = Completer<void>();
      final overrides = _BlockedQueueRead(queueFile.path, entered, release);
      await IOOverrides.runWithIOOverrides(() async {
        final load = loading.loadQueue();
        await entered.future.timeout(const Duration(seconds: 10));
        final acquiring = PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
            from: source, to: target);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final gate = PixivLibraryMergeGate.instance;
        expect(gate.hasActiveLease, isTrue);
        expect(gate.isAdmissionActive, isTrue);
        expect(gate.isHoldActive, isFalse,
            reason: '在途 load 未收尾时不能升级 hold');
        // admission 已同步拦截相关新入队（不依赖 hold）。
        final relatedFolder = PixivFolder(
          root: source,
          libraryId: 'source-lib',
          id: 'root',
          name: '主目录',
          relativePath: '.',
          isDefault: true,
        );
        final blockedEnqueue = await loading.enqueuePixiv(
            _pixiv('99'), target: relatedFolder);
        expect(blockedEnqueue.error, isTrue);
        expect(blockedEnqueue.errorMessage, contains('Pixiv 库正在合并'));
        release.complete();
        await load.timeout(const Duration(seconds: 10));
        final lease = await acquiring.timeout(const Duration(seconds: 10));
        expect(lease.isHoldActive, isTrue);
        expect(loading.tasks.single.paused, isTrue);
        expect(loading.tasks.single.chapterRoot, isNull);
        expect(await queueFile.readAsBytes(), queueBytes,
            reason: 'fence 自身不得写队列');
        await lease.release();
      }, overrides);
    });

    test('已在途队列尾加载出相关未完成任务：重检命中回滚 admission，不改状态/队列', () async {
      final base = await newCase('fence_tail_related');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      await Directory(other).create(recursive: true);
      final writer = OnlineDownloadManager.forTesting(downloadRoot: other);
      writer.pauseAll();
      expect((await writer.enqueueJm(_jm('1'))).error, isFalse);
      await writer.persistQueue();
      writer.version.dispose();
      final queueFile = File(p.join(other, 'download_queue.json'));
      final payload = jsonDecode(await queueFile.readAsString()) as List;
      (payload.single as Map)['chapterRoot'] = source;
      (payload.single as Map)['chapterDirectory'] = 'w';
      await queueFile.writeAsString(jsonEncode(payload));
      final queueBytes = await queueFile.readAsBytes();
      final loading = OnlineDownloadManager.forTesting(downloadRoot: other);
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(loading);
      final entered = Completer<void>();
      final release = Completer<void>();
      final overrides = _BlockedQueueRead(queueFile.path, entered, release);
      await IOOverrides.runWithIOOverrides(() async {
        final load = loading.loadQueue();
        await entered.future.timeout(const Duration(seconds: 10));
        final acquiring = PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
            from: source, to: target);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        release.complete();
        await load.timeout(const Duration(seconds: 10));
        await expectLater(
          acquiring.timeout(const Duration(seconds: 10)),
          throwsA(isA<PixivLibraryMergeBlocked>()),
        );
        final gate = PixivLibraryMergeGate.instance;
        expect(gate.hasActiveLease, isFalse);
        expect(gate.isAdmissionActive, isFalse);
        expect(gate.isHoldActive, isFalse);
        final task = loading.tasks.single;
        expect(task.paused, isTrue);
        expect(task.completed, isFalse);
        expect(task.error, isNull);
        expect(task.cancelled, isFalse);
        expect(task.chapterRoot, source);
        expect(await queueFile.readAsBytes(), queueBytes,
            reason: '重检命中回滚不得改队列/任务');
      }, overrides);
    });

    test('admission 前已接受的相关入队：tail 正常收尾，重检命中后回滚并保留任务', () async {
      final base = await newCase('fence_tail_enqueue');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      await Directory(source).create(recursive: true);
      final manager = OnlineDownloadManager.forTesting(downloadRoot: other);
      manager.pauseAll();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(manager);
      // 令通用下载根候选命中合并源根：该 JM 任务属于相关任务。
      appdata.settings[22] = source;
      // 先同步入链（尚未 await），再立刻取得合并租约：enqueue 属于 admission
      // 前已接受的写者，必须让它正常完成 tail，随后由同步重检命中并回滚。
      final enqueue = manager.enqueueJm(_jm('5'));
      final acquiring = PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source, to: target);
      final enqueued = await enqueue.timeout(const Duration(seconds: 10));
      expect(enqueued.error, isFalse);
      await expectLater(
        acquiring.timeout(const Duration(seconds: 10)),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      final gate = PixivLibraryMergeGate.instance;
      expect(gate.hasActiveLease, isFalse);
      expect(gate.isAdmissionActive, isFalse);
      expect(gate.isHoldActive, isFalse);
      final task = manager.tasks.single;
      expect(task.taskId, 'jm5');
      expect(task.paused, isTrue);
      expect(task.error, isNull);
      expect(task.completed, isFalse);
      final stored = jsonDecode(await File(p.join(other, 'download_queue.json'))
          .readAsString()) as List;
      expect(stored.length, 1,
          reason: '已接受入队的正常队列保存不被 fence 回滚/丢弃');
    });

    test('hold 期间无关 activeRun 正常完成、写记录并保存队列；相关根被守卫', () async {
      final base = await newCase('fence_active_run');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      await Directory(other).create(recursive: true);
      final entered = Completer<void>();
      final unblock = Completer<void>();
      final manager = OnlineDownloadManager.forTesting(
        downloadRoot: other,
        chapterLoader: (_, __, ___, ____) async =>
            const Res(<String>['https://offline.invalid/page.jpg']),
        chapterFileWriter: (_, __, file, ___) async {
          if (!entered.isCompleted) entered.complete();
          await unblock.future;
          await file.writeAsBytes(<int>[1, 2, 3], flush: true);
        },
      );
      final enqueued = await manager.enqueueJm(_jm('7'));
      expect(enqueued.error, isFalse);
      await entered.future.timeout(const Duration(seconds: 10));
      final task = manager.tasks.single;
      final queueFile = File(p.join(other, 'download_queue.json'));
      final beforeHold = await queueFile.readAsBytes();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(manager);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source, to: target);
      expect(lease.isHoldActive, isTrue);
      expect(task.completed, isFalse);
      expect(await queueFile.readAsBytes(), beforeHold,
          reason: 'fence 不写队列；无关在飞任务可改队列但不来自 fence');
      unblock.complete();
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!task.completed && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(task.completed, isTrue,
          reason: '无关 activeRun 在 hold 期间仍可完成（不被 pause/拒绝写）');
      expect(task.error, isNull);
      expect(PixivLibraryMergeGate.instance.isHoldActive, isTrue);
      await manager.persistQueue();
      final stored = jsonDecode(await queueFile.readAsString()) as List;
      expect(stored, isEmpty, reason: '无关任务完成后的正常保存成功');
      final db = sqlite3.open(p.join(other, 'download.db'), mode: OpenMode.readOnly);
      try {
        final rows = db.select('select id from download;');
        expect(rows.map((row) => row['id']), contains('jm7'));
      } finally {
        db.dispose();
      }
      // 命中相关根的下载记录写入由 gate 拒绝（不写源/目标库）。
      expect(
        () => PixivLibraryMergeGate.ensureWritersAllowed(source,
            operation: 'probe'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      await lease.release();
      expect(task.completed, isTrue);
    });

    test('fixDirectoryNames：命中相关根拒绝、无关根照常', () async {
      final base = await newCase('fence_fix_names');
      final source = p.join(base.path, 'source');
      final target = p.join(base.path, 'target');
      final other = p.join(base.path, 'other');
      await Directory(other).create(recursive: true);
      final manager = OnlineDownloadManager.forTesting(downloadRoot: other);
      manager.pauseAll();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(manager);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source, to: target);
      // 令 effectivePixivDownloadRoot 命中受保护源根：fixDirectoryNames 必须拒绝。
      appdata.settings[146] = source;
      await expectLater(
        manager.fixDirectoryNames(),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      appdata.settings[146] = other;
      final result = await manager.fixDirectoryNames();
      expect(result.fixed, 0);
      await lease.release();
    });
  });

  group('既有写入口封闭：download / trash', () {
    test('DownloadManager 三个写核与公共删除命中根拒绝，无关根照常', () async {
      final base = await newCase('download_guard');
      final dlRoot = p.join(base.path, 'download_root');
      final destination = p.join(base.path, 'destination');
      final otherRoot = p.join(base.path, 'other_root');
      await Directory(dlRoot).create(recursive: true);
      appdata.settings[22] = dlRoot;
      final dm = DownloadManager();
      await dm.init();
      dm.upsertDbRecordOnly(_downloadedComic('1'), 'dir-1');
      expect(dm.isExists('1'), isTrue);
      final dbBytesBefore = await File(p.join(dlRoot, 'download.db')).readAsBytes();
      final fence = _AcceptingFence();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(fence);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: dlRoot, to: destination);
      expect(() => dm.upsertDbRecordOnly(_downloadedComic('2'), 'dir-2'),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(() => dm.deleteDbRecordOnly('1'),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      await expectLater(dm.deletePermanentlyByIds(['1']),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      final episodeError = await dm.deleteEpisode(_downloadedComic('1'), 0);
      expect(episodeError, isNotNull);
      expect(episodeError, contains('Pixiv'));
      expect(dm.isExists('1'), isTrue);
      expect(dm.isExists('2'), isFalse);
      expect(await File(p.join(dlRoot, 'download.db')).readAsBytes(),
          dbBytesBefore,
          reason: '被拒的写核/公共删除不得改 DB 字节或文件');
      // 设置写入函数（下载根设置）在合并审计下也拒绝。
      final writeRoot = debugDownloadMigrationWriteDownloadRoot;
      expect(writeRoot, isNotNull);
      await expectLater(writeRoot!(p.join(base.path, 'elsewhere')),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(appdata.settings[22], dlRoot);
      // 无关根（settings[22] 指向合并之外）照常可写/可删。
      appdata.settings[22] = otherRoot;
      await dm.init();
      dm.upsertDbRecordOnly(_downloadedComic('3'), 'dir-3');
      expect(dm.isExists('3'), isTrue,
          reason: 'hold 期间无关根写入不得被整体拒绝');
      dm.deleteDbRecordOnly('3');
      expect(dm.isExists('3'), isFalse);
      await lease.release();
      dm.dispose();
    });

    test('回收站永久删除/恢复/来源元数据更新命中根拒绝，文件与回收站记录保留', () async {
      final base = await newCase('trash_guard');
      final sourceRoot = p.join(base.path, 'source');
      final targetRoot = p.join(base.path, 'target');
      final original = p.join(sourceRoot, 'work1');
      final trashed = p.join(sourceRoot, '.picakeep_trash', 'rec1');
      final sourceDb = p.join(sourceRoot, 'download.db');
      await Directory(trashed).create(recursive: true);
      final kept = File(p.join(trashed, '001.jpg'));
      await kept.writeAsBytes(<int>[9, 8, 7]);
      final sourceDbFile = File(sourceDb);
      await sourceDbFile.writeAsBytes(<int>[1, 2, 3, 4]);
      final record = LocalTrashRecordData(
        id: 'rec1',
        state: localTrashStateTrashed,
        itemKind: 'comic',
        itemId: 'work1',
        title: 'T',
        subtitle: '',
        cover: '',
        sourceLabel: 'local',
        originalPath: original,
        trashedPath: trashed,
        deletedAtMillis: 1,
        sizeBytes: 3,
        snapshotJson: '{}',
        sourceDbPath: sourceDb,
        sourceDbId: 'work1',
        sourceDirectory: 'work1',
      );
      await LocalTrashStore.instance.upsert(record);
      final fence = _AcceptingFence();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(fence);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: sourceRoot, to: targetRoot);
      await expectLater(
        TrashManager.instance.permanentlyDeleteTrashItem('rec1'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(await LocalTrashStore.instance.find('rec1'), isNotNull);
      expect(await kept.exists(), isTrue);
      await expectLater(
        TrashManager.instance.restoreLocalItem('rec1'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(await LocalTrashStore.instance.find('rec1'), isNotNull);
      expect(await kept.exists(), isTrue);
      expect(await Directory(original).exists(), isFalse);
      await expectLater(
        TrashManager.instance.updateSourceDbRowMetadata(
          sourceDbPath: sourceDb,
          sourceDbId: 'work1',
          newTitle: 'x',
          newSubtitle: 'y',
          newJson: '{}',
        ),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(await sourceDbFile.readAsBytes(), <int>[1, 2, 3, 4]);
      // 无关根上的来源元数据更新照常（真实 sqlite 写入）。
      final otherDb = p.join(base.path, 'other', 'download.db');
      await Directory(p.dirname(otherDb)).create(recursive: true);
      final db = sqlite3.open(otherDb);
      try {
        db.execute(
            'create table download(id text primary key, title text, subtitle text, time int, directory text, size int, json text)');
        db.execute(
            "insert into download values('w','old','s',0,'d',0,'{}')");
      } finally {
        db.dispose();
      }
      final updated = await TrashManager.instance.updateSourceDbRowMetadata(
        sourceDbPath: otherDb,
        sourceDbId: 'w',
        newTitle: 'new',
        newSubtitle: 's2',
        newJson: '{"a":1}',
      );
      expect(updated, isTrue);
      final check = sqlite3.open(otherDb, mode: OpenMode.readOnly);
      try {
        final row = check.select("select title from download where id='w'").single;
        expect(row['title'], 'new');
      } finally {
        check.dispose();
      }
      await lease.release();
      await LocalTrashStore.instance.delete('rec1');
    });
  });

  group('导出与 Venera 写入口', () {
    DownloadExportRequest exportRequest(DownloadExportDirectorySource source) {
      return DownloadExportRequest(
        descriptor: DownloadExportDescriptor(title: '导出测试'),
        source: source,
      );
    }

    test('exportAndDeliver：源/工作区/交付目标命中根拒绝，无关导出照常', () async {
      final base = await newCase('export_guard');
      final sourceRoot = p.join(base.path, 'source');
      final targetRoot = p.join(base.path, 'target');
      await Directory(sourceRoot).create(recursive: true);
      final image = File(p.join(sourceRoot, '001.jpg'));
      await image.writeAsBytes(<int>[1, 2, 3, 4]);
      final unrelatedRoot = p.join(base.path, 'unrelated');
      await Directory(unrelatedRoot).create(recursive: true);
      await File(p.join(unrelatedRoot, '001.jpg')).writeAsBytes(<int>[5, 6]);
      final fence = _AcceptingFence();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(fence);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: sourceRoot, to: targetRoot);
      const service = DownloadExportService();
      final fields = DownloadExportFieldConfiguration.defaults();
      final blockedSink = _CapturingExportSink();
      final blocked = await service.exportAndDeliver(
        requests: [
          exportRequest(DownloadExportDirectorySource(
            rootPath: sourceRoot,
            episodeFiles: {
              0: [image.path]
            },
            episodeNames: const ['1'],
          ))
        ],
        fields: fields,
        includeContent: true,
        sink: blockedSink,
      );
      expect(blocked.status, DownloadExportResultStatus.failure);
      expect(blockedSink.deliveries, 0, reason: '命中源根不得开始导出/交付');
      // 交付目标（带路径能力的 sink）命中根：在不写入前拒绝。
      final unrelatedDir = DownloadExportDirectorySource(
        rootPath: unrelatedRoot,
        episodeFiles: {
          0: [p.join(unrelatedRoot, '001.jpg')]
        },
      );
      final pathSink = _PathAwareExportSink([p.join(sourceRoot, 'out.zip')]);
      final targetBlocked = await service.exportAndDeliver(
        requests: [exportRequest(unrelatedDir)],
        fields: fields,
        includeContent: true,
        sink: pathSink,
      );
      expect(targetBlocked.status, DownloadExportResultStatus.failure);
      expect(pathSink.deliveries, 0);
      // 工作区落在相关根也拒绝（不创建任何导出目录）。
      final workspaceSink = _CapturingExportSink();
      final workspaceBlocked = await service.exportAndDeliver(
        requests: [exportRequest(unrelatedDir)],
        fields: fields,
        includeContent: false,
        sink: workspaceSink,
        tempRoot: Directory(sourceRoot),
      );
      expect(workspaceBlocked.status, DownloadExportResultStatus.failure);
      expect(workspaceSink.deliveries, 0);
      // 无关源 + 根外工作区 + 无路径 sink：正常导出交付。
      final okSink = _CapturingExportSink();
      final ok = await service.exportAndDeliver(
        requests: [exportRequest(unrelatedDir)],
        fields: fields,
        includeContent: true,
        sink: okSink,
        tempRoot: Directory(p.join(base.path, 'tmp')),
      );
      expect(ok.status, DownloadExportResultStatus.success);
      expect(okSink.deliveries, 1);
      await lease.release();
    });

    test('Venera 暂存库/匹配写回/搬迁命中根拒绝且不写库/文件', () async {
      final base = await newCase('venera_guard');
      final sourceRoot = p.join(base.path, 'source');
      final targetRoot = p.join(base.path, 'target');
      await Directory(sourceRoot).create(recursive: true);
      final stagingFile = File(p.join(sourceRoot, 'cover.jpg'));
      await stagingFile.writeAsBytes(<int>[1, 2, 3]);
      final markerDb = File(p.join(sourceRoot, 'download.db'));
      final fence = _AcceptingFence();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(fence);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: sourceRoot, to: targetRoot);
      await expectLater(
        VeneraImportStaging.build(
            rootPath: sourceRoot, coverageIndex: const {}),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(markerDb.existsSync(), isFalse,
          reason: '命中根时不得建 download.db/写标记表');
      final writer = VeneraMatchWriter();
      final matchResult = writer.writeDownload(
        rootPath: sourceRoot,
        entryId: 'entry',
        writeback: const VeneraMatchDownloadWriteback(
            sourceKey: 'pixiv', comicId: '42'),
      );
      expect(matchResult.ok, isFalse);
      expect(matchResult.errorMessage, contains('Pixiv'));
      expect(markerDb.existsSync(), isFalse);
      final engine = VeneraMoveEngine(
          stagingRoot: sourceRoot, targetRoot: targetRoot);
      final moved = await engine.moveAll();
      expect(moved.totalEntries, 0);
      expect(moved.warnings.join(), contains('Pixiv'));
      final single = await engine.moveById('entry');
      expect(single.status, VeneraMoveEntryStatus.failed);
      expect(single.reason, contains('Pixiv'));
      expect(await stagingFile.exists(), isTrue);
      expect(await Directory(targetRoot).exists(), isFalse);
      await lease.release();
    });
  });

  group('本地库扫描/缓存/设置/封面 scope', () {
    test('扫描：hold 时跳过合并根、其它来源继续；release 后恢复扫描', () async {
      final base = await newCase('scan_barrier');
      final sourceRoot = p.join(base.path, 'source');
      final targetRoot = p.join(base.path, 'target');
      final otherRoot = p.join(base.path, 'other');
      for (final entry in {
        p.join(sourceRoot, 'src_album'): 1,
        p.join(otherRoot, 'other_album'): 2,
      }.entries) {
        await Directory(entry.key).create(recursive: true);
        await File(p.join(entry.key, '001.jpg'))
            .writeAsBytes(List<int>.filled(entry.value, 1));
      }
      appdata.settings[localComicPathsSettingIndex] =
          encodeLocalComicPathList([sourceRoot, otherRoot]);
      final manager = LocalLibraryManager.instance;
      await manager.refresh();
      final allBefore = await manager.getAll();
      expect(allBefore.any((item) => item.fileSystemPath == p.join(sourceRoot, 'src_album')),
          isTrue);
      expect(allBefore.any((item) => item.fileSystemPath == p.join(otherRoot, 'other_album')),
          isTrue);
      final fence = _AcceptingFence();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(fence);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: sourceRoot, to: targetRoot);
      await manager.refresh();
      final during = await manager.getAll();
      expect(
          during.any((item) =>
              item.fileSystemPath == p.join(sourceRoot, 'src_album')),
          isFalse,
          reason: '合并根必须跳过，不发布其扫描结果');
      expect(
          during.any((item) =>
              item.fileSystemPath == p.join(otherRoot, 'other_album')),
          isTrue,
          reason: '不相干的其它来源照常扫描');
      final sources = await manager.getSources();
      expect(sources.any((s) => p.equals(s.path, sourceRoot)), isFalse);
      await lease.release();
      await manager.refresh();
      final restored = await manager.getAll();
      expect(
          restored.any((item) =>
              item.fileSystemPath == p.join(sourceRoot, 'src_album')),
          isTrue);
    });

    test('rescan 不在合并根补录 download.db；设置写/缓存写命中根被拒', () async {
      final base = await newCase('rescan_guard');
      final sourceRoot = p.join(base.path, 'source');
      final targetRoot = p.join(base.path, 'target');
      await Directory(p.join(sourceRoot, 'orphan')).create(recursive: true);
      await File(p.join(sourceRoot, 'orphan', '001.jpg'))
          .writeAsBytes(<int>[1, 2, 3]);
      // 有 download 表但无记录：rescan 会补录 orphan；冻结期必须跳过且不写文件。
      final seed = PixivLibrary.openDownloads(sourceRoot);
      seed.execute('create table if not exists download (id text primary key, title text, subtitle text, time int, directory text, size int, json text)');
      seed.dispose();
      final dbFile = File(p.join(sourceRoot, 'download.db'));
      final bytesBefore = await dbFile.readAsBytes();
      appdata.settings[localComicPathsSettingIndex] =
          encodeLocalComicPathList([sourceRoot]);
      final manager = LocalLibraryManager.instance;
      final fence = _AcceptingFence();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(fence);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: sourceRoot, to: targetRoot);
      // 设置写命中合并根：拒绝且设置不变。
      final beforeSettings = List<String>.of(appdata.settings);
      await expectLater(
        manager.setConfiguredLocalComicPaths([sourceRoot, targetRoot]),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      await expectLater(
        manager.setCollectionShellEnabledForLocalComicPath(sourceRoot, true),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(appdata.settings, beforeSettings);
      final count = await manager.rescan();
      expect(count, 0);
      expect(await dbFile.readAsBytes(), bytesBefore,
          reason: '冻结期不得在源根补录/创建 download.db');
      await manager.refresh();
      expect(
          (await manager.getAll()).any((item) =>
              (item.fileSystemPath ?? '').contains(p.join(sourceRoot, 'orphan'))),
          isFalse);
      // 封面 owner scope 保护可观察：源/目标根与 folder 路径 scope 在保护集合内。
      final scopes = pixivLibraryMergeGuardedCoverScopes();
      expect(scopes, contains(coverOwnerDatabaseScope(sourceRoot)));
      expect(scopes, contains(coverOwnerDatabaseScope(targetRoot)));
      final identity = CoverIdentity.local('11111111-1111-4111-8111-111111111111');
      final sourceId =
          'local:${coverOwnerDatabaseScope(sourceRoot)}:${identity.key}';
      // 受保护 scope 的派生发布返回 no-op，不真正写缓存。
      final prepared = await CoverCache.instance
          .prepareLocalDerivative(identity, sourceId: sourceId);
      await prepared(p.join(base.path, 'must_not_exist.png'));
      expect(await Directory(base.path).list().where((e) =>
          e.path.contains('must_not_exist')).toList(), isEmpty);
      await lease.release();
      // 释放后可补录（无关/恢复后照常）。
      final afterRelease = await manager.rescan();
      expect(afterRelease, greaterThan(0));
    });

    test('封面 owner：hold 跳过公共登记/同步；merge-owner 严格登记可读回', () async {
      final base = await newCase('cover_owner');
      final sourceRoot = p.join(base.path, 'source');
      final targetRoot = p.join(base.path, 'target');
      await Directory(p.join(targetRoot, 'merge_work')).create(recursive: true);
      await File(p.join(targetRoot, 'merge_work', 'cover.jpg'))
          .writeAsBytes(<int>[1, 2, 3]);
      await Directory(p.join(targetRoot, 'public_work')).create(recursive: true);
      await File(p.join(targetRoot, 'public_work', 'cover.jpg'))
          .writeAsBytes(<int>[4, 5, 6]);
      final fence = _AcceptingFence();
      await PixivLibraryMergeGate.installAtStartup(
          dataPath: p.join(base.path, 'data'));
      PixivLibraryMergeGate.registerQueueFence(fence);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: sourceRoot, to: targetRoot);
      final manager = LocalLibraryManager.instance;
      final mergeItem = _downloadedComic('77');
      // merge-owner 专用登记绕过公共 reader/writer 自等待，并读回确认。
      final result = await manager.registerDownloadedCoverForMerge(
        mergeItem,
        rootPath: targetRoot,
        directory: 'merge_work',
      );
      expect(result.ok, isTrue, reason: result.reason);
      final mergeIdentity = downloadedCoverIdentity(mergeItem);
      expect(mergeIdentity, isNotNull);
      expect(
          isLocalCoverSourceRegistered(
              mergeIdentity!, p.join(targetRoot, 'merge_work')),
          isTrue);
      // 公共 registerDownloadedCover 命中 hold 根时跳过（不改 owner）。
      final publicItem = _downloadedComic('78');
      await manager.registerDownloadedCover(
        publicItem,
        rootPath: targetRoot,
        directory: 'public_work',
      );
      expect(
          isLocalCoverSourceRegistered(
              downloadedCoverIdentity(publicItem)!,
              p.join(targetRoot, 'public_work')),
          isFalse);
      // 公共封面同步在 hold 时跳过（不等待、不抛、不发布）。
      await manager.synchronizeCoverOwners().timeout(const Duration(seconds: 5));
      await manager
          .synchronizeTrashCoverOwners()
          .timeout(const Duration(seconds: 5));
      await lease.release();
    });
  });

  group('本地服务管理动作', () {
    test('单条/批量移入回收站与直接删除在 hold 下拒绝；恢复/清空同样保留文件与条目', () async {
      final base = await newCase('server_guard');
      final customRoot = p.join(base.path, 'library');
      final workPath = p.join(customRoot, 'work1');
      await Directory(workPath).create(recursive: true);
      await File(p.join(workPath, '001.jpg')).writeAsBytes(<int>[1, 2, 3]);
      await File(p.join(workPath, 'cover.jpg')).writeAsBytes(<int>[4, 5, 6]);
      final savedOverrides = HttpOverrides.current;
      HttpOverrides.global = _RealHttpOverrides();
      final client = HttpClient();
      final server =
          PicaKeepAdminServer(configPath: p.join(base.path, 'server.data'));
      try {
        await server.start(
          config: PicaKeepServerConfig.defaults().copyWith(
            host: '127.0.0.1',
            port: 0,
            customLibraryRoots: [customRoot],
            managedDataRoot: App.dataPath,
            consolePassword: 'test-password',
          ),
        );
        final statusUrl = server.buildStatusPayload()['statusUrl'] as String;
        final baseUrl =
            statusUrl.substring(0, statusUrl.length - '/status'.length);
        final item = server.snapshot!.items.firstWhere((entry) =>
            p.equals(p.normalize(entry.path), p.normalize(workPath)));
        final itemId = item.id;
        final urlId = Uri.encodeComponent(itemId);
        // 在自定义根种一条 download.db 行：被拒的管理动作不得改 DB 行/字节。
        final serverDbFile = File(p.join(customRoot, 'download.db'));
        final seedDb = sqlite3.open(serverDbFile.path);
        try {
          seedDb.execute(
              'create table if not exists download(id text primary key, title text, subtitle text, time int, directory text, size int, json text)');
          seedDb.execute(
              "insert or replace into download values('probe','t','s',1,'work1',1,'{}')");
        } finally {
          seedDb.dispose();
        }
        final serverDbBytes = await serverDbFile.readAsBytes();
        final fence = _AcceptingFence();
        await PixivLibraryMergeGate.installAtStartup(
            dataPath: p.join(base.path, 'data'));
        PixivLibraryMergeGate.registerQueueFence(fence);
        final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
            from: customRoot, to: p.join(base.path, 'target'));
        // 单条移入回收站 / 直接删除：拒绝，文件仍在。
        final singleTrash = await _httpCall(
            client, 'POST', '$baseUrl/api/library/items/$urlId/trash');
        expect(singleTrash.status == 0 || singleTrash.status >= 400, isTrue,
            reason: singleTrash.body);
        expect(Directory(workPath).existsSync(), isTrue);
        final singleDelete = await _httpCall(
            client, 'DELETE', '$baseUrl/api/library/items/$urlId');
        expect(singleDelete.status == 0 || singleDelete.status >= 400, isTrue,
            reason: singleDelete.body);
        expect(Directory(workPath).existsSync(), isTrue);
        // 批量移入回收站 / 批量直接删除：条目失败、进程不崩、文件仍在。
        final batchTrash = await _httpCall(client, 'POST',
            '$baseUrl/api/library/items/batch-trash',
            jsonBody: {
              'itemIds': [itemId]
            });
        expect(batchTrash.status, 200, reason: batchTrash.body);
        final batchTrashBody = jsonDecode(batchTrash.body) as Map;
        expect(batchTrashBody['succeeded'], 0);
        expect(
            ((batchTrashBody['failed'] as List).single as Map)['error']
                .toString(),
            contains('Pixiv'));
        expect(Directory(workPath).existsSync(), isTrue);
        final batchDelete = await _httpCall(client, 'POST',
            '$baseUrl/api/library/items/batch-delete',
            jsonBody: {
              'itemIds': [itemId]
            });
        expect(batchDelete.status, 200, reason: batchDelete.body);
        final batchDeleteBody = jsonDecode(batchDelete.body) as Map;
        expect(batchDeleteBody['succeeded'], 0);
        expect(
            ((batchDeleteBody['failed'] as List).single as Map)['error']
                .toString(),
            contains('Pixiv'));
        expect(Directory(workPath).existsSync(), isTrue);
        expect(await serverDbFile.readAsBytes(), serverDbBytes,
            reason: '被拒的管理动作不得改 download.db 行/字节');
        final rowCheck =
            sqlite3.open(serverDbFile.path, mode: OpenMode.readOnly);
        try {
          expect(
              rowCheck.select(
                  "select count(*) as c from download where id='probe'").single['c'],
              1);
        } finally {
          rowCheck.dispose();
        }
        final trashList =
            await _httpCall(client, 'GET', '$baseUrl/api/library/trash');
        expect(trashList.status, 200, reason: trashList.body);
        expect((jsonDecode(trashList.body) as Map)['items'], isEmpty,
            reason: '被拒的移入回收站不得创建条目');
        await lease.release();
        // 释放后正常流程：单条移入回收站成功（证明并非整条路由被永久封死）。
        final okTrash = await _httpCall(
            client, 'POST', '$baseUrl/api/library/items/$urlId/trash');
        expect(okTrash.status, 200, reason: okTrash.body);
        final okTrashBody = jsonDecode(okTrash.body) as Map;
        expect(okTrashBody['ok'], isTrue);
        final entryId = (okTrashBody['item'] as Map)['id'] as String;
        expect(Directory(workPath).existsSync(), isFalse);
        // 再次 hold：服务器回收站条目恢复/彻底删除同样被拒且保留现场。
        final lease2 = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
            from: customRoot, to: p.join(base.path, 'target'));
        final restore = await _httpCall(client, 'POST',
            '$baseUrl/api/library/trash/${Uri.encodeComponent(entryId)}/restore');
        expect(restore.status == 0 || restore.status >= 400, isTrue,
            reason: restore.body);
        final purge = await _httpCall(client, 'DELETE',
            '$baseUrl/api/library/trash/${Uri.encodeComponent(entryId)}');
        expect(purge.status == 0 || purge.status >= 400, isTrue,
            reason: purge.body);
        expect(Directory(workPath).existsSync(), isFalse,
            reason: '被拒的恢复不得把目录搬回原路径');
        final trashList2 =
            await _httpCall(client, 'GET', '$baseUrl/api/library/trash');
        expect((jsonDecode(trashList2.body) as Map)['items'] as List,
            isNotEmpty,
            reason: '被拒的 purge 不得删除回收站条目');
        await lease2.release();
      } finally {
        client.close(force: true);
        await server.stop();
        HttpOverrides.global = savedOverrides;
      }
    });
  });
}
