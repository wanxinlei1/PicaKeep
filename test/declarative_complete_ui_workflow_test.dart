// Two real end-to-end routes: definition -> interpreter/loopback transport ->
// production pages/callbacks -> SQLite/queue files -> recreated runtime/queue ->
// removed-source offline reader. Only platform folders and socket destination
// are injected; sources, providers, chapter writers and image decoders are real.
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/comic_source/declarative/transport.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/declarative_identity.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/pages/explore/explore_result_page.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/online_comic/chapter_download_selection.dart';
import 'package:picakeep/pages/online_comic/declarative_comic_page.dart';
import 'package:picakeep/pages/online_search/online_search_page.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'support/cover_lifecycle_fixture.dart';
import 'support/declarative_ui_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
  @override
  Future<String?> getTemporaryPath() async => p.join(root, 'tmp');
}

Future<void> _tick(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
  await tester.pump(const Duration(milliseconds: 30));
}

Future<void> _until(
    WidgetTester tester, bool Function() condition, String reason) async {
  for (var n = 0; n < 240 && !condition(); n++) {
    await _tick(tester);
  }
  expect(condition(), isTrue, reason: '$reason; ${_readerSnapshot()}');
  expect(tester.takeException(), isNull, reason: reason);
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  // Button callbacks initiate real socket/file work. Start that callback in the
  // real async zone, rather than retaining a queue tail in FakeAsync after exit.
  await tester.runAsync(() => tester.tap(target));
  for (var n = 0; n < 12; n++) {
    await _tick(tester);
  }
}

Widget _app(Widget home) => MaterialApp(
    navigatorKey: App.navigatorKey,
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue)),
    home: home);
Future<void> _pop(WidgetTester tester) async {
  App.navigatorKey.currentState!.pop();
  for (var n = 0; n < 16; n++) {
    await _tick(tester);
  }
}

Finder _readerPixels(int width) => find.descendant(
    of: find.byType(ComicReadingPage),
    matching: find.byWidgetPredicate((widget) =>
        widget is RawImage &&
        widget.image?.width == width &&
        widget.image?.height == 12),
    skipOffstage: false);

String _readerSnapshot() {
  final pixels = find.descendant(
      of: find.byType(ComicReadingPage), matching: find.byType(RawImage));
  final dimensions = pixels.evaluate().map((element) {
    final image = (element.widget as RawImage).image;
    return image == null ? 'null' : '${image.width}x${image.height}';
  }).toList();
  final messages = find
      .descendant(
          of: find.byType(ComicReadingPage), matching: find.byType(Text))
      .evaluate()
      .map((element) => (element.widget as Text).data)
      .whereType<String>()
      .toList();
  return 'raw=$dimensions, text=$messages, '
      'quota=${ImageDiskQuota.shared.lastRejection}';
}

Future<void> _chapter(
    WidgetTester tester, String label, int order, int width) async {
  var logic = StateController.find<ComicReadingPageLogic>();
  if (!logic.tools) {
    await tester.tapAt(const Offset(600, 450));
    for (var n = 0; n < 12; n++) {
      await _tick(tester);
    }
  }
  await _tap(tester, find.byIcon(Icons.format_list_numbered).last);
  await _tap(tester, find.text(label).last);
  await _until(
      tester,
      () =>
          (logic = StateController.find<ComicReadingPageLogic>()).order ==
              order &&
          !logic.isLoading &&
          _readerPixels(width).evaluate().isNotEmpty,
      'reader chapter $order must decode the fixture pixels, rather than show a placeholder');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late DeclarativeUiFixture site;
  final originalPaths = PathProviderPlatform.instance;
  final originalQuota = ImageDiskQuota.overrideForTesting;
  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('pk059_ui_complete_');
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: p.join(root.path, 'app'));
    // Widget tests have no OS plugin channel/native DLL deployment. Only the
    // physical-space observation is supplied; quota admission, file inventory,
    // active reservations and complete-image decoding remain production code.
    ImageDiskQuota.overrideForTesting = ImageDiskQuota(
        roots: () => [App.cachePath],
        idleLimitBytes: () => 64 << 20,
        space: (_) async => const ImageDiskSpace(4 << 30, 'fixture-volume'));
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    LogManager.recordingEnabled = false;
    site = DeclarativeUiFixture();
    await site.start();
    DeclarativeSources.runtimeFactoryOverride = (record) => DeclarativeRuntime(
        record.definition, record.installationId,
        transport:
            DeclarativeTransport(record.definition, testOrigin: site.origin));
    await HistoryManager().init();
    await LocalFavoritesManager().init(dataRoots: [root.path]);
  });
  tearDownAll(() async {
    debugPrint('[059 fixture cleanup] pause and queue flush');
    OnlineDownloadManager.instance.pauseAll();
    await OnlineDownloadManager.instance
        .persistQueue()
        .timeout(const Duration(seconds: 10));
    for (final runtime in DeclarativeSources.runtimes.values) {
      runtime.transport.close();
    }
    DeclarativeSources.runtimes.clear();
    DeclarativeSources.runtimeFactoryOverride = null;
    ComicSource.sources.clear();
    ExploreBindings.debugSetInstance(null);
    DownloadManager().dispose();
    HistoryManager().dispose();
    LocalFavoritesManager().dispose();
    await closeCoverLifecycleFixture();
    // The real favorite/download visibility resolver opens app/local_trash.db.
    // Its process singleton owns that handle independently of all three above.
    LocalTrashStore.instance.dispose();
    debugPrint('[059 fixture cleanup] close loopback');
    await site.close().timeout(const Duration(seconds: 10));
    // All generated artifacts live under this resolved task-owned temporary root.
    if (await root.exists()) await root.delete(recursive: true);
    debugPrint('[059 fixture cleanup] disposed');
    PathProviderPlatform.instance = originalPaths;
    ImageDiskQuota.overrideForTesting = originalQuota;
    setManagedDataRootOverride(null);
  });

  for (final html in [false, true]) {
    testWidgets(
        '${html ? 'HTML' : 'JSON'} complete production UI / restart / removed offline source',
        (tester) async {
      void phase(String name) =>
          debugPrint('[059 ${html ? 'HTML' : 'JSON'}] $name');
      phase('setup begin');
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() async {
        // Queue callbacks created while a widget test uses FakeAsync must drain
        // before that zone is retired; tearDownAll cannot advance its clock.
        await tester.runAsync(() async {
          OnlineDownloadManager.instance.pauseAll();
          await OnlineDownloadManager.instance
              .persistQueue()
              .timeout(const Duration(seconds: 10));
        });
        await tester.pumpWidget(const SizedBox.shrink());
        for (var n = 0; n < 20; n++) {
          await _tick(tester);
        }
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
      });
      appdata = Appdata();
      appdata.settings[0] = '0';
      appdata.settings[7] = '0';
      appdata.settings[9] = '0';
      appdata.settings[14] = '0';
      appdata.settings[43] = '0';
      appdata.settings[49] = '1';
      appdata.settings[50] = 'cn';
      appdata.settings[55] = '0';
      appdata.settings[76] = '0';
      appdata.settings[25] = '1';
      appdata.settings[22] = p.join(root.path, 'download');
      appdata.settings[readerImagePipelineSettingIndex] =
          const ReaderImagePipelineSettings(
                  comic: ReaderDisplayMode.sharpFirst,
                  illust: ReaderDisplayMode.sharpFirst)
              .encode();
      site.requests.clear();
      site.requestHeaders.clear();
      site.failSecondChapter = false;
      ComicSource.sources.clear();
      final registry = ExploreRegistry(
          sourceEnabled: (key) => ComicSource.find(key)?.isEnabled ?? false);
      ExploreBindings.debugSetInstance(ExploreBindings.forTesting(registry));
      final definition = site.definition(html: html);
      phase('source install begin');
      await tester.runAsync(
          () => DeclarativeSources.install(definition, provenance: 'local'));
      phase('source install complete');
      var runtime = DeclarativeSources.runtimes[definition.key]!;
      var source = ComicSource.require(definition.key);
      final installation = runtime.installationId;
      final config = ComicSourceSettings.fromSettings(appdata.settings)
        ..defaultSearchSource = definition.key;
      config.writeTo(appdata.settings);
      await tester.runAsync(() => DownloadManager().init());
      phase('download manager ready');

      // Search uses the actual entry UI, source query model and runtime adapter.
      await tester.pumpWidget(_app(const OnlineSearchPage()));
      await tester.enterText(
          find.byKey(const ValueKey('online-search-input')), 'neutral & # + 雪');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await _until(
          tester,
          () =>
              find.byType(OnlineSearchResultPage).evaluate().isNotEmpty &&
              find.text('Neutral workflow book').evaluate().isNotEmpty,
          'real source search must render its mapped card');
      expect(
          site.requests
              .firstWhere((url) => url.path == '/search')
              .queryParameters['q'],
          'neutral & # + 雪');
      phase('search card complete');
      final searchCalls =
          site.requests.where((url) => url.path == '/search').length;
      await _tap(tester, find.text('Neutral workflow book').first);
      await _until(
          tester,
          () =>
              find.byType(DeclarativeComicPage).evaluate().isNotEmpty &&
              find.text('Chapter A').evaluate().isNotEmpty,
          'search card must open its production declared detail');
      phase('detail complete');
      await _tap(tester, find.text('Chapter A').first);
      await _until(
          tester,
          () =>
              find.byType(ComicReadingPage).evaluate().isNotEmpty &&
              _readerPixels(8).evaluate().isNotEmpty,
          'online chapter A pixels');
      await _chapter(tester, 'Chapter B', 2, 10);
      phase('reader A/B pixels complete');
      expect(site.requests.any((url) => url.path == '/images/a'), isTrue);
      expect(site.requests.any((url) => url.path == '/images/b'), isTrue);
      await _pop(tester);

      // The production folder transaction supplies the durable installation ID.
      await _tap(
          tester, find.byKey(const ValueKey('online-comic-favorite-action')));
      final folder = html ? 'Neutral HTML folder' : 'Neutral JSON folder';
      await tester.enterText(find.byType(TextField).last, folder);
      await _tap(tester, find.text('新建并选中').last);
      await _tap(tester, find.text('完成').last);
      final favorites = LocalFavoritesManager().getAllComics(folder);
      phase('favorite folder submitted');
      expect(
          favorites.single.target, declarativeReference(installation, 'book'));
      expect(favorites.single.candidateDownloadIds(),
          contains(runtime.downloadId('book')));
      await _pop(tester);
      expect(find.byType(OnlineSearchResultPage), findsOneWidget);
      expect(site.requests.where((url) => url.path == '/search').length,
          searchCalls,
          reason: 'detail/reader return must reuse the search route');
      await _pop(tester);
      final selectedFavorites = <FavoriteItem>[];
      await tester.pumpWidget(_app(Scaffold(
          body: ComicsPageView(
              folder: folder, selectedComics: selectedFavorites))));
      await _until(
          tester,
          () => find.byType(LocalFavoriteTile).evaluate().isNotEmpty,
          'saved favorite must render from the real SQLite folder');
      await _tap(tester, find.text('Neutral workflow book').first);
      await _until(
          tester,
          () =>
              find.byType(DeclarativeComicPage).evaluate().isNotEmpty &&
              find.text('Chapter B').evaluate().isNotEmpty,
          'favorite tile must resolve same installation online detail');
      phase('favorite tile return complete');
      await _pop(tester);

      // A disabled declared favorite never leaves its controlled transport.
      await tester
          .runAsync(() => ComicSourcePreferences.setEnabled(source, false));
      final noNetwork = site.requests.length;
      await tester.pumpWidget(_app(Scaffold(
          body: LocalFavoriteTile(
              comic: favorites.single,
              folderName: folder,
              onDelete: () {},
              enableLongPressed: false))));
      for (var n = 0; n < 15; n++) {
        await _tick(tester);
      }
      expect(site.requests.length, noNetwork,
          reason: 'disabled source cover must be a placeholder');
      await tester
          .runAsync(() => ComicSourcePreferences.setEnabled(source, true));
      phase('disabled cover no network complete');

      // Browse is the same real interpreter consumed by production Explore UI.
      await tester.pumpWidget(_app(ExploreResultPage(
          sourceKey: source.key,
          entryId: '${source.key}.latest',
          title: 'Neutral latest')));
      await _until(
          tester,
          () => find.text('Neutral workflow book').evaluate().isNotEmpty,
          'declared browse must render through registry/provider/UI');
      expect(
          site.requests
              .lastWhere((url) => url.path == '/browse')
              .queryParameters['section'],
          'latest');
      await _tap(tester, find.text('Neutral workflow book').first);
      await _until(
          tester,
          () =>
              find.text('Chapter A').evaluate().isNotEmpty &&
              find.byType(DeclarativeComicPage).evaluate().isNotEmpty,
          'browse opens declared detail');
      phase('browse detail complete');

      // UI submits both real chapters; HTTP 503 leaves durable chapter A intact.
      await tester.runAsync(() async {
        phase('queue resume begin');
        OnlineDownloadManager.instance.resumeAll();
        await OnlineDownloadManager.instance.persistQueue();
        phase('queue resume complete');
      });
      site.failSecondChapter = true;
      await _tap(tester, find.text('下载').first);
      await _until(
          tester,
          () =>
              find.byType(ChapterDownloadSelection).evaluate().isNotEmpty &&
              find
                  .byKey(const ValueKey('chapter-download-0'))
                  .evaluate()
                  .isNotEmpty,
          'real download chapter selector');
      phase('download selector ready');
      for (var index = 0; index < 2; index++) {
        final card = find.byKey(ValueKey('chapter-download-$index'));
        expect(card, findsOneWidget);
        final semantics = tester.widget<Semantics>(card);
        expect(semantics.properties.enabled, isTrue);
        if (semantics.properties.selected != true) await _tap(tester, card);
        expect(tester.widget<Semantics>(card).properties.selected, isTrue);
        expect(
            find.descendant(
                of: card, matching: find.byIcon(Icons.check_circle)),
            findsOneWidget);
      }
      phase('download two selected submit begin');
      await _tap(tester, find.text('下载所选（2）').last);
      phase('download submit callback returned');
      final downloadId = runtime.downloadId('book');
      await _until(
          tester,
          () => OnlineDownloadManager.instance.tasks
              .any((task) => task.id == downloadId && task.error != null),
          'real download receives controlled partial failure');
      phase('partial failure complete');
      final partial = OnlineDownloadManager.instance.tasks
          .singleWhere((task) => task.id == downloadId);
      expect(partial.completedChapters, {0});
      await tester.runAsync(() async {
        phase('partial queue flush begin');
        OnlineDownloadManager.instance.pauseAll();
        await OnlineDownloadManager.instance.persistQueue();
        phase('partial queue flush complete');
      });
      final queue = jsonDecode(await tester.runAsync(() =>
              File(p.join(root.path, 'download', 'download_queue.json'))
                  .readAsString()) ??
          'null') as List;
      expect(
          queue.any((row) =>
              row['installationId'] == installation &&
              row['taskType'] == 'declarative-v1'),
          isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      for (var n = 0; n < 15; n++) {
        await _tick(tester);
      }

      // Recreate the host runtime from its authoritative installation index and
      // a new downloader from only queue/checkpoint files, as a cold start does.
      runtime.transport.close();
      DeclarativeSources.runtimes.remove(source.key);
      ComicSource.sources.remove(source);
      await tester.runAsync(DeclarativeSources.load);
      phase('cold source load complete');
      runtime = DeclarativeSources.runtimes[definition.key]!;
      source = ComicSource.require(definition.key);
      expect(runtime.installationId, installation);
      expect(runtime.definition.json, definition.json);
      site.failSecondChapter = false;
      site.requests.clear();
      final restored = OnlineDownloadManager.forTesting(
          downloadRoot: p.join(root.path, 'download'));
      await tester.runAsync(() => restored.loadQueue(strict: true));
      phase('cold queue load complete');
      await tester.runAsync(() async {
        restored.retry(downloadId);
        await restored.persistQueue();
      });
      await _until(
          tester,
          () => restored.tasks
              .singleWhere((task) => task.id == downloadId)
              .completed,
          'recreated downloader must finish from persisted checkpoint');
      phase('cold download resume complete');
      expect(
          site.requests.where(
              (url) => url.path == '/images/a' || url.path == '/page-a.png'),
          isEmpty,
          reason:
              'completed chapter originals must not be fetched again after restart');
      expect(site.requests.any((url) => url.path == '/images/b'), isTrue);
      final db = sqlite3.open(p.join(root.path, 'download', 'download.db'));
      final row = db.select('SELECT json,directory FROM download WHERE id = ?',
          [downloadId]).single;
      final item =
          CustomDownloadedItem.fromJson(jsonDecode(row['json'] as String));
      db.dispose();
      expect(item.downloadedEps, [0, 1]);
      expect(item.installationId, installation);
      expect(
          await tester.runAsync(() => File(p.join(root.path, 'download',
                  row['directory'] as String, '2', '1.png'))
              .readAsBytes()),
          site.pageBytes['b']);
      await tester.runAsync(() async {
        restored.pauseAll();
        await restored.persistQueue();
      });
      DownloadManager().dispose();
      await tester.runAsync(() => DownloadManager().init());
      phase('download DB reload complete');
      await tester
          .runAsync(() => LocalFavoritesManager().init(dataRoots: [root.path]));
      expect(LocalFavoritesManager().getAllComics(folder).single.target,
          favorites.single.target);

      // Actual removed-source local route: PNG decode and chapter change, zero IO.
      await tester.runAsync(() => DeclarativeSources.remove(definition.key));
      phase('source removed');
      expect(ComicSource.find(definition.key), isNull);
      site.requests.clear();
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await tester.pumpWidget(_app(item.createReadingPage(ep: 1, page: 1)));
      await _until(tester, () => _readerPixels(8).evaluate().isNotEmpty,
          'removed source chapter A must decode from disk');
      await _chapter(tester, 'Chapter B', 2, 10);
      phase('removed source offline A/B pixels complete');
      expect(site.requests, isEmpty,
          reason:
              'offline reader after source removal must not contact the site');
      expect(
          site.requestHeaders.every(
              (headers) => headers.values.every((value) => value == null)),
          isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      for (var n = 0; n < 20; n++) {
        await _tick(tester);
      }
      await tester.runAsync(() async {
        OnlineDownloadManager.instance.removeAll([downloadId]);
        await OnlineDownloadManager.instance.persistQueue();
      });
      expect(tester.takeException(), isNull);
      phase('complete');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
