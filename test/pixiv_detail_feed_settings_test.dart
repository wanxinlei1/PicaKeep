import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/pixiv_bookmark_feedback_settings.dart';
import 'package:picakeep/foundation/pixiv_detail_feed_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _authorIndex = pixivAuthorPreviewCountSettingIndex;
const _relatedIndex = pixivRelatedBatchSizeSettingIndex;
const _modeIndex = pixivRelatedModeSettingIndex;
const _pixivModeKey = ValueKey('pixiv-related-mode-pixiv');
const _customModeKey = ValueKey('pixiv-related-mode-custom');
const _authorKey = ValueKey('pixiv-author-preview-count-setting');
const _relatedKey = ValueKey('pixiv-related-batch-size-setting');
const _inputKey = ValueKey('pixiv-detail-feed-count-input');

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;

  Future<String> _dir(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => _dir('cache');

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
}

Future<PackageInfo> _packageInfo() async => PackageInfo(
      appName: 'PicaKeep',
      packageName: 'shiki.picakeep',
      version: 'test',
      buildNumber: '0',
    );

Widget _settingsPage() => const MaterialApp(
      home: Scaffold(
        body: SettingsPage(initialPage: 0, packageInfoLoader: _packageInfo),
      ),
    );

Future<void> _openRelatedDialog(WidgetTester tester) async {
  await tester.ensureVisible(find.byKey(_relatedKey));
  await tester.pumpAndSettle();
  await tester.runAsync(() => tester.tap(find.byKey(_relatedKey)));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;
  late File settingsFile;

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List.of(appdata.settings);
    final tempParent =
        Directory(p.join('.dart_tool', '042-settings-temp')).absolute;
    await tempParent.create(recursive: true);
    workspace = await tempParent.createTemp('feed-settings-');
    PathProviderPlatform.instance = _Paths(workspace);
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
    settingsFile = File(p.join(App.dataPath, 'settings'));
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata = Appdata();
    // 18 计划：live 的版本章必须与盘面一致；否则设置页的普通提交会把 226 的空串
    // 写回盘（「227 + 空章」阻断态，下一次冷读/导入直接永久阻断）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    if (await settingsFile.exists()) {
      expect(p.dirname(settingsFile.absolute.path),
          p.join(workspace.path, 'data'));
      await settingsFile.delete();
    }
    // 旧布局迁移用例会写 `settings.pre-layout-v1.bak`：残留会让下一例的同名
    // 备份校验按 §6.8 判成「内容与本次迁移源不一致」并阻断。
    final dataDir = Directory(App.dataPath);
    if (await dataDir.exists()) {
      for (final entry in await dataDir.list().toList()) {
        if (entry is File && p.basename(entry.path).startsWith('settings.')) {
          if (entry.path != settingsFile.path) await entry.delete();
        }
      }
    }
  });

  tearDown(() {
    appdata.settings = List.of(savedSettings);
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  tearDownAll(() async {
    appdata.settings = List.of(savedSettings);
    PathProviderPlatform.instance = savedPaths;
    expect(
        p.isWithin(
            Directory(p.join('.dart_tool', '042-settings-temp')).absolute.path,
            workspace.absolute.path),
        isTrue);
    await workspace.delete(recursive: true);
  });

  Future<void> expectPersisted(int author, int related,
      {String mode = pixivRelatedModePixiv}) async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getStringList('settings')!;
    expect(stored[_authorIndex], '$author');
    expect(stored[_relatedIndex], '$related');
    expect(stored[_modeIndex], mode);
    final disk =
        List<String>.from(jsonDecode(await settingsFile.readAsString()));
    expect(disk[_authorIndex], '$author');
    expect(disk[_relatedIndex], '$related');
    expect(disk[_modeIndex], mode);
    final fresh = Appdata();
    await fresh.readSettings(prefs);
    expect(readPixivAuthorPreviewCount(fresh.settings), author);
    expect(readPixivRelatedBatchSize(fresh.settings), related);
    expect(readPixivRelatedMode(fresh.settings), mode);
    expect(readPixivRelatedRequestedCount(fresh.settings),
        mode == pixivRelatedModePixiv ? null : related);
  }

  Future<void> waitForSave(int author, int related,
      {String mode = pixivRelatedModePixiv}) async {
    final prefs = await SharedPreferences.getInstance();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (prefs.getStringList('settings')?.elementAtOrNull(_authorIndex) !=
            '$author' ||
        prefs.getStringList('settings')?.elementAtOrNull(_relatedIndex) !=
            '$related' ||
        prefs.getStringList('settings')?.elementAtOrNull(_modeIndex) != mode) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Production save did not persist counts and related mode.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await expectPersisted(author, related, mode: mode);
  }

  Map<String, dynamic> importFixture(List<Object?> settings, Appdata data) =>
      jsonDecode(jsonEncode({
        'settings': settings,
        'firstUse': List.of(data.firstUse),
        'blockingKeywords': <String>[],
        'favoriteTags': <String>[],
      })) as Map<String, dynamic>;

  /// 当前布局夹具：227 项 + 226 当前版本章 `'1'`。
  ///
  /// 18 计划后 227 + 空章会被冷读/导入判成阻断态，所以「当前布局盘 / 包」
  /// 一律先盖当前章；旧长度数组只在需要测迁移时使用。
  List<Object?> stampedCurrent(List<Object?> values) {
    final stamped = List<Object?>.of(values);
    stamped[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
    return stamped;
  }

  List<String> stampedCurrentStrings(List<String> values) {
    final stamped = List<String>.of(values);
    stamped[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
    return stamped;
  }

  /// 把新布局槽的值写到它承载的**旧索引**位置（构造真实旧布局迁移输入）。
  void setLegacySlot(List<String> legacy, int newSlot, String value) {
    final old = oldIndexOfNewSettingSlot(newSlot);
    expect(old, isNotNull, reason: '新 $newSlot 必须有旧值来源');
    if (old! < legacy.length) legacy[old] = value;
  }

  test('related mode slots live in the Pixiv segment (新 153/154/155，旧 168/169/170)',
      () {
    expect(_authorIndex, 153);
    expect(_relatedIndex, 154);
    expect(_modeIndex, 155);
    final defaults = Appdata().settings;
    expect(defaults.length, kSettingsSlotCount);
    expect(defaults[_authorIndex], '5');
    expect(defaults[_relatedIndex], '5');
    expect(defaults[_modeIndex], pixivRelatedModePixiv);
    expect(defaults[pixivBookmarkQueueCountsSettingIndex], '0');
    // Pixiv 段尾部 156..159 是预留位（空串）。
    expect(defaults[156], '');
    expect(defaults[157], '');
    expect(defaults[158], '');
    expect(defaults[159], '');
    expect(readPixivAuthorPreviewCount(), 5);
    expect(readPixivRelatedBatchSize(), 5);
    expect(readPixivRelatedMode(), pixivRelatedModePixiv);
    expect(readPixivRelatedRequestedCount(), isNull);
  });

  test(
      'mode accepts only exact tokens and defaults every invalid value to Pixiv',
      () {
    expect(normalizePixivRelatedMode('pixiv'), pixivRelatedModePixiv);
    expect(normalizePixivRelatedMode('custom'), pixivRelatedModeCustom);
    for (final raw in <Object?>[
      null,
      '',
      'bad',
      'PIXIV',
      'CUSTOM',
      ' custom ',
      'pixiv ',
      0,
      5,
      true,
      false,
      <Object?>[],
      <String, Object?>{},
    ]) {
      expect(normalizePixivRelatedMode(raw), pixivRelatedModePixiv,
          reason: 'mode raw=$raw');
    }
  });

  test(
      'normalizers accept integer or decimal integer text within independent bounds',
      () {
    for (final raw in <Object?>[
      null,
      '',
      ' ',
      'bad',
      0,
      -1,
      31,
      '0',
      '-1',
      '31',
      '1.5',
      1.0,
      '1e1',
      '+1',
      true,
      false,
      [],
      {},
    ]) {
      expect(normalizePixivAuthorPreviewCount(raw), 5,
          reason: 'author raw=$raw');
    }
    for (final raw in <Object?>[
      null,
      '',
      ' ',
      'bad',
      0,
      -1,
      19,
      30,
      '0',
      '-1',
      '19',
      '30',
      '1.5',
      1.0,
      '1e1',
      '+1',
      true,
      false,
      [],
      {},
    ]) {
      expect(normalizePixivRelatedBatchSize(raw), 5,
          reason: 'related raw=$raw');
    }
    for (var count = 1; count <= 30; count++) {
      expect(normalizePixivAuthorPreviewCount(count), count);
      expect(normalizePixivAuthorPreviewCount(' $count '), count);
      if (count <= 18) {
        expect(normalizePixivRelatedBatchSize(count), count);
        expect(normalizePixivRelatedBatchSize('$count'), count);
      }
    }
  });

  test('readers tolerate legacy arrays and do not couple the two preferences',
      () {
    // 旧长度数组用当前默认数组切片构造（真实历史盘就是这种形态）：短数组里
    // 没有计数槽 → 读函数回落默认 5。
    for (final length in [0, 20, 166, 167, 168]) {
      final legacy = Appdata().settings.take(length).toList();
      expect(readPixivAuthorPreviewCount(legacy), 5);
      expect(readPixivRelatedBatchSize(legacy), 5);
      expect(readPixivRelatedMode(legacy), pixivRelatedModePixiv);
      expect(readPixivRelatedRequestedCount(legacy), isNull);
    }
    final legacy170 = Appdata().settings.take(170).toList()
      ..[_relatedIndex] = '12';
    expect(readPixivRelatedBatchSize(legacy170), 12);
    expect(readPixivRelatedRequestedCount(legacy170), isNull);
    appdata.settings[_authorIndex] = '30';
    expect(readPixivAuthorPreviewCount(), 30);
    expect(readPixivRelatedBatchSize(), 5);
    appdata.settings[_relatedIndex] = '18';
    expect(readPixivAuthorPreviewCount(), 30);
    expect(readPixivRelatedBatchSize(), 18);
    expect(readPixivRelatedRequestedCount(), isNull);
    appdata.settings[_modeIndex] = pixivRelatedModeCustom;
    expect(readPixivRelatedRequestedCount(), 18);
    appdata.settings[_relatedIndex] = 'bad';
    expect(readPixivRelatedRequestedCount(), 5);
    expect(readPixivAuthorPreviewCount(), 30);
  });

  test(
      'readSettings migrates old 167 array: missing count slots take current '
      'defaults', () async {
    // 167 项旧布局（0..166）：旧 168/169/170 三槽都不在源里 → 新 153/154/155
    // 取迁移基座（当前 227 默认数组）的默认值，不继承任何内存残留。
    // 保留旧长度是因为这里要测「旧盘 → 当前布局」迁移；227 会短路迁移分支。
    final legacy = Appdata().settings.take(167).toList();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('settings', legacy);
    final data = Appdata();
    await data.readSettings(prefs);
    expect(readPixivAuthorPreviewCount(data.settings), 5);
    expect(readPixivRelatedBatchSize(data.settings), 5);
    expect(data.settings[pixivBookmarkQueueCountsSettingIndex], '0');
    expect(data.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    await expectPersisted(5, 5);
  });

  test(
      'partially extended persisted array preserves author and defaults missing '
      'related', () async {
    // 169 项旧布局（0..168）：旧 168（→新 153 作者预览）在源里且为 7；
    // 旧 169（→新 154 相关数量）不在源里 → 取默认 5。
    final partial = Appdata().settings.take(169).toList();
    setLegacySlot(partial, _authorIndex, '7');
    await settingsFile.writeAsString(jsonEncode(partial));
    final data = Appdata();
    await data.readSettings(await SharedPreferences.getInstance());
    expect(readPixivAuthorPreviewCount(data.settings), 7);
    expect(readPixivRelatedBatchSize(data.settings), 5);
    await expectPersisted(7, 5);
  });

  for (final source in ['prefs', 'disk']) {
    test('$source legacy length 170 resets mode to default but preserves counts',
        () async {
      // 170 项旧布局（0..169）：作者/相关数量在源里，模式槽（旧 170）不在 →
      // 新 155 取默认 pixiv，不继承内存残留。
      final legacy = Appdata().settings.take(170).toList();
      setLegacySlot(legacy, _authorIndex, '13');
      setLegacySlot(legacy, _relatedIndex, '12');
      final prefs = await SharedPreferences.getInstance();
      if (source == 'disk') {
        await settingsFile.writeAsString(jsonEncode(legacy));
      } else {
        await prefs.setStringList('settings', legacy);
      }
      final data = Appdata();
      await data.readSettings(prefs);
      expect(readPixivRelatedMode(data.settings), pixivRelatedModePixiv);
      expect(readPixivRelatedRequestedCount(data.settings), isNull);
      expect(data.settings[kSettingsLayoutVersionSlot],
          kCurrentSettingsLayoutVersion);
      await expectPersisted(13, 12);
    });
  }

  test('incoming current modes normalize independently from the manual count',
      () async {
    final prefs = await SharedPreferences.getInstance();
    for (final raw in ['pixiv', 'custom', '', 'bad', ' custom ', 'CUSTOM']) {
      // 当前布局盘：227 + '1'（不盖章会被冷读判成阻断态）。
      final incoming = stampedCurrentStrings(Appdata().settings
        ..[_authorIndex] = '13'
        ..[_relatedIndex] = '12'
        ..[_modeIndex] = raw);
      await settingsFile.writeAsString(jsonEncode(incoming));
      final data = Appdata();
      await data.readSettings(prefs);
      final mode = normalizePixivRelatedMode(raw);
      expect(readPixivRelatedMode(data.settings), mode);
      if (raw == mode) {
        // Valid current arrays need no migration write; use the normal save to
        // check disk/prefs/reload after asserting the incoming read result.
        await data.updateSettings(false);
      }
      await expectPersisted(13, 12, mode: mode);
    }
  });

  test('invalid current disk count slots normalize and persist as five',
      () async {
    for (final pair in [('0', '19'), ('31', 'bad'), ('', ''), ('1.5', '-1')]) {
      final settings = stampedCurrentStrings(Appdata().settings
        ..[_authorIndex] = pair.$1
        ..[_relatedIndex] = pair.$2);
      await settingsFile.writeAsString(jsonEncode(settings));
      final data = Appdata();
      await data.readSettings(await SharedPreferences.getInstance());
      expect(readPixivAuthorPreviewCount(data.settings), 5);
      expect(readPixivRelatedBatchSize(data.settings), 5);
      await expectPersisted(5, 5);
    }
  });

  test(
      'current valid counts persist and reload, keeping queue-count preference',
      () async {
    final data = Appdata();
    // 先落一份当前布局盘作为权威；否则 `_readAuthoritative` 在 disk/prefs 都
    // 缺失时回落到 live，updateSettings 的 delta 恒为空、什么都不写。
    await settingsFile.writeAsString(
        jsonEncode(stampedCurrentStrings(Appdata().settings)));
    // ignore: avoid_print
    print("DBG after read: disk=${await settingsFile.exists()} prefs=${(await SharedPreferences.getInstance()).getStringList('settings')?.length}");
    data.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    data.settings[_authorIndex] = '30';
    data.settings[_relatedIndex] = '18';
    data.settings[pixivBookmarkQueueCountsSettingIndex] = '1';
    await data.updateSettings(false);
    await expectPersisted(30, 18);
    final fresh = Appdata();
    await fresh.readSettings(await SharedPreferences.getInstance());
    expect(showPixivBookmarkQueueCounts(fresh.settings), isTrue);
  });

  test(
      'legacy short array cold read appends defaults and preserves prior '
      'settings', () async {
    // 167 项旧布局盘 → 冷读迁移补到 227 + '1'，再走普通保存。旧用例直接截短
    // 内存数组再 updateSettings，那会写出「227 + 空章」；新架构下短数组只可能
    // 出现在冷读前的默认数组，持久化正确路径是 readSettings 迁移（规则 ①②③）。
    final legacy = Appdata().settings.take(167).toList()..[23] = '1';
    await settingsFile.writeAsString(jsonEncode(legacy));
    final data = Appdata();
    await data.readSettings(await SharedPreferences.getInstance());
    await data.updateSettings(false);
    expect(data.settings.length, kSettingsSlotCount);
    expect(data.settings[23], '1');
    expect(data.settings[pixivBookmarkQueueCountsSettingIndex], '0');
    await expectPersisted(5, 5);
  });

  test('updateSettings canonicalizes count values before disk and prefs writes',
      () async {
    final data = Appdata();
    data.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    data.settings[_authorIndex] = ' 007 ';
    data.settings[_relatedIndex] = '18';
    await data.updateSettings(false);
    await expectPersisted(7, 18);
    data.settings[_authorIndex] = '999';
    data.settings[_relatedIndex] = '';
    await data.updateSettings(false);
    await expectPersisted(5, 5);
  });

  test(
      'legacy 170 disk cold read appends Pixiv slots and preserves manual '
      'numbers', () async {
    // 170 项旧布局盘（作者/相关数量在源里），冷读迁移到 227 + '1' 后再普通保存。
    final legacy = Appdata().settings.take(170).toList();
    setLegacySlot(legacy, _authorIndex, '13');
    setLegacySlot(legacy, _relatedIndex, '12');
    await settingsFile.writeAsString(jsonEncode(legacy));
    final data = Appdata();
    await data.readSettings(await SharedPreferences.getInstance());
    expect(data.settings.length, kSettingsSlotCount);
    await expectPersisted(13, 12);
    data.settings[_modeIndex] = pixivRelatedModeCustom;
    data.settings[_relatedIndex] = ' 007 ';
    await data.updateSettings(false);
    await expectPersisted(13, 7, mode: pixivRelatedModeCustom);
    data.settings[_modeIndex] = 'invalid';
    await data.updateSettings(false);
    await expectPersisted(13, 7);
  });

  test(
      'old imports are rejected by the S6 layout guard instead of inheriting '
      'stale live memory', () async {
    // 18 计划 S6：`readDataFromJson` 只接受「227 项 + 226 当前章」；旧长度备份
    // 一律 return false、不改 live。旧的「旧导入重置缺失项」语义已由该守卫取代
    // （布局映射只发生在 readSettings / 导入导出）。
    final data = appdata;
    data.settings[_authorIndex] = '30';
    data.settings[_relatedIndex] = '18';
    final before = List.of(data.settings);
    expect(
        data.readDataFromJson(
            importFixture(Appdata().settings.take(167).toList(), data)),
        isFalse,
        reason: 'S6：旧长度输入必须被拒绝');
    expect(data.settings, before, reason: '拒绝时不得改 live');
  });

  test(
      'current imports normalize int/string counts and invalid values '
      'independently', () async {
    final data = appdata;
    final imported = stampedCurrent(List<Object?>.from(Appdata().settings)
      ..[_authorIndex] = '11'
      ..[_relatedIndex] = '3');
    expect(data.readDataFromJson(importFixture(imported, data)), isTrue,
        reason: LogManager.logs
            .where((log) => log.title == 'Appdata.readDataFromJson')
            .map((log) => log.content)
            .join('\n'));
    await waitForSave(11, 3);
    imported[_authorIndex] = '0';
    imported[_relatedIndex] = '18';
    expect(data.readDataFromJson(importFixture(imported, data)), isTrue);
    await waitForSave(5, 18);
  });

  test(
      'raw JSON current import normalizes mode and retains manual count', () async {
    appdata.settings[_modeIndex] = pixivRelatedModeCustom;
    appdata.settings[_relatedIndex] = '18';
    final imported = stampedCurrent(List<Object?>.from(Appdata().settings)
      ..[_authorIndex] = '13'
      ..[_relatedIndex] = '12'
      ..[_modeIndex] = '');
    expect(appdata.readDataFromJson(importFixture(imported, appdata)), isTrue);
    expect(readPixivRelatedMode(), pixivRelatedModePixiv);
    expect(readPixivRelatedRequestedCount(), isNull);
    await waitForSave(13, 12);
  });

  test(
      'raw JSON mode imports normalize tokens and invalid values independently',
      () async {
    for (final raw in <Object?>[
      'custom',
      'pixiv',
      null,
      5,
      true,
      '',
      'bad',
      ' custom ',
    ]) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('settings');
      appdata.settings[_modeIndex] = pixivRelatedModeCustom;
      final imported = stampedCurrent(List<Object?>.from(Appdata().settings)
        ..[_authorIndex] = '13'
        ..[_relatedIndex] = ' 012 '
        ..[_modeIndex] = raw);
      expect(
          appdata.readDataFromJson(importFixture(imported, appdata)), isTrue);
      final mode = normalizePixivRelatedMode(raw);
      expect(readPixivRelatedMode(), mode);
      expect(readPixivRelatedRequestedCount(), mode == pixivRelatedModeCustom ? 12 : null);
      await waitForSave(13, 12, mode: mode);
    }
  });

  testWidgets(
      'real browse settings default to Pixiv and save author and custom independently',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(375, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(_authorKey));
    await tester.pumpAndSettle();
    expect(
        find.descendant(of: find.byKey(_authorKey), matching: find.text('5 个')),
        findsOneWidget);
    await tester.ensureVisible(find.byKey(_relatedKey));
    await tester.pumpAndSettle();
    expect(
        find.descendant(
            of: find.byKey(_relatedKey), matching: find.text('由Pixiv返回')),
        findsOneWidget);
    expect(find.text('作者作品预览数量'), findsOneWidget);
    expect(find.text('详情作者横排，默认5个'), findsOneWidget);
    expect(find.text('相关推荐每轮数量'), findsOneWidget);
    expect(find.text('每轮数量由Pixiv返回，读完后上拉继续推荐'), findsOneWidget);

    var displayVersion = App.displaySettingsVersion.value;
    await tester.ensureVisible(find.byKey(_authorKey));
    // ensureVisible only moves the ScrollPosition; pump the frame it implies so
    // the tap below uses the settled layout, not the stale pre-scroll offset.
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.byKey(_authorKey)));
    await tester.pumpAndSettle();
    expect(find.text('1–30 个，默认5个'), findsOneWidget);
    await tester.enterText(find.byKey(_inputKey), '7');
    await tester
        .runAsync(() => tester.tap(find.widgetWithText(FilledButton, '保存')));
    await tester.pumpAndSettle();
    await tester.runAsync(() => waitForSave(7, 5));
    await tester.pumpAndSettle();
    expect(App.displaySettingsVersion.value, displayVersion + 1);
    expect(readPixivAuthorPreviewCount(), 7);
    expect(readPixivRelatedBatchSize(), 5);
    expect(
        find.descendant(of: find.byKey(_authorKey), matching: find.text('7 个')),
        findsOneWidget);

    displayVersion = App.displaySettingsVersion.value;
    await _openRelatedDialog(tester);
    expect(
        tester
            .widget<RadioGroup<String>>(
                find.byKey(const ValueKey('pixiv-related-mode-group')))
            .groupValue,
        pixivRelatedModePixiv);
    expect(find.byKey(_inputKey), findsNothing);
    await tester.runAsync(() => tester.tap(find.byKey(_customModeKey)));
    await tester.pumpAndSettle();
    expect(find.text('1–18 个，默认5个'), findsOneWidget);
    await tester.enterText(find.byKey(_inputKey), ' 003 ');
    await tester
        .runAsync(() => tester.tap(find.widgetWithText(FilledButton, '保存')));
    await tester.pumpAndSettle();
    await tester
        .runAsync(() => waitForSave(7, 3, mode: pixivRelatedModeCustom));
    await tester.pumpAndSettle();
    expect(App.displaySettingsVersion.value, displayVersion + 1);
    expect(readPixivAuthorPreviewCount(), 7);
    expect(readPixivRelatedBatchSize(), 3);
    expect(readPixivRelatedRequestedCount(), 3);
    expect(find.text('每轮最多3个，读完后上拉继续推荐'), findsOneWidget);
    expect(appdata.settings[pixivBookmarkQueueCountsSettingIndex], '0');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets(
      'Pixiv saves ignore an invalid draft, retain last manual count, and notify mode changes',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(375, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    appdata.settings[_authorIndex] = '13';
    appdata.settings[_relatedIndex] = '12';
    appdata.settings[_modeIndex] = pixivRelatedModeCustom;
    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();
    final version = App.displaySettingsVersion.value;
    final before = List.of(appdata.settings);

    await _openRelatedDialog(tester);
    expect(
        tester
            .widget<RadioGroup<String>>(
                find.byKey(const ValueKey('pixiv-related-mode-group')))
            .groupValue,
        pixivRelatedModeCustom);
    expect(
        tester.widget<TextFormField>(find.byKey(_inputKey)).initialValue, '12');
    await tester.runAsync(() => tester.tap(find.byKey(_pixivModeKey)));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(appdata.settings, before);
    expect(App.displaySettingsVersion.value, version);
    expect((await SharedPreferences.getInstance()).getStringList('settings'),
        isNull);
    expect(await tester.runAsync(() => settingsFile.exists()), isFalse);

    await _openRelatedDialog(tester);
    await tester.enterText(find.byKey(_inputKey), 'bad');
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存'))
            .onPressed,
        isNull);
    await tester.runAsync(() => tester.tap(find.byKey(_pixivModeKey)));
    await tester.pumpAndSettle();
    expect(find.byKey(_inputKey), findsNothing);
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存'))
            .onPressed,
        isNotNull);
    await tester
        .runAsync(() => tester.tap(find.widgetWithText(FilledButton, '保存')));
    await tester.pumpAndSettle();
    await tester.runAsync(() => waitForSave(13, 12));
    await tester.pumpAndSettle();
    expect(readPixivRelatedRequestedCount(), isNull);
    expect(App.displaySettingsVersion.value, version + 1);
    expect(find.text('每轮数量由Pixiv返回，读完后上拉继续推荐'), findsOneWidget);

    await _openRelatedDialog(tester);
    await tester.runAsync(() => tester.tap(find.byKey(_customModeKey)));
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextFormField>(find.byKey(_inputKey)).initialValue, '12');
    await tester
        .runAsync(() => tester.tap(find.widgetWithText(FilledButton, '保存')));
    await tester.pumpAndSettle();
    await tester
        .runAsync(() => waitForSave(13, 12, mode: pixivRelatedModeCustom));
    await tester.pumpAndSettle();
    expect(readPixivRelatedRequestedCount(), 12);
    expect(readPixivAuthorPreviewCount(), 13);
    expect(App.displaySettingsVersion.value, version + 2);
    expect(find.text('每轮最多12个，读完后上拉继续推荐'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('range errors remain beside the field and cancel changes nothing',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(375, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();
    final version = App.displaySettingsVersion.value;
    for (final entry in [(_authorKey, 30), (_relatedKey, 18)]) {
      await tester.ensureVisible(find.byKey(entry.$1));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(entry.$1));
      await tester.pumpAndSettle();
      if (entry.$1 == _relatedKey) {
        await tester.runAsync(() => tester.tap(find.byKey(_customModeKey)));
        await tester.pumpAndSettle();
      }
      for (final invalid in ['0', '${entry.$2 + 1}', 'bad', '', '1.5']) {
        await tester.enterText(find.byKey(_inputKey), invalid);
        await tester.pumpAndSettle();
        if (entry.$1 == _relatedKey) {
          expect(
              tester
                  .widget<FilledButton>(find.widgetWithText(FilledButton, '保存'))
                  .onPressed,
              isNull);
        } else {
          await tester.tap(find.widgetWithText(FilledButton, '保存'));
          await tester.pumpAndSettle();
        }
        expect(find.text('请输入1到${entry.$2}的整数'), findsOneWidget);
        expect(find.byType(AlertDialog), findsOneWidget);
      }
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
    }
    expect(readPixivAuthorPreviewCount(), 5);
    expect(readPixivRelatedBatchSize(), 5);
    expect(readPixivRelatedMode(), pixivRelatedModePixiv);
    expect(readPixivRelatedRequestedCount(), isNull);
    expect(App.displaySettingsVersion.value, version);
    expect((await SharedPreferences.getInstance()).getStringList('settings'),
        isNull);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
