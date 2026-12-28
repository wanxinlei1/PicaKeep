/// 18 计划阶段二（收尾）：**接线**测试。
///
/// 覆盖两处接线：
/// 1. `Appdata.readSettings` 第一行 → `prepareSettingsLayout`：
///    * 返回阻断 → 立即抛出（不读盘、不归一化、不改 live、不写盘）；
///    * 返回正常 → **采纳**返回的 227 项数组。全新安装时 226 已盖当前章（阶段二
///      起 = `'1'`）；不采纳就会在首次写盘时把 live 的 `''` 当成权威落成
///      「227 + 空章」——那正是下次启动会命中的阻断态（计划 §6.2 表第 7 行 /
///      S6 / A2③）。
/// 2. `Appdata.readDataFromJson` 入口守卫（S6）：只接受「227 项 + 226 == 当前
///    版本章（`'1'`）」，其余一律 `false` + error 日志，不改 live、不写盘。
///
/// 阶段二收尾还额外验证：旧盘按**真映射**重排（不再原位保留）、阶段一过渡盘
/// `227+'a1'` 经真实冷读升级成 `'1'`（A2④）、备份命名按 §6.8 阶段二口径。
///
/// ## 为什么用真实 `Appdata.readSettings` + 真实文件
///
/// 接线点的价值全在**时序**：迁移必须早于 `_ensureCurrentSettingsLength`、读盘、
/// 归一化与任何写回。若测试里直接调 `prepareSettingsLayout`，就绕过了被验证的
/// 调用顺序（迁移模块自身已有独立单测覆盖判读/备份/阻断）。因此这里跑真实冷读：
/// * `App.init(dataPathOverride:)` 把 `App.dataPath` 指到临时目录。它是
///   `late final`，一个测试 isolate 只能初始化一次，所以放在 `setUpAll`，每个
///   用例由 `setUp` 清空目录来隔离；
/// * prefs 用 `SharedPreferences.setMockInitialValues` 的 InMemory store，并在
///   每个用例前 `resetStatic`，避免跨用例串值（迁移测试同做法）。
///
/// ## 断言原则（对齐计划 A2/S5）
///
/// 迁移/写盘类断言一律**直接读磁盘文件并 jsonDecode**，不能只看内存；阻断类
/// 用例同时断言 settings 字节与 mtime 不变、无备份、prefs 镜像不变——「不写盘」
/// 必须能被证明，而不是推断。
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

/// 57 计划（231 布局）：旧布局 → 当前布局的备份文件名。
const String _legacyBackupFileName = 'settings.pre-layout-v2.bak';

/// 57 计划：阶段一过渡盘 `'a1'` → 当前布局的备份文件名。
const String _transitionBackupFileName = 'settings.pre-layout-v2.from-a1.bak';

/// 旧重排区上界（旧索引 95..184；185 及以上不是旧重排区）。
const int _legacyMappedStart = 95;
const int _legacyMappedEnd = 185;

/// 旧盘 185 的抽样标记：前缀 3 个 + 重排区 3 个。
///
/// 全部选「`readSettings` 归一化不会改写」的槽——否则断言的是归一化结果而不是
/// 「迁移把旧值按真映射搬到位」。旧→新：111→115（压缩包章节序号）、
/// 120→160（AI Tab 可见性）、150→208（卡片信息配置）。
const Map<int, String> _legacyMarkers = <int, String>{
  0: 'wiring-0',
  13: 'wiring-13',
  63: 'wiring-63',
  111: 'wiring-111',
  120: 'wiring-120',
  150: 'wiring-150',
};

/// 阶段一过渡盘升级用的抽样标记（同样避开 `readSettings` 归一化会改写的槽）。
///
/// 旧 132 → 新 180（AI 提示词模板，标签族受保护槽）、旧 141 → 新 185（AI 消息
/// 索引，阶段一 186 分支修复的重点回归）、旧 111 → 新 115。
const Map<int, String> _transitionMarkers = <int, String>{
  132: 'transition-132',
  141: 'transition-141',
  111: 'transition-111',
};

String _settingsPath() => '${App.dataPath}/settings';
String _backupPath(String fileName) => '${App.dataPath}/$fileName';

List<String> _defaults() => List<String>.of(Appdata.defaultSettingsValues);

bool _diskExists() => File(_settingsPath()).existsSync();

/// 旧布局 185 项默认值：由当前新布局默认数组按映射**反推**。
///
/// 阶段二步骤 2.2 已把默认值按同一张映射表搬到新位置，所以「旧默认值」就是
/// 「新默认值按表回填」。映射本身的 90/90 覆盖由 `settings_layout_map_test`
/// 单独校验；这里只用来构造「真实旧盘语义」的夹具。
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

/// 构造指定历史长度的旧布局数组（旧布局语义值 + 抽样标记）。
List<String> _legacyFixture(int length) {
  expect(length, inInclusiveRange(_legacyMappedStart, _legacyMappedEnd));
  final values = List<String>.of(_legacyDefaults().take(length));
  _legacyMarkers.forEach((index, marker) {
    if (index < length) values[index] = marker;
  });
  return values;
}

/// 构造**阶段一恒等过渡盘**（227 项 + 226 = `'a1'`）：
/// 旧布局 185 项值仍在旧索引 + 新增预留 41 个 `''` + 223 引导标记 + 版本章。
List<String> _transitionFixture({String guideMarker = ''}) {
  final values = List<String>.of(_legacyDefaults());
  values.addAll(List<String>.filled(
    kSettingsLayoutVersionSlot - kSettingsLegacyLayoutLength,
    '',
  ));
  values[kSettingsGuideCompletionSlot] = guideMarker;
  values.add(kSettingsLayoutVersionIdentity);
  return values;
}

Future<void> _writeDiskRaw(String content) =>
    File(_settingsPath()).writeAsString(content, flush: true);

Future<void> _writeDiskArray(List<String> values) =>
    _writeDiskRaw(jsonEncode(values));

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

/// 是否留有本次迁移的 error 日志（阻断必须留证，计划 A4）。
bool _hasErrorLog(String title) => LogManager.logs.any(
      (log) => log.title == title && log.level == LogLevel.error,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String settingsPath;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_layout_wiring_');
    // `App.dataPath` / `App.cachePath` 都是 `late final`：一个 isolate 只能
    // 初始化一次。数据目录与缓存目录都指向本次临时根，互不干扰真实用户目录。
    await App.init(
      dataPathOverride: '${root.path}/data',
      cachePathOverride: '${root.path}/cache',
    );
    settingsPath = _settingsPath();
  });

  setUp(() async {
    final backupPaths = <String>[
      _backupPath(_legacyBackupFileName),
      _backupPath(_transitionBackupFileName),
      // 阶段一遗留备份名：清理时一并删掉，避免跨用例残留。
      _backupPath('settings.pre-layout-a1.bak'),
    ];
    for (final path in <String>[
      settingsPath,
      '$settingsPath.tmp',
      ...backupPaths,
      for (final backupPath in backupPaths) '$backupPath.tmp',
    ]) {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    }
    LogManager.clear();
    // 阻断用例（227 + 空章）会把协调器的 PathState 置为**永久阻断**：不清掉的话
    // 后续用例的 readSettings 会先被阻断态短路，测出与用例无关的失败。
    SettingsCommitCoordinator.debugResetAllPathState();
    // 每个用例重建 prefs store：单例缓存会让第二个用例读到第一个的镜像。
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
  });

  tearDownAll(() async {
    SharedPreferences.resetStatic();
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // 目录清理失败不影响断言结论；临时目录由系统兜底回收。
    }
  });

  // ══════════════════════════════════════════════════════════════════════
  // 1. 全新安装：返回值必须被采纳，否则首次写盘会落成「227 + 空章」
  // ══════════════════════════════════════════════════════════════════════

  test('全新安装（磁盘与镜像都空）→ live 227 项 + 当前章 "1"，首次写盘也是 227 + "1"',
      () async {
    final prefs = await SharedPreferences.getInstance();
    expect(_diskExists(), isFalse, reason: '用例起点必须是空盘');

    final data = Appdata();
    await data.readSettings(prefs);

    expect(data.settings, hasLength(kSettingsSlotCount));
    expect(data.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion,
        reason: '全新安装必须采纳迁移模块盖章的返回值（计划步骤 1.3 第 4/7 条）；57 计划后当前章为 "2"');
    // 全新安装没有源数组，不写备份（计划 §6.8：全新安装不产生备份）。
    expect(File(_backupPath(_legacyBackupFileName)).existsSync(), isFalse,
        reason: '全新安装不得写迁移备份');
    expect(File(_backupPath(_transitionBackupFileName)).existsSync(), isFalse);

    // 关键：任何一次写盘都不得出现 227 + ''（那正是 S6/A2③ 要杜绝的阻断态）。
    //
    // 注意「首次写盘」不等于「冷读时立刻写盘」：协调器 `captureSnapshotDelta`
    // 只比较槽值，而全新安装冷读的全部差异只有「长度 0 → 227」，那部分不会进入
    // delta，`commitCapturedSnapshot` 对空 delta 早退。所以 A2③ 的准确口径是
    // 「首次写盘前磁盘不存在，一旦写盘必为 227 + 当前章」——这里若冷读已写盘就
    // 直接断言，否则主动制造一次真实改动把首次写盘逼出来再断言。
    void expectFirstWriteIsCurrent() {
      final disk = _readDiskArray();
      expect(disk, hasLength(kSettingsSlotCount));
      expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion,
          reason: '未采纳返回值时首次写盘会落成 227 + 空章 —— 下次启动即阻断（S6/A2③）');
      expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
    }

    if (_diskExists()) {
      expectFirstWriteIsCurrent();
    } else {
      // 用**显式补丁**逼出首次写盘，而不是 `updateSettings()`：后者走
      // `captureSnapshotDelta` 的差量比较，若新值恰好等于已发布权威，该槽会被
      // 移出 delta → 空 delta 早退、根本不写盘（本用例实测踩到）。
      // `commitPatch` 不比较差量、直接落盘，才能稳定验证 A2③ 的口径：
      // 「首次写盘前磁盘可以不存在，一旦写盘必为 227 项 + 当前章」。
      final original = data.settings[0];
      await data.settingsCommit.commitPatch(
        <int, String>{0: original == '1' ? '0' : '1'},
        reason: 'wiring-test-first-write',
      );
      expectFirstWriteIsCurrent();
    }
  });

  // ══════════════════════════════════════════════════════════════════════
  // 2. 旧盘 185：迁移必须发生在补齐之前，旧值按真映射搬到位
  // ══════════════════════════════════════════════════════════════════════

  test('旧盘 185 项 → live/磁盘 227 项 + "1"，旧值按真映射落位（抽验 6 项）', () async {
    final source = _legacyFixture(_legacyMappedEnd);
    await _writeDiskArray(source);
    final prefs = await SharedPreferences.getInstance();

    final data = Appdata();
    await data.readSettings(prefs);

    expect(data.settings, hasLength(kSettingsSlotCount));
    expect(data.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    // 前缀不经过映射：原位保留。
    expect(data.settings[0], 'wiring-0');
    expect(data.settings[13], 'wiring-13');
    expect(data.settings[63], 'wiring-63');
    // 重排区按 90 条真映射搬到新索引（111→115、120→160、150→208）。
    final defaults = _defaults();
    final expectations = <int, (int, String)>{
      111: (115, 'wiring-111'),
      120: (160, 'wiring-120'),
      150: (208, 'wiring-150'),
    };
    expectations.forEach((oldIndex, entry) {
      final (newIndex, marker) = entry;
      expect(data.settings[newIndex], marker,
          reason: '旧 $oldIndex 的值必须按真映射落到新 $newIndex');
    });

    // 磁盘权威：迁移 + 冷读回写后必须是 227 + "1"，旧值同样按映射落位。
    final disk = _readDiskArray();
    expect(disk, hasLength(kSettingsSlotCount));
    expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
    expect(disk[0], 'wiring-0');
    expectations.forEach((oldIndex, entry) {
      final (newIndex, marker) = entry;
      expect(disk[newIndex], marker);
    });
    // 旧位置不再保留旧值（真重排的证据）：旧 111 现在应是新布局 111（预留）默认值。
    expect(disk[111], defaults[111]);
    expect(disk[120], defaults[120]);
    expect(disk[150], defaults[150]);
    // 真迁移才有备份；命名按阶段二 §6.8 第 2 行。
    expect(File(_backupPath(_legacyBackupFileName)).existsSync(), isTrue,
        reason: '旧盘迁移必须写 settings.pre-layout-v1.bak');
    expect(File(_backupPath(_transitionBackupFileName)).existsSync(), isFalse);
  });

  // ══════════════════════════════════════════════════════════════════════
  // 3. 186 盘：引导完成标记落到 223，新 185 只承接旧 141 的映射结果
  // ══════════════════════════════════════════════════════════════════════

  test('186 盘（旧索引 185 引导标记）→ 标记落 223、新 185 承接旧 141', () async {
    final legacy = _legacyFixture(_legacyMappedEnd)..add('guide-done');
    expect(legacy, hasLength(_legacyMappedEnd + 1));
    await _writeDiskArray(legacy);
    final prefs = await SharedPreferences.getInstance();

    final data = Appdata();
    await data.readSettings(prefs);

    expect(data.settings, hasLength(kSettingsSlotCount));
    expect(data.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    expect(data.settings[kSettingsGuideCompletionSlot], 'guide-done',
        reason: '旧 185 的引导完成标记必须搬到新布局 223（计划 §6.2 / §6.5）');
    // 新 185 是 AI 槽（旧 141 经真映射搬入）：它必须承接旧 141 的值，不能被标记
    // 覆盖；这是阶段一 186 分支修复的回归点。
    expect(data.settings[_legacyMappedEnd], _legacyDefaults()[141],
        reason: '新 185 必须承接旧 141（AI 消息索引）的映射值');
    expect(data.settings[_legacyMappedEnd], isNot('guide-done'),
        reason: '引导标记不得写到新 185（计划 §6.5 硬决定）');

    final disk = _readDiskArray();
    expect(disk[kSettingsGuideCompletionSlot], 'guide-done');
    expect(disk[_legacyMappedEnd], _legacyDefaults()[141]);
  });

  // ══════════════════════════════════════════════════════════════════════
  // 4. 阶段一过渡盘：真实冷读必须升级成 "1"（计划 A2④ / 补充规则 ④）
  // ══════════════════════════════════════════════════════════════════════

  test('227 + "a1" 过渡盘 → 真实冷读升级为 227 + "1"，值按真映射落位、223 标记保留',
      () async {
    final transition = _transitionFixture(guideMarker: 'guide-a1');
    _transitionMarkers.forEach((oldIndex, marker) {
      transition[oldIndex] = marker;
    });
    await _writeDiskArray(transition);
    final prefs = await SharedPreferences.getInstance();

    final data = Appdata();
    await data.readSettings(prefs);

    expect(data.settings, hasLength(kSettingsSlotCount));
    expect(data.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion,
        reason: 'a1 过渡盘必须升级到当前章 "2"，绝不能被当「已是当前布局」跳过');
    expect(data.settings[kSettingsLayoutVersionSlot],
        isNot(kSettingsLayoutVersionIdentity));
    // 抽验真映射落点。
    expect(data.settings[180], 'transition-132', reason: '旧 132 → 新 180');
    expect(data.settings[185], 'transition-141', reason: '旧 141 → 新 185');
    expect(data.settings[115], 'transition-111', reason: '旧 111 → 新 115');
    // 旧位置不再保留旧值。
    // 132 现在是 JM 重组调度策略（2026-12-09 按实际占用从阅读器段预留区转正），
    // 冷读会给它做归一化（`'{}'` → smart/3/256），所以比的是规范化后的默认值；
    // 关键是**不得残留旧 132 的 AI 模板值**。
    expect(data.settings[132],
        normalizeJmRecombineSchedulePolicy(_defaults()[132]),
        reason: '旧 132 的模板值不得留在新 132');
    expect(data.settings[141], _defaults()[141]);
    // 223 的引导标记保留（阶段一已经把 186 盘的标记搬到这里）。
    expect(data.settings[kSettingsGuideCompletionSlot], 'guide-a1');
    // 磁盘权威同步升级 + from-a1 备份。
    final disk = _readDiskArray();
    expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
    expect(disk[180], 'transition-132');
    expect(disk[185], 'transition-141');
    expect(disk[kSettingsGuideCompletionSlot], 'guide-a1');
    expect(File(_backupPath(_transitionBackupFileName)).existsSync(), isTrue,
        reason: 'a1 升级必须写 settings.pre-layout-v1.from-a1.bak（§6.8 第 3 行）');
    final backup =
        (jsonDecode(File(_backupPath(_transitionBackupFileName)).readAsStringSync())
                as List<dynamic>)
            .cast<String>();
    expect(backup, transition, reason: '备份内容必须逐项等于升级前的 a1 数组');
    expect(
        LogManager.logs.any((log) =>
            log.title == 'SettingsLayoutMigration' &&
            log.content.contains('阶段一过渡盘升级完成')),
        isTrue,
        reason: '升级必须留可对账的 info 日志');
  });

  // ══════════════════════════════════════════════════════════════════════
  // 5. 阻断盘：立即抛出、不写盘、不改 live / 镜像
  // ══════════════════════════════════════════════════════════════════════

  test('阻断盘（227 + 空章 ""）→ readSettings 立即抛出，不写盘、不改 live/镜像', () async {
    final disk = _defaults()
      ..[kSettingsLayoutVersionSlot] = '';
    await _writeDiskArray(disk);
    final prefs = await SharedPreferences.getInstance();
    await _setMirror(prefs, disk);
    final beforeDisk = _snapshot(settingsPath);

    final data = Appdata();
    Object? thrown;
    try {
      await data.readSettings(prefs);
    } catch (error) {
      thrown = error;
    }

    expect(thrown, isA<SettingsCommitException>(),
        reason: '接线方必须抛迁移模块提供的阻断异常类型（据此置协调器阻断）');
    final blocked = thrown as SettingsCommitException;
    expect(blocked.retryable, isFalse, reason: '布局阻断必须是永久阻断');
    expect(blocked.toString(), contains('未盖章'),
        reason: '异常信息必须含阻断原因（含计划条目引用）');

    expect(data.settings[kSettingsLayoutVersionSlot], '',
        reason: '阻断不得盖章、不得改 live');
    _expectSnapshotUnchanged(beforeDisk, settingsPath, reason: '阻断不得写盘');
    expect(File(_backupPath(_legacyBackupFileName)).existsSync(), isFalse,
        reason: '阻断不得写备份');
    expect(File(_backupPath(_transitionBackupFileName)).existsSync(), isFalse);
    expect(prefs.getStringList('settings'), disk, reason: '阻断不得改 prefs 镜像');
    expect(_hasErrorLog('Appdata.readSettings'), isTrue,
        reason: '阻断必须在 readSettings 留 error 日志（含备份路径）');
  });

  // ══════════════════════════════════════════════════════════════════════
  // 6. readDataFromJson 入口守卫（S6）
  // ══════════════════════════════════════════════════════════════════════

  test('readDataFromJson：旧长度 / 空章 / 过渡章 "a1" / 非数组 / 非字符串一律拒绝',
      () async {
    final current = _defaults()
      ..[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
    await _writeDiskArray(current);
    final prefs = await SharedPreferences.getInstance();
    await _setMirror(prefs, current);
    final beforeDisk = _snapshot(settingsPath);

    final data = Appdata();
    final liveBefore = List<String>.of(data.settings);
    final nonStringElements = List<Object?>.of(_defaults())..[5] = 5;
    final transitionChapter = _defaults()
      ..[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionIdentity;

    final cases = <String, Object?>{
      '旧长度 185': _legacyFixture(_legacyMappedEnd),
      '227 + 空章': _defaults(),
      '227 + 过渡章 "a1"': transitionChapter,
      '顶层不是数组': 'not-a-list',
      '元素不是字符串': nonStringElements,
    };

    for (final entry in cases.entries) {
      LogManager.clear();
      final accepted = data.readDataFromJson(<String, dynamic>{
        'settings': entry.value,
        'firstUse': List<String>.of(data.firstUse),
        'blockingKeywords': <String>[],
        'favoriteTags': <String>[],
      });
      expect(accepted, isFalse, reason: '必须拒绝：${entry.key}');
      expect(data.settings, liveBefore, reason: '拒绝不得改 live：${entry.key}');
      expect(_hasErrorLog('Appdata.readDataFromJson'), isTrue,
          reason: '拒绝必须留 error 日志：${entry.key}');
    }

    _expectSnapshotUnchanged(beforeDisk, settingsPath, reason: '入口守卫拒绝不得写盘');
    expect(prefs.getStringList('settings'), current,
        reason: '入口守卫拒绝不得改 prefs 镜像');
  });

  // ══════════════════════════════════════════════════════════════════════
  // 7. 幂等：第二次冷读不迁移、不写盘、不覆盖备份
  // ══════════════════════════════════════════════════════════════════════

  test('幂等：旧盘迁移后连续第二次 readSettings 不迁移、不写盘、不覆盖备份', () async {
    await _writeDiskArray(_legacyFixture(_legacyMappedEnd));
    final prefs = await SharedPreferences.getInstance();

    final first = Appdata();
    await first.readSettings(prefs);
    expect(first.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    final backupPath = _backupPath(_legacyBackupFileName);
    expect(File(backupPath).existsSync(), isTrue);

    final diskAfterFirst = _snapshot(settingsPath);
    final backupAfterFirst = _snapshot(backupPath);
    LogManager.clear();

    final second = Appdata();
    await second.readSettings(prefs);
    expect(second.settings[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);

    _expectSnapshotUnchanged(diskAfterFirst, settingsPath,
        reason: '第二次启动不得重写磁盘（磁盘已是 227 + 当前章 → 幂等跳过）');
    _expectSnapshotUnchanged(backupAfterFirst, backupPath,
        reason: '第二次启动不得覆盖首次备份');
    expect(
      LogManager.logs.any((log) =>
          log.title == 'SettingsLayoutMigration' &&
          log.level == LogLevel.info &&
          log.content.contains('幂等跳过')),
      isTrue,
      reason: '第二次启动应输出「磁盘已是当前布局 → 幂等跳过」',
    );
    expect(
      LogManager.logs.any((log) =>
          log.title == 'SettingsLayoutMigration' &&
          log.content.contains('布局迁移完成')),
      isFalse,
      reason: '第二次启动不得再次执行迁移',
    );
  });
}