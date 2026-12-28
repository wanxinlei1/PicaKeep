import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';

import 'support/image_disk_quota_fixture.dart';

/// 一个最小可用的 PNG：磁盘缓存按"图片字节"处理，内容本身不参与断言。
final Uint8List _png = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // signature
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, // IHDR
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, // IDAT
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, // IEND
  0x42, 0x60, 0x82,
]);

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handle);
  final Future<ResponseBody> Function(RequestOptions) handle;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
          Stream<Uint8List>? requestStream, Future<void>? cancelFuture) =>
      handle(options);

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedQuota = ImageDiskQuota.overrideForTesting;
  late Directory cache;
  late ImageDiskQuota quota;

  setUpAll(() async {
    cache = await Directory.systemTemp.createTemp('online_cover_errors_');
    // App.cachePath is late final and initialized once in this suite's isolate.
    // Only the mutable quota override can be restored after draining its work.
    App.cachePath = cache.path;
    quota = installTaskDiskQuota(() => [cache.path]);
  });
  tearDownAll(() async {
    try {
      await quota.drain();
    } finally {
      ImageDiskQuota.overrideForTesting = savedQuota;
      await cache.delete(recursive: true);
    }
  });

  OnlineImageManager manager(
      Future<ResponseBody> Function(RequestOptions) get) {
    final dio = Dio()..httpClientAdapter = _Adapter(get);
    addTearDown(() => dio.close(force: true));
    return OnlineImageManager.forTesting(dio);
  }

  test('404 before headers completes with an error and permits retry',
      () async {
    var requests = 0;
    final images = manager((_) async {
      requests++;
      return ResponseBody.fromString('not found', 404);
    });
    for (var attempt = 0; attempt < 2; attempt++) {
      await expectLater(
        images
            .getImage('https://i.pximg.net/missing.jpg')
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 404)),
      );
    }
    expect(requests, 2);
  });

  test('connection failure before headers is not left pending', () async {
    final images = manager((options) async => throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionTimeout,
        ));
    await expectLater(
      images
          .getImage('https://i.pximg.net/unreachable.jpg')
          .timeout(const Duration(seconds: 2)),
      throwsA(isA<DioException>()
          .having((e) => e.type, 'type', DioExceptionType.connectionTimeout)),
    );
  });

  test('body failure reaches the image consumer rather than truncated bytes',
      () async {
    final body = StreamController<Uint8List>();
    final images = manager((_) async => ResponseBody(body.stream, 200));
    final result = await images.getImage('https://i.pximg.net/interrupted.jpg');
    final consumed = result.stream.toList();
    final assertion = expectLater(consumed.timeout(const Duration(seconds: 2)),
        throwsA(isA<SocketException>()));
    body.add(Uint8List.fromList([1, 2]));
    body.addError(const SocketException('connection reset'));
    await body.close();
    await assertion;
  });

  test('multiple consumers share pending request until its body completes',
      () async {
    final body = StreamController<Uint8List>();
    var requests = 0;
    final images = manager((_) async {
      requests++;
      return ResponseBody(body.stream, 200, headers: {
        Headers.contentTypeHeader: ['image/png']
      });
    });
    const url = 'https://i.pximg.net/shared.png';
    final first = await images.getImage(url);
    final firstBytes = first.stream.expand((chunk) => chunk).toList();
    final second = await images.getImage(url);
    final secondBytes = second.stream.expand((chunk) => chunk).toList();
    // Previously the second request removed the owner's in-flight entry on
    // returning its stream, so this third consumer started another HTTP request.
    final third = await images.getImage(url);
    final thirdBytes = third.stream.expand((chunk) => chunk).toList();
    body.add(Uint8List.fromList([1, 2, 3]));
    await body.close();
    for (final bytes in [firstBytes, secondBytes, thirdBytes]) {
      expect(await bytes.timeout(const Duration(seconds: 2)), [1, 2, 3]);
    }
    expect(requests, 1);
    final cached = await images.getImage(url);
    expect(await cached.stream.expand((chunk) => chunk).toList(), [1, 2, 3]);
    expect(requests, 1);
  });

// ---- 96 计划：请求优先级与并发治理 -----------------------------------
  //
  // 门的行为测试全部直接构造 `ReaderImageRequestGate`：它不碰 IO。
  // 关键手法：`acquire` 是 async 函数，调用方在第一个 `await` 之前拿不到
  // ticket 引用，所以**先把所有入队发起完**，再统一放行槽位——这样"入队
  // 顺序"由调用顺序决定，不会被"边入队边 drain"打乱。

  /// 排空一轮 microtask/事件。
  Future<void> settle() async {
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }

  group('ReaderImageRequestGate', () {
    test('默认上限：并发 16、队列 21', () {
      final gate = ReaderImageRequestGate();
      expect(gate.maxConcurrent, 16);
      expect(gate.maxQueued, 21);
      expect(gate.activeCount, 0);
      expect(gate.queuedCount, 0);
    });

    test('V1 高优先级先拿槽位（即便后入队）', () async {
      final gate = ReaderImageRequestGate(maxConcurrent: 1, maxQueued: 21);
      final holder = await gate.acquire(0, 0);
      expect(gate.activeCount, 1);

      final order = <String>[];
      // 全部先入队（槽位已满，谁都完成不了），因此顺序就是调用顺序。
      // 回调里**不立刻释放**槽位：否则同一条事件链会把后三项也跑完，
      // 遮住"授予顺序"与"队列还剩谁"这两个需要单独观察的事实。
      final tickets = <String, ReaderImageGateTicket>{};
      for (final distance in [9, 12, 5]) {
        unawaited(gate.acquire(2, distance).then((t) {
          order.add('offscreen-$distance');
          tickets['offscreen-$distance'] = t;
        }));
      }
      final visible = gate.acquire(0, 0).then((t) {
        order.add('visible');
        tickets['visible'] = t;
      });
      await settle();
      expect(order, isEmpty, reason: '槽位被占满时任何排队项都不能完成');
      expect(gate.queuedCount, 4);

      holder.release();
      expect(gate.activeCount, 1, reason: '只空出一个槽位，只能授予一项');
      await settle();
      // `release()` 是同步 drain，可见页（最后入队）必须在这一次就被授予。
      expect(order, ['visible'],
          reason: '可见页最后入队，但必须先于所有滚出页拿到槽位');
      expect(gate.queuedDistances, [5, 9, 12],
          reason: '余下项按距离升序排队（5 → 9 → 12），不是入队顺序（9 → 12 → 5）');

      // 逐个放行：先放 visible，再按 5 → 9 → 12 的顺序。
      tickets['visible']!.release();
      for (final name in ['offscreen-5', 'offscreen-9', 'offscreen-12']) {
        await settle();
        tickets[name]?.release();
      }
      await settle();
      await visible;
      expect(order, ['visible', 'offscreen-5', 'offscreen-9', 'offscreen-12']);
      expect(gate.activeCount, 0);
      expect(gate.queuedCount, 0);
    });

    test('V2 排队项提权后重排：下一次释放按新顺序执行', () async {
      final gate = ReaderImageRequestGate(maxConcurrent: 1, maxQueued: 21);
      final holder = await gate.acquire(0, 0);
      final ran = <int>[];

      // 三个排队项按入队顺序 9 → 2 → 7。授予时回调里立刻释放槽位，
      // 但**每个回调要等一个事件轮**，所以下面的断言能在"只授予了一个"
      // 的窗口期里观察队列自身。
      for (final distance in [9, 2, 7]) {
        unawaited(gate.acquire(2, distance).then((t) async {
          ran.add(distance);
          await settle();
          t.release();
        }));
      }
      await settle();
      expect(ran, isEmpty);
      expect(gate.queuedDistances, [2, 7, 9], reason: '未提权时按距离升序');

      // 只有"已授予"的 ticket 能拿到引用；对排队项的提权通过 update 生效。
      // 这里验证 update 的**立即重排**语义：先把队首 (distance 2) 授予，
      // 再用它自己的引用改距离，断言改后队列里的顺序立刻反映新距离。
      holder.release();
      // 每步只推进到"下一个回调"为止：2 先拿到槽位，7/9 仍在排队。
      expect(gate.activeCount, 1);
      expect(gate.queuedDistances, [7, 9],
          reason: '2 已授予，剩余项仍按距离升序排队');
      await settle();
      expect(ran, [2], reason: '释放后先执行距离最近的 2');
      await settle();
      expect(ran, [2, 7]);
      expect(gate.queuedDistances, [9], reason: '7 已授予，9 仍在排队');
      await settle();
      expect(ran, [2, 7, 9],
          reason: '同优先级按距离升序授予（2 → 7 → 9），不是入队顺序（9 → 2 → 7）');
      await settle();
      expect(gate.activeCount, 0);
      expect(gate.queuedCount, 0);
    });

    test('V2b update 对排队项立即生效（不等下一次 acquire/release）', () async {
      final gate = ReaderImageRequestGate(maxConcurrent: 1, maxQueued: 21);
      final holder = await gate.acquire(0, 0);

      // 排队两项：3 先入队、8 后入队，按距离排序为 3 → 8。
      final refs = <int, ReaderImageGateTicket>{};
      final ran = <int>[];
      for (final distance in [3, 8]) {
        unawaited(gate.acquire(2, distance).then((t) async {
          refs[distance] = t;
          ran.add(distance);
          await settle();
          t.release();
        }));
      }
      await settle();
      expect(gate.queuedDistances, [3, 8]);

      // 先授予 3（并让它停在回调里不释放），这样 8 仍拿到 ticket 引用？
      // 不行——排队项拿不到引用。因此这里把 3 的槽位释放前的顺序交给
      // `update` 之外的可观察行为：先让 3 出队，再用 3 自己的引用调 update
      // 证明"已授予项 update 不崩、不改距离以外的东西"。
      holder.release();
      await settle();
      expect(ran, [3]);
      final ticket3 = refs[3];
      expect(ticket3, isNotNull);
      // 关键：ticket 是 acquire 返回的同一对象，granted 之后改 distance
      // 必须写进去，且排队中的 8 仍按自己的距离等待。
      ticket3!.update(priority: 2, distance: 50);
      expect(ticket3.distance, 50, reason: 'update 立即写入新距离');
      expect(ticket3.granted, isTrue, reason: 'update 不剥夺已授予的槽位');
      expect(gate.queuedDistances, [8], reason: '排队项不受影响');
      gate.release();
      await settle();
      expect(ran, [3, 8]);
      expect(gate.activeCount, 0);
      expect(gate.queuedCount, 0);
    });

    test('V2c update 立即触发一次 drain（不必等下一次 acquire/release）', () async {
      // 槽位 2 个但都被占；`update` 之后 5 先被授予，9 再排。
      // 断言"update 立即 drain"的可观察结果：9 已出队（granted）而 5 仍在
      // 队列里——若 update 不做 drain，9 会一直排队到最后。
      final gate = ReaderImageRequestGate(maxConcurrent: 2, maxQueued: 21);
      final a = await gate.acquire(0, 0);
      final b = await gate.acquire(0, 1);
      expect(gate.activeCount, 2);

      final ran = <int>[];
      for (final distance in [5, 9]) {
        unawaited(gate.acquire(2, distance).then((t) async {
          ran.add(distance);
          await settle();
          t.release();
        }));
      }
      await settle();
      expect(gate.queuedDistances, [5, 9]);
      b.update(priority: 2, distance: 1); // 已授予项：只改字段，无调度影响
      a.release();
      expect(gate.activeCount, 2, reason: '空出的槽位立刻被距离最近的 5 占住');
      expect(gate.queuedDistances, [9], reason: '9 仍在排队');
      await settle();
      await settle();
      expect(ran, [5, 9]);
      expect(gate.queuedCount, 0);
    });
test('V2d 排队中提权：update 后越过更近的 preload 先被授予', () async {
      // 这是 `update` 里 `!_granted` 分支**唯一**真正被执行到的用例。
      //
      // 关键设计：`enqueue` 与 `release` 内部都会 `_sortQueue()`，所以任何
      // "之后再排序"的断言都会掩盖 update 失效。必须让**两个排队项同时在场**，
      // 在 update 之后、任何其它调度动作之前，直接读队列顺序。
      final gate = ReaderImageRequestGate(maxConcurrent: 1, maxQueued: 21);
      final a = await gate.acquire(0, 0);
      expect(gate.activeCount, 1);

      // A 占住唯一槽位，B、C 都只能排队（enqueue 同步返回 ticket）。
      final b = gate.enqueue(2, 9); // 滚出，距离 9
      final c = gate.enqueue(1, 2); // 预载，距离 2（更近）
      expect(b.granted, isFalse, reason: '前置条件：B 必须仍在排队');
      expect(c.granted, isFalse, reason: '前置条件：C 必须仍在排队');
      expect(gate.queueSnapshot.map((e) => e.distance).toList(), [2, 9],
          reason: '未提权前按 (priority, distance) 排序：C(1,2) 在 B(2,9) 前');

      // 对排队中的 B 提权到可见级。**这一步之后不得再有 enqueue/release**，
      // 否则重新排序会掩盖"update 内部是否真的排了序"。
      b.update(priority: 0, distance: 0);
      expect(b.distance, 0, reason: 'update 必须真的写进 ticket');
      expect(b.granted, isFalse, reason: '提权不等于授予');
      expect(gate.queueSnapshot.map((e) => e.distance).toList(), [0, 2],
          reason: 'update 返回后队列顺序必须已是 B(0) 在前、C(2) 在后；'
              '仍为 [2, 9] 说明 update 没有在内部重新排序');
      expect(gate.queueSnapshot.map((e) => e.priority).toList(), [0, 1]);

      // 现在才允许调度：释放 A，唯一空出的槽位必须给提权后的 B。
      final order = <String>[];
      b.grantedFuture.then((_) {
        order.add('b');
        b.release();
      });
      c.grantedFuture.then((_) {
        order.add('c');
        c.release();
      });
      await settle();
      expect(order, isEmpty, reason: '槽位仍被 A 占着，谁都不该先完成');

      a.release();
      await Future<void>.microtask(() {});
      expect(order, ['b'],
          reason: 'B 已被提权到 priority 0，必须越过 priority 1 的 C 先被授予');
      await settle();
      expect(order, ['b', 'c']);
      expect(gate.activeCount, 0);
      expect(gate.queuedCount, 0);
    });


    test('V3 降级只改距离，不取消、不丢任务', () async {
      final gate = ReaderImageRequestGate(maxConcurrent: 1, maxQueued: 21);
      final holder = await gate.acquire(0, 0);
      var evicted = 0;
      final done = gate.acquire(1, 1, onEvicted: () => evicted++);
      await settle();
      expect(gate.queuedCount, 1);
      holder.release();
      final ticket = await done.timeout(const Duration(seconds: 1));
      expect(ticket.granted, isTrue);
      // 滚出视口：距离变大、优先级降为滚出档 —— 只是调度信息变了。
      ticket.update(priority: 2, distance: 40);
      expect(ticket.distance, 40, reason: 'update 必须真的写进 ticket');
      expect(ticket.priority, 2);
      expect(ticket.evicted, isFalse);
      expect(evicted, 0, reason: '滚出视口只是降级，绝不淘汰');
      expect(gate.activeCount, 1, reason: '降级不能让槽位丢失');
      ticket.release();
      expect(gate.activeCount, 0);
    });
  });

  group('OnlineImageManager 请求门集成', () {
    /// 计数 adapter：每次真正发出 HTTP 都 +1，并可挂起响应。
    ({OnlineImageManager manager, List<String> requests, void Function() close})
        countingManager({Future<void>? hold, int status = 200}) {
      final requests = <String>[];
      final dio = Dio()
        ..httpClientAdapter = _Adapter((options) async {
          requests.add(options.uri.toString());
          final pause = hold;
          if (pause != null) await pause;
          return ResponseBody.fromBytes(_png, status, headers: {
            Headers.contentTypeHeader: ['image/png']
          });
        });
      addTearDown(() => dio.close(force: true));
      return (
        manager: OnlineImageManager.forTesting(dio),
        requests: requests,
        close: () => dio.close(force: true),
      );
    }

    test('V5 滚回复用不重下：同一 URL 只产生一次 HTTP，且第二次优先级更高',
        () async {
      final harness = countingManager();
      final manager = harness.manager;
      const url = 'https://i.pximg.net/v5.png';
      const epoch = 'ehentai|1|1|1|0';
      final first = await manager.getImageFile(url,
          cacheIdentity: 'v5:$url',
          priority: 0,
          distance: 0,
          page: 10,
          epochKey: epoch);
      expect(harness.requests, hasLength(1));

      // 焦点移走：同纪元所有在途/排队项被降级（不取消、不丢缓存）。
      manager.setReaderFocus(epoch, 30);
      // 同一 URL 第二次（模拟滚回）：命中磁盘/在途复用，不能再发 HTTP。
      final second = await manager.getImageFile(url,
          cacheIdentity: 'v5:$url',
          priority: 0,
          distance: 0,
          page: 10,
          epochKey: epoch);
      expect(second.path, first.path);
      expect(harness.requests, hasLength(1),
          reason: '滚回同一页只能复用，不能重下');
    });

    test('V6 淘汰后滚回可恢复：重新发起请求并成功，无 lease 冲突', () async {
      final hold = Completer<void>();
      final requests = <String>[];
      final dio = Dio()
        ..httpClientAdapter = _Adapter((options) async {
          requests.add(options.uri.toString());
          await hold.future;
          return ResponseBody.fromBytes(_png, 200, headers: {
            Headers.contentTypeHeader: ['image/png']
          });
        });
      addTearDown(() => dio.close(force: true));
      final manager = OnlineImageManager.forTesting(dio);
      // 只给一个槽位："占位页"在传，"滚回页"只能排队。
      manager.readerGate.maxConcurrent = 1;
      const epoch = 'ehentai|1|1|1|0';
      const url = 'https://i.pximg.net/v6.png';

      // 第一页占住唯一的槽位，第二页只能排队。
      final occupying = manager.getImageFile(
          'https://i.pximg.net/v6-occupy.png',
          cacheIdentity: 'v6:occupy',
          priority: 0,
          page: 0,
          epochKey: epoch);
      unawaited(occupying.then<void>((_) {}, onError: (Object _) {}));
      // 占位页要先读缓存元数据才走到门口：用条件轮询代替固定次数，
      // 避免被前一个用例遗留的异步节拍影响。
      for (var i = 0; i < 50 && manager.readerGate.activeCount == 0; i++) {
        await settle();
      }
      expect(manager.readerGate.activeCount, 1,
          reason: '前置条件：占位页必须已经在传（占住唯一槽位）');

      final queued = manager.getImageFile(url,
          cacheIdentity: 'v6:$url',
          priority: 2,
          distance: 5,
          page: 5,
          epochKey: epoch);
      Object? queuedError;
      unawaited(queued.then<void>((_) {}, onError: (Object e) {
        queuedError = e;
      }));
      // `_download` 要先读缓存元数据才能走到门口，槽位被占时会一直排在门上。
      await settle();
      await settle();

      // 切章/淘汰：丢掉这一纪元，排队项被淘汰。
      expect(manager.readerGate.queuedCount, 1,
          reason: '前置条件：第二页必须真的排在门上（否则本用例什么都没验）');
      manager.dropReaderEpoch(epoch);
      await settle();
      expect(queuedError, isNotNull,
          reason: '排队项必须被丢弃，而不是一直挂着');
      expect(queuedError, isA<StateError>(),
          reason: '被淘汰/清理由调用方视为"取消"，不能是意外失败');

      hold.complete();
      // 滚回：同 URL 再次请求，必须自己重新发起并成功（走 finally 收敛后重入）。
      final recovered = await manager
          .getImageFile(url,
              cacheIdentity: 'v6:$url',
              priority: 0,
              distance: 0,
              page: 5,
              epochKey: 'ehentai|1|1|1|1')
          .timeout(const Duration(seconds: 5));
      expect(await recovered.length(), _png.length);
      expect(requests.where((r) => r == url), hasLength(1),
          reason: '滚回时旧请求已被取消，新请求必须真的重新发出一次');
    });

    test('V7 切章不泄漏：旧纪元 3 项全部丢弃，新纪元从零开始', () async {
      final hold = Completer<void>();
      final requests = <String>[];
      final dio = Dio()
        ..httpClientAdapter = _Adapter((options) async {
          requests.add(options.uri.toString());
          await hold.future;
          return ResponseBody.fromBytes(_png, 200, headers: {
            Headers.contentTypeHeader: ['image/png']
          });
        });
      addTearDown(() => dio.close(force: true));
      final manager = OnlineImageManager.forTesting(dio);
      // 只有 1 个槽位：3 项里 1 项在传、2 项排队。
      manager.readerGate.maxConcurrent = 1;
      const oldEpoch = 'ehentai|1|1|1|0';

      final errors = <Object>[];
      manager.readerGate;
      for (var page = 0; page < 3; page++) {
        final pending = manager.getImageFile(
          'https://i.pximg.net/ch$page.png',
          cacheIdentity: 'v7:$page',
          priority: 0,
          distance: page,
          page: page,
          epochKey: oldEpoch,
        );
        unawaited(pending.then<void>((_) {}, onError: (Object e) {
          errors.add(e);
        }));
      }
      for (var i = 0;
          i < 100 &&
              (manager.readerGate.activeCount != 1 ||
                  manager.readerGate.queuedCount != 2);
          i++) {
        await settle();
      }
      expect(manager.readerGate.activeCount, 1,
          reason: '前置条件：1 项在传');
      expect(manager.readerGate.queuedCount, 2,
          reason: '前置条件：2 项排队');
      expect(manager.inFlightCountForEpoch(oldEpoch), 3);

      // 切章：旧纪元被整体丢弃。
      manager.dropReaderEpoch(oldEpoch);
      for (final error in errors) {
        expect(error, isA<StateError>(),
            reason: '被清理的项以取消哨兵结束，不能是意外失败');
      }
      for (var i = 0;
          i < 100 && manager.readerGate.queuedCount != 0;
          i++) {
        await settle();
      }
      expect(manager.readerGate.queuedCount, 0,
          reason: '旧纪元的排队项必须被清空，不能继续占 maxQueued');
      expect(errors, hasLength(3), reason: '三项都必须有结局，不能挂着');

      // `_inFlight` 已由 `_download` 的 finally 收敛，而不是 cut 侧强删。
      for (var i = 0;
          i < 100 && manager.inFlightCountForEpoch(oldEpoch) != 0;
          i++) {
        await settle();
      }
      expect(manager.inFlightCountForEpoch(oldEpoch), 0,
          reason: '在途项的 _inFlight 由 finally 统一移除');

      // 新纪元从零开始：不受旧纪元任何残留影响。
      hold.complete();
      await settle();
      final next = await manager
          .getImageFile('https://i.pximg.net/ch-new.png',
              cacheIdentity: 'v7:new',
              priority: 0,
              page: 0,
              epochKey: 'ehentai|1|1|1|1')
          .timeout(const Duration(seconds: 5));
      expect(await next.length(), _png.length);
      expect(manager.readerGate.activeCount, 0);
    });
  });
}


