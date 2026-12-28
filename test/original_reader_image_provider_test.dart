import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/foundation/def.dart';
import 'package:picakeep/foundation/image_loader/original_reader_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;

Future<void> _until(bool Function() ready, String phase) async {
  final watch = Stopwatch()..start();
  while (!ready() && watch.elapsed < const Duration(seconds: 5)) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  expect(ready(), isTrue, reason: phase);
}

// Real engine frames keep ownership/disposal assertions meaningful. Only the
// timing of codec creation and frame completion is replaced by explicit gates.
class _GatedCodec implements ui.Codec {
  _GatedCodec(this.backend, {required this.frameCount});

  final ui.Codec backend;
  final gate = Completer<void>();
  int frameCalls = 0;
  int disposeCalls = 0;
  int? leasesAtDispose;
  bool? sourceDisposedAtCodecDispose;
  bool Function()? sourceDisposed;
  ui.FrameInfo? lastFrame;
  int metadataReads = 0;

  @override
  final int frameCount;

  @override
  int get repetitionCount {
    metadataReads++;
    return frameCount == 1 ? 0 : -1;
  }

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    frameCalls++;
    await gate.future;
    lastFrame = await backend.getNextFrame();
    return lastFrame!;
  }

  @override
  void dispose() {
    disposeCalls++;
    leasesAtDispose = ReaderPageFileLease.activeLeaseCount;
    sourceDisposedAtCodecDispose = sourceDisposed?.call();
    if (disposeCalls == 1) backend.dispose();
  }
}

class _Fixture {
  _Fixture(this.directory, this.file, this.codec);

  final Directory directory;
  final File file;
  final _GatedCodec codec;
  final abort = StreamImageAbortSignal();
  final decodeGate = Completer<void>();
  final errors = <Object>[];
  late final MultiFrameImageStreamCompleter completer;
  ImageStreamListener? listener;
  ImageStreamCompleterHandle? keepAlive;
  bool decodeEntered = false;
  bool sourceDisposed = false;
  bool fileDeletedAtSourceDispose = false;
  int framesPublished = 0;
  int? leasesAtPublication;

  static Future<_Fixture> create({int frameCount = 1}) async {
    final directory =
        await Directory.systemTemp.createTemp('picakeep-original-provider-');
    final bytes = img.encodePng(
        img.Image(width: 4, height: 3)..clear(img.ColorRgb8(34, 67, 101)));
    final file = await File('${directory.path}/neutral.png')
        .writeAsBytes(bytes, flush: true);
    final codec = _GatedCodec(await ui.instantiateImageCodec(bytes),
        frameCount: frameCount);
    final fixture = _Fixture(directory, file, codec);
    codec.sourceDisposed = () => fixture.sourceDisposed;
    final source = DeferredReaderPageSource(
      identity: ReaderPageIdentity(
        sourceKey: 'local',
        workId: directory.path,
        downloadId: directory.path,
        episode: 1,
        page: 0,
        sourceVersion: 'neutral-file-v1',
      ),
      opener: (_) async => file,
      onDispose: () async {
        fixture.fileDeletedAtSourceDispose = !await file.exists();
        fixture.sourceDisposed = true;
      },
    );
    final provider = OriginalReaderImageProvider.fromSource(
      imageKey: directory.path,
      resolveSource: (_) async => source,
      abortSignal: fixture.abort,
    );
    fixture.completer =
        provider.loadImage(provider, (buffer, {getTargetSize}) async {
      fixture.decodeEntered = true;
      try {
        await fixture.decodeGate.future;
        expect(getTargetSize, isNull,
            reason: 'the SDK reader requests intrinsic image dimensions');
        return codec;
      } finally {
        buffer.dispose();
      }
    }) as MultiFrameImageStreamCompleter;
    addTearDown(fixture.close);
    return fixture;
  }

  void listen() {
    listener = ImageStreamListener((info, _) {
      framesPublished++;
      leasesAtPublication = ReaderPageFileLease.activeLeaseCount;
      info.dispose();
    }, onError: (Object error, StackTrace? _) => errors.add(error));
    completer.addListener(listener!);
  }

  void detachListener() {
    final attached = listener;
    listener = null;
    if (attached != null) completer.removeListener(attached);
  }

  Future<void> releaseDecode() async {
    await _until(() => decodeEntered, 'file-backed decode entered');
    if (!decodeGate.isCompleted) decodeGate.complete();
    await _until(() => codec.metadataReads > 0 || sourceDisposed,
        'the provider hands the initialized codec to the SDK');
    // The SDK's codec-ready continuation must run before a no-listener test
    // disposes its completer. All futures here use the ordinary test clock.
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> close() async {
    abort.abort();
    if (!decodeGate.isCompleted) decodeGate.complete();
    if (!codec.gate.isCompleted) codec.gate.complete();
    await _until(() => sourceDisposed, 'fixture source and native work drain');
    detachListener();
    keepAlive?.dispose();
    keepAlive = null;
    completer.maybeDispose();
    final image = codec.lastFrame?.image;
    if (image != null && !image.debugDisposed) image.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}

class _OnlineData extends reader.LocalReadingData {
  _OnlineData(this.existing)
      : super(
          title: 'Neutral online fixture',
          id: 'online-fixture',
          downloadId: 'online-fixture',
          sourceKey: 'online-fixture',
          hasEp: false,
          comicType: ComicType.other,
        );

  /// The former online detour provider. It must stay unbuilt: it is kept only
  /// so a regression that reintroduces the early return is caught here.
  final ImageProvider existing;
  int providerCalls = 0;
  int sourceCalls = 0;
  (int, int, String, StreamImageAbortSignal?)? lastRequest;

  @override
  bool get downloaded => false;

  @override
  ImageProvider createImageProvider(int ep, int page, String url,
      {StreamImageAbortSignal? abortSignal}) {
    providerCalls++;
    lastRequest = (ep, page, url, abortSignal);
    return existing;
  }

  @override
  Future<ReaderPageSource> resolvePageSource(
      int ep, int page, String url) async {
    sourceCalls++;
    throw StateError('this fixture deliberately never materializes a source');
  }
}

class _BlockedSdkOriginalProvider extends OriginalReaderImageProvider {
  _BlockedSdkOriginalProvider({
    required super.imageKey,
    required super.resolveFile,
    required super.abortSignal,
  });

  final entered = Completer<void>();
  final decodeGate = Completer<void>();

  @override
  ImageStreamCompleter loadImage(
      OriginalReaderImageProvider key, ImageDecoderCallback decode) {
    return super.loadImage(key, (buffer, {getTargetSize}) async {
      entered.complete();
      await decodeGate.future;
      // The barrier changes timing only: the real SDK still creates the codec
      // and frame from the real file-backed ImmutableBuffer.
      return decode(buffer, getTargetSize: getTargetSize);
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final frameworkErrors = <Object>[];
  FlutterExceptionHandler? previousErrorHandler;

  setUp(() {
    expect(ReaderPageFileLease.activeLeaseCount, 0);
    frameworkErrors.clear();
    previousErrorHandler = FlutterError.onError;
    FlutterError.onError = (details) => frameworkErrors.add(details.exception);
  });

  tearDown(() {
    FlutterError.onError = previousErrorHandler;
    expect(frameworkErrors, isEmpty);
    expect(ReaderPageFileLease.activeLeaseCount, 0);
  });

  test('abort during codec creation retains the file until decode settles',
      () async {
    final fixture = await _Fixture.create();
    fixture.listen();
    await _until(() => fixture.decodeEntered, 'decode is blocked');
    expect(ReaderPageFileLease.activeLeaseCount, 1);
    fixture.abort.abort();
    await Future<void>.delayed(Duration.zero);
    expect(ReaderPageFileLease.activeLeaseCount, 1);
    expect(fixture.codec.disposeCalls, 0);
    expect(fixture.sourceDisposed, isFalse);
    expect(await fixture.file.exists(), isTrue);

    fixture.decodeGate.complete();
    await _until(() => fixture.sourceDisposed && fixture.errors.isNotEmpty,
        'cancelled decode drains without publishing');
    expect(fixture.framesPublished, 0);
    expect(fixture.codec.frameCalls, 0);
    expect(fixture.codec.disposeCalls, 1);
    expect(fixture.codec.leasesAtDispose, 1);
    expect(fixture.errors.single, isA<StateError>());
    expect(fixture.fileDeletedAtSourceDispose, isTrue);
  });

  test(
      'static SDK decode holds its file through frame publication and disposal',
      () async {
    final fixture = await _Fixture.create();
    fixture.listen();
    await fixture.releaseDecode();
    await _until(
        () => fixture.codec.frameCalls == 1, 'native frame is blocked');
    expect(ReaderPageFileLease.activeLeaseCount, 1,
        reason: 'creating a Codec does not finish reading its original file');
    expect(fixture.codec.disposeCalls, 0);
    expect(fixture.sourceDisposed, isFalse);

    fixture.codec.gate.complete();
    await _until(() => fixture.sourceDisposed, 'SDK disposes its static codec');
    expect(fixture.framesPublished, 1);
    expect(fixture.leasesAtPublication, 1);
    expect(fixture.codec.disposeCalls, 1);
    expect(fixture.codec.leasesAtDispose, 1);
    expect(fixture.codec.sourceDisposedAtCodecDispose, isFalse);
    expect(fixture.fileDeletedAtSourceDispose, isTrue);
    expect(fixture.errors, isEmpty);
  });

  for (final cancelByAbort in [true, false]) {
    test(
        '${cancelByAbort ? 'Abort' : 'SDK disposal'} during getNextFrame waits for '
        'native completion and discards the late frame', () async {
      final fixture = await _Fixture.create();
      fixture.listen();
      await fixture.releaseDecode();
      await _until(
          () => fixture.codec.frameCalls == 1, 'native frame is blocked');
      if (cancelByAbort) {
        fixture.abort.abort();
      } else {
        fixture.detachListener();
      }
      await Future<void>.delayed(Duration.zero);
      expect(ReaderPageFileLease.activeLeaseCount, 1);
      expect(fixture.codec.disposeCalls, 0,
          reason: 'native getNextFrame has not completed');
      expect(fixture.sourceDisposed, isFalse);
      expect(await fixture.file.exists(), isTrue);

      fixture.codec.gate.complete();
      await _until(
          () =>
              fixture.sourceDisposed &&
              (fixture.errors.isNotEmpty || frameworkErrors.isNotEmpty),
          'late frame is rejected after its native work drains');
      expect(fixture.framesPublished, 0);
      expect(fixture.codec.lastFrame!.image.debugDisposed, isTrue);
      expect(fixture.codec.disposeCalls, 1);
      expect(fixture.codec.leasesAtDispose, 1);
      expect(fixture.fileDeletedAtSourceDispose, isTrue);
      expect([...fixture.errors, ...frameworkErrors],
          everyElement(isA<StateError>()));
      // The SDK reports an in-flight frame failure even after its listener has
      // been removed. Capture that expected error without hiding other failures.
      frameworkErrors.clear();
    });
  }

  test('animated codec retains its file while the SDK holds its completer',
      () async {
    final fixture = await _Fixture.create(frameCount: 2);
    fixture.keepAlive = fixture.completer.keepAlive();
    await fixture.releaseDecode();
    expect(ReaderPageFileLease.activeLeaseCount, 1);
    expect(fixture.codec.frameCalls, 0);
    expect(fixture.codec.repetitionCount, -1);
    fixture.completer.maybeDispose();
    expect(fixture.codec.disposeCalls, 0,
        reason: 'an SDK keepAlive handle still owns the animated codec');
    expect(fixture.sourceDisposed, isFalse);

    fixture.keepAlive!.dispose();
    fixture.keepAlive = null;
    await _until(
        () => fixture.sourceDisposed, 'SDK disposes the animated codec');
    expect(fixture.codec.disposeCalls, 1);
    expect(fixture.codec.leasesAtDispose, 1);
    expect(fixture.fileDeletedAtSourceDispose, isTrue);
  });

  test(
      'original online and custom-source requests use the SDK original path',
      () {
    final existing = MemoryImage(Uint8List.fromList([1]));
    final data = _OnlineData(existing);
    final abort = StreamImageAbortSignal();
    for (final url in [
      'https://example.invalid/neutral.png',
      'custom-provider:opaque-page-token',
    ]) {
      final provider = data.createOriginalImageProvider(3, 4, url,
          abortSignal: abort) as OriginalReaderImageProvider;
      expect(provider, isNot(isA<ResizeImage>()));
      expect(provider, isNot(isA<ResizeImage>()));
      expect(provider.abortSignal, same(abort));
      expect(provider.imageKey, contains('original-sdk:'));
      data.lastRequest = (3, 4, url, abort);
    }
    // The single-track reader no longer detours online pages into the cheap
    // stream provider: the original path is the only path, and both source
    // delegates stay untouched until a decode actually starts.
    expect(data.providerCalls, 0,
        reason: 'the online fallback provider must not be built any more');
    expect(data.sourceCalls, 0,
        reason: 'building a key must not materialize a source eagerly');
  });

  testWidgets(
      'SDK resolve preserves a 6144 pixel original beyond the 4096 edge',
      (tester) async {
    const width = 6144, height = 1024;
    final cache = PaintingBinding.instance.imageCache;
    await tester.runAsync(() async {
      final directory =
          await Directory.systemTemp.createTemp('picakeep-original-edge-');
      final abort = StreamImageAbortSignal();
      ReaderPageSource? source;
      ImageStream? stream;
      ImageStreamListener? listener;
      ImageInfo? receivedImage;
      var sourceDisposed = false;
      try {
        final pixels = img.Image(width: width, height: height)
          ..clear(img.ColorRgb8(31, 79, 127))
          ..setPixelRgba(0, 0, 200, 20, 60, 255)
          ..setPixelRgba(width ~/ 2, height ~/ 2, 230, 180, 40, 255)
          ..setPixelRgba(width - 1, height - 1, 15, 175, 95, 255);
        final file = await File('${directory.path}/neutral-wide.png')
            .writeAsBytes(img.encodePng(pixels), flush: true);
        source = DeferredReaderPageSource(
          identity: ReaderPageIdentity(
            sourceKey: 'local',
            workId: directory.path,
            downloadId: directory.path,
            episode: 1,
            page: 0,
            sourceVersion: 'wide-original-v1',
          ),
          opener: (_) async => file,
          onDispose: () => sourceDisposed = true,
        );
        final originalSource = source;
        final provider = OriginalReaderImageProvider.fromSource(
          imageKey: 'wide-original:${directory.path}',
          resolveSource: (_) async => originalSource,
          abortSignal: abort,
        );
        // resolve uses the actual PaintingBinding SDK decoder, ImageCache and
        // MultiFrameImageStreamCompleter. No test decoder or target-size shim.
        stream = provider.resolve(ImageConfiguration.empty);
        expect(stream.completer, isA<MultiFrameImageStreamCompleter>());
        final ready = Completer<void>();
        listener = ImageStreamListener((info, _) {
          if (receivedImage == null) {
            receivedImage = info;
            ready.complete();
          } else {
            info.dispose();
          }
        }, onError: (Object error, StackTrace? stack) {
          if (!ready.isCompleted) ready.completeError(error, stack);
        });
        stream.addListener(listener);
        await ready.future.timeout(const Duration(seconds: 15));
        final decoded = receivedImage!.image;
        expect((decoded.width, decoded.height), (width, height));
        final decodedPixels =
            (await decoded.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        List<int> rgbaAt(int x, int y) {
          final offset = (y * width + x) * 4;
          return List<int>.generate(
              4, (channel) => decodedPixels.getUint8(offset + channel));
        }

        expect(rgbaAt(0, 0), [200, 20, 60, 255]);
        expect(rgbaAt(width ~/ 2, height ~/ 2), [230, 180, 40, 255]);
        expect(rgbaAt(4097, 123), [31, 79, 127, 255]);
        expect(rgbaAt(width - 1, height - 1), [15, 175, 95, 255]);
        await _until(
            () => sourceDisposed, 'real SDK codec releases its source');
        expect(ReaderPageFileLease.activeLeaseCount, 0);
        expect(await file.exists(), isFalse,
            reason: 'temporary file ownership drains after the real SDK frame');
        expect(cache.containsKey(provider), isTrue);
        expect(cache.currentSizeBytes, width * height * 4);
      } finally {
        abort.abort();
        if (stream != null && listener != null) stream.removeListener(listener);
        receivedImage?.dispose();
        cache.clear();
        cache.clearLiveImages();
        await source?.dispose();
        if (await directory.exists()) await directory.delete(recursive: true);
      }
    });
    // ImageCache releases SDK keepAlive handles in a post-frame callback. All
    // file/engine work above uses the real clock; this pump only drains handles.
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(cache.pendingImageCount, 0);
    expect(cache.liveImageCount, 0);
    expect(cache.currentSizeBytes, 0);
    expect(ReaderPageFileLease.activeLeaseCount, 0);
  });

  testWidgets(
      'immediate same-key reopen survives late cancelled SDK decode '
      'and keeps the completed warm image', (tester) async {
    final cache = PaintingBinding.instance.imageCache;
    await tester.runAsync(() async {
      final directory =
          await Directory.systemTemp.createTemp('picakeep-original-reopen-');
      final firstAbort = StreamImageAbortSignal();
      final secondAbort = StreamImageAbortSignal();
      final warmAbort = StreamImageAbortSignal();
      final subscriptions = <(ImageStream, ImageStreamListener)>[];
      final images = <ImageInfo>[];
      final firstError = Completer<Object>();
      _BlockedSdkOriginalProvider? first;
      var firstFrames = 0;
      var secondFileLoads = 0;
      var warmFileLoads = 0;
      var firstSubscribed = false;
      try {
        final bytes = img.encodePng(
            img.Image(width: 4, height: 3)..clear(img.ColorRgb8(38, 73, 109)));
        final file = await File('${directory.path}/neutral.png')
            .writeAsBytes(bytes, flush: true);
        final imageKey = 'reopen:${directory.path}';
        first = _BlockedSdkOriginalProvider(
          imageKey: imageKey,
          resolveFile: (_) async => file,
          abortSignal: firstAbort,
        );
        final firstStream = first.resolve(ImageConfiguration.empty);
        final firstListener = ImageStreamListener((info, _) {
          firstFrames++;
          info.dispose();
        }, onError: (Object error, StackTrace? _) {
          if (!firstError.isCompleted) firstError.complete(error);
        });
        firstStream.addListener(firstListener);
        subscriptions.add((firstStream, firstListener));
        firstSubscribed = true;
        await _until(() => first!.entered.isCompleted,
            'route A blocks inside SDK decode');
        expect(ReaderPageFileLease.activeLeaseCount, 1);
        expect(cache.pendingImageCount, 1);

        firstAbort.abort();
        final second = OriginalReaderImageProvider(
          imageKey: imageKey,
          resolveFile: (_) async {
            secondFileLoads++;
            return file;
          },
          abortSignal: secondAbort,
        );
        // Deliberately no await between abort and resolve: obtainKey must notice
        // A's signal before its asynchronous abort callback has been delivered.
        final secondStream = second.resolve(ImageConfiguration.empty);
        expect(secondStream.completer, isNot(same(firstStream.completer)));
        final secondReady = Completer<void>();
        final secondListener = ImageStreamListener((info, _) {
          images.add(info);
          if (!secondReady.isCompleted) secondReady.complete();
        }, onError: (Object error, StackTrace? stack) {
          if (!secondReady.isCompleted) secondReady.completeError(error, stack);
        });
        secondStream.addListener(secondListener);
        subscriptions.add((secondStream, secondListener));
        await secondReady.future.timeout(const Duration(seconds: 15));
        expect(secondFileLoads, 1);
        expect((images.single.image.width, images.single.image.height), (4, 3));
        expect(cache.containsKey(second), isTrue);
        expect(cache.currentSizeBytes, 4 * 3 * 4);
        expect(ReaderPageFileLease.activeLeaseCount, 1,
            reason: 'B has finished, but A still owns its pending native work');

        first.decodeGate.complete();
        expect(await firstError.future.timeout(const Duration(seconds: 15)),
            isA<StateError>());
        await _until(() => ReaderPageFileLease.activeLeaseCount == 0,
            'cancelled A finishes its actual SDK codec work');
        expect(firstFrames, 0);
        expect(cache.pendingImageCount, 0);
        expect(cache.containsKey(second), isTrue,
            reason: 'late A failure must not evict the new B cache entry');
        expect(cache.currentSizeBytes, 4 * 3 * 4);

        // Closing a completed static reader keeps the ordinary SDK warm entry.
        secondStream.removeListener(secondListener);
        subscriptions.remove((secondStream, secondListener));
        secondAbort.abort();
        final warm = OriginalReaderImageProvider(
          imageKey: imageKey,
          resolveFile: (_) async {
            warmFileLoads++;
            return file;
          },
          abortSignal: warmAbort,
        );
        final warmStream = warm.resolve(ImageConfiguration.empty);
        expect(warmStream.completer, same(secondStream.completer));
        final warmReady = Completer<void>();
        final warmListener = ImageStreamListener((info, _) {
          images.add(info);
          if (!warmReady.isCompleted) warmReady.complete();
        }, onError: (Object error, StackTrace? stack) {
          if (!warmReady.isCompleted) warmReady.completeError(error, stack);
        });
        warmStream.addListener(warmListener);
        subscriptions.add((warmStream, warmListener));
        await warmReady.future.timeout(const Duration(seconds: 15));
        expect(warmFileLoads, 0);
        expect(images, hasLength(2));
        expect(ReaderPageFileLease.activeLeaseCount, 0);
        expect(cache.containsKey(warm), isTrue);
      } finally {
        firstAbort.abort();
        secondAbort.abort();
        warmAbort.abort();
        if (first != null && !first.decodeGate.isCompleted) {
          first.decodeGate.complete();
        }
        if (firstSubscribed && firstFrames == 0) {
          await _until(() => firstError.isCompleted,
              'old route reports its cancellation');
        }
        await _until(() => ReaderPageFileLease.activeLeaseCount == 0,
            'reopen fixture native work drains');
        for (final (stream, listener) in subscriptions) {
          stream.removeListener(listener);
        }
        for (final image in images) {
          image.dispose();
        }
        cache.clear();
        cache.clearLiveImages();
        if (await directory.exists()) await directory.delete(recursive: true);
      }
    });
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(cache.pendingImageCount, 0);
    expect(cache.liveImageCount, 0);
    expect(cache.currentSizeBytes, 0);
    expect(ReaderPageFileLease.activeLeaseCount, 0);
  });
}
