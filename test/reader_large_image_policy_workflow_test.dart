// Single-track reader: the large-image-policy entry stays visible but inert.
// Plan 002 removed the safeWhole/strictOriginal selector dialog and its
// preview/sharp/whole renderers, so `_choose` and the RadioListTiles are gone
// and the row renders disabled under a '等待优化' pending label. This file
// replaces the former dialog workflow with the contracts the surviving reader
// actually guarantees:
//  1. the entry is present, disabled and labelled pending in both hosts;
//  2. tapping it opens no dialog, fires no onChanged and writes nothing;
//  3. the stored tier survives reopen/restart untouched, and the reader's
//     index/order never move because of a tap on the row.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/reader_large_image_policy_setting.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:picakeep/pages/settings/settings_page.dart' as settings;
import 'package:shared_preferences/shared_preferences.dart';

const _policyTitle = '清晰优先·图片加载方式';
const _pending = '等待优化';

/// Settings-only fixture: it never loads a page, so the reader never has to
/// resolve an image while these tests exercise the settings entry.
class _SettingsData extends reader.ReadingData {
  _SettingsData(this.sourceKey);
  @override
  final String sourceKey;
  @override
  String get id => '057-policy-settings-fixture';
  @override
  String get downloadId => id;
  @override
  String get title => 'Settings only fixture';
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
  Future<List<String>> loadEpNetwork(int ep) async => [];
  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) =>
      throw StateError('Settings fixture must never request an image');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late List<String> savedSettings;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('reader-policy-ui-057-');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
    await Directory(App.cachePath).create();
  });

  setUp(() {
    savedSettings = List.of(appdata.settings);
    appdata.settings = List.of(Appdata().settings);
    appdata.settings[50] = 'zh';
    appdata.settings[28] = '0';
    appdata.settings[readerImagePipelineSettingIndex] =
        const ReaderImagePipelineSettings(
      largeImagePolicy: ReaderLargeImagePolicy.strictOriginal,
      legacyComic: 'comic-marker',
      legacyIllust: 'illust-marker',
    ).encode();
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() => appdata.settings = savedSettings);

  tearDownAll(() async {
    expect(root.path.split(Platform.pathSeparator).last,
        startsWith('reader-policy-ui-057-'));
    await root.delete(recursive: true);
  });

  ReaderImagePipelineSettings current() => ReaderImagePipelineSettings.tryParse(
      appdata.settings[readerImagePipelineSettingIndex])!;

  String stored() => appdata.settings[readerImagePipelineSettingIndex];

  /// The tier rows are inert, so nothing persists: `updateSettings()` is only
  /// reachable from the (now disabled) selector callbacks and from the retired
  /// display-mode pickers, neither of which a tap can still reach. Persistence
  /// arrived with the deleted dialog, so this pins its absence instead — the
  /// store keeps whatever an earlier test left (these tests share one root) and
  /// the pending real-zone IO is drained, so a late write would still show.
  Future<void> expectNothingPersisted(WidgetTester tester) async {
    final before = await tester.runAsync(() async {
      final prefs = await SharedPreferences.getInstance();
      final file = File('${root.path}/settings');
      return (
        prefs: prefs.getStringList('settings'),
        file: await file.exists() ? await file.readAsString() : null,
      );
    });
    // File IO is real-time, while production callbacks resume in the fake zone.
    for (var i = 0; i < 100; i++) {
      await tester.pump();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
    }
    await tester.runAsync(() async {
      final prefs = await SharedPreferences.getInstance();
      final file = File('${root.path}/settings');
      expect(prefs.getStringList('settings'), before!.prefs,
          reason: 'an inert row must not reach SharedPreferences');
      expect(await file.exists() ? await file.readAsString() : null,
          before.file,
          reason: 'an inert row must not write the settings file');
    });
  }

  Finder policyRow() => find.byType(ReaderLargeImagePolicySetting);

  /// The policy entry must stay reachable but inert: visible, unselectable and
  /// carrying the pending copy on its subtitle.
  void expectInertPolicyRow(WidgetTester tester) {
    final row = policyRow();
    expect(row, findsOneWidget,
        reason: 'the entry keeps its place even though it is not selectable');
    expect(tester.widget<ReaderLargeImagePolicySetting>(row).value,
        ReaderLargeImagePolicy.strictOriginal,
        reason: 'the single track reports the surviving tier');
    final tile = tester.widget<ListTile>(
        find.descendant(of: row, matching: find.byType(ListTile)));
    expect(tile.enabled, isFalse, reason: 'the row must not be selectable');
    expect(tile.onTap, isNull, reason: 'there is no picker left to open');
    expect(
        find.descendant(
            of: row, matching: find.text(ReaderLargeImagePolicySetting.title)),
        findsOneWidget);
    expect(find.descendant(of: row, matching: find.text(_pending)),
        findsOneWidget,
        reason: 'the entry must read as pending optimisation');
  }

  /// Tapping the inert row must not open a dialog, must not demand a policy
  /// change and must not touch the stored settings blob.
  Future<void> tapInertPolicyRow(WidgetTester tester) async {
    final before = stored();
    await tester.ensureVisible(policyRow());
    await tester.tap(policyRow(), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing,
        reason: 'the selector dialog was removed with the safeWhole tier');
    expect(find.byType(RadioListTile<ReaderLargeImagePolicy>), findsNothing,
        reason: 'no tier radio remains on screen');
    expect(
        find.textContaining('超出设备能力时降低显示分辨率'),
        findsNothing,
        reason: 'the retired tier is no longer rendered as an option');
    await expectNothingPersisted(tester);
    expect(stored(), before,
        reason: 'an inert row must not rewrite the pipeline settings');
    expect(current().largeImagePolicy, ReaderLargeImagePolicy.strictOriginal);
    expect(tester.takeException(), isNull);
  }

  Future<void> pumpGlobal(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: const Scaffold(
        body:
            SingleChildScrollView(child: settings.ReadingSettings(width: 400)),
      ),
    ));
    await tester.pumpAndSettle();
  }

  for (final fixture in [
    for (final sourceKey in ['jm', 'local_album'])
      for (final size in [const Size(400, 800), const Size(800, 400)])
        (sourceKey: sourceKey, size: size),
  ]) {
    final sourceKey = fixture.sourceKey;
    testWidgets(
        'global and $sourceKey reader ${fixture.size} keep the policy entry inert across reopen/restart',
        (tester) async {
      tester.view.physicalSize = fixture.size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpGlobal(tester);
      expectInertPolicyRow(tester);
      // The former workflow could pick a tier here; the surviving contract is
      // that the entry changes nothing at all.
      await tapInertPolicyRow(tester);
      expect(current().comic, ReaderDisplayMode.sharpFirst);
      expect(current().illust, ReaderDisplayMode.sharpFirst);
      expect(current().legacyComic, 'comic-marker');
      expect(current().legacyIllust, 'illust-marker');

      reader.ComicReadingPage(_SettingsData(sourceKey), 1, 1);
      final logic = StateController.find<reader.ComicReadingPageLogic>();
      var rebuilds = 0;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        logic.clearPhotoViewControllers();
        logic.pageController.dispose();
        logic.scrollController.dispose();
        logic.focusNode.dispose();
        logic.dispose();
      });
      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        home: Scaffold(body: Builder(builder: (context) {
          return StateBuilder<reader.ComicReadingPageLogic>(builder: (_) {
            rebuilds++;
            return TextButton(
              onPressed: () => reader.showSettings(context),
              child: const Text('open-reader-settings'),
            );
          });
        })),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('open-reader-settings'));
      await tester.pumpAndSettle();
      expectInertPolicyRow(tester);
      final before = rebuilds;
      final page = logic.index;
      final chapter = logic.order;
      // The inert entry now sits at the tail of the reader panel's main list.
      // Scroll to it first: `warnIfMissed: false` would otherwise turn a tap on
      // empty space into a false pass.
      await tester.ensureVisible(policyRow());
      await tester.tap(policyRow(), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(rebuilds, before,
          reason: 'an inert row must not drive reader logic.update');
      expect(logic.index, page);
      expect(logic.order, chapter);
      expect(stored(), contains('"largeImagePolicy":"strictOriginal"'));
      App.navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      // Reopen: the value the row reports is untouched by the taps.
      await tester.tap(find.text('open-reader-settings'));
      await tester.pumpAndSettle();
      expectInertPolicyRow(tester);
      App.navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      // Restart (fresh global page): still the same surviving tier.
      await pumpGlobal(tester);
      expectInertPolicyRow(tester);
      expect(current().largeImagePolicy, ReaderLargeImagePolicy.strictOriginal);
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [const Size(320, 640), const Size(800, 400)]) {
    for (final scale in [1.0, 2.0, 3.0]) {
      for (final brightness in Brightness.values) {
        testWidgets('inert policy row wraps $size scale $scale $brightness',
            (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final semantics = tester.ensureSemantics();
          var changes = 0;
          try {
            await tester.pumpWidget(MaterialApp(
              theme: ThemeData(brightness: brightness),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scale),
                  padding: const EdgeInsets.only(top: 24, bottom: 24),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: ReaderLargeImagePolicySetting(
                    value: ReaderLargeImagePolicy.safeWhole,
                    onChanged: (_) => changes++,
                  ),
                ),
              ),
            ));
            final row = policyRow();
            expect(row, findsOneWidget);
            final tile = tester.widget<ListTile>(
                find.descendant(of: row, matching: find.byType(ListTile)));
            expect(tile.enabled, isFalse,
                reason: 'the entry is visible but not selectable at $size');
            expect(find.descendant(of: row, matching: find.text(_policyTitle)),
                findsOneWidget);
            expect(find.descendant(of: row, matching: find.text(_pending)),
                findsOneWidget);
            // A disabled tile with a long subtitle still has to meet the
            // minimum touch target at every scale.
            expect(tester.getSize(row).height, greaterThanOrEqualTo(48));
            expect(tester.getSemantics(row).getSemanticsData().label,
                contains(_pending));
            await tester.tap(find.text(_policyTitle), warnIfMissed: false);
            await tester.pumpAndSettle();
            expect(find.byType(AlertDialog), findsNothing,
                reason: 'a disabled entry opens no dialog');
            expect(find.byType(RadioListTile<ReaderLargeImagePolicy>),
                findsNothing);
            expect(tester.getSemantics(row).getSemanticsData().label,
                contains(_pending));
            expect(changes, 0,
                reason: 'tapping a disabled row must not request a new tier');
            expect(tester.takeException(), isNull);
          } finally {
            semantics.dispose();
          }
        });
      }
    }
  }

  testWidgets('label and description keep the surviving tier readable',
      (tester) async {
    // The entry keeps its place through the static mapping, so the copy for the
    // one surviving tier must not regress while the other tier reads pending.
    expect(
        ReaderLargeImagePolicySetting.label(
            ReaderLargeImagePolicy.strictOriginal),
        '原项目方式（原尺寸）');
    expect(
        ReaderLargeImagePolicySetting.label(ReaderLargeImagePolicy.safeWhole),
        _pending);
    expect(
        ReaderLargeImagePolicySetting.description(
            ReaderLargeImagePolicy.strictOriginal),
        contains('原图清晰度'));
    expect(
        ReaderLargeImagePolicySetting.description(
            ReaderLargeImagePolicy.safeWhole),
        _pending);
  });
}
