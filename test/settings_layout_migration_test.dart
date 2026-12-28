/// 18 计划阶段二（收尾）+ 57 计划（227 → 231）：`settings_layout_migration.dart`
/// （判读 / 备份 / 真映射 / 阻断 / 幂等 / 阶段一过渡盘升级 / 旧最终盘升级）的
/// 单元测试。
///
/// ## 覆盖范围（18 计划 §6.2 判读表全分支 + §6.8 备份契约 + 57 计划 §7 B / §8 A2）
///
/// * 表第 1/2 行：全新安装、空盘、镜像为源（旧布局 / `232+'3'` / `231+'2'` / `227+'1'` /
///   `227+'a1'`）；
/// * 表第 3 行：JSON 损坏 / 顶层非 List / 元素非字符串 → 阻断留证、不回退镜像；
/// * 表第 4/5 行：旧布局 95 / 177 / 179 / 181 / 185 与 186 盘 → **真映射**重排
///   为 231 + `'2'`；
/// * 表 `227+'a1'` 行：阶段一恒等过渡盘 → 真映射重排 + `'2'` + from-a1 备份；
/// * 表 `227+'1'` 行：18 计划旧最终盘 → 复制 0..225 + 盖 `'2'` + 227..230 默认 +
///   from-227 备份（57 计划新增）；
/// * 表 `231+'2'` 行：幂等跳过 / 镜像为源原样写盘；
/// * 表第 7/8/9 行：空章 / 未知章 / 187..226、228..230、>233 → 阻断留证。
///
/// ## 测试策略：为什么用真实文件
///
/// 迁移要解决的是「磁盘上已有的旧布局数据怎么安全变成 233 项」，风险最高的
/// 一层正是真实 IO（rename / flush / 备份读回）。任何内存 fake 都会把这一层
/// 换成永远成功的实现，等于不测。所以：
/// * settings、备份文件都放 `Directory.systemTemp` 下的**真实文件**；
/// * 故障注入只包 [SettingsCommitFileOps] 一层（真实 IO + 指定路径抛异常），
///   与 `settings_commit_coordinator_test.dart` 同一做法；Windows 上「只读
///   目录」属性并不阻止创建文件，所以「备份目录不可写」用真实 IO 包装层在
///   备份 tmp 写入点抛 `FileSystemException` 模拟，而不是 chmod；
/// * prefs 用 `SharedPreferences.setMockInitialValues` 的 InMemory store，
///   每个用例前 `resetStatic` 重建，避免跨用例串值。
///
/// ## 断言原则（对齐计划 A2/S5）
///
/// 迁移类用例一律**直接读磁盘文件并 jsonDecode** 断言，不能只看返回的内存
/// 数组；阻断类用例同时断言 settings 的字节与 mtime 不变、无备份、prefs 镜像
/// 不变——「不写盘」必须能被证明，而不是推断。
///
/// ## 旧布局夹具为什么从「当前默认数组反推」
///
/// 阶段二步骤 2.2 已把默认值按 90 条真映射搬到新位置，所以旧布局默认值 =
/// 新默认值按 [kOldToNewSettingsSlot] 回填。用反推而不是硬编码 185 行，保证
/// 映射改一次夹具自动跟着变；映射本身的 90/90 覆盖 / 无重复 / 无越界由
/// `settings_layout_map_test.dart` 单独校验（这里的期望值不复制第二份映射真相）。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/settings_layout_migration.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 57 计划：旧布局（≤185 / 186）→ `'2'` 的备份文件名（18 计划 §6.8 第 2 行）。
const String _legacyBackupFileName = 'settings.pre-layout-v2.bak';

/// 57 计划：阶段一过渡盘 `227+'a1'` → `'2'` 的备份文件名。
const String _transitionBackupFileName = 'settings.pre-layout-v2.from-a1.bak';

/// 57 计划：18 计划旧最终盘 `227+'1'` → `'2'` 的备份文件名。
const String _previousFinalBackupFileName =
    'settings.pre-layout-v2.from-227.bak';

/// 101 计划：57 计划上一轮当前盘 `231+'2'` → `232+'3'` 的备份文件名。
const String _v2BackupFileName = 'settings.pre-layout-v3.from-231.bak';

/// 迁移前旧重排区上界：旧索引 0..184 都可能出现在历史盘里（95 起才是重排区）。
const int _legacyMappedStart = 95;
const int _legacyMappedEnd = 185;

/// 旧布局抽样标记：前缀 6 个 + 重排区 11 个。
///
/// 选这些槽是因为它们覆盖导入边界（0/13/22/63/90/94）与真映射里**语义关键**
/// 的行：95/100（唯二原位与端口）、116（阅读宽度）、120（AI Tab）、132（提示词
/// 模板 → 180）、141（AI 消息索引 → 185；阶段一 186 分支修复的哨兵）、171（漫画
/// 源派生 → 221）、181..184（封面动效 → 200..203）。单看长度无法证明「值真的
/// 按表搬到位」。
const Map<int, String> _fixtureMarkers = <int, String>{
  0: 'marker-0',
  13: 'marker-13',
  22: 'marker-22',
  63: 'marker-63',
  90: 'marker-90',
  94: 'marker-94',
  95: 'marker-95',
  100: 'marker-100',
  116: 'marker-116',
  120: 'marker-120',
  132: 'marker-132',
  141: 'marker-141',
  171: 'marker-171',
  181: 'marker-181',
  182: 'marker-182',
  183: 'marker-183',
  184: 'marker-184',
};

String _settingsPath(Directory dir) => '${dir.path}/settings';
String _legacyBackupPath(Directory dir) => '${dir.path}/$_legacyBackupFileName';
String _transitionBackupPath(Directory dir) =>
    '${dir.path}/$_transitionBackupFileName';
String _previousFinalBackupPath(Directory dir) =>
    '${dir.path}/$_previousFinalBackupFileName';
String _v2BackupPath(Directory dir) => '${dir.path}/$_v2BackupFileName';
String _settingsTmpPath(Directory dir) => '${_settingsPath(dir)}.tmp';

List<String> _defaults() => List<String>.of(Appdata.defaultSettingsValues);

/// 旧布局 185 项默认值：由当前新布局默认数组按映射**反推**。
List<String> _legacyDefaults() {
  final defaults = _defaults();
  final legacy = List<String>.filled(kSettingsLegacyLayoutLength, '');
  for (var i = 0; i < kSettingsLayoutPrefixLength; i++) {
    legacy[i] = defaults[i];
  }
  for (var oldIndex = kSettingsLayoutPrefixLength;
      oldIndex < kSettingsLegacyLayoutLength;
      oldIndex++) {
    legacy[oldIndex] =
        defaults[kOldToNewSettingsSlot[oldIndex - kSettingsLayoutPrefixLength]];
  }
  return legacy;
}

/// 构造指定历史长度的**旧布局**数组（旧布局语义值 + 抽样标记）。
List<String> _legacyFixture(int length) {
  expect(length, inInclusiveRange(1, _legacyMappedEnd),
      reason: '只用于构造 ≤185 的历史旧盘夹具；186 用 _guideFixture');
  final values = List<String>.of(_legacyDefaults().take(length));
  _fixtureMarkers.forEach((index, marker) {
    if (index < length) values[index] = marker;
  });
  return values;
}

/// 186 盘夹具：旧布局 185 项 + 旧索引 185 的引导完成标记（任意值）。
List<String> _guideFixture(String marker) {
  final values = _legacyFixture(_legacyMappedEnd);
  values.add(marker);
  return values;
}

/// **阶段一恒等过渡盘**夹具（227 项 + 226 = `'a1'`）。
///
/// 阶段一的布局 = 旧布局 185 项值仍在旧索引 + 185..225 的 41 个新增预留位
/// （全 `''`）+ 223 的引导标记（若 186 盘迁过）+ 版本章 `'a1'`。
List<String> _transitionFixture({String guideMarker = ''}) {
  final values = List<String>.of(_legacyDefaults());
  // 填到版本槽 226（不含）后追加章：185 + 41 + 1 = 227 项。
  values.addAll(List<String>.filled(
    kSettingsLayoutVersionSlot - kSettingsLegacyLayoutLength,
    '',
  ));
  values[kSettingsGuideCompletionSlot] = guideMarker;
  values.add(kSettingsLayoutVersionIdentity);
  expect(values, hasLength(kSettingsLayoutPreviousSlotCount));
  return values;
}

/// **18 计划旧最终布局**夹具（227 项 + 226 = `'1'`，值已在新索引位置）。
///
/// 57 计划新增：现网用户盘就是这种形状——90 条真映射已落位，只缺 4 个扩展槽
/// （227..232）。构造方式 = 当前 233 默认数组的前 227 项 + 旧章 `'1'`。
List<String> _previousFinalFixture() {
  final values = _defaults().take(kSettingsLayoutPreviousSlotCount).toList();
  values[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionV1;
  return values;
}

/// 233 项当前 / 指定章节数组夹具（默认值 + 指定版本章）。
List<String> _currentFixture(String version) {
  final values = _defaults();
  values[kSettingsLayoutVersionSlot] = version;
  return values;
}

Future<void> _writeDiskRaw(Directory dir, String content) =>
    File(_settingsPath(dir)).writeAsString(content, flush: true);

Future<void> _writeDiskArray(Directory dir, List<String> values) =>
    _writeDiskRaw(dir, jsonEncode(values));

List<String> _readDiskArray(Directory dir) {
  final raw = File(_settingsPath(dir)).readAsStringSync();
  final decoded = jsonDecode(raw);
  expect(decoded, isA<List<dynamic>>(), reason: '磁盘设置必须仍是 JSON 数组');
  return (decoded as List<dynamic>).cast<String>();
}

bool _diskExists(Directory dir) => File(_settingsPath(dir)).existsSync();

bool _backupExists(Directory dir, String fileName) =>
    File('${dir.path}/$fileName').existsSync();

List<String> _readBackupArray(Directory dir, String fileName) {
  final raw = File('${dir.path}/$fileName').readAsStringSync();
  return (jsonDecode(raw) as List<dynamic>).cast<String>();
}

List<String>? _readMirror(SharedPreferences prefs) =>
    prefs.getStringList('settings');

Future<void> _setMirror(SharedPreferences prefs, List<String> values) async {
  final ok = await prefs.setStringList('settings', values);
  expect(ok, isTrue, reason: 'InMemory prefs 镜像写入不应失败');
}

Future<SettingsLayoutPreparation> _prepare(
  Directory dir,
  SharedPreferences prefs, {
  List<String>? liveSettings,
  SettingsCommitFileOps fileOps = const IoSettingsCommitFileOps(),
}) {
  return prepareSettingsLayout(
    prefs,
    liveSettings: liveSettings ?? _defaults(),
    dataPathOverride: dir.path,
    fileOps: fileOps,
  );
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

/// 阻断结果的统一契约断言：
/// * 阻断码 / 原因 / migrated / diskWritten / prefsMirrorUpdated 全部按语义；
/// * 返回的 settings 是 live 副本且**未盖章**（阻断不得盖章）；
/// * 错误日志含「阻断」（计划 A4：所有阻断分支日志必须留证）；
/// * `toCommitException` 是永久阻断（retryable=false），供接线方接协调器。
///
/// [expectValidLiveEcho] 为 false 时跳过「settings 是 233 项 live 副本」断言：
/// 仅 `invalidLiveSettings` 用例需要（它故意传入非法长度，阻断结果只能原样回显）。
void _expectBlocked(
  SettingsLayoutPreparation preparation,
  SettingsLayoutBlockCode expectedCode, {
  bool expectValidLiveEcho = true,
}) {
  expect(preparation.blocked, isTrue);
  expect(preparation.blockCode, expectedCode);
  expect(preparation.migrated, isFalse);
  expect(preparation.diskWritten, isFalse);
  expect(preparation.prefsMirrorUpdated, isFalse);
  if (expectValidLiveEcho) {
    expect(preparation.settings, hasLength(kSettingsSlotCount));
    expect(preparation.settings[kSettingsLayoutVersionSlot], '',
        reason: '阻断时不得盖版本章');
  }
  expect(preparation.blockReason, isNotNull);
  final exception = preparation.toCommitException();
  expect(exception.retryable, isFalse, reason: '布局阻断必须是永久阻断，不能靠重试自愈');
  expect(
      LogManager.logs.any((log) =>
          log.title == 'SettingsLayoutMigration' &&
          log.level == LogLevel.error &&
          log.content.contains('阻断')),
      isTrue,
      reason: '阻断必须留 error 日志（计划 A4）');
}

/// 真迁移（旧布局 / 186 → `'2'`）完成后，磁盘 / 备份 / prefs 镜像的一致性断言。
///
/// 逐项覆盖 18 计划 §6.2 的取值规则 + 57 计划扩展槽：
/// * 前缀 0..94 恒等照抄（规则 ②）；
/// * 90 条真映射：源里真有的旧槽 → 落到新索引；源里没有的 → 新布局默认值
///   （规则 ③，不得用空串 / 补齐推断）；
/// * 41 个非映射槽保持默认；186 盘另把 `raw[185]` 搬到 223（§6.5）；
/// * 扩展槽 227..232 保持扩展槽默认值（旧布局里不存在这些槽）；
/// * 备份 = 迁移前数组、命名按 57 计划 B3；prefs 镜像重写为迁移后数组。
void _expectMigratedDisk({
  required Directory dir,
  required SettingsLayoutPreparation preparation,
  required List<String> source,
  required SharedPreferences prefs,
  required SettingsLayoutSource expectedSource,
  bool withGuideMarker = false,
}) {
  expect(preparation.ok, isTrue);
  expect(preparation.source, expectedSource);
  expect(preparation.migrated, isTrue);
  expect(preparation.diskWritten, isTrue);
  expect(preparation.sourceRawLength, source.length);
  expect(preparation.sourceLayoutVersion, isNull,
      reason: '源长度 ≤186，没有版本章');
  expect(preparation.backupPath, _legacyBackupPath(dir));

  final disk = _readDiskArray(dir);
  expect(disk, hasLength(kSettingsSlotCount));
  expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
  expect(disk[kSettingsLayoutVersionSlot], kSettingsLayoutVersionV4,
      reason: '108 计划起的终态章只能是 "4"（A2：迁移产物不得停留在 a1/1/2/3）');
  expect(preparation.settings, disk,
      reason: '返回数组必须与磁盘权威一致（A2：磁盘断言不能只看内存）');

  // 前缀 0..94 恒等照抄（规则 ②）。
  final prefixCount = source.length < kSettingsLayoutPrefixLength
      ? source.length
      : kSettingsLayoutPrefixLength;
  expect(disk.sublist(0, prefixCount), source.sublist(0, prefixCount),
      reason: '前缀 0..94 必须原位保留（规则 ②）');

  // 90 条真映射逐项：源里真有的 → 值落到新索引；源里没有的 → 新布局默认值。
  final defaults = _defaults();
  for (var oldIndex = kSettingsLayoutPrefixLength;
      oldIndex < kSettingsLegacyLayoutLength;
      oldIndex++) {
    final target = kOldToNewSettingsSlot[oldIndex - kSettingsLayoutPrefixLength];
    if (oldIndex < source.length) {
      expect(disk[target], source[oldIndex],
          reason: '旧 $oldIndex 必须按真映射落到新 $target');
    } else {
      expect(disk[target], defaults[target],
          reason: '旧 $oldIndex 不在包内 → 新 $target 取默认值（规则 ③）');
    }
  }

  // 41 个非映射槽（预留）保持默认值；186 盘的 223 例外单独断言。
  final mappedNewSlots = kOldToNewSettingsSlot.toSet();
  for (var slot = kSettingsLayoutPrefixLength;
      slot < kSettingsLayoutVersionSlot;
      slot++) {
    if (mappedNewSlots.contains(slot)) continue;
    if (withGuideMarker && slot == kSettingsGuideCompletionSlot) continue;
    expect(disk[slot], defaults[slot], reason: '预留槽 $slot 必须保持默认值');
  }

  // 扩展槽 227..232：旧布局与 186 盘里根本不存在，迁移后取默认值。
  for (var slot = kSettingsLayoutVersionSlot + 1;
      slot < kSettingsSlotCount;
      slot++) {
    expect(disk[slot], defaults[slot],
        reason: '扩展槽 $slot 不在旧布局源里，迁移后必须取默认值');
  }

  if (withGuideMarker) {
    // S2：`raw[185]` 的合法性归引导侧，本模块**不校验取值**（`''` 也有效）。
    expect(disk[kSettingsGuideCompletionSlot],
        source[kSettingsLegacyLayoutLength],
        reason: '186 盘 raw[185] 必须搬到 223（§6.2 / §6.5）');
  }

  // 旧位置不再保留旧值（证明是真重排，而不是阶段一的「原位保留」）。
  _fixtureMarkers.forEach((oldIndex, marker) {
    if (oldIndex < source.length) return;
    expect(disk[oldIndex], defaults[oldIndex],
        reason: '旧 $oldIndex 不在源里，该槽必须等于新布局默认值');
  });
  _fixtureMarkers.forEach((oldIndex, marker) {
    if (oldIndex < kSettingsLayoutPrefixLength || oldIndex >= source.length) {
      return;
    }
    final target = kOldToNewSettingsSlot[oldIndex - kSettingsLayoutPrefixLength];
    if (target == oldIndex) return;
    expect(disk[oldIndex], isNot(marker),
        reason: '旧位置 $oldIndex 不得残留抽样标记（应已搬到新 $target）');
  });

  // 备份内容逐项等于迁移前源数组；文件名按 57 计划 B3。
  expect(_backupExists(dir, _legacyBackupFileName), isTrue,
      reason: '真迁移必须写备份');
  expect(_readBackupArray(dir, _legacyBackupFileName), source);
  expect(_backupExists(dir, _transitionBackupFileName), isFalse);
  expect(_backupExists(dir, _previousFinalBackupFileName), isFalse,
      reason: '旧布局迁移不得写 from-227 备份');

  // 迁移成功后 prefs 镜像被重写为迁移后数组（计划 §6.7 第 1 步）。
  expect(preparation.prefsMirrorUpdated, isTrue);
  expect(_readMirror(prefs), disk);

  // 原子写不得留下 tmp（rename 成功后 tmp 已消失）。
  expect(File(_settingsTmpPath(dir)).existsSync(), isFalse,
      reason: '原子写完成后不应残留 settings.tmp');
}

/// `'a1'` 过渡盘升级的**期望数组**：前缀照抄 + 90 条真映射 + 223 保留 + 盖章。
List<String> _expectedUpgradeFromTransition(List<String> a1) {
  final expected = _defaults();
  for (var i = 0; i < kSettingsLayoutPrefixLength; i++) {
    expected[i] = a1[i];
  }
  for (var oldIndex = kSettingsLayoutPrefixLength;
      oldIndex < kSettingsLegacyLayoutLength;
      oldIndex++) {
    expected[kOldToNewSettingsSlot[oldIndex - kSettingsLayoutPrefixLength]] =
        a1[oldIndex];
  }
  expected[kSettingsGuideCompletionSlot] = a1[kSettingsGuideCompletionSlot];
  expected[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return expected;
}

/// 阶段一过渡盘升级完成后的统一断言（18 计划 §6.2 表 `'a1'` 行 / A2④ / 57 B3）。
void _expectUpgradedFromTransition({
  required Directory dir,
  required SettingsLayoutPreparation preparation,
  required List<String> sourceA1,
  required SharedPreferences prefs,
  required SettingsLayoutSource expectedSource,
}) {
  expect(preparation.ok, isTrue);
  expect(preparation.source, expectedSource);
  expect(preparation.migrated, isTrue);
  expect(preparation.diskWritten, isTrue);
  expect(preparation.sourceRawLength, kSettingsLayoutPreviousSlotCount);
  expect(preparation.sourceLayoutVersion, kSettingsLayoutVersionIdentity,
      reason: '源章必须是阶段一过渡章 a1');
  expect(preparation.backupPath, _transitionBackupPath(dir));

  final disk = _readDiskArray(dir);
  expect(disk, hasLength(kSettingsSlotCount));
  expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
  expect(disk[kSettingsLayoutVersionSlot], '4');
  expect(preparation.settings, disk);

  // 核心回归（A2④ / M1）：绝不能把 a1 盘当「已是当前布局」原样跳过。
  expect(disk, isNot(sourceA1),
      reason: 'a1 过渡盘必须真的重排，不能原样保留（否则 90 个旧值整体错位）');
  // 逐项对照：前缀照抄 + 真映射 + 223 保留 + 盖章。
  expect(disk, _expectedUpgradeFromTransition(sourceA1),
      reason: 'a1 → 3 必须按 90 条真映射逐项重排');
  // 扩展槽 227..232：a1 盘里没有，升级后取默认值。
  final defaults = _defaults();
  for (var slot = kSettingsLayoutVersionSlot + 1;
      slot < kSettingsSlotCount;
      slot++) {
    expect(disk[slot], defaults[slot],
        reason: '扩展槽 $slot 不在 a1 源里，升级后必须取默认值');
  }

  // 备份内容 = 升级前 a1 数组（含 226='a1'），供人工回滚。
  expect(_backupExists(dir, _transitionBackupFileName), isTrue,
      reason: 'a1 升级必须写备份（57 计划 B3）');
  expect(_readBackupArray(dir, _transitionBackupFileName), sourceA1);
  expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  expect(_backupExists(dir, _previousFinalBackupFileName), isFalse);

  expect(preparation.prefsMirrorUpdated, isTrue);
  expect(_readMirror(prefs), disk);
  expect(File(_settingsTmpPath(dir)).existsSync(), isFalse);
}

/// `227+'1'` 旧最终盘升级的**期望数组**：0..225 原样 + 226=当前章 + 227..231 默认。
List<String> _expectedUpgradeFromPreviousFinal(List<String> previousFinal) {
  final expected = _defaults();
  for (var i = 0; i < kSettingsLayoutVersionSlot; i++) {
    expected[i] = previousFinal[i];
  }
  expected[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return expected;
}

/// 18 计划旧最终盘（227+'1'）升级完成后的统一断言（57 计划 §7 B2 / §8 A2）。
void _expectUpgradedFromPreviousFinal({
  required Directory dir,
  required SettingsLayoutPreparation preparation,
  required List<String> source,
  required SharedPreferences prefs,
  required SettingsLayoutSource expectedSource,
}) {
  expect(preparation.ok, isTrue);
  expect(preparation.source, expectedSource);
  expect(preparation.migrated, isTrue);
  expect(preparation.diskWritten, isTrue);
  expect(preparation.sourceRawLength, kSettingsLayoutPreviousSlotCount);
  expect(preparation.sourceLayoutVersion, kSettingsLayoutVersionV1,
      reason: '源章必须是 18 计划旧最终章 "1"');
  expect(preparation.backupPath, _previousFinalBackupPath(dir));

  final disk = _readDiskArray(dir);
  expect(disk, hasLength(kSettingsSlotCount));
  expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
  expect(disk[kSettingsLayoutVersionSlot], '4');
  expect(preparation.settings, disk);
  expect(disk, _expectedUpgradeFromPreviousFinal(source),
      reason: '0..225 原样复制、226 盖 "4"、227..232 取默认值');

  // 备份内容 = 升级前 227 项数组（含 226='1'），供人工回滚。
  expect(_backupExists(dir, _previousFinalBackupFileName), isTrue);
  expect(_readBackupArray(dir, _previousFinalBackupFileName), source);
  expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  expect(_backupExists(dir, _transitionBackupFileName), isFalse);

  expect(preparation.prefsMirrorUpdated, isTrue);
  expect(_readMirror(prefs), disk);
  expect(File(_settingsTmpPath(dir)).existsSync(), isFalse);
}

/// 真实 IO + 可编排故障（只在指定路径 / 阶段抛真实 IO 异常）。
///
/// 注入点与 `settings_commit_coordinator_test.dart` 相同思路：不伪造「写成功」，
/// 只让真实 IO 在指定文件上失败，从而验证迁移模块的阻断分支。两种备份名
/// （`pre-layout-v1.bak` / `pre-layout-v1.from-a1.bak`）都用同一判据匹配，
/// 所以 a1 升级分支的备份故障也能被注入。
class _InjectedFileOps implements SettingsCommitFileOps {
  _InjectedFileOps({
    this.failDiskRead = false,
    this.failBackupWrite = false,
    this.tamperBackupRead = false,
    this.failSettingsWrite = false,
  });

  final bool failDiskRead;
  final bool failBackupWrite;
  final bool tamperBackupRead;
  final bool failSettingsWrite;

  final IoSettingsCommitFileOps _real = const IoSettingsCommitFileOps();
  final List<String> writeCalls = <String>[];
  final List<String> replaceCalls = <String>[];

  /// 备份文件（含 `.bak` 与 `.bak.tmp`）的统一识别：两种命名都带 `pre-layout`。
  bool _isBackupPath(String path) => path.contains('pre-layout');

  @override
  Future<bool> exists(String path) => _real.exists(path);

  @override
  Future<String?> readString(String path) async {
    // 模拟设置文件存在但不可读（权限 / 磁盘异常）：必须阻断，不得当空盘。
    if (failDiskRead && path.endsWith('/settings')) {
      throw FileSystemException('注入：设置文件不可读', path);
    }
    // 模拟备份落盘后内容损坏（读回校验必须发现并阻断）。
    if (tamperBackupRead && _isBackupPath(path) && path.endsWith('.bak')) {
      return jsonEncode(<String>['tampered-backup']);
    }
    return _real.readString(path);
  }

  @override
  Future<void> writeString(String path, String content) async {
    writeCalls.add(path);
    if (failBackupWrite && _isBackupPath(path) && path.endsWith('.tmp')) {
      // 「备份目录不可写」：Windows 的只读目录属性不阻止创建文件，所以用
      // 真实 IO 包装层在写入点抛 FileSystemException 模拟（不是内存 fake）。
      throw FileSystemException('注入：备份目录不可写', path);
    }
    if (failSettingsWrite && path.endsWith('settings.tmp')) {
      throw FileSystemException('注入：设置目录不可写', path);
    }
    await _real.writeString(path, content);
  }

  @override
  Future<void> replaceFile({required String from, required String to}) async {
    replaceCalls.add(to);
    await _real.replaceFile(from: from, to: to);
  }

  @override
  Future<void> delete(String path) => _real.delete(path);

  @override
  Future<void> ensureDirectory(String path) => _real.ensureDirectory(path);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late SharedPreferences prefs;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pk_layout_migration_');
    LogManager.clear();
    // 每个用例重建 prefs store：SharedPreferences.getInstance 会缓存实例，
    // 只 setMockInitialValues 不 resetStatic 会让第二个用例读到第一个的数据。
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    prefs = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    SharedPreferences.resetStatic();
    await dir.delete(recursive: true);
  });

  // ══════════════════════════════════════════════════════════════════════
  // A. 全新安装 / 空盘 / 镜像为源（表第 1、2 行）
  // ══════════════════════════════════════════════════════════════════════

  test('磁盘与镜像都缺失 → 233 项内存数组 + 当前章 "4"，不提前落盘（表第 1 行）',
      () async {
    final live = _defaults();
    final prep = await _prepare(dir, prefs, liveSettings: live);

    expect(prep.ok, isTrue);
    expect(prep.source, SettingsLayoutSource.freshInstall);
    expect(prep.migrated, isFalse);
    expect(prep.diskWritten, isFalse);
    expect(prep.prefsMirrorUpdated, isFalse);
    expect(prep.backupPath, isNull);
    expect(prep.sourceRawLength, isNull);
    expect(prep.sourceLayoutVersion, isNull);

    // 内存数组 233 项 + 盖章；其余槽等于默认值（全新安装没有源值可搬）。
    expect(prep.settings, hasLength(kSettingsSlotCount));
    expect(prep.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    expect(prep.settings[kSettingsLayoutVersionSlot], '4');
    expect(prep.settings.sublist(0, kSettingsLayoutVersionSlot),
        _defaults().sublist(0, kSettingsLayoutVersionSlot));

    // 不提前落盘：磁盘不存在、无备份、镜像也不写（由 readSettings 首次回写）。
    expect(_diskExists(dir), isFalse);
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
    expect(_backupExists(dir, _transitionBackupFileName), isFalse);
    expect(_readMirror(prefs), isNull);

    // 输入契约：liveSettings 不被改写（226 仍是默认空串）。
    expect(live, _defaults(), reason: '本函数只读 liveSettings，不得就地盖章');
    expect(live[kSettingsLayoutVersionSlot], '');

    // 日志说明这是全新安装、不提前落盘（排查启动流程时能一条日志定位）。
    expect(
      LogManager.logs.any((log) =>
          log.title == 'SettingsLayoutMigration' &&
          log.content.contains('全新安装')),
      isTrue,
    );
  });

  test('磁盘 0 字节文件 + 镜像空 → 按全新安装处理，且不改写空文件（表第 1 行）', () async {
    await _writeDiskRaw(dir, '');
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    expect(prep.ok, isTrue);
    expect(prep.source, SettingsLayoutSource.freshInstall);
    expect(prep.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    // 0 字节文件属于「内容为空」，但仍保留原文件：空盘首次落盘由 readSettings
    // 负责，这里不写、不改名、不删除。
    _expectSnapshotUnchanged(before, _settingsPath(dir), reason: '空盘不得被改写');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  });

  test('磁盘 [] + 镜像空 → 按全新安装处理，不重写 [] 文件（表第 1 行）', () async {
    await _writeDiskRaw(dir, '[]');
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    expect(prep.ok, isTrue);
    expect(prep.source, SettingsLayoutSource.freshInstall);
    expect(prep.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    _expectSnapshotUnchanged(before, _settingsPath(dir), reason: '空数组文件不得被改写');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  });

  test('磁盘缺失 + 镜像旧 185 项 → 以镜像为源真映射迁移并写盘恢复权威（表第 2 行）',
      () async {
    final mirrorSource = _legacyFixture(185);
    await _setMirror(prefs, mirrorSource);
    expect(_diskExists(dir), isFalse);

    final prep = await _prepare(dir, prefs);

    _expectMigratedDisk(
      dir: dir,
      preparation: prep,
      source: mirrorSource,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.prefsMirror,
    );
    // 源是镜像时备份内容必须是镜像数组（等价于迁移前数组），不能拿默认值充数。
    expect(_readBackupArray(dir, _legacyBackupFileName), mirrorSource);
  });

  test('磁盘 [] + 镜像有旧 185 项 → 以镜像为源迁移并写盘恢复权威（表第 2 行）',
      () async {
    await _writeDiskRaw(dir, '[]');
    final mirrorSource = _legacyFixture(185);
    await _setMirror(prefs, mirrorSource);

    final prep = await _prepare(dir, prefs);

    _expectMigratedDisk(
      dir: dir,
      preparation: prep,
      source: mirrorSource,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.prefsMirror,
    );
  });

  test('磁盘缺失 + 镜像 233+"4" → 原样写盘恢复磁盘权威，不迁移不备份（表 "2" 行）',
      () async {
    final mirror = _currentFixture(kCurrentSettingsLayoutVersion)
      ..[100] = 'mirror-marker';
    await _setMirror(prefs, mirror);
    expect(_diskExists(dir), isFalse);

    final prep = await _prepare(dir, prefs);

    expect(prep.ok, isTrue);
    expect(prep.source, SettingsLayoutSource.prefsMirror);
    expect(prep.migrated, isFalse);
    expect(prep.diskWritten, isTrue);
    expect(prep.sourceLayoutVersion, kCurrentSettingsLayoutVersion);
    expect(_readDiskArray(dir), mirror, reason: '镜像为源必须原样写盘恢复磁盘权威');
    expect(_readDiskArray(dir)[100], 'mirror-marker');
    // 没有布局转换，不得拿镜像当「旧数据证据」写备份（计划 §6.8）。
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
    expect(_backupExists(dir, _transitionBackupFileName), isFalse);
    // 镜像内容已是源内容，无需重写。
    expect(prep.prefsMirrorUpdated, isFalse);
    expect(_readMirror(prefs), mirror);
  });

  test('磁盘缺失 + 镜像 233+"" → 未盖章阻断，不写盘（表第 7 行镜像同判）', () async {
    final mirror = _currentFixture('');
    await _setMirror(prefs, mirror);

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.mirrorUnsealedLayout);
    expect(prep.source, SettingsLayoutSource.prefsMirror);
    expect(_diskExists(dir), isFalse);
    expect(_readMirror(prefs), mirror, reason: '阻断时镜像保持不变');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  });

  test('磁盘缺失 + 镜像 227+"a1" → 真映射升级为 "4" 并写盘恢复权威（表 "a1" 行）',
      () async {
    final mirror = _transitionFixture(guideMarker: 'guide-mirror');
    mirror[132] = 'mirror-132';
    mirror[141] = 'mirror-141';
    await _setMirror(prefs, mirror);
    expect(_diskExists(dir), isFalse);

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromTransition(
      dir: dir,
      preparation: prep,
      sourceA1: mirror,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.prefsMirror,
    );
    final disk = _readDiskArray(dir);
    expect(disk[180], 'mirror-132');
    expect(disk[185], 'mirror-141');
    expect(disk[kSettingsGuideCompletionSlot], 'guide-mirror');
  });

  // ══════════════════════════════════════════════════════════════════════
  // B. 旧布局迁移（表第 4 行：rawLen ≤ 185；历史真实长度 95/177/179/181/185）
  //
  // 这几种长度都必须走同一条「以 231 默认数组为基座、只搬包内真有的值、按真
  // 映射落位、盖 "2"」的迁移。177/179/181 是 24/052/056 号计划扩过的真实旧盘
  // 长度，不是为测试编的：只要有一条长度分支写错，升级用户就会大面积错位。
  // ══════════════════════════════════════════════════════════════════════

  for (final length in <int>[95, 177, 179, 181, 185]) {
    test('旧盘 $length 项 → 磁盘 233 + "4"，值按真映射落位、备份等于迁移前数组',
        () async {
      final source = _legacyFixture(length);
      await _writeDiskArray(dir, source);

      final prep = await _prepare(dir, prefs);

      _expectMigratedDisk(
        dir: dir,
        preparation: prep,
        source: source,
        prefs: prefs,
        expectedSource: SettingsLayoutSource.disk,
      );
      expect(_readBackupArray(dir, _legacyBackupFileName), source,
          reason: '备份必须逐项等于迁移前旧数组（计划 §6.8）');
    });
  }

  test('真映射抽样：旧 132/141/171/181..184 分别落到新 180/185/221/200..203',
      () async {
    final source = _legacyFixture(_legacyMappedEnd);
    await _writeDiskArray(dir, source);

    final prep = await _prepare(dir, prefs);

    expect(prep.migrated, isTrue);
    final disk = _readDiskArray(dir);
    // 语义关键行（不靠数字直觉）：标签族模板 / AI 消息索引 / 漫画源派生 /
    // 封面动效四槽。
    expect(disk[180], 'marker-132', reason: '旧 132（AI 提示词模板）→ 新 180');
    expect(disk[185], 'marker-141', reason: '旧 141（AI 消息索引）→ 新 185');
    expect(disk[221], 'marker-171', reason: '旧 171（漫画源派生槽）→ 新 221');
    expect(disk[200], 'marker-181', reason: '旧 181 → 新 200');
    expect(disk[201], 'marker-182', reason: '旧 182 → 新 201');
    expect(disk[202], 'marker-183', reason: '旧 183 → 新 202');
    expect(disk[203], 'marker-184', reason: '旧 184 → 新 203');
    // 旧位置不再保留旧值：132 现在是阅读器预留、141 是历史预留（均为默认 `''`）。
    final defaults = _defaults();
    expect(disk[132], defaults[132]);
    expect(disk[141], defaults[141]);
    expect(disk[171], defaults[171]);
  });

  test('极端旧盘 20 项 → 前缀缺项用默认值补齐、重排区全默认（规则 ②/③）', () async {
    final source = _legacyFixture(20);
    await _writeDiskArray(dir, source);

    final prep = await _prepare(dir, prefs);

    final disk = _readDiskArray(dir);
    expect(prep.migrated, isTrue);
    expect(disk, hasLength(kSettingsSlotCount));
    // 0..19 原位；20..94 缺项取默认值（不得把「包内没有」当成空串）。
    expect(disk.sublist(0, 20), source);
    expect(disk.sublist(20, _legacyMappedStart),
        _defaults().sublist(20, _legacyMappedStart));
    // 旧 95..184 全缺失 → 对应新槽全默认。
    final defaults = _defaults();
    for (var oldIndex = _legacyMappedStart;
        oldIndex < _legacyMappedEnd;
        oldIndex++) {
      final target = kOldToNewSettingsSlot[oldIndex - 95];
      expect(disk[target], defaults[target],
          reason: '旧 $oldIndex 不在包内 → 新 $target 取默认值');
    }
    expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
  });

  // ══════════════════════════════════════════════════════════════════════
  // C. 186 盘：旧布局 + 引导完成标记（表第 5 行 + 计划 §6.5，S2）
  //
  // 186 = 旧引导计划把完成标记追加在旧索引 185（长度 186）。新布局 185 是
  // AI 槽（旧 141 经真映射搬入），标记不能留在 185，必须搬到 223；且标记值
  // 合法性归引导侧，本模块**不校验**取值（'' 也是有效状态 = 引导未完成）。
  // ══════════════════════════════════════════════════════════════════════

  for (final marker in <String>['1', '0', '']) {
    test('186 盘 raw[185] = "$marker" → 搬到 223、新 185 承接旧 141', () async {
      final source = _guideFixture(marker);
      await _writeDiskArray(dir, source);

      final prep = await _prepare(dir, prefs);

      expect(prep.ok, isTrue);
      expect(prep.migrated, isTrue);
      expect(prep.sourceRawLength, 186);
      final disk = _readDiskArray(dir);
      expect(disk, hasLength(kSettingsSlotCount));
      expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
      expect(disk[185], 'marker-141',
          reason: '新 185 是 AI 槽（旧 141 映射值），引导标记不得双写（计划 §6.5）');
      expect(disk[223], marker,
          reason: '引导完成标记必须搬到「其他/系统」段预留位 223');
      // 其余旧 0..184 仍按真映射规则落位（186 分支不改变映射规则）。
      _fixtureMarkers.forEach((oldIndex, markerValue) {
        if (oldIndex < _legacyMappedStart) {
          expect(disk[oldIndex], markerValue,
              reason: '前缀 $oldIndex 必须原位保留');
        } else {
          final target = kOldToNewSettingsSlot[oldIndex - 95];
          expect(disk[target], markerValue,
              reason: '旧 $oldIndex 必须按真映射落到新 $target');
        }
      });
      // 备份内容 = 原始 186 数组（标记在旧位置，作为事件现场证据）。
      expect(_readBackupArray(dir, _legacyBackupFileName), source);
      expect(_readMirror(prefs), disk);
    });
  }

  test('186 盘 raw[185] 为脏值（不校验取值，S2）→ 原样搬到 223', () async {
    final source = _guideFixture('dirty-guide-marker');
    await _writeDiskArray(dir, source);

    final prep = await _prepare(dir, prefs);

    expect(prep.migrated, isTrue);
    expect(_readDiskArray(dir)[223], 'dirty-guide-marker');
    expect(_readDiskArray(dir)[185], 'marker-141');
  });

  test('旧 141 非空哨兵 → 新 185（AI 槽），不被引导标记覆盖（阶段一 186 修复回归）',
      () async {
    final source = _guideFixture('guide-done');
    source[141] = 'ai-index-user-only-sentinel';
    await _writeDiskArray(dir, source);

    final prep = await _prepare(dir, prefs);

    expect(prep.ok, isTrue);
    final disk = _readDiskArray(dir);
    expect(disk[185], 'ai-index-user-only-sentinel',
        reason: '旧 141 的哨兵值必须落到新 185，不能清空、不能被标记覆盖');
    expect(disk[223], 'guide-done');
    expect(disk[185], isNot('guide-done'));
  });

  test('kSettingsGuideCompletionSlot 固定在 223（计划 §6.5 的书面约定）', () {
    // 223 是跨计划（本计划 + 引导计划）的硬约定：若有人改常量，这里先拦下。
    expect(kSettingsGuideCompletionSlot, 223);
  });

  // ══════════════════════════════════════════════════════════════════════
  // D. 阶段一过渡盘升级（表 `227+'a1'` 行 / A2④ / 57 计划 B3）
  //
  // 这是本版**唯一**的 a1 升级路径：227 项 + 值仍在旧索引 + 章 a1 → 真映射
  // 重排 + 保留 223 + 盖章 '2' + from-a1 备份。若被当「已是当前布局」跳过，
  // 90 个旧值就会留在旧索引被新常量静默错读（M1）。
  // ══════════════════════════════════════════════════════════════════════

  test('磁盘 227+"a1" 全默认底盘 → 升级后等于当前默认数组 + "4"（未被跳过）',
      () async {
    final transition = _transitionFixture();
    await _writeDiskArray(dir, transition);
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromTransition(
      dir: dir,
      preparation: prep,
      sourceA1: transition,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.disk,
    );
    // 全默认底盘升级后应与当前默认数组逐项相等（证明映射方向与默认数组搬值一致）。
    expect(_readDiskArray(dir), _currentFixture(kCurrentSettingsLayoutVersion));
    expect(_snapshot(_settingsPath(dir)).bytes, isNot(before.bytes),
        reason: '升级必须真的写盘（字节变化）');
  });

  test('磁盘 227+"a1" + 抽样标记 → 逐项按真映射落位、旧位置不残留、223 保留',
      () async {
    final transition = _transitionFixture(guideMarker: 'guide-a1');
    _fixtureMarkers.forEach((oldIndex, marker) {
      transition[oldIndex] = marker;
    });
    await _writeDiskArray(dir, transition);

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromTransition(
      dir: dir,
      preparation: prep,
      sourceA1: transition,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.disk,
    );
    final disk = _readDiskArray(dir);
    // 任务要求的抽验 10 项（含旧 132→新 180、旧 141→新 185、旧 171→新 221、
    // 旧 181..184→新 200..203）。
    final expectations = <int, (int, String)>{
      132: (180, 'marker-132'),
      141: (185, 'marker-141'),
      171: (221, 'marker-171'),
      181: (200, 'marker-181'),
      182: (201, 'marker-182'),
      183: (202, 'marker-183'),
      184: (203, 'marker-184'),
      100: (213, 'marker-100'),
      120: (160, 'marker-120'),
      116: (127, 'marker-116'),
    };
    expectations.forEach((oldIndex, entry) {
      final (newIndex, marker) = entry;
      expect(disk[newIndex], marker,
          reason: '旧 $oldIndex 必须按真映射落到新 $newIndex');
      expect(disk[oldIndex], isNot(marker),
          reason: '旧位置 $oldIndex 不得残留（真重排的证据）');
    });
    // 前缀标记不经过映射，必须原位保留。
    expect(disk[0], 'marker-0');
    expect(disk[13], 'marker-13');
    expect(disk[94], 'marker-94');
    // 223 的引导标记保留、226 盖当前章。
    expect(disk[223], 'guide-a1');
    expect(disk[226], kCurrentSettingsLayoutVersion);
  });

  test('磁盘 227+"a1" 的 223 引导标记 → 升级后新 223 保留（不得清空）', () async {
    final transition = _transitionFixture(guideMarker: '1');
    await _writeDiskArray(dir, transition);

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromTransition(
      dir: dir,
      preparation: prep,
      sourceA1: transition,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.disk,
    );
    expect(_readDiskArray(dir)[223], '1',
        reason: '阶段一 186 盘已把引导标记搬到 223，升级必须原样带过去');
  });

  test('磁盘 227+"a1" 升级：备份写失败 → 阻断，一个字节不写、不盖章', () async {
    final transition = _transitionFixture(guideMarker: '1');
    await _writeDiskArray(dir, transition);
    final diskBefore = _snapshot(_settingsPath(dir));
    final ops = _InjectedFileOps(failBackupWrite: true);

    final prep = await _prepare(dir, prefs, fileOps: ops);

    _expectBlocked(prep, SettingsLayoutBlockCode.backupWriteFailed);
    expect(prep.backupPath, _transitionBackupPath(dir));
    expect(prep.sourceLayoutVersion, kSettingsLayoutVersionIdentity);
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: 'a1 升级备份失败必须阻断在设置写盘之前');
    expect(_backupExists(dir, _transitionBackupFileName), isFalse);
    // 备份 tmp 写入确实被尝试过：证明失败点就是备份，而不是更早的判读。
    expect(
        ops.writeCalls
            .any((path) => path.contains('pre-layout') && path.endsWith('.tmp')),
        isTrue);
    expect(File(_settingsTmpPath(dir)).existsSync(), isFalse);
    expect(ops.replaceCalls.any((path) => path.endsWith('settings')), isFalse);
  });

  test('磁盘 227+"a1" 升级：同名 from-a1 备份内容不一致 → 阻断、不覆盖首次证据',
      () async {
    final transition = _transitionFixture();
    await _writeDiskArray(dir, transition);
    final wrongBackup = List<String>.filled(kSettingsSlotCount, 'other-data');
    await File(_transitionBackupPath(dir))
        .writeAsString(jsonEncode(wrongBackup), flush: true);
    final diskBefore = _snapshot(_settingsPath(dir));
    final backupBefore = _snapshot(_transitionBackupPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.backupConflict);
    expect(prep.backupPath, _transitionBackupPath(dir));
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '备份冲突阻断不得升级写盘');
    _expectSnapshotUnchanged(backupBefore, _transitionBackupPath(dir),
        reason: '备份冲突不得覆盖已有备份');
    expect(_readDiskArray(dir)[kSettingsLayoutVersionSlot],
        kSettingsLayoutVersionIdentity,
        reason: '阻断后磁盘章节必须仍是 a1');
  });

  test('磁盘 227+"a1" 升级：settings 原子写失败 → 阻断，a1 盘保留、from-a1 备份保留',
      () async {
    final transition = _transitionFixture();
    await _writeDiskArray(dir, transition);
    final diskBefore = _snapshot(_settingsPath(dir));
    final ops = _InjectedFileOps(failSettingsWrite: true);

    final prep = await _prepare(dir, prefs, fileOps: ops);

    _expectBlocked(prep, SettingsLayoutBlockCode.settingsWriteFailed);
    expect(prep.backupPath, _transitionBackupPath(dir));
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '设置写失败必须保留旧盘（原子写的 rename 未发生）');
    expect(_backupExists(dir, _transitionBackupFileName), isTrue,
        reason: '设置写失败时备份必须保留，作为人工恢复依据');
    expect(_readBackupArray(dir, _transitionBackupFileName), transition);
    expect(_readMirror(prefs), isNull, reason: '写盘失败时不得先写 prefs 镜像');
  });

  test('磁盘 227+"a1" + 镜像有旧 185 项 → 磁盘优先，升级后镜像被重写为新布局',
      () async {
    final transition = _transitionFixture();
    await _writeDiskArray(dir, transition);
    final staleMirror = _legacyFixture(185);
    await _setMirror(prefs, staleMirror);

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromTransition(
      dir: dir,
      preparation: prep,
      sourceA1: transition,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.disk,
    );
    expect(_readMirror(prefs), _readDiskArray(dir),
        reason: '磁盘权威升级后镜像必须同步为最终布局（否则回退路径会拿到 a1）');
  });

  // ══════════════════════════════════════════════════════════════════════
  // D2. 18 计划旧最终盘升级（表 `227+'1'` 行 / 57 计划 §7 B2 / §8 A2）
  //
  // 现网用户盘 = 227 项 + `'1'`（90 条真映射已落位、只缺全部扩展槽）。
  // 本版必须把它升级为 233 + `'4'`：0..225 原样复制（**不得二次映射**）、
  // 226 盖当前章、227..231 取默认值、写 from-227 备份；绝不能当未知长度阻断。
  // ══════════════════════════════════════════════════════════════════════

  test('磁盘 227+"1" 全默认底盘 → 升级为 233+"4"，等于当前默认数组（未被跳过）',
      () async {
    final previousFinal = _previousFinalFixture();
    await _writeDiskArray(dir, previousFinal);
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromPreviousFinal(
      dir: dir,
      preparation: prep,
      source: previousFinal,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.disk,
    );
    // 全默认底盘升级后应与当前默认数组逐项相等（0..225 不变 + 章 '4'）。
    expect(_readDiskArray(dir), _currentFixture(kCurrentSettingsLayoutVersion));
    expect(_snapshot(_settingsPath(dir)).bytes, isNot(before.bytes),
        reason: '升级必须真的写盘（字节变化）');

    // 二次启动命中 233+'4'：幂等跳过、不重写、不新增 from-227 备份。
    final diskAfterFirst = _snapshot(_settingsPath(dir));
    final backupAfterFirst = _snapshot(_previousFinalBackupPath(dir));
    final second = await _prepare(dir, prefs);
    expect(second.ok, isTrue);
    expect(second.migrated, isFalse);
    expect(second.diskWritten, isFalse);
    expect(second.sourceLayoutVersion, kCurrentSettingsLayoutVersion);
    _expectSnapshotUnchanged(diskAfterFirst, _settingsPath(dir),
        reason: '升级完成后不得再次写盘');
    _expectSnapshotUnchanged(backupAfterFirst, _previousFinalBackupPath(dir),
        reason: '第二次启动不得覆盖 from-227 备份');
  });

  test('磁盘 227+"1" + 边界标记 → 0..225 逐项原样、不二次映射、227..232 取默认值',
      () async {
    final previousFinal = _previousFinalFixture();
    // 覆盖导入白名单/派生/引导/扩展边界：包括 226 边界前的 225 与 0/13/22/94。
    const markers = <int, String>{
      0: 'marker-0',
      13: 'marker-13',
      22: 'marker-22',
      108: 'marker-108',
      137: 'marker-137',
      191: 'marker-191',
      221: 'marker-221',
      223: 'marker-223',
      225: 'marker-225',
    };
    markers.forEach((slot, marker) {
      previousFinal[slot] = marker;
    });
    // 227..231 在旧最终盘里不存在；这里不放任何标记（源就是 227 项）。
    await _writeDiskArray(dir, previousFinal);

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromPreviousFinal(
      dir: dir,
      preparation: prep,
      source: previousFinal,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.disk,
    );
    final disk = _readDiskArray(dir);
    // 关键回归：值已在新索引位置，升级**不得**再走一次 90 条真映射（会二次错位）。
    markers.forEach((slot, marker) {
      expect(disk[slot], marker, reason: '旧最终盘的 $slot 必须原样保留');
    });
    expect(disk[227], '0');
    expect(disk[228], '0');
    expect(disk[229], '2000');
    expect(disk[230], '0');
    expect(disk[231], '', reason: '源仓库地址槽在旧最终盘里不存在，升级后取默认空串');
    expect(disk[180], _defaults()[180],
        reason: '新 180 是标签模板槽，旧最终盘里就是默认值（不得被旧 132 覆盖）');
  });

  test('磁盘 227+"1" + 镜像有旧 185 项 → 磁盘优先，升级后镜像被重写', () async {
    final previousFinal = _previousFinalFixture();
    await _writeDiskArray(dir, previousFinal);
    final staleMirror = _legacyFixture(185);
    await _setMirror(prefs, staleMirror);

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromPreviousFinal(
      dir: dir,
      preparation: prep,
      source: previousFinal,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.disk,
    );
    expect(_readMirror(prefs), _readDiskArray(dir),
        reason: '磁盘权威升级后镜像必须同步为当前布局');
  });

  test('磁盘缺失 + 镜像 227+"1" → 以镜像为源升级并写盘恢复权威', () async {
    final mirror = _previousFinalFixture()..[108] = 'mirror-108';
    await _setMirror(prefs, mirror);
    expect(_diskExists(dir), isFalse);

    final prep = await _prepare(dir, prefs);

    _expectUpgradedFromPreviousFinal(
      dir: dir,
      preparation: prep,
      source: mirror,
      prefs: prefs,
      expectedSource: SettingsLayoutSource.prefsMirror,
    );
    expect(_readDiskArray(dir)[108], 'mirror-108');
  });

  test('磁盘 227+"1" 升级：同名 from-227 备份内容不一致 → 阻断、不覆盖首次证据',
      () async {
    final previousFinal = _previousFinalFixture();
    await _writeDiskArray(dir, previousFinal);
    final wrongBackup = List<String>.filled(kSettingsLayoutPreviousSlotCount, 'x');
    await File(_previousFinalBackupPath(dir))
        .writeAsString(jsonEncode(wrongBackup), flush: true);
    final diskBefore = _snapshot(_settingsPath(dir));
    final backupBefore = _snapshot(_previousFinalBackupPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.backupConflict);
    expect(prep.backupPath, _previousFinalBackupPath(dir));
    expect(prep.sourceLayoutVersion, kSettingsLayoutVersionV1);
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '备份冲突阻断不得升级写盘');
    _expectSnapshotUnchanged(backupBefore, _previousFinalBackupPath(dir),
        reason: '备份冲突不得覆盖已有备份');
    expect(_readDiskArray(dir)[kSettingsLayoutVersionSlot],
        kSettingsLayoutVersionV1,
        reason: '阻断后磁盘章节必须仍是 "1"');
  });

  test('磁盘 227+"1" 升级：备份写失败 → 阻断，settings 一个字节不写', () async {
    final previousFinal = _previousFinalFixture();
    await _writeDiskArray(dir, previousFinal);
    final diskBefore = _snapshot(_settingsPath(dir));
    final ops = _InjectedFileOps(failBackupWrite: true);

    final prep = await _prepare(dir, prefs, fileOps: ops);

    _expectBlocked(prep, SettingsLayoutBlockCode.backupWriteFailed);
    expect(prep.backupPath, _previousFinalBackupPath(dir));
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '旧最终盘升级备份失败必须阻断在设置写盘之前');
    expect(_backupExists(dir, _previousFinalBackupFileName), isFalse);
  });

  test('磁盘 227+"2" / 227+"" → 阻断（长度与章必须成对判读）', () async {
    // 227 + '2'：旧长度配新章是非法组合（只可能是手工编辑）。
    await _writeDiskArray(
      dir,
      _previousFinalFixture()..[kSettingsLayoutVersionSlot] =
          kSettingsLayoutVersionV2,
    );
    final wrongChapter = await _prepare(dir, prefs);
    _expectBlocked(wrongChapter, SettingsLayoutBlockCode.diskUnknownLayoutVersion);
    expect(wrongChapter.sourceLayoutVersion, kSettingsLayoutVersionV2);

    // 227 + ''：未盖章。
    await _writeDiskArray(
      dir,
      _previousFinalFixture()..[kSettingsLayoutVersionSlot] = '',
    );
    final unsealed = await _prepare(dir, prefs);
    _expectBlocked(unsealed, SettingsLayoutBlockCode.diskUnsealedLayout);
  });

  // ══════════════════════════════════════════════════════════════════════
  // E. 幂等（表 `233+'4'` 行）
  // ══════════════════════════════════════════════════════════════════════

  test('磁盘 233+"4" → 幂等跳过：字节/mtime 不变、无备份、不重写镜像（表 "4" 行）',
      () async {
    final current = _currentFixture(kCurrentSettingsLayoutVersion)
      ..[100] = 'current-marker';
    await _writeDiskArray(dir, current);
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    expect(prep.ok, isTrue);
    expect(prep.migrated, isFalse);
    expect(prep.diskWritten, isFalse);
    expect(prep.prefsMirrorUpdated, isFalse);
    expect(prep.source, SettingsLayoutSource.disk);
    expect(prep.sourceLayoutVersion, kCurrentSettingsLayoutVersion);
    expect(prep.settings, current);
    _expectSnapshotUnchanged(before, _settingsPath(dir), reason: '幂等命中不得重写磁盘');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse,
        reason: '幂等命中不得写备份');
    expect(_backupExists(dir, _transitionBackupFileName), isFalse);
    // 未重写镜像：磁盘权威已就绪，这里不制造额外 prefs 写。
    expect(_readMirror(prefs), isNull);
  });

  test('磁盘 233+"4" 且镜像有旧 185 项 → 磁盘优先，镜像不读不写（规则 ①）',
      () async {
    final current = _currentFixture(kCurrentSettingsLayoutVersion);
    await _writeDiskArray(dir, current);
    final staleMirror = _legacyFixture(185);
    await _setMirror(prefs, staleMirror);
    final diskBefore = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    expect(prep.ok, isTrue);
    expect(prep.migrated, isFalse);
    expect(prep.diskWritten, isFalse);
    // 磁盘合法时镜像落后 → 只判读磁盘，镜像保持原样（不读不写）。
    expect(_readMirror(prefs), staleMirror, reason: '磁盘合法时镜像不得被读取或改写');
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '磁盘优先，不得因镜像而重写');
  });

  test('同一旧盘连续执行两次 → 第二次幂等无变化、无新备份', () async {
    final source = _legacyFixture(185);
    await _writeDiskArray(dir, source);

    final first = await _prepare(dir, prefs);
    expect(first.migrated, isTrue);
    final diskAfterFirst = _snapshot(_settingsPath(dir));
    final backupAfterFirst = _snapshot(_legacyBackupPath(dir));

    final second = await _prepare(dir, prefs);

    expect(second.ok, isTrue);
    expect(second.migrated, isFalse);
    expect(second.diskWritten, isFalse);
    expect(second.sourceLayoutVersion, kCurrentSettingsLayoutVersion);
    _expectSnapshotUnchanged(diskAfterFirst, _settingsPath(dir),
        reason: '第二次启动不得重写磁盘');
    _expectSnapshotUnchanged(backupAfterFirst, _legacyBackupPath(dir),
        reason: '第二次启动不得覆盖/新建备份');
  });

  test('a1 过渡盘升级后连续执行两次 → 第二次命中 "2" 幂等跳过、不新增备份',
      () async {
    final transition = _transitionFixture();
    await _writeDiskArray(dir, transition);

    final first = await _prepare(dir, prefs);
    expect(first.migrated, isTrue);
    final diskAfterFirst = _snapshot(_settingsPath(dir));
    final backupAfterFirst = _snapshot(_transitionBackupPath(dir));

    final second = await _prepare(dir, prefs);

    expect(second.ok, isTrue);
    expect(second.migrated, isFalse);
    expect(second.diskWritten, isFalse);
    expect(second.sourceLayoutVersion, kCurrentSettingsLayoutVersion);
    _expectSnapshotUnchanged(diskAfterFirst, _settingsPath(dir),
        reason: '升级完成后不得再次写盘');
    _expectSnapshotUnchanged(backupAfterFirst, _transitionBackupPath(dir),
        reason: '第二次启动不得覆盖 from-a1 备份');
  });

  test('全新安装连续执行两次 → 两次都只返回内存数组、磁盘始终不存在', () async {
    final first = await _prepare(dir, prefs);
    final second = await _prepare(dir, prefs, liveSettings: first.settings);

    expect(first.source, SettingsLayoutSource.freshInstall);
    expect(second.ok, isTrue);
    expect(second.settings, first.settings);
    expect(_diskExists(dir), isFalse);
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  });

  // ══════════════════════════════════════════════════════════════════════
  // F. 阻断：未盖章 / 未知章 / 非法长度（表第 7、8、9 行）
  //
  // 所有阻断用例统一断言：不写盘（字节 + mtime）、不盖章、无备份、日志留证。
  // ══════════════════════════════════════════════════════════════════════

  test('磁盘 233+"" → 未盖章阻断（表第 7 行）', () async {
    await _writeDiskArray(dir, _currentFixture(''));
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.diskUnsealedLayout);
    _expectSnapshotUnchanged(before, _settingsPath(dir), reason: '未盖章阻断不得写盘');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  });

  test('磁盘 233 + 未知章 → 阻断（表第 8 行；无「未来章」特例）', () async {
    await _writeDiskArray(dir, _currentFixture('zzz-unknown'));
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.diskUnknownLayoutVersion);
    expect(prep.sourceLayoutVersion, 'zzz-unknown');
    _expectSnapshotUnchanged(before, _settingsPath(dir), reason: '未知章阻断不得写盘');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  });

  // 101 计划：232 只认 '3'；232+'2'/'1'/'a1'/'' 都是长度与章错配，必须阻断。
  for (final chapter in <String>[kSettingsLayoutVersionV2, kSettingsLayoutVersionV1,
      kSettingsLayoutVersionIdentity, '']) {
    test('磁盘 232+"$chapter" → 长度与章错配，阻断（成对判读）', () async {
      await _writeDiskArray(dir, _currentFixture(chapter));
      final before = _snapshot(_settingsPath(dir));

      final prep = await _prepare(dir, prefs);

      _expectBlocked(
        prep,
        chapter.isEmpty
            ? SettingsLayoutBlockCode.diskUnsealedLayout
            : SettingsLayoutBlockCode.diskUnknownLayoutVersion,
      );
      _expectSnapshotUnchanged(before, _settingsPath(dir), reason: '阻断不得写盘');
    });
  }

  // 101 计划：231+'2' 是 57 计划的上一轮当前布局，必须识别并升级（不得阻断）。
  test('磁盘 231+"2" → 升级为 233+"4"：0..230 原样、231/232 取默认、from-231 备份',
      () async {
    // 用 57 布局夹具：前 231 项取当前默认值，再把 226 盖成旧章 '2'。
    final v2 = _currentFixture(kSettingsLayoutVersionV2)
        .take(kSettingsLayoutV2SlotCount)
        .toList();
    // 打两个标记证明「原样复制、不重排」：前缀 100 与扩展槽 229（操作队列停留）。
    v2[100] = 'v2-marker-100';
    v2[229] = '1500';
    await _writeDiskArray(dir, v2);
    final diskBefore = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    expect(prep.ok, isTrue);
    expect(prep.migrated, isTrue);
    expect(prep.diskWritten, isTrue);
    expect(prep.source, SettingsLayoutSource.disk);
    expect(prep.sourceRawLength, kSettingsLayoutV2SlotCount);
    expect(prep.sourceLayoutVersion, kSettingsLayoutVersionV2);
    expect(prep.backupPath, _v2BackupPath(dir));

    final disk = _readDiskArray(dir);
    expect(disk, hasLength(kSettingsSlotCount));
    expect(disk[kSettingsLayoutVersionSlot], '4');
    expect(disk[100], 'v2-marker-100', reason: '0..230 必须原样复制（不得二次映射）');
    expect(disk[229], '1500', reason: '操作队列通知槽是用户在 231 布局里改过的值');
    expect(disk[231], '', reason: '源仓库地址槽在 231 布局里不存在，升级后取默认');
    expect(disk[232], '[]', reason: '自定源顺序槽在 231 布局里不存在，升级后取默认空数组');
    expect(prep.settings, disk);
    expect(_readBackupArray(dir, _v2BackupFileName), v2,
        reason: '备份内容 = 升级前的 231 项数组');
    expect(_readMirror(prefs), disk, reason: '升级后镜像必须同步为当前布局');
    expect(_snapshot(_settingsPath(dir)).bytes, isNot(diskBefore.bytes),
        reason: '升级必须真的写盘');

    // 二次启动命中 233+'4'：幂等跳过、不重写、不新增备份。
    final diskAfterFirst = _snapshot(_settingsPath(dir));
    final second = await _prepare(dir, prefs);
    expect(second.ok, isTrue);
    expect(second.migrated, isFalse);
    expect(second.sourceLayoutVersion, kCurrentSettingsLayoutVersion);
    _expectSnapshotUnchanged(diskAfterFirst, _settingsPath(dir),
        reason: '升级完成后不得再次写盘');
  });

  for (final chapter in <String>[kSettingsLayoutVersionV1, 'zzz', '']) {
    test('磁盘 231+"$chapter" → 阻断（长度与章必须成对判读）', () async {
      final v2 = _currentFixture(kSettingsLayoutVersionV2)
          .take(kSettingsLayoutV2SlotCount)
          .toList()
        ..[kSettingsLayoutVersionSlot] = chapter;
      await _writeDiskArray(dir, v2);
      final before = _snapshot(_settingsPath(dir));

      final prep = await _prepare(dir, prefs);

      _expectBlocked(
        prep,
        chapter.isEmpty
            ? SettingsLayoutBlockCode.diskUnsealedLayout
            : SettingsLayoutBlockCode.diskUnknownLayoutVersion,
      );
      _expectSnapshotUnchanged(before, _settingsPath(dir), reason: '阻断不得写盘');
      expect(_backupExists(dir, _v2BackupFileName), isFalse);
    });
  }

  for (final length in <int>[187, 200, 226, 228, 230, 300]) {
    test('磁盘原始长度 $length（187..226 / 228..230 / >233）→ 阻断留证（表第 9 行）', () async {
      // 用合法字符串数组构造非法长度：判读只看「原始长度 + 章」，不解析语义。
      // ⚠️ 231/232 已不是非法长度（101/108 计划起它们是可升级的旧当前布局），所以这里不含它们。
      final raw = List<String>.filled(length, 'value');
      await _writeDiskArray(dir, raw);
      final before = _snapshot(_settingsPath(dir));

      final prep = await _prepare(dir, prefs);

      _expectBlocked(prep, SettingsLayoutBlockCode.diskUnsupportedLength);
      expect(prep.sourceRawLength, length);
      _expectSnapshotUnchanged(before, _settingsPath(dir),
          reason: '非法长度阻断不得写盘');
      expect(_backupExists(dir, _legacyBackupFileName), isFalse);
    });
  }

  // ══════════════════════════════════════════════════════════════════════
  // G. 阻断：损坏的磁盘内容（表第 3 行，S1）
  //
  // 磁盘非空但解析失败 / 顶层非 List / 元素非 String → 阻断留证，**绝不**
  // 回退镜像；即使镜像里有合法旧数组，也不能拿它推断磁盘原意。
  // ══════════════════════════════════════════════════════════════════════

  test('磁盘 JSON 损坏 + 镜像有合法旧数组 → 阻断且不采用镜像（表第 3 行，S1）', () async {
    await _writeDiskRaw(dir, '{"broken": [');
    final mirror = _legacyFixture(185);
    await _setMirror(prefs, mirror);
    final diskBefore = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.diskJsonMalformed);
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '损坏盘阻断不得改写/改名');
    expect(_readMirror(prefs), mirror, reason: '损坏时不得读、覆盖或清理镜像（可能是旧数据证据）');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  });

  test('磁盘读取抛 IO 异常 → 阻断留证，不当空盘、不碰镜像（S1 不猜）', () async {
    await _writeDiskArray(dir, _legacyFixture(185));
    final mirror = _legacyFixture(177);
    await _setMirror(prefs, mirror);
    final diskBefore = _snapshot(_settingsPath(dir));
    final ops = _InjectedFileOps(failDiskRead: true);

    final prep = await _prepare(dir, prefs, fileOps: ops);

    _expectBlocked(prep, SettingsLayoutBlockCode.diskReadFailed);
    expect(prep.source, SettingsLayoutSource.disk);
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '磁盘读取失败不得改写磁盘');
    expect(_readMirror(prefs), mirror, reason: '磁盘读取失败不得回退镜像（不读、不写、不清理）');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
  });

  test('磁盘顶层非 List（JSON 对象）→ 阻断', () async {
    await _writeDiskRaw(dir, jsonEncode(<String, Object>{'settings': 'x'}));
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.diskTopLevelNotList);
    _expectSnapshotUnchanged(before, _settingsPath(dir),
        reason: '顶层非 List 阻断不得写盘');
  });

  test('磁盘元素非 String（数字）→ 阻断，拒绝 toString 猜值（表第 3 行）', () async {
    await _writeDiskRaw(dir, jsonEncode(<Object>['0', 1, '2']));
    final before = _snapshot(_settingsPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.diskElementNotString);
    _expectSnapshotUnchanged(before, _settingsPath(dir),
        reason: '元素非字符串阻断不得写盘');
  });

  // ══════════════════════════════════════════════════════════════════════
  // H. 阻断：镜像为源的非法分支（镜像同样按同一张表判读，规则 ①）
  // ══════════════════════════════════════════════════════════════════════

  for (final length in <int>[187, 226, 228]) {
    test('磁盘缺失 + 镜像长度 $length → 非法长度阻断（镜像同判）', () async {
      final mirror = List<String>.filled(length, 'mirror-value');
      await _setMirror(prefs, mirror);

      final prep = await _prepare(dir, prefs);

      _expectBlocked(prep, SettingsLayoutBlockCode.mirrorUnsupportedLength);
      expect(prep.sourceRawLength, length);
      expect(_diskExists(dir), isFalse);
      expect(_readMirror(prefs), mirror);
    });
  }

  test('磁盘缺失 + 镜像 233 + 未知章 → 未知章阻断（镜像同判）', () async {
    final mirror = _currentFixture('zzz-unknown');
    await _setMirror(prefs, mirror);

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.mirrorUnknownLayoutVersion);
    expect(_diskExists(dir), isFalse);
    expect(_readMirror(prefs), mirror);
  });

  // ══════════════════════════════════════════════════════════════════════
  // I. 备份契约（计划 §6.8）：真迁移才写、不覆盖旧证据、失败必须阻断
  // ══════════════════════════════════════════════════════════════════════

  test('同名旧布局备份已存在且内容与源一致 → 不覆盖备份，迁移照常完成（§6.8）',
      () async {
    final source = _legacyFixture(185);
    await _writeDiskArray(dir, source);
    // 预置一份「上次迁移尝试留下的正确备份」。
    await File(_legacyBackupPath(dir))
        .writeAsString(jsonEncode(source), flush: true);
    final backupBefore = _snapshot(_legacyBackupPath(dir));

    final prep = await _prepare(dir, prefs);

    expect(prep.migrated, isTrue);
    expect(_readDiskArray(dir), hasLength(kSettingsSlotCount));
    expect(_readDiskArray(dir)[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    _expectSnapshotUnchanged(backupBefore, _legacyBackupPath(dir),
        reason: '同名备份内容一致时不得覆盖首次证据');
  });

  test('同名旧布局备份存在但内容不一致 → 阻断、不迁移、不覆盖备份（§6.8）', () async {
    final source = _legacyFixture(185);
    await _writeDiskArray(dir, source);
    final wrongBackup = List<String>.filled(185, 'other-data');
    await File(_legacyBackupPath(dir))
        .writeAsString(jsonEncode(wrongBackup), flush: true);
    final diskBefore = _snapshot(_settingsPath(dir));
    final backupBefore = _snapshot(_legacyBackupPath(dir));

    final prep = await _prepare(dir, prefs);

    _expectBlocked(prep, SettingsLayoutBlockCode.backupConflict);
    expect(prep.backupPath, _legacyBackupPath(dir));
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '备份冲突阻断不得迁移写盘');
    _expectSnapshotUnchanged(backupBefore, _legacyBackupPath(dir),
        reason: '备份冲突不得覆盖已有备份');
  });

  test('旧布局备份写入失败（真实 IO 注入「目录不可写」）→ 阻断，settings 一个字节不写',
      () async {
    final source = _legacyFixture(185);
    await _writeDiskArray(dir, source);
    final diskBefore = _snapshot(_settingsPath(dir));
    final ops = _InjectedFileOps(failBackupWrite: true);

    final prep = await _prepare(dir, prefs, fileOps: ops);

    _expectBlocked(prep, SettingsLayoutBlockCode.backupWriteFailed);
    expect(prep.backupPath, _legacyBackupPath(dir));
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '备份失败必须阻断在设置写盘之前');
    expect(_backupExists(dir, _legacyBackupFileName), isFalse);
    // 备份 tmp 写入确实被尝试过：证明失败点就是备份，而不是更早的判读。
    expect(
        ops.writeCalls
            .any((path) => path.contains('pre-layout') && path.endsWith('.tmp')),
        isTrue);
    // settings 的 tmp / 权威文件都没被碰过。
    expect(File(_settingsTmpPath(dir)).existsSync(), isFalse);
    expect(ops.replaceCalls.any((path) => path.endsWith('settings')), isFalse);
  });

  test('旧布局备份读回校验失败（落盘内容异常）→ 阻断，settings 不写（§6.8）',
      () async {
    final source = _legacyFixture(185);
    await _writeDiskArray(dir, source);
    final diskBefore = _snapshot(_settingsPath(dir));
    final ops = _InjectedFileOps(tamperBackupRead: true);

    final prep = await _prepare(dir, prefs, fileOps: ops);

    _expectBlocked(prep, SettingsLayoutBlockCode.backupVerifyFailed);
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '备份校验失败必须阻断在设置写盘之前');
    // 真实 IO 已把正确备份写出来；校验读到的内容被注入为损坏 → 阻断。
    expect(_backupExists(dir, _legacyBackupFileName), isTrue);
  });

  test('设置原子写失败 → 阻断，旧盘保留、备份保留（§6.7 失败阻断）', () async {
    final source = _legacyFixture(185);
    await _writeDiskArray(dir, source);
    final diskBefore = _snapshot(_settingsPath(dir));
    final ops = _InjectedFileOps(failSettingsWrite: true);

    final prep = await _prepare(dir, prefs, fileOps: ops);

    _expectBlocked(prep, SettingsLayoutBlockCode.settingsWriteFailed);
    expect(prep.backupPath, _legacyBackupPath(dir));
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '设置写失败必须保留旧盘（原子写的 rename 未发生）');
    expect(_backupExists(dir, _legacyBackupFileName), isTrue,
        reason: '设置写失败时备份必须保留，作为人工恢复依据');
    expect(_readBackupArray(dir, _legacyBackupFileName), source);
    expect(_readMirror(prefs), isNull, reason: '写盘失败时不得先写 prefs 镜像');
  });

  // ══════════════════════════════════════════════════════════════════════
  // J. 磁盘优先级与输入契约
  // ══════════════════════════════════════════════════════════════════════

  test('磁盘旧 185 + 镜像 233+"4" → 磁盘合法优先，迁移后镜像被重写', () async {
    final source = _legacyFixture(185);
    await _writeDiskArray(dir, source);
    final futureMirror = _currentFixture(kCurrentSettingsLayoutVersion);
    await _setMirror(prefs, futureMirror);

    final prep = await _prepare(dir, prefs);

    expect(prep.ok, isTrue);
    expect(prep.source, SettingsLayoutSource.disk);
    expect(prep.migrated, isTrue);
    // 磁盘合法 → 只判读磁盘；迁移后按计划 §6.7 重写镜像（否则镜像永远停在
    // 旧布局，成为后续 readSettings 回退路径的错布局隐患）。
    expect(_readDiskArray(dir)[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    expect(_readMirror(prefs), _readDiskArray(dir));
  });

  test('liveSettings 长度不是 231 → 不判读直接阻断（规则 ② 基座契约）', () async {
    await _writeDiskArray(dir, _legacyFixture(185));
    final diskBefore = _snapshot(_settingsPath(dir));

    final prep = await _prepare(
      dir,
      prefs,
      liveSettings: _defaults().take(226).toList(),
    );

    _expectBlocked(
      prep,
      SettingsLayoutBlockCode.invalidLiveSettings,
      expectValidLiveEcho: false,
    );
    _expectSnapshotUnchanged(diskBefore, _settingsPath(dir),
        reason: '基座非法时不得开始判读/写盘');
  });

  test('App.dataPath 未就绪（未传 override、App.init 未调用）→ 阻断不猜路径', () async {
    // 本文件的用例都不调用 App.init（只用 dataPathOverride），所以 App.dataPath
    // 仍是未初始化的 `late final`；迁移模块必须捕获并阻断。
    final prep = await prepareSettingsLayout(prefs, liveSettings: _defaults());

    _expectBlocked(prep, SettingsLayoutBlockCode.dataPathUnavailable);
    expect(prep.source, SettingsLayoutSource.none);
  });

  // ══════════════════════════════════════════════════════════════════════
  // K. 关键不变量总检查（防未来改动破坏阶段二终态）
  // ══════════════════════════════════════════════════════════════════════

  test('迁移输出恒为 233 项、226 恒为当前章 "4"（版本槽唯一写入者）', () async {
    await _writeDiskArray(dir, _legacyFixture(185));

    final prep = await _prepare(dir, prefs);

    expect(prep.settings, hasLength(kSettingsSlotCount));
    expect(prep.settings[kSettingsLayoutVersionSlot], '4');
    expect(kCurrentSettingsLayoutVersion, kSettingsLayoutVersionV4,
        reason: '108 计划唯一开关：当前章必须等于当前章 "4"');
    expect(kSettingsLayoutVersionIdentity, 'a1',
        reason: '过渡章只作为历史章保留给升级识别，不得与当前章同值');
    // 版本槽写入不得影响前缀的规则值。
    expect(prep.settings.sublist(0, kSettingsLayoutPrefixLength),
        _legacyFixture(185).sublist(0, kSettingsLayoutPrefixLength));
  });
}