/// 052 · 历史点击打开方式（`settings[historyOpenModeSettingIndex]`）的
/// 持久化 / 归一化 / 升级 / 导入测试。
///
/// 18 计划：旧布局 185 → 新布局 227，本槽旧 178 → 新 140。
///
/// 覆盖三条读写路径（本项目踩过的坑：只接一条会出现"导入后不生效"）：
/// * `Appdata.readSettings` —— 启动读盘 / SharedPreferences；
/// * `Appdata.readDataFromJson` —— 「导入配置」路径；
/// * `Appdata.updateSettings` —— 设置页写回与脏值归一；
/// 以及「老用户短数组升级拿默认值」「`.picadata` 导入不覆盖该槽」两个升级前提。
///
/// ## 18 计划后的夹具约束
///
/// 冷读第一行按「磁盘原始长度 + 226 版本章」判读布局：写盘夹具必须是
/// 227 项 + 盖当前章（否则冷读命中「227 + 空章」阻断态）；`readDataFromJson`
/// 只接受 227 + 当前章（S6）。179 项旧数组保留作**升级输入**，不改成 227。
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
    directory = await Directory.systemTemp.createTemp('pk_history_open_mode_');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(
      '${directory.path}/data',
      '${directory.path}/cache',
    );
    pathsInstalled = true;
    await App.init(
        dataPathOverride: '${directory.path}/data',
        cachePathOverride: '${directory.path}/cache');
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

  Future<List<String>> writeDiskWith(int index, String value) async {
    final stored = _currentLayoutDefaults()..[index] = value;
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(stored), flush: true);
    return stored;
  }

  Map<String, dynamic> fixture(List<Object?> incoming) =>
      jsonDecode(jsonEncode(<String, dynamic>{
        'settings': incoming,
        'firstUse': const <String>[],
        'blockingKeywords': const <String>[],
        'favoriteTags': const <String>[],
      })) as Map<String, dynamic>;

  test('默认值：数组 227 项，140 默认 0，109/131 分别承接旧 177/179', () {
    // 18 计划真映射：旧 178（打开方式）→ 新 140；旧 177 空占位 → 新 109（预留）；
    // 旧 179（JM 重组内存）→ 新 131。
    expect(historyOpenModeSettingIndex, 140);
    expect(jmRecombineMemorySettingIndex, 131);
    final defaults = Appdata().settings;
    // 227 = 0..226；226 是布局版本章（只由迁移写）。
    expect(defaults.length, kSettingsSlotCount);
    expect(defaults[historyOpenModeSettingIndex], historyOpenModeDetailFirst);
    // 旧 177 是中位空占位：新 109 是「下载与迁移」段预留位，默认空串。
    expect(defaults[109], '');
    expect(defaults[jmRecombineMemorySettingIndex], '128');
    // 相邻旧批设置仍在（探索缓存 143 / 读日志开关 172），证明确实按区划落位。
    expect(defaults[143], '0');
    expect(defaults[172], '0');
  });

  test('readSettings：合法三档原样保留，非法值归一为 0', () async {
    for (final (raw, expected) in [
      ('2', '2'),
      ('1', '1'),
      ('0', '0'),
      ('bogus', '0'),
      ('9', '0'),
    ]) {
      await writeDiskWith(historyOpenModeSettingIndex, raw);
      final loaded = Appdata();
      await loaded.readSettings(await SharedPreferences.getInstance());
      expect(loaded.settings[historyOpenModeSettingIndex], expected,
          reason: 'readSettings 必须归一化 "$raw"');
    }
  });

  test('readDataFromJson（导入配置）：同样归一，且结果来自导入内容', () async {
    for (final (raw, expected) in [
      ('2', '2'),
      ('1', '1'),
      ('0', '0'),
      ('garbage', '0'),
    ]) {
      final data = Appdata();
      // 先让内存留一个相反值，确认结果来自**导入内容**而不是残留。
      data.settings[historyOpenModeSettingIndex] = raw == '2' ? '0' : '2';
      // 18 计划 S6：该路径只接受「227 项 + 226 当前章」的当前布局输入。
      final incoming = _currentLayoutDefaults()
        ..[historyOpenModeSettingIndex] = raw;
      expect(data.readDataFromJson(fixture(incoming)), isTrue);
      expect(data.settings[historyOpenModeSettingIndex], expected,
          reason: '导入路径必须与 readSettings 用同一个归一化函数（"$raw"）');
    }
  });

  test('旧用户短数组（179 项）升级：140 拿到 0、131 拿到 128 并写回盘', () async {
    // 179 项 = 0..178（052 之后的旧布局长度）：这是**旧输入** fixture，保留旧长度
    // 以继续测「旧盘 → 当前布局」升级，不随当前长度上浮。
    final short = Appdata().settings.take(179).toList();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(short), flush: true);
    // 让内存里先有个"错"的值，确认升级不是沿用内存残留。
    final loaded = Appdata();
    loaded.settings[historyOpenModeSettingIndex] = '2';
    await loaded.readSettings(await SharedPreferences.getInstance());
    expect(loaded.settings.length, kSettingsSlotCount);
    expect(loaded.settings[historyOpenModeSettingIndex],
        historyOpenModeDetailFirst);
    // 旧 179（JM 重组内存）不在 179 项盘里 → 新 131 取当前默认 128（规则 ③）。
    expect(loaded.settings[jmRecombineMemorySettingIndex], '128');
    expect(readDisk().length, kSettingsSlotCount);
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    expect(readDisk()[historyOpenModeSettingIndex], historyOpenModeDetailFirst);
    expect(readDisk()[jmRecombineMemorySettingIndex], '128');
  });

  test('盘上空串/脏值：readSettings 后内存与盘上都是 0', () async {
    for (final raw in ['', 'true']) {
      await writeDiskWith(historyOpenModeSettingIndex, raw);
      final loaded = Appdata();
      await loaded.readSettings(await SharedPreferences.getInstance());
      expect(loaded.settings[historyOpenModeSettingIndex],
          historyOpenModeDetailFirst);
      expect(
          readDisk()[historyOpenModeSettingIndex], historyOpenModeDetailFirst);
    }
  });

  test('updateSettings：写回前同样归一化', () async {
    appdata.settings[historyOpenModeSettingIndex] = 'true';
    await appdata.updateSettings();
    expect(appdata.settings[historyOpenModeSettingIndex],
        historyOpenModeDetailFirst);
    expect(readDisk()[historyOpenModeSettingIndex], historyOpenModeDetailFirst);
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion, reason: '普通写盘不得改写版本章');
  });

  test('冷启动保留（设置层代理）：写入 2 后新实例读盘仍为 2', () async {
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeAsk;
    await appdata.updateSettings();

    final restarted = Appdata();
    await restarted.readSettings(await SharedPreferences.getInstance());
    expect(restarted.settings[historyOpenModeSettingIndex], historyOpenModeAsk);
    expect(readDisk()[historyOpenModeSettingIndex], historyOpenModeAsk);
  });

  test('UserDataTransfer.import：旧 .picadata 不覆盖本档', () async {
    // 本机选择「每次询问」并落盘。
    await writeDiskWith(historyOpenModeSettingIndex, historyOpenModeAsk);
    appdata = Appdata();
    await appdata.readSettings(await SharedPreferences.getInstance());
    // 导一份老包：内容取 179 项（旧布局，不包含旧 179 号槽；导入只覆盖前 95 项）。
    final oldPack = Appdata().settings.take(179).toList();
    final path = '${directory.path}/old179.picadata';
    await File(path).writeAsBytes(_package(oldPack));

    final result = await UserDataTransfer.import(path);
    expect(result.ok, isTrue, reason: result.message);
    expect(readDisk()[historyOpenModeSettingIndex], historyOpenModeAsk,
        reason: 'UserDataTransfer 只覆盖前 95 项，本档必须原样保留');

    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    expect(loaded.settings[historyOpenModeSettingIndex], historyOpenModeAsk);
  });
}