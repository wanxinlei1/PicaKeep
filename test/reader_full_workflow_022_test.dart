// These tests isolate the real reader and original operations from user data.
// File-backed originals use the production whole/preview paths, not raster locators.
// Display decodes generated task-owned PNGs; original export bytes, selection,
// toolbar callbacks, SQLite writes and widget lifecycles are production code.
// Native pixel accuracy/performance is measured separately.
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'dart:ui' as ui;

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_favorites.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/derived_image_store.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/foundation/image_pipeline/original_image_operations.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';

import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:share_plus_platform_interface/method_channel/method_channel_share.dart';
import 'package:share_plus_platform_interface/share_plus_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_loader;

import 'support/cover_lifecycle_fixture.dart';

class _TaskPaths extends PathProviderPlatform {
  _TaskPaths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
  @override
  Future<String?> getApplicationCachePath() async => '${root.path}/cache';
  @override
  Future<String?> getTemporaryPath() async => '${root.path}/temporary';
}

class _TaskSaveDialog extends FileSelectorPlatform {
  _TaskSaveDialog(this.target);
  final File target;
  int calls = 0;
  @override
  Future<FileSaveLocation?> getSaveLocation(
      {List<XTypeGroup>? acceptedTypeGroups,
      SaveDialogOptions options = const SaveDialogOptions()}) async {
    calls++;
    return FileSaveLocation(target.path);
  }
}

class _TaskSource extends FileReaderPageSource {
  _TaskSource(
      {required super.identity,
      required File file,
      this.gate,
      this.exportEntered})
      : super(
            file: file,
            width: 1600,
            height: 2400,
            extension: '.png',
            mimeType: 'image/png');
  final Completer<void>? gate;
  final Completer<ReaderPageIdentity>? exportEntered;
  bool disposed = false;
  @override
  Future<File> openOriginalFile({ReaderPageCancellation? cancellation}) async {
    if (exportEntered != null && !exportEntered!.isCompleted) {
      exportEntered!.complete(identity);
    }
    if (gate != null) {
      await (cancellation == null
          ? gate!.future
          : Future.any<void>([gate!.future, cancellation.cancelled]));
      cancellation?.throwIfCancelled();
    }
    return super.openOriginalFile(cancellation: cancellation);
  }

  @override
  Future<void> dispose() async {
    await super.dispose();
    disposed = true;
  }
}

class _TaskReadingData extends ReadingData {
  _TaskReadingData(this.files, this.workId);
  final List<File> files;
  String workId;
  String label = 'task-original-title';
  final sources = <_TaskSource>[];
  Completer<void>? exportGate;
  Completer<ReaderPageIdentity>? exportEntered;
  @override
  String get id => workId;
  @override
  String get downloadId => 'task-download-$workId';
  @override
  String get sourceKey => 'task-original-reader';
  @override
  String get title => label;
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
      int ep, int page, String url) async {
    final source = _TaskSource(
        identity: ReaderPageIdentity(
            sourceKey: sourceKey,
            workId: workId,
            downloadId: downloadId,
            episode: ep,
            page: page,
            sourceVersion: '${files[page].path}:version1'),
        file: files[page],
        gate: exportGate,
        exportEntered: exportEntered);
    sources.add(source);
    return source;
  }
}

const _colors = [
  Color(0xffee1122),
  Color(0xff2255ee),
  Color(0xff33aa44),
  Color(0xffaa44cc)
];

Future<void> _pump(WidgetTester tester, {int frames = 24}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
  }
}

Future<void> _until(WidgetTester tester, bool Function() condition,
    {String reason = 'condition', int limit = 180}) async {
  for (var i = 0; i < limit; i++) {
    if (condition()) return;
    await _pump(tester, frames: 1);
  }
  expect(condition(), isTrue, reason: reason);
}

/// The width cases run with the Ahem test font, where the `E1 : P1` badge is
/// much wider than on a real device. The bottom toolbar already overflowed
/// before 051 removed the 48 px 1:1 button (149 px at 320 and 69 px at 400);
/// the removal must reduce that overflow, never increase it.
double? _overflowPixels(Object? exception) {
  final match =
      RegExp(r'overflowed by ([\d.]+) pixels').firstMatch('$exception');
  return match == null ? null : double.parse(match.group(1)!);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late List<File> baseOriginals;
  late List<File> originals;
  var caseSerial = 0;
  late Appdata previousAppdata;
  late FileSelectorPlatform previousFileSelector;
  late SharePlatform previousShare;
  late _TaskSaveDialog saveDialog;
  final shared = <File>[];

  setUpAll(() async {
    previousFileSelector = FileSelectorPlatform.instance;
    previousShare = SharePlatform.instance;
    if (Platform.isWindows) {
      sqlite_loader.open.overrideFor(
          sqlite_loader.OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
    // Only this task-owned directory is created/removed. All large verification
    // output stays on E on Windows; no normal user app directory is opened.
    final base = Platform.isWindows
        ? Directory(r'E:\picakeep-image-pipeline-022-runtime')
        : Directory.systemTemp;
    await base.create(recursive: true);
    root = await base.createTemp('workflow-widget-');
    final paths = _TaskPaths(root);
    PathProviderPlatform.instance = paths;
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
    await Directory(App.cachePath).create(recursive: true);
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    SharedPreferences.setMockInitialValues({});
    previousAppdata = appdata;
    appdata = Appdata();
    await HistoryManager().init();
    await LocalFavoritesManager().init(dataRoots: [root.path]);
    SharePlatform.instance = MethodChannelShare();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannelShare.channel, (call) async {
      if (call.method == 'shareFilesWithResult') {
        final arguments = call.arguments as Map;
        final path = (arguments['paths'] as List).single as String;
        final captured =
            File('${root.path}/captured-share-${shared.length}.png');
        await File(path).copy(captured.path);
        shared.add(captured);
        return 'task-share-complete';
      }
      return null;
    });
    baseOriginals = [];
    for (var i = 0; i < _colors.length; i++) {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(
          const Rect.fromLTWH(0, 0, 1600, 2400), Paint()..color = _colors[i]);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(1600, 2400);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      picture.dispose();
      final file = File('${root.path}/base-original-$i.png');
      await file.writeAsBytes(bytes!.buffer.asUint8List());
      baseOriginals.add(file);
    }
  });

  setUp(() async {
    appdata.settings = List.of(Appdata().settings);
    appdata.settings[0] = '0';
    appdata.settings[7] = '0';
    appdata.settings[14] = '0';
    appdata.settings[43] = '0';
    appdata.settings[49] = '1';
    appdata.settings[50] = 'cn';
    appdata.settings[55] = '0';
    appdata.settings[76] = '0';
    appdata.implicitData[1] = '0';
    // Give every test its own four file paths. The reader session caches
    // decoders by path; reusing one path across tests lets a later decode
    // resolve a completer whose codec the previous reader already disposed
    // ("Original reader codec has been disposed"). Unique paths isolate the
    // codec lifetime per test instead of relying on cache-clear timing.
    final caseRoot =
        await Directory('${root.path}/case-${caseSerial++}').create();
    originals = [
      for (var i = 0; i < baseOriginals.length; i++)
        await baseOriginals[i].copy('${caseRoot.path}/original-$i.png'),
    ];
    // Still retire any entries an earlier test left live in the SDK cache.
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    saveDialog = _TaskSaveDialog(File(
        '${root.path}/saved-${DateTime.now().microsecondsSinceEpoch}.png'));
    FileSelectorPlatform.instance = saveDialog;
    shared.clear();
    for (final favorite in ImageFavoriteManager.getAll()) {
      ImageFavoriteManager.delete(favorite);
    }
  });

  tearDownAll(() async {
    FileSelectorPlatform.instance = previousFileSelector;
    SharePlatform.instance = previousShare;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannelShare.channel, null);
    HistoryManager().dispose();
    LocalFavoritesManager().dispose();
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    appdata = previousAppdata;
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<ComicReadingPageLogic> open(WidgetTester tester, _TaskReadingData data,
      String layout, ReaderDisplayMode mode,
      {int initialPage = 1,
      ReaderLargeImagePolicy policy = ReaderLargeImagePolicy.safeWhole,
      Size size = const Size(1200, 900)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    appdata.settings[9] = layout;
    appdata.settings[readerImagePipelineSettingIndex] =
        ReaderImagePipelineSettings(
                comic: mode, illust: mode, largeImagePolicy: policy)
            .encode();
    final page = ComicReadingPage(data, initialPage, 1);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        home: page,
        theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue))));
    final logic = StateController.find<ComicReadingPageLogic>();
    // Single-track reader: every display tier renders through the original
    // page widget, so the pixel probe targets it directly.
    final renderer = find.byType(reader.ReaderOriginalPageImage);
    await _until(
        tester,
        () =>
            !logic.isLoading &&
            find
                .descendant(
                    of: renderer,
                    matching: find.byWidgetPredicate(
                        (widget) => widget is RawImage && widget.image != null))
                .evaluate()
                .isNotEmpty,
        reason: 'real ComicReadingPage must present complete image pixels');
    await _pump(tester);
    expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets,
        reason: 'mode=${mode.name} must render through the only track');
    expect(tester.takeException(), isNull);
    return logic;
  }

  /// The four task-owned PNG paths are reused by every reader in this file.
  /// Retire both image caches and give the async source release a real-zone
  /// turn, so the next test cannot resolve a completer whose codec was already
  /// disposed by the reader it just closed (the `codec disposed` flake).
  Future<void> retireImageCaches(WidgetTester tester) async {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  }

  Future<void> close(WidgetTester tester, ComicReadingPageLogic logic,
      _TaskReadingData data) async {
    // Quiesce in-flight image work before unmounting. Disposing a codec while
    // getNextFrame is pending reports "codec has been disposed" through the
    // image resource service, which is unrelated to the operation under test.
    await _pump(tester, frames: 4);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pumpWidget(const SizedBox());
    await _until(
        tester,
        () =>
            !ImageWorkScheduler.shared.hasWork &&
            ReaderPageFileLease.activeLeaseCount == 0 &&
            data.sources.every((source) => source.disposed),
        reason:
            'full reader exit must release sources/native work/decoded layers');
    expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
    expect(App.isReadingActive.value, isFalse);
    expect(ImageTemporaryPool.shared.reservedBytes, 0);
    expect(ImageWorkScheduler.shared.reservedBytes, 0);
    // The existing reader currently owns these non-image controllers through
    // logic; explicit test finalisation prevents unrelated test binding leaks.
    logic.pageController.dispose();
    logic.scrollController.dispose();
    logic.focusNode.dispose();
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    await retireImageCaches(tester);
    expect(tester.takeException(), isNull);
  }

  for (final layout in ['1', '4', '5']) {
    for (final mode in ReaderDisplayMode.values) {
      testWidgets(
          'full reader layout $layout ${mode.name}: native pixels action and ten exits release original sources',
          (tester) async {
        appdata.settings[50] = 'cn';
        for (var iteration = 0; iteration < 10; iteration++) {
          final data = _TaskReadingData(
              originals, 'lifecycle-$layout-${mode.name}-$iteration');
          final logic = await open(tester, data, layout, mode);
          logic.tools = true;
          logic.update();
          await _pump(tester);
          if (iteration == 0) {
            // 1:1 moved from the bottom toolbar into reading settings. Scope
            // the absence check to the toolbar so the settings row's identical
            // icon cannot mask a leftover toolbar button.
            final bottom =
                find.byKey(const ValueKey('reader-bottom-toolbar'));
            expect(bottom, findsOneWidget);
            expect(
                find.descendant(
                    of: bottom, matching: find.byIcon(Icons.zoom_in_map)),
                findsNothing,
                reason: 'the native-pixels button must leave the toolbar');
            expect(
                find.descendant(
                    of: bottom, matching: find.byTooltip('原始像素')),
                findsNothing,
                reason: 'its tooltip must leave with the button');
            for (final icon in [
              Icons.fullscreen,
              Icons.favorite_outline,
              Icons.timer_sharp,
              Icons.format_list_numbered,
              Icons.save_alt,
              Icons.share,
            ]) {
              expect(find.descendant(of: bottom, matching: find.byIcon(icon)),
                  findsWidgets,
                  reason: '$icon must remain reachable on the toolbar');
            }
          }
          final before = logic.photoViewController;
          final sourceCount = data.sources.length;
          logic.showNativePixels();
          await _pump(tester);
          final scaleKey =
              layout == '4' ? -logic.index : logic.activePhotoControllerIndex;
          expect(logic.photoViewController, same(before),
              reason: 'native pixels keeps the pan controller');
          expect(before.scale,
              closeTo(logic.nativePixelScales[scaleKey]!, .00001));
          expect(data.sources.length, sourceCount,
              reason: 'native-scale change should not reopen original sources');
          expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets);
          expect(tester.takeException(), isNull);
          await close(tester, logic, data);
          for (final original in originals) {
            expect(await tester.runAsync(original.exists), isTrue);
          }
        }
      });
    }
  }

  for (final operation in ['save', 'share', 'favorite']) {
    for (final mode in ReaderDisplayMode.values) {
      for (final policy in ReaderLargeImagePolicy.values) {
        testWidgets(
            '$operation ${mode.name}/${policy.name} freezes selected original and metadata while page/chapter/work change',
            (tester) async {
          final data = _TaskReadingData(
              originals, 'frozen-$operation-${mode.name}-${policy.name}');
          final logic = await open(tester, data, '1', mode, policy: policy);
          logic.tools = true;
          logic.update();
          await _pump(tester);
          data.exportGate = Completer<void>();
          data.exportEntered = Completer<ReaderPageIdentity>();
          await tester.tap(find.byIcon(operation == 'save'
              ? Icons.save_alt
              : operation == 'share'
                  ? Icons.share
                  : Icons.favorite_outline));
          await _until(tester, () => data.exportEntered!.isCompleted,
              reason: 'operation must open the frozen page');
          final selected = await data.exportEntered!.future;
          expect(selected.page, 0);
          expect(selected.episode, 1);
          final originalId = data.workId;
          // Let the visible page finish decoding before navigating away. A
          // page jump retires the previous provider; if a frame request is
          // still pending it surfaces as the known "codec has been disposed"
          // image-cache flake instead of exercising the operation.
          await _pump(tester, frames: 4);
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)));
          logic.pageController.jumpToPage(2);
          logic.order = 2;
          data.workId = 'other-work';
          data.label = 'changed-title';
          data.exportGate!.complete();
          if (operation == 'save') {
            await _until(tester, () => saveDialog.calls == 1,
                reason: 'save dialog should receive source file');
            await _pump(tester);
            final digest = await tester
                .runAsync(() => originalImageDigest(saveDialog.target));
            expect(digest,
                await tester.runAsync(() => originalImageDigest(originals[0])));
          } else if (operation == 'share') {
            await _until(tester, () => shared.isNotEmpty,
                reason: 'share plugin should receive source file');
            expect(
                await tester.runAsync(() => originalImageDigest(shared.single)),
                await tester.runAsync(() => originalImageDigest(originals[0])));
          } else {
            await _until(tester, () => ImageFavoriteManager.length == 1,
                reason: 'favorite transaction should finish');
            final favorite = ImageFavoriteManager.getAll().single;
            expect(favorite.id, 'task-original-reader-$originalId');
            expect(favorite.title, 'task-original-title');
            expect(favorite.ep, 1);
            expect(favorite.page, 1);
            expect(favorite.otherInfo['url'], originals[0].path);
            expect(favorite.otherInfo['sourceVersion'], selected.sourceVersion);
            expect(
                favorite.otherInfo['downloadId'], 'task-download-$originalId');
            expect(
                await tester.runAsync(
                    () => originalImageDigest(File(favorite.imagePath))),
                await tester.runAsync(() => originalImageDigest(originals[0])));
          }
          data.exportGate = null;
          data.exportEntered = null;
          await close(tester, logic, data);
        });
      }
    }
  }

  for (final layout in ['4', '5']) {
    testWidgets(
        'layout $layout offers actual visible originals and freezes modal selection across a later pan',
        (tester) async {
      final data = _TaskReadingData(originals, 'selection-$layout');
      final logic =
          await open(tester, data, layout, ReaderDisplayMode.previewFirst);
      if (layout == '4') {
        logic.itemScrollController.jumpTo(index: 0, alignment: -1.3);
        await _pump(tester);
      }
      logic.tools = true;
      logic.update();
      await _pump(tester);
      final visible = layout == '5'
          ? [0, 1]
          : (logic.itemScrollListener.itemPositions.value
              .where((item) =>
                  item.itemLeadingEdge < 1 && item.itemTrailingEdge > 0)
              .map((item) => item.index)
              .toSet()
              .toList()
            ..sort());
      expect(visible.length, greaterThan(1));
      await tester.tap(find.byIcon(Icons.share));
      await _pump(tester);
      expect(find.text('选择屏幕上的图片'), findsOneWidget);
      for (final index in visible) {
        expect(
            find.descendant(
                of: find.byType(SimpleDialog),
                matching: find.widgetWithText(ListTile, '${index + 1}')),
            findsOneWidget);
      }
      logic.index = 4;
      logic.order = 2;
      final chosen = visible.last;
      await tester.tap(find.descendant(
          of: find.byType(SimpleDialog),
          matching: find.widgetWithText(ListTile, '${chosen + 1}')));
      await _until(tester, () => shared.isNotEmpty);
      expect(await tester.runAsync(() => originalImageDigest(shared.single)),
          await tester.runAsync(() => originalImageDigest(originals[chosen])));
      await close(tester, logic, data);
    });
  }

  for (final layout in ['4', '5']) {
    testWidgets(
        'sharp layout $layout shares a selected visible original without waiting for display leases',
        (tester) async {
      final data = _TaskReadingData(originals, 'live-selection-$layout');
      final logic =
          await open(tester, data, layout, ReaderDisplayMode.sharpFirst);
      if (layout == '4') {
        logic.itemScrollController.jumpTo(index: 0, alignment: -1.3);
        await _pump(tester);
      }
      logic.tools = true;
      logic.update();
      await _pump(tester);
      final visible = layout == '5'
          ? [0, 1]
          : (logic.itemScrollListener.itemPositions.value
              .where((item) =>
                  item.itemLeadingEdge < 1 && item.itemTrailingEdge > 0)
              .map((item) => item.index)
              .toSet()
              .toList()
            ..sort());
      expect(visible.length, greaterThan(1));
      final beforePage = logic.index;
      final beforeChapter = logic.order;
      final beforeSources = data.sources.length;
      // The single track keeps no display residency: a static page's codec is
      // released once its frame is delivered, so no page-file lease outlives
      // the decode. What must hold instead is that the visible page needs no
      // new source before the share, which the count below pins.
      expect(ReaderPageFileLease.activeLeaseCount, 0,
          reason: 'a settled static page holds no file lease');
      expect(data.sources.length, beforeSources);

      await tester.tap(find.byIcon(Icons.share));
      await _pump(tester);
      expect(find.text('选择屏幕上的图片'), findsOneWidget);
      final operationSources = data.sources.sublist(beforeSources);
      expect(operationSources.map((source) => source.identity.page).toList(),
          visible);
      for (final index in visible) {
        expect(
            find.descendant(
                of: find.byType(SimpleDialog),
                matching: find.widgetWithText(ListTile, '${index + 1}')),
            findsOneWidget);
      }
      final chosen = visible.last;
      await tester.tap(find.descendant(
          of: find.byType(SimpleDialog),
          matching: find.widgetWithText(ListTile, '${chosen + 1}')));
      await _until(tester, () => shared.length == 1,
          reason:
              'share completes while the unchanged sharp reader stays open');
      expect(logic.index, beforePage);
      expect(logic.order, beforeChapter);
      expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets);
      expect(await tester.runAsync(() => originalImageDigest(shared.single)),
          await tester.runAsync(() => originalImageDigest(originals[chosen])));
      // The single track keeps no display residency: sharing publishes the
      // original and releases its codec, so neither a page-file lease nor the
      // operation's source outlives it. What must still hold is that the open
      // reader session itself did not tear down.
      expect(operationSources.every((source) => source.disposed), isTrue,
          reason: 'publishing a share retires its own sources');
      expect(find.byType(reader.ReaderOriginalPageImage), findsWidgets);
      expect(ReaderPageFileLease.activeLeaseCount, 0,
          reason: 'publishing a share leaves no decode lease behind');
      await close(tester, logic, data);
      expect(operationSources.every((source) => source.disposed), isTrue);
      expect(ReaderPageFileLease.activeLeaseCount, 0);
    });
  }

  // Width coverage runs after the operation/selection workflows: these two
  // readers are the last users of the same four original files, so retiring
  // their decoded entries cannot race a later share test.
  for (final size in [const Size(320, 640), const Size(400, 800)]) {
    testWidgets(
        'bottom toolbar keeps the remaining actions without new overflow at $size',
        (tester) async {
      appdata.settings[50] = 'cn';
      final data = _TaskReadingData(
          originals, 'toolbar-${size.width.round()}x${size.height.round()}');
      final logic = await open(
          tester, data, '1', ReaderDisplayMode.sharpFirst,
          policy: ReaderLargeImagePolicy.strictOriginal, size: size);
      logic.tools = true;
      logic.update();
      await _pump(tester);
      final bottom = find.byKey(const ValueKey('reader-bottom-toolbar'));
      expect(bottom, findsOneWidget);
      for (final icon in [
        Icons.fullscreen,
        Icons.favorite_outline,
        Icons.timer_sharp,
        Icons.format_list_numbered,
        Icons.save_alt,
        Icons.share,
      ]) {
        expect(find.descendant(of: bottom, matching: find.byIcon(icon)),
            findsWidgets,
            reason: '$icon must remain reachable at $size');
      }
      expect(find.descendant(of: bottom, matching: find.byIcon(Icons.zoom_in_map)),
          findsNothing);
      expect(find.descendant(of: bottom, matching: find.byTooltip('原始像素')),
          findsNothing);
      final overflow = tester.takeException();
      if (overflow != null) {
        // This Row already overflowed before 051 under the wide Ahem font. The
        // 149/69 baseline is DERIVED from the post-change 101/21 plus the 48 px
        // button that was removed; it was not measured by checking out the old
        // toolbar. A new button or a wider label would push the value past the
        // recorded post-change cap.
        final pixels = _overflowPixels(overflow);
        expect(pixels, isNotNull,
            reason: 'only the known bottom-toolbar overflow is tolerated: '
                '$overflow');
        final cap = (size.width <= 320 ? 101.0 : 21.0);
        expect(pixels!, lessThanOrEqualTo(cap + .1),
            reason: 'the 1:1 removal must not add toolbar overflow at $size');
      }
      await close(tester, logic, data);
      // Width cases run last, but make the codec hand-off explicit: they add
      // two more readers over the same files and must not poison any suite that
      // appends tests after this loop.
      await retireImageCaches(tester);
      expect(tester.takeException(), isNull);
    });
  }
}
