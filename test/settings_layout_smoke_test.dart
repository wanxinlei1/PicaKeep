/// 18 计划阶段三 §6.4 第 5 条：**设置页冒烟测试**。
///
/// 验收语义：设置页各改一项 → 真实写盘 → 重启（重新 `readSettings`）→ 值保持。
/// 本文件按**新布局索引**断言，并在用例名/注释里标出旧索引，覆盖跨模块的代表性
/// 槽位；每个用例都额外断言布局仍是「231 项 + 版本章 `'2'`」。
///
/// ## 为什么走真实 `Appdata.readSettings` / `updateSettings` + 真实文件
///
/// 本条验收的价值在于「写盘链路 + 重启读回」：`updateSettings` 经
/// `SettingsCommitCoordinator.captureSnapshotDelta` 只提交本次改动、与磁盘权威
/// 合并后再原子写；`readSettings` 是唯一冷读入口（含布局判读/归一化）。
/// mock 掉任何一个都会把「谁覆盖谁」换成测试自己的实现，等于不测。
///
/// ## 夹具与「重启」的模拟
///
/// * `App.dataPath` / `cachePath` 是 `late final`，一个 isolate 只能初始化一次，
///   所以 `App.init(dataPathOverride:)` 放 `setUpAll`，每个用例由 `setUp` 清空
///   数据根并重写一份「当前布局」磁盘夹具（231 项 + 226 == `'2'`）；
/// * prefs 用 `SharedPreferences.setMockInitialValues` 的 InMemory store；
///   「重启」= `SettingsCommitCoordinator.debugResetAllPathState()` +
///   `SharedPreferences.resetStatic()`（保留 InMemory 镜像数据）+ 新建
///   `Appdata()` 重新 `readSettings`——等价于进程重启后 prefs/磁盘都还在；
/// * Windows 上删临时目录可能因句柄未释放失败（errno 32），清理一律 try/catch
///   吞掉：清理失败不能污染断言结论，系统会兜底回收临时目录。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ── 公共夹具 / 工具 ─────────────────────────────────────────────────────────

String _settingsPath() => '${App.dataPath}/settings';

/// 「当前布局」磁盘夹具：231 项默认值 + 226 盖当前章 `'2'`。
///
/// 18 计划后不能直接把 `Appdata().settings` 写盘：它的 226 是空串，冷读会判成
/// 「231 + 空章」阻断态（计划 §6.2 表第 7 行）。本文件模拟的是「已完成迁移的
/// 老用户盘」，正是冒烟要覆盖的起点。
List<String> _currentLayoutFixture() {
  final values = List<String>.of(Appdata.defaultSettingsValues);
  values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return values;
}

List<String> _readDiskSettings() {
  final decoded = jsonDecode(File(_settingsPath()).readAsStringSync());
  expect(decoded, isA<List<dynamic>>(), reason: '磁盘设置必须仍是 JSON 数组');
  return (decoded as List<dynamic>).cast<String>();
}

Future<void> _writeDiskSettings(List<String> values) =>
    File(_settingsPath()).writeAsString(jsonEncode(values), flush: true);

/// 一次「冷启动」：新建 `Appdata` 并真实读盘（等价于进程启动后的 `readSettings`）。
Future<Appdata> _coldStart() async {
  final data = Appdata();
  await data.readSettings(await SharedPreferences.getInstance());
  return data;
}

/// 模拟进程重启：清协调器路径态与 prefs 单例缓存（保留 InMemory 镜像数据），
/// 再新建 `Appdata` 走真实 `readSettings`。
Future<Appdata> _restart() async {
  SettingsCommitCoordinator.debugResetAllPathState();
  SharedPreferences.resetStatic();
  return _coldStart();
}

/// 布局终态断言：live 与磁盘都是 231 项 + 版本章 `'2'`。
void _expectCurrentLayout(Appdata data) {
  expect(data.settings.length, kSettingsSlotCount);
  expect(data.settings[kSettingsLayoutVersionSlot],
      kCurrentSettingsLayoutVersion);
  final disk = _readDiskSettings();
  expect(disk.length, kSettingsSlotCount);
  expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_layout_smoke_');
    // `App.dataPath` / `App.cachePath` 都是 `late final`：一个 isolate 只能
    // 初始化一次。数据目录与缓存目录都指向本次临时根，绝不碰真实用户目录。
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
    // 逐项容错清空数据根（Windows 句柄未释放时 recursive delete 会抛 errno 32）。
    final dataDir = Directory(App.dataPath);
    try {
      await dataDir.create(recursive: true);
      await for (final entity in dataDir.list(followLinks: false)) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {
          // 残留文件由下一用例显式重写；不影响本文件断言对象。
        }
      }
    } catch (_) {}
    await _writeDiskSettings(_currentLayoutFixture());
  });

  tearDown(() {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
  });

  tearDownAll(() async {
    // 用 tearDownAll 而不是 addTearDown：临时根在 setUpAll 创建、被所有用例共享
    //（`App.dataPath` 只能初始化一次）。清理失败一律吞掉，不污染测试结论。
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  // ══════════════════════════════════════════════════════════════════════
  // A. 应用设置 app_settings：删除行为（新 101 / 旧 105）
  // ══════════════════════════════════════════════════════════════════════

  test('A app_settings 删除行为（新 101 / 旧 105）：改一项 → 写盘 → 重启保持', () async {
    expect(deleteBehaviorSettingIndex, 101, reason: '新布局索引 = 101');
    expect(oldIndexOfNewSettingSlot(deleteBehaviorSettingIndex), 105,
        reason: '反向表：新 101 承载旧 105 的值');
    // 取值来自 foundation/trash.dart 的 deleteBehaviorTrash / Permanent。
    expect(_currentLayoutFixture()[deleteBehaviorSettingIndex], 'trash');

    final data = await _coldStart();
    expect(data.settings[deleteBehaviorSettingIndex], 'trash');
    data.settings[deleteBehaviorSettingIndex] = 'permanent';
    await data.updateSettings();

    expect(_readDiskSettings()[deleteBehaviorSettingIndex], 'permanent',
        reason: 'updateSettings 必须真实写盘');
    final restarted = await _restart();
    expect(restarted.settings[deleteBehaviorSettingIndex], 'permanent',
        reason: '重启 readSettings 后必须保持（归一化只认 trash/permanent）');
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // F6. 操作队列通知 4 个扩展槽（227..230）：改值 → 写盘 → 重启保持
  // ══════════════════════════════════════════════════════════════════════

  test('F6 操作队列通知四槽：改值 → 写盘 → 重启保持（默认关/关/2000/0）',
      () async {
    // 出厂默认值断言（57 计划 §3.2：计数行关、单条文案关、停留 2000ms、偏移 0）。
    final fixture = _currentLayoutFixture();
    expect(fixture[operationQueueShowCountsSettingIndex], '0');
    expect(fixture[operationQueueShowSingleTextSettingIndex], '0');
    expect(fixture[operationQueueCompletedRetentionSettingIndex], '2000');
    expect(fixture[operationQueueBottomOffsetSettingIndex], '0');

    final data = await _coldStart();
    expect(data.settings.length, kSettingsSlotCount, reason: '231 项');
    data.settings[operationQueueShowCountsSettingIndex] = '1';
    data.settings[operationQueueShowSingleTextSettingIndex] = '1';
    data.settings[operationQueueCompletedRetentionSettingIndex] = '5000';
    data.settings[operationQueueBottomOffsetSettingIndex] = '16';
    await data.updateSettings();
    _expectCurrentLayout(data);

    final disk = _readDiskSettings();
    expect(disk[operationQueueShowCountsSettingIndex], '1');
    expect(disk[operationQueueShowSingleTextSettingIndex], '1');
    expect(disk[operationQueueCompletedRetentionSettingIndex], '5000');
    expect(disk[operationQueueBottomOffsetSettingIndex], '16');

    final restarted = await _restart();
    expect(restarted.settings[operationQueueShowCountsSettingIndex], '1');
    expect(restarted.settings[operationQueueShowSingleTextSettingIndex], '1');
    expect(
        restarted.settings[operationQueueCompletedRetentionSettingIndex], '5000');
    expect(restarted.settings[operationQueueBottomOffsetSettingIndex], '16');

    // 归一化：白名单外的时长脏值在写盘/冷读时回落 2000。
    restarted.settings[operationQueueCompletedRetentionSettingIndex] = '9999';
    await restarted.updateSettings();
    expect(
        _readDiskSettings()[operationQueueCompletedRetentionSettingIndex],
        '2000',
        reason: '白名单外时长在写盘前归一化回默认 2000');
    _expectCurrentLayout(restarted);
  });

  test('B reading_settings 阅读宽度（新 127 / 旧 116）：滑到 1400px → 写盘 → 重启保持',
      () async {
    expect(readerMaxDisplayWidthSettingIndex, 127,
        reason: '新布局索引 = 127（旧 116）');
    expect(_currentLayoutFixture()[readerMaxDisplayWidthSettingIndex], '980');

    final data = await _coldStart();
    // 设置页滑块写的就是 `v.round().toString()`（reading_settings.dart）。
    data.settings[readerMaxDisplayWidthSettingIndex] = '1400';
    await data.updateSettings();

    expect(_readDiskSettings()[readerMaxDisplayWidthSettingIndex], '1400');
    final restarted = await _restart();
    expect(restarted.settings[readerMaxDisplayWidthSettingIndex], '1400',
        reason: '阅读宽度是裸字符串槽，冷读不得改写它');
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // C. AI 设置 ai_settings_page：思考开关（新 187 / 旧 146）
  // ══════════════════════════════════════════════════════════════════════

  test('C ai_settings_page 思考开关（新 187 / 旧 146）：关掉 → 写盘 → 重启保持', () async {
    expect(aiThinkingEnabledSettingIndex, 187,
        reason: '新布局索引 = 187（旧 146）');
    expect(_currentLayoutFixture()[aiThinkingEnabledSettingIndex], '1');

    final data = await _coldStart();
    data.settings[aiThinkingEnabledSettingIndex] = '0';
    await data.updateSettings();

    expect(_readDiskSettings()[aiThinkingEnabledSettingIndex], '0');
    final restarted = await _restart();
    expect(restarted.settings[aiThinkingEnabledSettingIndex], '0');
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // D. 下载设置 download_settings / pixiv_download_root：
  //    Pixiv 专属下载目录（新 146 / 旧 152）
  // ══════════════════════════════════════════════════════════════════════

  test('D download_settings Pixiv 下载目录（新 146 / 旧 152）：改路径 → 写盘 → 重启保持',
      () async {
    expect(pixivDownloadDirSettingIndex, 146,
        reason: '新布局索引 = 146（旧 152）');
    expect(_currentLayoutFixture()[pixivDownloadDirSettingIndex], '');

    final data = await _coldStart();
    const rootPath = '/smoke/pixiv-root';
    data.settings[pixivDownloadDirSettingIndex] = rootPath;
    await data.updateSettings();

    expect(_readDiskSettings()[pixivDownloadDirSettingIndex], rootPath);
    final restarted = await _restart();
    expect(restarted.settings[pixivDownloadDirSettingIndex], rootPath,
        reason: '下载根只在 readDataFromJson 里 trim；readSettings 必须原样保留');
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // E. 探索设置 explore_settings：探索页缓存策略（新 143 / 旧 175）
  // ══════════════════════════════════════════════════════════════════════

  test('E explore_settings 缓存策略（新 143 / 旧 175）：切到跨重启档 → 写盘 → 重启保持',
      () async {
    expect(exploreCachePolicySettingIndex, 143,
        reason: '新布局索引 = 143（旧 175）');
    expect(_currentLayoutFixture()[exploreCachePolicySettingIndex],
        exploreCachePolicyOff);

    final data = await _coldStart();
    data.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    await data.updateSettings();

    expect(_readDiskSettings()[exploreCachePolicySettingIndex],
        exploreCachePolicyPersistent);
    final restarted = await _restart();
    expect(restarted.settings[exploreCachePolicySettingIndex],
        exploreCachePolicyPersistent);
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // A（续）. 应用设置：压缩包默认密码（新 112 / 旧 108）
  // ══════════════════════════════════════════════════════════════════════

  test('A app_settings 压缩包默认密码（新 112 / 旧 108）：加一条密码 → 写盘 → 重启保持',
      () async {
    expect(archiveDefaultPasswordsSettingIndex, 112,
        reason: '新布局索引 = 112');
    expect(oldIndexOfNewSettingSlot(archiveDefaultPasswordsSettingIndex), 108,
        reason: '反向表：新 112 承载旧 108 的值');
    expect(_currentLayoutFixture()[archiveDefaultPasswordsSettingIndex], '[]');

    final data = await _coldStart();
    const encoded = '["smoke-pass"]';
    data.settings[archiveDefaultPasswordsSettingIndex] = encoded;
    await data.updateSettings();

    expect(_readDiskSettings()[archiveDefaultPasswordsSettingIndex], encoded,
        reason: '密码列表是 JSON 字符串，写盘不得被重新编码');
    final restarted = await _restart();
    expect(restarted.settings[archiveDefaultPasswordsSettingIndex], encoded,
        reason: '冷读只解码给 ArchivePasswordStore，不得回写槽值');
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // A（续）. 应用设置 / 本地库：来源视图（新 100 / 旧 104）
  // ══════════════════════════════════════════════════════════════════════

  test('A app_settings 本地库来源视图（新 100 / 旧 104）：切到聚合 → 写盘 → 重启保持',
      () async {
    expect(localLibraryViewSettingIndex, 100, reason: '新布局索引 = 100');
    expect(oldIndexOfNewSettingSlot(localLibraryViewSettingIndex), 104,
        reason: '反向表：新 100 承载旧 104 的值');
    expect(_currentLayoutFixture()[localLibraryViewSettingIndex], 'local');

    final data = await _coldStart();
    data.settings[localLibraryViewSettingIndex] = 'aggregate';
    await data.updateSettings();

    expect(_readDiskSettings()[localLibraryViewSettingIndex], 'aggregate');
    final restarted = await _restart();
    expect(restarted.settings[localLibraryViewSettingIndex], 'aggregate',
        reason: 'normalizeLocalLibraryView 认 aggregate/remote，必须原样保留');
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // B（续）. 阅读设置：漫画高清模式（新 128 / 旧 159）
  // ══════════════════════════════════════════════════════════════════════

  test('B reading_settings 漫画高清模式（新 128 / 旧 159）：打开 → 写盘 → 重启保持',
      () async {
    expect(readerHighQualityComicSettingIndex, 128,
        reason: '新布局索引 = 128');
    expect(oldIndexOfNewSettingSlot(readerHighQualityComicSettingIndex), 159,
        reason: '反向表：新 128 承载旧 159 的值');
    expect(_currentLayoutFixture()[readerHighQualityComicSettingIndex], '0');

    final data = await _coldStart();
    data.settings[readerHighQualityComicSettingIndex] = '1';
    await data.updateSettings();

    expect(_readDiskSettings()[readerHighQualityComicSettingIndex], '1');
    final restarted = await _restart();
    expect(restarted.settings[readerHighQualityComicSettingIndex], '1',
        reason: 'normalizeReaderHighQualityComic 只认 "1"，写盘后必须保持');
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // C（续）. AI 设置：服务商模板（新 173 / 旧 127）
  // ══════════════════════════════════════════════════════════════════════

  test('C ai_settings_page 服务商模板（新 173 / 旧 127）：填模板 → 写盘 → 重启保持',
      () async {
    expect(aiProviderTemplateSettingIndex, 173,
        reason: '新布局索引 = 173');
    expect(oldIndexOfNewSettingSlot(aiProviderTemplateSettingIndex), 127,
        reason: '反向表：新 173 承载旧 127 的值');
    expect(_currentLayoutFixture()[aiProviderTemplateSettingIndex], '');

    final data = await _coldStart();
    const template = 'smoke-provider-template';
    data.settings[aiProviderTemplateSettingIndex] = template;
    await data.updateSettings();

    expect(_readDiskSettings()[aiProviderTemplateSettingIndex], template);
    final restarted = await _restart();
    expect(restarted.settings[aiProviderTemplateSettingIndex], template,
        reason: '服务商模板是裸字符串槽，冷读不得改写');
    _expectCurrentLayout(restarted);
  });

  // ══════════════════════════════════════════════════════════════════════
  // H. 版本槽 226：任何普通 updateSettings 都不会改它
  // ══════════════════════════════════════════════════════════════════════

  test('H 版本槽 226：连续多次普通写盘只写本次改动槽，版本章恒为当前章 "2"', () async {
    final data = await _coldStart();
    final before = _readDiskSettings();
    expect(before[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion,
        reason: '用例起点：磁盘已是当前布局');

    // 连续做多次「设置页改一项」的普通写盘，每次只改一个前缀槽（35 = 缓存上限）。
    for (final value in <String>['300', '301', '302']) {
      data.settings[35] = value;
      await data.updateSettings();
      expect(data.settings[kSettingsLayoutVersionSlot],
          kCurrentSettingsLayoutVersion,
          reason: 'updateSettings 不得改 live 的版本槽');
      final disk = _readDiskSettings();
      expect(disk.length, kSettingsSlotCount);
      expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion,
          reason: '普通写盘入口不得写版本槽 226（版本章只有迁移模块能写）');
      expect(disk[35], value);
    }

    // 强断言：与冷读后快照逐槽比较，本轮写盘只有 35 发生变化——226 不在其中。
    final after = _readDiskSettings();
    final changed = <int>[];
    for (var i = 0; i < kSettingsSlotCount; i++) {
      if (before[i] != after[i]) changed.add(i);
    }
    expect(changed, <int>[35],
        reason: '普通 updateSettings 必须只提交本次改动槽，'
            '版本槽 226 不得进入任何补丁');

    final restarted = await _restart();
    _expectCurrentLayout(restarted);
    expect(restarted.settings[35], '302');
  });
}