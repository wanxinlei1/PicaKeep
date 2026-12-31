/// 设置导入与并发提交的真实入口回归。
///
/// 这个文件只测一件事：**`UserDataTransfer.import` 的设置部分必须走 I 的
/// `SettingsCommitCoordinator`，并且在并发下不回滚别人的成功写**。
///
/// 因此这里用**真实的** `SettingsCommitCoordinator`（不是 mock）：它有自己的
/// 队列、disk 权威、prefs 镜像与受保护三槽校验。测试只替换
/// `App.dataPath`（真实临时目录）与 `UserDataTransfer.settingsCommit` 的接线，
/// 不伪造"合并语义" —— 合并语义正是本组用例要验的东西。
///
/// ## 夹具的两个硬约束（曾经各踩过一次）
///
/// 1. **受管根必须与 `App.dataPath` 是同一个目录。** 生产里
///    `getApplicationSupportDirectory()` 就是 `App.dataPath` 的来源；夹具若把
///    support 指到别处，`getCurrentManagedDataRoot()`（组 sidecar）与
///    `HistoryManager.init()`（history.db）就会落到**第二个**根，而
///    `UserDataTransfer._importDatabase` 仍按 `App.dataPath` 写——同一份数据被
///    拆成两个文件，"导入合并"验的就不是应用真正读的那份。
/// 2. **每例结束必须收敛句柄，下一例才能删根。** 一次真实导入会打开组 sidecar、
///    收藏库与封面账本（`CoverLifecycleStore` 按 `App.dataPath` 缓存），Windows
///    上留任何一个活句柄，下一例 `setUp` 的 `delete(recursive: true)` 就撞
///    errno 32。收敛顺序与 `test/user_data_transfer_test.dart` 的
///    `closeAllDataPathHandles` 一致：先排三个封面尾部任务（它们会在 close 之后
///    重新打开 store），再关服务、manager、历史库，最后关账本。
///
/// 覆盖：
/// 1. 132/137/180 三槽在导入与并发标签提交交错时都保持标签侧的结果；
/// 2. 导入短包时，别的组件并发成功写的高号槽不被旧快照回滚；
/// 3. 包内 171 不作为 raw 值导入，但仍按合并结果派生；
/// 4. 172/173/174 白名单按包恢复；
/// 5. 未知高版本/非法映射在动库前失败。
library;

import 'dart:convert';
import 'dart:ffi';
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
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorite_groups_transfer.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

/// 受管根与 `App.dataPath` 必须指向同一个目录（见文件头约束 1）。
///
/// 生产里 `getApplicationSupportDirectory()` 就是 `App.dataPath` 的来源；夹具把
/// support 指到 `<workspace>/data` 而不是另建 `<workspace>/support`，是为了让
/// `getCurrentManagedDataRoot()` / `getManagedDataRoots()` 的回落与导入实际写的
/// 目标一致——否则组 sidecar 和 history.db 会落到第二个根，"合并"验的是错的那份。
///
/// 其余普通目录一律**不提供**：本文件不需要它们，静默返回真实用户目录等于把数据
/// 写到机器上。未覆盖的方法走 `PathProviderPlatform` 基类的 `UnimplementedError`。
class _Paths extends PathProviderPlatform {
  _Paths(this.root, this.dataPath);
  final Directory root;
  final String dataPath;

  Future<String> directory(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => directory('cache');

  @override
  Future<String?> getApplicationSupportPath() async {
    await Directory(dataPath).create(recursive: true);
    return dataPath;
  }
}

Uint8List buildPackage({
  required List<String> settings,
  Map<String, List<int>> extraFiles = const <String, List<int>>{},
}) {
  final archive = Archive();
  void add(String name, List<int> bytes) =>
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
  add('appdata', utf8.encode(jsonEncode(settings)));
  for (final entry in extraFiles.entries) {
    add(entry.key, entry.value);
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// 造一份最小可用的 `local_favorite.db` 字节（一张夹表，无行）。
///
/// 临时库落在**本用例私有 workspace** 里，不用 `Directory.systemTemp`：本文件没有
/// 装 `IOOverrides`，`systemTemp` 就是真实共享目录，往那里写文件等于把测试产物丢到
/// 机器上（并发跑别的测试时还可能和它们的临时文件混在一起）。
Uint8List favoriteDbBytes(Directory root) {
  root.createSync(recursive: true);
  final path = p.join(
    root.path,
    'pk_06_favorite_${DateTime.now().microsecondsSinceEpoch}.db',
  );
  final db = sqlite3.open(path);
  try {
    db.execute('CREATE TABLE "百合" (target text primary key)');
  } finally {
    db.dispose();
  }
  final file = File(path);
  try {
    return Uint8List.fromList(file.readAsBytesSync());
  } finally {
    file.deleteSync();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open(
      p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
    ),
  );

  late Directory workspace;
  late String dataPath;

  /// 进程里原本的 path_provider 与全局临时目录；收尾时原样还回去。
  PathProviderPlatform? previousPaths;
  var pathsInstalled = false;

  /// `setUpAll` 走到哪一步：清理不能假设它一定成功（`late` 字段会抛）。
  var rootIsReady = false;
  var appReady = false;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_06_commit_');
    rootIsReady = true;
    // support 必须与 App.dataPath 同一个目录：先算出路径，再一起交给 provider 与
    // App.init。顺序不能反——provider 一旦先交出别的目录，回落就会落到第二个根。
    final resolvedDataPath = p.join(workspace.path, 'data');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(workspace, resolvedDataPath);
    pathsInstalled = true;
    await App.init(dataPathOverride: resolvedDataPath);
    appReady = true;
    dataPath = App.dataPath;
    expect(p.equals(dataPath, resolvedDataPath), isTrue,
        reason: 'App.dataPath 必须就是 provider 的 support 根（回落根与显式根同一个）');
    expect(
        p.isWithin(p.normalize(workspace.path), p.normalize(dataPath)), isTrue,
        reason: '所有实际数据必须落在本用例私有 workspace 内');
    expect(p.equals(App.cachePath, p.join(workspace.path, 'cache')), isTrue,
        reason: 'App.cachePath 必须就是 provider 的 cache 根');
    expect(p.isWithin(p.normalize(workspace.path), p.normalize(App.cachePath)),
        isTrue,
        reason: '缓存目录也必须落在本用例私有 workspace 内');
  });

  /// 收敛本次导入打开的全部数据根句柄，供下一例安全删根。
  ///
  /// 顺序不能乱（与 `test/user_data_transfer_test.dart` 的
  /// `closeAllDataPathHandles` 同源）：
  /// 1. **先排三个封面尾部任务**：`_publicationTail` 之类是后台链，先 close 再等
  ///    它们，它们会在关闭之后重新打开 store；
  /// 2. **再关组服务**：`debugReset()` 关掉它自己的 `_store`（用 `debugReset()`
  ///    而不是 `dispose()`，后者会把 `_disposed` 置真，后续用例再也 init 不起来）；
  /// 3. **再关 manager**：`LocalFavoritesManager.dispose()` 关主库/次库句柄；
  /// 4. **再关历史库**：`HistoryManager.dispose()` 之后把 `cache` 置空；
  /// 5. **最后关封面账本**：它按 `App.dataPath` 缓存，必须在前四步之后关；只在账本
  ///    文件确实存在时才去取 —— `forCurrentRoot()` 本身会**打开**（缺失时创建）账本。
  ///
  /// 每步独立捕获并把失败**全部**收集，最后显式抛出（带阶段名）：不吞、不 delay、
  /// 不 retry、不跳过。吞掉只会把"这一例删根失败"变成"下一例 setUp 崩溃"，
  /// 真正的原因就再也看不到了。
  Future<void> closeAllDataPathHandles() async {
    final failures = <String>[];

    Future<void> step(String stage, Future<void> Function() action) async {
      try {
        await action();
      } catch (error) {
        failures.add('$stage：$error');
      }
    }

    await step('flushWorkCoverPreparation', flushWorkCoverPreparation);
    await step(
        'flushLocalCoverOwnerPublications', flushLocalCoverOwnerPublications);
    await step('coverOwnerBindingsSettledForTesting',
        coverOwnerBindingsSettledForTesting);

    await step('LocalFavoriteGroupService.debugReset',
        () => LocalFavoriteGroupService.instance.debugReset());

    final manager = LocalFavoritesManager.cache;
    if (manager != null && manager.hasOpenHandles) {
      await step('LocalFavoritesManager.dispose', manager.dispose);
    }

    final historyManager = HistoryManager.cache;
    if (historyManager != null) {
      await step('HistoryManager.dispose', () async {
        historyManager.dispose();
        HistoryManager.cache = null;
      });
    }

    // 4.5 再排一次封面尾部。`LocalFavoritesManager.dispose()` 内部那行
    // `_synchronizeCoverOwners()` 是**不 await** 的（脏标记为真时它会新起一次
    // 账本发布，并立刻 `CoverLifecycleStore.forCurrentRoot()` 打开账本）。若不在
    // 关账本之前把这条链排空，第 5 步就会在写事务进行中 dispose 掉底层句柄，
    // 发布侧只能拿到一个"句柄已关闭"的告警——数据没坏，但现场被噪音污染。
    await step('coverOwnerBindingsSettledForTesting（dispose 后补排）',
        coverOwnerBindingsSettledForTesting);

    final ledgerPath = p.join(dataPath, 'cover_lifecycle', 'ledger.db');
    if (await File(ledgerPath).exists()) {
      await step('CoverLifecycleStore.close', () async {
        await (await CoverLifecycleStore.forCurrentRoot()).close();
      });
    }

    if (failures.isNotEmpty) {
      throw StateError('数据根句柄收敛失败，下一例删除 workspace 会撞 errno 32：'
          '${failures.join('；')}');
    }
  }

  tearDownAll(() async {
    try {
      // 先收敛句柄，再删自己的 workspace：句柄没关掉时删除必撞 errno 32，而那种
      // 失败会盖掉真正的用例结论。
      if (appReady) {
        try {
          await closeAllDataPathHandles();
        } catch (_) {
          // 收敛失败不改变断言结论，但也不能因此跳过删除与还原（见下）。
        }
      }
      if (rootIsReady) {
        try {
          await workspace.delete(recursive: true);
        } on FileSystemException {
          // 只影响清理；workspace 在私有临时目录里，不污染其它用例的扫描范围。
        }
      }
    } finally {
      // 还原必须最后做且必须做到：provider 不还回去，后续测试文件就会拿到本文件
      // 已删除的 workspace。
      if (pathsInstalled) PathProviderPlatform.instance = previousPaths!;
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    UserDataTransfer.resetIntegrationHooks();
    // 受管数据源是两个**进程级全局量**（mode / override），上一例的导入可能改过它们。
    // 本文件全部包都填满 75（'pkg' → 归一化成 current only），导入会走 F2 的根租约
    // 并应用 runtime；不在这里归零，跨用例就会带着上一例的根指针跑。
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    setManagedDataRootOverride(null);
    final dir = Directory(dataPath);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);
    // 生产就是 `appdata.settingsCommit`：真实协调器、真实 disk、真实 prefs。
    // 这里只把 live 数组归零到默认值，模拟"全新进程尚未冷读"。
    appdata.settings = List<String>.of(Appdata().settings);
  });

  tearDown(() async {
    UserDataTransfer.resetIntegrationHooks();
    // 必须在每例结束收敛：下一例的 setUp 会删掉整个 dataPath。异常**不吞**，
    // 且带阶段名——否则只能看到下一例的 errno 32，看不到是谁泄漏的。
    await closeAllDataPathHandles();
    // 收敛之后才归零这两个全局量：导入会走 F2 的根租约，租约期间 `_frozen` 为真，
    // 此时写 runtime 指针会被 `_writeGuardReason` 拒绝。`debugReset()` 已经清了
    // `_frozen`，所以这里顺序不能反（否则用例失败时 tearDown 会抛自己的 busy，
    // 把真正的失败埋掉）。
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    setManagedDataRootOverride(null);
  });

  List<String> diskSettings() {
    final file = File(p.join(dataPath, 'settings'));
    if (!file.existsSync()) return <String>[];
    return (jsonDecode(file.readAsStringSync()) as List)
        .map((e) => e.toString())
        .toList();
  }

  /// 本机当前布局数组夹具（227 项）：前 181 项填 [fill]，其余空串。
///
/// ## 为什么是 227
/// 18 计划后本机盘 / 冷读基座都必须是当前布局（227 项 + 226 当前章）：写旧长度
/// 盘会被判成旧布局而先迁移（断言对象从「导入前本机」变成「迁移产物」），写
/// 227 + 空章则直接命中阻断态。
///
/// ## 为什么必须 growable
/// `ComicSourceSettings.writeTo` 会写新 221 槽。用 `List<String>.filled(181, …)`
/// 这种固定长度列表会抛 `Cannot add to a fixed-length list`（旧布局时代 171 <
/// 181 所以没暴露，18 计划后 221 > 181）。
List<String> localLayoutFixture(String fill) {
  final values = List<String>.filled(kSettingsSlotCount, '', growable: true);
  for (var i = 0; i < 181; i++) {
    values[i] = fill;
  }
  return values;
}

  /// 把"本机前 181 项的值"夹具补齐成**当前阶段布局**（227 项 + 226 当前版本章）。
  ///
  /// 本组用例验的是导入与并发提交，不是布局迁移。夹具里的
  /// `List<String>.filled(181, …)` 只是"本机设置数组前 181 项"的历史写法，而
  /// 18 计划接线后 `readSettings` 第一行会按「磁盘原始长度 + 226 章」判读：
  /// * **磁盘**必须直接是当前布局（227 项 + `'a1'`）。若照旧写 181 项，判读会
  ///   把它认成旧布局并迁移（写备份、按映射搬值），断言对象就从"导入前的本机
  ///   盘面"变成"迁移产物"，会把迁移问题伪装成导入问题；
  /// * **内存基座**必须 227 项：`prepareSettingsLayout` 用它当迁移基座，长度
  ///   不符直接阻断（计划 §6.2 ②）。
  ///
  /// 181..226 按当前默认值补齐，等价于接线前 `readSettings` 里
  /// `_ensureCurrentSettingsLength` 的补齐语义；这些尾部槽不在任何断言范围内。
  /// **只用于本机盘面**：包内 `settings` 数组（`imported` / `legacy` / `modern`）
  /// 仍是包自己的历史长度与语义，不要经过这里补齐。
  List<String> currentLayoutSettings(List<String> localLegacy) {
    final values = List<String>.of(Appdata.defaultSettingsValues);
    final copy = localLegacy.length < values.length
        ? localLegacy.length
        : values.length;
    for (var i = 0; i < copy; i++) {
      values[i] = localLegacy[i];
    }
    values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
    return values;
  }

  /// 播种盘面 + 让协调器建立冷读基线（否则它会把整份数组当成本次改动）。
  ///
  /// [localLegacy] 是历史长度的"本机值"夹具；落盘与内存 live 都先补齐成
  /// [currentLayoutSettings] 的 227 项当前布局。
  Future<void> seedDisk(List<String> localLegacy) async {
    final values = currentLayoutSettings(localLegacy);
    await File(p.join(dataPath, 'settings'))
        .writeAsString(jsonEncode(values), flush: true);
    appdata.settings = List<String>.of(values);
    await appdata.readSettings(await SharedPreferences.getInstance());
  }

  /// 构造并导入一份「最终新布局 227 项 + 版本章 '1'」包，返回导入后的
  /// R18 内置源可见性。用来覆盖 §7.2.4 的导入 OR 四组合。
  Future<bool> importR18Package({
    required bool localVisible,
    required bool packageVisible,
    bool legacyPackage = false,
  }) async {
    final local = List<String>.filled(kSettingsSlotCount, '', growable: true);
    ComicSourceSettings(r18SourcesVisible: localVisible).writeTo(local);
    await seedDisk(local);

    final List<String> imported;
    if (legacyPackage) {
      // 181 项旧布局包：没有 221 新槽，也没有 r18SourcesVisible 字段。
      imported = List<String>.filled(181, '');
    } else {
      final values = List<String>.filled(kSettingsSlotCount, '');
      values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
      ComicSourceSettings(r18SourcesVisible: packageVisible).writeTo(values);
      imported = values;
    }
    final pkg = p.join(workspace.path,
        'r18_or_${localVisible ? 1 : 0}_${packageVisible ? 1 : 0}_${legacyPackage ? 'legacy' : 'final'}.picadata');
    await File(pkg).writeAsBytes(buildPackage(settings: imported));
    // 导入是纯逻辑入口：设置合并与 221 派生都不经过任何 UI 确认/提示，
    // 直接成功返回即证明「导入引起的 R18 开启不弹提示」。
    final result = await UserDataTransfer.import(pkg);
    expect(result.ok, isTrue, reason: result.message);
    return ComicSourceSettings.fromSettings(diskSettings()).r18SourcesVisible;
  }

  group('导入设置走真实协调器', () {
    test('前缀按包覆盖，标签族与 AI 槽按旧索引恢复、非 AI 高号槽保本机', () async {
      // 本机：当前布局 227 项（18 计划后本机盘/基座都必须是 227；旧长度会先被迁移）。
      final local = localLayoutFixture('local');
      local[aiPromptTemplatesSettingIndex] =
          '[{"name":"本机标签","prompt":"本机提示词"}]';
      local[aiPromptTemplatesInitializedSettingIndex] = '1';
      local[aiPromptTagDefaultsMigrationSettingIndex] = '1';
      local[exploreCachePolicySettingIndex] = '2';
      local[aiCapabilityReadAppLogsSettingIndex] = '1';
      local[historyOpenModeSettingIndex] = '1';
      // JM 重组内存档位：**只有** 128/192/256 三个合法值，其它一律回落 128
      // （`normalizeJmRecombineMemoryLimit`）。这里刻意用两个**合法且不同**的
      // 档位（本机 192 / 包内 256），这样"保本机"才验得出来：若夹具用了非法值
      // （如 '64'），盘上会先被归一化成 '128'，再看结果是 '128' 就分不清"导入
      // 没写"还是"归一化写回"，等于把断言改成自证。
      local[jmRecombineMemorySettingIndex] = JmRecombineMemoryLimit.mib192.value;
      local[aiChineseReasoningSettingIndex] = '0';
      await seedDisk(local);

      // 包：**旧布局 181 项**（rawLen=181），值写在旧索引位置；导入侧按 90 条
      // 真映射生成新布局取值视图。132/137/180 等是旧布局时代的语义槽，
      // 保留旧索引正是为了测"旧包 → 新布局"的兼容导入（规则 ①②③）。
      final imported = List<String>.filled(181, 'pkg');
      imported[132] = '[{"name":"包内标签","prompt":"包内提示词"}]'; // 旧 132 → 新 180（标签族）
      imported[136] = '1'; // 旧 136 → 新 181（长期开关，随标签族）
      imported[137] = '0'; // 旧 137 → 新 182
      imported[180] = '1'; // 旧 180 → 新 183
      imported[175] = '1'; // 旧 175 → 新 143（非白名单，保本机）
      imported[176] = '0'; // 旧 176 → 新 172（AI 槽：按包恢复）
      imported[178] = '0'; // 旧 178 → 新 140（保本机）
      imported[179] =
          JmRecombineMemoryLimit.mib256.value; // 旧 179 → 新 131（保本机）
      imported[174] = '1'; // 旧 174 → 新 191（白名单，按包恢复）
      final pkg = p.join(workspace.path, 'protected.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      final settings = diskSettings();
      // 标签族：合法模板 → 经 commitPromptTagPatch 按包恢复。
      expect(settings[aiPromptTemplatesSettingIndex],
          '[{"name":"包内标签","prompt":"包内提示词"}]');
      expect(settings[aiPromptTagsLongTermSettingIndex], '1');
      expect(settings[aiPromptTemplatesInitializedSettingIndex], '0');
      expect(settings[aiPromptTagDefaultsMigrationSettingIndex], '1');
      // 其余非 AI 高号槽保本机。
      expect(settings[exploreCachePolicySettingIndex], '2');
      expect(settings[historyOpenModeSettingIndex], '1');
      // AI 槽 172 按旧 176 的包内值恢复（本机 '1' → 包内 '0'）。
      expect(settings[aiCapabilityReadAppLogsSettingIndex], '0');
      // 新 131 不在可导入白名单（非 AI 私有状态），所以包内旧 179 的 256
      // 必须被忽略、本机 192 原样保留。
      expect(settings[jmRecombineMemorySettingIndex],
          JmRecombineMemoryLimit.mib192.value,
          reason: '新 131 不在导入白名单：包内档位必须被忽略，本机合法档位保持不变');
      expect(settings[jmRecombineMemorySettingIndex],
          isNot(JmRecombineMemoryLimit.mib256.value));
      // 白名单新 191（旧 174）按包恢复。
      expect(settings[aiChineseReasoningSettingIndex], '1');
      // 前缀按包覆盖。
      expect(settings[0], 'pkg');
      // live 也被发布（协调器唯一的 publish 点）。
      expect(appdata.settings[0], 'pkg');
    });

    test('并发：标签提交与导入交错，两者都保留自己的成功写', () async {
      final local = localLayoutFixture('local');
      local[aiPromptTemplatesSettingIndex] = '[]';
      local[aiPromptTemplatesInitializedSettingIndex] = '1';
      local[aiPromptTagDefaultsMigrationSettingIndex] = '1';
      await seedDisk(local);

      // 标签侧并发提交（真实协调器的受保护通道）。
      final tagCommit = appdata.settingsCommit.commitPromptTagPatch(
        <int, String>{
          aiPromptTemplatesSettingIndex:
              '[{"name":"并发标签","prompt":"并发提示词"}]',
        },
        reason: 'promptTags',
      );

      // 旧布局 181 项包：旧 132（→新 180 受保护）、旧 180（→新 183 受保护）。
      final imported = List<String>.filled(181, 'pkg');
      imported[132] = '[{"name":"包内标签"}]';
      imported[180] = '0';
      final pkg = p.join(workspace.path, 'p.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));

      final importResult = await UserDataTransfer.import(pkg);
      await tagCommit;

      expect(importResult.ok, isTrue, reason: importResult.message);
      final settings = diskSettings();
      // 标签侧的写没有被导入回滚。
      expect(settings[aiPromptTemplatesSettingIndex],
          '[{"name":"并发标签","prompt":"并发提示词"}]');
      // 导入的前缀仍然生效。
      expect(settings[0], 'pkg');
      // 新 183 由标签侧独占，导入没写。
      expect(settings[aiPromptTagDefaultsMigrationSettingIndex], '1');
    });

    test('短包导入保留并发高号写，但按包覆盖已授权前缀 27', () async {
      final local = localLayoutFixture('local');
      local[27] = 'old-theme';
      local[exploreCachePolicySettingIndex] = '2';
      local[aiChineseReasoningSettingIndex] = '0';
      await seedDisk(local);

      // 27 属于 0..94 授权前缀；新 143（旧 175）才是本机私有高号槽。
      final concurrent = appdata.settingsCommit.commitPatch(
        <int, String>{
          27: 'concurrent-theme',
          exploreCachePolicySettingIndex: '1',
        },
        reason: 'themeAndCachePolicy',
      );

      final pkg = p.join(workspace.path, 'short.picadata');
      await File(pkg)
          .writeAsBytes(buildPackage(settings: List<String>.filled(95, 'pkg')));
      final importResult = await UserDataTransfer.import(pkg);
      await concurrent;

      expect(importResult.ok, isTrue, reason: importResult.message);
      final settings = diskSettings();
      expect(settings[27], 'pkg', reason: '已授权导入前缀必须按包覆盖');
      expect(settings[exploreCachePolicySettingIndex], '1',
          reason: '短包未授权高号槽须保留并发成功写');
      expect(settings[0], 'pkg');
      expect(settings[aiChineseReasoningSettingIndex], '0');
    });

    test('真短包缺失来源字段时 221 派生保留本机最新配置', () async {
      // 本机：当前布局 227 项（growable 不是必须，因为 221 < 227，writeTo 不会 add）。
      final local = List<String>.filled(kSettingsSlotCount, '');
      ComicSourceSettings(
        defaultSearchSource: 'picacg',
        enabled: {'ehentai': true},
      ).writeTo(local);
      await seedDisk(local);

      final imported = List<String>.filled(2, '');
      imported[1] = 'dd';
      expect(imported.length, 2,
          reason: '夹具必须真的缺少旧 63/82/171（新布局下由映射覆盖判据处理）');
      final pkg = p.join(workspace.path, 'derived171_short.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      final restored = ComicSourceSettings.fromSettings(diskSettings());
      expect(restored.defaultSearchSource, 'picacg');
      expect(restored.isEnabled('ehentai'), isTrue);
      expect(diskSettings()[comicSourceSettingsIndex], isNotEmpty);
      expect(
        () => jsonDecode(diskSettings()[comicSourceSettingsIndex]),
        returnsNormally,
      );
    });

    test('R18 导入 OR：本机关 + 导入关 = 关', () async {
      expect(
        await importR18Package(localVisible: false, packageVisible: false),
        isFalse,
      );
    });

    test('R18 导入 OR：本机关 + 导入开 = 开（导入不弹提示）', () async {
      expect(
        await importR18Package(localVisible: false, packageVisible: true),
        isTrue,
      );
    });

    test('R18 导入 OR：本机开 + 导入关 = 开（保持本机）', () async {
      expect(
        await importR18Package(localVisible: true, packageVisible: false),
        isTrue,
      );
    });

    test('R18 导入 OR：本机开 + 导入开 = 开', () async {
      expect(
        await importR18Package(localVisible: true, packageVisible: true),
        isTrue,
      );
    });

    test('R18 旧包缺字段：本机开保持开', () async {
      expect(
        await importR18Package(
          localVisible: true,
          packageVisible: false,
          legacyPackage: true,
        ),
        isTrue,
      );
    });

    test('R18 旧包缺字段：本机关保持关', () async {
      expect(
        await importR18Package(
          localVisible: false,
          packageVisible: false,
          legacyPackage: true,
        ),
        isFalse,
      );
    });

    test('95 项旧包按 63/82 派生 221，172 项长包可解析包内旧 171', () async {
      final local = List<String>.filled(kSettingsSlotCount, '');
      ComicSourceSettings(
        defaultSearchSource: 'picacg',
        enabled: {'ehentai': true},
      ).writeTo(local);
      await seedDisk(local);

      final legacy = List<String>.filled(95, '');
      legacy[1] = 'dd';
      legacy[63] = 'jm';
      legacy[82] = '101111';
      expect(legacy.length, 95);
      final legacyPkg = p.join(workspace.path, 'derived171_legacy.picadata');
      await File(legacyPkg).writeAsBytes(buildPackage(settings: legacy));
      expect((await UserDataTransfer.import(legacyPkg)).ok, isTrue);
      var restored = ComicSourceSettings.fromSettings(diskSettings());
      expect(restored.defaultSearchSource, 'jm');
      expect(restored.isEnabled('ehentai'), isFalse);

      // 旧 172 项长包：旧 171 是漫画源派生槽，18 计划后映射到新 221。
      // 用反向表取旧索引，避免在夹具里手写第二份映射真相。
      final legacyComicSourceSlot =
          oldIndexOfNewSettingSlot(comicSourceSettingsIndex)!;
      expect(legacyComicSourceSlot, 171);
      final modern = List<String>.filled(172, '');
      modern[legacyComicSourceSlot] = ComicSourceSettings(
        defaultSearchSource: 'komiic',
        enabled: {'ehentai': false},
      ).encode();
      expect(modern.length, 172, reason: '旧 171 可参与现代长包解析');
      final modernPkg = p.join(workspace.path, 'derived171_modern.picadata');
      await File(modernPkg).writeAsBytes(buildPackage(settings: modern));
      expect((await UserDataTransfer.import(modernPkg)).ok, isTrue);
      restored = ComicSourceSettings.fromSettings(diskSettings());
      expect(restored.defaultSearchSource, 'komiic');
      expect(restored.isEnabled('ehentai'), isFalse);
    });

    test('白名单新 108/137/191（旧 172/173/174）按包恢复，缺失则保本机', () async {
      final local = localLayoutFixture('');
      local[jmDownloadImageEncodingSettingIndex] =
          JmDownloadImageEncoding.legacyJpeg.value;
      local[favoriteQueryDisplayOrderSettingIndex] =
          FavoriteQueryDisplayOrder.typeContentSource.value;
      local[aiChineseReasoningSettingIndex] = '0';
      await seedDisk(local);

      // 旧布局 181 项包：值写在旧 172/173/174，导入时映射到新 108/137/191。
      final imported = List<String>.filled(181, '');
      imported[172] = JmDownloadImageEncoding.losslessPng.value;
      imported[173] = FavoriteQueryDisplayOrder.sourceTypeContent.value;
      imported[174] = '1';
      final pkg = p.join(workspace.path, 'allowlist.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));
      expect((await UserDataTransfer.import(pkg)).ok, isTrue);

      var settings = diskSettings();
      expect(settings[jmDownloadImageEncodingSettingIndex],
          JmDownloadImageEncoding.losslessPng.value);
      expect(settings[favoriteQueryDisplayOrderSettingIndex],
          FavoriteQueryDisplayOrder.sourceTypeContent.value);
      expect(settings[aiChineseReasoningSettingIndex], '1');

      // 旧包（95 项）没有这三槽 → 全部保本机（原始长度 95 覆盖不到旧 172+）。
      await seedDisk(settings);
      final legacyPkg = p.join(workspace.path, 'legacy.picadata');
      await File(legacyPkg)
          .writeAsBytes(buildPackage(settings: List<String>.filled(95, '')));
      expect((await UserDataTransfer.import(legacyPkg)).ok, isTrue);
      settings = diskSettings();
      expect(settings[jmDownloadImageEncodingSettingIndex],
          JmDownloadImageEncoding.losslessPng.value);
      expect(settings[favoriteQueryDisplayOrderSettingIndex],
          FavoriteQueryDisplayOrder.sourceTypeContent.value);
      expect(settings[aiChineseReasoningSettingIndex], '1');
    });

    test('未知高版本分组元数据在动库前失败，设置也不被写', () async {
      await seedDisk(List<String>.filled(181, 'local'));
      final snapshot = FavoriteGroupsPortableSnapshot(
        originId: 'o1',
        groups: const <FavoriteGroupPortableEntry>[
          FavoriteGroupPortableEntry(
              groupId: 'default',
              displayName: '默认组',
              groupOrder: 0,
              isDefault: true),
        ],
        folders: const <FavoriteFolderPortableEntry>[],
      );
      final json = snapshot.toJson();
      json['format_version'] = kFavoriteGroupsPortableFormatVersion + 9;
      final pkg = p.join(workspace.path, 'high.picadata');
      await File(pkg).writeAsBytes(buildPackage(
        settings: List<String>.filled(181, 'pkg'),
        extraFiles: <String, List<int>>{
          'local_favorite.db': favoriteDbBytes(workspace),
          kFavoriteGroupsPortableEntryName: utf8.encode(jsonEncode(json)),
        },
      ));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse);
      expect(result.message, contains('高于'));
      // 预校验在动库与提交设置之前：盘上仍是本机值。
      expect(diskSettings()[0], 'local');
    });
  });
}
