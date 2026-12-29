/// 冷启动「缺盘首写」回归（2026-11-29 正式版反馈）。
///
/// ## 现象
///
/// 全新安装（没有任何用户数据、磁盘上没有 `settings` 文件）后：
/// 改设置能**立即生效**（列表能正常读），但**重启后全部回到默认**；只有导入
/// 过旧数据才恢复正常。用户描述「设置里的全部设置都没法保存」。
///
/// ## 根因（两层叠加）
///
/// 1. `readSettings` 采纳布局迁移结果后 `registerColdReadBaseline(live)`，
///    随后 `updateSettings()` 的 `captureSnapshotDelta` 因 live == baseline
///    得到空 delta → 早退不写盘，磁盘始终没有 `settings` 文件；
/// 2. 用户改设置时 `_readAuthoritative` 在「磁盘与镜像都不存在」时回退到
///    **live（已含本次改动）**，于是 `merged` 与 `base` 无差异 → `changed`
///    为空 → 再次早退不写盘。
///
/// 修复：空盘时的权威改为「默认布局 + live 的版本章」，让 merged 与 base
/// 真正产生差异；版本章取 live 是因为默认数组 226 是未盖章的 `''`，直接落盘
/// 会让下次启动判读成「未盖章」而永久阻断。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('picakeep_cold_seed_');
    await App.init(
      dataPathOverride: '${root.path}/data',
      cachePathOverride: '${root.path}/cache',
    );
  });

  tearDownAll(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // Windows 上临时目录句柄可能未释放，清理失败不影响断言结论。
    }
  });

  setUp(() async {
    final dataDir = Directory('${root.path}/data');
    if (dataDir.existsSync()) {
      dataDir.deleteSync(recursive: true);
    }
    dataDir.createSync(recursive: true);
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('全新安装：改设置必须落盘，且重启后保留', () async {
    final settingsFile = File('${root.path}/data/settings');
    expect(settingsFile.existsSync(), isFalse,
        reason: '起点必须是全新安装（磁盘没有 settings 文件）');

    final first = Appdata();
    await first.readSettings(await SharedPreferences.getInstance());
    first.settings[readerMaxDisplayWidthSettingIndex] = '1400';
    await first.updateSettings();

    expect(settingsFile.existsSync(), isTrue,
        reason: '改设置后必须写出 settings 文件，否则重启即丢');
    final written = jsonDecode(await settingsFile.readAsString()) as List;
    expect(written.length, kSettingsSlotCount);
    expect(
      written[kSettingsLayoutVersionSlot],
      kCurrentSettingsLayoutVersion,
      reason: '落盘必须带当前布局版本章，否则下次启动判读成未盖章会永久阻断',
    );

    // 模拟重启：清掉协调器路径状态，重新构造 Appdata 读盘。
    SettingsCommitCoordinator.debugResetAllPathState();
    final second = Appdata();
    await second.readSettings(await SharedPreferences.getInstance());
    expect(second.settings[readerMaxDisplayWidthSettingIndex], '1400',
        reason: '重启后必须读到用户改过的值');
  });

  for (final emptyDisk in [false, true]) {
    test('空偏好镜像首次写入保留布局版本，磁盘空数组=$emptyDisk', () async {
      final file = File('${root.path}/data/settings');
      if (emptyDisk) await file.writeAsString('[]', flush: true);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('settings', <String>[]);
      final first = Appdata();
      await first.readSettings(prefs);
      first.settings[readerMaxDisplayWidthSettingIndex] = '1360';
      await first.updateSettings(false);
      final disk = jsonDecode(await file.readAsString()) as List;
      expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
      expect(prefs.getStringList('settings'), disk);
      SettingsCommitCoordinator.debugResetAllPathState();
      final restarted = Appdata();
      await restarted.readSettings(prefs);
      expect(restarted.settings[readerMaxDisplayWidthSettingIndex], '1360');
    });
  }

  test('全新安装：连续改两项、重启后两项都在（不是只写第一次差异）', () async {
    final first = Appdata();
    await first.readSettings(await SharedPreferences.getInstance());
    first.settings[readerMaxDisplayWidthSettingIndex] = '1200';
    await first.updateSettings();
    first.settings[deleteBehaviorSettingIndex] = 'permanent';
    await first.updateSettings();

    SettingsCommitCoordinator.debugResetAllPathState();
    final second = Appdata();
    await second.readSettings(await SharedPreferences.getInstance());
    expect(second.settings[readerMaxDisplayWidthSettingIndex], '1200');
    expect(second.settings[deleteBehaviorSettingIndex], 'permanent');
  });
}
