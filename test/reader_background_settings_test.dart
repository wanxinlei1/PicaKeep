/// 059 · 阅读器背景色（`settings[81]`）的持久化 / 归一化 / 升级 / 导入测试。
///
/// 覆盖本项目踩过的三条读写路径：
/// * `Appdata.readSettings` —— 启动读盘 / SharedPreferences；
/// * `Appdata.updateSettings` —— 设置页写回与脏值归一；
/// * `Appdata.readDataFromJson` —— 「导入配置」路径（18 计划 S6 后只接受当前布局）；
/// 以及旧 0/1 不迁移、短数组补默认、`.picadata` 前缀导入覆盖。
///
/// ## 18 计划后的夹具约束
///
/// 冷读第一行按「磁盘原始长度 + 226 版本章」判读布局：写盘夹具必须是
/// 227 项 + 盖当前章（否则冷读命中「227 + 空章」阻断态）；`readDataFromJson`
/// 只接受 227 + 当前章（S6）。81 属于冻结前缀，旧长度夹具仍可作迁移/短包输入。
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
import 'package:picakeep/foundation/reader_background.dart';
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

/// 当前布局默认数组夹具：227 项 + 226 盖当前版本章 `'1'`。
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
    directory = await Directory.systemTemp.createTemp('pk_reader_bg_');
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
    // 每个用例从干净数据目录开始：残留的迁移备份会被 §6.8 判成同名冲突而阻断。
    final dir = Directory(App.dataPath);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);
    appdata = Appdata();
    // 模拟「已完成冷读」的进程：live 的版本章与盘面一致，避免普通提交把 226 的
    // 空串写回盘（会制造「227 + 空章」阻断态）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(_currentLayoutDefaults()), flush: true);
  });

  tearDown(() async {
    // 导入会打开收藏组 store / 封面账本等句柄；不先收敛，下一例删数据目录会撞
    // Windows errno 32（见 support/settings_test_handle_cleanup.dart）。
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
    final stored = _currentLayoutDefaults();
    while (stored.length <= index) {
      stored.add('');
    }
    stored[index] = value;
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

  test('默认值：81 = 2（跟随深色），旧 0/1 不入默认数组之外', () {
    expect(readerBackgroundSettingIndex, 81);
    final defaults = Appdata().settings;
    expect(defaults[readerBackgroundSettingIndex], '2');
    expect(ReaderBackgroundSetting.parse(defaults[readerBackgroundSettingIndex])
        .mode, ReaderBackgroundMode.followDark);
    // 81 属于冻结前缀：只断言本档与相邻旧档仍在原位，不写死数组长度。
    expect(defaults[80], '1');
    expect(defaults[82], '111111');
  });

  test('旧值不迁移：盘上 0/1 读回仍是 0/1（白/黑）', () async {
    for (final raw in ['0', '1']) {
      await writeDiskWith(readerBackgroundSettingIndex, raw);
      final loaded = Appdata();
      await loaded.readSettings(await SharedPreferences.getInstance());
      expect(loaded.settings[readerBackgroundSettingIndex], raw,
          reason: '旧用户 "$raw" 必须原样保留，不得迁移成 2');
      expect(readDisk()[readerBackgroundSettingIndex], raw,
          reason: '归一化不得把旧值写回成 2');
    }
  });

  test('readSettings：合法值规范写回，非法/空值回落 2', () async {
    for (final (raw, expected) in [
      ('1', '1'),
      ('2', '2'),
      ('3', '3'),
      ('4:#aabbcc', '4:#AABBCC'),
      ('0:#aabbcc', '0:#AABBCC'),
      ('9', '2'),
      ('', '2'),
      ('4:#GGHHII', '4'),
    ]) {
      await writeDiskWith(readerBackgroundSettingIndex, raw);
      final loaded = Appdata();
      await loaded.readSettings(await SharedPreferences.getInstance());
      expect(loaded.settings[readerBackgroundSettingIndex], expected,
          reason: 'readSettings 必须归一化 "$raw"');
      expect(readDisk()[readerBackgroundSettingIndex], expected,
          reason: 'readSettings 的 settingsChanged 路径应把规范值写回盘：$raw');
    }
  });

  test('updateSettings：写回前同样归一化', () async {
    appdata = Appdata();
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    appdata.settings[readerBackgroundSettingIndex] = '4:#aabbcc';
    await appdata.updateSettings();
    expect(appdata.settings[readerBackgroundSettingIndex], '4:#AABBCC');
    expect(readDisk()[readerBackgroundSettingIndex], '4:#AABBCC');

    appdata.settings[readerBackgroundSettingIndex] = 'x';
    await appdata.updateSettings();
    expect(appdata.settings[readerBackgroundSettingIndex], '2');
    expect(readDisk()[readerBackgroundSettingIndex], '2');
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion, reason: '普通写盘不得改写版本章');
  });

  test('冷启动：自定义色与旧 0/1 都原样保留', () async {
    for (final raw in ['4:#112233', '0', '1']) {
      await writeDiskWith(readerBackgroundSettingIndex, raw);
      final restarted = Appdata();
      await restarted.readSettings(await SharedPreferences.getInstance());
      expect(restarted.settings[readerBackgroundSettingIndex], raw);
      expect(readDisk()[readerBackgroundSettingIndex], raw);
    }
  });

  test('短数组（81 项 = 0..80）升级：81 拿到默认 2 并写回', () async {
    // 81 项是**旧布局/极短数组输入 fixture**：保留短长度以测补齐迁移。
    final short = Appdata().settings.take(81).toList();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(short), flush: true);
    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    // 旧 81 不在源里 → 新 81 取迁移基座（当前默认数组）的默认值 2。
    expect(loaded.settings[readerBackgroundSettingIndex], '2');
    expect(readDisk()[readerBackgroundSettingIndex], '2');
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
  });

  test('readDataFromJson（导入配置）：归一化且 settings[22] 特例不回退', () {
    for (final (raw, expected) in [
      ('1', '1'),
      ('0', '0'),
      ('3', '3'),
      ('4:#aabbcc', '4:#AABBCC'),
      ('garbage', '2'),
    ]) {
      final data = Appdata();
      data.settings[22] = 'D:/local-download';
      // 先让内存留一个相反值，确认结果来自**导入内容**而不是残留。
      data.settings[readerBackgroundSettingIndex] = raw == '0' ? '1' : '0';
      // 18 计划 S6：该路径只接受「227 项 + 226 当前章」。
      final incoming = __stamp(List<Object?>.from(Appdata().settings)
        ..[readerBackgroundSettingIndex] = raw
        ..[22] = 'Z:/imported-download');
      expect(data.readDataFromJson(fixture(incoming)), isTrue);
      expect(data.settings[readerBackgroundSettingIndex], expected,
          reason: '导入路径必须与 readSettings 用同一个归一化函数（"$raw"）');
      expect(data.settings[22], 'D:/local-download',
          reason: '既有的 22 号下载目录特例不得回退');
    }
  });

  test('readDataFromJson：短包被 S6 守卫拒绝，完整空串回落 2', () {
    final local = Appdata();
    local.settings[readerBackgroundSettingIndex] = '1';
    // 18 计划 S6 起，旧长度包**不能**再走该路径（返回 false、不改 live）。
    final shortPack = List<Object?>.from(Appdata().settings).take(81).toList();
    expect(local.readDataFromJson(fixture(shortPack)), isFalse,
        reason: 'S6：旧长度输入必须被拒绝，不得按补齐猜测布局');
    expect(local.settings[readerBackgroundSettingIndex], '1',
        reason: '拒绝时不得改 live');

    // 完整当前布局的包、81 槽显式为空串 → 归一化为 2。
    final explicitEmpty = __stamp(List<Object?>.from(Appdata().settings)
      ..[readerBackgroundSettingIndex] = '');
    expect(local.readDataFromJson(fixture(explicitEmpty)), isTrue);
    expect(local.settings[readerBackgroundSettingIndex], '2');
  });

  test('UserDataTransfer.import：81 在前缀内会被包覆盖，旧包 >=82 项回白/黑',
      () async {
    for (final (raw, expected) in [
      ('1', '1'),
      ('0', '0'),
      ('3', '3'),
    ]) {
      // 本机先选自定义/跟随，确认导入确实覆盖了盘上的 81。
      await writeDiskWith(readerBackgroundSettingIndex, '2');
      appdata = Appdata();
      await appdata.readSettings(await SharedPreferences.getInstance());
      // 包：当前布局（227 + '1'），81 写包内值。81 属于导入前缀 0..94。
      final pack = _currentLayoutDefaults()
        ..[readerBackgroundSettingIndex] = raw;
      final path = '${directory.path}/pack-$raw.picadata';
      await File(path).writeAsBytes(_package(pack));

      final result = await UserDataTransfer.import(path);
      expect(result.ok, isTrue, reason: result.message);
      expect(readDisk()[readerBackgroundSettingIndex], expected,
          reason: '81 属于导入前缀 0..94，包会覆盖它（既有语义）');

      final loaded = Appdata();
      await loaded.readSettings(await SharedPreferences.getInstance());
      expect(loaded.settings[readerBackgroundSettingIndex], expected);
    }
  });

  test('UserDataTransfer.import：短于 82 项的包不覆盖本机 81', () async {
    await writeDiskWith(readerBackgroundSettingIndex, '4:#112233');
    appdata = Appdata();
    await appdata.readSettings(await SharedPreferences.getInstance());
    // 旧布局 81 项包（0..80）：不含 81 号槽，必须保留本机值。
    final oldPack = Appdata().settings.take(81).toList();
    final path = '${directory.path}/old81.picadata';
    await File(path).writeAsBytes(_package(oldPack));

    final result = await UserDataTransfer.import(path);
    expect(result.ok, isTrue, reason: result.message);
    expect(readDisk()[readerBackgroundSettingIndex], '4:#112233',
        reason: '包内没有 81 号槽时，本机值必须原样保留');

    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    expect(loaded.settings[readerBackgroundSettingIndex], '4:#112233');
  });
}

/// 给当前布局数组补版本章（`readDataFromJson` 的 S6 入口要求 226 == 当前章）。
List<Object?> __stamp(List<Object?> values) {
  values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return values;
}