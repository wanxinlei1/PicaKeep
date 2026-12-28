// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

class _FailSettingsStore extends InMemorySharedPreferencesStore {
  _FailSettingsStore() : super.empty();
  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      key == 'flutter.settings'
          ? false
          : await super.setValue(valueType, key, value);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  final paths = PathProviderPlatform.instance;
  final originalPreferences = SharedPreferencesStorePlatform.instance;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('jm_encoding_settings_');
    PathProviderPlatform.instance = _Paths(directory.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${directory.path}/app');
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = paths;
    SharedPreferencesStorePlatform.instance = originalPreferences;
    await directory.delete(recursive: true);
  });
  setUp(() async {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    final settingsFile = File('${App.dataPath}/settings');
    if (await settingsFile.exists()) await settingsFile.delete();
    appdata = Appdata();
    // 18 计划：live 的版本章必须与当前布局一致；否则设置页普通保存把 226 的
    // 空串写回盘（「227 + 空章」阻断态，后续冷读直接失败）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
  });

  File settingsFile() => File('${App.dataPath}/settings');

  Future<List<String>> readDiskSettings() async =>
      (jsonDecode(await settingsFile().readAsString()) as List).cast<String>();

  Future<Appdata> reloadSettings() async {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({});
    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    return loaded;
  }

  Widget settingsApp() => MaterialApp(
      home: SettingsPage(
          initialPage: 8,
          packageInfoLoader: () async => PackageInfo(
              appName: 'Fixture',
              packageName: 'fixture',
              version: '1',
              buildNumber: '1')));

  test('settings slot defaults to JPEG while the legacy queue fallback stays PNG',
      () {
    expect(Appdata().settings[jmDownloadImageEncodingSettingIndex],
        'jpeg-original100');
    expect(Appdata().settings[jmDownloadImageEncodingSettingIndex],
        defaultJmDownloadImageEncoding.value);
    expect(defaultJmDownloadImageEncoding, JmDownloadImageEncoding.legacyJpeg);
    expect(legacyJmQueueImageEncoding, JmDownloadImageEncoding.losslessPng);
    // Empty/absent/invalid settings values follow the new default.
    expect(readJmDownloadImageEncoding(const []),
        JmDownloadImageEncoding.legacyJpeg);
    expect(readJmDownloadImageEncoding(List<String>.filled(172, '')),
        JmDownloadImageEncoding.legacyJpeg);
    expect(readJmDownloadImageEncoding(List<String>.filled(173, '')),
        JmDownloadImageEncoding.legacyJpeg);
    // Queue/task snapshots keep the historical PNG fallback.
    expect(JmDownloadImageEncoding.parse('unknown'),
        JmDownloadImageEncoding.losslessPng);
    expect(JmDownloadImageEncoding.parse(null),
        JmDownloadImageEncoding.losslessPng);
    expect(JmDownloadImageEncoding.parse('png-lossless'),
        JmDownloadImageEncoding.losslessPng);
    expect(JmDownloadImageEncoding.parse('jpeg-original100'),
        JmDownloadImageEncoding.legacyJpeg);
    // Settings-slot parser.
    expect(JmDownloadImageEncoding.parseSetting('unknown'),
        JmDownloadImageEncoding.legacyJpeg);
    expect(JmDownloadImageEncoding.parseSetting('png-lossless'),
        JmDownloadImageEncoding.losslessPng);
    expect(JmDownloadImageEncoding.parseSetting('jpeg-original100'),
        JmDownloadImageEncoding.legacyJpeg);
    expect(normalizeJmDownloadImageEncoding(''), 'jpeg-original100');
    expect(normalizeJmDownloadImageEncoding('garbage'), 'jpeg-original100');
    expect(normalizeJmDownloadImageEncoding('png-lossless'), 'png-lossless');
  });

  test('an explicitly saved PNG choice is not overwritten by the new default',
      () async {
    // Start from the array readSettings itself normalizes to (e.g. slot 164
    // gets its versioned JSON on the first read). From this canonical base the
    // only difference on disk is the JM slot, so a whole-array comparison can
    // prove the reload did not rewrite anything else.
    final stored = List<String>.from((await reloadSettings()).settings);
    stored[jmDownloadImageEncodingSettingIndex] = 'png-lossless';
    await settingsFile().writeAsString(jsonEncode(stored));
    final loaded = await reloadSettings();
    expect(loaded.settings[jmDownloadImageEncodingSettingIndex],
        'png-lossless');
    // The whole array must stay byte-for-byte identical: a read that only
    // re-normalizes the JM slot must not rewrite unrelated settings.
    expect(loaded.settings, stored);
    final disk = await readDiskSettings();
    expect(disk[jmDownloadImageEncodingSettingIndex], 'png-lossless');
    expect(disk, stored);
    expect(loaded.settings.length, Appdata().settings.length);
  });

  test('an explicitly saved JPEG choice stays JPEG after reload', () async {
    final stored = List<String>.from((await reloadSettings()).settings);
    stored[jmDownloadImageEncodingSettingIndex] = 'jpeg-original100';
    await settingsFile().writeAsString(jsonEncode(stored));
    final loaded = await reloadSettings();
    expect(loaded.settings[jmDownloadImageEncodingSettingIndex],
        'jpeg-original100');
    // Explicit JPEG is already the default, so the whole array must remain
    // untouched (no rewrite, no reordering, no other slot normalization).
    expect(loaded.settings, stored);
    final disk = await readDiskSettings();
    expect(disk[jmDownloadImageEncodingSettingIndex], 'jpeg-original100');
    expect(disk, stored);
  });

  test('a settings array without the JM slot upgrades to JPEG and is written back',
      () async {
    final stored = Appdata()
        .settings
        .take(jmDownloadImageEncodingSettingIndex)
        .toList();
    expect(stored, hasLength(jmDownloadImageEncodingSettingIndex));
    await settingsFile().writeAsString(jsonEncode(stored));
    final loaded = await reloadSettings();
    expect(loaded.settings, hasLength(Appdata().settings.length));
    expect(loaded.settings[jmDownloadImageEncodingSettingIndex],
        'jpeg-original100');
    final disk = await readDiskSettings();
    expect(disk, hasLength(Appdata().settings.length));
    expect(disk[jmDownloadImageEncodingSettingIndex], 'jpeg-original100');
  });

  test('empty or garbage JM values normalize to JPEG and are written back',
      () async {
    for (final raw in ['', 'garbage']) {
      final stored = List<String>.from(Appdata().settings)
        ..[jmDownloadImageEncodingSettingIndex] = raw
        ..[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
      await settingsFile().writeAsString(jsonEncode(stored));
      final loaded = await reloadSettings();
      expect(loaded.settings[jmDownloadImageEncodingSettingIndex],
          'jpeg-original100',
          reason: 'raw=$raw');
      expect((await readDiskSettings())[jmDownloadImageEncodingSettingIndex],
          'jpeg-original100',
          reason: 'raw=$raw');
    }
  });

  test('fresh install without settings file or preferences defaults to JPEG',
      () async {
    expect(await settingsFile().exists(), isFalse);
    final loaded = await reloadSettings();
    expect(loaded.settings[jmDownloadImageEncodingSettingIndex],
        'jpeg-original100');
    expect(await settingsFile().exists(), isTrue,
        reason: 'the fresh default must be persisted for the next launch');
    expect((await readDiskSettings())[jmDownloadImageEncodingSettingIndex],
        'jpeg-original100');
  });

  test('failed persistence retains both authoritative disk and live choice',
      () async {
    appdata = Appdata();
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    final prior = List<String>.from(appdata.settings);
    await settingsFile().writeAsString(jsonEncode(prior));
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _FailSettingsStore();
    await expectLater(
        ComicSourcePreferences.save(
            {jmDownloadImageEncodingSettingIndex: 'jpeg-original100'}),
        throwsStateError);
    expect(appdata.settings, prior);
    expect(await readDiskSettings(), prior);
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
      'new install shows JPEG as the default and cancelling writes nothing',
      (tester) async {
    await tester.pumpWidget(settingsApp());
    await tester.pumpAndSettle();
    final tile = find.byKey(const ValueKey('jm-download-image-encoding'));
    await tester.ensureVisible(tile);
    expect(
        find.descendant(
            of: tile,
            matching: find.textContaining('原项目方式：JPEG（质量 100）')),
        findsOneWidget);
    expect(
        find.descendant(of: tile, matching: find.textContaining('（默认）')),
        findsOneWidget);
    expect(find.textContaining('当前方式'), findsNothing);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    expect(
        find.descendant(
            of: dialog,
            matching: find.textContaining('原项目方式：JPEG（质量 100）')),
        findsOneWidget);
    expect(
        find.descendant(of: dialog, matching: find.textContaining('（默认）')),
        findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.text('无损 PNG')),
        findsOneWidget);
    expect(
        find.descendant(
            of: dialog, matching: find.textContaining('无损 PNG（默认）')),
        findsNothing);
    // The dialog-level help texts moved out of the old widget test when it was
    // rewritten; keep them pinned here so a copy edit cannot silently drop the
    // "new tasks only" and "lossy" guarantees.
    expect(
        find.descendant(
            of: dialog, matching: find.textContaining('只影响新建下载任务')),
        findsOneWidget);
    expect(
        find.descendant(
            of: dialog, matching: find.textContaining('重排后有损保存')),
        findsOneWidget);
    // Current row = JPEG (default on a fresh install); PNG must have no check.
    final jpegRow = find.ancestor(
        of: find.descendant(
            of: dialog,
            matching: find.textContaining('原项目方式：JPEG（质量 100）')),
        matching: find.byType(ListTile));
    final pngRow = find.ancestor(
        of: find.descendant(of: dialog, matching: find.text('无损 PNG')),
        matching: find.byType(ListTile));
    expect(jpegRow, findsOneWidget);
    expect(pngRow, findsOneWidget);
    expect(find.descendant(of: jpegRow, matching: find.byIcon(Icons.check)),
        findsOneWidget);
    expect(find.descendant(of: pngRow, matching: find.byIcon(Icons.check)),
        findsNothing);
    await tester.tap(find.descendant(of: dialog, matching: find.text('取消')));
    await tester.pumpAndSettle();
    expect(readJmDownloadImageEncoding(appdata.settings),
        JmDownloadImageEncoding.legacyJpeg);
    expect(await tester.runAsync(() => settingsFile().exists()), isFalse,
        reason: 'opening and cancelling the dialog must not write settings');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'a saved PNG user keeps PNG, sees JPEG marked default, then switches to JPEG',
      (tester) async {
    appdata = Appdata();
    appdata.settings[jmDownloadImageEncodingSettingIndex] = 'png-lossless';
    await tester.runAsync(() => settingsFile()
        .writeAsString(jsonEncode(appdata.settings)));
    final existing = File('${directory.path}/old-page.png');
    await tester.runAsync(() => existing.writeAsBytes([137, 80, 78, 71]));
    await tester.pumpWidget(settingsApp());
    await tester.pumpAndSettle();
    final tile = find.byKey(const ValueKey('jm-download-image-encoding'));
    await tester.ensureVisible(tile);
    expect(
        find.descendant(of: tile, matching: find.textContaining('无损 PNG')),
        findsOneWidget);
    expect(
        find.descendant(of: tile, matching: find.textContaining('（默认）')),
        findsNothing);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    expect(
        find.descendant(
            of: dialog,
            matching: find.textContaining('原项目方式：JPEG（质量 100）')),
        findsOneWidget);
    expect(
        find.descendant(of: dialog, matching: find.textContaining('（默认）')),
        findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.text('无损 PNG')),
        findsOneWidget);
    expect(
        find.descendant(
            of: dialog, matching: find.textContaining('无损 PNG（默认）')),
        findsNothing);
    expect(
        find.descendant(
            of: dialog, matching: find.textContaining('只影响新建下载任务')),
        findsOneWidget);
    expect(
        find.descendant(
            of: dialog, matching: find.textContaining('重排后有损保存')),
        findsOneWidget);
    // Current row = PNG (the simulated legacy user); JPEG must have no check
    // even though it carries the "（默认）" suffix.
    final jpegRow = find.ancestor(
        of: find.descendant(
            of: dialog,
            matching: find.textContaining('原项目方式：JPEG（质量 100）')),
        matching: find.byType(ListTile));
    final pngRow = find.ancestor(
        of: find.descendant(of: dialog, matching: find.text('无损 PNG')),
        matching: find.byType(ListTile));
    expect(jpegRow, findsOneWidget);
    expect(pngRow, findsOneWidget);
    expect(find.descendant(of: pngRow, matching: find.byIcon(Icons.check)),
        findsOneWidget);
    expect(find.descendant(of: jpegRow, matching: find.byIcon(Icons.check)),
        findsNothing);
    await tester.runAsync(() => tester.tap(find.descendant(
        of: dialog,
        matching: find.textContaining('原项目方式：JPEG（质量 100）'))));
    for (var n = 0;
        n < 60 &&
            readJmDownloadImageEncoding(appdata.settings) !=
                JmDownloadImageEncoding.legacyJpeg;
        n++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(readJmDownloadImageEncoding(appdata.settings),
        JmDownloadImageEncoding.legacyJpeg);
    final saved = await tester.runAsync(readDiskSettings);
    expect(saved![jmDownloadImageEncodingSettingIndex], 'jpeg-original100');
    expect(
        (await SharedPreferences.getInstance())
            .getStringList('settings')![jmDownloadImageEncodingSettingIndex],
        'jpeg-original100');
    final loaded = Appdata();
    await tester.runAsync(loaded.readData);
    expect(readJmDownloadImageEncoding(loaded.settings),
        JmDownloadImageEncoding.legacyJpeg);
    expect(await tester.runAsync(existing.readAsBytes), [137, 80, 78, 71]);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
