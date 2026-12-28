/// 18 计划阶段一第四批：**阻断门**测试（步骤 1.4 / M5）。
///
/// 迁移判读阻断后，必须保证全 App 任何设置入口都不能再写盘，并且
/// `settingsReady` 真正为 false。本文件覆盖：
/// 1. `readSettings` 命中布局阻断时，把异常落到协调器 `state.blocked`
///    （永久、`retryable == false`），随后 `readEssentialData` 的 catch 显式置
///    `settingsReadinessError`；
/// 2. 六个写/读入口（`updateSettings` / `commitPatch` / `commitCapturedSnapshot` /
///    `commitPromptTagPatch` / `readAuthoritativeSettings` / `recoverPending`）
///    调用均抛永久阻断异常，且 settings 文件字节与 mtime、prefs 镜像、
///    `pending.json` 全部不变（逐个入口后都检查，不是只查一次）；
/// 3. `_updateSettings` 的阻断检查在补齐（`_ensureCurrentSettingsLength`）与
///    快照捕获之前，且同步置 `settingsReadinessError`；
/// 4. `recoverPending` 的永久阻断守卫：永久阻断即使盘上有可恢复的 pending 记录
///    也拒绝；可恢复的 journal 阻断（`retryable == true`）仍允许显式重试成功。
///
/// ## 为什么用真实磁盘 + 真实 `Appdata.readSettings`
///
/// 阻断门的价值在**跨入口**：迁移模块自身的阻断结果已有单测，但如果
/// `readSettings` 只抛异常、不把阻断态落进协调器，其它入口仍会写盘。这里用
/// 「227 + 未知版本章」的阻断盘走真实冷读（阶段二起 `'1'` 是当前章、`'a1'` 是
/// 待升级的历史章，都不再是阻断分支；未知章才是 §6.2 表第 8 行的阻断态），
/// 证明阻断态真的落到了协调器，并且六个入口在同一进程里全部受控。断言
/// 「不写盘」一律直接读文件字节与 mtime，不用内存状态推断。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _pendingRelPath = 'settings_commit/pending.json';

String _settingsPath() => '${App.dataPath}/settings';

String _pendingPath() => '${App.dataPath}/$_pendingRelPath';

List<String> _defaults() => List<String>.of(Appdata.defaultSettingsValues);

Future<void> _writeDiskArray(List<String> values) async {
  await File(_settingsPath()).parent.create(recursive: true);
  await File(_settingsPath()).writeAsString(jsonEncode(values), flush: true);
}

List<String> _readDiskArray() {
  final raw = File(_settingsPath()).readAsStringSync();
  final decoded = jsonDecode(raw);
  expect(decoded, isA<List<dynamic>>(), reason: '磁盘设置必须仍是 JSON 数组');
  return (decoded as List<dynamic>).cast<String>();
}

Future<void> _setMirror(SharedPreferences prefs, List<String> values) async {
  expect(await prefs.setStringList('settings', values), isTrue,
      reason: 'InMemory prefs 镜像写入不应失败');
}

/// 在 `settings_commit/pending.json` 放一条**合法、可恢复**的 prepared 记录。
///
/// 用途：证明永久阻断不会「顺手」恢复或删除 journal；而可恢复阻断的测试则
/// 用真实协议生成记录（见最后一个用例），不依赖手工夹具的格式假设。
Future<void> _seedRecoverablePendingRecord() async {
  final file = File(_pendingPath());
  await file.parent.create(recursive: true);
  await file.writeAsString(
    jsonEncode(<String, dynamic>{
      'format': 1,
      'opId': 'layout-block-test-op',
      'phase': 'prepared',
      'oldSlots': <String, String>{'132': 'old-prompt'},
      'newSlots': <String, String>{'132': 'new-prompt'},
      'digest': 'sha256:test',
      'createdAt': '2026-11-28T00:00:00.000Z',
    }),
    flush: true,
  );
}

/// 磁盘文件状态快照：阻断用例用它证明「一个字节都没写」。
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
  return _FileSnapshot(true, file.readAsBytesSync(), file.lastModifiedSync());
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

bool _hasErrorLog(String title) => LogManager.logs.any(
      (log) => log.title == title && log.level == LogLevel.error,
    );

/// 真实 IO + 可编排故障：用于构造「可恢复的 journal 阻断」。
///
/// 只模拟两类真实可复现的 IO 失败：
/// * 写 settings 的同目录 rename 失败（commit 失败）；
/// * 删除 pending.json 失败（回滚未完成 → 协调器进入可重试阻断）。
/// 其余调用全部转给真实 IO，避免内存 fake 把被测的 rename / flush 语义换掉。
class _FaultyFileOps implements SettingsCommitFileOps {
  _FaultyFileOps();

  final _real = const IoSettingsCommitFileOps();

  bool failSettingsReplace = false;
  bool failPendingDelete = false;

  @override
  Future<bool> exists(String path) => _real.exists(path);

  @override
  Future<String?> readString(String path) => _real.readString(path);

  @override
  Future<void> writeString(String path, String content) =>
      _real.writeString(path, content);

  @override
  Future<void> replaceFile({required String from, required String to}) async {
    if (failSettingsReplace && to.endsWith('settings')) {
      throw FileSystemException('injected settings replace failure', to);
    }
    await _real.replaceFile(from: from, to: to);
  }

  @override
  Future<void> delete(String path) async {
    if (failPendingDelete && path.endsWith('pending.json')) {
      throw FileSystemException('injected pending delete failure', path);
    }
    await _real.delete(path);
  }

  @override
  Future<void> ensureDirectory(String path) => _real.ensureDirectory(path);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String settingsPath;
  late String pendingPath;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_layout_blocked_gate_');
    // `App.dataPath` / `App.cachePath` 是 late final，一个 isolate 只能初始化
    // 一次；数据与缓存都指到本次临时根，绝不碰真实用户目录。
    await App.init(
      dataPathOverride: '${root.path}/data',
      cachePathOverride: '${root.path}/cache',
    );
    settingsPath = _settingsPath();
    pendingPath = _pendingPath();
  });

  setUp(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LogManager.clear();
    for (final path in <String>[
      settingsPath,
      '$settingsPath.tmp',
      pendingPath,
      '$pendingPath.tmp',
    ]) {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    }
    final pendingDir = Directory('${App.dataPath}/settings_commit');
    if (pendingDir.existsSync()) {
      for (final entity in pendingDir.listSync(recursive: true)) {
        if (entity is File) entity.deleteSync();
      }
    }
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
  // 1. 阻断盘 → 六个入口全部受控、零写盘、readiness 为 false
  // ══════════════════════════════════════════════════════════════════════

  test('阻断盘：readEssentialData 置 readiness，六入口全部抛永久阻断且零写盘', () async {
    // 阶段二收尾：`'1'` 已是当前章、`'a1'` 是待升级历史章，二者都不是阻断；
    // 用未知版本章构造 §6.2 表第 8 行的阻断盘（值已在新布局，但章节无法证明）。
    final blockedDisk = _defaults()
      ..[0] = 'layout-block-sentinel'
      ..[kSettingsLayoutVersionSlot] = 'zzz-future-layout';
    await _writeDiskArray(blockedDisk);
    await _seedRecoverablePendingRecord();

    final prefs = await SharedPreferences.getInstance();
    await _setMirror(prefs, blockedDisk);

    final data = Appdata();
    final settingsBefore = _snapshot(settingsPath);
    final pendingBefore = _snapshot(pendingPath);
    final mirrorBefore = List<String>.of(prefs.getStringList('settings')!);

    // ── 冷读：迁移阻断必须立即抛出，并被 readEssentialData 的 catch 接住 ──
    final ready = await data.readEssentialData();
    expect(ready, isFalse, reason: '冷读失败必须返回 false');
    expect(data.settingsReady, isFalse,
        reason: 'readEssentialData 吞掉异常后必须显式置 settingsReadinessError');
    final readiness = data.settingsReadinessError;
    expect(readiness, isA<SettingsCommitException>(),
        reason: 'readiness 错误必须保留原始阻断异常');
    final readinessException = readiness as SettingsCommitException;
    expect(readinessException.retryable, isFalse, reason: '布局阻断必须是永久阻断');
    expect(readinessException.toString(), contains('未知值'),
        reason: '错误信息必须含布局阻断原因');
    expect(_hasErrorLog('Appdata.readSettings'), isTrue,
        reason: '阻断必须留 error 日志（计划步骤 1.4）');

    // 阻断态必须真的落在协调器里（不另造标志），且就是 readSettings 抛出的
    // 同一个异常实例——证明「先 blockForLayoutMigration 再抛」的先后关系。
    final coordinatorBlock = data.settingsCommit.recoveryError;
    expect(coordinatorBlock, isNotNull,
        reason: 'readSettings 抛错前必须调用 blockForLayoutMigration');
    expect(identical(readinessException, coordinatorBlock), isTrue,
        reason: '协调器阻断态必须与抛出的异常是同一实例');
    expect(coordinatorBlock!.retryable, isFalse);

    // ── 六个入口：逐个断言抛阻断 + 文件/prefs 零变化 ──────────────────────
    Future<void> expectBlocked<T>(Future<T> future, String entry) async {
      await expectLater(
        future,
        throwsA(
          isA<SettingsCommitException>()
              .having((e) => e.retryable, '$entry.retryable', isFalse),
        ),
        reason: '$entry 必须被阻断门拦截',
      );
      _expectSnapshotUnchanged(settingsBefore, settingsPath,
          reason: '$entry 不得写 settings');
      _expectSnapshotUnchanged(pendingBefore, pendingPath,
          reason: '$entry 不得写 / 删 pending.json');
      expect(prefs.getStringList('settings'), mirrorBefore,
          reason: '$entry 不得改 prefs 镜像');
    }

    await expectBlocked(data.updateSettings(), 'updateSettings');
    await expectBlocked(
      data.settingsCommit.commitPatch(
        <int, String>{1: 'vd'},
        reason: 'blocked-gate-test',
      ),
      'commitPatch',
    );
    await expectBlocked(
      data.settingsCommit.commitCapturedSnapshot(
        <int, String>{1: 'vd'},
        reason: 'blocked-gate-test',
      ),
      'commitCapturedSnapshot',
    );
    await expectBlocked(
      data.settingsCommit.commitPromptTagPatch(
        <int, String>{settingsPromptTemplatesSlot: 'blocked'},
        reason: 'blocked-gate-test',
      ),
      'commitPromptTagPatch',
    );
    await expectBlocked(
      data.settingsCommit.readAuthoritativeSettings(),
      'readAuthoritativeSettings',
    );
    await expectBlocked(
      data.settingsCommit.recoverPending(),
      'recoverPending',
    );

    // 阻断时 readSettings 已立即抛出：live 不得被赋值成迁移结果。
    expect(data.settings[kSettingsLayoutVersionSlot], '',
        reason: '阻断不得盖章、不得改 live');
    // 盘上仍是原始阻断盘（字节级证明）。
    expect(_readDiskArray(), blockedDisk, reason: '阻断盘必须原样保留');
  });

  // ══════════════════════════════════════════════════════════════════════
  // 2. `_updateSettings` 首行检查：早于补齐、早于快照捕获、同步置 readiness
  // ══════════════════════════════════════════════════════════════════════

  test('_updateSettings 首行阻断：不补齐短数组、不写盘，且同步置 settingsReadinessError', () async {
    final data = Appdata();
    // 故意用一个短数组：若阻断检查晚于 `_ensureCurrentSettingsLength`，它会被
    // 补齐到 227 项——这就是本用例证明「首行」的直接证据。
    data.settings = <String>['1', 'dd'];
    data.settingsCommit.blockForLayoutMigration(
      SettingsCommitException('布局阻断（首行检查测试）', retryable: false),
    );
    final before = _snapshot(settingsPath);

    await expectLater(
      data.updateSettings(),
      throwsA(
        isA<SettingsCommitException>()
            .having((e) => e.retryable, 'retryable', isFalse)
            .having((e) => e.message, 'message', contains('布局阻断（首行检查测试）')),
      ),
      reason: '非可重试阻断必须从 `_updateSettings` 首行抛出',
    );

    expect(data.settings, hasLength(2),
        reason: '阻断必须早于 _ensureCurrentSettingsLength（否则会被补齐到 227 项）');
    expect(data.settingsReady, isFalse,
        reason: '_updateSettings 必须显式置 settingsReadinessError');
    expect(data.settingsReadinessError, isNotNull);
    _expectSnapshotUnchanged(before, settingsPath, reason: '首行阻断不得产生任何写盘');
  });

  test('blockForLayoutMigration：即使误传可重试异常，落地后也必须是永久阻断', () {
    final data = Appdata();
    data.settingsCommit.blockForLayoutMigration(
      SettingsCommitException('布局损坏（未显式指定 retryable）'),
    );

    final blocked = data.settingsCommit.recoveryError;
    expect(blocked, isNotNull);
    expect(blocked!.retryable, isFalse, reason: '布局阻断的永久性不能依赖调用方正确传参');
    expect(blocked.message, contains('布局损坏'));
  });

  // ══════════════════════════════════════════════════════════════════════
  // 3. `recoverPending`：永久守卫 vs 可恢复重试
  // ══════════════════════════════════════════════════════════════════════

  test('recoverPending 永久守卫：盘上有合法 pending 记录也拒绝恢复、不删除记录', () async {
    await _writeDiskArray(_defaults());
    await _seedRecoverablePendingRecord();
    final data = Appdata();
    data.settingsCommit.blockForLayoutMigration(
      SettingsCommitException('布局阻断（recoverPending 守卫测试）', retryable: false),
    );
    final pendingBefore = _snapshot(pendingPath);

    await expectLater(
      data.settingsCommit.recoverPending(),
      throwsA(
        isA<SettingsCommitException>()
            .having((e) => e.retryable, 'retryable', isFalse),
      ),
      reason: '永久阻断必须拒绝 recoverPending，即使 journal 本身可恢复',
    );
    _expectSnapshotUnchanged(pendingBefore, pendingPath,
        reason: '永久阻断不得删除 pending.json');
    expect(data.settingsCommit.recoveryError, isNotNull,
        reason: '拒绝恢复后阻断态必须保持');
  });

  test('可恢复 journal 阻断仍允许 recoverPending 显式重试并清除阻断', () async {
    final dir = Directory('${root.path}/recoverable')
      ..createSync(recursive: true);
    final recoverableSettingsPath = '${dir.path}/settings';
    final defaults = _defaults();
    await File(recoverableSettingsPath)
        .writeAsString(jsonEncode(defaults), flush: true);
    final live = List<String>.of(defaults);
    final ops = _FaultyFileOps()
      ..failSettingsReplace = true
      ..failPendingDelete = true;
    final coordinator = SettingsCommitCoordinator(
      settingsPath: () => recoverableSettingsPath,
      readLiveSettings: () => live,
      defaultsProvider: () => defaults,
      fileOps: ops,
    );

    Object? thrown;
    try {
      await coordinator.commitPromptTagPatch(
        <int, String>{settingsPromptTemplatesSlot: 'blocked'},
        reason: 'blocked-gate-recoverable-test',
      );
    } catch (error) {
      thrown = error;
    }
    expect(thrown, isA<SettingsCommitException>(),
        reason: '写盘失败 + 回滚未完成必须抛出协调器异常');
    final recoverable = coordinator.recoveryError;
    expect(recoverable, isNotNull);
    expect(recoverable!.retryable, isTrue,
        reason: 'journal 恢复失败属于可重试阻断，不能误标成永久');

    // 故障解除后显式恢复：可恢复阻断必须被允许（否则用户永远无法重试）。
    ops
      ..failSettingsReplace = false
      ..failPendingDelete = false;
    await coordinator.recoverPending();
    expect(coordinator.recoveryError, isNull, reason: '恢复成功后必须清除阻断态');
    expect(
      File('${dir.path}/settings_commit/pending.json').existsSync(),
      isFalse,
      reason: '恢复成功必须清理 pending.json',
    );
  });
}
