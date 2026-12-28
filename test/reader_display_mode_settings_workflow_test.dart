// Single-track reader: the display-mode / large-image-policy entries stay
// visible but inert ('等待优化' pending copy). This file replaces the former
// per-tier selector workflow, whose preview/sharp/whole renderers no longer
// exist, with the contracts the surviving reader actually guarantees:
//  1. both settings entries and the in-reader row render disabled;
//  2. tapping them changes nothing (no picker opens, no policy is written);
//  3. a stored legacy tier is normalized to strictOriginal at startup and
//     the reader renders ReaderOriginalPageImage over the source provider.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:photo_view/photo_view.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:picakeep/pages/settings/settings_page.dart' as settings;
import 'package:shared_preferences/shared_preferences.dart';

const _comicTitle = '漫画图片显示';
const _illustTitle = '插画 / 图集图片显示';
const _imageTitle = '图片显示';
const _policyTitle = '清晰优先·图片加载方式';
const _nativeTitle = '原始像素（1:1）';
const _pending = '等待优化';

/// Source IO always fails, so the reader settles on its failure state; the
/// provider factory still runs (the single track's own load path).
class _FailingReadingData extends reader.ReadingData {
  _FailingReadingData(this.sourceKey);

  int sourceLoads = 0;
  int providerLoads = 0;
  int providerCreations = 0;
  int invalidations = 0;
  final urls = const ['first', 'second', 'third'];

  @override
  final String sourceKey;
  @override
  String get id => 'reader-settings-fixture';
  @override
  String get downloadId => id;
  @override
  String get title => 'Reader settings fixture';
  @override
  ComicType get comicType => ComicType.jm;
  @override
  FavoriteType get favoriteType => FavoriteType.jm;
  @override
  bool get hasEp => false;
  @override
  Map<String, String>? get eps => null;
  @override
  bool get downloaded => false;
  @override
  Future<List<String>> loadEpNetwork(int ep) async => urls;
  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) {
    providerLoads++;
    return Stream.value(const <int>[]);
  }

  @override
  ImageProvider createImageProvider(int ep, int page, String url,
      {StreamImageAbortSignal? abortSignal}) {
    providerCreations++;
    return super.createImageProvider(ep, page, url, abortSignal: abortSignal);
  }

  @override
  Future<void> invalidateImage(int ep, int page, String url) async {
    invalidations++;
  }

  @override
  Future<ReaderPageSource> resolvePageSource(
      int ep, int page, String url) async {
    sourceLoads++;
    throw const FileSystemException('fixture source failure');
  }
}

/// A real readable PNG on disk, served through the source's own file path so
/// the single track resolves and paints actual pixels.
class _ValidProviderReadingData extends _FailingReadingData {
  _ValidProviderReadingData(this.bytes, {this.isDownloaded = false})
      : super('jm');
  final List<int> bytes;
  final bool isDownloaded;
  File? pageFile;

  @override
  String get id => 'reader-settings-single-track-fixture';

  @override
  bool get downloaded => isDownloaded;

  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) {
    providerLoads++;
    return Stream.value(bytes);
  }

  @override
  Future<ReaderPageSource> resolvePageSource(
      int ep, int page, String url) async {
    sourceLoads++;
    return FileReaderPageSource(
      identity: ReaderPageIdentity(
          sourceKey: sourceKey,
          workId: id,
          downloadId: downloadId,
          episode: ep,
          page: page,
          sourceVersion: '1'),
      file: pageFile!,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory taskRoot;
  late List<String> savedSettings;
  late List<String> savedImplicit;
  late bool savedLogging;

  setUpAll(() async {
    taskRoot = await Directory.systemTemp.createTemp('reader-settings-046-');
    App.dataPath = taskRoot.path;
    App.cachePath = '${taskRoot.path}/cache';
    await Directory(App.cachePath).create();
  });

  tearDownAll(() async {
    expect(taskRoot.path.split(Platform.pathSeparator).last,
        startsWith('reader-settings-046-'));
    await taskRoot.delete(recursive: true);
  });

  setUp(() {
    savedSettings = List.of(appdata.settings);
    savedImplicit = List.of(appdata.implicitData);
    savedLogging = LogManager.recordingEnabled;
    LogManager.recordingEnabled = false;
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    SharedPreferences.setMockInitialValues({});
    appdata.settings[0] = '1';
    appdata.settings[9] = '1';
    appdata.settings[28] = '0';
    appdata.settings[43] = '0';
    appdata.settings[49] = '0';
    appdata.settings[50] = 'zh';
    appdata.settings[55] = '0';
    appdata.settings[readerImagePipelineSettingIndex] =
        const ReaderImagePipelineSettings(
      largeImagePolicy: ReaderLargeImagePolicy.strictOriginal,
      legacyComic: 'comic-marker',
      legacyIllust: 'illust-marker',
    ).encode();
    reader.TapController.reset();
    reader.TapController.lastScrollTime = DateTime(2023);
  });

  tearDown(() {
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicit;
    LogManager.recordingEnabled = savedLogging;
    reader.TapController.reset();
  });

  ReaderImagePipelineSettings currentConfig() =>
      ReaderImagePipelineSettings.tryParse(
          appdata.settings[readerImagePipelineSettingIndex])!;

  Finder settingRow(String title) =>
      find.ancestor(of: find.text(title), matching: find.byType(ListTile));

  ListTile rowTile(WidgetTester tester, String title) =>
      tester.widget<ListTile>(settingRow(title));

  /// Collects the titles of the reader panel's [ListTile]s in tree order.
  /// The panel is a plain [Column], so tree order is also visual order.
  List<String> readerTileTitles(WidgetTester tester) {
    final titles = <String>[];
    for (final element in find
        .descendant(
          of: find.byType(reader.ReadingSettings),
          matching: find.byType(ListTile),
        )
        .evaluate()) {
      final title = (element.widget as ListTile).title;
      if (title is Text && title.data != null) {
        titles.add(title.data!);
      }
    }
    return titles;
  }

  /// Every display-tier entry must be present, disabled and labelled pending.
  void expectInert(WidgetTester tester, String title) {
    expect(settingRow(title), findsOneWidget,
        reason: '$title must stay visible so users can still find it');
    expect(rowTile(tester, title).enabled, isFalse,
        reason: '$title is visible but must not be selectable');
    expect(
        find.descendant(of: settingRow(title), matching: find.text(_pending)),
        findsOneWidget,
        reason: '$title must read as pending optimisation');
  }

  /// Native IO/completer cancellation is not driven by FakeAsync alone.
  Future<void> pumpIoFrame(WidgetTester tester) async {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    tester.binding.scheduleFrame();
    await tester.pump(const Duration(milliseconds: 16));
  }

  Future<void> settleUiAndIo(WidgetTester tester) async {
    var quietFrames = 0;
    for (var i = 0; i < 240; i++) {
      await pumpIoFrame(tester);
      if (tester.binding.hasScheduledFrame) {
        quietFrames = 0;
      } else if (++quietFrames == 3) {
        return;
      }
    }
    fail('Reader/settings widgets did not settle after native IO and frames');
  }

  Future<void> pumpGlobalSettings(WidgetTester tester, {Key? key}) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: Scaffold(
        key: key,
        body: const SingleChildScrollView(
          child: settings.ReadingSettings(width: 400),
        ),
      ),
    ));
    await settleUiAndIo(tester);
  }

  Future<(_ValidProviderReadingData, reader.ComicReadingPageLogic)> pumpReader(
      WidgetTester tester, List<int> png,
      {bool openMenu = true, bool downloaded = false}) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final file = File('${taskRoot.path}/single-track.png');
    // Real file IO must run outside the fake clock: awaiting writeAsBytes
    // directly in a testWidgets body leaves its completion in the real zone,
    // which never advances under FakeAsync, so the whole test hangs.
    await tester.runAsync(() => file.writeAsBytes(png));
    final data = _ValidProviderReadingData(png, isDownloaded: downloaded)
      ..pageFile = file;
    final page = reader.ComicReadingPage(data, 1, 1);
    final logic = StateController.find<reader.ComicReadingPageLogic>();
    logic.urls = data.urls;
    logic.isLoading = false;
    logic.scrollManager = reader.ScrollManager(logic);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      logic.clearPhotoViewControllers();
      logic.pageController.dispose();
      logic.scrollController.dispose();
      logic.focusNode.dispose();
      logic.dispose();
      await settleUiAndIo(tester);
    });
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: Scaffold(body: Builder(builder: (context) {
        return StateBuilder<reader.ComicReadingPageLogic>(builder: (logic) {
          return Stack(children: [
            page.buildComicView(logic, context, 'single-track-settings'),
            Positioned(
              top: 0,
              left: 0,
              child: TextButton(
                onPressed: () => reader.showSettings(context),
                child: const Text('open-settings'),
              ),
            ),
          ]);
        });
      })),
    ));
    await settleUiAndIo(tester);
    if (openMenu) {
      await tester.tap(find.text('open-settings'));
      await settleUiAndIo(tester);
      expect(find.byType(reader.ReadingSettings), findsOneWidget);
    }
    return (data, logic);
  }

  for (final title in [_comicTitle, _illustTitle]) {
    testWidgets('$title entry stays visible, disabled and pending',
        (tester) async {
      await pumpGlobalSettings(tester);
      expectInert(tester, title);
      final select = find.descendant(
          of: settingRow(title), matching: find.byType(PopupMenuButton<String>));
      expect(select, findsOneWidget,
          reason: 'the tier name stays on screen as an inert value');
      expect(tester.widget<PopupMenuButton<String>>(select).enabled, isFalse,
          reason: 'the picker itself must be disabled, not merely restyled');
      await tester.tap(select, warnIfMissed: false);
      await settleUiAndIo(tester);
      expect(find.byType(PopupMenuItem<String>), findsNothing,
          reason: 'a disabled entry opens no menu');
      await tester.tap(settingRow(title), warnIfMissed: false);
      await settleUiAndIo(tester);
      expect(currentConfig().comic, ReaderDisplayMode.sharpFirst);
      expect(currentConfig().illust, ReaderDisplayMode.sharpFirst);
      expect(currentConfig().legacyComic, 'comic-marker');
      expect(currentConfig().legacyIllust, 'illust-marker');
      expect(currentConfig().largeImagePolicy,
          ReaderLargeImagePolicy.strictOriginal);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('policy entry stays visible, disabled and pending',
      (tester) async {
    await pumpGlobalSettings(tester);
    expectInert(tester, _policyTitle);
    await tester.tap(settingRow(_policyTitle), warnIfMissed: false);
    await settleUiAndIo(tester);
    expect(currentConfig().largeImagePolicy,
        ReaderLargeImagePolicy.strictOriginal);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reader menu display entry stays visible, disabled and pending',
      (tester) async {
    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    await pumpReader(tester, bytes);
    // Both pending rows now sit at the tail of the main list; scroll to them
    // before asserting/tapping so the test cannot pass by tapping empty space.
    await tester.ensureVisible(settingRow(_imageTitle));
    expectInert(tester, _imageTitle);
    await tester.ensureVisible(settingRow(_policyTitle));
    expectInert(tester, _policyTitle);
    final select = find.descendant(
        of: settingRow(_imageTitle),
        matching: find.byType(PopupMenuButton<String>));
    expect(tester.widget<PopupMenuButton<String>>(select).enabled, isFalse);
    await tester.tap(select, warnIfMissed: false);
    await settleUiAndIo(tester);
    expect(find.byType(PopupMenuItem<String>), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'reader settings puts the two pending entries last in the main list',
      (tester) async {
    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    await pumpReader(tester, bytes);
    final titles = readerTileTitles(tester);
    expect(titles.length, greaterThanOrEqualTo(3));
    expect(titles.sublist(titles.length - 3),
        [_imageTitle, _policyTitle, '设置分流'],
        reason: 'pending placeholders must sit just before 设置分流');
    expect(titles, contains('显示页面信息'),
        reason: 'the positive-control row must be present before ordering it');
    expect(titles.indexOf('显示页面信息'), lessThan(titles.indexOf(_imageTitle)),
        reason: 'usable settings stay ahead of the pending placeholders');
    await tester.ensureVisible(settingRow(_imageTitle));
    expectInert(tester, _imageTitle);
    await tester.ensureVisible(settingRow(_policyTitle));
    expectInert(tester, _policyTitle);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'native pixels action applies the published scale, closes the panel and keeps the pipeline',
      (tester) async {
    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    final (data, logic) = await pumpReader(tester, bytes);
    final controller = logic.photoViewController;
    final pipelineBefore = appdata.settings[readerImagePipelineSettingIndex];
    final loadsBefore = data.sourceLoads;
    final row = settingRow(_nativeTitle);
    expect(row, findsOneWidget,
        reason: 'the native-pixel entry moved from the toolbar into settings');
    await tester.ensureVisible(row);
    logic.nativePixelScales[logic.activePhotoControllerIndex] = 2.5;
    await tester.tap(row);
    await settleUiAndIo(tester);
    expect(find.byType(reader.ReadingSettings), findsNothing,
        reason: 'applying 1:1 closes the panel so the effect is visible');
    expect(controller.scale, closeTo(2.5, .00001));
    expect(data.sourceLoads, loadsBefore,
        reason: 'a view-scale action must not reopen the page source');
    expect(appdata.settings[readerImagePipelineSettingIndex], pipelineBefore,
        reason: 'a view-scale action must not rewrite the stored pipeline');
    expect(appdata.settings[readerImagePipelineSettingIndex],
        isNot(contains('"scale"')),
        reason: '1:1 is not a persisted setting');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'native pixels row stays tappable when the page publishes its scale after the panel opened',
      (tester) async {
    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    final (_, logic) = await pumpReader(tester, bytes);
    final controller = logic.photoViewController;
    final scaleBefore = controller.scale;
    final pipelineBefore = appdata.settings[readerImagePipelineSettingIndex];
    // Simulate a page whose native ratio has not been reported yet: the row
    // must not have been disabled from a build-time snapshot.
    logic.nativePixelScales.clear();
    final row = settingRow(_nativeTitle);
    await tester.ensureVisible(row);
    await tester.tap(row);
    await settleUiAndIo(tester);
    expect(find.byType(reader.ReadingSettings), findsOneWidget,
        reason: 'an unavailable page keeps the panel open for a retry');
    expect(find.textContaining('当前页尚未就绪'), findsOneWidget,
        reason: 'the row reports why nothing happened');
    expect(controller.scale, scaleBefore,
        reason: 'no scale is applied before the page reports one');
    expect(appdata.settings[readerImagePipelineSettingIndex], pipelineBefore);
    // The image becomes ready while the same panel is still open.
    logic.nativePixelScales[logic.activePhotoControllerIndex] = 2.5;
    await tester.tap(row);
    await settleUiAndIo(tester);
    expect(controller.scale, closeTo(2.5, .00001),
        reason: 'the retry must read the scale again, not a build-time snapshot');
    expect(find.byType(reader.ReadingSettings), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('native pixels row is visible and effective in continuous mode',
      (tester) async {
    appdata.settings[9] = '4';
    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    final (_, logic) = await pumpReader(tester, bytes);
    expect(logic.readingMethod, reader.ReadingMethod.topToBottomContinuously);
    final row = settingRow(_nativeTitle);
    expect(row, findsOneWidget,
        reason: 'the row is not hidden with the non-continuous 图片缩放 block');
    await tester.ensureVisible(row);
    final controller = logic.photoViewController;
    // Continuous mode keys its native scale by -index, not by the active pan
    // controller index (which is always 0 in this layout).
    logic.nativePixelScales[-logic.index] = 2.5;
    await tester.tap(row);
    await settleUiAndIo(tester);
    expect(controller.scale, closeTo(2.5, .00001),
        reason: 'the getter must use the continuous-mode key');
    expect(find.byType(reader.ReadingSettings), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('native pixels action works in double-page layout',
      (tester) async {
    appdata.settings[9] = '5';
    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    final (_, logic) = await pumpReader(tester, bytes);
    expect(logic.readingMethod.isTwoPage, isTrue);
    final row = settingRow(_nativeTitle);
    await tester.ensureVisible(row);
    final controller = logic.photoViewController;
    final scaleKey = logic.activePhotoControllerIndex;
    logic.nativePixelScales[scaleKey] = 2.5;
    await tester.tap(row);
    await settleUiAndIo(tester);
    expect(controller.scale, closeTo(2.5, .00001),
        reason: 'the double-page gallery must reach the shared 1:1 action');
    expect(find.byType(reader.ReadingSettings), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'downloaded reader ends with the two pending entries and no settings fork',
      (tester) async {
    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    await pumpReader(tester, bytes, downloaded: true);
    final titles = readerTileTitles(tester);
    expect(titles.sublist(titles.length - 2), [_imageTitle, _policyTitle],
        reason: 'without 设置分流 the pending placeholders are the list tail');
    expect(titles, isNot(contains('设置分流')));
    expect(titles, contains(_nativeTitle));
    await tester.ensureVisible(settingRow(_imageTitle));
    expectInert(tester, _imageTitle);
    await tester.ensureVisible(settingRow(_policyTitle));
    expectInert(tester, _policyTitle);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reversing tap paging still toggles and leaves rotation alone',
      (tester) async {
    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    await pumpReader(tester, bytes);
    final row = settingRow('反转点按翻页');
    await tester.ensureVisible(row);
    final rotationBefore = appdata.settings[76];
    final pipelineBefore = appdata.settings[readerImagePipelineSettingIndex];
    await tester.tap(find.descendant(of: row, matching: find.byType(Switch)));
    await settleUiAndIo(tester);
    expect(appdata.settings[70], '1');
    await tester.tap(find.descendant(of: row, matching: find.byType(Switch)));
    await settleUiAndIo(tester);
    expect(appdata.settings[70], '0');
    expect(appdata.settings[76], rotationBefore);
    expect(appdata.settings[readerImagePipelineSettingIndex], pipelineBefore);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'legacy previewFirst setting migrates to strictOriginal and renders the original page',
      (tester) async {
    // A user who left the reader on the preview tier (or on a legacy quality
    // switch) must land on the only surviving track after startup.
    appdata.settings[readerImagePipelineSettingIndex] =
        const ReaderImagePipelineSettings(
      comic: ReaderDisplayMode.previewFirst,
      illust: ReaderDisplayMode.previewFirst,
      largeImagePolicy: ReaderLargeImagePolicy.safeWhole,
      legacyComic: 'legacy-comic-1',
      legacyIllust: 'legacy-illust-0',
    ).encode();
    final migrated = normalizeReaderImagePipelineSettings(
        appdata.settings[readerImagePipelineSettingIndex],
        legacyComic: 'ignored-comic',
        legacyIllust: 'ignored-illust');
    appdata.settings[readerImagePipelineSettingIndex] = migrated;
    final parsed = ReaderImagePipelineSettings.tryParse(migrated)!;
    expect(parsed.largeImagePolicy, ReaderLargeImagePolicy.strictOriginal,
        reason: 'no historical tier survives the startup normalization');
    expect(parsed.legacyComic, 'legacy-comic-1',
        reason: 'an already-stored legacy pair is carried through verbatim');
    expect(parsed.legacyIllust, 'legacy-illust-0');
    expect(parsed.comic, ReaderDisplayMode.previewFirst,
        reason: 'the display tier field is preserved for backup/restore');

    final bytes = Uint8List.fromList(img.encodePng(
        img.Image(width: 400, height: 560)..clear(img.ColorRgb8(20, 100, 180))));
    final (data, _) = await pumpReader(tester, bytes, openMenu: false);
    expect(data.sourceLoads, greaterThan(0),
        reason: 'the single track resolves a real file for every page');
    expect(find.byType(reader.ReaderOriginalPageImage, skipOffstage: false),
        findsWidgets,
        reason: 'the migrating user reads through the original renderer');
    final providers = <ImageProvider>[
      for (final view in tester.widgetList<PhotoView>(
          find.byType(PhotoView, skipOffstage: false)))
        if (view.imageProvider != null) view.imageProvider!,
      for (final image in tester.widgetList<Image>(
          find.byType(Image, skipOffstage: false)))
        image.image,
    ];
    expect(providers, isNotEmpty);
    for (final provider in providers) {
      expect(provider, isNot(isA<ResizeImage>()),
          reason: 'the original track never resizes the decode target');
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('a corrupted stored policy still opens on the original track',
      (tester) async {
    appdata.settings[readerImagePipelineSettingIndex] = '{broken-json';
    await pumpGlobalSettings(tester);
    expectInert(tester, _comicTitle);
    expectInert(tester, _illustTitle);
    // The reader itself falls back to typed defaults rather than failing.
    appdata.settings[readerImagePipelineSettingIndex] =
        normalizeReaderImagePipelineSettings('{broken-json');
    expect(currentConfig().largeImagePolicy,
        ReaderLargeImagePolicy.strictOriginal);
    expect(tester.takeException(), isNull);
  });
}
