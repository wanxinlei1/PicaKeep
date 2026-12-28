/// 049 号计划：`settings[aiCapabilityReadAppLogsSettingIndex]`（AI 读取应用日志）的
/// 升级/导入迁移测试（18 计划：旧布局 185 → 新布局 227，旧 176 → 新 172）。
///
/// 覆盖三条路径：启动读盘（`readSettings`）、导入配置（`readDataFromJson`）、
/// `.picadata` 导入（`UserDataTransfer.import`，只覆盖前 95 项）。
///
/// ## 18 计划后的两条硬约束（读文件先看这两条）
///
/// 1. `readSettings` 第一行会按「磁盘原始长度 + 226 版本章」判读布局。任何把
///    `Appdata().settings`（227 项默认数组、226 为空串）直接写盘的夹具，都会被
///    判成「227 + 空章」阻断态；测试夹具必须写**当前布局盘**（227 + 盖当前章）。
/// 2. `readDataFromJson` 只接受「227 项 + 226 == 当前版本章」（计划 S6 守卫）；
///    旧长度数组一律 `return false` 且不改 live、不写盘。本文件保留旧长度输入
///    只为**证明拒绝行为**，不再用它测补齐。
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
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqlite3/open.dart';

import 'support/settings_test_handle_cleanup.dart';

/// `UserDataTransfer.import` 会通过 F2 根租约读取「应用支持目录」（生产里就是
/// `App.dataPath`）。本文件原本只给了 `App.init(dataPathOverride:)`，没有装
/// path_provider 平台实现，所以 `getApplicationSupportDirectory` 会抛
/// `MissingPluginException`；把支持目录指向与 `App.dataPath` 同一个路径，
/// 保证导入写的「受管根」就是本用例真正检查的那一份。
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
///
/// 18 计划后**不能**直接把 `Appdata().settings` 写盘：它的 226 是空串，会被冷读
/// 判成「227 + 空章」阻断态（计划 §6.2 表第 7 行）。所有「要一个当前布局盘」的
/// 夹具都从这里取，保证盘面可判读。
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
    directory = await Directory.systemTemp.createTemp('pk_app_logs_setting_');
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
    // 当前布局盘（227 + '1'）：避免 setUp 本身制造「227 + 空章」阻断态。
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

  test('默认值：数组 227 项，172 是新增且默认关闭，143 探索缓存仍在位', () {
    // 18 计划真映射：旧 176（049 新增）→ 新 172；旧 175（探索缓存）→ 新 143。
    expect(aiCapabilityReadAppLogsSettingIndex, 172);
    expect(aiCapabilitySettingIndex('read_app_logs'), 172);
    final defaults = Appdata().settings;
    // 227 = 0..226；226 是布局版本章（默认空串，只由迁移写）。
    expect(defaults.length, kSettingsSlotCount);
    expect(defaults[aiCapabilityReadAppLogsSettingIndex], '0');
    expect(defaults[exploreCachePolicySettingIndex], '0');
  });

  test('readSettings：旧 179 项数组迁移到 227 项 + "1"，172=0 且写回盘', () async {
    // 179 项是**旧布局输入 fixture**（0..178，052 之后、056 之前的老盘）。
    // 保留旧长度是因为这里要测「旧盘 → 当前布局」迁移；把它改成 227 会让迁移
    // 分支不再被触发，测不到升级路径。
    final old = Appdata().settings.take(179).toList();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(old), flush: true);

    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());

    expect(loaded.settings.length, kSettingsSlotCount);
    expect(loaded.settings[aiCapabilityReadAppLogsSettingIndex], '0');
    expect(readDisk().length, kSettingsSlotCount);
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    expect(readDisk()[aiCapabilityReadAppLogsSettingIndex], '0');
  });

  test('readDataFromJson：旧 179 项配置被布局守卫拒绝（S6），不改 live 不写盘', () {
    // 179 项仍是旧布局输入：18 计划 S6 起该路径只接受 227 + 当前章，
    // 因此这里断言的是**拒绝**语义，而不再断言「补齐到当前长度」。
    final old = Appdata().settings.take(179).toList();
    final diskBefore =
        File('${App.dataPath}/settings').readAsStringSync();
    final data = Appdata();
    final before = List<String>.of(data.settings);
    final ok = data.readDataFromJson(<String, dynamic>{
      'settings': old,
      'firstUse': const <Object?>[],
      'blockingKeywords': const <Object?>[],
      'favoriteTags': const <Object?>[],
    });
    expect(ok, isFalse, reason: 'S6：旧长度输入必须被拒绝，不得按补齐猜测布局');
    expect(data.settings, before, reason: '拒绝时不得改 live');
    expect(File('${App.dataPath}/settings').readAsStringSync(), diskBefore,
        reason: '拒绝时不写盘');

    // 正向锁：当前布局输入（227 + 当前章）仍能导入，并把脏值归一化。
    final incoming = _currentLayoutDefaults()
      ..[aiCapabilityReadAppLogsSettingIndex] = 'true';
    final okCurrent = data.readDataFromJson(<String, dynamic>{
      'settings': incoming,
      'firstUse': const <Object?>[],
      'blockingKeywords': const <Object?>[],
      'favoriteTags': const <Object?>[],
    });
    expect(okCurrent, isTrue);
    expect(data.settings[aiCapabilityReadAppLogsSettingIndex], '0');
  });

  test('UserDataTransfer.import：旧 179 项包不影响 172 开关，readSettings 归一为 0',
      () async {
    // 先让磁盘走一次正常迁移（旧 179 → 227 + '1'），这样导入是在当前布局盘上
    // 合并；若跳过这步，导入提交会在一份「227 + 空章」盘上工作（计划 S6 阻断）。
    final oldDisk = Appdata().settings.take(179).toList();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(oldDisk), flush: true);
    appdata = Appdata();
    await appdata.readSettings(await SharedPreferences.getInstance());
    final path = '${directory.path}/old176.picadata';
    await File(path).writeAsBytes(_package(oldDisk));

    final result = await UserDataTransfer.import(path);
    expect(result.ok, isTrue, reason: result.message);
    // 导入只覆盖前 95 项：172 属于未授权高号槽，保持本机（默认 '0'）。
    expect(readDisk().length, kSettingsSlotCount);
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);

    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    expect(loaded.settings[aiCapabilityReadAppLogsSettingIndex], '0');
    expect(readDisk()[aiCapabilityReadAppLogsSettingIndex], '0');
  });

  test('updateSettings / readDataFromJson 对 172 的脏值归一为 0', () async {
    // updateSettings 的 live 必须先带上当前章：症状是 delta 把 226 的空串写回盘，
    // 之后的冷读会命中「227 + 空章」阻断。setUp 已写当前布局盘，这里让 live 与
    // 盘面一致（模拟正常冷读后的进程）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    appdata.settings[aiCapabilityReadAppLogsSettingIndex] = 'true';
    await appdata.updateSettings();
    expect(appdata.settings[aiCapabilityReadAppLogsSettingIndex], '0');
    expect(readDisk()[aiCapabilityReadAppLogsSettingIndex], '0');

    final data = Appdata();
    final incoming = _currentLayoutDefaults()
      ..[aiCapabilityReadAppLogsSettingIndex] = 'garbage';
    final ok = data.readDataFromJson(<String, dynamic>{
      'settings': incoming,
      'firstUse': const <Object?>[],
      'blockingKeywords': const <Object?>[],
      'favoriteTags': const <Object?>[],
    });
    expect(ok, isTrue);
    expect(data.settings[aiCapabilityReadAppLogsSettingIndex], '0');
  });

  test('UserDataTransfer.import：本机该开关为默认关闭时导入旧包仍保持关闭', () async {
    // 当前布局盘（227 + '1'）：绝不能拿 Appdata().settings 直接写盘（226 为空）。
    final diskWithOff = _currentLayoutDefaults()
      ..[aiCapabilityReadAppLogsSettingIndex] = '0';
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(diskWithOff), flush: true);
    appdata = Appdata();
    await appdata.readSettings(await SharedPreferences.getInstance());
    final path = '${directory.path}/old176b.picadata';
    await File(path).writeAsBytes(
      _package(Appdata().settings.take(179).toList()),
    );

    final result = await UserDataTransfer.import(path);
    expect(result.ok, isTrue, reason: result.message);
    expect(readDisk()[aiCapabilityReadAppLogsSettingIndex], '0');
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
  });
}