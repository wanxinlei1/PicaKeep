// Single-track reader regression: the automatic retry of a reader page image
// belongs to the READER layer. The transport adapter deliberately stands aside
// inside the managed reader zone (app_dio rethrows), so a real reading page that
// fails a retryable fetch must still produce exactly four wire requests -- one
// attempt plus three 2/4/8s backoffs -- and the transport must contribute none
// of its own.
//
// This is asserted through the real reader widget workflow (host.mount drives
// ReaderOriginalPageImage exactly like reader_stage_workflow_066_test.dart),
// never through an artificial "the adapter retries in the managed zone" shape
// that does not exist in lib/.
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_loader/reader_image_retry.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_pipeline/reader_failure_diagnostics.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/network/app_dio.dart';
import 'package:picakeep/network/komiic_network/komiic_network.dart';
import 'package:picakeep/network/managed_image_retry.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/http_image_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

const _secretToken = 'TOKEN_SECRET_057';
const _secretHeader = 'HEADER_SECRET_057';

KomiicComicInfo _comic(String id) => KomiicComicInfo(
    id: id,
    title: '057 retry fixture',
    coverUrl: '',
    authors: const [],
    tags: const [],
    description: '',
    status: '',
    year: '',
    updateTime: '',
    views: 0,
    monthViews: 0,
    favoriteCount: 0,
    recommendations: const [],
    chapters: const [
      KomiicChapter(
          id: _secretHeader, serial: '1', type: 'chapter', dateUpdated: '')
    ]);

/// Only metadata plus a controlled URL list are supplied. The production
/// resolvePageSource / networkPageSource / managed zone chain is real.
class _Komiic extends reader.KomiicReadingData {
  _Komiic(String id, this.urls, OnlineImageManager images)
      : super(comic: _comic(id), imageManager: images);
  final List<String> urls;
  @override
  Future<List<String>> loadEpNetwork(int ep) async => List.of(urls);
}

class _WriterLogic extends reader.ComicReadingPageLogic {
  _WriterLogic(reader.ReadingData data, void Function(String) writer)
      : _session = ReaderFailureDiagnosticsSession(writer: writer),
        super(1, data, 1, () {});
  final ReaderFailureDiagnosticsSession _session;
  @override
  ReaderFailureDiagnosticsSession get failureDiagnosticsSession => _session;
}

/// Offline, file-backed reader data for the two-page native-scale case: no
/// network, so the only thing under test is the renderer's scale publication.
class _FileReadingData extends reader.ReadingData {
  _FileReadingData(this.files, this.workId);
  final List<File> files;
  final String workId;
  @override
  String get id => workId;
  @override
  String get downloadId => 'task-$workId';
  @override
  String get sourceKey => 'task-original-reader';
  @override
  String get title => 'two-page';
  @override
  ComicType get comicType => ComicType.picacg;
  @override
  FavoriteType get favoriteType => FavoriteType.picacg;
  @override
  bool get hasEp => true;
  @override
  Map<String, String> get eps => const {'1': 'chapter-one', '2': 'chapter-two'};
  @override
  bool get downloaded => false;
  @override
  Future<List<String>> loadEpNetwork(int ep) async =>
      files.map((file) => file.path).toList();
  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) =>
      files[page].openRead();
  @override
  Future<ReaderPageSource> resolvePageSource(
          int ep, int page, String url) async =>
      FileReaderPageSource(
        identity: ReaderPageIdentity(
            sourceKey: sourceKey,
            workId: workId,
            downloadId: downloadId,
            episode: ep,
            page: page,
            sourceVersion: '${files[page].path}:v1'),
        file: files[page],
      );
}

Future<void> _flush(WidgetTester tester, [int turns = 1]) async {
  for (var i = 0; i < turns; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 1));
  }
}

Future<void> _until(
    WidgetTester tester, bool Function() ready, String reason) async {
  for (var i = 0; i < 400 && !ready(); i++) {
    await _flush(tester);
  }
  expect(ready(), isTrue, reason: reason);
}

void _disposeLogic(reader.ComicReadingPageLogic logic) {
  logic.clearPhotoViewControllers();
  logic.pageController.dispose();
  logic.scrollController.dispose();
  logic.focusNode.dispose();
  logic.dispose();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
  }
  final savedSettings = List<String>.of(appdata.settings);
  final savedImplicit = List<String>.of(appdata.implicitData);
  final savedSources = List<ComicSource>.of(ComicSource.sources);
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedLog = LogManager.recordingEnabled;
  late Directory root;
  late ImageDiskQuota quota;
  final png = syntheticHttpPng();

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('reader_managed_retry_057_');
    App.dataPath = p.join(root.path, 'data');
    App.cachePath = p.join(root.path, 'cache');
    await Directory(App.dataPath).create();
    await Directory(App.cachePath).create();
    appdata.settings[22] = p.join(root.path, 'downloads');
    SharedPreferences.setMockInitialValues({});
    quota = installTaskDiskQuota(() => [App.cachePath]);
    await downloadManager.init();
    appdata.settings[9] = '1';
    appdata.settings[28] = '0';
    appdata.settings[43] = '0';
    appdata.settings[49] = '0';
    appdata.settings[50] = 'zh';
    appdata.implicitData[1] = '0';
    appdata.settings[readerImagePipelineSettingIndex] =
        const ReaderImagePipelineSettings(
                comic: ReaderDisplayMode.previewFirst,
                illust: ReaderDisplayMode.previewFirst)
            .encode();
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
          key: 'komiic', name: '057 fixture', data: {'token': _secretToken}));
  });

  tearDownAll(() async {
    downloadManager.dispose();
    expect(quota.pendingOperations, 0);
    await quota.refresh().timeout(const Duration(seconds: 5));
    await quota.drain().timeout(const Duration(seconds: 5));
    ImageDiskQuota.overrideForTesting = savedQuota;
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicit;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    LogManager.recordingEnabled = savedLog;
    expect(p.basename(root.path), startsWith('reader_managed_retry_057_'));
    await root.delete(recursive: true);
  });

  // Drive the production page widget and count the real wire requests plus the
  // reader-layer backoff events. The transport adapter sees the managed zone
  // and rethrows, so any count above four would expose transport retries.
  testWidgets(
      'a real reader page makes four requests with 2/4/8 backoff and zero transport retries',
      (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var requests = 0;
    final fixture =
        (await tester.runAsync(() => HttpImageFixture.start((_, __) {
              requests++;
              return requests < 4
                  ? HttpImageReply([], disconnectBeforeHeaders: true)
                  : HttpImageReply(png);
            })))!;
    final dio = directImageDio();
    final manager = OnlineImageManager.forTesting(dio);
    final url = fixture.url('/retry.png');
    final data = _Komiic('case-057', [url], manager);

    final page = reader.ComicReadingPage(data, 1, 1);
    final written = <Map<String, dynamic>>[];
    final logic = StateController.put<reader.ComicReadingPageLogic>(
        _WriterLogic(data, (text) =>
            written.add(jsonDecode(text) as Map<String, dynamic>)));
    logic.urls = await logic.data.loadEp(1);
    logic.isLoading = false;
    logic.scrollManager = reader.ScrollManager(logic);
    LogManager.recordingEnabled = true;
    LogManager.clear();
    addTearDown(() async {
      LogManager.recordingEnabled = false;
      await tester.pumpWidget(const SizedBox());
      await _flush(tester, 3);
      _disposeLogic(logic);
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      BaseImageProvider.clearCache();
      dio.close(force: true);
      await tester.runAsync(fixture.close);
      LogManager.clear();
    });

    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Stack(children: [
      Builder(
          builder: (context) =>
              StateBuilder<reader.ComicReadingPageLogic>(
                  builder: (value) =>
                      page.buildComicView(value, context, '057-production'))),
    ]))));
    expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets);

    // The reader layer schedules the backoff; each window is measured against
    // the fake clock so a shorter or longer delay cannot pass silently.
    await _until(tester, () => written.any((e) => e['event'] == 'retryScheduled'),
        'the first reader-layer retry must be scheduled');
    expect(requests, 1, reason: 'the first attempt has not been retried yet');
    final retryEvents = <Map<String, dynamic>>[];
    for (var retry = 1; retry <= 3; retry++) {
      await _until(
          tester,
          () => written.where((e) => e['event'] == 'retryScheduled').length ==
              retry,
          'reader layer schedules bounded retry $retry');
      final event = written
          .lastWhere((e) => e['event'] == 'retryScheduled');
      retryEvents.add(event);
      expect(event['retry'], retry);
      expect(event['attempt'], 1,
          reason: 'automatic retries stay inside one attempt');
      expect(event['generation'], 1);
      expect(requests, retry,
          reason: 'no request is issued before the backoff fires');
      // Half the declared window early: the request must not have fired.
      final halfDelay = Duration(seconds: 1 << (retry - 1));
      await tester.pump(halfDelay);
      await _flush(tester, 3);
      expect(requests, retry,
          reason: 'the request must wait for the whole backoff window');
      // The second half completes the window: the next request fires.
      await tester.pump(halfDelay);
      await _flush(tester, 3);
    }
    expect(requests, 4,
        reason: 'exactly one attempt plus three reader retries');
    expect(retryEvents.map((e) => e['retry']).toList(), [1, 2, 3]);
    // The four wire requests are the reader layer's; the transport added none.
    // A transport retry would have multiplied this count past four. The three
    // retry events above are the reader layer's own schedule: retry ordinals
    // 1..3 with generation pinned to 1 (no page/source change), and the wire
    // count matches exactly. The classified delay for the real transport error
    // this truncated response produced agrees with the canonical 2/4/8/terminal.
    expect(readerImageRetryDelay(const HttpException('Connection closed'), 1),
        const Duration(seconds: 2));
    expect(readerImageRetryDelay(const HttpException('Connection closed'), 2),
        const Duration(seconds: 4));
    expect(readerImageRetryDelay(const HttpException('Connection closed'), 3),
        const Duration(seconds: 8));
    expect(readerImageRetryDelay(const HttpException('Connection closed'), 4),
        isNull);
    expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'a reader page that fails once and then succeeds never shows the error state',
      (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var requests = 0;
    final fixture =
        (await tester.runAsync(() => HttpImageFixture.start((_, __) {
              requests++;
              return requests == 1
                  ? HttpImageReply([], disconnectBeforeHeaders: true)
                  : HttpImageReply(png);
            })))!;
    final dio = directImageDio();
    final manager = OnlineImageManager.forTesting(dio);
    final url = fixture.url('/flaky.png');
    final data = _Komiic('case-057-flaky', [url], manager);

    final page = reader.ComicReadingPage(data, 1, 1);
    final written = <Map<String, dynamic>>[];
    final logic = StateController.put<reader.ComicReadingPageLogic>(
        _WriterLogic(data, (text) =>
            written.add(jsonDecode(text) as Map<String, dynamic>)));
    logic.urls = await logic.data.loadEp(1);
    logic.isLoading = false;
    logic.scrollManager = reader.ScrollManager(logic);
    LogManager.recordingEnabled = true;
    LogManager.clear();
    addTearDown(() async {
      LogManager.recordingEnabled = false;
      await tester.pumpWidget(const SizedBox());
      await _flush(tester, 3);
      _disposeLogic(logic);
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      BaseImageProvider.clearCache();
      dio.close(force: true);
      await tester.runAsync(fixture.close);
      LogManager.clear();
    });

    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Stack(children: [
      Builder(
          builder: (context) =>
              StateBuilder<reader.ComicReadingPageLogic>(
                  builder: (value) =>
                      page.buildComicView(value, context, '057-flaky'))),
    ]))));

    // A retryable first failure schedules the 2s backoff. The reader layer must
    // not enter its TERMINAL error state: no terminal failure event is emitted,
    // the retry is armed, and the page is not left stranded. The nonterminal
    // failure that caused the retry IS reported (paired with retryScheduled),
    // exactly as the pre-single-track reader did.
    await _until(tester, () => written.any((e) => e['event'] == 'retryScheduled'),
        'a retryable first failure schedules the backoff');
    expect(requests, 1);
    expect(
        written.where((e) => e['event'] == 'failure' && e['terminal'] == true),
        isEmpty,
        reason: 'a retryable failure is not reported as a terminal failure');
    final retryableFailure = written
        .where((e) => e['event'] == 'failure')
        .toList();
    expect(retryableFailure.map((e) => e['terminal']), [false],
        reason: 'the failure that armed the retry is reported as nonterminal');
    expect(retryableFailure.single['stage'], 'fetch');
    expect(written.where((e) => e['event'] == 'retryScheduled').single['retry'],
        1);

    // After the 2s backoff the real second request succeeds and paints a frame,
    // and the error surface (PhotoView renders one for the rejected attempt
    // while the reader layer is backing off) is gone for good -- without the
    // user pressing anything.
    await tester.pump(const Duration(seconds: 1));
    await _flush(tester, 3);
    await tester.pump(const Duration(seconds: 1));
    await _until(
        tester,
        () => find
            .descendant(
                of: find.byType(reader.ReaderOriginalPageImage),
                matching: find.byType(RawImage))
            .evaluate()
            .isNotEmpty,
        'the retried page reaches a real frame');
    expect(requests, 2, reason: 'one automatic retry, no transport retry');
    expect(
        find.descendant(
            of: find.byType(reader.ReaderOriginalPageImage),
            matching: find.text('重试')),
        findsNothing,
        reason: 'the succeeded page shows no retry affordance');
    // A successful automatic retry is not an "explicit retry": the whole cycle
    // stays inside one physical page operation, and no terminal failure was
    // ever reported for it. The transient failure that armed the backoff IS
    // recorded, with terminal=false and inside the same attempt/generation.
    expect(
        written.where((e) => e['event'] == 'failure' && e['terminal'] == true),
        isEmpty,
        reason: 'the recovered page never recorded a terminal failure');
    expect(
        written
            .where((e) => e['event'] == 'failure')
            .map((e) => (e['attempt'], e['generation']))
            .toSet(),
        {(1, 1)},
        reason: 'the transient failure belongs to the one physical operation');
    expect(
        written
            .where((e) => e['event'] == 'retryScheduled')
            .map((e) => e['attempt'])
            .toSet(),
        {1});
    expect(
        written
            .where((e) => e['event'] == 'retryScheduled')
            .map((e) => e['generation'])
            .toSet(),
        {1});
    expect(requests, 2);
    expect(tester.takeException(), isNull);
    // Unmount and drain the fake clock so no reader backoff/descriptor timer
    // outlives the disposed tree.
    await tester.pumpWidget(const SizedBox());
    await _flush(tester, 3);
    await tester.pump(const Duration(seconds: 12));
    await _flush(tester, 3);
    expect(tester.takeException(), isNull);
  });

  test('non-reader transport retains its existing two-attempt policy',
      () async {
    var requests = 0;
    final fixture = await HttpImageFixture.start((_, __) {
      requests++;
      return requests == 1
          ? HttpImageReply([], disconnectBeforeHeaders: true)
          : HttpImageReply(png);
    });
    addTearDown(fixture.close);
    final dio = logDio();
    dio.options.followRedirects = false;
    dio.httpClientAdapter = RetryHttpClientAdapter()
      ..createHttpClient = directImageClient;
    addTearDown(() => dio.close(force: true));
    final images = OnlineImageManager.forTesting(dio);
    final result =
        await images.getImage(fixture.url('/ordinary.png'), maximumBytes: 64 << 20);
    expect(await result.stream.expand((e) => e).toList(), png);
    expect(requests, 2);
    expect(isManagedImageRetry, isFalse);
  });

  // Two-page layout passes controllerIndex (not controller) to each half, so
  // ReaderOriginalPageImage takes its controller-less Image branch. The native
  // pixels action still needs that branch to publish the 1:1 scale, or
  // showNativePixels() has nothing to apply.
  testWidgets(
      'two-page layout publishes native pixel scales and the native button changes the controller zoom',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final originals = <File>[];
    // Real disk writes have to run inside runAsync: a testWidgets body executes
    // on the fake clock, so a bare `await file.writeAsBytes` waits on an I/O
    // completion the fake event loop never dispatches, and the case hangs
    // before the first pump.
    await tester.runAsync(() async {
      for (var i = 0; i < 4; i++) {
        final file = File(p.join(root.path, 'two-page-$i.png'));
        await file.writeAsBytes(png);
        originals.add(file);
      }
    });
    final data = _FileReadingData(originals, 'two-page-057');
    // The double-page layout calls page(..., controllerIndex: n, ...) with no
    // explicit controller, so the widget must use its controller-less branch.
    final scales = <double>[];
    final abort = StreamImageAbortSignal();
    addTearDown(() {
      if (!abort.isAborted) abort.abort();
    });

    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Center(
                child: SizedBox(
                    width: 600,
                    height: 900,
                    child: reader.ReaderOriginalPageImage(
                      resourceKey: 'two-page-057',
                      abortSignal: abort,
                      loadProvider: (signal) => data
                          .createOriginalImageProvider(1, 0, data.files[0].path,
                              abortSignal: signal),
                      nativeScaleChanged: scales.add,
                    ))))));
    await _until(
        tester,
        () => scales.isNotEmpty &&
            find
                .descendant(
                    of: find.byType(reader.ReaderOriginalPageImage),
                    matching: find.byType(RawImage))
                .evaluate()
                .isNotEmpty,
        'two-page-sized renderer publishes a native scale and paints pixels');
    // The widget reports 1 / fitScale / dpr, matching what showNativePixels()
    // hands to the controller. Verify the same arithmetic lands on the pan
    // controller through the reader logic's own publisher.
    final published = scales.last;
    expect(published, greaterThan(0));
    final logic = reader.ComicReadingPageLogic(1, data, 1, () {})..urls = [''];
    // showNativePixels() reads the scale under the reader's *active* controller
    // index, not a hardcoded 0: a freshly built logic sits on that index, so
    // seeding any other key would exercise a lookup that never happens and pass
    // vacuously on a null scale. Seed the key the action actually reads.
    final scaleKey = logic.activePhotoControllerIndex;
    logic.nativePixelScales[scaleKey] = published;
    expect(logic.nativePixelScale, closeTo(published, .00001),
        reason: 'the getter must read the same key the action applies');
    logic.showNativePixels();
    expect(logic.photoViewController.scale, closeTo(published, 0.00001));
    logic.clearPhotoViewControllers();
    logic.pageController.dispose();
    logic.scrollController.dispose();
    logic.focusNode.dispose();
    logic.dispose();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await _flush(tester, 3);
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    expect(tester.takeException(), isNull);
  });
}
