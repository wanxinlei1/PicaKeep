import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_loader/jm_page_loader.dart';
import 'package:picakeep/foundation/image_loader/reader_image_observation.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';

import 'support/http_image_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

/// 97 §7 V1–V6：JM 在途背压。V2 是永锁红线：等待者绝不能进入 `_transfers`。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final png = syntheticHttpPng();
  late Directory root;
  late ImageDiskQuota quota;
  final savedQuota = ImageDiskQuota.overrideForTesting;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('jm_backpressure_097_');
    App.cachePath = root.path;
    quota = installTaskDiskQuota(() => [root.path]);
  });

  tearDownAll(() async {
    await quota.drain();
    ImageDiskQuota.overrideForTesting = savedQuota;
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<HttpImageFixture> serve() async {
    final fixture =
        await HttpImageFixture.start((_, __) => HttpImageReply(png));
    addTearDown(fixture.close);
    return fixture;
  }

  JmPageLoader makeLoader({
    required int maximumPending,
    Duration slotTimeout = JmPageLoader.defaultSlotTimeout,
    required JmPageRecombiner recombine,
  }) {
    final dio = directImageDio();
    addTearDown(() => dio.close(force: true));
    return JmPageLoader.forTesting(
        images: OnlineImageManager.forTesting(dio),
        recombine: recombine,
        maximumPending: maximumPending,
        slotTimeout: slotTimeout);
  }

  Future<JmLoadedPage> loadUrl(
    JmPageLoader loader,
    HttpImageFixture fixture,
    String path, {
    StreamImageAbortSignal? abortSignal,
  }) =>
      loader.load(
        url: fixture.url('/$path'),
        cacheIdentity: '097-$path',
        headers: const {},
        episodeId: 'ep-097',
        scrambleId: 'scramble-097',
        pictureName: path,
        abortSignal: abortSignal,
      );

  Future<({Uint8List bytes, String extension})> passThrough(Uint8List bytes,
          {required String epsId,
          required String scrambleId,
          required String pictureName,
          String originalExtension = '.png',
          int? maximumWorkingBytes}) async =>
      (bytes: png, extension: 'png');

  test('V1 超限的第三个页等待前两个完成后成功，不抛 queueFull', () async {
    final fixture = await serve();
    final loader = makeLoader(maximumPending: 2, recombine: passThrough);
    final pages = await Future.wait([
      loadUrl(loader, fixture, 'v1-a.png'),
      loadUrl(loader, fixture, 'v1-b.png'),
      loadUrl(loader, fixture, 'v1-c.png'),
    ]).timeout(const Duration(seconds: 5));
    expect(pages, hasLength(3));
    expect(loader.debugCreatedTransferCount, 3);
    expect(loader.debugAdmissionSlotCount, 0);
    expect(loader.debugPendingTransferCount, 0);
    expect(fixture.requests, hasLength(3));
    for (final page in pages) {
      page.release();
    }
  });

  test('V2 红线：maximumPending=1 时 5 个等待者期间 _transfers 恒为 1', () async {
    final fixture = await serve();
    final gate = Completer<void>();
    final entered = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    var recombined = 0;
    final loader = makeLoader(
        maximumPending: 1,
        recombine: (bytes,
            {required epsId,
            required scrambleId,
            required pictureName,
            originalExtension = '.png',
            int? maximumWorkingBytes}) async {
          recombined++;
          if (!entered.isCompleted) entered.complete();
          await gate.future;
          return (bytes: png, extension: 'png');
        });
    final first = loadUrl(loader, fixture, 'v2-hold.png');
    await entered.future.timeout(const Duration(seconds: 5));
    expect(loader.debugPendingTransferCount, 1);
    expect(loader.debugAdmissionSlotCount, 1);
    final waiting = <Future<JmLoadedPage>>[
      for (var i = 0; i < 5; i++) loadUrl(loader, fixture, 'v2-wait-$i.png'),
    ];
    // Give every waiter several event-loop turns to park in `_acquireSlot`.
    for (var turn = 0; turn < 12; turn++) {
      await Future<void>.delayed(Duration.zero);
      expect(loader.debugPendingTransferCount, 1,
          reason: '等待者绝不许进入 _transfers（第 $turn 轮）');
      expect(loader.debugAdmissionSlotCount, 1, reason: '等待者绝不许占名额（第 $turn 轮）');
    }
    expect(recombined, 1, reason: '等待者尚未开始任何一页的真实工作');
    gate.complete();
    final pages = await Future.wait([first, ...waiting])
        .timeout(const Duration(seconds: 10));
    expect(pages, hasLength(6));
    for (final page in pages) {
      page.release();
    }
    expect(loader.debugAdmissionSlotCount, 0);
    expect(loader.debugPendingTransferCount, 0);
  });

  test('V3 同一 key 的两个消费者共享一个 transfer、只占一个名额', () async {
    final fixture = await serve();
    final gate = Completer<void>();
    final entered = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final loader = makeLoader(
        maximumPending: 4,
        recombine: (bytes,
            {required epsId,
            required scrambleId,
            required pictureName,
            originalExtension = '.png',
            int? maximumWorkingBytes}) async {
          if (!entered.isCompleted) entered.complete();
          await gate.future;
          return (bytes: png, extension: 'png');
        });
    final first = loadUrl(loader, fixture, 'v3-shared.png');
    await entered.future.timeout(const Duration(seconds: 5));
    final second = loadUrl(loader, fixture, 'v3-shared.png');
    await Future<void>.delayed(Duration.zero);
    expect(loader.debugAdmissionSlotCount, 1, reason: '同一 key 的第二个消费者必须复用名额');
    expect(loader.debugCreatedTransferCount, 1);
    expect(loader.debugPendingTransferCount, 1);
    gate.complete();
    final pages =
        await Future.wait([first, second]).timeout(const Duration(seconds: 5));
    expect(fixture.requests, hasLength(1));
    expect(pages[0].file.path, pages[1].file.path);
    for (final page in pages) {
      page.release();
    }
    expect(loader.debugAdmissionSlotCount, 0);
  });

  test('V4 等待中 abort：抛 ImageWorkCancelled，名额无泄漏', () async {
    final fixture = await serve();
    final gate = Completer<void>();
    final entered = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final loader = makeLoader(
        maximumPending: 1,
        recombine: (bytes,
            {required epsId,
            required scrambleId,
            required pictureName,
            originalExtension = '.png',
            int? maximumWorkingBytes}) async {
          if (!entered.isCompleted) entered.complete();
          await gate.future;
          return (bytes: png, extension: 'png');
        });
    final held = loadUrl(loader, fixture, 'v4-hold.png');
    await entered.future.timeout(const Duration(seconds: 5));
    final abort = StreamImageAbortSignal();
    final waiter = loadUrl(loader, fixture, 'v4-abort.png', abortSignal: abort);
    await Future<void>.delayed(Duration.zero);
    expect(loader.debugAdmissionSlotCount, 1);
    abort.abort();
    await expectLater(waiter.timeout(const Duration(seconds: 5)),
        throwsA(isA<ImageWorkCancelled>()));
    expect(loader.debugAdmissionSlotCount, 1, reason: '被取消的等待者不占名额，只剩持有者那一个');
    expect(loader.debugPendingTransferCount, 1);
    gate.complete();
    final page = await held.timeout(const Duration(seconds: 5));
    page.release();
    expect(loader.debugAdmissionSlotCount, 0, reason: '名额必须回到基线');
  });

  test('V5 槽位不释放时按 60s 契约的缩短档超时抛 queueFull 并标注诊断', () async {
    final fixture = await serve();
    final gate = Completer<void>();
    final entered = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final loader = makeLoader(
        maximumPending: 1,
        slotTimeout: const Duration(milliseconds: 60),
        recombine: (bytes,
            {required epsId,
            required scrambleId,
            required pictureName,
            originalExtension = '.png',
            int? maximumWorkingBytes}) async {
          if (!entered.isCompleted) entered.complete();
          await gate.future;
          return (bytes: png, extension: 'png');
        });
    final held = loadUrl(loader, fixture, 'v5-hold.png');
    await entered.future.timeout(const Duration(seconds: 5));
    final observation = ReaderImageObservation();
    Object? caught;
    await ReaderImageObservation.run(observation, () async {
      try {
        await loadUrl(loader, fixture, 'v5-timeout.png');
      } catch (error) {
        caught = error;
      }
    }).timeout(const Duration(seconds: 5));
    expect(caught, isA<ImageWorkQueueExceeded>());
    final queueError = caught! as ImageWorkQueueExceeded;
    expect(queueError.limit, 1);
    expect(
        observation.factsFor(caught!).reasonHint, ReaderImageReason.queueFull,
        reason: '超时必须带 queueFull 诊断提示');
    expect(loader.debugAdmissionSlotCount, 1);
    expect(loader.debugPendingTransferCount, 1);
    gate.complete();
    final page = await held.timeout(const Duration(seconds: 5));
    page.release();
    expect(loader.debugAdmissionSlotCount, 0, reason: '超时路径不得泄漏名额');
  });

  test('V6 入场 await 期间同 key 被另一路建好时复用，不重复建 transfer', () async {
    final fixture = await serve();
    var recombined = 0;
    final loader = makeLoader(
        maximumPending: 4,
        recombine: (bytes,
            {required epsId,
            required scrambleId,
            required pictureName,
            originalExtension = '.png',
            int? maximumWorkingBytes}) async {
          recombined++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return (bytes: png, extension: 'png');
        });
    // Both calls reach `await _acquireSlot` before either resumes; the second
    // one must re-read `_transfers` on resume and join the first transfer.
    final first = loadUrl(loader, fixture, 'v6-race.png');
    final second = loadUrl(loader, fixture, 'v6-race.png');
    final pages =
        await Future.wait([first, second]).timeout(const Duration(seconds: 5));
    expect(loader.debugCreatedTransferCount, 1, reason: '同 key 只许建一个 transfer');
    expect(fixture.requests, hasLength(1), reason: '同 key 只许发一次请求');
    expect(recombined, 1, reason: '同 key 只许重组一次');
    expect(pages[0].file.path, pages[1].file.path);
    for (final page in pages) {
      page.release();
    }
    expect(loader.debugAdmissionSlotCount, 0);
    expect(loader.debugPendingTransferCount, 0);
  });
}
