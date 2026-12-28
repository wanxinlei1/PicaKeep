/// 056 · JM 图片重组内存上限（`settings[jmRecombineMemorySettingIndex]`）的
/// 持久化 / 归一化 / 升级 / 导入测试。
///
/// 18 计划：旧布局 185 → 新布局 227，本槽旧 179 → 新 131。
///
/// 覆盖三条读写路径（本项目踩过的坑：只接一条会出现"导入后不生效"）：
/// * `Appdata.readSettings` —— 启动读盘 / SharedPreferences；
/// * `Appdata.readDataFromJson` —— 「导入配置」路径（按备份值覆盖，缺失/非法回落 128）；
/// * `Appdata.updateSettings` —— 设置页写回与脏值归一；
/// 以及「老用户短数组升级」「`.picadata` 只覆盖前 95 项，不改本槽」两个升级前提。
///
/// ## 18 计划后的夹具约束
///
/// 冷读第一行按「磁盘原始长度 + 226 版本章」判读布局：写盘夹具必须是
/// 227 项 + 盖当前章；`readDataFromJson` 只接受 227 + 当前章（S6）。
/// 177/179 项旧数组保留作**升级输入**（规则 ①②③），不改成 227。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqlite3/open.dart';

import 'support/settings_test_handle_cleanup.dart';

/// `UserDataTransfer.import` 会通过 F2 根租约读取「应用支持目录」（生产里就是
/// `App.dataPath`）。把支持目录指向本用例的 dataPath，避免
/// `MissingPluginException`，并保证导入写的受管根与断言对象是同一份文件。
class _Paths extends PathProviderPlatform {
  _Paths(this.dataPath, this.cachePath);

  final String dataPath;
  final String cachePath;

  @override
  Future<String?> getApplicationSupportPath() async {
    await Directory(dataPath).create(recursive: true);
    return dataPath;
  }

  @override
  Future<String?> getApplicationCachePath() async {
    await Directory(cachePath).create(recursive: true);
    return cachePath;
  }
}

Uint8List _package(List<String> settings) {
  final bytes = utf8.encode(jsonEncode(settings));
  return Uint8List.fromList(ZipEncoder()
      .encode(Archive()..addFile(ArchiveFile('appdata', bytes.length, bytes))));
}

/// 当前布局默认数组：227 项 + 226 盖当前版本章 `'1'`。
List<String> _currentLayoutDefaults() {
  final values = List<String>.of(Appdata().settings);
  values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return values;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  final previousStore = SharedPreferencesStorePlatform.instance;
  PathProviderPlatform? previousPaths;
  var pathsInstalled = false;

  setUpAll(() async {
    // `.picadata` 导入会打开收藏组 store（sqlite）：Windows 上必须显式加载
    // 仓库自带的 sqlite3.dll，否则导入直接以 store_open_failed 失败。
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
    directory = await Directory.systemTemp.createTemp('pk_jm_recombine_mem_');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(
      '${directory.path}/data',
      '${directory.path}/cache',
    );
    pathsInstalled = true;
    await App.init(
      dataPathOverride: '${directory.path}/data',
      cachePathOverride: '${directory.path}/cache',
    );
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    // 每个用例从干净数据目录开始：上一例真迁移写下的
    // `settings.pre-layout-v1.bak` 若残留，本例的同名备份校验会按 §6.8 判成
    // 「内容与本次迁移源不一致」并阻断。（上一例已先关掉导入打开的句柄。）
    final dir = Directory(App.dataPath);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);
    appdata = Appdata();
    // 模拟「已完成冷读」的进程：live 的版本章与盘面一致，避免 updateSettings
    // 的 delta 把 226 的空串写回盘（那会制造「227 + 空章」阻断态）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(_currentLayoutDefaults()), flush: true);
  });

  tearDown(() async {
    // 导入会打开收藏组 store / 封面账本等句柄；不先收敛，下一例的 setUp 删数据
    // 目录会撞 Windows errno 32（见 support/settings_test_handle_cleanup.dart）。
    await closeSettingsTestDataPathHandles();
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  tearDownAll(() async {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = previousStore;
    if (pathsInstalled) PathProviderPlatform.instance = previousPaths!;
    await directory.delete(recursive: true);
  });

  List<String> readDisk() =>
      (jsonDecode(File('${App.dataPath}/settings').readAsStringSync()) as List)
          .cast<String>();

  Future<Appdata> reload() async {
    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    return loaded;
  }

  Map<String, dynamic> fixture(List<Object?> incoming) =>
      jsonDecode(jsonEncode(<String, dynamic>{
        'settings': incoming,
        'firstUse': const <String>[],
        'blockingKeywords': const <String>[],
        'favoriteTags': const <String>[],
      })) as Map<String, dynamic>;

  test('三档定义与默认：128 / 192 / 256 MiB，缺失/非法一律回落 128', () {
    // 18 计划真映射：旧 179 → 新 131。
    expect(jmRecombineMemorySettingIndex, 131);
    expect(defaultJmRecombineMemoryBytes, 128 << 20);
    expect(maximumJmRecombineMemoryBytes, 256 << 20);
    expect(JmRecombineMemoryLimit.values.map((e) => e.mib), [128, 192, 256]);
    expect(JmRecombineMemoryLimit.values.map((e) => e.bytes),
        [128 << 20, 192 << 20, 256 << 20]);
    expect(JmRecombineMemoryLimit.values.map((e) => e.value),
        ['128', '192', '256']);
    for (final limit in JmRecombineMemoryLimit.values) {
      expect(limit.label, '${limit.mib} MiB');
      expect(limit.warning, isNotEmpty);
      expect(parseJmRecombineMemoryLimit(limit.value), limit);
      expect(encodeJmRecombineMemoryLimit(limit), limit.value);
    }
    for (final raw in [null, '', '128.0', '999', 'abc', ' 192 ', 192]) {
      expect(parseJmRecombineMemoryLimit(raw), JmRecombineMemoryLimit.mib128,
          reason: 'raw=$raw');
      expect(normalizeJmRecombineMemoryLimit(raw), '128', reason: 'raw=$raw');
    }
    expect(readJmRecombineMemoryLimit(const []), JmRecombineMemoryLimit.mib128);
    expect(
        readJmRecombineMemoryLimit(
            List<String>.filled(jmRecombineMemorySettingIndex, '')),
        JmRecombineMemoryLimit.mib128);
    expect(
        readJmRecombineMemoryLimit(
            List<String>.filled(jmRecombineMemorySettingIndex + 1, '192')),
        JmRecombineMemoryLimit.mib192);
  });

  test('默认值：数组 227 项，131=128，109/140 承接旧 177/178，183 为迁移槽', () {
    final defaults = Appdata().settings;
    // 227 = 0..226；226 是布局版本章（默认空串，只由迁移写）。
    expect(defaults.length, kSettingsSlotCount);
    expect(defaults[jmRecombineMemorySettingIndex], '128');
    // 旧 177 空占位 → 新 109（下载与迁移段预留）保持空串。
    expect(defaults[109], '');
    // 旧 178（历史打开方式）→ 新 140，默认 0。
    expect(defaults[historyOpenModeSettingIndex], '0');
    // 旧 176（读日志开关）→ 新 172，默认 0。
    expect(defaults[172], '0');
    // AI 默认标签迁移槽（旧 180 → 新 183）：只钉"默认未迁移"，迁移逻辑归 AI 计划。
    expect(defaults[183], '0');
    expect(defaults[180], '[]', reason: '新 180 是提示词模板受保护槽');
  });

  test('readSettings：旧 179 项数组（052 后）迁移到 227 项，131=128 且写回盘',
      () async {
    // 179 项是**旧布局输入 fixture**（0..178，052 之后、056 之前的老盘）。
    // 保留旧长度以继续测升级；改成 227 会让迁移分支不再被触发。
    final old = Appdata().settings.take(179).toList();
    expect(old, hasLength(179));
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(old), flush: true);

    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());

    expect(loaded.settings.length, kSettingsSlotCount);
    // 旧 179 不在 179 项盘里 → 新 131 取当前默认 128（规则 ③）。
    // 注意：迁移的取值基座是**live 的当前默认数组**，旧槽缺失时直接落基座值；
    // 因此这里不能再像旧布局时代那样「先往 live 塞一个相反值」期待被覆盖。
    expect(loaded.settings[jmRecombineMemorySettingIndex], '128');
    expect(readDisk().length, kSettingsSlotCount);
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    expect(readDisk()[jmRecombineMemorySettingIndex], '128');
  });

  test('readSettings：052 之前的 177 项数组也迁移到 227 项，131=128', () async {
    // 177 项 = 0..176（旧布局，旧 177 空占位都不存在）：同样保留旧长度测升级。
    final old = Appdata().settings.take(177).toList();
    expect(old, hasLength(177));
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(old), flush: true);

    final loaded = await reload();
    expect(loaded.settings.length, kSettingsSlotCount);
    // 旧 177 空占位（源里没有）→ 新 109 预留位取默认空串。
    expect(loaded.settings[109], '');
    // 旧 178（历史打开方式，源里没有）→ 新 140 取默认 0。
    expect(loaded.settings[historyOpenModeSettingIndex], '0');
    expect(loaded.settings[jmRecombineMemorySettingIndex], '128');
    expect(readDisk(), hasLength(kSettingsSlotCount));
  });

  test('readSettings：合法档位原样保留，空串/垃圾/越界值归一为 128', () async {
    for (final (raw, expected) in [
      ('128', '128'),
      ('192', '192'),
      ('256', '256'),
      ('', '128'),
      ('999', '128'),
      ('abc', '128'),
    ]) {
      final stored = _currentLayoutDefaults()
        ..[jmRecombineMemorySettingIndex] = raw;
      await File('${App.dataPath}/settings')
          .writeAsString(jsonEncode(stored), flush: true);
      final loaded = await reload();
      expect(loaded.settings[jmRecombineMemorySettingIndex], expected,
          reason: 'readSettings 必须归一化 "$raw"');
      expect(readDisk()[jmRecombineMemorySettingIndex], expected,
          reason: '写回盘也必须归一化 "$raw"');
    }
  });

  test('readDataFromJson：按备份值覆盖，缺失/非法回落 128', () {
    for (final (incoming, expected) in [
      ('192', '192'),
      ('256', '256'),
      ('128', '128'),
      ('999', '128'),
      ('', '128'),
    ]) {
      final data = Appdata();
      // 先让内存留一个相反值，确认结果来自导入内容。
      data.settings[jmRecombineMemorySettingIndex] = '128';
      // 18 计划 S6：该路径只接受「227 项 + 226 当前章」的当前布局输入。
      final list = _currentLayoutDefaults()
        ..[jmRecombineMemorySettingIndex] = incoming;
      expect(data.readDataFromJson(fixture(list)), isTrue);
      expect(data.settings.length, kSettingsSlotCount);
      expect(data.settings[jmRecombineMemorySettingIndex], expected,
          reason: 'imported=$incoming');
    }

    // 旧布局备份（179 项）在 18 计划 S6 后**不再**能进该路径：断言拒绝而不是
    // 「缺失槽回落 128」——旧包布局判读只属于 readSettings / UserDataTransfer。
    final data = Appdata();
    data.settings[jmRecombineMemorySettingIndex] = '256';
    final before = List<String>.of(data.settings);
    final oldPack = Appdata().settings.take(179).toList();
    expect(data.readDataFromJson(fixture(oldPack)), isFalse,
        reason: 'S6：旧长度输入必须被拒绝，不得按补齐猜测布局');
    expect(data.settings, before, reason: '拒绝时不得改 live');
  });

  test('updateSettings：写回前同样归一化，盘上长度跟当前默认', () async {
    for (final (raw, expected) in [
      ('192', '192'),
      ('256', '256'),
      ('true', '128'),
      ('', '128'),
    ]) {
      appdata.settings[jmRecombineMemorySettingIndex] = raw;
      await appdata.updateSettings();
      expect(appdata.settings[jmRecombineMemorySettingIndex], expected);
      expect(readDisk()[jmRecombineMemorySettingIndex], expected);
      expect(readDisk(), hasLength(kSettingsSlotCount));
      expect(readDisk()[kSettingsLayoutVersionSlot],
          kCurrentSettingsLayoutVersion, reason: '普通写盘不得改写版本章');
    }
  });

  test('冷启动保留：写入 192 后新实例读盘仍为 192', () async {
    appdata.settings[jmRecombineMemorySettingIndex] = '192';
    await appdata.updateSettings();

    final restarted = await reload();
    expect(restarted.settings[jmRecombineMemorySettingIndex], '192');
    expect(readDisk()[jmRecombineMemorySettingIndex], '192');
  });

  test('UserDataTransfer.import：旧 .picadata 只覆盖前 95 项，不改本槽', () async {
    appdata.settings[22] = '${directory.path}/downloads';
    appdata.settings[jmRecombineMemorySettingIndex] = '192';
    await appdata.updateSettings();

    // 旧布局 95 项包：只覆盖前缀，不包含新 131（旧 179）→ 本机 192 必须保留。
    final oldPack = Appdata().settings.take(95).toList();
    final path = '${directory.path}/old95.picadata';
    await File(path).writeAsBytes(_package(oldPack));

    final result = await UserDataTransfer.import(path);
    expect(result.ok, isTrue, reason: result.message);
    expect(readDisk()[jmRecombineMemorySettingIndex], '192',
        reason: 'UserDataTransfer 只覆盖前 95 项，本槽必须原样保留');
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);

    final loaded = await reload();
    expect(loaded.settings[jmRecombineMemorySettingIndex], '192');
  });
}