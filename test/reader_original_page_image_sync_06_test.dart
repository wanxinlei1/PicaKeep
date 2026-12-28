// 06 · §5.7 阅读器同步 provider 快路径。
//
// 真实组件 `ReaderOriginalPageImage` + 真实本地 PNG 文件 + 真实
// `OriginalReaderImageProvider`/SDK 解码/文件租约。这里只验证工厂返回形态
// （同步对象 vs 真实 Future）如何影响「安装时机」「失败阶段」和「迟到结果」，
// 不复制阅读器框架。多帧、原件校验、warm 命中不重复解码等既有保障仍由
// original_reader_image_provider_test.dart 负责，本文件只做交叉断言。
//
// 边界：这里只证明「同一进程内 SDK 已持帧」的 warm 首帧不闪占位，不证明任何
// 设备上的物理帧率或 50～100ms 级别改善；后者必须在 profile 真机单独采证。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/image_loader/original_reader_image_provider.dart';
import 'package:picakeep/foundation/image_loader/reader_image_observation.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/reader_failure_diagnostics.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;

Widget _host({
  required String resourceKey,
  required FutureOr<ImageProvider> Function(StreamImageAbortSignal) load,
  StreamImageAbortSignal? abortSignal,
  ReaderFailurePageDiagnostics? diagnostics,
  Key stateKey = const ValueKey('06-sync-page'),
}) =>
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 240,
            height: 320,
            child: reader.ReaderOriginalPageImage(
              key: stateKey,
              resourceKey: resourceKey,
              abortSignal: abortSignal,
              failureDiagnostics: diagnostics,
              loadProvider: load,
            ),
          ),
        ),
      ),
    );

/// 真实 SDK 解码/文件读取无法在假时钟上推进；每次只推进一点，让测试线程与
/// 解码线程交替，绝不调用 pumpAndSettle。
Future<void> _flush(WidgetTester tester, [int turns = 1]) async {
  for (var i = 0; i < turns; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 1));
  }
}

Future<void> _until(WidgetTester tester, bool Function() ready, String reason,
    {int rounds = 400}) async {
  for (var i = 0; i < rounds && !ready(); i++) {
    await _flush(tester);
  }
  expect(ready(), isTrue, reason: reason);
}

RawImage? _painted(WidgetTester tester) {
  for (final element in find
      .descendant(
          of: find.byType(reader.ReaderOriginalPageImage),
          matching: find.byType(RawImage))
      .evaluate()) {
    final raw = element.widget as RawImage;
    if (raw.image != null) return raw;
  }
  return null;
}

/// 引擎回调不能直接 await（假时钟不会派发）；用 pump 轮询推动它。
Future<T> _drive<T>(WidgetTester tester, Future<T> Function() operation) async {
  T? value;
  Object? error;
  StackTrace? stack;
  var done = false;
  unawaited(operation().then<void>((result) {
    value = result;
    done = true;
  }, onError: (Object e, StackTrace s) {
    error = e;
    stack = s;
    done = true;
  }));
  await _until(tester, () => done, 'engine/IO callback completes');
  if (error != null) Error.throwWithStackTrace(error!, stack!);
  return value as T;
}

/// 读真实像素的首点，用于区分不同页/不同 scope 的画面。
Future<List<int>> _firstPixel(WidgetTester tester, RawImage raw) async {
  final image = raw.image!.clone();
  try {
    final bytes = await _drive(tester,
        () => image.toByteData(format: ui.ImageByteFormat.rawStraightRgba));
    final rgba =
        bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
    return rgba.sublist(0, 4);
  } finally {
    image.dispose();
  }
}

Map<String, Object?> _decode(String text) =>
    Map<String, Object?>.from(jsonDecode(text) as Map);

/// 在 `ImageProvider.resolve` 内部（obtainKey 阶段）抛错，并在抛错处记录一个
/// **与渲染器兜底值不同**的阶段（cache）。渲染器自身只会兜底成 decode，因此
/// 只有 observation Zone 真的覆盖了 resolve，最终阶段才会是 cache。
class _FailingResolveProvider extends ImageProvider<_FailingResolveProvider> {
  _FailingResolveProvider(this.onKey);

  final void Function() onKey;

  @override
  Future<_FailingResolveProvider> obtainKey(ImageConfiguration configuration) {
    onKey();
    final error = StateError('06 resolve boundary failure');
    observeReaderImageFailure(
        ReaderImageStage.cache, error, StackTrace.current);
    return Future<_FailingResolveProvider>.error(error);
  }

  @override
  ImageStreamCompleter loadImage(
          _FailingResolveProvider key, ImageDecoderCallback decode) =>
      throw StateError('06 resolve failure must not reach loadImage');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final cache = PaintingBinding.instance.imageCache;
  final savedLogging = LogManager.recordingEnabled;
  late Directory root;
  var serial = 0;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('reader_sync_06_');
  });

  tearDownAll(() async {
    LogManager.recordingEnabled = savedLogging;
    expect(p.basename(root.path), startsWith('reader_sync_06_'));
    await root.delete(recursive: true);
  });

  setUp(() {
    cache.clear();
    cache.clearLiveImages();
    expect(ReaderPageFileLease.activeLeaseCount, 0);
  });

  tearDown(() {
    cache.clear();
    cache.clearLiveImages();
  });

  Future<File> png(int r, int g, int b) async {
    final file = File(p.join(root.path, 'page-${serial++}.png'));
    final image = img.Image(width: 24, height: 32)
      ..clear(img.ColorRgb8(r, g, b));
    await file.writeAsBytes(img.encodePng(image), flush: true);
    return file;
  }

  /// 关页后等待真实原生资源收敛：中止本次会话、丢弃 SDK 缓存条目，直到
  /// 解码器释放它的文件租约。阅读器里由 logic 持有 abort，页面自己 unmount
  /// 不会中止共享缓存，所以这里也必须显式 abort。
  Future<void> settle(
      WidgetTester tester, StreamImageAbortSignal? abort) async {
    await tester.pumpWidget(const SizedBox());
    if (abort != null && !abort.isAborted) abort.abort();
    cache.clear();
    cache.clearLiveImages();
    await _until(tester, () => ReaderPageFileLease.activeLeaseCount == 0,
        'the real file lease must drain after the SDK codec is disposed');
    expect(tester.takeException(), isNull);
  }

  // 关键回归：warm 目标下，同步工厂必须在挂载首帧就交出像素；同样的 warm
  // 目标走真实 Future 时保留真实 loading，且两种形态各只调用工厂一次。
  // 改动前（无条件 await）同步分支也会空一帧，本用例的首帧断言即为此变红。
  testWidgets('warm 同步工厂首帧出像素，真实 Future 仍走 loading 且只调用一次', (tester) async {
    final file = (await tester.runAsync(() => png(30, 120, 200)))!;
    final abort = StreamImageAbortSignal();
    addTearDown(() {
      if (!abort.isAborted) abort.abort();
    });
    var syncCalls = 0, asyncCalls = 0, fileLoads = 0;
    var syncSawZone = false;
    late OriginalReaderImageProvider syncProvider;

    FutureOr<ImageProvider> syncLoad(StreamImageAbortSignal signal) {
      syncCalls++;
      syncSawZone = syncSawZone || ReaderImageObservation.current != null;
      return syncProvider = OriginalReaderImageProvider(
        imageKey: '06-sync-warm',
        resolveFile: (_) async {
          fileLoads++;
          return file;
        },
        abortSignal: signal,
      );
    }

    FutureOr<ImageProvider> asyncLoad(StreamImageAbortSignal signal) async {
      asyncCalls++;
      return OriginalReaderImageProvider(
        imageKey: '06-sync-warm',
        resolveFile: (_) async {
          fileLoads++;
          return file;
        },
        abortSignal: signal,
      );
    }

    // 冷：真实解码，允许等待。
    await tester.pumpWidget(
        _host(resourceKey: 'warm-a', abortSignal: abort, load: syncLoad));
    await _until(tester, () => _painted(tester) != null,
        'cold page paints after its real file decode');
    expect((syncCalls, fileLoads), (1, 1));
    expect(await _firstPixel(tester, _painted(tester)!), [30, 120, 200, 255]);
    // 只卸下控件、保持同一个 abort 与 SDK 缓存：下一次挂载是真正的 warm 目标。
    await tester.pumpWidget(const SizedBox());
    await _flush(tester, 2);
    expect(cache.pendingImageCount, 0);
    final sdkKey = await syncProvider.obtainKey(ImageConfiguration.empty);
    expect(cache.containsKey(sdkKey), isTrue, reason: '卸载页面不得清掉共享 SDK 条目');

    // warm + 同步工厂：不额外 pump、不 runAsync，挂载当帧就必须有像素。
    await tester.pumpWidget(
        _host(resourceKey: 'warm-a', abortSignal: abort, load: syncLoad));
    final warmFirstFrame = _painted(tester);
    expect(warmFirstFrame, isNotNull,
        reason: '同步工厂安装后，warm 条目必须在首帧直接上屏，不能先闪占位');
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(cache.pendingImageCount, 0,
        reason: 'warm 命中不应额外发起 provider pending');
    expect((syncCalls, fileLoads), (2, 1), reason: '工厂各实际调用一次；warm 命中不得重新读原件');
    expect(syncSawZone, isTrue,
        reason: '工厂必须在 ReaderImageObservation 原诊断 Zone 内被调用');
    // helper 先 clone 这次首帧的 image，再推进引擎回调读取其像素。
    expect(await _firstPixel(tester, warmFirstFrame!), [30, 120, 200, 255],
        reason: '同步 warm 首帧必须已是当前原件的正确像素');
    await tester.pumpWidget(const SizedBox());
    await _flush(tester, 2);

    // warm + 真实 Future：保留原 await 语义，首帧是真实 loading，随后出像素。
    await tester.pumpWidget(
        _host(resourceKey: 'warm-a', abortSignal: abort, load: asyncLoad));
    expect(_painted(tester), isNull, reason: '真正的 Future 分支必须保留原 await，不得提前安装');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(asyncCalls, 1);
    await _until(tester, () => _painted(tester) != null,
        'async factory result installs after the awaited microtask');
    expect(await _firstPixel(tester, _painted(tester)!), [30, 120, 200, 255]);
    expect((asyncCalls, fileLoads), (1, 1), reason: '异步分支同样只调用一次工厂，warm 不重读原件');
    await settle(tester, abort);
  });

  // 同一 Zone 契约：工厂内部能读到 observation；provider 在 resolve 阶段
  // 抛错时，失败阶段必须取自该边界（cache），而不是渲染器在 _watch 里自己的
  // 兜底值（decode）。两者刻意不同，只有 Zone 真的覆盖了 resolve 才对得上。
  testWidgets('同步安装仍在原 observation Zone 内 resolve 并保留真实失败阶段', (tester) async {
    LogManager.recordingEnabled = true;
    final events = <Map<String, Object?>>[];
    final session = ReaderFailureDiagnosticsSession(writer: (text) {
      events.add(_decode(text));
    });
    addTearDown(session.dispose);
    addTearDown(() => LogManager.recordingEnabled = savedLogging);
    var calls = 0;
    var factoryZone = false;
    var resolveZone = false;

    await tester.pumpWidget(_host(
      resourceKey: 'zone-a',
      diagnostics: session.page(
          logicalIdentity: '06-zone',
          chapter: 1,
          page: 1,
          readingMode: 'single'),
      load: (_) {
        calls++;
        factoryZone = ReaderImageObservation.current != null;
        return _FailingResolveProvider(() => resolveZone = true);
      },
    ));
    await _until(tester, () => find.text('图片暂时无法打开，请重试').evaluate().isNotEmpty,
        'the real failure UI is reached from the resolve boundary');
    expect(calls, 1);
    expect(factoryZone, isTrue);
    expect(resolveZone, isTrue);
    final failure = events.where((e) => e['event'] == 'failure').single;
    expect(failure['stage'], 'cache',
        reason: '失败阶段来自真正抛错的 resolve 边界；渲染器兜底是 decode，'
            '只有同一 observation Zone 覆盖了 resolve 才会得到 cache');
    expect(failure['failureCount'], 1);
    expect(failure['terminal'], isTrue);
    expect(find.text('重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await settle(tester, null);
  });

  // 同步 throw 与 Future error 都走原来的失败分支：同样的 stage、同样的
  // 失败界面，也不留下悬空状态。
  testWidgets('同步抛错与 Future 报错落到同一失败阶段和失败界面', (tester) async {
    LogManager.recordingEnabled = true;
    final events = <Map<String, Object?>>[];
    final session = ReaderFailureDiagnosticsSession(writer: (text) {
      events.add(_decode(text));
    });
    addTearDown(session.dispose);
    addTearDown(() => LogManager.recordingEnabled = savedLogging);
    var syncThrows = 0, asyncThrows = 0;

    FutureOr<ImageProvider> syncThrow(StreamImageAbortSignal _) {
      syncThrows++;
      throw StateError('06 sync factory failure');
    }

    FutureOr<ImageProvider> asyncThrow(StreamImageAbortSignal _) async {
      asyncThrows++;
      throw StateError('06 async factory failure');
    }

    await tester.pumpWidget(_host(
      stateKey: const ValueKey('06-throw-sync'),
      resourceKey: 'throw-sync',
      load: syncThrow,
      diagnostics: session.page(
          logicalIdentity: '06-throw-sync',
          chapter: 1,
          page: 1,
          readingMode: 'single'),
    ));
    await _until(tester, () => find.text('重试').evaluate().isNotEmpty,
        'sync throw reaches the production failure UI');
    expect(syncThrows, 1);

    await tester.pumpWidget(_host(
      stateKey: const ValueKey('06-throw-async'),
      resourceKey: 'throw-async',
      load: asyncThrow,
      diagnostics: session.page(
          logicalIdentity: '06-throw-async',
          chapter: 1,
          page: 1,
          readingMode: 'single'),
    ));
    await _until(tester, () => find.text('重试').evaluate().isNotEmpty,
        'async throw reaches the production failure UI');
    expect(asyncThrows, 1);

    final failures = events.where((e) => e['event'] == 'failure').toList();
    expect(failures, hasLength(2));
    expect(failures.map((e) => e['stage']).toSet(), {'fetch'},
        reason: '两种工厂失败都保存原失败阶段，不得因同步/异步而分叉');
    expect(failures.every((e) => e['terminal'] == true), isTrue);
    expect(tester.takeException(), isNull);
    await settle(tester, null);
  });

  // generation/abort/dispose：被新 scope 取代的工厂结果、页面 dispose 之后
  // 才完成的工厂结果都不得回写控件树，真实文件租约仍需收敛。
  testWidgets('scope 切换与 dispose 都不会回写迟到 provider', (tester) async {
    final lateFile = (await tester.runAsync(() => png(200, 40, 40)))!;
    final currentFile = (await tester.runAsync(() => png(20, 180, 90)))!;
    final gate = Completer<ImageProvider>();
    final abort = StreamImageAbortSignal();
    addTearDown(() {
      if (!abort.isAborted) abort.abort();
    });
    var lateCalls = 0;

    await tester.pumpWidget(_host(
      resourceKey: 'scope-a',
      abortSignal: abort,
      load: (_) {
        lateCalls++;
        return gate.future;
      },
    ));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(lateCalls, 1);

    // 同一个 State 换 resourceKey：真实阅读器的 scope 切换。
    await tester.pumpWidget(_host(
      resourceKey: 'scope-b',
      abortSignal: abort,
      load: (_) => OriginalReaderImageProvider(
        imageKey: '06-scope-current',
        resolveFile: (_) async => currentFile,
        abortSignal: abort,
      ),
    ));
    await _until(tester, () => _painted(tester) != null,
        'the new scope paints its own original');
    expect(await _firstPixel(tester, _painted(tester)!), [20, 180, 90, 255]);

    // 旧 scope 的工厂在换页之后才完成：不得覆盖新画面，也不得报错。
    gate.complete(OriginalReaderImageProvider(
      imageKey: '06-scope-late',
      resolveFile: (_) async => lateFile,
      abortSignal: abort,
    ));
    await _flush(tester, 6);
    expect(_painted(tester), isNotNull);
    expect(await _firstPixel(tester, _painted(tester)!), [20, 180, 90, 255],
        reason: '被取代 scope 的迟到结果不能回写');
    expect(find.text('图片暂时无法打开，请重试'), findsNothing);
    expect(tester.takeException(), isNull);
    expect(lateCalls, 1);

    // dispose 之后才完成的工厂结果同样不得触碰已卸载的 State。
    final disposedGate = Completer<ImageProvider>();
    final disposedAbort = StreamImageAbortSignal();
    await tester.pumpWidget(_host(
      stateKey: const ValueKey('06-dispose-page'),
      resourceKey: 'scope-c',
      abortSignal: disposedAbort,
      load: (_) => disposedGate.future,
    ));
    await tester.pumpWidget(const SizedBox());
    disposedAbort.abort();
    disposedGate.complete(OriginalReaderImageProvider(
      imageKey: '06-scope-disposed',
      resolveFile: (_) async => lateFile,
      abortSignal: disposedAbort,
    ));
    await _flush(tester, 6);
    expect(tester.takeException(), isNull,
        reason: 'dispose 之后完成的工厂结果不得触发 setState 或未捕获异常');
    await settle(tester, abort);
  });
}
