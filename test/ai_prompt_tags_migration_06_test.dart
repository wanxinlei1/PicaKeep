/// 06 S1：普通标签默认项「解id」与一次性补装（新布局 settings[183]，旧 180）的
/// 定向测试。
///
/// 覆盖计划 §5.2 步骤 2～4 与 §6「普通标签」验收行：
/// * 默认集合含精确 `解id`，其余 5 项原文/顺序不变；
/// * 合法未处理列表只在**缺少同名项**时尾部追加；同名自定义原文与顺序不动；
/// * 合法空表补装一次；已处理（183='1'）完全 no-op；
/// * 坏 JSON 保留原文与错误、**不**标迁移成功；
/// * 迁移完成后删除/清空/重启不复活；
/// * 提交失败不发布新列表、不标成功，重试可恢复；
/// * 提交成功后按**读回的最新权威**通知，不回写旧补丁；
/// * `#解id` 合法边界与 JM/Pixiv/NH 数字文本携带精确提示词。
///
/// 说明：本文件只验证标签模块与控制器契约。真实的 disk/prefs 原子提交、
/// 崩溃恢复、导入与 183（旧 180）默认槽位由 I/T 的协调器与 base 接线负责，另有其
/// 定向测试；这里用可注入的提交回调模拟「已发布 live」的协调器语义。
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';

// 18 计划真映射后的标签族新槽位（与生产 `ai_prompt_tags.dart` 的私有常量一致）：
// 模板 180、长期开关 181、一次性初始化 182、默认项补装版本 183。
const int _templatesSlot = 180;
const int _longTermSlot = 181;
const int _initializedSlot = 182;
const int _migrationSlot = 183;

List<String> _settings({
  String templates = '[]',
  String initialized = '0',
  String longTerm = '0',
  String migration = '0',
}) {
  final settings = List<String>.filled(_migrationSlot + 1, '0');
  settings[_templatesSlot] = templates;
  settings[_initializedSlot] = initialized;
  settings[_longTermSlot] = longTerm;
  settings[_migrationSlot] = migration;
  return settings;
}

/// 模拟协调器：只接受受保护槽位、成功即把补丁发布到 live 列表。
class _FakeCoordinator {
  _FakeCoordinator(this.settings, {this.failures = 0});

  final List<String> settings;
  int failures;
  int commits = 0;
  final List<Map<int, String>> patches = <Map<int, String>>[];

  Future<void> commit(Map<int, String> changes) async {
    const protectedSlots = {
      _templatesSlot,
      _longTermSlot,
      _initializedSlot,
      _migrationSlot,
    };
    if (!protectedSlots.containsAll(changes.keys)) {
      throw ArgumentError('非受保护槽位：${changes.keys}');
    }
    patches.add(Map<int, String>.of(changes));
    if (failures > 0) {
      failures--;
      throw StateError('模拟提交失败');
    }
    for (final entry in changes.entries) {
      settings[entry.key] = entry.value;
    }
    commits++;
  }
}

void main() {
  group('默认集合与精确文案', () {
    test('默认集合为 6 项，末项是精确的解id 且其余顺序不变', () {
      expect(
        aiDefaultPromptTags.map((tag) => tag.name).toList(),
        <String>['搜角色', '搜题材', '搜标签', '不限来源', '结果不足重试', '解id'],
      );
      final resolveId =
          aiDefaultPromptTags.singleWhere((tag) => tag.name == '解id');
      expect(resolveId.prompt, '提取数字，可能会是jm/pixiv/nh的id');
      expect(resolveId.prompt, aiResolveIdPromptTagPrompt);
      expect(aiResolveIdPromptTagName, '解id');
      // 其余 5 项提示词原文未被顺手改写。
      expect(aiDefaultPromptTags.first.prompt, contains('搜索角色时'));
      expect(aiDefaultPromptTags[4].prompt, contains('搜索结果明显偏少时'));
      expect(aiDefaultPromptTags.every((tag) => tag.prompt.isNotEmpty), isTrue);
    });

    test('183 槽常量与归一化：只有精确 1 算已处理', () {
      expect(aiPromptTagDefaultsMigrationSettingIndex, 183);
      expect(normalizeAiPromptTagDefaultsMigrationVersion('1'), '1');
      for (final value in [null, '', '0', 'true', ' 1', '2', 'yes']) {
        expect(normalizeAiPromptTagDefaultsMigrationVersion(value), '0',
            reason: '非法值 "$value" 必须回落未处理');
      }
    });
  });

  group('纯迁移决策', () {
    test('合法未处理列表缺少同名项 → 尾部追加且保留原顺序', () {
      final result = migrateAiPromptTagDefaults(
        promptTemplatesJson: '[{"name":"甲","prompt":"一"},'
            '{"name":"乙","prompt":"二"}]',
        migrationVersionValue: '0',
      );
      expect(result.hasDecodeError, isFalse);
      expect(result.appendedTagNames, <String>['解id']);
      expect(result.promptTags.map((t) => t.name).toList(),
          <String>['甲', '乙', '解id']);
      expect(result.promptTags.last.prompt, '提取数字，可能会是jm/pixiv/nh的id');
      expect(result.migrationVersionValue, '1');
      expect(result.valuesChanged, isTrue);
      expect(decodeAiPromptTags(result.promptTemplatesJson), result.promptTags);
    });

    test('旧默认标签已删除时只补解id，不复活其余默认项', () {
      const raw = '[{"name":"搜角色","prompt":"保留旧项"},'
          '{"name":"自定义","prompt":"原文"}]';
      final result = migrateAiPromptTagDefaults(
        promptTemplatesJson: raw,
        migrationVersionValue: '0',
      );

      expect(result.appendedTagNames, <String>['解id']);
      expect(
        result.promptTags.map((tag) => tag.name).toList(),
        <String>['搜角色', '自定义', '解id'],
      );
      expect(result.promptTags.last.prompt, aiResolveIdPromptTagPrompt);
    });

    test('同名自定义项原文/顺序/位置不动，只推进版本', () {
      const raw = '[{"name":"解id","prompt":"我自己的写法"},'
          '{"name":"甲","prompt":"一"}]';
      final result = migrateAiPromptTagDefaults(
        promptTemplatesJson: raw,
        migrationVersionValue: '0',
      );
      expect(result.appendedTagNames, isEmpty);
      expect(
          result.promptTags.map((t) => t.name).toList(), <String>['解id', '甲']);
      expect(result.promptTags.first.prompt, '我自己的写法',
          reason: '同名自定义必须保留原文，不能被内置文案覆盖');
      expect(result.promptTemplatesJson, raw, reason: '没有实际追加时不应改写用户 JSON 原文');
      expect(result.migrationVersionValue, '1');
      expect(result.valuesChanged, isTrue, reason: '版本仍要推进，否则删除后会复活');
    });

    test('带前导井号的同名项也算同名', () {
      final result = migrateAiPromptTagDefaults(
        promptTemplatesJson: '[{"name":"#解id","prompt":"带井号自定义"}]',
        migrationVersionValue: '0',
      );
      expect(result.appendedTagNames, isEmpty);
      expect(result.promptTags.single.prompt, '带井号自定义');
    });

    test('trim和井号归一化后的同名项只推进版本并保留原文', () {
      const raw = '[{"name":"  #解id  ","prompt":"带空白的自定义"},'
          '{"name":"甲","prompt":"一"}]';
      final result = migrateAiPromptTagDefaults(
        promptTemplatesJson: raw,
        migrationVersionValue: '0',
      );

      expect(result.appendedTagNames, isEmpty);
      expect(result.promptTemplatesJson, raw);
      expect(
        result.promptTags.map((tag) => tag.name).toList(),
        <String>['解id', '甲'],
      );
      expect(result.promptTags.first.prompt, '带空白的自定义');
      expect(result.migrationVersionValue, '1');
    });

    test('合法空表补装内置项并标版本（清空后重启不再复活）', () {
      final first = migrateAiPromptTagDefaults(
        promptTemplatesJson: '[]',
        migrationVersionValue: '0',
      );
      expect(first.appendedTagNames, <String>['解id']);
      expect(first.promptTags.single.name, '解id');
      expect(first.migrationVersionValue, '1');

      final second = migrateAiPromptTagDefaults(
        promptTemplatesJson: first.promptTemplatesJson,
        migrationVersionValue: first.migrationVersionValue,
      );
      expect(second.valuesChanged, isFalse);
      expect(second.appendedTagNames, isEmpty);
    });

    test('已处理（183=1）完全 no-op：删除/清空都不复活', () {
      final deleted = migrateAiPromptTagDefaults(
        promptTemplatesJson: '[{"name":"甲","prompt":"一"}]',
        migrationVersionValue: '1',
      );
      expect(deleted.valuesChanged, isFalse);
      expect(deleted.appendedTagNames, isEmpty);
      expect(deleted.migrationVersionValue, '1');
      expect(deleted.promptTags.map((t) => t.name).toList(), <String>['甲']);

      final cleared = migrateAiPromptTagDefaults(
        promptTemplatesJson: '[]',
        migrationVersionValue: '1',
      );
      expect(cleared.valuesChanged, isFalse);
      expect(cleared.promptTags, isEmpty);
      expect(cleared.promptTemplatesJson, '[]');
    });

    test('重复调用幂等：同输入同输出', () {
      const raw = '[{"name":"甲","prompt":"一"}]';
      final a = migrateAiPromptTagDefaults(
          promptTemplatesJson: raw, migrationVersionValue: '0');
      final b = migrateAiPromptTagDefaults(
          promptTemplatesJson: raw, migrationVersionValue: '0');
      expect(a.promptTemplatesJson, b.promptTemplatesJson);
      expect(a.migrationVersionValue, b.migrationVersionValue);
      expect(a.appendedTagNames, b.appendedTagNames);
    });

    test('坏 JSON：保留原文与错误、不标迁移成功、不按空表覆盖', () {
      const broken = '{broken';
      final result = migrateAiPromptTagDefaults(
        promptTemplatesJson: broken,
        migrationVersionValue: '0',
      );
      expect(result.hasDecodeError, isTrue);
      expect(result.decodeError, isNotNull);
      expect(result.promptTemplatesJson, broken);
      expect(result.migrationVersionValue, '0',
          reason: '坏 JSON 不得标成功，否则用户永远失去补装机会');
      expect(result.valuesChanged, isFalse);
      expect(result.promptTags, isEmpty);
    });

    test('默认集合可注入：只补注入集合里缺的项', () {
      final result = migrateAiPromptTagDefaults(
        promptTemplatesJson: '[{"name":"甲","prompt":"一"}]',
        migrationVersionValue: '0',
        defaults: const <AiPromptTag>[
          AiPromptTag(name: '解id', prompt: '提取数字，可能会是jm/pixiv/nh的id'),
          AiPromptTag(name: '甲', prompt: '内置甲'),
        ],
      );
      expect(result.appendedTagNames, <String>['解id']);
      expect(
          result.promptTags.map((t) => t.name).toList(), <String>['甲', '解id']);
      expect(result.promptTags.first.prompt, '一');
    });
  });

  group('控制器：一次性补装与不复活', () {
    test('新安装一次提交即得到 6 项并把 182/183 同时落定', () async {
      final settings = _settings();
      final coordinator = _FakeCoordinator(settings);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await controller.initialize();

      expect(controller.tags.map((t) => t.name).toList(), <String>[
        '搜角色',
        '搜题材',
        '搜标签',
        '不限来源',
        '结果不足重试',
        '解id',
      ]);
      expect(settings[_initializedSlot], '1');
      expect(settings[_migrationSlot], '1');
      expect(controller.hasProtectedCommit, isTrue);
      expect(controller.persistenceError, isNull);
      expect(coordinator.commits, 1, reason: '182 初始化与 183 补装应合并为一次提交');
      expect(decodeAiPromptTags(settings[_templatesSlot]).length, 6);
    });

    test('老安装缺解id → 尾部补装；自定义原文与顺序保留', () async {
      const raw = '[{"name":"我的","prompt":"自定义"},'
          '{"name":"搜角色","prompt":"老提示"}]';
      final settings = _settings(templates: raw, initialized: '1');
      final coordinator = _FakeCoordinator(settings);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await controller.initialize();

      expect(controller.tags.map((t) => t.name).toList(),
          <String>['我的', '搜角色', '解id']);
      expect(controller.tags[0].prompt, '自定义');
      expect(controller.tags[1].prompt, '老提示');
      expect(settings[_migrationSlot], '1');
    });

    test('同名自定义已存在：不覆盖、不重排，只推进版本', () async {
      const raw = '[{"name":"解id","prompt":"我自己的写法"},'
          '{"name":"甲","prompt":"一"}]';
      final settings = _settings(templates: raw, initialized: '1');
      final coordinator = _FakeCoordinator(settings);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await controller.initialize();

      expect(controller.tags.map((t) => t.name).toList(), <String>['解id', '甲']);
      expect(controller.tags.first.prompt, '我自己的写法');
      expect(settings[_templatesSlot], raw, reason: '没有追加就不该改写原文');
      expect(settings[_migrationSlot], '1');
    });

    test('补装后删除/清空并重启不复活', () async {
      final settings = _settings(initialized: '1');
      final coordinator = _FakeCoordinator(settings);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await controller.initialize();
      expect(controller.tags.last.name, '解id');

      await controller.removeTag('解id');
      expect(controller.tags.map((t) => t.name), isNot(contains('解id')));
      expect(settings[_migrationSlot], '1');

      // 模拟重启：同一份 settings 新建控制器。
      final reopened = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await reopened.initialize();
      expect(reopened.tags.map((t) => t.name), isNot(contains('解id')));
      expect(settings[_migrationSlot], '1');

      await reopened.clearTags();
      final third = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await third.initialize();
      expect(third.tags, isEmpty, reason: '清空后重启不得复活任何内置项');
    });

    test('坏 JSON：保留原文、暴露错误、不标成功；恢复默认后正常', () async {
      const broken = '{broken';
      final settings = _settings(templates: broken, initialized: '1');
      final coordinator = _FakeCoordinator(settings);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await controller.initialize();

      expect(controller.tags, isEmpty);
      expect(controller.hasInvalidStoredJson, isTrue);
      expect(settings[_templatesSlot], broken);
      expect(settings[_migrationSlot], '0', reason: '坏 JSON 不得标记迁移成功');
      expect(coordinator.commits, 0);

      await controller.restoreDefaults();
      expect(controller.hasInvalidStoredJson, isFalse);
      expect(controller.tags.map((t) => t.name), contains('解id'));
      expect(settings[_migrationSlot], '1');
    });

    test('提交失败：不发布新列表、不标成功，重试后补齐', () async {
      final settings = _settings(initialized: '1');
      final coordinator = _FakeCoordinator(settings, failures: 1);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await controller.initialize();

      expect(controller.persistenceError, isNotNull,
          reason: '失败必须可观察，不能静默当作成功');
      expect(settings[_migrationSlot], '0');
      expect(controller.tags.map((t) => t.name), isNot(contains('解id')),
          reason: '未落盘的新列表不得先发布给 UI');

      await controller.retryPendingDefaultsMigration();
      expect(controller.persistenceError, isNull);
      expect(controller.tags.map((t) => t.name), contains('解id'));
      expect(settings[_migrationSlot], '1');
    });

    test('marker-only 重试仅清除错误并发布一次权威状态', () async {
      const raw = '[{"name":"  #解id  ","prompt":"用户原文"},'
          '{"name":"甲","prompt":"一"}]';
      final settings = _settings(templates: raw, initialized: '1');
      final coordinator = _FakeCoordinator(settings, failures: 1);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      final notifications = <({
        String? persistenceError,
        List<String> names,
        String migrationVersion,
      })>[];
      controller.addListener(() {
        notifications.add((
          persistenceError: controller.persistenceError,
          names: controller.tags.map((tag) => tag.name).toList(),
          migrationVersion: settings[_migrationSlot],
        ));
      });

      await controller.initialize();
      expect(controller.persistenceError, isNotNull);
      expect(settings[_migrationSlot], '0');
      expect(settings[_templatesSlot], raw);
      expect(notifications, hasLength(1));
      expect(notifications.single.persistenceError, isNotNull);

      notifications.clear();
      await controller.retryPendingDefaultsMigration();

      expect(controller.persistenceError, isNull);
      expect(settings[_migrationSlot], '1');
      expect(settings[_templatesSlot], raw);
      expect(controller.tags, decodeAiPromptTags(raw));
      expect(coordinator.patches, hasLength(2));
      expect(
        coordinator.patches.map((patch) => patch.keys.toList()),
        <List<int>>[
          <int>[_migrationSlot],
          <int>[_migrationSlot],
        ],
      );
      expect(coordinator.commits, 1);
      expect(notifications, hasLength(1));
      expect(notifications.single.persistenceError, isNull);
      expect(notifications.single.names, <String>['解id', '甲']);
      expect(notifications.single.migrationVersion, '1');
      controller.dispose();
    });

    test('存储恢复门禁失败时不读作已初始化，也不提交标签变更', () async {
      final settings = _settings();
      final coordinator = _FakeCoordinator(settings);
      var blocked = true;
      var readinessAttempts = 0;
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        ensureStorageReady: () async {
          readinessAttempts++;
          if (blocked) throw StateError('pending 决定尚未恢复');
        },
        commitPromptTagSettings: coordinator.commit,
      );
      addTearDown(controller.dispose);
      var notifications = 0;
      controller.addListener(() => notifications++);
      await controller.initialize();
      expect(controller.isInitialized, isFalse);
      expect(controller.defaultsMigrationBlockedReason, contains('pending'));
      expect(controller.tags, isEmpty);
      expect(settings[_templatesSlot], '[]');
      expect(settings[_initializedSlot], '0');
      expect(settings[_migrationSlot], '0');
      expect(coordinator.patches, isEmpty);
      expect(notifications, 1);

      await expectLater(
        controller.setLongTermEnabled(true),
        throwsA(isA<StateError>()),
      );
      expect(settings[_longTermSlot], '0');
      expect(coordinator.patches, isEmpty);
      expect(controller.saveError, isNull, reason: '尚未进入普通保存操作');

      blocked = false;
      await controller.retryPendingDefaultsMigration();
      expect(readinessAttempts, 3);
      expect(controller.isInitialized, isTrue);
      expect(controller.defaultsMigrationBlockedReason, isNull);
      expect(controller.defaultsMigrationError, isNull);
      expect(controller.tags, aiDefaultPromptTags);
      expect(settings[_initializedSlot], '1');
      expect(settings[_migrationSlot], '1');
      expect(coordinator.commits, 1);
      expect(notifications, 3);
    });

    test('普通保存失败独立反馈，迁移重试不重做原操作', () async {
      final settings = _settings(initialized: '1', migration: '1');
      final coordinator = _FakeCoordinator(settings, failures: 1);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      await expectLater(
        controller.setLongTermEnabled(true),
        throwsA(isA<StateError>()),
      );
      expect(controller.saveError, contains('模拟提交失败'));
      expect(controller.persistenceError, controller.saveError);
      expect(controller.defaultsMigrationError, isNull);
      expect(controller.defaultsMigrationBlockedReason, isNull);
      expect(settings[_longTermSlot], '0');
      expect(coordinator.patches, hasLength(1));

      await controller.retryPendingDefaultsMigration();
      expect(coordinator.patches, hasLength(1), reason: '补装重试不能重做长期设置保存');
      expect(controller.longTermEnabled, isFalse);
      expect(controller.saveError, isNotNull, reason: '无关初始化不能伪称保存已成功');
      expect(controller.defaultsMigrationError, isNull);

      await controller.setLongTermEnabled(true);
      expect(controller.saveError, isNull);
      expect(controller.persistenceError, isNull);
      expect(controller.longTermEnabled, isTrue);
      expect(coordinator.patches, hasLength(2));
      expect(coordinator.commits, 1);
    });

    test('最新权威已完成补装时空补丁重试也清迁移错误并通知', () async {
      const raw = '[{"name":"  #解id  ","prompt":"用户原文"}]';
      final settings = _settings(templates: raw, initialized: '1');
      final coordinator = _FakeCoordinator(settings, failures: 1);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.defaultsMigrationError, isNotNull);
      expect(controller.saveError, isNull);

      // 另一个成功提交已发布权威标记；本次重试只需读回，不再写相同槽。
      await coordinator.commit(<int, String>{_migrationSlot: '1'});
      final patchesBeforeRetry = coordinator.patches.length;
      var notifications = 0;
      controller.addListener(() => notifications++);
      await controller.retryPendingDefaultsMigration();

      expect(controller.defaultsMigrationError, isNull);
      expect(controller.persistenceError, isNull);
      expect(coordinator.patches, hasLength(patchesBeforeRetry));
      expect(notifications, 1);
      expect(settings[_templatesSlot], raw);
      expect(controller.tags.single.prompt, '用户原文');
    });

    test('旧任务结束后新任务先启动，重试与第三次初始化共用新任务', () async {
      final settings = _settings(initialized: '1');
      final firstStarted = Completer<void>();
      final firstGate = Completer<void>();
      final laterStarted = Completer<void>();
      final laterGate = Completer<void>();
      var attempts = 0;
      var activeCommits = 0;
      var maxActiveCommits = 0;
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: (changes) async {
          final attempt = ++attempts;
          activeCommits++;
          if (activeCommits > maxActiveCommits) {
            maxActiveCommits = activeCommits;
          }
          try {
            if (attempt == 1) {
              firstStarted.complete();
              await firstGate.future;
              throw StateError('首次提交失败');
            }
            if (!laterStarted.isCompleted) laterStarted.complete();
            await laterGate.future;
            for (final entry in changes.entries) {
              settings[entry.key] = entry.value;
            }
          } finally {
            activeCommits--;
          }
        },
      );
      addTearDown(controller.dispose);
      final first = controller.initialize();
      await firstStarted.future;
      final sameFirst = controller.initialize();
      Future<void>? newer;
      // 先登记该续接，使 F 完成后 G 先启动，再让 retry 从等待 F 续接。
      final startNewer = sameFirst.then((_) {
        newer = controller.initialize();
      });
      final retry = controller.retryPendingDefaultsMigration();
      firstGate.complete();
      await startNewer;
      await laterStarted.future;
      final third = controller.initialize();
      final sharesNewer = identical(newer, third);
      try {
        expect(identical(first, sameFirst), isTrue);
        expect(sharesNewer, isTrue, reason: 'retry 不得清掉此间已登记的 G');
        expect(attempts, 2);
        expect(maxActiveCommits, 1);
        expect(activeCommits, 1);
      } finally {
        laterGate.complete();
        await Future.wait<void>(<Future<void>>[
          first,
          newer!,
          retry,
          third,
        ]);
      }
      expect(activeCommits, 0);
      expect(attempts, 2);
      expect(maxActiveCommits, 1);
      expect(settings[_migrationSlot], '1');
      expect(controller.defaultsMigrationError, isNull);
      expect(controller.tags.map((tag) => tag.name), <String>['解id']);
    });

    test('提交失败不回写旧快照：不覆盖更晚成功的标签提交', () async {
      final settings = _settings(initialized: '1');
      late AiPromptTagSettingsController controller;
      var failNext = false;
      Future<void> commit(Map<int, String> changes) async {
        if (failNext) {
          failNext = false;
          // 模拟另一个并发成功提交先落了新值。
          settings[_templatesSlot] = encodeAiPromptTags(const <AiPromptTag>[
            AiPromptTag(name: '并发成功', prompt: '后到'),
          ]);
          throw StateError('模拟本操作失败');
        }
        for (final entry in changes.entries) {
          settings[entry.key] = entry.value;
        }
      }

      controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: commit,
      );
      await controller.initialize();
      expect(controller.tags.map((t) => t.name), contains('解id'));

      failNext = true;
      await expectLater(
        controller.setPromptTags(const <AiPromptTag>[
          AiPromptTag(name: '我要写的', prompt: '本操作'),
        ]),
        throwsA(isA<StateError>()),
      );
      expect(settings[_templatesSlot], contains('并发成功'),
          reason: '失败方不得把标签族旧值写回，覆盖别人的成功提交');
      expect(controller.persistenceError, isNotNull);
    });

    test('标记槽缺失时不猜测、不写入，并暴露原因', () async {
      // 需要从 184 项里真的截掉 183，所以这里要一份可增长的副本；
      // `_settings()` 仍返回定长列表，不影响其它用例。
      final settings = List<String>.of(_settings(initialized: '1'))
        ..removeRange(_migrationSlot, _migrationSlot + 1);
      expect(settings.length, _migrationSlot,
          reason: '前置：必须真的截短到 183 项，否则测不到"标记槽缺失"');
      final coordinator = _FakeCoordinator(settings);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await controller.initialize();

      expect(controller.defaultsMigrationBlockedReason, isNotNull);
      expect(coordinator.commits, 0);
      expect(settings.length, _migrationSlot);
    });

    test('长期开关走受保护提交，成功后读回权威值', () async {
      final settings = _settings(initialized: '1', migration: '1');
      final coordinator = _FakeCoordinator(settings);
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        commitPromptTagSettings: coordinator.commit,
      );
      await controller.initialize();
      await controller.setLongTermEnabled(true);
      expect(settings[_longTermSlot], '1');
      expect(controller.longTermEnabled, isTrue);
      expect(coordinator.patches.last.keys, <int>[_longTermSlot]);
      await controller.setLongTermEnabled(false);
      expect(settings[_longTermSlot], '0');
      expect(controller.longTermEnabled, isFalse);
    });

    test('未注入受保护提交时只允许过渡回退，失败按本操作槽位回滚', () async {
      final settings = _settings(initialized: '1');
      var attempts = 0;
      final controller = AiPromptTagSettingsController.detached(
        settings: settings,
        persistSettings: () async {
          attempts++;
          if (attempts == 1) throw StateError('模拟 prefs 失败');
        },
      );
      await controller.initialize();
      expect(controller.hasProtectedCommit, isFalse);
      expect(controller.persistenceError, isNotNull);
      expect(settings[_migrationSlot], '0', reason: '过渡回退失败时本操作槽位应回滚');
      await controller.retryPendingDefaultsMigration();
      expect(settings[_migrationSlot], '1');
    });
  });

  group('#解id 边界与数字文本', () {
    // 普通标签必须由调用方提供当前集合（生产为 settings[180] 解码结果），
    // 这里统一用默认集合，确保断言的是「真实链路可识别」而不是空集合巧合。
    const tags = aiDefaultPromptTags;

    test('合法边界：空格/标点/行首行尾识别为标签并剥离', () {
      for (final text in <String>[
        '#解id 123456',
        '#解id，123456',
        '看看这个 #解id 123456',
        '#解id\n123456',
        '（#解id）123456',
      ]) {
        final result = parseAiPromptTags(text, promptTags: tags);
        expect(result.recognizedNames, contains('解id'), reason: text);
        expect(result.promptTags.single.name, '解id', reason: text);
        expect(result.promptTags.single.prompt, '提取数字，可能会是jm/pixiv/nh的id');
        expect(result.userText, contains('123456'), reason: text);
      }
    });

    test('非法边界：紧贴正文的 #解idxxx 不被当作标签', () {
      for (final text in <String>['#解id提取数字', 'abc#解id', '#解id2']) {
        final result = parseAiPromptTags(text, promptTags: tags);
        expect(result.recognizedNames, isEmpty, reason: text);
        expect(result.promptTags, isEmpty, reason: text);
        expect(result.userText, text, reason: text);
      }
    });

    test('JM/Pixiv/NH 数字文本都携带精确提示词且不影响来源标签', () {
      const cases = <String, String>{
        '#搜jm #解id 422311': 'jm',
        '#搜pixiv #解id 12345678': 'pixiv',
        '#搜nh #解id 520131': 'nhentai',
      };
      for (final entry in cases.entries) {
        final result = parseAiPromptTags(entry.key, promptTags: tags);
        expect(result.promptTags.single.prompt, '提取数字，可能会是jm/pixiv/nh的id');
        expect(result.promptTags.single.name, '解id');
        expect(result.sourceTags, <String>{entry.value});
        expect(result.userText, matches(RegExp(r'^\d+$')));
        expect(result.resetSourceRestriction, isFalse);
      }
    });

    test('只有 #解id 时走中性桥接语，不臆造正文', () {
      final result = parseAiPromptTags('#解id', promptTags: tags);
      expect(result.userText, aiPromptTagOnlyUserBridge);
      expect(result.promptTags.single.name, '解id');
    });

    test('解id 与固定标签名互不冲突，且不能覆盖来源协议名', () {
      expect(validateAiPromptTagName('解id'), isNull);
      expect(validateAiPromptTagName('#解id'), isNull);
      expect(aiPromptSourceTagToSource.containsKey('解id'), isFalse);
      expect(aiLocalOnlyScopeTagName == '解id', isFalse);
      expect(aiSearchByImageTagName == '解id', isFalse);
    });
  });
}
