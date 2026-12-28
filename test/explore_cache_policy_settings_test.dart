/// 探索页缓存策略（`settings[exploreCachePolicySettingIndex]`）的持久化与归一化测试。
///
/// 18 计划：旧布局 185 → 新布局 227，本槽旧 175 → 新 143。
///
/// 覆盖**两条**读写路径（这是本项目踩过的坑：只接一条会出现"导入后不生效"）：
/// * `Appdata.readSettings` —— 启动读盘 / SharedPreferences；
/// * `Appdata.readDataFromJson` —— 「导入配置」路径。
///
/// 以及"旧用户短数组升级能拿到默认值并被写回"这个升级前提。
///
/// ## 18 计划后的夹具约束
///
/// 冷读第一行按「磁盘原始长度 + 226 版本章」判读布局，因此「要一份当前布局盘」
/// 的夹具必须写 227 项 + 盖当前章；`readDataFromJson` 只接受 227 + 当前章
/// （S6 守卫），旧长度数组用于**升级/拒绝**用例。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// 当前布局默认数组：227 项 + 226 盖当前版本章 `'1'`。
///
/// 18 计划后不能直接把 `Appdata().settings` 写盘：226 是空串，冷读会判成
/// 「227 + 空章」阻断态（计划 §6.2 表第 7 行）。
List<String> _currentLayoutDefaults() {
  final values = List<String>.of(Appdata().settings);
  values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return values;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  final previousStore = SharedPreferencesStorePlatform.instance;

  setUpAll(() async {
    directory =
        await Directory.systemTemp.createTemp('pk_explore_cache_policy_');
    await App.init(
        dataPathOverride: '${directory.path}/data',
        cachePathOverride: '${directory.path}/cache');
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    appdata = Appdata();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(_currentLayoutDefaults()), flush: true);
  });

  tearDownAll(() async {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = previousStore;
    await directory.delete(recursive: true);
  });

  List<String> readDisk() =>
      (jsonDecode(File('${App.dataPath}/settings').readAsStringSync()) as List)
          .cast<String>();

  test('下标与默认值：143 是探索段唯一活槽，默认关闭，数组 227 项', () {
    // 18 计划真映射：旧 175（探索缓存）→ 新 143（探索与搜索段首槽）。
    expect(exploreCachePolicySettingIndex, 143);
    final defaults = Appdata().settings;
    // 227 = 0..226；226 是布局版本章。
    expect(defaults.length, kSettingsSlotCount);
    expect(defaults[exploreCachePolicySettingIndex], exploreCachePolicyOff);
    // 探索与搜索段只有 143 一个在用槽，144/145 是段尾预留：证明它落在段首，
    // 而不是插在别的模块中间（插队违反 057 R12 的分区规则）。
    expect(defaults[144], '');
    expect(defaults[145], '');
    // 相邻段位：历史打开方式（140，旧 178）与新能力开关（172，旧 176）都在，
    // 说明本槽是按区划落位、不是"追加在末尾"。
    expect(defaults[140], '0');
    expect(defaults[172], '0');
  });

  test('归一化：只认精确的三档，其余一律回落关闭', () {
    expect(normalizeExploreCachePolicy('0'), '0');
    expect(normalizeExploreCachePolicy('1'), '1');
    expect(normalizeExploreCachePolicy('2'), '2');
    for (final value in [null, '', '3', '-1', '1 ', ' 1', 'true', 'session']) {
      expect(normalizeExploreCachePolicy(value), exploreCachePolicyOff,
          reason: '非法值 "$value" 必须回落关闭，不能把默认状态意外打开');
    }
  });

  test('保活判定：只有关闭档不算保活', () {
    expect(exploreCachePolicyKeepsAlive(exploreCachePolicyOff), isFalse);
    expect(exploreCachePolicyKeepsAlive(exploreCachePolicySession), isTrue);
    // 档位 2 在本计划内等同档位 1 —— 也必须算保活（否则三档里有一档什么都不做）。
    expect(exploreCachePolicyKeepsAlive(exploreCachePolicyPersistent), isTrue);
    expect(exploreCachePolicyKeepsAlive(null), isFalse);
    expect(exploreCachePolicyKeepsAlive('junk'), isFalse);
  });

  test('readSettings 路径：非法值归一为关闭，合法值原样保留', () async {
    for (final (raw, expected) in [
      ('2', '2'),
      ('1', '1'),
      ('0', '0'),
      ('bogus', '0'),
      ('9', '0'),
    ]) {
      final stored = _currentLayoutDefaults()
        ..[exploreCachePolicySettingIndex] = raw;
      await File('${App.dataPath}/settings')
          .writeAsString(jsonEncode(stored), flush: true);
      final loaded = Appdata();
      await loaded.readSettings(await SharedPreferences.getInstance());
      expect(loaded.settings[exploreCachePolicySettingIndex], expected,
          reason: 'readSettings 必须归一化 "$raw"');
    }
  });

  test('readDataFromJson 导入路径：非法值同样归一为关闭', () async {
    Map<String, dynamic> fixture(List<Object?> incoming) =>
        jsonDecode(jsonEncode(<String, dynamic>{
          'settings': incoming,
          'firstUse': const <String>[],
          'blockingKeywords': const <String>[],
          'favoriteTags': const <String>[],
        })) as Map<String, dynamic>;

    for (final (raw, expected) in [
      ('2', '2'),
      ('garbage', '0'),
    ]) {
      final data = Appdata();
      // 先让内存里留一个相反的值，确认结果来自**导入内容**而不是残留。
      data.settings[exploreCachePolicySettingIndex] = raw == '2' ? '0' : '2';
      // 18 计划 S6：该路径只接受「227 项 + 226 当前章」，夹具必须是当前布局。
      final incoming = _currentLayoutDefaults()
        ..[exploreCachePolicySettingIndex] = raw;
      expect(data.readDataFromJson(fixture(incoming)), isTrue);
      expect(data.settings[exploreCachePolicySettingIndex], expected,
          reason: '导入路径必须与 readSettings 用同一个归一化函数（"$raw"）');
    }
  });

  test('旧用户的短数组升级：新项拿到默认值并被写回盘', () async {
    // 179 项是**旧布局输入 fixture**（0..178，056 之前的老盘）：保留旧长度以继续
    // 测「旧盘 → 当前布局」升级；改成 227 会让迁移分支不再被触发。
    final short = Appdata().settings.take(179).toList();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(short), flush: true);
    // 让内存里先有个"错"的值，确认升级不是沿用内存残留。
    final loaded = Appdata();
    loaded.settings[exploreCachePolicySettingIndex] = '2';
    await loaded.readSettings(await SharedPreferences.getInstance());
    expect(loaded.settings.length, kSettingsSlotCount);
    expect(
        loaded.settings[exploreCachePolicySettingIndex], exploreCachePolicyOff);
    expect(readDisk().length, kSettingsSlotCount);
    expect(readDisk()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion);
    expect(readDisk()[exploreCachePolicySettingIndex], exploreCachePolicyOff);
  });

  test('删除该项后重开：回落默认关闭，不崩、不留空', () async {
    final without = _currentLayoutDefaults()
      ..[exploreCachePolicySettingIndex] = '';
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(without), flush: true);
    final loaded = Appdata();
    await loaded.readSettings(await SharedPreferences.getInstance());
    expect(
        loaded.settings[exploreCachePolicySettingIndex], exploreCachePolicyOff);
    expect(readDisk()[exploreCachePolicySettingIndex], exploreCachePolicyOff);
  });

  test('档位变更广播：通知计数自增，监听者收到一次', () {
    var hits = 0;
    void listener() => hits++;
    exploreCachePolicyVersion.addListener(listener);
    addTearDown(() => exploreCachePolicyVersion.removeListener(listener));
    final before = exploreCachePolicyVersion.value;
    notifyExploreCachePolicyChanged();
    expect(exploreCachePolicyVersion.value, before + 1);
    expect(hits, 1);
  });
}