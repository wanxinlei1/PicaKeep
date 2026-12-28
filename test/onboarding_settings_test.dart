import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/onboarding_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/user_data_transfer.dart'
    show requireAuthOnResumeSettingIndex;
import 'package:shared_preferences/shared_preferences.dart';

/// 用当前默认设置数组造一份样本：只改应用锁 / 引导标记两槽。
List<String> _settings({String appLock = '0', String onboarding = ''}) {
  final values = List<String>.of(Appdata.defaultSettingsValues);
  values[kStartupAppLockSettingIndex] = appLock;
  values[kOnboardingCompletedSettingIndex] = onboarding;
  return values;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('完成标记常量', () {
    test('落点在 18 计划登记的其他/系统段 223，且不是版本槽', () {
      expect(kOnboardingCompletedSettingIndex, kSettingsGuideCompletionSlot);
      expect(kOnboardingCompletedSettingIndex, 223);
      expect(
        kOnboardingCompletedSettingIndex,
        lessThan(kSettingsLayoutVersionSlot),
      );
      // 223 于 2026-12-09 按实际占用从「其他/系统」段预留区转正（引导实现
      // 计划已真正写入这个槽），因此它不再是预留位；仍然必须是 **18 计划
      // §6.5 书面指定**的那一格，不能是匿名空位——由上面的常量相等 + 本段
      // 段表的范围断言共同保证。
      expect(
        isSettingsLayoutReservedSlot(kOnboardingCompletedSettingIndex),
        isFalse,
        reason: '223 已转正为在用槽，不再是「预留位」',
      );
      final segment = kSettingsLayoutSegments.firstWhere(
        (segment) =>
            segment.startSlot <= kSettingsGuideCompletionSlot &&
            kSettingsGuideCompletionSlot <= segment.endSlot,
      );
      expect(segment.name, '其他/系统',
          reason: '引导完成标记仍落在 18 计划指定的「其他/系统」段');
      expect(kSettingsGuideCompletionSlot,
          lessThanOrEqualTo(segment.activeEndSlot),
          reason: '223 必须落在该段在用槽区（转正后）');
      expect(kOnboardingCompletedValue, '1');
    });

    test('默认数组是 227 项，且 223 默认为空串（全新安装即未完成）', () {
      expect(Appdata.defaultSettingsValues, hasLength(kSettingsSlotCount));
      expect(
        Appdata.defaultSettingsValues[kOnboardingCompletedSettingIndex],
        '',
      );
    });

    test('应用锁槽位与 user_data_transfer 的语义常量同值（防漂移）', () {
      expect(kStartupAppLockSettingIndex, requireAuthOnResumeSettingIndex);
      expect(
          kStartupAppLockSettingIndex, lessThan(kSettingsLayoutPrefixLength));
    });
  });

  group('isOnboardingCompleted：只认精确的 1', () {
    test("'1' → 已完成", () {
      expect(isOnboardingCompleted(_settings(onboarding: '1')), isTrue);
    });

    for (final raw in <String>['0', '', ' 1', '1 ', '01', 'true', 'yes']) {
      test("'$raw' → 未完成", () {
        expect(isOnboardingCompleted(_settings(onboarding: raw)), isFalse);
      });
    }

    test('数组短于 224 项（没有该下标）→ 未完成', () {
      expect(
        isOnboardingCompleted(
          List<String>.filled(kOnboardingCompletedSettingIndex, '1'),
        ),
        isFalse,
      );
      expect(isOnboardingCompleted(const <String>[]), isFalse);
    });
  });

  group('resolveStartupHome：锁在前', () {
    test('锁关 × 未引导 → 引导页', () {
      expect(
        resolveStartupHome(_settings(appLock: '0', onboarding: '')),
        StartupDestination.onboarding,
      );
    });

    test('锁关 × 已引导 → 主页', () {
      expect(
        resolveStartupHome(_settings(appLock: '0', onboarding: '1')),
        StartupDestination.main,
      );
    });

    test('锁开 × 未引导 → 应用锁页（锁优先于引导）', () {
      expect(
        resolveStartupHome(_settings(appLock: '1', onboarding: '')),
        StartupDestination.auth,
      );
    });

    test('锁开 × 已引导 → 应用锁页', () {
      expect(
        resolveStartupHome(_settings(appLock: '1', onboarding: '1')),
        StartupDestination.auth,
      );
    });

    test('首解后（appLockSatisfied）仍补判引导，不会落回应用锁页', () {
      expect(
        resolveStartupHome(
          _settings(appLock: '1', onboarding: ''),
          appLockSatisfied: true,
        ),
        StartupDestination.onboarding,
        reason: '开了应用锁的用户解锁后必须能看到引导（调研 §4.4-⑤）',
      );
      expect(
        resolveStartupHome(
          _settings(appLock: '1', onboarding: '1'),
          appLockSatisfied: true,
        ),
        StartupDestination.main,
      );
    });

    test('短数组缺应用锁槽时按未启用锁处理', () {
      final short = List<String>.filled(
        kStartupAppLockSettingIndex,
        '1',
      ); // 长度 13，没有下标 13
      expect(resolveStartupHome(short), StartupDestination.onboarding);
      expect(
        resolveStartupHome(short, appLockSatisfied: true),
        StartupDestination.onboarding,
      );
    });
  });

  group('OnboardingDraft：只装主动选择，完成时一次出补丁', () {
    test('没选任何项时补丁只有完成标记', () {
      final draft = OnboardingDraft();
      expect(draft.selectionOf(kOnboardingDarkModeSettingIndex), isNull);
      expect(draft.toSettingPatch(), <int, String>{
        kOnboardingCompletedSettingIndex: kOnboardingCompletedValue,
      });
    });

    test('选择进入补丁，未选择的槽不出现（不覆盖默认值）', () {
      final draft = OnboardingDraft()
        ..select(kOnboardingDarkModeSettingIndex, '2')
        ..select(kOnboardingComicsListModeSettingIndex, '1');
      final patch = draft.toSettingPatch();
      expect(patch[kOnboardingDarkModeSettingIndex], '2');
      expect(patch[kOnboardingComicsListModeSettingIndex], '1');
      expect(
        patch.containsKey(kOnboardingAppTextScaleSettingIndex),
        isFalse,
        reason: '没点过的项必须不提交，落盘时保留现有值',
      );
      expect(
          patch[kOnboardingCompletedSettingIndex], kOnboardingCompletedValue);
      expect(draft.selectionOf(kOnboardingDarkModeSettingIndex), '2');
    });

    test('补丁是快照：之后继续改草稿不会改变已生成的补丁', () {
      final draft = OnboardingDraft()
        ..select(kOnboardingDarkModeSettingIndex, '2');
      final patch = draft.toSettingPatch();
      draft.select(kOnboardingDarkModeSettingIndex, '1');
      expect(patch[kOnboardingDarkModeSettingIndex], '2');
    });
  });

  group('引导补丁边界', () {
    test('拒绝写版本槽 226 / 越界下标（写脏会让下次启动命中布局阻断）', () {
      expect(
        () => commitOnboardingSettings(<int, String>{
          kSettingsLayoutVersionSlot: kCurrentSettingsLayoutVersion,
        }),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => commitOnboardingSettings(<int, String>{
          kSettingsSlotCount: '1',
        }),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => commitOnboardingSettings(<int, String>{-1: '1'}),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('完成标记真实落盘（Appdata + SettingsCommitCoordinator）', () {
    late Directory root;
    late String settingsPath;

    setUpAll(() async {
      root = await Directory.systemTemp.createTemp('pk_onboarding_settings_');
      // `App.dataPath` / `App.cachePath` 是 late final：一个 isolate 只能初始化
      // 一次，所以整组用例共用一个临时根，不碰真实用户目录。
      await App.init(
        dataPathOverride: '${root.path}/data',
        cachePathOverride: '${root.path}/cache',
      );
      settingsPath = '${App.dataPath}/settings';
    });

    setUp(() async {
      final settingsFile = File(settingsPath);
      if (settingsFile.existsSync()) settingsFile.deleteSync();
      // 每个用例从「全新安装」的 live 默认值 + 空盘/空镜像开始；协调器的路径
      // 状态与 prefs 单例都要清，否则会读到上一例的 published / 镜像。
      SettingsCommitCoordinator.debugResetAllPathState();
      SharedPreferences.resetStatic();
      SharedPreferences.setMockInitialValues(<String, Object>{});
      appdata.settings = List<String>.of(Appdata.defaultSettingsValues);
      appdata.settingsReadinessError = null;
    });

    tearDown(() {
      SettingsCommitCoordinator.debugResetAllPathState();
      SharedPreferences.resetStatic();
    });

    tearDownAll(() async {
      try {
        await root.delete(recursive: true);
      } catch (_) {
        // 临时目录清理失败不影响断言结论，由系统兜底回收。
      }
    });

    test('一次提交同时落盘草稿偏好与 223，成功后 live 同步可用', () async {
      await appdata.readEssentialData();
      expect(appdata.settings, hasLength(kSettingsSlotCount));
      expect(
        appdata.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion,
      );
      expect(isOnboardingCompleted(appdata.settings), isFalse);

      await commitOnboardingSettings(<int, String>{
        kOnboardingCompletedSettingIndex: kOnboardingCompletedValue,
        kOnboardingDarkModeSettingIndex: '2',
        kOnboardingAppTextScaleSettingIndex: '3',
        kOnboardingComicsListModeSettingIndex: '1',
      });

      expect(isOnboardingCompleted(appdata.settings), isTrue);
      expect(appdata.settings[kOnboardingDarkModeSettingIndex], '2');

      final disk = (jsonDecode(await File(settingsPath).readAsString()) as List)
          .cast<String>();
      expect(disk, hasLength(kSettingsSlotCount));
      expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
      expect(disk[kOnboardingCompletedSettingIndex], '1');
      expect(disk[kOnboardingDarkModeSettingIndex], '2');
      expect(disk[kOnboardingAppTextScaleSettingIndex], '3');
      expect(disk[kOnboardingComicsListModeSettingIndex], '1');
    });

    test('重启后重新冷读，223 仍被判定为已完成', () async {
      await appdata.readEssentialData();
      await commitOnboardingSettings(<int, String>{
        kOnboardingCompletedSettingIndex: kOnboardingCompletedValue,
        kOnboardingComicsListModeSettingIndex: '1',
      });

      // 模拟重启：丢掉进程内协调器状态与 live，重新从磁盘冷读。
      SettingsCommitCoordinator.debugResetAllPathState();
      appdata.settings = List<String>.of(Appdata.defaultSettingsValues);
      await appdata.readEssentialData();

      expect(isOnboardingCompleted(appdata.settings), isTrue);
      expect(appdata.settings[kOnboardingComicsListModeSettingIndex], '1');
    });

    test('落盘失败必须抛错，且不得把 223 写成已完成（页面据此提示重试）', () async {
      await appdata.readEssentialData();
      appdata.settingsCommit.blockForLayoutMigration(
        SettingsCommitException('模拟布局阻断（测试）', retryable: false),
      );

      await expectLater(
        commitOnboardingSettings(<int, String>{
          kOnboardingCompletedSettingIndex: kOnboardingCompletedValue,
        }),
        throwsA(isA<SettingsCommitException>()),
      );
      expect(isOnboardingCompleted(appdata.settings), isFalse);

      final settingsFile = File(settingsPath);
      if (settingsFile.existsSync()) {
        final disk = (jsonDecode(await settingsFile.readAsString()) as List)
            .cast<String>();
        expect(
          isOnboardingCompleted(disk),
          isFalse,
          reason: '提交失败时磁盘不得出现完成标记，否则下次启动会静默跳过引导',
        );
      }
    });
  });
}
