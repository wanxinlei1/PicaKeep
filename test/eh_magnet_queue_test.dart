/// 磁力任务在 `OnlineDownloadManager` 里的队列 / 执行 / 暂停恢复 / 取消 / 失败
/// 全链路测试（83 步骤 7-B）。
///
/// 全部离线：注入 `_FakeMagnetEngine`（`debugMagnetEngineFactory`）与假 Dio
/// （`EhNetwork.dioFactoryOverride`），不碰真实 BT / 网络；`.torrent` 请求由
/// `_TorrentWire` 回放。锁住 ⑨~⑱ 十条契约。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/magnet_download/magnet_engine.dart';
import 'package:picakeep/foundation/magnet_download/magnet_engine_factory.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/eh_network/eh_torrent_models.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';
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

/// `.torrent` 下载的离线回放：只接受 `/get/*.torrent`，其余请求记入
/// `unexpected` 并返回 599，任何意外外呼都会让测试失败。
class _TorrentWire implements HttpClientAdapter {
  _TorrentWire(this.torrentBytes);

  final List<int>? torrentBytes;
  final List<String> unexpected = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions request,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    if (request.uri.path.startsWith('/get/') && torrentBytes != null) {
      return ResponseBody.fromBytes(torrentBytes!, 200);
    }
    unexpected.add('${request.method} ${request.uri}');
    return ResponseBody.fromString('unexpected request', 599);
  }

  @override
  void close({bool force = false}) {}
}

List<int> _fakeTorrentBytes() {
  const body = 'd8:announce20:http://ehtracker.org3:foo4:teste';
  return utf8.encode(body) + List<int>.filled(60, 0x30);
}

const String _hash = '25198ccc3cd88393897aa5c630eb95d5ec4f695e';

Gallery _gallery({String gid = '123456', String token = 'abcdef123456'}) =>
    Gallery(
      'Magnet Work',
      'doujinshi',
      '2026-12-07 00:00',
      'Author',
      4.5,
      '4.5',
      '',
      const {
        'language': ['chinese']
      },
      const [],
      null,
      false,
      'https://e-hentai.org/g/$gid/$token/',
      '20',
      20,
      const [],
      'jpg',
      1200,
      null,
    );

EhTorrentInfo _torrent({String name = 'Magnet Work [zip]'}) => EhTorrentInfo(
      hash: _hash,
      name: name,
      added: 0,
      torrentBytes: 100,
      contentBytes: 1000,
    );

/// 可编程的假引擎：记录调用顺序、可手动发快照。
///
/// [cancel] 可选地「异步」：aria2 `remove` 后要等句柄释放（真实实现里有
/// 100ms 等待），这里用 [cancelDelay] 复现那段窗口，用来验证「引擎还没释放
/// 之前不能删临时目录」。
class _FakeMagnetEngine implements MagnetEngine {
  final List<String> events = [];
  final List<MagnetTaskSpec> startSpecs = [];
  final List<int> resumeCallsAtStart = [];
  int pauseCalls = 0;
  int resumeCalls = 0;
  int cancelCalls = 0;
  int isAvailableCalls = 0;
  bool available = true;
  bool throwOnStart = false;
  Future<void> Function(MagnetTaskSpec spec)? onStart;

  /// [cancel] 在真正释放「句柄」前等待的时长（模拟 aria2 remove 后的句柄窗口）。
  Duration cancelDelay = Duration.zero;
  final List<DateTime> cancelFinishedAt = [];

  StreamController<MagnetEngineSnapshot>? _controller;
  String? _taskId;

  int get startCalls => startSpecs.length;

  @override
  Future<bool> isAvailable() async {
    isAvailableCalls++;
    return available;
  }

  /// 首帧之后把流「挂住」：置 true 后 `emit()` 走的是 `takeUntil`，测试用
  /// [releaseFirstSnapshot] 放行。
  ///
  /// 复现 G4 缺陷需要运行体**停在 await-for 里**（钩子已注册、`_running` 为 true）
  /// 时取消 —— 只要流还开着，运行体读完这一帧就会继续 await。`_running` 只在
  /// `_finishActiveTask` 里复位，因此「流还开着」就等于「这趟还没收尾」。
  bool holdFirstSnapshot = false;
  final Completer<void> _snapshotGate = Completer<void>();

  void releaseFirstSnapshot() {
    if (!_snapshotGate.isCompleted) _snapshotGate.complete();
  }

  @override
  Future<Stream<MagnetEngineSnapshot>> start(MagnetTaskSpec spec) async {
    events.add('start');
    resumeCallsAtStart.add(resumeCalls);
    startSpecs.add(spec);
    if (throwOnStart) {
      throw StateError('start failed');
    }
    _taskId = spec.taskId;
    final controller = StreamController<MagnetEngineSnapshot>();
    _controller = controller;
    final callback = onStart;
    if (callback != null) {
      await callback(spec);
    }
    return controller.stream;
  }

  void emit({
    required MagnetEngineState state,
    required int received,
    int total = 1000,
    String? errorMessage,
  }) {
    final taskId = _taskId;
    if (taskId == null) return;
    _controller?.add(MagnetEngineSnapshot(
      taskId: taskId,
      state: state,
      totalBytes: total,
      receivedBytes: received,
      uploadedBytes: 0,
      downloadSpeed: state == MagnetEngineState.completed ? 0 : 100,
      uploadSpeed: 0,
      connectedPeers: 1,
      errorMessage: errorMessage,
    ));
  }

  @override
  Future<void> pause(String taskId) async {
    pauseCalls++;
    events.add('pause');
  }

  @override
  Future<void> resume(String taskId) async {
    resumeCalls++;
    events.add('resume');
  }

  @override
  Future<void> cancel(String taskId) async {
    cancelCalls++;
    events.add('cancel');
    if (cancelDelay > Duration.zero) {
      await Future<void>.delayed(cancelDelay);
    }
    final controller = _controller;
    if (controller != null && !controller.isClosed) {
      unawaited(controller.close());
    }
    cancelFinishedAt.add(DateTime.now());
  }

  @override
  Future<void> dispose() async {
    final controller = _controller;
    if (controller != null && !controller.isClosed) {
      await controller.close();
    }
  }
}

Future<void> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 10),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时${reason == null ? '' : '：$reason'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> _waitForAsync(
  Future<bool> Function() predicate, {
  Duration timeout = const Duration(seconds: 10),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时${reason == null ? '' : '：$reason'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> _deleteTempRoot(Directory dir) async {
  for (var attempt = 0; attempt < 8; attempt++) {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
      return;
    } on FileSystemException {
      if (attempt == 7) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 100 * (attempt + 1)));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late Directory root;
  final originalPaths = PathProviderPlatform.instance;
  final managers = <OnlineDownloadManager>[];

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('pk83_queue_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    // 日志文件句柄会占住 workspace，导致 tearDownAll 删目录失败。
    LogManager.recordingEnabled = false;
  });

  tearDownAll(() async {
    EhNetwork().dioFactoryOverride = null;
    EhNetwork().cookieJar.dispose();
    // App.init 可能已打开日志文件句柄（占用 workspace），关闭后再删。
    await LogFileService.instance.dispose();
    PathProviderPlatform.instance = originalPaths;
    // 部分单例（封面账本等）可能在进程内缓存了 DB 句柄；临时目录删不掉
    // 不应让测试套件失败，交给系统临时目录回收。
    try {
      await _deleteTempRoot(workspace);
    } catch (_) {}
  });

  setUp(() async {
    root = await workspace.createTemp('case-');
  });

  tearDown(() async {
    debugMagnetEngineFactory = null;
    EhNetwork().dioFactoryOverride = null;
    for (final manager in managers) {
      manager.pauseAll();
      manager.removeAll(
          manager.tasks.map((task) => task.id).toList(growable: false));
      await manager.persistQueue();
      // 等在途 runner 真正收尾，避免 version.dispose() 之后仍被 _notify。
      await _waitFor(() => !manager.isRunningForTesting,
          timeout: const Duration(seconds: 5), reason: '等待 runner 收尾');
      manager.version.dispose();
    }
    managers.clear();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await _deleteTempRoot(root);
  });

  OnlineDownloadManager newManager() {
    final manager = OnlineDownloadManager.forTesting(downloadRoot: root.path);
    managers.add(manager);
    return manager;
  }

  void useWire(_TorrentWire wire) {
    EhNetwork().dioFactoryOverride = (options) {
      final dio = Dio(options);
      dio.httpClientAdapter = wire;
      return dio;
    };
  }

  test('⑨ 队列三字段与 downloadType=3 往返，读回保持 paused', () async {
    final manager = newManager()..handleDownloadNetworkChanged(false);
    final res = await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    expect(res.success, isTrue);
    final task = manager.tasks.single;

    expect(task.downloadType, 3);
    expect(task.totalPages, 100);
    expect(task.torrentInfoHash, _hash);
    expect(task.torrentName, 'Magnet Work [zip]');
    expect(
        task.magnetUri,
        'magnet:?xt=urn:btih:$_hash&dn=Magnet%20Work%20%5Bzip%5D'
        '&tr=http%3A%2F%2Fehtracker.org%2F123456%2Fannounce');

    await manager.persistQueue();
    final queue = File(p.join(root.path, 'download_queue.json'));
    final saved = jsonDecode(await queue.readAsString()) as List;
    final raw = Map<String, dynamic>.from(saved.single as Map);
    expect(raw['downloadType'], 3);
    expect(raw['magnetUri'], task.magnetUri);
    expect(raw['torrentInfoHash'], _hash);
    expect(raw['torrentName'], 'Magnet Work [zip]');

    final second = newManager();
    await second.loadQueue();
    final restored = second.tasks.single;
    expect(restored.downloadType, 3);
    expect(restored.magnetUri, task.magnetUri);
    expect(restored.torrentInfoHash, _hash);
    expect(restored.torrentName, 'Magnet Work [zip]');
    expect(restored.totalPages, 100);
    expect(restored.paused, isTrue);
  });

  test('⑩ 旧队列（无三字段）按 type=0 读回，不抛错', () async {
    final queue = File(p.join(root.path, 'download_queue.json'));
    await queue.parent.create(recursive: true);
    await queue.writeAsString(jsonEncode([
      {
        'sourceKey': 'ehentai',
        'galleryJson': _gallery().toJson(),
        'currentPage': 5,
        'paused': true,
      }
    ]));

    final manager = newManager();
    await manager.loadQueue();
    final task = manager.tasks.single;
    expect(task.downloadType, 0);
    expect(task.magnetUri, isNull);
    expect(task.torrentInfoHash, isNull);
    expect(task.torrentName, isNull);
    expect(task.totalPages, 20);
    expect(task.currentPage, 5);
    expect(task.paused, isTrue);
    expect(task.error, isNull);
  });

  test('⑪ type=3 缺种子字段时给出守卫错误且保留任务', () async {
    final queue = File(p.join(root.path, 'download_queue.json'));
    await queue.parent.create(recursive: true);
    await queue.writeAsString(jsonEncode([
      {
        'sourceKey': 'ehentai',
        'galleryJson': _gallery().toJson(),
        'downloadType': 3,
        'currentPage': 0,
        'paused': true,
      }
    ]));

    final manager = newManager();
    await manager.loadQueue();
    final task = manager.tasks.single;
    expect(task.downloadType, 3);
    expect(task.error, '磁力任务缺少种子信息');
    expect(task.paused, isTrue);
    expect(manager.tasks, hasLength(1));
  });

  test('⑫ 完成入库：平铺两页、download.db 一行、临时目录已删', () async {
    useWire(_TorrentWire(_fakeTorrentBytes()));
    final fake = _FakeMagnetEngine();
    debugMagnetEngineFactory = () => fake;
    fake.onStart = (spec) async {
      await Directory(spec.downloadDirectory).create(recursive: true);
      await File(p.join(spec.downloadDirectory, '1.jpg')).writeAsBytes([1, 2]);
      await File(p.join(spec.downloadDirectory, '2.jpg')).writeAsBytes([3]);
      fake.emit(
          state: MagnetEngineState.downloading, received: 500, total: 1000);
      fake.emit(
          state: MagnetEngineState.completed, received: 1000, total: 1000);
    };
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    manager.handleDownloadNetworkChanged(true);

    await _waitFor(() => task.completed || task.error != null,
        reason: '等待磁力任务完成');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');
    expect(task.error, isNull);
    expect(task.completed, isTrue);
    expect(task.currentPage, 100);

    final galleryDir = Directory(p.join(root.path, 'Magnet Work'));
    expect(await File(p.join(galleryDir.path, '1.jpg')).readAsBytes(),
        orderedEquals([1, 2]));
    expect(await File(p.join(galleryDir.path, '2.jpg')).readAsBytes(),
        orderedEquals([3]));
    expect(
        await Directory(p.join(root.path, '.magnet_temp', task.taskId))
            .exists(),
        isFalse,
        reason: '完成入库成功后必须删任务临时目录');

    final db = sqlite3.open(p.join(root.path, 'download.db'));
    try {
      final rows =
          db.select('select id, json from download where id=?', [task.taskId]);
      expect(rows, hasLength(1));
      expect(rows.single['id'], getGalleryId(_gallery().link));
      final json = Map<String, dynamic>.from(
          jsonDecode(rows.single['json'] as String) as Map);
      expect(json['pageCount'], 2);
      expect(json['galleryTitle'], 'Magnet Work');
    } finally {
      db.dispose();
    }
  });

  test('⑬ 完成后停止做种：spec.stopSeeding=true 且调用过 cancel', () async {
    useWire(_TorrentWire(_fakeTorrentBytes()));
    final fake = _FakeMagnetEngine();
    debugMagnetEngineFactory = () => fake;
    fake.onStart = (spec) async {
      await Directory(spec.downloadDirectory).create(recursive: true);
      await File(p.join(spec.downloadDirectory, '1.jpg')).writeAsBytes([1]);
      fake.emit(
          state: MagnetEngineState.completed, received: 1000, total: 1000);
    };
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    manager.handleDownloadNetworkChanged(true);

    await _waitFor(() => task.completed || task.error != null,
        reason: '等待磁力任务完成');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');
    expect(task.completed, isTrue);
    expect(fake.startSpecs.single.stopSeedingAfterComplete, isTrue);
    expect(fake.startSpecs.single.magnetUri, contains('magnet:?xt=urn:btih:'));
    expect(fake.startSpecs.single.torrentBytes, isNotNull,
        reason: '.torrent 下载成功时必须优先交给引擎');
    expect(fake.cancelCalls, greaterThanOrEqualTo(1));
  });

  test('⑭ 字节差量测速：首帧建立基线，之后两拍都是 500（不是同帧求差的 0）',
      () async {
    useWire(_TorrentWire(_fakeTorrentBytes()));
    final fake = _FakeMagnetEngine();
    debugMagnetEngineFactory = () => fake;
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    manager.handleDownloadNetworkChanged(true);
    await _waitFor(() => fake.startCalls == 1, reason: '等待引擎启动');

    // 首帧：只建立基线（receivedBytes=500），不计差量、不产生速度。
    fake.emit(state: MagnetEngineState.downloading, received: 500, total: 1000);
    await _waitFor(() => task.currentPage == 45, reason: '500/1000 应为 45%');
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(task.currentSpeed, 0, reason: '首帧只建立基线，不应产生速度');

    // 第二拍：+500 ⇒ 差量 500。
    fake.emit(
        state: MagnetEngineState.downloading, received: 1000, total: 1000);
    await _waitFor(() => task.currentPage == 90, reason: '1000/1000 应为 90%');
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(task.currentSpeed, 500, reason: '第二拍是 500 字节/秒，不是累计 1000');

    // 第三拍：再 +500 ⇒ 同样是 500，锁住「相邻快照求差」而不是「同帧求差的 0」。
    fake.emit(
        state: MagnetEngineState.downloading, received: 1500, total: 2000);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(task.currentSpeed, 500, reason: '第三拍仍是 500，不是同帧求差的 0');

    manager.cancel(task.id);
    await _waitFor(() => task.cancelled, reason: '取消任务');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');
  });

  test('⑮ 暂停保留临时目录；继续时先 resume 再 start 且目录相同', () async {
    useWire(_TorrentWire(_fakeTorrentBytes()));
    final fake = _FakeMagnetEngine();
    debugMagnetEngineFactory = () => fake;
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    manager.handleDownloadNetworkChanged(true);
    await _waitFor(() => fake.startCalls == 1, reason: '等待引擎启动');

    fake.emit(state: MagnetEngineState.downloading, received: 300, total: 1000);
    await _waitFor(() => task.currentPage == 27, reason: '300/1000 应为 27%');
    final tempDir = Directory(p.join(root.path, '.magnet_temp', task.taskId));
    expect(await tempDir.exists(), isTrue);

    manager.pauseOne(task.id);
    expect(task.paused, isTrue);
    expect(task.cancelled, isFalse);
    expect(fake.pauseCalls, greaterThanOrEqualTo(1));
    expect(await tempDir.exists(), isTrue, reason: '暂停必须保留临时目录');

    // 让运行中的 await-for 看到 paused 并收尾，再继续。
    fake.emit(state: MagnetEngineState.downloading, received: 400, total: 1000);
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待暂停收尾');
    manager.resumeOne(task.id);
    await _waitFor(() => fake.startCalls >= 2, reason: '继续后应重新 start');
    expect(fake.resumeCalls, greaterThanOrEqualTo(1));
    expect(fake.resumeCallsAtStart.last, greaterThanOrEqualTo(1),
        reason: 'resume 必须早于本次 start');
    expect(fake.startSpecs.last.downloadDirectory,
        fake.startSpecs.first.downloadDirectory);

    manager.cancel(task.id);
    await _waitFor(() => task.cancelled, reason: '取消任务');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');
  });

  test('⑯ 取消：置 cancelled、临时目录由统一入口删除、cancel 被调用', () async {
    useWire(_TorrentWire(_fakeTorrentBytes()));
    final fake = _FakeMagnetEngine();
    debugMagnetEngineFactory = () => fake;
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    manager.handleDownloadNetworkChanged(true);
    await _waitFor(() => fake.startCalls == 1, reason: '等待引擎启动');
    fake.emit(state: MagnetEngineState.downloading, received: 100, total: 1000);
    await _waitFor(() => task.currentPage == 9);

    final tempDir = Directory(p.join(root.path, '.magnet_temp', task.taskId));
    expect(await tempDir.exists(), isTrue);
    final beforeCancelCalls = fake.cancelCalls;
    manager.cancel(task.id);

    expect(task.cancelled, isTrue);
    expect(fake.cancelCalls, greaterThan(beforeCancelCalls));
    await _waitForAsync(() => tempDir.exists().then((v) => !v),
        reason: '取消后临时目录必须删除');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');
  });

  test('⑰ 引擎 error 快照：task.error 含引擎文案，临时目录保留', () async {
    useWire(_TorrentWire(_fakeTorrentBytes()));
    final fake = _FakeMagnetEngine();
    debugMagnetEngineFactory = () => fake;
    fake.onStart = (spec) async {
      await Directory(spec.downloadDirectory).create(recursive: true);
      fake.emit(
        state: MagnetEngineState.error,
        received: 100,
        errorMessage: '磁力种子出错：坏种',
      );
    };
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    manager.handleDownloadNetworkChanged(true);

    await _waitFor(() => task.error != null, reason: '等待任务报错');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');
    expect(task.error, contains('磁力种子出错：坏种'));
    expect(task.completed, isFalse);
    expect(
        await Directory(p.join(root.path, '.magnet_temp', task.taskId))
            .exists(),
        isTrue,
        reason: '失败保留临时目录供重试');
  });

  test('⑱ 重启后进度：type=3 的 totalPages 固定 100、progress≈0.9', () async {
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    task.currentPage = 90;
    await manager.persistQueue();

    final second = newManager();
    await second.loadQueue();
    final restored = second.tasks.single;
    expect(restored.downloadType, 3);
    expect(restored.totalPages, 100);
    expect(restored.currentPage, 90);
    expect(restored.progress, closeTo(0.9, 1e-9));
  });

  test('⑲ 运行中途取消：引擎收到 cancel、等它释放后才删临时目录、且不白跑新轮',
      () async {
    useWire(_TorrentWire(_fakeTorrentBytes()));
    final fake = _FakeMagnetEngine();
    // 模拟真实 aria2：remove 之后要等句柄释放才真的停写。
    fake.cancelDelay = const Duration(milliseconds: 300);
    debugMagnetEngineFactory = () => fake;
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    manager.handleDownloadNetworkChanged(true);
    await _waitFor(() => fake.startCalls == 1, reason: '等待引擎启动');

    // 首帧后把流挂住：运行体停在 await-for 里（钩子已注册、本趟未收尾）。
    fake.holdFirstSnapshot = true;
    fake.emit(state: MagnetEngineState.downloading, received: 300, total: 1000);
    await _waitFor(() => task.currentPage == 27, reason: '300/1000 应为 27%');
    final tempDir = Directory(p.join(root.path, '.magnet_temp', task.taskId));
    expect(await tempDir.exists(), isTrue);
    expect(manager.isRunningForTesting, isTrue, reason: '本趟必须还在运行中');

    // 运行中途取消：必须让引擎收到 cancel，且要等它真的释放（cancelDelay）后
    // 才删临时目录 —— 否则就是 G4 看到的「与未释放的文件句柄抢删除」。
    final cancelBeforeCancel = fake.cancelCalls;
    manager.cancel(task.id);
    expect(task.cancelled, isTrue);
    // cancel() 是同步方法，同步段内就该通知引擎（此刻本趟还在跑，钩子还在）。
    expect(fake.cancelCalls, greaterThan(cancelBeforeCancel),
        reason: '取消必须立刻通知引擎');
    // 同步段里引擎还没释放完：目录必须还在（不能抢在句柄释放前删）。
    expect(tempDir.existsSync(), isTrue,
        reason: '引擎还在释放（cancelDelay）时不能抢着删临时目录');

    // 放行流：运行体读到 cancelled 抛中断 → finally 收尾。旧实现在这里把
    // onStopRequested 置空，此后再取消就通知不到引擎。
    fake.releaseFirstSnapshot();
    await _waitFor(() => fake.cancelFinishedAt.isNotEmpty,
        reason: '引擎的 cancel 必须真的完成');
    await _waitForAsync(() => tempDir.exists().then((v) => !v),
        reason: '取消后临时目录必须最终被删除（先让引擎释放再删）');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');

    // 收尾不应把这条已取消的磁力任务再拉起一轮。
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(fake.startCalls, 1,
        reason: '收尾后不应再 start 一轮（否则等于把已取消的会话重新接回）');
    expect(task.cancelled, isTrue);
    expect(task.paused, isFalse);
    expect(manager.tasks, hasLength(1));
  });

  test('⑳ 缺字段 type3 任务 resume：error 为「磁力任务缺少种子信息」且不抛 null-check',
      () async {
    final queue = File(p.join(root.path, 'download_queue.json'));
    await queue.parent.create(recursive: true);
    await queue.writeAsString(jsonEncode([
      {
        'sourceKey': 'ehentai',
        'galleryJson': _gallery().toJson(),
        'downloadType': 3,
        'currentPage': 0,
        'paused': true,
      }
    ]));

    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.loadQueue();
    final task = manager.tasks.single;
    expect(task.downloadType, 3);
    expect(task.paused, isTrue);
    expect(task.error, '磁力任务缺少种子信息');

    // 队列守卫只写 error，并不阻止 resumeOne（同一会话内点「继续」）。
    manager.resumeOne(task.id);
    expect(task.paused, isFalse);
    await _waitFor(() => task.error != null && task.error!.isNotEmpty,
        reason: '等待执行体给出错误');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');

    expect(task.error, '磁力任务缺少种子信息');
    // 旧实现 `task.torrentInfoHash!` 会抛 "Null check operator used on a null value"。
    expect(task.error, isNot(contains('Null check')));
    expect(task.error, isNot(contains('null')));
    expect(task.completed, isFalse);
    expect(task.paused, isFalse,
        reason: '与普通失败一致：留给用户重试 / 取消，不擅自改暂停态');
    expect(manager.tasks, hasLength(1), reason: '缺字段任务不能被丢掉');
  });

  test('㉑ 首帧只建立基线：第二帧才计入差量，首秒速度不虚高', () async {
    useWire(_TorrentWire(_fakeTorrentBytes()));
    final fake = _FakeMagnetEngine();
    debugMagnetEngineFactory = () => fake;
    final manager = newManager()..handleDownloadNetworkChanged(false);
    await manager.enqueueEhentaiMagnet(_gallery(), _torrent());
    final task = manager.tasks.single;
    manager.handleDownloadNetworkChanged(true);
    await _waitFor(() => fake.startCalls == 1, reason: '等待引擎启动');

    // 首帧：300/1000。旧实现把 300 当成「这一秒的差量」，速度虚高到 300 左右。
    fake.emit(state: MagnetEngineState.downloading, received: 300, total: 1000);
    await _waitFor(() => task.currentPage == 27, reason: '300/1000 应为 27%');
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(task.currentSpeed, 0, reason: '首帧只建立基线，不应产生速度');

    // 第二帧：再 +400 ⇒ 差量 400。
    fake.emit(state: MagnetEngineState.downloading, received: 700, total: 1000);
    await _waitFor(() => task.currentPage == 63, reason: '700/1000 应为 63%');
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(task.currentSpeed, 400, reason: '第二帧差量是 400，不是累计 700');

    manager.cancel(task.id);
    await _waitFor(() => task.cancelled, reason: '取消任务');
    await _waitFor(() => !manager.isRunningForTesting, reason: '等待 runner 收尾');
  });
}
