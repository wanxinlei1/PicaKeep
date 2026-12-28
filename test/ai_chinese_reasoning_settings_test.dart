// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqlite3/open.dart';

import 'support/settings_test_handle_cleanup.dart';

class _FailOnceSettingsStore extends InMemorySharedPreferencesStore {
  _FailOnceSettingsStore(List<String> previous)
      : super.withData({'flutter.settings': previous});
  bool failed = false;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == 'flutter.settings' && !failed) {
      failed = true;
      return false;
    }
    return super.setValue(valueType, key, value);
  }
}

/// 让 `App.init` 的 support 目录与 `App.dataPath` 对齐到同一个临时根。
///
/// 本文件在导入/导出用例里走真实 `UserDataTransfer`，它会按 `App.dataPath` 找
/// `settings`、`local_favorite.db`、以及 SettingsCommitCoordinator 的 journal。
/// 若 support 目录仍指向宿主真实位置，协调器按**不同根**登记路径状态，导入就会
/// 因"路径不一致/存在他人 pending"而返回 ok:false。把两者钉在同一临时根即可。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;

  Future<String> directory(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => directory('cache');
  @override
  Future<String?> getApplicationSupportPath() => directory('data');
}

Uint8List _package(List<String> settings) {
  final bytes = utf8.encode(jsonEncode(settings));
  return Uint8List.fromList(ZipEncoder()
      .encode(Archive()..addFile(ArchiveFile('appdata', bytes.length, bytes))));
}

/// 当前布局默认数组夹具：227 项 + 226 盖当前版本章 `'1'`。
///
/// 18 计划后不能直接把 `Appdata().settings` 写盘：226 是空串，冷读会命中
/// 「227 + 空章」阻断态（计划 §6.2 表第 7 行）。
List<String> _currentLayoutDefaults() {
  final values = List<String>.of(Appdata().settings);
  values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return values;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 本文件在导入/导出用例里走真实 `UserDataTransfer`，它会打开收藏组库（sqlite3）。
  // 测试进程的当前目录是仓库根，项目把 Windows 版 sqlite3 放在 `windows/`；
  // 不显式 override，`sqlite3` 会去按默认名加载 DLL 并失败（error code 126），
  // 导入直接以 store_open_failed 返回 ok:false，业务断言根本没被执行。
  //
  // 只覆盖 windows：其它平台上系统/打包已能解析，多写一条反而会被当成默认值。
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open(
      p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
    ),
  );
  late Directory directory;
  final previousStore = SharedPreferencesStorePlatform.instance;
  final previousPathProvider = PathProviderPlatform.instance;
  setUpAll(() async {
    directory =
        await Directory.systemTemp.createTemp('pk_ai_chinese_reasoning_');
    // 先装 support 目录，再 init：让 support 与 dataPath 落在同一临时根。
    PathProviderPlatform.instance = _Paths(directory);
    await App.init(
        dataPathOverride: '${directory.path}/data',
        cachePathOverride: '${directory.path}/cache');
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    // 每个用例重建 Appdata；协调器的路径状态属于上一条 Appdata 的现场，
    // 不清会让导入读到陈旧 pending/基线，从而误报 busy/blocked。
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata = Appdata();
    // 模拟「已完成冷读」的进程：live 的版本章与盘面一致，避免普通提交把 226 的
    // 空串写回盘（那会制造「227 + 空章」阻断态）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(_currentLayoutDefaults()), flush: true);
  });
  tearDown(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    // 导入/导出用例会打开收藏组 store / 封面账本等句柄；不先收敛，tearDownAll
    // 删临时目录会撞 Windows errno 32（见 support/settings_test_handle_cleanup.dart）。
    await closeSettingsTestDataPathHandles();
  });
  tearDownAll(() async {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = previousStore;
    PathProviderPlatform.instance = previousPathProvider;
    SettingsCommitCoordinator.debugResetAllPathState();
    await directory.delete(recursive: true);
  });

  List<String> readDisk() =>
      (jsonDecode(File('${App.dataPath}/settings').readAsStringSync()) as List)
          .cast<String>();

  test('default and old short settings remain off; only exact1 enables', () {
    // 18 计划真映射：旧 174 → 新 191（AI 段）。
    expect(aiChineseReasoningSettingIndex, 191);
    expect(Appdata().settings[aiChineseReasoningSettingIndex], '0');
    expect(isAiChineseReasoningEnabled, isFalse);
    expect(readAiChineseReasoningEnabled(const []), isFalse);
    expect(readAiChineseReasoningEnabled(List.filled(95, '1')), isFalse);
    for (final value in [null, '', '0', 'true', '1 ', 'unknown']) {
      expect(normalizeAiChineseReasoningEnabled(value), '0');
    }
    expect(normalizeAiChineseReasoningEnabled('1'), '1');
  });

  // 06 S1：开关开启时追加到 system 末尾的是**明确**中文请求串（不再是“尽量”），
  // 且覆盖工具子轮、保留必要原文、不改事实与工具规则/参数。
  test(
      'prompt suffix is explicit, covers tool subrounds and keeps原文 exceptions',
      () {
    expect(aiChineseReasoningPromptSuffix, startsWith('\n'));
    expect(aiChineseReasoningPromptSuffix, contains('用户可见的思考内容'));
    expect(aiChineseReasoningPromptSuffix, contains('最终回复均使用中文'));
    expect(aiChineseReasoningPromptSuffix, contains('API名'));
    expect(aiChineseReasoningPromptSuffix, contains('URL'));
    expect(aiChineseReasoningPromptSuffix, contains('必须逐字引用的错误信息'));
    expect(aiChineseReasoningPromptSuffix, contains('本次回复及工具子轮'));
    expect(aiChineseReasoningPromptSuffix, contains('保持事实、工具规则与参数不变'));
    // 不再使用会弱化约束的「尽量」措辞。
    expect(aiChineseReasoningPromptSuffix, isNot(contains('尽量')));
  });

  // 06 S1：191（旧 174）仍独立于思考开关 187/188（旧 146/147）。
  test('setting 191 stays independent from thinking and display switches', () {
    final defaults = Appdata().settings;
    expect(defaults[aiThinkingEnabledSettingIndex], '1');
    expect(defaults[aiShowReasoningSettingIndex], '1');
    expect(defaults[aiChineseReasoningSettingIndex], '0');
    // AI 默认标签迁移版本槽（旧 180 → 新 183）仍在本槽之后，两者互不覆盖。
    expect(aiPromptTagDefaultsMigrationSettingIndex, greaterThan(179));
    expect(
      defaults.elementAtOrNull(aiPromptTagDefaultsMigrationSettingIndex),
      '0',
      reason: '183（旧 180）是 06 S1 新增的迁移标记槽，默认未处理',
    );
  });

  test('awaited save reloads from disk and preserves thinking/display switches',
      () async {
    // `setAiChineseReasoningEnabled` 走 `ComicSourcePreferences.save` → 协调器
    // `commitPatch`，它**只显式写 174**，其余槽取**磁盘权威值**。所以想验证
    // "174 不改变 146/147"，必须先把 146/147 真的落盘；只改内存里的
    // `appdata.settings` 不构成前提（那本来就不会被写出去）。
    await appdata.settingsCommit.commitPatch({
      aiThinkingEnabledSettingIndex: '0',
      aiShowReasoningSettingIndex: '1',
    });
    expect(readDisk()[aiThinkingEnabledSettingIndex], '0',
        reason: '前置：146 已落盘');
    expect(readDisk()[aiShowReasoningSettingIndex], '1', reason: '前置：147 已落盘');

    await setAiChineseReasoningEnabled(true);
    expect(isAiChineseReasoningEnabled, isTrue);
    expect(readDisk()[aiChineseReasoningSettingIndex], '1');
    final prefs = await SharedPreferences.getInstance();
    expect(
        prefs.getStringList('settings')![aiChineseReasoningSettingIndex], '1');
    final loaded = Appdata();
    await loaded.readSettings(prefs);
    expect(readAiChineseReasoningEnabled(loaded.settings), isTrue);
    expect(loaded.settings[aiThinkingEnabledSettingIndex], '0');
    expect(loaded.settings[aiShowReasoningSettingIndex], '1');
    await setAiChineseReasoningEnabled(false);
    expect(isAiChineseReasoningEnabled, isFalse);
    expect(readDisk()[aiChineseReasoningSettingIndex], '0');
    // 174 两次切换都不得动 146/147，且必须是真的磁盘权威值。
    expect(appdata.settings[aiThinkingEnabledSettingIndex], '0');
    expect(appdata.settings[aiShowReasoningSettingIndex], '1');
    expect(readDisk()[aiThinkingEnabledSettingIndex], '0');
    expect(readDisk()[aiShowReasoningSettingIndex], '1');
  });

  test('cold read of short old disk resets absent preference to default',
      () async {
    // 95 项是**旧布局输入 fixture**（0..94 纯前缀）：保留旧长度测「旧盘 → 当前
    // 布局」迁移；改成 227 会让迁移分支不再被触发。
    final old = Appdata().settings.take(95).toList();
    await File('${App.dataPath}/settings').writeAsString(jsonEncode(old));
    final loaded = Appdata();
    // 迁移的取值基座是 live 的当前默认数组：旧 174 不在 95 项盘里 → 新 191
    // 直接落基座默认，所以这里不再像旧布局时代那样往 live 里塞相反值期待覆盖。
    await loaded.readSettings(await SharedPreferences.getInstance());
    expect(loaded.settings.length, kSettingsSlotCount);
    expect(readAiChineseReasoningEnabled(loaded.settings), isFalse);
    expect(readDisk()[aiChineseReasoningSettingIndex], '0');
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
  });

  test(
      'normal update fills short array and rejects invalid language preference',
      () async {
    appdata.settings = appdata.settings.take(95).toList();
    await appdata.updateSettings();
    expect(appdata.settings.length, Appdata().settings.length);
    expect(isAiChineseReasoningEnabled, isFalse);
    appdata.settings[aiChineseReasoningSettingIndex] = 'true';
    await appdata.updateSettings();
    expect(appdata.settings[aiChineseReasoningSettingIndex], '0');
    expect(readDisk()[aiChineseReasoningSettingIndex], '0');
  });

  test(
      'authoritative preferences failure restores live, disk and preferences values',
      () async {
    final previous = List<String>.from(appdata.settings);
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _FailOnceSettingsStore(previous);
    await expectLater(setAiChineseReasoningEnabled(true), throwsStateError);
    expect(appdata.settings, previous);
    expect(isAiChineseReasoningEnabled, isFalse);
    expect(readDisk(), previous);
    expect((await SharedPreferences.getInstance()).getStringList('settings'),
        previous);
  });

  test(
      'same-version backup restores explicit174 and old backup retains current value',
      () async {
    await setAiChineseReasoningEnabled(true);
    final path = '${directory.path}/language.picadata';
    final exportResult = await UserDataTransfer.export(outFile: path);
    expect(exportResult.ok, isTrue,
        reason: '导出失败：${exportResult.message} / ${exportResult.details}');
    await setAiChineseReasoningEnabled(false);
    final importResult = await UserDataTransfer.import(path);
    expect(importResult.ok, isTrue,
        reason: '同版本恢复失败：${importResult.message} / ${importResult.details}');
    expect(readDisk()[aiChineseReasoningSettingIndex], '1');
    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    expect(readAiChineseReasoningEnabled(loaded.settings), isTrue);
    final beforeLegacy = readDisk();
    await File(path)
        .writeAsBytes(_package(Appdata().settings.take(95).toList()));
    final legacyImport = await UserDataTransfer.import(path);
    expect(legacyImport.ok, isTrue,
        reason: '旧包导入失败：${legacyImport.message} / ${legacyImport.details}');
    expect(readDisk()[aiChineseReasoningSettingIndex], '1');
    expect(readDisk()[aiThinkingEnabledSettingIndex],
        beforeLegacy[aiThinkingEnabledSettingIndex]);
    expect(readDisk()[aiShowReasoningSettingIndex],
        beforeLegacy[aiShowReasoningSettingIndex]);
  });

  test(
      'same-version explicitoff/invalid normalize; unlisted high field stays current',
      () async {
    // 18 计划：227 是当前布局长度，226 是版本章（导入永不写它）；未被导入覆盖的
    // 高号槽用 225（「其他/系统」段预留位）当哨兵。
    const unknownIndex = 225;
    final current = _currentLayoutDefaults()
      ..[aiChineseReasoningSettingIndex] = '1'
      ..[unknownIndex] = 'keep-unlisted';
    await File('${App.dataPath}/settings').writeAsString(jsonEncode(current));
    final path = '${directory.path}/explicit-language.picadata';
    for (final value in ['0', 'bad-value']) {
      final incoming = _currentLayoutDefaults()
        ..[aiChineseReasoningSettingIndex] = value
        ..[unknownIndex] = 'overwrite-unlisted';
      await File(path).writeAsBytes(_package(incoming));
      final result = await UserDataTransfer.import(path);
      expect(result.ok, isTrue,
          reason: 'value=$value 导入失败：${result.message} / ${result.details}');
      expect(readDisk()[aiChineseReasoningSettingIndex], '0');
      expect(readDisk()[unknownIndex], 'keep-unlisted',
          reason: '预留槽不在导入白名单，包内值不得覆盖本机');
    }
  });
}
