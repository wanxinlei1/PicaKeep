/// 18 计划步骤 2.5（M4）：**journal 格式升级与旧记录映射**测试。
///
/// 覆盖计划 §6.3 步骤 2.5 的验证点与 A6 的 journal 专项：
/// 1. 旧布局 `format=1` 记录（旧家族键 132/136/137/180）→ 转换成
///    `format=2`（新家族键 180/181/182/183），**逐键逐值对应**且顺序不乱；
/// 2. `format=2` 记录 → no-op（字节与 mtime 都不变，正常启动不叠加写盘）；
/// 3. 转换写盘失败 → 协调器永久阻断、保留 v1 记录与 tmp 现场；修复后（模拟重启）
///    重新转换成功——这就是「设置已写成功、转换前/中被杀」的崩溃窗口；
/// 4. 每次启动重复执行幂等（同进程重复、清空路径状态后模拟重启都一样）；
/// 5. 非法 format / 损坏 JSON / 字段集合错误 → 永久阻断且原记录保留；
/// 6. 转换后 `recoverPending` 按**新家族**恢复正常（prepared 回旧槽、committed
///    前滚新槽），`commitPromptTagPatch` 也能继续工作；
/// 7. **未转换的 v1 记录经普通恢复路径读取 → 阻断，绝不按旧索引恢复**；
/// 8. 真实 `Appdata.readSettings` 接线：设置已是当前布局（设置迁移被跳过、无备份）
///    时**仍**执行 journal 转换；转换+恢复后 `settingsReady == true`。
///
/// ## 为什么用真实文件 + 真实协调器
///
/// journal 升级的价值全在**原子写**（tmp + flush + rename）与**崩溃窗口**语义上：
/// 用内存 fake 替掉文件，等于把被测的原子性换成永远成功的实现。因此这里：
/// * 磁盘用 `Directory.systemTemp` 下的真实文件与真实 `rename`；
/// * 故障注入走 [SettingsCommitFileOps] 的**包装实现**（默认原样转给真实 IO，
///   只在指定路径制造真实异常）；
/// * 「进程被杀后重启」用 `SettingsCommitCoordinator.debugResetAllPathState()`
///   模拟（与 `settings_commit_coordinator_test.dart` 同一做法）。
///
/// 接线级用例（第 8 条）走真实 `Appdata.readSettings`：`App.init` 的 dataPath/
/// cachePath 指向本次临时根，绝不碰真实用户目录；每个用例前清空数据根，隔离
/// 残留的 settings / 备份 / journal。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/jm_recombine_schedule.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ── 旧布局 journal 夹具（发布版旧代码的真实格式，测试里刻意硬编码）────────────
//
// 这些数字是**历史格式**的独立断言基准：不要从生产常量反推，否则常量一旦被改错，
// 测试会跟着一起"绿"。新增代码读取旧格式的**唯一**入口是
// `SettingsCommitCoordinator.upgradeJournalToNewLayout`。

/// 旧布局标签族四槽（journal `format=1` 的键）。
const Set<int> _legacyFamilySlots = <int>{132, 136, 137, 180};

/// 旧→新标签族落点（18 计划 §6.3 步骤 2.5：132→180、136→181、137→182、180→183）。
const Map<int, int> _legacyToNewTagSlots = <int, int>{
  132: 180,
  136: 181,
  137: 182,
  180: 183,
};

/// v1 记录的 `oldSlots`：语义上是"提交前"的标签族旧值。
const Map<int, String> _legacyOldValues = <int, String>{
  132: '["旧模板"]', // 旧模板槽（新 180）
  136: '0', // 旧长期开关（新 181）
  137: '0', // 旧初始化标记（新 182）
  180: '0', // 旧默认标签迁移版本（新 183）
};

/// v1 记录的 `newSlots`：语义上是"提交后"的标签族新值。
const Map<int, String> _legacyNewValues = <int, String>{
  132: '["半提交模板"]',
  136: '1',
  137: '1',
  180: '1',
};

/// 新布局标签族四个落点（断言用）。
const Set<int> _newFamilySlots = <int>{180, 181, 182, 183};

// ── 通用工具 ───────────────────────────────────────────────────────────────

List<String> _unitDefaults() =>
    List<String>.generate(kSettingsSlotCount, (index) => 'unit-$index');

String _pendingPathOf(String settingsPath) =>
    '${File(settingsPath).parent.path}${Platform.pathSeparator}settings_commit'
    '${Platform.pathSeparator}pending.json';

String _appSettingsPath() => '${App.dataPath}/settings';

/// 阶段二迁移备份路径（计划 §6.8）：旧布局 → `pre-layout-v1.bak`；
/// 阶段一过渡盘 → `pre-layout-v1.from-a1.bak`。接线级用例只断言「当前布局盘
/// 跳过设置迁移时两者都不产生」。
String _appLegacyBackupPath() => '${App.dataPath}/settings.pre-layout-v1.bak';

String _appTransitionBackupPath() =>
    '${App.dataPath}/settings.pre-layout-v1.from-a1.bak';

String _appPendingPath() => _pendingPathOf(_appSettingsPath());

/// 构造一条**旧布局**（format=1）pending 记录的 JSON。
Map<String, dynamic> _legacyRecord({
  String phase = 'prepared',
  Map<int, String>? oldSlots,
  Map<int, String>? newSlots,
  String opId = 'legacy-op',
}) {
  Map<String, String> encode(Map<int, String> slots) => <String, String>{
        for (final entry in slots.entries) '${entry.key}': entry.value,
      };
  return <String, dynamic>{
    'format': 1,
    'opId': opId,
    'phase': phase,
    'oldSlots': encode(oldSlots ?? _legacyOldValues),
    'newSlots': encode(newSlots ?? _legacyNewValues),
    'digest': 'sha256:legacy-fixture',
    'createdAt': '2026-11-28T00:00:00.000Z',
  };
}

/// 构造一条**新布局**（format=2）pending 记录的 JSON。
Map<String, dynamic> _currentRecord({String phase = 'prepared'}) =>
    <String, dynamic>{
      'format': 2,
      'opId': 'current-op',
      'phase': phase,
      'oldSlots': <String, String>{
        '$settingsPromptTemplatesSlot': '["old"]',
        '$settingsPromptTemplatesInitializedSlot': '0',
        '$settingsPromptDefaultsMigrationSlot': '0',
      },
      'newSlots': <String, String>{
        '$settingsPromptTemplatesSlot': '["new"]',
        '$settingsPromptTemplatesInitializedSlot': '1',
        '$settingsPromptDefaultsMigrationSlot': '1',
      },
      'digest': 'sha256:current-fixture',
      'createdAt': '2026-11-28T00:00:00.000Z',
    };

Future<void> _deleteEntity(String path) async {
  final type = await FileSystemEntity.type(path);
  if (type == FileSystemEntityType.notFound) return;
  if (type == FileSystemEntityType.directory) {
    await Directory(path).delete(recursive: true);
    return;
  }
  await File(path).delete();
}

Future<void> _writeRawJson(String path, String raw) async {
  await File(path).parent.create(recursive: true);
  await File(path).writeAsString(raw, flush: true);
}

Future<void> _seedPending(String settingsPath, Map<String, dynamic> record) =>
    _writeRawJson(_pendingPathOf(settingsPath), jsonEncode(record));

String _readPendingRaw(String settingsPath) =>
    File(_pendingPathOf(settingsPath)).readAsStringSync();

Map<String, dynamic> _decodePending(String settingsPath) =>
    jsonDecode(_readPendingRaw(settingsPath)) as Map<String, dynamic>;

Map<String, String> _stringSlotMap(Object? raw, {required String field}) {
  expect(raw, isA<Map>(), reason: '$field 必须是对象');
  return <String, String>{
    for (final entry in (raw as Map).entries) '${entry.key}': '${entry.value}',
  };
}

Future<void> _writeDiskArray(String path, List<String> values) async {
  await File(path).parent.create(recursive: true);
  await File(path).writeAsString(jsonEncode(values), flush: true);
}

List<String> _readDiskArray(String path) {
  final decoded = jsonDecode(File(path).readAsStringSync());
  expect(decoded, isA<List<dynamic>>());
  return (decoded as List<dynamic>).cast<String>();
}

/// 磁盘文件状态快照：阻断 / 幂等用例用它证明「一个字节都没写」。
class _FileSnapshot {
  const _FileSnapshot(this.exists, this.bytes, this.modified);

  final bool exists;
  final List<int>? bytes;
  final DateTime? modified;
}

_FileSnapshot _snapshot(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    return const _FileSnapshot(false, null, null);
  }
  return _FileSnapshot(
    true,
    file.readAsBytesSync(),
    file.lastModifiedSync(),
  );
}

void _expectSnapshotUnchanged(
  _FileSnapshot before,
  String path, {
  required String reason,
}) {
  final after = _snapshot(path);
  expect(after.exists, before.exists, reason: '$reason（存在性）');
  if (!before.exists) return;
  expect(after.bytes, before.bytes, reason: '$reason（字节）');
  expect(after.modified, before.modified, reason: '$reason（mtime）');
}

SettingsCommitCoordinator _buildCoordinator({
  required String settingsPath,
  required List<String> live,
  required List<String> defaults,
  SettingsCommitFileOps? fileOps,
  void Function(SettingsCommitStage stage)? onStage,
}) =>
    SettingsCommitCoordinator(
      settingsPath: () => settingsPath,
      readLiveSettings: () => live,
      defaultsProvider: () => defaults,
      fileOps: fileOps ?? const IoSettingsCommitFileOps(),
      onStage: onStage,
    );

/// 真实 IO + 只在 journal 记录写盘的两个阶段注入真实 IO 异常。
///
/// 与协调器测试同一做法：默认原样转给真实文件系统，只把指定路径替换成真实可
/// 复现的失败（写 tmp 失败 / rename 失败），这样崩溃窗口断言的才是真实语义。
class _FailingJournalFileOps implements SettingsCommitFileOps {
  _FailingJournalFileOps({
    this.failPendingTmpWrite = false,
    this.failPendingReplace = false,
  });

  final bool failPendingTmpWrite;
  final bool failPendingReplace;
  final _real = const IoSettingsCommitFileOps();

  @override
  Future<bool> exists(String path) => _real.exists(path);

  @override
  Future<String?> readString(String path) => _real.readString(path);

  @override
  Future<void> writeString(String path, String content) {
    if (failPendingTmpWrite && path.endsWith('pending.json.tmp')) {
      throw FileSystemException('injected pending tmp write failure', path);
    }
    return _real.writeString(path, content);
  }

  @override
  Future<void> replaceFile({required String from, required String to}) {
    if (failPendingReplace && to.endsWith('pending.json')) {
      throw FileSystemException('injected pending replace failure', to);
    }
    return _real.replaceFile(from: from, to: to);
  }

  @override
  Future<void> delete(String path) => _real.delete(path);

  @override
  Future<void> ensureDirectory(String path) => _real.ensureDirectory(path);
}

/// 断言一条 pending 记录已被升级为 format=2、键为新家族，并返回解码结果。
Map<String, dynamic> _expectUpgradedRecord(String settingsPath) {
  final record = _decodePending(settingsPath);
  expect(record['format'], 2, reason: '旧记录必须升级为 format=2（新家族索引）');
  final oldSlots =
      _stringSlotMap(record['oldSlots'], field: 'oldSlots');
  final newSlots =
      _stringSlotMap(record['newSlots'], field: 'newSlots');
  expect(oldSlots.keys.map(int.parse).toSet(), _newFamilySlots,
      reason: '转换后 oldSlots 键必须正好是新家族 180/181/182/183');
  expect(newSlots.keys.map(int.parse).toSet(), _newFamilySlots,
      reason: '转换后 newSlots 键必须正好是新家族 180/181/182/183');
  for (final legacyEntry in _legacyToNewTagSlots.entries) {
    final legacyKey = '${legacyEntry.key}';
    final newKey = '${legacyEntry.value}';
    expect(oldSlots[newKey], _legacyOldValues[legacyEntry.key],
        reason: '旧 oldSlots[$legacyKey] 的值必须按查表落到新 $newKey');
    expect(newSlots[newKey], _legacyNewValues[legacyEntry.key],
        reason: '旧 newSlots[$legacyKey] 的值必须按查表落到新 $newKey');
  }
  return record;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String unitSettingsPath;
  late List<String> unitLive;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_layout_journal_');
    // `App.dataPath` / `App.cachePath` 是 `late final`，一个 isolate 只能初始化
    // 一次；数据与缓存都指到本次临时根，绝不碰真实用户目录。
    await App.init(
      dataPathOverride: '${root.path}/data',
      cachePathOverride: '${root.path}/cache',
    );
  });

  setUp(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LogManager.clear();

    // 每个用例一条独立的协调器路径（组 A 用），互不串 journal。
    final unitDir = Directory('${root.path}/unit');
    if (unitDir.existsSync()) {
      await unitDir.delete(recursive: true);
    }
    await unitDir.create(recursive: true);
    unitSettingsPath = '${unitDir.path}${Platform.pathSeparator}settings';
    unitLive = _unitDefaults();

    // 清空接线级用例的数据根（组 B 用）：settings / 备份 / journal 全部从零起。
    final appDataPath = App.dataPath;
    await _deleteEntity('$appDataPath/settings');
    await _deleteEntity('$appDataPath/settings.tmp');
    await _deleteEntity('$appDataPath/settings.pre-layout-v1.bak');
    await _deleteEntity('$appDataPath/settings.pre-layout-v1.bak.tmp');
    await _deleteEntity('$appDataPath/settings.pre-layout-v1.from-a1.bak');
    await _deleteEntity('$appDataPath/settings.pre-layout-v1.from-a1.bak.tmp');
    // 阶段一遗留备份名：清理时一并删掉，避免跨用例残留。
    await _deleteEntity('$appDataPath/settings.pre-layout-a1.bak');
    await _deleteEntity('$appDataPath/settings.pre-layout-a1.bak.tmp');
    await _deleteEntity('$appDataPath/settings_commit');
  });

  tearDown(() {
    SharedPreferences.resetStatic();
  });

  tearDownAll(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言结论；系统会兜底回收。
    }
  });

  // ══════════════════════════════════════════════════════════════════════
  // 组 A：协调器级（显式 settingsPath，不经过 Appdata）
  // ══════════════════════════════════════════════════════════════════════

  group('upgradeJournalToNewLayout：v1 旧记录映射', () {
    test('旧 format=1 记录 → format=2，旧家族 132/136/137/180 逐值落到 180/181/182/183',
        () async {
      await _seedPending(unitSettingsPath, _legacyRecord());
      // 夹具自检：v1 记录只用旧家族键，且四个键都有"旧→新"落点。
      expect(_legacyOldValues.keys.toSet(), _legacyFamilySlots,
          reason: '旧记录夹具必须覆盖旧家族全部四槽');
      expect(_legacyToNewTagSlots.keys.toSet(), _legacyFamilySlots,
          reason: '旧→新落点表必须覆盖旧家族全部四槽');
      final coordinator = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      );

      await coordinator.upgradeJournalToNewLayout();

      final record = _expectUpgradedRecord(unitSettingsPath);
      // 其余字段原样保留：升级只换槽位键，不改操作身份与恢复依据。
      expect(record['opId'], 'legacy-op');
      expect(record['phase'], 'prepared');
      expect(record['digest'], 'sha256:legacy-fixture');
      expect(record['createdAt'], '2026-11-28T00:00:00.000Z');
      // tmp 已被 rename 消费，不留半截现场。
      expect(File('${_pendingPathOf(unitSettingsPath)}.tmp').existsSync(),
          isFalse,
          reason: '成功转换后 tmp 必须已被 rename 消费，不得残留');
      // 旧索引键不得残留（注意旧 180 是"迁移版本"，已落到新 183；
      // 新 180 承接的是旧 132 模板值，两者值不同，逐个值断言已覆盖）。
      final oldSlots =
          _stringSlotMap(record['oldSlots'], field: 'oldSlots');
      expect(oldSlots['180'], _legacyOldValues[132],
          reason: '新 180 必须是旧 132 的模板值，而不是旧 180 的迁移版本');
      expect(oldSlots['183'], _legacyOldValues[180],
          reason: '新 183 必须是旧 180 的迁移版本值，而不是旧 132 的模板值');
      expect(LogManager.logs.any((log) =>
              log.title == 'SettingsCommit' &&
              log.content.contains('提交记录已升级为新布局')),
          isTrue,
          reason: '转换成功必须留 info 日志（含 opId），便于对账');
    });

    test('committed 阶段同样转换，phase 不丢失', () async {
      await _seedPending(
        unitSettingsPath,
        _legacyRecord(phase: 'committed', opId: 'legacy-committed'),
      );
      final coordinator = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      );

      await coordinator.upgradeJournalToNewLayout();

      final record = _expectUpgradedRecord(unitSettingsPath);
      expect(record['phase'], 'committed');
      expect(record['opId'], 'legacy-committed');
    });
  });

  group('upgradeJournalToNewLayout：v2 幂等 no-op', () {
    test('format=2 记录不重写：字节与 mtime 不变（同进程重复执行也如此）', () async {
      await _seedPending(unitSettingsPath, _currentRecord());
      final pendingPath = _pendingPathOf(unitSettingsPath);
      final before = _snapshot(pendingPath);
      final coordinator = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      );

      await coordinator.upgradeJournalToNewLayout();
      _expectSnapshotUnchanged(before, pendingPath,
          reason: 'v2 记录必须 no-op，不得重写');

      // 每次启动都执行 = 同进程也可能被调用多次；第二次同样不得写盘。
      await coordinator.upgradeJournalToNewLayout();
      _expectSnapshotUnchanged(before, pendingPath,
          reason: '重复执行必须幂等，不得重写');
    });

    test('模拟重启后再次执行：v2 仍不重写', () async {
      await _seedPending(unitSettingsPath, _currentRecord());
      final pendingPath = _pendingPathOf(unitSettingsPath);
      await _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      ).upgradeJournalToNewLayout();

      final before = _snapshot(pendingPath);
      // 模拟进程重启：丢掉内存状态，盘面保持。
      SettingsCommitCoordinator.debugResetAllPathState();
      await _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      ).upgradeJournalToNewLayout();

      _expectSnapshotUnchanged(before, pendingPath,
          reason: '重启后读到 v2 也必须 no-op');
    });

    test('无 pending 记录：no-op，不创建目录与文件', () async {
      final coordinator = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      );
      await coordinator.upgradeJournalToNewLayout();
      expect(Directory('${File(unitSettingsPath).parent.path}/settings_commit')
          .existsSync(), isFalse,
          reason: '没有记录时不得为转换创建 journal 目录');
    });

    test('生产协议写出的记录本身是 format=2；升级步骤对其 no-op 且可直接恢复', () async {
      await _writeDiskArray(unitSettingsPath, _unitDefaults());
      final pendingPath = _pendingPathOf(unitSettingsPath);
      // 制造真实崩溃记录：settings 已写盘（afterDiskReplace）、commit 决定未落盘。
      final crashing = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
        onStage: (stage) {
          if (stage == SettingsCommitStage.afterDiskReplace) {
            throw SettingsCommitSimulatedCrash(stage);
          }
        },
      );
      await expectLater(
        crashing.commitPromptTagPatch(
            <int, String>{settingsPromptTemplatesSlot: '["half"]'}),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );

      final raw = _readPendingRaw(unitSettingsPath);
      final record = jsonDecode(raw) as Map<String, dynamic>;
      expect(record['format'], 2,
          reason: '生产写入的记录必须是新布局格式（format=2）');
      final expectedOld = _unitDefaults()[settingsPromptTemplatesSlot];
      final pendingOldSlots =
          _stringSlotMap(record['oldSlots'], field: 'oldSlots');
      expect(pendingOldSlots['$settingsPromptTemplatesSlot'], expectedOld,
          reason: '崩溃记录的旧槽值必须取崩溃前盘面');
      expect(record['phase'], 'prepared');

      // 模拟重启后执行升级步骤：v2 → no-op（不重写），随后恢复正常。
      SettingsCommitCoordinator.debugResetAllPathState();
      final before = _snapshot(pendingPath);
      final restarted = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      );
      await restarted.upgradeJournalToNewLayout();
      _expectSnapshotUnchanged(before, pendingPath,
          reason: '生产 v2 记录不得被升级步骤重写');
      await restarted.recoverPending();
      expect(File(pendingPath).existsSync(), isFalse);
      final recovered = _readDiskArray(unitSettingsPath);
      expect(recovered[settingsPromptTemplatesSlot], expectedOld,
          reason: 'prepared 崩溃记录必须按旧槽回滚');
    });
  });

  group('upgradeJournalToNewLayout：转换失败与崩溃窗口', () {
    for (final variant in <String>['写 tmp 失败', 'rename 失败']) {
      test('转换$variant → 永久阻断并保留 v1 记录；修复后（模拟重启）重转成功', () async {
        await _seedPending(unitSettingsPath, _legacyRecord());
        final pendingPath = _pendingPathOf(unitSettingsPath);
        final before = _snapshot(pendingPath);
        final ops = _FailingJournalFileOps(
          failPendingTmpWrite: variant == '写 tmp 失败',
          failPendingReplace: variant == 'rename 失败',
        );
        final coordinator = _buildCoordinator(
          settingsPath: unitSettingsPath,
          live: unitLive,
          defaults: _unitDefaults(),
          fileOps: ops,
        );

        await expectLater(
          coordinator.upgradeJournalToNewLayout(),
          throwsA(isA<SettingsCommitException>()
              .having((e) => e.retryable, 'retryable', isFalse)
              .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)
              .having((e) => e.message, 'message', contains('无法升级到新布局'))),
          reason: '转换写盘失败必须永久阻断',
        );
        expect(coordinator.recoveryError, isNotNull);
        expect(coordinator.recoveryError!.retryable, isFalse,
            reason: 'journal 布局升级失败是永久阻断（retryable:false）');
        // 原记录一个字节都不能变（"保留现场"）。
        _expectSnapshotUnchanged(before, pendingPath,
            reason: '转换失败不得改写 / 删除原 v1 记录');
        if (variant == 'rename 失败') {
          expect(File('$pendingPath.tmp').existsSync(), isTrue,
              reason: 'rename 失败时必须保留 tmp 现场（v2 半成品）');
        }
        // 阻断后所有提交入口被既有阻断门拦截。
        await expectLater(
          coordinator.commitPromptTagPatch(
              <int, String>{settingsPromptTemplatesSlot: '["blocked"]'}),
          throwsA(isA<SettingsCommitException>()
              .having((e) => e.retryable, 'retryable', isFalse)),
          reason: '转换失败后必须阻断标签提交',
        );

        // ── 模拟重启：清空内存状态（故障已解除）后重新转换 ──────────────
        SettingsCommitCoordinator.debugResetAllPathState();
        final repaired = _buildCoordinator(
          settingsPath: unitSettingsPath,
          live: unitLive,
          defaults: _unitDefaults(),
        );
        await repaired.upgradeJournalToNewLayout();
        _expectUpgradedRecord(unitSettingsPath);
        expect(File('$pendingPath.tmp').existsSync(), isFalse,
            reason: '重转成功后 tmp 必须被消费');

        // 转换后按新家族正常恢复：prepared → 旧槽（映射后的新键）。
        final disk = List<String>.of(_unitDefaults())
          ..[settingsPromptTemplatesSlot] = _legacyNewValues[132]!
          ..[settingsPromptTagsLongTermSlot] = _legacyNewValues[136]!
          ..[settingsPromptTemplatesInitializedSlot] = _legacyNewValues[137]!
          ..[settingsPromptDefaultsMigrationSlot] = _legacyNewValues[180]!;
        await _writeDiskArray(unitSettingsPath, disk);
        await repaired.recoverPending();
        expect(File(pendingPath).existsSync(), isFalse,
            reason: '恢复成功后记录必须清理');
        final recovered = _readDiskArray(unitSettingsPath);
        expect(recovered[settingsPromptTemplatesSlot], _legacyOldValues[132]);
        expect(recovered[settingsPromptTagsLongTermSlot], _legacyOldValues[136]);
        expect(recovered[settingsPromptTemplatesInitializedSlot],
            _legacyOldValues[137]);
        expect(recovered[settingsPromptDefaultsMigrationSlot],
            _legacyOldValues[180]);
      });
    }
  });

  group('upgradeJournalToNewLayout：非法 format / 损坏记录', () {
    final cases = <String, String>{
      '未知 format=3': jsonEncode(<String, dynamic>{
        ..._legacyRecord(),
        'format': 3,
      }),
      'format 不是 int': jsonEncode(<String, dynamic>{
        ..._legacyRecord(),
        'format': '1',
      }),
      'JSON 截断': '{"format":1,"opId":"broken"',
      '顶层不是对象': jsonEncode(<Object>[1, 2, 3]),
      '字段集合缺项': jsonEncode(<String, dynamic>{
        'format': 1,
        'opId': 'missing-fields',
      }),
      'v1 记录含新家族键 181': jsonEncode(<String, dynamic>{
        ..._legacyRecord(),
        'oldSlots': <String, String>{'181': 'x'},
        'newSlots': <String, String>{'181': 'y'},
      }),
      'v1 记录含非家族键 133': jsonEncode(<String, dynamic>{
        ..._legacyRecord(),
        'oldSlots': <String, String>{'133': 'x'},
        'newSlots': <String, String>{'133': 'y'},
      }),
      'v2 记录含旧家族键 132': jsonEncode(<String, dynamic>{
        ..._currentRecord(),
        'oldSlots': <String, String>{'132': 'x'},
        'newSlots': <String, String>{'132': 'y'},
      }),
    };

    cases.forEach((name, raw) {
      test('$name → 永久阻断且原记录保留', () async {
        await _writeRawJson(_pendingPathOf(unitSettingsPath), raw);
        final pendingPath = _pendingPathOf(unitSettingsPath);
        final before = _snapshot(pendingPath);
        final coordinator = _buildCoordinator(
          settingsPath: unitSettingsPath,
          live: unitLive,
          defaults: _unitDefaults(),
        );

        await expectLater(
          coordinator.upgradeJournalToNewLayout(),
          throwsA(isA<SettingsCommitException>()
              .having((e) => e.retryable, 'retryable', isFalse)
              .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)),
          reason: '$name 必须永久阻断',
        );
        _expectSnapshotUnchanged(before, pendingPath,
            reason: '$name 必须保留原记录（不删、不改名）');
        expect(File('$pendingPath.tmp').existsSync(), isFalse,
            reason: '$name 在解码阶段失败，不应写出 tmp（无法证明内容正确）');
        expect(coordinator.recoveryError, isNotNull);
        expect(coordinator.recoveryError!.retryable, isFalse);

        // 阻断是全局的：普通补丁、标签提交、恢复全部被拒。
        await expectLater(
          coordinator.commitPatch(<int, String>{1: 'blocked'}),
          throwsA(isA<SettingsCommitException>()
              .having((e) => e.retryable, 'retryable', isFalse)),
          reason: '$name 阻断后普通补丁必须被拒',
        );
        await expectLater(
          coordinator.recoverPending(),
          throwsA(isA<SettingsCommitException>()
              .having((e) => e.retryable, 'retryable', isFalse)),
          reason: '$name 阻断后 recoverPending 必须被拒（永久守卫）',
        );
        _expectSnapshotUnchanged(before, pendingPath,
            reason: '$name 被拒的入口不得动 journal');
      });
    });
  });

  group('恢复路径只接受 v2：未转换的 v1 记录', () {
    test('recoverPending 读到 format=1 → 永久阻断，绝不按旧索引恢复', () async {
      final disk = List<String>.of(_unitDefaults())
        ..[132] = 'sentinel-old-132'
        ..[136] = 'sentinel-old-136'
        ..[137] = 'sentinel-old-137'
        ..[180] = 'sentinel-current-180'
        ..[181] = 'sentinel-current-181';
      await _writeDiskArray(unitSettingsPath, disk);
      await _seedPending(unitSettingsPath, _legacyRecord());
      final settingsBefore = _snapshot(unitSettingsPath);
      final pendingBefore = _snapshot(_pendingPathOf(unitSettingsPath));
      final coordinator = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      );

      await expectLater(
        coordinator.recoverPending(),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.retryable, 'retryable', isFalse)
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)
            .having((e) => e.message, 'message', contains('旧布局提交记录'))),
        reason: '普通恢复路径读到 v1 必须阻断（不得按旧索引恢复）',
      );

      // 磁盘一个字节都不能被写：旧 132/136/137 与当前 180/181 都保持原值。
      _expectSnapshotUnchanged(settingsBefore, unitSettingsPath,
          reason: 'v1 未转换时恢复不得写盘');
      _expectSnapshotUnchanged(pendingBefore, _pendingPathOf(unitSettingsPath),
          reason: 'v1 未转换时恢复不得删除 / 改写记录');
      expect(coordinator.protectedSlotsUnknown, isTrue,
          reason: '读到无法解释的旧格式记录时不得声称已知标签槽');
      final diskAfter = _readDiskArray(unitSettingsPath);
      expect(diskAfter[132], 'sentinel-old-132',
          reason: '绝不能把旧 132 的值写进新 132（阅读器预留）');
      expect(diskAfter[180], 'sentinel-current-180',
          reason: '未转换时也不得凭旧记录写新 180');
    });
  });

  group('转换后按新家族恢复并继续提交', () {
    test('prepared：恢复旧槽（映射后的新键），旧索引槽保持不变', () async {
      final disk = List<String>.of(_unitDefaults())
        ..[132] = 'sentinel-old-132'
        ..[136] = 'sentinel-old-136'
        ..[137] = 'sentinel-old-137'
        ..[settingsPromptTemplatesSlot] = _legacyNewValues[132]!
        ..[settingsPromptTagsLongTermSlot] = _legacyNewValues[136]!
        ..[settingsPromptTemplatesInitializedSlot] = _legacyNewValues[137]!
        ..[settingsPromptDefaultsMigrationSlot] = _legacyNewValues[180]!;
      await _writeDiskArray(unitSettingsPath, disk);
      await _seedPending(unitSettingsPath, _legacyRecord());
      final coordinator = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      );

      await coordinator.upgradeJournalToNewLayout();
      await coordinator.recoverPending();

      final recovered = _readDiskArray(unitSettingsPath);
      expect(recovered[settingsPromptTemplatesSlot], _legacyOldValues[132]);
      expect(recovered[settingsPromptTagsLongTermSlot], _legacyOldValues[136]);
      expect(recovered[settingsPromptTemplatesInitializedSlot],
          _legacyOldValues[137]);
      expect(recovered[settingsPromptDefaultsMigrationSlot],
          _legacyOldValues[180]);
      // 旧索引槽（现在属于其它模块）一个字节都不能动。
      expect(recovered[132], 'sentinel-old-132');
      expect(recovered[136], 'sentinel-old-136');
      expect(recovered[137], 'sentinel-old-137');
      expect(File(_pendingPathOf(unitSettingsPath)).existsSync(), isFalse);

      // live 已发布恢复结果（与磁盘一致）。
      expect(unitLive[settingsPromptTemplatesSlot], _legacyOldValues[132]);

      // 恢复后标签协议照常工作：走两阶段提交，成功后记录清理。
      await coordinator.commitPromptTagPatch(
        <int, String>{settingsPromptTemplatesSlot: '["新提交标签"]'},
      );
      final afterCommit = _readDiskArray(unitSettingsPath);
      expect(afterCommit[settingsPromptTemplatesSlot], '["新提交标签"]');
      expect(afterCommit[settingsPromptTagsLongTermSlot],
          _legacyOldValues[136],
          reason: '本次提交只含模板槽，长期开关必须保持恢复后的旧值');
      expect(afterCommit[settingsPromptTemplatesInitializedSlot],
          _legacyOldValues[137]);
      expect(afterCommit[settingsPromptDefaultsMigrationSlot],
          _legacyOldValues[180]);
      expect(afterCommit[132], 'sentinel-old-132',
          reason: '标签提交也不得碰旧索引槽');
      expect(File(_pendingPathOf(unitSettingsPath)).existsSync(), isFalse,
          reason: '提交成功后记录必须清理');
    });

    test('committed：前滚新槽（映射后的新键）', () async {
      final disk = List<String>.of(_unitDefaults())
        ..[132] = 'sentinel-old-132'
        ..[settingsPromptTemplatesSlot] = _legacyOldValues[132]!
        ..[settingsPromptTagsLongTermSlot] = _legacyOldValues[136]!
        ..[settingsPromptTemplatesInitializedSlot] = _legacyOldValues[137]!
        ..[settingsPromptDefaultsMigrationSlot] = _legacyOldValues[180]!;
      await _writeDiskArray(unitSettingsPath, disk);
      await _seedPending(unitSettingsPath, _legacyRecord(phase: 'committed'));
      final coordinator = _buildCoordinator(
        settingsPath: unitSettingsPath,
        live: unitLive,
        defaults: _unitDefaults(),
      );

      await coordinator.upgradeJournalToNewLayout();
      await coordinator.recoverPending();

      final recovered = _readDiskArray(unitSettingsPath);
      expect(recovered[settingsPromptTemplatesSlot], _legacyNewValues[132]);
      expect(recovered[settingsPromptTagsLongTermSlot], _legacyNewValues[136]);
      expect(recovered[settingsPromptTemplatesInitializedSlot],
          _legacyNewValues[137]);
      expect(recovered[settingsPromptDefaultsMigrationSlot],
          _legacyNewValues[180]);
      expect(recovered[132], 'sentinel-old-132',
          reason: 'committed 前滚也只写新家族槽，旧索引槽不得被碰');
      expect(File(_pendingPathOf(unitSettingsPath)).existsSync(), isFalse);
    });
  });

  // ══════════════════════════════════════════════════════════════════════
  // 组 B：接线级（真实 Appdata.readSettings；设置迁移被跳过的正常盘）
  // ══════════════════════════════════════════════════════════════════════

  group('readSettings 接线：每次启动独立转换 journal', () {
    /// 当前布局盘（227 项 + 当前版本章），模拟「设置迁移已完成 / 本次被跳过」。
    List<String> currentLayoutDisk() {
      final disk = List<String>.of(Appdata.defaultSettingsValues);
      disk[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
      return disk;
    }

    test('磁盘已是当前布局（跳过设置迁移、无备份）时，v1 journal 仍被转换并恢复',
        () async {
      final disk = currentLayoutDisk()
        ..[settingsPromptTemplatesSlot] = _legacyNewValues[132]!
        ..[settingsPromptTagsLongTermSlot] = _legacyNewValues[136]!
        ..[settingsPromptTemplatesInitializedSlot] = _legacyNewValues[137]!
        ..[settingsPromptDefaultsMigrationSlot] = _legacyNewValues[180]!;
      await _writeDiskArray(_appSettingsPath(), disk);
      await _seedPending(_appSettingsPath(), _legacyRecord());

      final prefs = await SharedPreferences.getInstance();
      final data = Appdata();
      await data.readSettings(prefs);

      // 设置迁移没有被执行：当前布局盘不盖章、不写备份。
      expect(File(_appLegacyBackupPath()).existsSync(), isFalse,
          reason: '当前布局盘跳过设置迁移 → 不得产生迁移备份');
      expect(File(_appTransitionBackupPath()).existsSync(), isFalse,
          reason: '当前布局盘不是 a1 过渡盘 → 不得产生 from-a1 备份');
      // journal 仍然被独立转换（每次启动执行，与设置迁移解耦）。转换的日志是
      // 最直接证据；记录此时已被随后的恢复清理，不能再从盘上读 format。
      expect(
          LogManager.logs.any((log) =>
              log.title == 'SettingsCommit' &&
              log.content.contains('提交记录已升级为新布局')),
          isTrue,
          reason: '设置迁移被跳过时 journal 转换也必须执行');
      // 转换后按新家族正常恢复：prepared → 旧槽。
      expect(File(_appPendingPath()).existsSync(), isFalse,
          reason: '恢复成功后记录必须清理');
      final recovered = _readDiskArray(_appSettingsPath());
      expect(recovered[settingsPromptTemplatesSlot], _legacyOldValues[132]);
      expect(recovered[settingsPromptTagsLongTermSlot], _legacyOldValues[136]);
      expect(recovered[settingsPromptTemplatesInitializedSlot],
          _legacyOldValues[137]);
      expect(recovered[settingsPromptDefaultsMigrationSlot],
          _legacyOldValues[180]);
      expect(recovered[kSettingsLayoutVersionSlot],
          kCurrentSettingsLayoutVersion,
          reason: '版本章在 journal 转换 + 恢复后保持不变');
      // 旧索引槽仍是默认值（混排只有一次映射，绝不二次写旧索引）。
      // 读盘路径会给 live 数组做**归一化**（132 = JM 重组调度策略，默认 `'{}'`
      // 归一化后是显式的 smart/3/256），所以这里比的是「读盘后的规范化默认值」，
      // 而不是 `Appdata.defaultSettingsValues[132]` 这个原始哨兵。
      final defaults = Appdata.defaultSettingsValues;
      expect(recovered[132], normalizeJmRecombineSchedulePolicy(defaults[132]));
      expect(recovered[136], defaults[136]);
      expect(recovered[137], defaults[137]);

      expect(data.settingsReady, isTrue,
          reason: '转换 + 恢复成功后 readiness 必须为 true');
      expect(data.settingsReadinessError, isNull);
      expect(data.settings[settingsPromptTemplatesSlot], _legacyOldValues[132],
          reason: '冷读必须采纳恢复后的标签值');
    });

    test('设置已写成功、journal 转换失败（崩溃窗口）→ 下次启动仍转换成功并恢复',
        () async {
      final disk = currentLayoutDisk()
        ..[settingsPromptTemplatesSlot] = _legacyNewValues[132]!
        ..[settingsPromptTagsLongTermSlot] = _legacyNewValues[136]!
        ..[settingsPromptTemplatesInitializedSlot] = _legacyNewValues[137]!
        ..[settingsPromptDefaultsMigrationSlot] = _legacyNewValues[180]!;
      await _writeDiskArray(_appSettingsPath(), disk);
      await _seedPending(_appSettingsPath(), _legacyRecord());

      // 崩溃窗口注入：让转换的 tmp 写盘真实失败（在 pending.json.tmp 占一个目录）。
      // 等价于「settings 已原子写成功 / 布局迁移已完成，journal 转换写盘中被杀」。
      final tmpPath = '${_appPendingPath()}.tmp';
      await Directory(tmpPath).create(recursive: true);

      final settingsBefore = _snapshot(_appSettingsPath());
      final pendingBefore = _snapshot(_appPendingPath());
      final prefs = await SharedPreferences.getInstance();
      final data = Appdata();
      await data.readSettings(prefs);

      // 失败语义：永久阻断 + readiness false；冷读本身仍能返回（不把坏 journal
      // 升级成整个冷读不可恢复）。
      expect(data.settingsReady, isFalse,
          reason: 'journal 转换失败必须让 readiness 为 false');
      expect(data.settingsReadinessError, isA<SettingsCommitException>());
      expect(
          (data.settingsReadinessError as SettingsCommitException).retryable,
          isFalse,
          reason: 'journal 布局升级失败是永久阻断');
      // 盘面现场：settings 未被写、v1 记录保留、tmp 故障现场保留。
      _expectSnapshotUnchanged(settingsBefore, _appSettingsPath(),
          reason: '转换失败时不得写 settings');
      _expectSnapshotUnchanged(pendingBefore, _appPendingPath(),
          reason: '转换失败时必须保留 v1 记录');
      expect(Directory(tmpPath).existsSync(), isTrue,
          reason: '转换失败必须保留 tmp 现场');
      expect(_decodePending(_appSettingsPath())['format'], 1);

      // ── 模拟重启：修复 tmp 故障、清空内存状态，再来一次冷启动 ──────────
      await Directory(tmpPath).delete(recursive: true);
      SettingsCommitCoordinator.debugResetAllPathState();
      final prefs2 = await SharedPreferences.getInstance();
      final restarted = Appdata();
      await restarted.readSettings(prefs2);

      expect(restarted.settingsReady, isTrue,
          reason: '重启后转换 + 恢复必须成功（不再走恢复失败路径）');
      expect(restarted.settingsReadinessError, isNull);
      expect(File(_appPendingPath()).existsSync(), isFalse,
          reason: '第二次启动成功后记录清理');
      final recovered = _readDiskArray(_appSettingsPath());
      expect(recovered[settingsPromptTemplatesSlot], _legacyOldValues[132]);
      expect(recovered[settingsPromptTemplatesInitializedSlot],
          _legacyOldValues[137]);
      expect(recovered[settingsPromptDefaultsMigrationSlot],
          _legacyOldValues[180]);
      expect(recovered[kSettingsLayoutVersionSlot],
          kCurrentSettingsLayoutVersion);

      // 第三次"启动"：没有 journal 后，转换步骤必须是无害 no-op。
      SettingsCommitCoordinator.debugResetAllPathState();
      final third = Appdata();
      await third.readSettings(prefs2);
      expect(third.settingsReady, isTrue,
          reason: '无 journal 的启动不得因转换步骤失败');
      expect(File(_appPendingPath()).existsSync(), isFalse);
    });
  });
}