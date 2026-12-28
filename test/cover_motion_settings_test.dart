// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_spec.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// 当前布局默认数组：227 项 + 226 盖当前版本章 `'1'`。
///
/// 18 计划后不能直接把 `Appdata().settings` 写盘：226 是空串，冷读会判成
/// 「227 + 空章」阻断态（计划 §6.2 表第 7 行）。
List<String> _currentLayoutDefaults() {
  final values = List<String>.of(Appdata().settings);
  values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return values;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  final previousStore = SharedPreferencesStorePlatform.instance;

  setUpAll(() async {
    directory =
        await Directory.systemTemp.createTemp('pk_cover_motion_settings_');
    await App.init(
      dataPathOverride: '${directory.path}/data',
      cachePathOverride: '${directory.path}/cache',
    );
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata = Appdata();
    // 模拟「已完成冷读」的进程：live 版本章与盘面一致，避免普通提交把 226 的
    // 空串写回盘（那会制造「227 + 空章」阻断态）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(_currentLayoutDefaults()), flush: true);
  });

  tearDown(() {
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  tearDownAll(() async {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = previousStore;
    SettingsCommitCoordinator.debugResetAllPathState();
    await directory.delete(recursive: true);
  });

  List<String> readDisk() =>
      (jsonDecode(File('${App.dataPath}/settings').readAsStringSync()) as List)
          .cast<String>();

  Future<Appdata> reload() async {
    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    appdata = loaded;
    return loaded;
  }

  test('默认参数与旧短数组补齐到定稿默认', () async {
    // 18 计划真映射：旧 181..184（封面动效组）→ 新 200..203（封面动效段连续槽）。
    expect(coverMotionEnabledSettingIndex, 200);
    expect(coverMotionListSettingIndex, 201);
    expect(coverMotionWaterfallSettingIndex, 202);
    expect(segmentedSpringFeelSettingIndex, 203);

    final defaults = Appdata().settings;
    expect(defaults[coverMotionEnabledSettingIndex], '1');
    expect(defaults[coverMotionListSettingIndex], '{}');
    expect(defaults[coverMotionWaterfallSettingIndex], '{}');
    expect(defaults[segmentedSpringFeelSettingIndex], '25');
    expect(CoverMotionSettings.defaults.enabled, isTrue);
    expect(CoverMotionSettings.defaults.list.entrance,
        CoverMotionEntranceChoice.v3);
    expect(CoverMotionSettings.defaults.list.ready,
        LoadTransitionVariant.r5RiseUp);
    expect(CoverMotionSettings.defaults.list.durationMs, 880);
    expect(CoverMotionSettings.defaults.list.scaleFrom, 0.8);
    expect(CoverMotionSettings.defaults.waterfall.entrance,
        CoverMotionEntranceChoice.v4);
    expect(CoverMotionSettings.defaults.waterfall.ready,
        LoadTransitionVariant.r1Fade);
    expect(CoverMotionSettings.defaults.waterfall.durationMs, 880);
    expect(CoverMotionSettings.defaults.waterfall.scaleFrom, 0.8);
    expect(CoverMotionSettings.defaults.waterfall.v4DurationMs, 360);
    expect(CoverMotionSettings.defaults.waterfall.v4StaggerStepMs, 80);
    expect(CoverMotionSettings.defaults.waterfall.v4RiseDp, 40);
    expect(SegmentedSpringFeel.defaults.value, 25);
    expect(readCoverMotionSettings(), CoverMotionSettings.defaults);
    expect(readSegmentedSpringFeel(), SegmentedSpringFeel.defaults);

    // 旧布局 181 项（0..180，封面动效旧 181..184 尚不存在）：**保留旧长度**是
    // 因为它要测「旧盘 → 当前布局」迁移里新槽拿默认值；改成 227 会把迁移分支
    // 短路掉（规则 ②）。
    final oldSettings = Appdata().settings.take(181).toList();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(oldSettings), flush: true);
    final loaded = await reload();

    expect(loaded.settings.length, kSettingsSlotCount);
    expect(readCoverMotionSettings(), CoverMotionSettings.defaults);
    expect(readSegmentedSpringFeel(), SegmentedSpringFeel.defaults);
    // 迁移基座是当前 227 默认数组：新 200..203 直接取默认值
    // （'1' / '{}' / '{}' / '25'，见 lib/base.dart），不接受旧盘补齐出的空串。
    expect(readDisk()[coverMotionEnabledSettingIndex], '1');
    expect(readDisk()[coverMotionListSettingIndex], '{}');
    expect(readDisk()[coverMotionWaterfallSettingIndex], '{}');
    expect(readDisk()[segmentedSpringFeelSettingIndex], '25');
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
  });

  test('列表与瀑布流独立保存并从权威设置重读', () async {
    await appdata.settingsCommit.commitPatch({27: '6'}, reason: 'testPeerSlot');
    const settings = CoverMotionSettings(
      enabled: false,
      list: CoverMotionStyleSettings(
        entrance: CoverMotionEntranceChoice.v2,
        ready: LoadTransitionVariant.r3ScaleFade,
        durationMs: 640,
        scaleFrom: 0.74,
      ),
      waterfall: CoverMotionStyleSettings(
        entrance: CoverMotionEntranceChoice.v6,
        ready: LoadTransitionVariant.r2PlaceholderHold,
        durationMs: 430,
        scaleFrom: 0.91,
        v4DurationMs: 520,
        v4StaggerStepMs: 120,
        v4RiseDp: 24,
      ),
    );

    await saveCoverMotionSettings(settings);
    await saveSegmentedSpringFeel(const SegmentedSpringFeel(72.5));

    expect(readCoverMotionSettings(), settings);
    expect(readSegmentedSpringFeel(), const SegmentedSpringFeel(72.5));
    expect(readDisk()[27], '6', reason: '未涉及的设置槽必须保留');

    final prefs = await SharedPreferences.getInstance();
    final mirrored = prefs.getStringList('settings')!;
    expect(mirrored[coverMotionEnabledSettingIndex], '0');
    expect(
      jsonDecode(mirrored[coverMotionListSettingIndex]),
      settings.list.toJson(),
    );
    expect(
      jsonDecode(mirrored[coverMotionWaterfallSettingIndex]),
      settings.waterfall.toJson(),
    );
    expect(mirrored[segmentedSpringFeelSettingIndex], '72.5');

    final loaded = await reload();
    expect(readCoverMotionSettings(), settings);
    expect(readSegmentedSpringFeel(), const SegmentedSpringFeel(72.5));
    expect(loaded.settings[27], '6');
  });

  test('坏 JSON 与越界手感冷读时归一，恢复默认一次提交四个槽', () async {
    for (final raw in ['999', '-1', 'abc']) {
      expect(normalizeSegmentedSpringFeel(raw), '25', reason: raw);
    }
    expect(normalizeSegmentedSpringFeel('100'), '100');

    final malformed = List<String>.of(appdata.settings)
      ..[coverMotionListSettingIndex] = '{bad json'
      ..[coverMotionWaterfallSettingIndex] = '[]'
      ..[segmentedSpringFeelSettingIndex] = '999';
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(malformed), flush: true);
    await reload();

    expect(appdata.settings[coverMotionListSettingIndex], '{}');
    expect(appdata.settings[coverMotionWaterfallSettingIndex], '{}');
    expect(appdata.settings[segmentedSpringFeelSettingIndex], '25');
    expect(readCoverMotionSettings(), CoverMotionSettings.defaults);
    expect(readSegmentedSpringFeel(), SegmentedSpringFeel.defaults);
    expect(readDisk()[coverMotionListSettingIndex], '{}');
    expect(readDisk()[coverMotionWaterfallSettingIndex], '{}');
    expect(readDisk()[segmentedSpringFeelSettingIndex], '25');

    const changed = CoverMotionSettings(
      enabled: false,
      list: CoverMotionStyleSettings(entrance: CoverMotionEntranceChoice.v1),
      waterfall:
          CoverMotionStyleSettings(entrance: CoverMotionEntranceChoice.v6),
    );
    await saveCoverMotionSettings(changed);
    await saveSegmentedSpringFeel(const SegmentedSpringFeel(88));
    await appdata.settingsCommit.commitPatch({27: '4'}, reason: 'testPeerSlot');

    await restoreDefaultCoverMotionPreferences();

    expect(readCoverMotionSettings(), CoverMotionSettings.defaults);
    expect(readSegmentedSpringFeel(), SegmentedSpringFeel.defaults);
    expect(readDisk()[coverMotionEnabledSettingIndex], '1');
    expect(
      jsonDecode(readDisk()[coverMotionListSettingIndex]),
      CoverMotionSettings.defaults.list.toJson(),
    );
    expect(
      jsonDecode(readDisk()[coverMotionWaterfallSettingIndex]),
      CoverMotionSettings.defaults.waterfall.toJson(),
    );
    expect(readDisk()[segmentedSpringFeelSettingIndex], '25');
    expect(readDisk()[27], '4', reason: '恢复默认不得覆盖其它设置槽');
    final mirrored =
        (await SharedPreferences.getInstance()).getStringList('settings')!;
    expect(mirrored[coverMotionEnabledSettingIndex], '1');
    expect(
      jsonDecode(mirrored[coverMotionListSettingIndex]),
      CoverMotionSettings.defaults.list.toJson(),
    );
    expect(
      jsonDecode(mirrored[coverMotionWaterfallSettingIndex]),
      CoverMotionSettings.defaults.waterfall.toJson(),
    );
    expect(mirrored[segmentedSpringFeelSettingIndex], '25');
    expect(mirrored[27], '4');
  });
}
