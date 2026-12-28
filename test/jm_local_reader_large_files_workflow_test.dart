// Real downloaded-JM directory, original providers/sources/codecs and reader
// layout. The lightweight shell avoids unrelated history/platform UI plugins;
// chapter URLs still come from the production local directory loader.
import 'dart:async';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_loader/original_reader_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/derived_image_store.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:picakeep_image_engine/picakeep_image_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/image_disk_quota_fixture.dart';

const _width = 2083, _height = 3052, _pageCount = 11;
// One fitted page is about 586 logical pixels tall. Leave the viewport shorter
// so jumping to the final page need not reveal a tail of page ten at maxExtent.
const _viewport = Size(400, 560);

class _LocalBook {
  _LocalBook(this.comic, this.files, this.encodedHash, this.pixelHash);
  final OnlineDownloadedJmComic comic;
  final List<File> files;
  final String encodedHash, pixelHash;
}

// Independent per-pixel noise exercises actual encoded-body pressure. An
// ancillary padding chunk or a solid-color raster would miss that pressure.
Uint8List _neutralPixels() {
  final bytes = Uint8List(_width * _height * 3);
  var state = 0x713a295b;
  for (var i = 0; i < bytes.length; i++) {
    state ^= (state << 13) & 0xffffffff;
    state ^= state >>> 17;
    state ^= (state << 5) & 0xffffffff;
    state &= 0xffffffff;
    bytes[i] = state & 255;
  }
  return bytes;
}

Future<String> _decodedHash(Uint8List encoded) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(encoded);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    codec = await descriptor.instantiateCodec();
    image = (await codec.getNextFrame()).image;
    expect((image.width, image.height), (_width, _height));
    final data =
        await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    return sha256
        .convert(
            data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes))
        .toString();
  } finally {
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}

Future<void> _tick(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  await tester.pump(const Duration(milliseconds: 16));
}

Future<void> _until(WidgetTester tester, bool Function() ready, String phase,
    {Duration timeout = const Duration(seconds: 20),
    bool drainAfterException = false}) async {
  final elapsed = Stopwatch()..start();
  Object? firstError;
  while (!ready() && elapsed.elapsed < timeout) {
    final error = tester.takeException();
    if (error != null) {
      if (!drainAfterException) {
        Error.throwWithStackTrace(error, StackTrace.current);
      }
      firstError ??= error;
    }
    await _tick(tester);
  }
  expect(ready(), isTrue, reason: phase);
  if (firstError != null) {
    Error.throwWithStackTrace(firstError, StackTrace.current);
  }
}

// Advance native IO and widget-zone continuations together. Awaiting a fake
// clock's future solely from runAsync/tearDown would otherwise hang cleanup.
Future<T> _drive<T>(
    WidgetTester tester, Future<T> Function() run, String phase) async {
  var settled = false;
  T? value;
  Object? failure;
  StackTrace? failureStack;
  unawaited(run().then<void>((result) {
    value = result;
    settled = true;
  }, onError: (Object error, StackTrace stack) {
    failure = error;
    failureStack = stack;
    settled = true;
  }));
  await _until(tester, () => settled, phase);
  if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
  return value as T;
}

RawImage? _paintedImage(WidgetTester tester, String resourceKey) {
  for (final element in find.byType(RawImage).evaluate()) {
    final widget = element.widget as RawImage;
    final box = element.renderObject;
    if (widget.image == null || box is! RenderBox || !box.hasSize) continue;
    final bounds = MatrixUtils.transformRect(
        box.getTransformTo(null), Offset.zero & box.size);
    if (!bounds.contains(const Offset(200, 200))) continue;
    var ownsCurrentPage = false;
    element.visitAncestorElements((ancestor) {
      final owner = ancestor.widget;
      final key = switch (owner) {
        reader.ReaderOriginalPageImage() => owner.resourceKey,
        _ => null,
      };
      if (key == null) return true;
      ownsCurrentPage = key == resourceKey;
      return false;
    });
    if (ownsCurrentPage) return widget;
  }
  return null;
}

String _failureContext(
    WidgetTester tester, reader.ComicReadingPageLogic logic) {
  final text = tester
      .widgetList<Text>(find.byType(Text))
      .map((widget) => widget.data ?? widget.textSpan?.toPlainText() ?? '')
      .where((value) => value.isNotEmpty)
      .take(12)
      .join(' | ');
  final failures = LogManager.logs
      .where((log) => log.title.contains('Reader'))
      .toList()
      .reversed
      .take(3)
      .map((log) => log.content)
      .join('\n');
  return 'page=${logic.index}/${logic.urls.length}, '
      'leases=${ReaderPageFileLease.activeLeaseCount}, '
      'scheduler=${ImageWorkScheduler.shared.reservedBytes}\n$text\n$failures';
}

class _ReaderSession {
  _ReaderSession(this.tester, this.logic, this.book, this.quota);
  final WidgetTester tester;
  final reader.ComicReadingPageLogic logic;
  final _LocalBook book;
  final ImageDiskQuota quota;
  bool _closed = false;
  Object? _closeError;
  StackTrace? _closeStack;

  String resourceKeyForPage(int number) {
    // Ask the production adapter for the selected file's provider identity;
    // this does not resolve a source or allocate a codec until it is listened to.
    final provider = logic.data.createOriginalImageProvider(
        logic.order, number - 1, logic.urls[number - 1]);
    expect(provider, isA<OriginalReaderImageProvider>());
    final key = (provider as OriginalReaderImageProvider).imageKey;
    expect(key, startsWith('original-sdk:'));
    return key.substring('original-sdk:'.length);
  }

  Future<void> expectPage(int number) async {
    if (number != logic.index) {
      expect(logic.itemScrollController.isAttached, isTrue);
      logic.itemScrollController.jumpTo(index: number - 1, alignment: 0);
    }
    final elapsed = Stopwatch()..start();
    final resourceKey = resourceKeyForPage(number);
    RawImage? visible;
    while (elapsed.elapsed < const Duration(seconds: 20)) {
      await _tick(tester);
      final error = tester.takeException();
      if (error != null) Error.throwWithStackTrace(error, StackTrace.current);
      visible = _paintedImage(tester, resourceKey);
      if (logic.index == number &&
          visible?.image?.width == _width &&
          visible?.image?.height == _height) {
        break;
      }
    }
    expect(logic.index, number, reason: _failureContext(tester, logic));
    expect(visible?.image, isNotNull, reason: _failureContext(tester, logic));
    expect((visible!.image!.width, visible.image!.height), (_width, _height),
        reason: 'The current page must paint the complete original raster');
    final clone = visible.image!.clone();
    try {
      final data = await _drive(
          tester,
          () => clone.toByteData(format: ui.ImageByteFormat.rawStraightRgba),
          'current page $number readback');
      expect(
          sha256
              .convert(data!.buffer
                  .asUint8List(data.offsetInBytes, data.lengthInBytes))
              .toString(),
          book.pixelHash,
          reason:
              'Current local pixels must equal the complete encoded original');
    } finally {
      clone.dispose();
    }
    expect(find.textContaining('无法在安全预算内'), findsNothing);
    expect(find.textContaining('整图解码超出'), findsNothing);
  }

  Future<void> close() async {
    if (_closed) {
      if (_closeError != null) {
        Error.throwWithStackTrace(_closeError!, _closeStack!);
      }
      return;
    }
    _closed = true;
    try {
      try {
        await tester.pumpWidget(const SizedBox());
      } finally {
        logic.abortActiveImageLoads();
        logic.clearPhotoViewControllers();
        logic.pageController.dispose();
        logic.scrollController.dispose();
        logic.focusNode.dispose();
          logic.restoreReaderCacheLimits();
        logic.dispose();
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
      }
      await tester.pump(const Duration(seconds: 6));
      await _until(
          tester,
          () =>
              ReaderPageFileLease.activeLeaseCount == 0 &&
              !ImageWorkScheduler.shared.hasWork &&
              ImageWorkScheduler.shared.reservedBytes == 0 &&
              ImageTemporaryPool.shared.reservedBytes == 0 &&
              quota.pendingOperations == 0 &&
              quota.activeBytes == 0 &&
              PicakeepImageEngine.workerDiagnostics['activeJobs'] == 0 &&
              PicakeepImageEngine.workerDiagnostics['queuedJobs'] == 0,
          'Local JM exit must drain actual page, codec, file and disk owners: '
          '${_failureContext(tester, logic)}',
          drainAfterException: true);
      await _drive(tester, PicakeepImageEngine.shutdownIdleWorkers,
          'local JM native workers shutdown');
      expect(PicakeepImageEngine.workerDiagnostics['workersAlive'], 0);
      expect(PaintingBinding.instance.imageCache.currentSizeBytes, 0);
      expect(PaintingBinding.instance.imageCache.pendingImageCount, 0);
      expect(PaintingBinding.instance.imageCache.liveImageCount, 0);
      expect(
          StateController.findOrNull<reader.ComicReadingPageLogic>(), isNull);
      await tester.runAsync(() async {
        await quota.refresh().timeout(const Duration(seconds: 5));
        await quota.drain().timeout(const Duration(seconds: 5));
        for (final file in book.files) {
          expect(sha256.convert(await file.readAsBytes()).toString(),
              book.encodedHash,
              reason:
                  'Reading, failure and policy changes must preserve ${p.basename(file.path)}');
        }
      });
      expect(tester.takeException(), isNull);
    } catch (error, stack) {
      _closeError = error;
      _closeStack = stack;
      rethrow;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'));
  }
  final savedSettings = List<String>.of(appdata.settings);
  final savedImplicit = List<String>.of(appdata.implicitData);
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedRecording = LogManager.recordingEnabled;
  late Directory root;
  late ImageDiskQuota quota;
  final books = <String, _LocalBook>{};

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('jm_local_large_reader_');
    App.dataPath = p.join(root.path, 'data');
    App.cachePath = p.join(root.path, 'cache');
    await Directory(App.dataPath).create();
    await Directory(App.cachePath).create();
    appdata.settings[22] = p.join(root.path, 'downloads');
    SharedPreferences.setMockInitialValues({});
    quota = installTaskDiskQuota(() => [App.cachePath]);
    await downloadManager.init();
    expect(downloadManager.dbFilePath, startsWith(root.path));
    final pixels = _neutralPixels();
    final raster = img.Image.fromBytes(
        width: _width,
        height: _height,
        bytes: pixels.buffer,
        numChannels: 3,
        order: img.ChannelOrder.rgb);
    for (final extension in ['png', 'jpeg']) {
      final encoded = extension == 'png'
          ? img.encodePng(raster, level: 1)
          : img.encodeJpg(raster, quality: 100, chroma: img.JpegChroma.yuv444);
      expect(encoded.length, greaterThan(16 << 20),
          reason:
              'The fixture must have genuinely high-entropy encoded pixels');
      expect(encoded.length, lessThan(64 << 20));
      final directoryName = 'jm900000001-$extension';
      final chapter =
          Directory(p.join(appdata.settings[22], directoryName, '1'));
      await chapter.create(recursive: true);
      final files = <File>[];
      for (var number = 1; number <= _pageCount; number++) {
        files.add(await File(p.join(chapter.path, '$number.$extension'))
            .writeAsBytes(encoded));
      }
      books[extension] = _LocalBook(
          OnlineDownloadedJmComic(
              rootPath: appdata.settings[22],
              directoryName: directoryName,
              comicId: '900000001',
              name: 'Neutral local JM fixture',
              downloadedChapters: const [0],
              epNames: const ['Neutral chapter']),
          files,
          sha256.convert(encoded).toString(),
          await _decodedHash(encoded));
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    appdata.settings[9] = '4';
    appdata.settings[28] = '2'; // The production default neighbour window.
    appdata.settings[43] = '0';
    appdata.settings[49] = '0';
    appdata.settings[50] = 'zh';
    appdata.implicitData[1] = '0';
    LogManager.recordingEnabled = true;
  });

  tearDownAll(() async {
    try {
      downloadManager.dispose();
      expect(ReaderPageFileLease.activeLeaseCount, 0);
      expect(ImageTemporaryPool.shared.reservedBytes, 0);
      expect(quota.pendingOperations, 0);
      await quota.refresh().timeout(const Duration(seconds: 5));
      await quota.drain().timeout(const Duration(seconds: 5));
      expect(p.basename(root.path), startsWith('jm_local_large_reader_'));
      expect(
          p.isWithin(
              p.absolute(Directory.systemTemp.path), p.absolute(root.path)),
          isTrue);
      await root.delete(recursive: true);
    } finally {
      appdata.settings = savedSettings;
      appdata.implicitData = savedImplicit;
      ImageDiskQuota.overrideForTesting = savedQuota;
      LogManager.recordingEnabled = savedRecording;
    }
  });

  Future<_ReaderSession> mount(WidgetTester tester, _LocalBook book,
      ReaderDisplayMode mode, ReaderLargeImagePolicy policy) async {
    appdata.settings[readerImagePipelineSettingIndex] =
        ReaderImagePipelineSettings(comic: mode, largeImagePolicy: policy)
            .encode();
    final page =
        book.comic.createReadingPage(ep: 1, page: 1) as reader.ComicReadingPage;
    expect(page.readingData, isA<OnlineLocalReadingData>());
    expect(page.readingData.sourceKey, 'jm');
    expect(page.readingData.id, 'jm900000001');
    expect(page.readingData.downloaded, isFalse,
        reason:
            'The modern online-download wrapper reads its actual local files');
    final logic = StateController.find<reader.ComicReadingPageLogic>();
    final session = _ReaderSession(tester, logic, book, quota);
    try {
      logic.configureReaderCacheLimits();
      logic.urls = await _drive(tester, () => page.readingData.loadEp(1),
          'production local JM chapter file enumeration');
      expect(logic.urls, book.files.map((file) => file.path).toList(),
          reason:
              'All eleven original paths must be loaded in numeric page order');
      logic.isLoading = false;
      logic.scrollManager = reader.ScrollManager(logic);
      expect(logic.readingMethod, reader.ReadingMethod.topToBottomContinuously);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Stack(children: [
        Builder(
            builder: (context) => StateBuilder<reader.ComicReadingPageLogic>(
                builder: (value) =>
                    page.buildComicView(value, context, 'local-jm-large'))),
      ]))));
      await session.expectPage(1);
      return session;
    } catch (error, stack) {
      // Mount can fail before the caller receives its session. Finish cleanup
      // here, while the widget FakeAsync is still driven by explicit pumps.
      try {
        await session.close();
      } catch (cleanupError, cleanupStack) {
        debugPrint(
            'Local JM failed-mount cleanup: $cleanupError\n$cleanupStack');
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  for (final extension in ['png', 'jpeg']) {
    testWidgets(
        'local JM $extension 2083x3052 preview default preloads reads fifth/last/revisit',
        (tester) async {
      tester.view.physicalSize = _viewport;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final session = await mount(tester, books[extension]!,
          ReaderDisplayMode.previewFirst, ReaderLargeImagePolicy.safeWhole);
      try {
        for (final number in [2, 3, 4, 5, 11, 5, 1]) {
          await session.expectPage(number);
        }
        expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets,
            reason: 'single-track reader renders every local JM page as original');
        for (final image in tester
            .widgetList<reader.ComicImage>(find.byType(reader.ComicImage))) {
          expect(image.image, isNot(isA<ResizeImage>()));
        }
      } finally {
        await session.close();
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    testWidgets(
        'local JM $extension strict original SDK reads first/fifth/last/revisit',
        (tester) async {
      tester.view.physicalSize = _viewport;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final original = await mount(tester, books[extension]!,
          ReaderDisplayMode.sharpFirst, ReaderLargeImagePolicy.strictOriginal);
      try {
        expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets);
        for (final number in [2, 3, 4, 5, 11, 5, 1]) {
          await original.expectPage(number);
          final images = tester
              .widgetList<reader.ComicImage>(find.byType(reader.ComicImage));
          expect(images, isNotEmpty);
          for (final image in images) {
            expect(image.image, isA<OriginalReaderImageProvider>(),
                reason:
                    'Strict original must decode the file with Flutter SDK');
            expect(image.image, isNot(isA<ResizeImage>()));
          }
          for (final image in tester.widgetList<Image>(find.byType(Image))) {
            expect(image.image, isNot(isA<ResizeImage>()));
          }
        }
      } finally {
        await original.close();
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    testWidgets(
        'local JM $extension safe whole has its own renderer and reads fifth/last/revisit',
        (tester) async {
      tester.view.physicalSize = _viewport;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final safe = await mount(tester, books[extension]!,
          ReaderDisplayMode.sharpFirst, ReaderLargeImagePolicy.safeWhole);
      try {
        expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets,
            reason: 'a stored safeWhole tier still reads through the only path');
        for (final number in [2, 3, 4, 5, 11, 5, 1]) {
          await safe.expectPage(number);
        }
      } finally {
        await safe.close();
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
