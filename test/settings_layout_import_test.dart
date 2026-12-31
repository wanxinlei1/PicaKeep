/// 18 计划阶段三第 3 项（计划 §6.4 第 3 条 / A5）：**旧备份导入兼容**测试。
///
/// ## 覆盖范围
///
/// | 分组 | 计划条款 | 内容 |
/// |---|---|---|
/// | 0 | §6.3 步骤 2.4 / M3 | 覆盖判据只用「原始长度 + 索引查表」；包布局判读分支 |
/// | A | A5① / A5⑥ | 95 项短包：108/137/191 **保本机**（M3 核心）、221 HEAD 同包语义、前缀覆盖、details 覆盖项数 |
/// | B | A5② | 181 项旧包：白名单三槽按旧 172/173/174 映射生效；前缀 / 22·13·90·91 / 221 旧 171 |
/// | C | A5② | 185 项旧包：221 由旧 171 重建；旧 159/160/165 → 新 128/129/130 的**取值视图**映射 |
/// | D | §6.2 / §6.5 | 186 项旧包：引导标记在取值视图里 185 → 223、不落新 185；真实导入侧不写 223/185 |
/// | E | A5③ / A5⑤ | 227+`'1'` 导出→导入 roundtrip；226 **不进导入 patch** |
/// | F | §6.2 补充规则 ⑤ / A5④ | `227+''` / 损坏 JSON / 顶层非 List / 元素非字符串 / 187..226 / >227 → 设置不导入 + 本机字节不变 |
/// | G | G13 / G14 | 保护表键集 `{22,13,90,91}`；「下载存储路径不随导入改变」 |
/// | H | 2026-12-30 | AI 设置（160..194）导入：旧包按旧索引映射恢复普通槽；标签族
///   180/181/182/183 走 commitPromptTagPatch；192/193/194 对旧包保本机 |
///
/// ## 为什么走真实 `UserDataTransfer.import`
///
/// 本条验收的语义是「**原始包长度**决定包里有没有某项，取值走新布局视图」（M3），
/// 而这条链路的两个关键实现点都在生产代码里：
/// 1. `_importSettings` 的 `importedRawLen` + `settingsPackageCoversNewSlot`；
/// 2. `_commitSettingsPatch` 经**真实** `SettingsCommitCoordinator` 合并、归一化
///    `_normalizeImportedHighSlots`（221 派生、白名单三槽值域归一化）后落盘。
/// 任何 mock 都会把「谁覆盖谁」换成测试自己写的实现，等于不测。因此本文件全部
/// 走真实 `.picadata` 压缩包 + 真实文件 IO + 真实协调器。
///
/// ## 两个已知语义点（与计划文字的字面差异，已在测试名/注释中标明）
///
/// 1. **新 128/129/130（阅读器图像组）不参与导入**：导入白名单是
///    `kUserDataImportableHighSettings`（108/137 + AI 160..194 + 操作队列），
///    `settings_layout_map.dart`
///    也写明「导入侧不读也不写」引导标记 223。因此真实导入对旧 159/160/165、
///    旧 185 的处理是「保本机」；它们在**取值视图**（`mapImportedSettingsToCurrentLayout`）
///    里的映射仍是 165→130 / 159→128 / 160→129 / 185→223，本文件分别覆盖两侧。
/// 2. **226 不导入**：生产常态下本机与包内章都是 `'1'`，两者相同无法区分「有没有写」。
///    可观测证明用人工夹具：本机章取 `'a1'`，若实现把包内 226 写进 patch，落盘就会
///    变成 `'1'`；断言最终仍为 `'a1'`（E 组）。
///
/// ## Windows 环境注意事项
///
/// 导入 ≥76 项的包会带上前缀 75（数据源模式）→ 生产实现走
/// `LocalFavoriteGroupService.requestManagedDataRootSwitch`，从而打开
/// `App.dataPath` 下的 SQLite 句柄。若不先收敛句柄，删临时目录会撞 Windows
/// `errno 32`（本机已知环境问题，见 `test/support/settings_test_handle_cleanup.dart`）。
/// 所以：
/// * `App.dataPath` 是 `late final`，一个 isolate 只能初始化一次 → 全部用例共享
///   同一个临时根，每个用例在 `setUp` 里**逐项容错**清空数据根；
/// * 每个用例另建独立的包目录（`case_N`），用 `addTearDown` 容错删除；
/// * `tearDown` 里的句柄收敛失败**吞掉**：本文件不依赖「删除临时目录成功」，
///   失败只可能让下一例少清掉几个 DB 文件，不应掩盖断言结论（用户明确要求）。
library;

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
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library_settings.dart'
    show localComicPathsSettingIndex, originalDownloadDirSettingIndex;
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/settings_layout_migration.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/settings_test_handle_cleanup.dart';

// ══════════════════════════════════════════════════════════════════════════
// 公共夹具 / 工具
// ══════════════════════════════════════════════════════════════════════════

/// 让 `App.init` 的 support 目录与 `App.dataPath` 对齐到同一个临时根。
///
/// 生产实现里 `getCurrentManagedDataRoot()` 用 support 目录，而
/// `SettingsCommitCoordinator` 用 `App.dataPath`；两者不一致时导入会先按不同
/// 「数据根」登记路径状态、并在切根时触发 busy/blocked。测试里把它们钉在同一根。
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

String _settingsPath() => p.join(App.dataPath, 'settings');

List<String> _defaults() => List<String>.of(Appdata.defaultSettingsValues);

/// 本机「当前布局」夹具：227 项 + 226 盖 `'1'`，并写入一批**可识别的本机值**。
///
/// 挑选原则：
/// * 白名单三槽（108/137/191）与默认值不同 → 95 短包若不生效，「保本机」断言才有鉴别力；
/// * 221 写「现代字段」（pixiv/komiic/custom 的 enabled、automaticCheckIn）——这些字段
///   无法出现在旧前缀 82/63/67/68/77 里，正是 M3 回归里最容易被整份映射擦掉的部分；
/// * 标签族四槽（180/181/182/183）与 AI 普通槽都写非默认值 → 95 短包「保本机」与
///   旧包含法模板时的「按包恢复」两侧都有鉴别力；
/// * 其余非 AI 高区哨兵（143/140/131/200/128/129/130/205/223）写非默认值 →
///   任何「白名单外被覆盖」都能被定位。
List<String> _localFixture() {
  final values = _defaults();
  values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;

  // 前缀受保护四槽（G14）：22 本应用下载目录、13 强制登录、90 原应用下载目录、
  // 91 本地漫画路径列表。包内会写不同的值，导入后必须仍是这些本机值。
  values[downloadDirectorySettingIndex] = '/local/download';
  values[requireAuthOnResumeSettingIndex] = '1';
  values[originalDownloadDirSettingIndex] = '/local/original';
  values[localComicPathsSettingIndex] = '["/local/comics"]';

  // 白名单三槽：与默认值不同。
  values[jmDownloadImageEncodingSettingIndex] =
      JmDownloadImageEncoding.losslessPng.value; // 默认 jpeg-original100
  values[favoriteQueryDisplayOrderSettingIndex] =
      FavoriteQueryDisplayOrder.sourceTypeContent.value; // 默认 type-content-source
  values[aiChineseReasoningSettingIndex] = '1'; // 默认 '0'

  // 221：现代派生槽。短包（≤95）只能由上一份权威「回填非 legacy 字段」，
  // 这是 HEAD `_normalizeImportedHighSlots` 的口径，也是 M3 的鉴别点。
  values[comicSourceSettingsIndex] = _localComicSourceJson();

  // 标签族四槽：本机值刻意与旧包里的值（模板 = 包内标签 / 181 = '0' /
  // 182 = '0' / 183 = '1'）不同 → 合法模板包导入后必须按包恢复（走标签族提交）。
  values[aiPromptTemplatesSettingIndex] = '[{"name":"本机标签","prompt":"本机提示词"}]';
  values[aiPromptTagsLongTermSettingIndex] = '1';
  values[aiPromptTemplatesInitializedSettingIndex] = '1';
  values[settingsPromptDefaultsMigrationSlot] = '0';

  // AI 普通槽哨兵（160..194 除标签族）：与默认值/旧包值不同 →
  // 95 短包「保本机」、旧包（旧 120..149 等映射）「按包恢复」两侧都可鉴别。
  values[aiCapabilitySearchOnlineSettingIndex] = '1';
  values[aiCapabilityDownloadComicSettingIndex] = '1';
  values[aiCapabilityGetComicDetailSettingIndex] = '1';
  values[aiCapabilitySearchByImageSettingIndex] = '1';
  values[aiProviderTemplateSettingIndex] = 'deepseek';
  values[aiBaseUrlSettingIndex] = 'https://local.example/v1';
  values[aiApiKeySettingIndex] = 'local-api-key';
  values[aiModelIdSettingIndex] = 'local-model';
  values[aiModelParamsSettingIndex] = '{"temperature":0.1}';
  values[aiModelSupportsVisionSettingIndex] = '1';
  values[aiOcrConfigSettingIndex] = '{"enabled":true,"type":"vision",'
      '"baseUrl":"https://local-ocr","apiKey":"local-ocr-key","modelId":"ocr-model"}';
  values[aiMaxToolRoundsSettingIndex] = '12';
  values[aiIndexBarMaxTicksSettingIndex] = '24';
  values[aiThinkingEnabledSettingIndex] = '0';
  values[aiShowReasoningSettingIndex] = '0';
  values[aiPersistentCardDismissedSettingIndex] = '1';
  values[aiAutoDownloadEnabledSettingIndex] = '1';
  values[aiToolRunFoldSettingIndex] = '0';
  values[aiCapabilityJsSourceSettingIndex] = '1';
  values[aiJsSourceKeysSettingIndex] = '["custom_js_local"]';

  // 其余非 AI 高区哨兵（不属于白名单/保护表）。
  values[exploreCachePolicySettingIndex] = '2'; // 默认 '0'
  values[aiCapabilityReadAppLogsSettingIndex] = '1'; // AI 槽（旧 176），默认 '0'
  values[historyOpenModeSettingIndex] = '1'; // 默认 '0'
  values[jmRecombineMemorySettingIndex] = JmRecombineMemoryLimit.mib192.value;
  values[coverMotionEnabledSettingIndex] = '0'; // 默认 '1'
  values[showAiTabSettingIndex] = '1'; // 默认 '0'
  values[readerHighQualityComicSettingIndex] = '1'; // 默认 '0'
  values[readerHighQualityIllustSettingIndex] = '0'; // 默认 '1'
  values[readerImagePipelineSettingIndex] = _localPipelineJson();
  values[205] = 'local-reserved-205'; // 封面动效段预留槽（不在白名单）
  values[kSettingsGuideCompletionSlot] = 'local-guide-223'; // 223 = 引导标记落点
  values[aiIndexUserOnlySettingIndex] = '0'; // 185 = AI 消息索引槽（默认 '1'）

  // 57 计划扩展槽四槽（227..230）：与默认值不同 → 旧 227 包不得覆盖它们，
  // 231 新包才可覆盖；「保本机 / 生效」两侧都有鉴别力。
  values[operationQueueShowCountsSettingIndex] = '1'; // 默认 '0'
  values[operationQueueShowSingleTextSettingIndex] = '1'; // 默认 '0'
  values[operationQueueCompletedRetentionSettingIndex] = '5000'; // 默认 '2000'
  values[operationQueueBottomOffsetSettingIndex] = '16'; // 默认 '0'
  return values;
}

/// 本机 221 的漫画源配置（现代 JSON）。
String _localComicSourceJson() => ComicSourceSettings(
      enabled: <String, bool>{
        'picacg': true,
        'ehentai': false,
        'jm': true,
        'nhentai': true,
        'pixiv': false,
        'komiic': false,
        'custom_sample': false,
      },
      defaultSearchSource: 'ehentai',
      pageOrder: <String, List<String>>{
        'favorites': <String>['jm', 'picacg'],
      },
      pageVisibility: <String, bool>{
        'favorites/ehentai': false,
      },
      automaticCheckIn: <String, bool>{'jm': true},
    ).encode();

/// 本机 130 的阅读器图像管线策略（schema 2，`previewFirst` 可识别）。
String _localPipelineJson() => const ReaderImagePipelineSettings(
      comic: ReaderDisplayMode.previewFirst,
      illust: ReaderDisplayMode.sharpFirst,
      largeImagePolicy: ReaderLargeImagePolicy.strictOriginal,
      legacyComic: '0',
      legacyIllust: '1',
    ).encode();

/// 包内 165（新 130）的阅读器图像管线策略（与本机相反，便于鉴别）。
String _packagePipelineJson() => const ReaderImagePipelineSettings(
      comic: ReaderDisplayMode.sharpFirst,
      illust: ReaderDisplayMode.previewFirst,
      largeImagePolicy: ReaderLargeImagePolicy.safeWhole,
      legacyComic: '1',
      legacyIllust: '0',
    ).encode();

/// 包内 171（新 221）的漫画源配置：仅用于「长包由派生槽 JSON 重建」的分支。
String _packageComicSourceJson() => ComicSourceSettings(
      enabled: <String, bool>{'ehentai': false},
      defaultSearchSource: 'ehentai',
      pageOrder: <String, List<String>>{
        'favorites': <String>['jm', 'ehentai'],
      },
      automaticCheckIn: <String, bool>{'jm': true},
    ).encode();

/// 旧布局 185 项默认值：由新布局默认数组按真映射**反推**。
///
/// 用反推而不是手写 185 行，映射表改了夹具自动跟着改；映射表本身的正确性由
/// `test/settings_layout_map_test.dart` 校验（这里不复制第二份映射真相）。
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

/// 指定历史长度的旧布局数组（旧语义默认值 + 旧位置）。
List<String> _legacyFixture(int length) {
  expect(length, inInclusiveRange(1, kSettingsLegacyLayoutLength),
      reason: '只用于构造 ≤185 的旧布局夹具；186 用 guideMarker 参数追加');
  return List<String>.of(_legacyDefaults().take(length));
}

/// 旧布局包的前缀统一填成**与本机不同**的值，用来证明「前缀 0..94 全部按包覆盖」。
///
/// 75 保持 `'0'`（数据源模式 currentOnly）：导入会走真实根切换；
/// 63/67/68/77/82 是旧版漫画源字段（221 的 legacy 输入），刻意写成可解析值。
void _fillPackagePrefix(List<String> pkg) {
  for (var i = 0; i < kSettingsLayoutPrefixLength; i++) {
    pkg[i] = 'pkg-$i';
  }
  pkg[1] = 'dd';
  pkg[63] = 'jm';
  pkg[67] = 'jm,picacg';
  pkg[68] = 'picacg';
  pkg[75] = managedDataSourceModeCurrentOnly;
  pkg[77] = '禁漫主页,picacg';
  // 旧 82 = 来源启用位掩码（picacg/ehentai/jm/htmanga/nhentai…）：
  // '111110' = 前四源开、nhentai 关。具体位序见 `ComicSourceSettings.fromSettings`。
  pkg[82] = '111110';
}

/// 95 项短包：只有前缀 0..94，没有任何高区项（旧 95..184 全缺）。
List<String> _shortPackage95() {
  final pkg = _legacyFixture(kPicacomicSettingsPrefixLength);
  _fillPackagePrefix(pkg);
  return pkg;
}

/// 构造长度为 [length]（>171）的旧布局包，并埋入白名单 / 派生 / 受保护 / 非白名单
/// 高区的可识别值。
///
/// 旧索引一律从反向表取（`oldIndexOfNewSettingSlot`），不手写第二份映射；
/// 反向表等于 172/173/174/171 等历史值这一点由分组 0 的断言固定。
List<String> _legacyPackageAtLength(
  int length, {
  required String comicSourceJson,
  bool withReaderGroup = false,
  String? guideMarker,
}) {
  expect(length, greaterThan(171));
  // 186 盘 = 旧布局 185 项 + 旧索引 185 的引导标记；`_legacyFixture` 只接受 ≤185。
  final pkg = length == kSettingsLegacyWithGuideMarkerLength
      ? (_legacyFixture(kSettingsLegacyLayoutLength)..add(''))
      : _legacyFixture(length);
  expect(pkg, hasLength(length));
  _fillPackagePrefix(pkg);

  int oldOf(int newIndex) => oldIndexOfNewSettingSlot(newIndex)!;
  final oldComicSource = oldOf(comicSourceSettingsIndex);
  pkg[oldComicSource] = comicSourceJson;

  // 白名单三槽的旧位置（旧 172/173/174）：按原始长度生效。
  pkg[oldOf(jmDownloadImageEncodingSettingIndex)] =
      JmDownloadImageEncoding.losslessPng.value;
  pkg[oldOf(favoriteQueryDisplayOrderSettingIndex)] =
      FavoriteQueryDisplayOrder.sourceTypeContent.value;
  pkg[oldOf(aiChineseReasoningSettingIndex)] = '1';

  // 标签族旧位置（旧 132/137/180）：模板用**合法** JSON（含 prompt）→ 走
  // commitPromptTagPatch 按包恢复；182='0'、183='1' 与本地夹具区分。
  pkg[oldOf(aiPromptTemplatesSettingIndex)] =
      '[{"name":"包内标签","prompt":"包内提示词"}]';
  pkg[oldOf(aiPromptTemplatesInitializedSettingIndex)] = '0';
  pkg[oldOf(settingsPromptDefaultsMigrationSlot)] = '1';

  // 其余非白名单高区：如果实现错误地整份导入，本机这些槽会被改。
  // （AI 槽 172 旧 176 除外：它在白名单里，按 `_legacyDefaults()` 的 '0' 覆盖。）
  for (final newIndex in <int>[
    exploreCachePolicySettingIndex,
    historyOpenModeSettingIndex,
    jmRecombineMemorySettingIndex,
    coverMotionEnabledSettingIndex,
  ]) {
    final old = oldIndexOfNewSettingSlot(newIndex);
    if (old != null && old < length) pkg[old] = 'pkg-old-$old';
  }

  if (withReaderGroup) {
    // 旧 159/160/165（阅读器图像组）：只在取值视图里映射到新 128/129/130。
    pkg[oldOf(readerHighQualityComicSettingIndex)] = '1';
    pkg[oldOf(readerHighQualityIllustSettingIndex)] = '0';
    pkg[oldOf(readerImagePipelineSettingIndex)] = _packagePipelineJson();
  }

  if (guideMarker != null) {
    expect(length, kSettingsLegacyWithGuideMarkerLength,
        reason: '只有 186 盘才追加旧 185 的引导标记');
    pkg[kSettingsLegacyLayoutLength] = guideMarker;
  }
  return pkg;
}

/// 造一个 `.picadata` 包：只有一个 `appdata` 项（数组格式 settings）。
Uint8List _buildPackage(List<String> settings) =>
    _buildPackageBytes(utf8.encode(jsonEncode(settings)));

Uint8List _buildPackageBytes(List<int> appdataBytes) {
  final archive = Archive()
    ..addFile(ArchiveFile('appdata', appdataBytes.length, appdataBytes));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// 解出包内 `appdata`（或旧名的 `settings`）数组，或指定的扩展设置副本。
List<String> _packageSettings(Uint8List packageBytes, {String entry = 'appdata'}) {
  final archive = ZipDecoder().decodeBytes(packageBytes);
  final item = archive.files.firstWhere(
    (file) =>
        file.isFile &&
        (file.name == entry || (entry == 'appdata' && file.name == 'settings')),
    orElse: () => throw StateError('包内没有 $entry'),
  );
  final decoded = jsonDecode(utf8.decode(item.content as List<int>));
  return (decoded as List<dynamic>).cast<String>();
}

/// 磁盘 settings 解码（**直接读文件**，不经内存 / readSettings）。
List<String> _readDiskSettings() {
  final raw = File(_settingsPath()).readAsStringSync();
  final decoded = jsonDecode(raw);
  expect(decoded, isA<List<dynamic>>(), reason: '磁盘设置必须仍是 JSON 数组');
  return (decoded as List<dynamic>).cast<String>();
}

/// 写入本机磁盘权威，并让 live 与盘面一致（模拟已完成冷读的进程）。
Future<void> _writeLocalDisk(List<String> settings) async {
  appdata.settings = List<String>.of(settings);
  final file = File(_settingsPath());
  await file.parent.create(recursive: true);
  await file.writeAsString(jsonEncode(settings), flush: true);
}

/// 导入一份设置包，返回真实导入结果。
Future<UserDataTransferResult> _importPackage(
  List<String> settings, {
  required String name,
}) {
  final path = p.join(_packageDir!.path, '$name.picadata');
  return File(path)
      .writeAsBytes(_buildPackage(settings), flush: true)
      .then((_) => UserDataTransfer.import(path));
}

/// 非 AI 的「高区槽必须保本机」统一断言（旧包/短包共用）。
///
/// AI 槽（160..194）不再在此列：短包用 [expectAiSlotsKept]、旧包用
/// [expectLegacyAiSlotsRestored] 分别断言。
void _expectNonAiHighSlotsKept(List<String> settings, List<String> local) {
  const slots = <int>[
    223, // 引导完成标记落点（导入侧不导入）
    205, // 封面动效段预留槽
    227, // 57 计划扩展槽：旧包没有这些槽 → 保本机
    228,
    229,
    230,
  ];
  for (final index in <int>[
    ...slots,
    exploreCachePolicySettingIndex,
    historyOpenModeSettingIndex,
    jmRecombineMemorySettingIndex,
    coverMotionEnabledSettingIndex,
    readerHighQualityComicSettingIndex,
    readerHighQualityIllustSettingIndex,
    readerImagePipelineSettingIndex,
  ]) {
    expect(settings[index], local[index],
        reason: '高区槽 $index 不在导入白名单/保护表，导入后必须保持本机值');
  }
}

/// 95 短包 / 不含 AI 旧槽的包：全部 AI 槽（160..194）必须保留本机值。
void _expectAiSlotsKept(
  List<String> settings,
  List<String> local, {
  String? reason,
}) {
  for (var index = showAiTabSettingIndex;
      index <= aiJsSourceKeysSettingIndex;
      index++) {
    expect(settings[index], local[index],
        reason: '${reason ?? '包内没有 AI 槽 $index 的权威'} → 必须保留本机值');
  }
}

/// 旧布局包（181/185/186 项，含合法标签模板）：AI 槽按旧索引映射恢复。
///
/// * 160..191：`mapImportedSettingsToCurrentLayout` 取值 → 普通槽归一化；
///   标签族 180/181/182/183 走 `commitPromptTagPatch` 按包恢复；
/// * 192/193/194 没有旧索引来源（`oldIndexOfNewSettingSlot` 为 null）→ 保本机。
void _expectLegacyAiSlotsRestored({
  required List<String> settings,
  required List<String> pkg,
  required List<String> local,
}) {
  final layout = inspectSettingsPackageLayout(pkg);
  expect(layout, isNotNull);
  final mapped = mapImportedSettingsToCurrentLayout(
    raw: pkg,
    layout: layout!,
    base: _defaults(),
  );
  for (var index = showAiTabSettingIndex;
      index <= aiChineseReasoningSettingIndex;
      index++) {
    if (index == aiPromptTemplatesSettingIndex) {
      expect(settings[index], mapped[index],
          reason: '标签模板 180 必须按包恢复（commitPromptTagPatch）');
      continue;
    }
    expect(
      settings[index],
      normalizeAiImportedSettingValue(index, mapped[index]) ?? mapped[index],
      reason: '旧包 AI 槽 $index 必须按旧索引映射恢复并归一化',
    );
  }
  for (final index in <int>[
    aiToolRunFoldSettingIndex,
    aiCapabilityJsSourceSettingIndex,
    aiJsSourceKeysSettingIndex,
  ]) {
    expect(settings[index], local[index],
        reason: '旧包没有 AI 槽 $index 的旧索引来源 → 必须保本机（不得冲成默认）');
  }
}

/// 被拒绝的设置包统一契约：整包导入不失败（设置只是跳过）、有明确提示、
/// 本机 settings 字节与 mtime **一个都不变**、版本章不变。
Future<void> _expectSettingsSkipped({
  required Uint8List packageBytes,
  required String name,
  required List<String> expectMessage,
}) async {
  final settingsFile = File(_settingsPath());
  final beforeBytes = await settingsFile.readAsBytes();
  final beforeModified = await settingsFile.lastModified();

  final path = p.join(_packageDir!.path, '$name.picadata');
  await File(path).writeAsBytes(packageBytes, flush: true);
  final result = await UserDataTransfer.import(path);

  expect(result.ok, isTrue,
      reason: '设置被跳过不应让整包导入失败：${result.message} / ${result.details}');
  final messages = <String>[...result.details, ...result.warnings];
  for (final fragment in expectMessage) {
    expect(messages.any((line) => line.contains(fragment)), isTrue,
        reason: '必须明确提示设置未导入（期望包含「$fragment」）：$messages');
  }
  expect(await settingsFile.readAsBytes(), beforeBytes,
      reason: '被拒绝的设置包不得改写本机 settings（逐字节）');
  expect(await settingsFile.lastModified(), beforeModified,
      reason: '被拒绝的设置包不得改写本机 settings（mtime）');
  final disk = _readDiskSettings();
  expect(disk, hasLength(kSettingsSlotCount));
  expect(disk[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
}

// 每个用例独立包目录（`App.dataPath` 是 late final，无法每例换根，见文件头）。
Directory? _packageDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 导入 ≥76 项的包会触发收藏分组根切换 → 真实 sqlite3。测试进程当前目录是
  // 仓库根，Windows 版 DLL 在 `windows/`；不 override 会因加载失败让导入返回
  // ok:false，业务断言根本走不到。
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open(
      p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
    ),
  );

  late Directory root;
  var caseSequence = 0;
  final previousPathProvider = PathProviderPlatform.instance;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_layout_import_');
    PathProviderPlatform.instance = _Paths(root);
    // `App.dataPath` / `App.cachePath` 是 `late final`，一个 isolate 只能初始化
    // 一次；数据与缓存都指到临时根，绝不碰真实用户目录。
    await App.init(
      dataPathOverride: p.join(root.path, 'data'),
      cachePathOverride: p.join(root.path, 'cache'),
    );
  });

  setUp(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LogManager.clear();
    UserDataTransfer.resetIntegrationHooks();
    // 上一例可能把运行时模式改成别的值；导入是否走「根切换」由包内 75 决定，
    // ambient 模式保持 currentOnly，避免误开原应用根。
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    setManagedDataRootOverride(null);
    appdata = Appdata();

    // 逐项容错清空数据根：不依赖 `Directory.delete(recursive: true)` 成功
    //（Windows 句柄未释放时它会抛 errno 32）。
    final dataDir = Directory(App.dataPath);
    try {
      await dataDir.create(recursive: true);
      await for (final entity in dataDir.list(followLinks: false)) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {
          // 有句柄的残留文件留给系统/后续用例，不影响本文件断言对象
          //（每例都会显式重写 settings）。
        }
      }
    } catch (_) {}

    final packageDir =
        Directory(p.join(root.path, 'case_${caseSequence++}'));
    await packageDir.create(recursive: true);
    _packageDir = packageDir;
    addTearDown(() async {
      try {
        await packageDir.delete(recursive: true);
      } catch (_) {}
    });
  });

  tearDown(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    try {
      await closeSettingsTestDataPathHandles();
    } catch (_) {
      // 用户明确要求：不要依赖「删除临时目录成功」。这里吞掉收敛失败，
      // 避免一个环境性的 errno 32 把断言结论变成红色。
    }
  });

  tearDownAll(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    PathProviderPlatform.instance = previousPathProvider;
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  // ══════════════════════════════════════════════════════════════════════
  // 0. 覆盖判据 / 包布局判读（§6.3 步骤 2.4、§6.2；M3 的反向用例）
  // ══════════════════════════════════════════════════════════════════════

  group('0. 判读与覆盖判据（M3：只用原始长度 + 索引查表）', () {
    test('G13 保护表键集 = {22,13,90,91}，白名单 = 108/137 + AI 160..194（除 180/182/183）'
        ' + 操作队列四槽', () {
      expect(
        kUserDataImportProtectedSettings.keys.toSet(),
        <int>{22, 13, 90, 91},
        reason: '下载目录 22 / 强制登录 13 / 原应用下载目录 90 / 本地漫画路径 91；'
            'AI 标签族三槽不再「保留本机」，改为受保护提交导入',
      );
      final expectedHigh = <int>{
        108, 137,
        ...List<int>.generate(20, (i) => 160 + i), // 160..179
        181, // 长期开关：随标签族提交
        ...List<int>.generate(11, (i) => 184 + i), // 184..194
        227, 228, 229, 230,
      };
      expect(
        kUserDataImportableHighSettings.keys.toSet(),
        expectedHigh,
        reason: 'JM 编码 108（旧 172）/ 收藏查询顺序 137（旧 173）+ AI 普通槽 '
            '160..179、181、184..194 + 57 计划操作队列通知四槽 227..230；'
            '受保护标签槽 180/182/183 不在普通白名单',
      );
      for (final slot in <int>[180, 182, 183]) {
        expect(kUserDataImportableHighSettings.containsKey(slot), isFalse,
            reason: '受保护标签槽 $slot 只能经 commitPromptTagPatch 导入');
      }
      expect(kPicacomicSettingsPrefixLength, kSettingsLayoutPrefixLength);
      expect(kSettingsLayoutPrefixLength, 95);
      expect(downloadDirectorySettingIndex, 22);
      expect(requireAuthOnResumeSettingIndex, 13);
      expect(originalDownloadDirSettingIndex, 90);
      expect(localComicPathsSettingIndex, 91);
    });

    test('白名单三槽旧索引 = 172/173/174；221 旧索引 = 171；版本槽/预留槽无旧索引',
        () {
      expect(oldIndexOfNewSettingSlot(jmDownloadImageEncodingSettingIndex), 172);
      expect(oldIndexOfNewSettingSlot(favoriteQueryDisplayOrderSettingIndex), 173);
      expect(oldIndexOfNewSettingSlot(aiChineseReasoningSettingIndex), 174);
      expect(oldIndexOfNewSettingSlot(comicSourceSettingsIndex), 171);
      // 前缀恒等。
      expect(oldIndexOfNewSettingSlot(0), 0);
      expect(oldIndexOfNewSettingSlot(94), 94);
      // 预留槽 / 版本槽没有可导入语义；57 计划扩展槽没有旧值来源。
      expect(oldIndexOfNewSettingSlot(109), isNull);
      // 222 于 2026-12-09 按实际占用从预留区转正（更新下载渠道），反查按在用槽
      // 走正向表得到 167——那只是「正反表互逆」的结构落点，**不是**可导入的旧值：
      // 222 不在导入白名单里，且 227 旧最终包对它的覆盖判据仍为 false。
      expect(oldIndexOfNewSettingSlot(222), 167);
      expect(oldIndexOfNewSettingSlot(223), isNull);
      expect(oldIndexOfNewSettingSlot(224), isNull,
          reason: '224 已转正（漫画源「不再提示」），但没有旧索引来源');
      expect(oldIndexOfNewSettingSlot(225), isNull,
          reason: '225 已转正（系统兜底），但没有旧索引来源');
      expect(oldIndexOfNewSettingSlot(kSettingsLayoutVersionSlot), isNull);
      for (final slot in <int>[227, 228, 229, 230]) {
        expect(oldIndexOfNewSettingSlot(slot), isNull,
            reason: '57 计划扩展槽 $slot 没有旧索引来源（旧包不得覆盖）');
      }
      expect(oldIndexOfNewSettingSlot(kSettingsSlotCount), isNull,
          reason: '越界上界必须是 kSettingsSlotCount（231），不是版本槽 226');
    });

    test('95 短包对白名单/派生槽没有覆盖权（若用 mapped.length 会恒真 → M3 回归）',
        () {
      // 短包只有 0..94：旧 172/173/174/171 都在包外。
      for (final slot in <int>[
        jmDownloadImageEncodingSettingIndex,
        favoriteQueryDisplayOrderSettingIndex,
        aiChineseReasoningSettingIndex,
        comicSourceSettingsIndex,
      ]) {
        expect(
          settingsPackageCoversNewSlot(slot, 95, isFinalNewLayout: false),
          isFalse,
          reason: '95 项旧包不含新 $slot 的旧值来源，必须判「包内没有」',
        );
      }
      // 边界：旧 172 的包（172 项）仍不含旧 172（判据是 `rawLen > oldIndex`）。
      expect(
        settingsPackageCoversNewSlot(108, 172, isFinalNewLayout: false),
        isFalse,
      );
      expect(
        settingsPackageCoversNewSlot(108, 173, isFinalNewLayout: false),
        isTrue,
      );
      expect(
        settingsPackageCoversNewSlot(221, 171, isFinalNewLayout: false),
        isFalse,
      );
      expect(
        settingsPackageCoversNewSlot(221, 172, isFinalNewLayout: false),
        isTrue,
      );
      // 前缀恒等：95 项包含 0..94，不含 95。
      expect(
        settingsPackageCoversNewSlot(94, 95, isFinalNewLayout: false),
        isTrue,
      );
      expect(
        settingsPackageCoversNewSlot(95, 95, isFinalNewLayout: false),
        isFalse,
      );
      // 231 当前新包按新索引判断；版本槽 / 预留槽 / 扩展槽边界。
      expect(
        settingsPackageCoversNewSlot(221, kSettingsSlotCount,
            isFinalNewLayout: true),
        isTrue,
      );
      expect(
        settingsPackageCoversNewSlot(kSettingsLayoutVersionSlot,
            kSettingsSlotCount, isFinalNewLayout: true),
        isFalse,
      );
      expect(
        settingsPackageCoversNewSlot(109, kSettingsSlotCount,
            isFinalNewLayout: true),
        isFalse,
        reason: '109 = 原 177 空占位转预留，不得被包内默认值覆盖',
      );
      // 222 已于 2026-12-09 转正（更新下载渠道）：覆盖判据随之变为 true，
      // 但**实际导入行为不变**——它不在导入白名单 `kUserDataImportableHighSettings`
      // 里（2026-12-30 起含 AI 160..194，仍不含 222），导入侧不会写它。
      // 227 旧最终包仍按旧索引判覆盖（旧 167 在包内）。
      expect(
        settingsPackageCoversNewSlot(222, kSettingsSlotCount,
            isFinalNewLayout: true),
        isTrue,
        reason: '222 已转正，covers 按在用槽判定；导入保护靠白名单而非此判据',
      );
      expect(
        settingsPackageCoversNewSlot(222, 186, isFinalNewLayout: false),
        isTrue,
        reason: '186 旧包内旧 167 存在（空占位），结构上可覆盖——白名单仍兜底',
      );
      // 57 计划：扩展槽 227..230 对 231 新包 true、对旧 227 最终包 false。
      for (final slot in <int>[227, 228, 229, 230]) {
        expect(
          settingsPackageCoversNewSlot(slot, kSettingsSlotCount,
              isFinalNewLayout: true),
          isTrue,
          reason: '231 新包覆盖扩展槽 $slot',
        );
        expect(
          settingsPackageCoversNewSlot(slot, kSettingsLayoutPreviousSlotCount,
              isFinalNewLayout: false),
          isFalse,
          reason: '227 旧最终包不得覆盖扩展槽 $slot（保本机）',
        );
      }
      // 187..226 / 228..230 不是已知历史布局能产生的长度：防御性 false。
      for (final badLen in <int>[200, 226, 228, 229, 230]) {
        expect(
          settingsPackageCoversNewSlot(221, badLen, isFinalNewLayout: false),
          isFalse,
        );
      }
    });

    test('§6.2/§6.3 包布局判读：95/186 → 旧，227+"1" → 旧最终，227+"a1" → 过渡，'
        '231+"2" → 当前；其余 null', () {
      expect(inspectSettingsPackageLayout(_legacyFixture(95)),
          SettingsPackageLayout.legacy);
      expect(inspectSettingsPackageLayout(_legacyFixture(181)),
          SettingsPackageLayout.legacy);
      expect(inspectSettingsPackageLayout(_legacyFixture(185)),
          SettingsPackageLayout.legacy);
      expect(
          inspectSettingsPackageLayout(
              _legacyPackageAtLength(186,
                  comicSourceJson: _packageComicSourceJson(),
                  guideMarker: '1')),
          SettingsPackageLayout.legacyWithGuideMarker);

      // 231 + '2' = 当前布局（新包）。
      final finalNew = _defaults()
        ..[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
      expect(finalNew, hasLength(kSettingsSlotCount));
      expect(inspectSettingsPackageLayout(finalNew),
          SettingsPackageLayout.finalNewLayout);

      // 227 + '1' = 18 计划旧最终布局（57 计划新增识别；否则旧备份整包被跳过）。
      final previousFinal = _defaults()
          .take(kSettingsLayoutPreviousSlotCount)
          .toList()
        ..[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionV1;
      expect(previousFinal, hasLength(kSettingsLayoutPreviousSlotCount));
      expect(inspectSettingsPackageLayout(previousFinal),
          SettingsPackageLayout.previousFinalLayout);

      // 227 + 'a1' = 阶段一恒等过渡盘（构造 227 项再盖章，避免旧「185+41=226」差一错误）。
      final transition = _defaults()
          .take(kSettingsLayoutPreviousSlotCount)
          .toList()
        ..[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionIdentity;
      expect(transition, hasLength(kSettingsLayoutPreviousSlotCount));
      expect(inspectSettingsPackageLayout(transition),
          SettingsPackageLayout.transitionIdentity);

      // 未盖章 / 未知章 / 长度与章错配 / 187..226 / 228..230 / >231 → null。
      expect(
          inspectSettingsPackageLayout(
              _defaults()..[kSettingsLayoutVersionSlot] = ''),
          isNull,
          reason: '231 + 空章非法');
      expect(
          inspectSettingsPackageLayout(
              _defaults()..[kSettingsLayoutVersionSlot] = 'future'),
          isNull);
      expect(
          inspectSettingsPackageLayout(
              _defaults()..[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionV1),
          isNull,
          reason: '231 + "1" 是长度与章错配，必须拒绝');
      expect(
          inspectSettingsPackageLayout(previousFinal
            ..[kSettingsLayoutVersionSlot] = ''),
          isNull,
          reason: '227 + 空章非法');
      expect(
          inspectSettingsPackageLayout(previousFinal
            ..[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion),
          isNull,
          reason: '227 + "2" 是长度与章错配，必须拒绝');
      for (final length in <int>[187, 200, 226, 228, 230]) {
        expect(
          inspectSettingsPackageLayout(List<String>.filled(length, '')),
          isNull,
          reason: '长度 $length 不是任何已知历史布局能产生的包',
        );
      }
    });
  });

  // ══════════════════════════════════════════════════════════════════════
  // A. 95 项短包（M3 核心回归 / A5① A5⑥）
  // ══════════════════════════════════════════════════════════════════════

  group('A. 95 项短包（M3 核心回归）', () {
    test('A5① 95 短包：108/137/191 与本机逐字节相等、221 保留本机现代字段（短包不覆盖本机）',
        () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      final pkg = _shortPackage95();

      final result = await _importPackage(pkg, name: 'short95-whitelist');
      expect(result.ok, isTrue,
          reason: '${result.message} / ${result.details} / ${result.warnings}');

      final settings = _readDiskSettings();
      expect(settings, hasLength(kSettingsSlotCount));
      expect(settings[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion);
      // 导入不写 226：本机章保持。
      expect(settings[kSettingsLayoutVersionSlot],
          local[kSettingsLayoutVersionSlot]);

      final defaults = _defaults();
      for (final index in <int>[
        jmDownloadImageEncodingSettingIndex,
        favoriteQueryDisplayOrderSettingIndex,
        aiChineseReasoningSettingIndex,
      ]) {
        expect(local[index], isNot(defaults[index]),
            reason: '前置：本机 $index 必须区别于默认值，否则「保本机」没有鉴别力');
        expect(settings[index], local[index],
            reason: '95 短包不含该槽的旧值来源（旧 172/173/174）→ 新 $index '
                '必须与本机逐字节相等（M3：不得被默认值覆盖）');
      }

      // 221：短包仍然对**前缀旧字段**有权威，但现代字段必须回落到本机 previous。
      final restored = ComicSourceSettings.fromSettings(settings);
      expect(restored.defaultSearchSource, 'jm',
          reason: '前缀 63 在包内 → 默认搜索源按包覆盖');
      expect(restored.isEnabled('picacg'), isTrue,
          reason: '前缀 82 在包内 → legacy 四源的启用位按包覆盖');
      expect(restored.isEnabled('ehentai'), isTrue);
      expect(restored.isEnabled('jm'), isTrue);
      expect(restored.isEnabled('nhentai'), isFalse,
          reason: '包内 82 = 111110 → nhentai 位为 0');
      expect(restored.pageOrder['favorites'], <String>['picacg'],
          reason: '前缀 68 在包内 → legacy 页面顺序按包覆盖');
      expect(restored.automaticCheckIn, isEmpty,
          reason: 'HEAD 口径：95 项包不触发 `importedRawLen < 95` 的 automaticCheckIn '
              '回填（测试内固化迁移前语义）');
      // M3 鉴别点：pixiv/komiic/custom 只在 JSON 里，legacy 前缀无法表达；
      // HEAD 实现从「合并后的上一份权威」回填它们，整份映射会把这几个键擦掉。
      expect(restored.isEnabled('pixiv'), isFalse,
          reason: '本机 221 的现代字段 pixiv=false 不得被短包擦掉');
      expect(restored.isEnabled('komiic'), isFalse,
          reason: '本机 221 的现代字段 komiic=false 不得被短包擦掉');
      expect(restored.isEnabled('custom_sample'), isFalse,
          reason: '本机 221 的现代字段 custom_sample=false 不得被短包擦掉');

      // 同包语义期望值固化成**逐字节**断言（HEAD 迁移前口径，防回归）。
      expect(settings[comicSourceSettingsIndex], _expectedShort95ComicSource().encode(),
          reason: '短包 221 派生结果必须等于 HEAD 同包语义期望值');
      expect(settings[comicSourceSettingsIndex],
          isNot(defaults[comicSourceSettingsIndex]),
          reason: '221 不得等于默认空串（整份映射 bug 的典型症状）');

      // 95 短包不含任何 AI 旧槽：AI 设置全部保本机；其余非 AI 高区保本机。
      _expectAiSlotsKept(settings, local);
      _expectNonAiHighSlotsKept(settings, local);
    });

    test('A5⑥ 95 短包：前缀 0..94 按包覆盖；22/13/90/91 保本机；details 覆盖项数按原始长度',
        () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      final pkg = _shortPackage95();

      final result = await _importPackage(pkg, name: 'short95-prefix');
      expect(result.ok, isTrue,
          reason: '${result.message} / ${result.details} / ${result.warnings}');

      final settings = _readDiskSettings();
      for (var i = 0; i < kPicacomicSettingsPrefixLength; i++) {
        if (kUserDataImportProtectedSettings.containsKey(i)) {
          expect(settings[i], local[i],
              reason: '受保护前缀槽 $i 必须保本机（包内 ${pkg[i]} 不得写入）');
        } else {
          expect(settings[i], pkg[i],
              reason: '前缀 $i 必须按包覆盖（包内 ${pkg[i]}）');
        }
      }

      // details 覆盖项数必须按**原始包长度**算：95 - 4 个受保护前缀槽 = 91，
      // 高号同版本项 0 个。若用 mapped.length（恒 227）报数会完全不同。
      expect(
        result.details.any((line) => line.contains('覆盖前 91 项与 0 个同版本高号项')),
        isTrue,
        reason: 'details 必须报真正写入的项数：${result.details}',
      );
      expect(
        result.details.any((line) => line.contains('原始长度 95')),
        isTrue,
        reason: 'details 必须说明覆盖判据用的是原始包长度：${result.details}',
      );
    });
  });

  // ══════════════════════════════════════════════════════════════════════
  // B. 181 项旧包（A5②）
  // ══════════════════════════════════════════════════════════════════════

  group('B. 181 项旧包', () {
    test('A5② 181 旧包：白名单旧 172/173/174 → 新 108/137/191 生效；AI 槽按旧索引'
        '映射恢复；details 计数含标签族',
        () async {
      // 本机故意取与默认/包内都不同的值，让「按包生效」可鉴别。
      final local = _localFixture()
        ..[jmDownloadImageEncodingSettingIndex] =
            JmDownloadImageEncoding.legacyJpeg.value
        ..[favoriteQueryDisplayOrderSettingIndex] =
            FavoriteQueryDisplayOrder.typeContentSource.value
        ..[aiChineseReasoningSettingIndex] = '0';
      await _writeLocalDisk(local);

      final pkg =
          _legacyPackageAtLength(181, comicSourceJson: _packageComicSourceJson());
      final result = await _importPackage(pkg, name: 'legacy181-whitelist');
      expect(result.ok, isTrue,
          reason: '${result.message} / ${result.details} / ${result.warnings}');

      final settings = _readDiskSettings();
      expect(settings[jmDownloadImageEncodingSettingIndex],
          JmDownloadImageEncoding.losslessPng.value,
          reason: '旧 172 → 新 108：包内值必须生效（181 > 172）');
      expect(settings[favoriteQueryDisplayOrderSettingIndex],
          FavoriteQueryDisplayOrder.sourceTypeContent.value,
          reason: '旧 173 → 新 137：包内值必须生效（181 > 173）');
      expect(settings[aiChineseReasoningSettingIndex], '1',
          reason: '旧 174 → 新 191：包内值必须生效（181 > 174）');
      expect(
        result.details.any((line) => line.contains('覆盖前 91 项与 34 个同版本高号项')),
        isTrue,
        reason: '181 项包：108/137 + AI 普通槽 28 + 标签族 4 = 34 个同版本高号项'
            '（192/193/194 无旧索引 → 不覆盖）：${result.details}',
      );
      expect(result.details.any((line) => line.contains('AI 设置：从包恢复 32 项')), isTrue,
          reason: 'AI 设置详情必须说明恢复了多少项：${result.details}');
      expect(
          result.details.any((line) =>
              line.contains('API Key') && line.contains('妥善保管数据包')),
          isTrue,
          reason: 'AI 设置详情必须提醒 API Key/OCR 凭据敏感、妥善保管数据包');
      _expectLegacyAiSlotsRestored(settings: settings, pkg: pkg, local: local);
    });

    test('A5② 181 旧包：前缀按包覆盖、22/13/90/91 保本机、221 由包内旧 171 重建、'
        '标签族与 AI 槽按旧索引恢复、其余非 AI 高区保本机',
        () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      final pkg =
          _legacyPackageAtLength(181, comicSourceJson: _packageComicSourceJson());

      final result = await _importPackage(pkg, name: 'legacy181-full');
      expect(result.ok, isTrue,
          reason: '${result.message} / ${result.details} / ${result.warnings}');

      final settings = _readDiskSettings();
      // 前缀：非保护按包覆盖；22/13/90/91 保本机（G14 的 181 版本）。
      for (var i = 0; i < kPicacomicSettingsPrefixLength; i++) {
        if (kUserDataImportProtectedSettings.containsKey(i)) {
          expect(settings[i], local[i],
              reason: '受保护前缀槽 $i 必须保本机（包内 ${pkg[i]} 不得写入）');
        } else {
          expect(settings[i], pkg[i], reason: '前缀 $i 必须按包覆盖');
        }
      }

      // 221：181 > 171 → 走「现代长包」分支：包内旧 171 JSON 参与解析。
      final restored = ComicSourceSettings.fromSettings(settings);
      expect(restored.defaultSearchSource, 'ehentai',
          reason: '221 必须由包内旧 171 的 JSON 重建');
      expect(restored.isEnabled('ehentai'), isFalse,
          reason: '包内 171 JSON 的 enabled 必须生效');
      expect(restored.pageOrder['favorites'], <String>['jm', 'ehentai'],
          reason: '包内 171 JSON 的 pageOrder 必须生效');
      expect(restored.automaticCheckIn['jm'], isTrue,
          reason: '包内 171 JSON 的 automaticCheckIn 必须生效');
      expect(settings[comicSourceSettingsIndex], isNot(local[comicSourceSettingsIndex]),
          reason: '长包对 221 有权威，必须与本机旧值不同');

      // 标签族（旧 132/136/137/180 → 新 180/181/182/183）：合法模板 → 经
      // commitPromptTagPatch 按包恢复（本机值是不同的模板 / '1' / '1' / '0'）。
      expect(settings[aiPromptTemplatesSettingIndex],
          '[{"name":"包内标签","prompt":"包内提示词"}]');
      expect(settings[aiPromptTagsLongTermSettingIndex], '0');
      expect(settings[aiPromptTemplatesInitializedSettingIndex],
          '0');
      expect(settings[settingsPromptDefaultsMigrationSlot], '1');
      // AI 普通槽按旧索引映射恢复；192/193/194 无旧索引来源 → 保本机。
      _expectLegacyAiSlotsRestored(settings: settings, pkg: pkg, local: local);
      // 其余非 AI 高区（缓存策略 / 日志开关 / 打开方式 / 内存上限 / 封面动效 …）保本机。
      _expectNonAiHighSlotsKept(settings, local);
    });
  });

  // ══════════════════════════════════════════════════════════════════════
  // C. 185 项旧包（A5②）
  // ══════════════════════════════════════════════════════════════════════

  group('C. 185 项旧包（漫画源派生 + 阅读器图像组映射）', () {
    test('A5② 185 旧包：221 由包内旧 171 重建；128/129/130 保本机（导入白名单不含阅读器组）',
        () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      final pkg = _legacyPackageAtLength(
        185,
        comicSourceJson: _packageComicSourceJson(),
        withReaderGroup: true,
      );

      final result = await _importPackage(pkg, name: 'legacy185');
      expect(result.ok, isTrue,
          reason: '${result.message} / ${result.details} / ${result.warnings}');

      final settings = _readDiskSettings();

      // 185 > 171 → 现代长包分支：221 由包内旧 171 重建。
      final restored = ComicSourceSettings.fromSettings(settings);
      expect(restored.defaultSearchSource, 'ehentai');
      expect(restored.isEnabled('ehentai'), isFalse);
      expect(restored.pageOrder['favorites'], <String>['jm', 'ehentai']);
      expect(restored.automaticCheckIn['jm'], isTrue);
      expect(settings[comicSourceSettingsIndex],
          isNot(local[comicSourceSettingsIndex]));

      // 阅读器图像组：128/129/130 不在白名单/保护表 → 真实导入**保本机**。
      // 旧 159/160/165 → 新 128/129/130 的映射正确性由下一个「取值视图」用例锁定。
      expect(settings[readerHighQualityComicSettingIndex],
          local[readerHighQualityComicSettingIndex]);
      expect(settings[readerHighQualityIllustSettingIndex],
          local[readerHighQualityIllustSettingIndex]);
      expect(settings[readerImagePipelineSettingIndex],
          local[readerImagePipelineSettingIndex],
          reason: '130 不在导入白名单；它的派生走冷读归一化，不是备份导入');

      // 前缀 / 受保护前缀 / 其余高区与 181 包同一契约。
      for (var i = 0; i < kPicacomicSettingsPrefixLength; i++) {
        if (kUserDataImportProtectedSettings.containsKey(i)) {
          expect(settings[i], local[i], reason: '受保护前缀槽 $i 必须保本机');
        } else {
          expect(settings[i], pkg[i], reason: '前缀 $i 必须按包覆盖');
        }
      }
      _expectLegacyAiSlotsRestored(settings: settings, pkg: pkg, local: local);
      _expectNonAiHighSlotsKept(settings, local);
    });

    test('A5② 185 包取值视图：旧 159/160/165 正确映射到新 128/129/130（165 派生位）',
        () {
      final pkg = _legacyPackageAtLength(
        185,
        comicSourceJson: _packageComicSourceJson(),
        withReaderGroup: true,
      );
      // 先固定「旧 159/160/165」这组历史索引（不靠第二次推导）。
      expect(oldIndexOfNewSettingSlot(readerHighQualityComicSettingIndex), 159);
      expect(oldIndexOfNewSettingSlot(readerHighQualityIllustSettingIndex), 160);
      expect(oldIndexOfNewSettingSlot(readerImagePipelineSettingIndex), 165);

      final layout = inspectSettingsPackageLayout(pkg);
      expect(layout, SettingsPackageLayout.legacy);
      final base = _defaults();
      final mapped = mapImportedSettingsToCurrentLayout(
        raw: pkg,
        layout: layout!,
        base: base,
      );
      expect(mapped[readerHighQualityComicSettingIndex], pkg[159],
          reason: '旧 159 → 新 128');
      expect(mapped[readerHighQualityIllustSettingIndex], pkg[160],
          reason: '旧 160 → 新 129');
      expect(mapped[readerImagePipelineSettingIndex], pkg[165],
          reason: '旧 165 → 新 130（阅读器图像管线派生槽）');
      expect(mapped[comicSourceSettingsIndex], pkg[171],
          reason: '旧 171 → 新 221');
      // 取值确实来自旧位置，而不是默认基座。
      expect(mapped[readerHighQualityComicSettingIndex],
          isNot(base[readerHighQualityComicSettingIndex]));
      expect(mapped[readerImagePipelineSettingIndex],
          isNot(base[readerImagePipelineSettingIndex]));
      // 版本槽不在取值视图里被盖章（226 只有迁移模块能写）。
      expect(mapped[kSettingsLayoutVersionSlot],
          base[kSettingsLayoutVersionSlot]);
    });
  });

  // ══════════════════════════════════════════════════════════════════════
  // D. 186 项旧包（引导标记；§6.2 / §6.5）
  // ══════════════════════════════════════════════════════════════════════

  group('D. 186 项旧包（引导完成标记）', () {
    test('§6.2/§6.5 186 包取值视图：raw[185] 搬到新 223；新 185（AI 槽）不被标记占用',
        () {
      final base = _defaults();
      for (final marker in <String>['0', '1', '', '脏标记']) {
        final pkg = _legacyPackageAtLength(
          186,
          comicSourceJson: _packageComicSourceJson(),
          guideMarker: marker,
        );
        final layout = inspectSettingsPackageLayout(pkg);
        expect(layout, SettingsPackageLayout.legacyWithGuideMarker,
            reason: '186 盘 = 旧布局 + 引导标记');
        final mapped = mapImportedSettingsToCurrentLayout(
          raw: pkg,
          layout: layout!,
          base: base,
        );
        expect(mapped[kSettingsGuideCompletionSlot], marker,
            reason: '186 盘 raw[185] 必须原样搬到 223（S2：不校验取值）');
        expect(mapped[aiIndexUserOnlySettingIndex],
            base[aiIndexUserOnlySettingIndex],
            reason: '新 185 是 AI 消息索引槽（旧 141），引导标记不得落进这里');
        expect(mapped[kSettingsLayoutVersionSlot],
            base[kSettingsLayoutVersionSlot],
            reason: '取值视图不写版本槽 226');
      }
    });

    test('A5③ 186 旧包真实导入：白名单按原始长度生效；223 保本机；185 按旧 141 的'
        'AI 槽恢复（不是引导标记）',
        () async {
      final local = _localFixture();
      expect(local[kSettingsGuideCompletionSlot], isNot('1'),
          reason: '前置：本机 223 必须与 186 包内标记区分');
      expect(local[aiIndexUserOnlySettingIndex], '0',
          reason: '前置：本机新 185（AI 槽）必须与引导标记区分');
      await _writeLocalDisk(local);

      final pkg = _legacyPackageAtLength(
        186,
        comicSourceJson: _packageComicSourceJson(),
        guideMarker: '1',
      );
      final result = await _importPackage(pkg, name: 'legacy186');
      expect(result.ok, isTrue,
          reason: '${result.message} / ${result.details} / ${result.warnings}');

      final settings = _readDiskSettings();
      // 186 > 172/173/174 → 白名单三槽按包内旧值生效。
      expect(settings[jmDownloadImageEncodingSettingIndex],
          JmDownloadImageEncoding.losslessPng.value);
      expect(settings[favoriteQueryDisplayOrderSettingIndex],
          FavoriteQueryDisplayOrder.sourceTypeContent.value);
      expect(settings[aiChineseReasoningSettingIndex], '1');
      // 221 由包内旧 171 重建（186 > 171）。
      final restored = ComicSourceSettings.fromSettings(settings);
      expect(restored.defaultSearchSource, 'ehentai');
      expect(restored.automaticCheckIn['jm'], isTrue);

      // 引导标记：取值视图会把 raw[185] 搬到 223，但**导入侧不写** 223
      //（settings_layout_map.dart 注释与白名单结构决定）；新 185 是 AI 槽，
      // 更不得被旧 185 的标记占用。
      expect(settings[kSettingsGuideCompletionSlot],
          local[kSettingsGuideCompletionSlot],
          reason: '导入侧不导入引导标记：223 必须保持本机值');
      // 新 185 是 AI 消息索引槽（旧 141）：186 包的旧 141 覆盖它（默认 '1'），
      // 但旧 185 的引导标记 '1' 不得被搬进新 185（本机是 '0'，若搬错也是 '1'
      // ——所以另用取值视图用例断言 mapped[185] = base 默认而非 raw[185]）。
      expect(settings[aiIndexUserOnlySettingIndex], '1',
          reason: '新 185 由旧 141 的 AI 消息索引槽映射而来（不是旧 185 引导标记）');

      // 前缀 / 其余高区。
      for (var i = 0; i < kPicacomicSettingsPrefixLength; i++) {
        if (kUserDataImportProtectedSettings.containsKey(i)) {
          expect(settings[i], local[i], reason: '受保护前缀槽 $i 必须保本机');
        } else {
          expect(settings[i], pkg[i], reason: '前缀 $i 必须按包覆盖');
        }
      }
      _expectLegacyAiSlotsRestored(settings: settings, pkg: pkg, local: local);
      _expectNonAiHighSlotsKept(settings, local);
    });
  });

  // ══════════════════════════════════════════════════════════════════════
  // E. 227 项新包 roundtrip 与「226 不导入」（A5③ A5⑤）
  // ══════════════════════════════════════════════════════════════════════

  group('E. 227 项新包', () {
    test('A5⑤ 227+"1" 导出→导入 roundtrip：导出 227 项含版本章；覆盖域字段一致、226 保持本机',
        () async {
      final original = _localFixture()
        ..[operationQueueShowCountsSettingIndex] = '1'
        ..[operationQueueShowSingleTextSettingIndex] = '1'
        ..[operationQueueCompletedRetentionSettingIndex] = '5000'
        ..[operationQueueBottomOffsetSettingIndex] = '16';
      await _writeLocalDisk(original);

      final exportPath = p.join(_packageDir!.path, 'roundtrip.picadata');
      final exportResult = await UserDataTransfer.export(outFile: exportPath);
      expect(exportResult.ok, isTrue,
          reason: '导出失败：${exportResult.message} / ${exportResult.details}');

      final bytes = await File(exportPath).readAsBytes();
      final legacyPrefix = _packageSettings(bytes);
      expect(legacyPrefix, hasLength(kPicacomicSettingsPrefixLength),
          reason: '旧接收端只拿到前 95 项公共设置');
      final exported = _packageSettings(bytes,
          entry: 'settings_without_credentials.v2.json');
      expect(exported, hasLength(kSettingsSlotCount),
          reason: '完整去凭据副本保留当前 233 项布局');
      expect(exported[kSettingsLayoutVersionSlot], kCurrentSettingsLayoutVersion,
          reason: '完整副本自带当前版本章 "4"');

      // 换一份本机盘再导入：覆盖域（前缀非保护 + 白名单 + 标签族 + 221）必须回到包内值。
      final mutated = _localFixture()
        ..[0] = 'mutated-0'
        ..[5] = 'mutated-5'
        ..[operationQueueShowCountsSettingIndex] = '0'
        ..[operationQueueShowSingleTextSettingIndex] = '0'
        ..[operationQueueCompletedRetentionSettingIndex] = '2000'
        ..[operationQueueBottomOffsetSettingIndex] = '0'
        ..[jmDownloadImageEncodingSettingIndex] =
            JmDownloadImageEncoding.legacyJpeg.value
        ..[favoriteQueryDisplayOrderSettingIndex] =
            FavoriteQueryDisplayOrder.typeContentSource.value
        ..[aiChineseReasoningSettingIndex] = '0'
        ..[comicSourceSettingsIndex] =
            ComicSourceSettings(defaultSearchSource: 'picacg').encode()
        ..[showAiTabSettingIndex] = '0'
        ..[aiProviderTemplateSettingIndex] = 'openai'
        ..[aiBaseUrlSettingIndex] = 'https://mutated.example/v1'
        ..[aiApiKeySettingIndex] = 'mutated-api-key'
        ..[aiModelIdSettingIndex] = 'mutated-model'
        ..[aiModelParamsSettingIndex] = '{"temperature":0.9}'
        ..[aiModelSupportsVisionSettingIndex] = '0'
        ..[aiOcrConfigSettingIndex] = '{"enabled":false}'
        ..[aiMaxToolRoundsSettingIndex] = '20'
        ..[aiIndexUserOnlySettingIndex] = '1'
        ..[aiIndexBarMaxTicksSettingIndex] = '4'
        ..[aiThinkingEnabledSettingIndex] = '0'
        ..[aiShowReasoningSettingIndex] = '0'
        ..[aiPersistentCardDismissedSettingIndex] = '0'
        ..[aiAutoDownloadEnabledSettingIndex] = '0'
        ..[aiToolRunFoldSettingIndex] = '1'
        ..[aiCapabilityJsSourceSettingIndex] = '0'
        ..[aiJsSourceKeysSettingIndex] = '["custom_js_mutated"]'
        ..[aiPromptTemplatesSettingIndex] = '[{"name":"变异标签","prompt":"x"}]'
        ..[aiPromptTagsLongTermSettingIndex] = '0'
        ..[aiPromptTemplatesInitializedSettingIndex] = '0'
        ..[settingsPromptDefaultsMigrationSlot] = '1';
      await _writeLocalDisk(mutated);

      final importResult = await UserDataTransfer.import(exportPath);
      expect(importResult.ok, isTrue,
          reason: '${importResult.message} / ${importResult.details} / '
              '${importResult.warnings}');

      final settings = _readDiskSettings();
      for (var i = 0; i < kPicacomicSettingsPrefixLength; i++) {
        if (kUserDataImportProtectedSettings.containsKey(i)) {
          expect(settings[i], mutated[i],
              reason: '受保护前缀槽 $i 在 roundtrip 后仍保导入目标的本机值');
        } else {
          expect(settings[i], original[i],
              reason: '前缀 $i 必须按包（原导出）恢复');
        }
      }
      expect(settings[jmDownloadImageEncodingSettingIndex],
          original[jmDownloadImageEncodingSettingIndex]);
      expect(settings[favoriteQueryDisplayOrderSettingIndex],
          original[favoriteQueryDisplayOrderSettingIndex]);
      expect(settings[aiChineseReasoningSettingIndex],
          original[aiChineseReasoningSettingIndex]);
      expect(settings[comicSourceSettingsIndex],
          original[comicSourceSettingsIndex],
          reason: '227+"1" 包的 221 原样生效（fromSettings→encode 等价）');
      // 2026-12-31（#16）：新备份不含凭据。本机已有 AI 密钥时整组保留本机连接
      // 配置、已有非空 OCR 配置也保留；其余普通 AI 槽与标签族仍按包恢复。
      const localKeptAiSlots = <int>{
        aiProviderTemplateSettingIndex,
        aiBaseUrlSettingIndex,
        aiApiKeySettingIndex,
        aiModelIdSettingIndex,
        aiModelParamsSettingIndex,
        aiModelSupportsVisionSettingIndex,
        aiOcrConfigSettingIndex,
      };
      for (var index = showAiTabSettingIndex;
          index <= aiJsSourceKeysSettingIndex;
          index++) {
        expect(
          settings[index],
          localKeptAiSlots.contains(index) ? mutated[index] : original[index],
          reason: localKeptAiSlots.contains(index)
              ? 'AI 槽 $index：本机已有凭据，连接/OCR 配置保留本机'
              : '当前布局包的 AI 槽 $index 必须按包恢复',
        );
      }
      expect(
        importResult.details
            .any((line) => line.contains('覆盖前 91 项与 34 个同版本高号项')),
        isTrue,
        reason: '本机已有凭据时连接/OCR 共 7 个普通 AI 槽保留本机：'
            '当前包覆盖 37-7=30 个普通高号项 + 4 个标签族槽 = 34：'
            '${importResult.details}',
      );
      expect(
        importResult.details.any((line) =>
            line.contains('AI 设置：恢复 28 项。备份已排除 AI 和 OCR 密钥，') &&
            line.contains('已有的本机凭据与连接配置保留')),
        isTrue,
        reason: 'AI 恢复项数 = 31 个普通 AI 槽 - 7 个本机保留槽 + 4 个标签族槽 = 28，'
            '且应提示凭据已排除、本机连接保留：'
            '${importResult.details}',
      );
      // 57 计划 MF-2：231 新包必须让 4 个扩展槽按包值覆盖（正向证据）。
      expect(settings[operationQueueShowCountsSettingIndex],
          original[operationQueueShowCountsSettingIndex],
          reason: '231 新包：计数行显示槽按包值覆盖');
      expect(settings[operationQueueShowSingleTextSettingIndex],
          original[operationQueueShowSingleTextSettingIndex],
          reason: '231 新包：单条文案显示槽按包值覆盖');
      expect(settings[operationQueueCompletedRetentionSettingIndex],
          original[operationQueueCompletedRetentionSettingIndex],
          reason: '231 新包：完成停留时长槽按包值覆盖');
      expect(settings[operationQueueBottomOffsetSettingIndex],
          original[operationQueueBottomOffsetSettingIndex],
          reason: '231 新包：通知位置偏移槽按包值覆盖');
      expect(settings[kSettingsLayoutVersionSlot],
          kCurrentSettingsLayoutVersion,
          reason: '版本章不随 roundtrip 改变（同为 "2"）');
    });

    test('A5③ 227+"1" 包的 226 不进导入 patch：本机 226 保持 "a1"（可观测证明）',
        () async {
      // 生产常态下本机与包内章都是 "1"，「有没有写」不可区分。故意把本机章设成
      // 阶段一过渡章 "a1"：若实现把包内 226 写进 patch，落盘会变成 "1"。
      final local = _localFixture()
        ..[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionIdentity;
      await _writeLocalDisk(local);

      final pkg = _defaults().take(kSettingsLayoutPreviousSlotCount).toList();
      _fillPackagePrefix(pkg);
      pkg[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionV1; // 全 227 项旧最终包
      pkg[jmDownloadImageEncodingSettingIndex] =
          JmDownloadImageEncoding.losslessPng.value;
      pkg[favoriteQueryDisplayOrderSettingIndex] =
          FavoriteQueryDisplayOrder.sourceTypeContent.value;
      pkg[aiChineseReasoningSettingIndex] = '1';
      pkg[comicSourceSettingsIndex] = _packageComicSourceJson();
      pkg[showAiTabSettingIndex] = '0'; // 本机 '1' → 包内 '0'：AI 白名单槽按包覆盖
      expect(pkg, hasLength(kSettingsLayoutPreviousSlotCount));

      final result = await _importPackage(pkg, name: 'new227-chapter');
      expect(result.ok, isTrue,
          reason: '${result.message} / ${result.details} / ${result.warnings}');

      final settings = _readDiskSettings();
      expect(settings[kSettingsLayoutVersionSlot],
          kSettingsLayoutVersionIdentity,
          reason: '版本槽 226 只由迁移模块写；导入 patch 结构上不得包含它 '
              '（本机 "a1" 未被包内 "1" 覆盖即为证据）');
      // 其余字段按新索引正常导入。
      expect(settings[jmDownloadImageEncodingSettingIndex],
          JmDownloadImageEncoding.losslessPng.value);
      expect(settings[aiChineseReasoningSettingIndex], '1');
      expect(settings[0], pkg[0]);
      expect(settings[showAiTabSettingIndex], '0',
          reason: '160 已进 AI 白名单（旧 120）→ 227 旧最终包按包值覆盖本机');
      // 227+'1' 旧最终包的标签族（at 新索引 180..183）按包恢复：默认包是空模板。
      expect(settings[aiPromptTemplatesSettingIndex], '[]');
      expect(settings[aiPromptTagsLongTermSettingIndex], '0');
      expect(settings[aiPromptTemplatesInitializedSettingIndex], '0');
      // 192/193/194 没有旧索引来源（227 旧最终包对它们 covers=false）→ 保本机。
      expect(settings[aiToolRunFoldSettingIndex],
          local[aiToolRunFoldSettingIndex]);
      expect(settings[aiCapabilityJsSourceSettingIndex],
          local[aiCapabilityJsSourceSettingIndex]);
      expect(settings[aiJsSourceKeysSettingIndex],
          local[aiJsSourceKeysSettingIndex]);
    });
  });

  // ══════════════════════════════════════════════════════════════════════
  // F. 损坏 / 未盖章 / 未知长度包（§6.2 补充规则 ⑤ / A5④）
  // ══════════════════════════════════════════════════════════════════════

  group('F. 损坏 / 未盖章 / 未知长度包（设置不导入并告警、本机不变）', () {
    test('227 + 空版本章 → 跳过设置 + 告警「版本章」/「保留本机设置」', () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      final pkg = _defaults()..[kSettingsLayoutVersionSlot] = '';
      await _expectSettingsSkipped(
        packageBytes: _buildPackage(pkg),
        name: 'unsealed227',
        expectMessage: <String>['跳过 设置', '版本章', '保留本机设置'],
      );
    });

    test('损坏 JSON → 跳过设置 + 告警「不是合法 JSON」，本机字节不变', () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      await _expectSettingsSkipped(
        packageBytes: _buildPackageBytes(utf8.encode('{broken json')),
        name: 'brokenJson',
        expectMessage: <String>['跳过 设置', '不是合法 JSON', '保留本机设置'],
      );
    });

    test('顶层非 List（字符串 / 对象格式）→ 设置不导入并有明确说明', () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      await _expectSettingsSkipped(
        packageBytes: _buildPackageBytes(utf8.encode('"just-text"')),
        name: 'topLevelString',
        expectMessage: <String>['跳过 设置', '内容不是数组'],
      );
      await _expectSettingsSkipped(
        packageBytes: _buildPackageBytes(utf8.encode(jsonEncode(<String, Object>{
          'settings': _shortPackage95(),
          'firstUse': <String>['0', '0', '0', '0'],
          'blockingKeywords': <String>[],
          'favoriteTags': <String>[],
        }))),
        name: 'topLevelObject',
        expectMessage: <String>['跳过 设置', '槽位不完全对应'],
      );
    });

    test('元素非字符串 → 拒绝整个设置包并告警（不做 toString 猜值）', () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      final raw = List<Object>.filled(95, '');
      raw[2] = 123; // 第 2 项不是字符串
      await _expectSettingsSkipped(
        packageBytes: _buildPackageBytes(utf8.encode(jsonEncode(raw))),
        name: 'nonStringElement',
        expectMessage: <String>['跳过 设置', '第 2 项不是字符串', '拒绝 toString 猜值'],
      );
    });

    test('187..226 与 >227 长度 → 未知布局，跳过设置并告警', () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      for (final length in <int>[187, 200, 226, 228]) {
        await _expectSettingsSkipped(
          packageBytes: _buildPackage(List<String>.filled(length, '')),
          name: 'unknownLength$length',
          expectMessage: <String>['跳过 设置', '不是已知布局', '保留本机设置'],
        );
      }
    });
  });

  // ══════════════════════════════════════════════════════════════════════
  // G. 保护表语义（G14 用户特别强调）
  // ══════════════════════════════════════════════════════════════════════

  group('G. 保护表语义（下载存储路径不随导入改变）', () {
    test('G14 95 包内写 22/13/90/91 → 导入后仍为本机值（下载路径不随导入改变）', () async {
      final local = _localFixture();
      await _writeLocalDisk(local);
      final pkg = _shortPackage95();
      // 前置：包内确实带了不同的值，否则断言没有鉴别力。
      expect(pkg[downloadDirectorySettingIndex],
          isNot(local[downloadDirectorySettingIndex]));
      expect(pkg[requireAuthOnResumeSettingIndex],
          isNot(local[requireAuthOnResumeSettingIndex]));
      expect(pkg[originalDownloadDirSettingIndex],
          isNot(local[originalDownloadDirSettingIndex]));
      expect(pkg[localComicPathsSettingIndex],
          isNot(local[localComicPathsSettingIndex]));

      final result = await _importPackage(pkg, name: 'protected22');
      expect(result.ok, isTrue,
          reason: '${result.message} / ${result.details} / ${result.warnings}');

      final settings = _readDiskSettings();
      expect(settings[downloadDirectorySettingIndex], '/local/download',
          reason: '22 本应用下载目录：换机导入写备份机路径会导致下载失败，必须保本机');
      expect(settings[requireAuthOnResumeSettingIndex], local[
          requireAuthOnResumeSettingIndex],
          reason: '13 回到前台强制登录开关：对齐原项目保留本机');
      expect(settings[originalDownloadDirSettingIndex], '/local/original',
          reason: '90 原应用下载目录：包内空值不得覆盖本机选择');
      expect(settings[localComicPathsSettingIndex], '["/local/comics"]',
          reason: '91 本地漫画路径列表：导入只合并数据，不接管本机扫描路径');
      // 非保护的相邻前缀槽仍然按包覆盖（证明不是整体跳过前缀）。
      expect(settings[0], pkg[0]);
      expect(settings[21], pkg[21]);
    });
  });
}

/// 95 项短包导入后 221 的**HEAD 同包语义期望值**（迁移前口径，测试内固化）。
///
/// 推导（与 HEAD `_normalizeImportedHighSlots` 逐项核对）：
/// * `preferLegacy: true`：包内没有旧 171，JSON 不参与；从旧前缀解析
///   enabled（82=`111110` → picacg/ehentai/jm 开、nhentai 关）、
///   defaultSearchSource（63=`jm`）、pageOrder/pageVisibility（67/68/77）；
/// * `importedRawLen = 95`：不触发 `<=82/63/67/68/77` 与 `<95` 的回填，
///   所以 defaultSearchSource / pageOrder / automaticCheckIn 以包为准；
/// * 现代字段（pixiv/komiic/custom_sample）legacy 前缀无法表达 → 从上一份
///   权威（本机 221）回填，这是 M3 要保住的部分。
ComicSourceSettings _expectedShort95ComicSource() => ComicSourceSettings(
      enabled: <String, bool>{
        'picacg': true,
        'ehentai': true,
        'jm': true,
        'nhentai': false,
        'pixiv': false,
        'komiic': false,
        'custom_sample': false,
      },
      defaultSearchSource: 'jm',
      pageOrder: <String, List<String>>{
        'category': <String>['jm', 'picacg'],
        'favorites': <String>['picacg'],
        'explore': <String>['jm/jm.home', 'picacg/picacg.home'],
      },
      pageVisibility: <String, bool>{
        'category/picacg': true,
        'category/ehentai': false,
        'category/jm': true,
        'category/nhentai': false,
        'favorites/picacg': true,
        'favorites/ehentai': false,
        'favorites/jm': false,
        'favorites/nhentai': false,
        'explore/picacg/picacg.home': true,
        'explore/ehentai/eh.home': false,
        'explore/ehentai/eh.popular': false,
        'explore/jm/jm.home': true,
        'explore/jm/jm.latest': false,
        'explore/nhentai/nh.home': false,
      },
      automaticCheckIn: <String, bool>{},
    );
