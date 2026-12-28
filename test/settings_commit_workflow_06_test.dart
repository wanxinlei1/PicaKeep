/// 06 S1 · 公共设置提交的**工作流**测试（真实 base / 真实 prefs / 真实文件）。
///
/// 与 `settings_commit_coordinator_test.dart` 的分工：那个文件测协议本身；这里测
/// 真实调用方接进来以后的行为——`Appdata.updateSettings`、`Appdata.setSearchMode`、
/// `ComicSourcePreferences.save`、AI 标签控制器，在同一份 settings 上交错提交。
///
/// 这些用例防的是"只测单个入口都过、一起跑就丢数据"：改动前四条物理写入口各自
/// 持有整份快照，谁后写完谁赢；现在它们共用一条按文件路径串行的队列，并且只有
/// 标签协议能写 132/137/180。
///
/// ## 私有系统临时目录（不许省）
///
/// 重置用例走**真实** `clearAppdata()`，末尾的 `eraseCache()` 会把
/// `Directory.systemTemp/picakeep/local_library_cache/archive_covers` 这类"旧版本
/// 生成目录"也算进清理范围（`LocalCoverCache.installLegacyProtection`），而那里的
/// `.part`/`.partial` 刻意不受 `CoverCacheGuard` 保护。共享的真实系统临时目录上，
/// 那可能是别的用例、别的进程正在写的在飞文件。
///
/// 因此本文件的 `Directory.systemTemp` 被**全局**改写成自己 root 内的
/// `<root>/system-temp`：`IOOverrides.global` 对 `Zone.root`（收藏队列
/// `runExclusive`、封面账本 `_publish` 都在那里跑）同样生效，`PathProvider`
/// 或 `App.cachePath` 覆盖做不到这一点。覆盖在 `setUpAll` 里、`App.init`
/// **之前**装好，在 `tearDownAll` 的 `finally` 中恢复，避免影响同进程其它用例；
/// 生产清理语义一个字都没改，只是把"系统临时目录"这个环境量换成私有目录，所以
/// 既不需要 `--concurrency=1`，也不可能删到任何人真实共享的缓存。
///
/// 重置用例还会在私有 temp 里放一份"别的进程在飞文件"替身
/// （`external-process/session-a/sentinel.part`），并在真实重置成功后断言它仍在；
/// **绝不在真实共享的 `<系统临时目录>/picakeep/...` 下创建任何 `.part` 文件**。
///
/// ## 普通用户目录（同不许省）
///
/// 只改 `Directory.systemTemp` 不够。`LocalFavoriteGroupService.init` 在
/// `groupRootPath` 缺省时会调 `getCurrentManagedDataRoot()`，`HistoryManager.init`
/// 会调 `getManagedDataRoots()`；两者都回落到 `getApplicationSupportDirectory()`。
/// 而"测试里没有注册 path_provider 所以必抛 `UnimplementedError`"这个假设**不成立**：
/// 本仓 `.dart_tool/flutter_build/dart_plugin_registrant.dart` 的 Windows 分支就列有
/// `PathProviderWindows.registerWith()`。真落到注册实现上，它会给出
/// `%APPDATA%\<company>\<product>`——`history.init()` 会直接打开**真实** history.db，
/// 重置还能删到真实数据。
///
/// 所以本文件在 `App.init` **之前**把 `PathProviderPlatform.instance` 换成
/// `_RootedPathProvider`：support / cache / temporary 一律对齐到本用例已经显式使用的
/// `<root>/data`、`<root>/cache`、`<root>/system-temp`，其余**未注入**的普通目录
/// （documents / library / downloads / external）显式抛。这样那两处回落要么落进
/// root 里与显式根同一个位置，要么当场炸出来，不存在第三种结果；实际落点由用例内
/// 断言逐条核验。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqlite3/open.dart';

/// 真实的 SharedPreferences 平台失败：指定键的写入返回 false。
class _FailSettingsPrefsStore extends InMemorySharedPreferencesStore {
  _FailSettingsPrefsStore() : super.empty();

  int remainingFailures = 0;
  bool failClear = false;
  int clearAttempts = 0;
  Future<void> Function()? beforeClear;

  @override
  Future<bool> clear() async {
    clearAttempts++;
    await beforeClear?.call();
    if (failClear) return false;
    return super.clear();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == 'flutter.settings' && remainingFailures > 0) {
      remainingFailures--;
      return false;
    }
    return super.setValue(valueType, key, value);
  }
}

/// 私有系统临时目录覆盖：只改 `Directory.systemTemp`，其余沿用真实 IO，
/// async type 补 SDK 缺失终止符。
///
/// 必须是 `global`（而不是 `runZoned`）级覆盖：`CoverLifecycleStore.forCurrentRoot`
/// 与 `coverOwnerBindings` 的发布都在 `Zone.root` 里跑，那里只看得到全局值。
final class _PrivateSystemTemp extends IOOverrides {
  _PrivateSystemTemp(this.systemTemp);

  final Directory systemTemp;

  @override
  Directory getSystemTempDirectory() => systemTemp;

  // Dart 3.11.4 的 `IOOverrides.fseGetType` 基类实现直接 `utf8.encode(path)`，
  // 缺了原生 type 探测要求的 NUL 终止符，装了覆盖后 async 探测会全部
  // `notFound`（B97 实测）；显式补 `\u0000` 后与无覆盖的真实原生结果一致。
  // `followLinks` 原值透传，不 mock 任何类型/目录/文件。
  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) =>
      super.fseGetType('$path\u0000', followLinks);
}

/// 只删本用例自己的 root。Windows 上孤儿 sqlite 句柄会短暂占住文件，重试几次；
/// 仍失败就留在真实临时目录里——只影响清理，不影响"扫描范围是否越界"的结论，
/// 不能因此把通过的用例判红，更不能盖掉真正的断言失败。
Future<void> _deleteOwnRoot(Directory root) async {
  for (var attempt = 0; attempt < 5; attempt++) {
    try {
      if (!await root.exists()) return;
      await root.delete(recursive: true);
      return;
    } on FileSystemException {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

/// 把 path_provider 的**全部**普通落点收进本用例 root，或当场拒绝。
///
/// 背景：`LocalFavoriteGroupService.init`（`groupRootPath` 缺省）与
/// `HistoryManager.init` 都会回落到 `getApplicationSupportDirectory()`，而 Windows
/// 上 `PathProviderWindows` 会真的被注册进 `flutter test` 的插件注册表。也就是说
/// "测试里 path_provider 一定抛"是不成立的：真注册上就会拿到真实 `%APPDATA%`。
///
/// 因此这里只有两种结果：**收进 root**（support/cache/temporary，测试确实要用）或
/// **抛出**（documents/library/downloads/external，本文件不需要，绝不允许静默落到
/// 真实用户目录）。任何"返回真实路径"的分支都不存在。
///
/// 三个"可用"目录刻意与 `App.init` 拿到的 `data`/`cache`、以及 `systemTemp` **对齐**：
/// 生产里 `getApplicationSupportDirectory()` 就是 `App.dataPath` 的来源，
/// `getTemporaryDirectory()` 与 `Directory.systemTemp` 也是同一个目录。对齐之后，
/// 回落得到的受管根与测试显式打开的根是同一个，不会出现"两套根并存"的假象。
final class _RootedPathProvider extends PathProviderPlatform {
  _RootedPathProvider({
    required this.dataPath,
    required this.cachePath,
    required this.tempPath,
  });

  final String dataPath;
  final String cachePath;
  final String tempPath;

  String _created(String path) {
    Directory(path).createSync(recursive: true);
    return path;
  }

  Never _refuse(String api) =>
      throw StateError('$api 未注入到本用例 root：该路径不在测试隔离范围内，禁止回落到真实用户目录');

  @override
  Future<String?> getApplicationSupportPath() async => _created(dataPath);

  @override
  Future<String?> getApplicationCachePath() async => _created(cachePath);

  @override
  Future<String?> getTemporaryPath() async => _created(tempPath);

  @override
  Future<String?> getApplicationDocumentsPath() async =>
      _refuse('getApplicationDocumentsPath');

  @override
  Future<String?> getLibraryPath() async => _refuse('getLibraryPath');

  @override
  Future<String?> getDownloadsPath() async => _refuse('getDownloadsPath');

  @override
  Future<String?> getExternalStoragePath() async =>
      _refuse('getExternalStoragePath');

  @override
  Future<List<String>?> getExternalCachePaths() async =>
      _refuse('getExternalCachePaths');

  @override
  Future<List<String>?> getExternalStoragePaths({
    StorageDirectory? type,
  }) async =>
      _refuse('getExternalStoragePaths');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
  );

  late Directory root;
  late bool productionHasProtectedCommit;
  final previousStore = SharedPreferencesStorePlatform.instance;
  late _FailSettingsPrefsStore prefsStore;

  late String settingsPath;

  /// `setUpAll` 装覆盖前先记住进程里已有的值，`tearDownAll` 原样还原。
  IOOverrides? previousOverrides;
  PathProviderPlatform? previousPathProvider;
  late Directory systemTemp;

  /// 覆盖装上之前的真实系统临时目录（`root` 就建在它下面）。只用于断言"它已经
  /// 不在扫描根里"，**从不**在它下面创建任何文件。
  late String sharedSystemTempPath;

  /// `setUpAll` 走到哪一步：清理不能假设它一定成功（`late` 字段会抛）。
  var overridesInstalled = false;
  var pathProviderInstalled = false;
  var rootIsReady = false;

  /// `App` 路径是否已经就绪。收敛句柄要读 `App.dataPath`，它在 `App.init` 之前
  /// 是 `late` 未赋值状态——`setUpAll` 半途失败时不能让它再抛一次盖掉真因。
  var appReady = false;

  /// 清理阶段单步收尾：一步失败不许让后面的清理（尤其还原 IOOverrides）被跳过，
  /// 也不许把「已经失败」改写成「清理时崩溃」而盖掉真正的断言失败。
  Future<void> quietly(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      // 清理失败只影响本用例自己的收尾，不能改变测试结论。
    }
  }

  /// path_provider 侧所有"普通用户目录"的真实解析结果。用于逐条核验它们全在
  /// 本用例 root 内——不是"应该不会崩"，而是"解析出来的每个路径都受控"。
  Future<List<String>> ordinaryDirectoryPaths() async => <String>[
        (await getApplicationSupportDirectory()).path,
        (await getApplicationCacheDirectory()).path,
        (await getTemporaryDirectory()).path,
      ];

  /// 历史库当前的物理文件（`PRAGMA database_list` 的 main 库；内存库返回空）。
  List<String> historyDatabaseFiles() {
    final files = <String>[];
    try {
      // `databases` 本身就会碰到 `late _db`：未初始化时必须在这里接住，
      // 否则清理阶段会被一个"没有可核验路径"变成崩溃。
      for (final db in appdata.history.databases) {
        final rows = db
            .select('PRAGMA database_list;')
            .where((row) => row['name'] == 'main');
        if (rows.isEmpty) continue;
        final file = rows.first['file'] as String? ?? '';
        if (file.isNotEmpty) files.add(file);
      }
    } catch (_) {
      // 未初始化 / 已关闭 / 内存库：没有可核验的物理路径，交给上层断言定夺。
    }
    return files;
  }

  /// 收藏分组 sidecar 的物理路径；服务未就绪时为空。
  String? groupSidecarPath() =>
      LocalFavoriteGroupService.instance.context?.sidecarPath;

  /// 运行期**实测到**的受管物理路径（历史库 main 文件 + 分组 sidecar）。
  ///
  /// 为什么要在句柄还活着时记下来：`tearDownAll` 里句柄已关闭，再读
  /// `PRAGMA database_list` / `service.context` 只会得到空值——那样的断言恒真，
  /// 等于没有。这里保存"当时确实解析出来的路径"，收尾时断言的是这份实测记录。
  final observedManagedPaths = <String>{};

  /// 记录当前受管路径（调用点必须保证句柄可用）。
  void recordManagedPaths() {
    observedManagedPaths.addAll(historyDatabaseFiles());
    final sidecar = groupSidecarPath();
    if (sidecar != null && sidecar.isNotEmpty) {
      observedManagedPaths.add(sidecar);
    }
  }

  /// 把"所有受管路径"和 root 比对，返回越界清单（空表示全部受控）。
  List<String> pathsOutsideRoot(Iterable<String?> candidates) => candidates
      .whereType<String>()
      .map((path) => p.normalize(path))
      .where((path) =>
          path.isNotEmpty && !p.isWithin(p.normalize(root.path), path))
      .toList();

  Future<List<String>> readDisk() async {
    final file = File(settingsPath);
    if (!await file.exists()) return const <String>[];
    return (jsonDecode(await file.readAsString()) as List)
        .map((item) => item.toString())
        .toList();
  }

  /// 把夹具数组盖成**当前阶段布局**（227 项 + 226 当前版本章 `'a1'`）。
  ///
  /// 18 计划接线后 `readSettings` 第一行按「磁盘原始长度 + 226 章」判读：
  /// * 227 项但 226 是空串 = 计划 §6.2 的「未盖章新布局」**阻断态**，冷读会
  ///   直接抛 `SettingsCommitException`；
  /// * 227 项 + 当前章才是"已完成布局迁移的正常盘"。
  ///
  /// 本文件验的是提交协调器 / 恢复 / 重置，不是布局迁移，所以夹具起点必须是
  /// 合法当前布局；盖章由夹具显式完成，别让迁移模块替它盖（那会引入备份与
  /// 写盘，断言对象就变成迁移产物）。
  List<String> currentLayoutDisk(List<String> values) {
    expect(values.length, kSettingsSlotCount,
        reason: '当前布局夹具必须正好 227 项');
    final disk = List<String>.of(values);
    disk[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
    return disk;
  }

  Future<void> writeDisk(List<String> values) async {
    await File(settingsPath).parent.create(recursive: true);
    await File(settingsPath).writeAsString(jsonEncode(values), flush: true);
  }

  Future<List<String>> readPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList('settings') ?? const <String>[];
  }

  void bindFixtureAppdata() {
    appdata = Appdata();
    final data = appdata;
    AiPromptTagSettingsController.instance.configureStorage(
      settingsProvider: () => data.settings,
      ensureStorageReady: () => data.ensureSettingsReady(),
      persistSettings: () => data.updateSettings(),
      commitPromptTagSettings: (changes) =>
          data.settingsCommit.commitPromptTagPatch(changes),
    );
  }

  Future<void> createPreparedCrash({
    required List<String> diskBefore,
    required Map<int, String> changes,
  }) async {
    await writeDisk(diskBefore);
    final coordinator = SettingsCommitCoordinator(
      settingsPath: () => settingsPath,
      readLiveSettings: () => appdata.settings,
      defaultsProvider: () => Appdata.defaultSettingsValues,
      onStage: (stage) {
        if (stage == SettingsCommitStage.afterDiskReplace) {
          throw SettingsCommitSimulatedCrash(stage);
        }
      },
    );
    await expectLater(
      coordinator.commitPromptTagPatch(changes),
      throwsA(isA<SettingsCommitSimulatedCrash>()),
    );
  }

  setUpAll(() async {
    // ① 覆盖装上之前，先在**真实**系统临时目录里建本用例的总根：`root` 同时也是
    //   "修复前会被当成共享 temp 扫描"的那个目录，`root/system-temp` 才是修复后
    //   的私有 temp。`data`/`cache` 都是绝对路径，之后不受覆盖影响。
    sharedSystemTempPath = Directory.systemTemp.path;
    root = await Directory.systemTemp.createTemp('pk_settings_workflow_06_');
    rootIsReady = true;
    previousOverrides = IOOverrides.current;
    previousPathProvider = PathProviderPlatform.instance;
    systemTemp = Directory('${root.path}/system-temp');
    await systemTemp.create(recursive: true);
    IOOverrides.global = _PrivateSystemTemp(systemTemp);
    overridesInstalled = true;
    // 普通用户目录也必须隔离：两处 init 的回落都在 App.init 之后才发生，但换成
    // 这个 provider 必须在任何路径被读之前完成，所以和 temp 覆盖一起装。
    // 刻意与 App.init / systemTemp 用同一批路径，避免"回落根 ≠ 显式根"的假象。
    PathProviderPlatform.instance = _RootedPathProvider(
      dataPath: '${root.path}/data',
      cachePath: '${root.path}/cache',
      tempPath: systemTemp.path,
    );
    pathProviderInstalled = true;
    await App.init(
      dataPathOverride: '${root.path}/data',
      cachePathOverride: '${root.path}/cache',
    );
    appReady = true;
    settingsPath = '${App.dataPath}/settings';
    final productionSettings = appdata.settings;
    productionHasProtectedCommit =
        productionSettings.length > settingsPromptDefaultsMigrationSlot &&
            AiPromptTagSettingsController.instance.hasProtectedCommit;
    // 覆盖必须是**全局**生效：生产清理与账本发布都跑在 `Zone.root`。只装
    // `runZoned` 级别的覆盖在这里会失效，所以钉的就是根 zone 读到的值。
    final rootZoneTemp = Zone.root.run(() => Directory.systemTemp.path);
    expect(p.equals(rootZoneTemp, systemTemp.path), isTrue,
        reason: '私有系统临时目录必须是全局覆盖，App.init 之前装好且 Zone.root 里生效');
    expect(
      p.isWithin(p.normalize(sharedSystemTempPath), p.normalize(root.path)),
      isTrue,
      reason: 'root 必须在**真实**系统临时目录里创建，覆盖只作用于其下的 system-temp',
    );
    expect(
      [App.dataPath, App.cachePath].every((path) => path.startsWith(root.path)),
      isTrue,
      reason: 'App/data/cache 必须全在本用例自己的 root 内',
    );
    // path_provider 的普通落点也必须逐条受控：不是"应该不会崩"，而是"解析出来的
    // 每个路径都等于本用例显式使用的那一个"。这条与 systemTemp 断言一起把环境量钉住。
    final ordinaryPaths = await ordinaryDirectoryPaths();
    final expectedOrdinaryPaths = <String>[
      App.dataPath,
      App.cachePath,
      systemTemp.path,
    ];
    expect(ordinaryPaths, hasLength(expectedOrdinaryPaths.length));
    for (var i = 0; i < expectedOrdinaryPaths.length; i++) {
      expect(p.equals(ordinaryPaths[i], expectedOrdinaryPaths[i]), isTrue,
          reason: 'path_provider 第 $i 个普通目录必须与 App.init / 私有 temp 对齐：'
              '${ordinaryPaths[i]} != ${expectedOrdinaryPaths[i]}');
    }
    expect(pathsOutsideRoot(ordinaryPaths), isEmpty,
        reason: 'path_provider 解析出的普通目录必须全部落在本用例 root 内');
    // 未注入的普通目录必须当场拒绝，不能静默给出真实路径。
    await expectLater(
      getApplicationDocumentsDirectory(),
      throwsA(isA<StateError>()),
      reason: '未注入的普通目录必须显式失败，禁止回落到真实用户目录',
    );
  });

  setUp(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    prefsStore = _FailSettingsPrefsStore();
    SharedPreferencesStorePlatform.instance = prefsStore;
    bindFixtureAppdata();
    await File(settingsPath).parent.create(recursive: true);
    // 上一个用例可能故意把 settings 路径换成**目录**来注入"磁盘不可读"
    // （见「冷读与恢复」组）；它若在还原前失败，残留目录会让本用例的
    // writeAsString 撞 errno 5，反而盖掉真正的失败原因。只清理本用例数据根
    // 下的这一个残留，不碰别的路径。
    if (await FileSystemEntity.type(settingsPath) ==
        FileSystemEntityType.directory) {
      await Directory(settingsPath).delete(recursive: true);
    }
    // 本文件的用例会故意制造 prepare 崩溃并留下 journal（pending.json）。若上一
    // 例在断言前失败，残留记录会把本用例的冷读 / 提交带进永久阻断（那是上一例
    // 的现场，不是本用例的起点）。这里把本用例数据根下的 journal 目录整体清掉，
    // 每个用例都从"无 pending"起跑；用例内部要用时自己调 createPreparedCrash。
    final journalDir = Directory(
        '${File(settingsPath).parent.path}${Platform.pathSeparator}settings_commit');
    if (await journalDir.exists()) {
      await journalDir.delete(recursive: true);
    }
    // 夹具起点 = **已完成布局迁移的正常盘面**：live / disk / 冷读基线都是
    // 「227 项 + 当前版本章」。227 + 空章是计划 §6.2 的未盖章阻断态，冷读用例
    // 必须从合法盘面起跑（迁移分支由迁移/接线测试覆盖，不在这里重复）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    await writeDisk(appdata.settings);
    appdata.settingsCommit.registerColdReadBaseline(appdata.settings);
    // 先走真实归一化，后续断言比较稳定基线，不把首次补齐算成本次改动。
    await appdata.updateSettings();
  });

  tearDownAll(() async {
    // 断言失败也要走完：先收敛句柄与在飞发布，再删自己的 root，最后还原全局量。
    // 每一步单独吞异常：一步失败不能让后面的清理（尤其还原 IOOverrides）被跳过。
    try {
      if (rootIsReady && appReady) {
        await quietly(() => appdata.settingsCommit.settle());
        await quietly(() async {
          HistoryManager().dispose();
          await LocalFavoritesManager().dispose();
          await LocalFavoriteGroupService.instance.debugReset();
        });
        await quietly(coverOwnerBindingsSettledForTesting);
        // 重置用例成功后会重建 Appdata（同路径）并重开 legacy 句柄；这里再收一次，
        // 保证账本句柄与任何迟到发布都已结束，删除 root 时不会碰到别人的文件。
        await quietly(() async {
          final store = await CoverLifecycleStore.forCurrentRoot();
          await store.close();
        });
        SettingsCommitCoordinator.debugResetAllPathState();
        // 删 root 之前先把两条"环境量没越界"钉成硬前提，任一失败就判红：
        // ① 已登记的旧封面扫描根必须都在 root 内；② 运行期**实测**到的受管物理
        //    路径（历史库 main 文件 + 分组 sidecar）必须都在 root 内。
        //    ② 用的是句柄还活着时记下的 `observedManagedPaths`；此处句柄已关，
        //    再现场去读只会得到空值，那种断言恒真、等于没写。
        final escaped = CoverCacheGuard.legacyLocalRoots
            .where((registered) => !p.isWithin(root.path, registered))
            .toList();
        expect(escaped, isEmpty, reason: '所有已登记的旧封面扫描根都必须落在本用例自己的 root 内');
        final escapedManaged = pathsOutsideRoot(observedManagedPaths.toList());
        expect(escapedManaged, isEmpty,
            reason: '历史库与分组 sidecar 的物理路径必须落在本用例自己的 root 内');
      }
    } finally {
      // 三层 finally 的用意：prefs/删除/覆盖还原各自独立，任何一层抛错都不会
      // 让最后一层（还原全局 IOOverrides）被跳过——那才是真正的跨用例污染。
      try {
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = previousStore;
        if (pathProviderInstalled) {
          PathProviderPlatform.instance = previousPathProvider!;
        }
      } finally {
        try {
          if (rootIsReady) await _deleteOwnRoot(root);
        } finally {
          // 还原放在最后：任何迟到发布只可能落在已删的自己 root 里，绝不落到
          // 真实共享的系统临时目录。
          if (overridesInstalled) IOOverrides.global = previousOverrides;
        }
      }
    }
  });

  group('Appdata.updateSettings：快照 delta 只写自己改的槽', () {
    test('改一个开关不会回滚别人已提交、但 live 尚未看到的字段', () async {
      final peer = List<String>.of(appdata.settings);
      peer[4] = '0';
      peer[5] = '0';
      await writeDisk(peer);

      appdata.settings[1] = 'ld';
      final commit = appdata.updateSettings();
      // 本次 delta 已捕获，模拟排队期间另一个 UI 修改无关 live 槽。
      appdata.settings[4] = 'late-local';
      await commit;

      final after = await readDisk();
      expect(after[1], 'ld');
      expect(after[4], '0', reason: '旧快照不得覆盖别人成功的写');
      expect(after[5], '0');
      expect(appdata.settings[4], 'late-local', reason: '发布本次变化不能抹掉排队期间的新修改');
      expect(await readPrefs(), after);
    });

    test('peer 槽不被下一次 capture 误认成本地差量', () async {
      final peer = List<String>.of(appdata.settings)..[170] = 'peer-authority';
      await writeDisk(peer);
      appdata.settings[1] = 'ld';
      await appdata.updateSettings();

      expect(appdata.settingsCommit.captureSnapshotDelta(), isEmpty,
          reason: 'peer authority 与未变化的陈旧 live 不应制造 delta');
      appdata.settings[2] = 'later-local';
      await appdata.updateSettings();

      final after = await readDisk();
      expect(after[170], 'peer-authority');
      expect(after[1], 'ld');
      expect(after[2], 'later-local');
    });

    test('受保护三槽不进普通快照：即使 live 里被就地改脏也不落盘', () async {
      final disk = currentLayoutDisk(Appdata.defaultSettingsValues);
      disk[settingsPromptTemplatesSlot] = '["committed"]';
      disk[settingsPromptDefaultsMigrationSlot] = '1';
      await writeDisk(disk);
      appdata.settingsCommit.registerColdReadBaseline(disk);

      // 模拟某处旧代码就地改了受保护槽（本次改动前的标签实现就是这样）。
      appdata.settings[settingsPromptTemplatesSlot] = '["stale"]';
      appdata.settings[settingsPromptDefaultsMigrationSlot] = '0';
      appdata.settings[1] = 'vd';
      await appdata.updateSettings();

      final after = await readDisk();
      expect(after[settingsPromptTemplatesSlot], '["committed"]',
          reason: '普通 updateSettings 无权改写受保护槽');
      expect(after[settingsPromptDefaultsMigrationSlot], '1');
      expect(after[1], 'vd');
      expect(appdata.settings[settingsPromptTemplatesSlot], '["committed"]',
          reason: 'live 的受保护槽被权威纠正回来');
    });

    test('归一化产生的变化也一并落盘（不是只写调用方改的槽）', () async {
      final disk = currentLayoutDisk(Appdata.defaultSettingsValues);
      disk[aiChineseReasoningSettingIndex] = 'dirty-value';
      await writeDisk(disk);
      appdata.settingsCommit.registerColdReadBaseline(disk);
      appdata.settings[aiChineseReasoningSettingIndex] = 'dirty-value';

      await appdata.updateSettings();
      expect((await readDisk())[aiChineseReasoningSettingIndex], '0',
          reason: '写回也走归一化，脏值不能长期留在盘上');
    });

    test('归一化把脏值改回已发布权威时，原脏值不得被写盘（真实 raw 落盘回归）', () async {
      // 生产事故形状：盘上已发布 174='0'，某处把 live 写成 'true' 后调 updateSettings。
      // 归一化会把它改回 '0'（= 已发布权威），此时第二次 capture 会把 174 从 pending
      // 中移除；若那次捕获只做 addAll 累加，首次捕获的 'true' 会留在 delta 里写盘，
      // 规范化等于白做。这里断言 disk / prefs / live 三处都不能出现 raw 'true'。
      //
      // 基线取 setUp 跑完真实归一化后的**稳定盘面**，不自己重造一份默认值：否则
      // prefs 镜像与磁盘可能是两份不同的数组，这条断言就会被无关差异干扰。
      final settled = await readDisk();
      expect(settled[aiChineseReasoningSettingIndex], '0',
          reason: '基线：174 已发布规范值 0');
      expect(settled[jmRecombineMemorySettingIndex], '128',
          reason: '基线：179 已发布规范值 128');

      appdata.settings[aiChineseReasoningSettingIndex] = 'true';
      appdata.settings[jmRecombineMemorySettingIndex] = '64';
      // 同时改一个**真的有本地差量**的槽：否则规范化后 delta 恰好为空、提交根本
      // 不发生，"盘上没有 true"就成了空断言。有了它，这一轮必然落盘，才能证明
      // 落盘内容里确实不含两个 raw 值。
      appdata.settings[1] = 'ld';
      await appdata.updateSettings();

      final after = await readDisk();
      expect(after[1], 'ld', reason: '本地真实差量必须照常落盘（不是靠不写来通过）');
      expect(after[aiChineseReasoningSettingIndex], '0',
          reason: '174 的 raw true 绝不能落盘——归一化结果必须替换首次捕获的 delta');
      expect(after[jmRecombineMemorySettingIndex], '128',
          reason: '179 非法档位必须落成规范 128，而不是原样写 64');
      expect(after[jmRecombineMemorySettingIndex], isNot('64'));
      expect(await readPrefs(), after, reason: 'prefs 镜像必须与 disk 一致，不能留 raw 值');
      expect(appdata.settings[aiChineseReasoningSettingIndex], '0',
          reason: 'live 也要是规范值');
      expect(appdata.settings[jmRecombineMemorySettingIndex], '128');
    });

    test('归一化替换 delta 不会丢掉另一个调用方尚未提交的本地差量', () async {
      // 先捕获一份"别的调用方改了 175、还没提交"的本地差量。
      appdata.settings[exploreCachePolicySettingIndex] = '1';
      expect(appdata.settingsCommit.captureSnapshotDelta(),
          contains(exploreCachePolicySettingIndex),
          reason: '夹具前提：175 已进入 pending');

      // 再在同一轮里把 174 写成脏值，触发"归一化改回权威"的第二条路径。
      appdata.settings[aiChineseReasoningSettingIndex] = 'true';
      await appdata.updateSettings();

      final after = await readDisk();
      expect(after[exploreCachePolicySettingIndex], '1',
          reason: '替换成第二次 capture 的完整副本时，别人的 pending 差量必须一起带上');
      expect(after[aiChineseReasoningSettingIndex], '0');
    });

    test('prefs 镜像失败：disk 回滚到提交前，且抛 StateError 兼容语义', () async {
      final before = await readDisk();
      prefsStore.remainingFailures = 1;
      appdata.settings[1] = 'da';

      await expectLater(appdata.updateSettings(), throwsA(isA<StateError>()));
      expect(await readDisk(), before, reason: '磁盘权威必须回到提交前');
    });

    test('没有任何变化时不写文件（幂等重复保存零成本）', () async {
      final mtimeBefore = await File(settingsPath).lastModified();
      await appdata.updateSettings();
      await appdata.updateSettings();
      expect(await File(settingsPath).lastModified(), mtimeBefore);
    });
  });

  group('setSearchMode：可等待、只写槽 1', () {
    test('成功后 disk/prefs/live 一致，返回的 Future 可 await', () async {
      await appdata.setSearchMode(2);
      expect(appdata.settings[1], 'ld');
      expect((await readDisk())[1], 'ld');
      expect((await readPrefs())[1], 'ld');
      expect(appdata.getSearchMode(), 2);
    });

    test('非法 mode 抛 RangeError 且不写盘', () async {
      final before = await readDisk();
      expect(() => appdata.setSearchMode(9), throwsRangeError);
      expect(await readDisk(), before);
    });

    test('与 updateSettings 并发：两个槽都保留', () async {
      appdata.settings[2] = '0';
      await Future.wait(<Future<void>>[
        appdata.setSearchMode(1),
        appdata.updateSettings(),
      ]);
      final after = await readDisk();
      expect(after[1], 'da');
      expect(after[2], '0');
    });
  });

  group('ComicSourcePreferences：纯持久段走同一队列', () {
    test('来源开关保存不触发标签提交，也不覆盖受保护槽', () async {
      final disk = currentLayoutDisk(Appdata.defaultSettingsValues);
      disk[settingsPromptTemplatesSlot] = '["committed"]';
      disk[settingsPromptDefaultsMigrationSlot] = '1';
      await writeDisk(disk);
      appdata.settingsCommit.registerColdReadBaseline(disk);
      appdata.settings[settingsPromptTemplatesSlot] = '["stale"]';

      await ComicSourcePreferences.save({20: '2'}, sourceKey: null);

      final after = await readDisk();
      expect(after[20], '2');
      expect(after[settingsPromptTemplatesSlot], '["committed"]',
          reason: '来源保存不能碰受保护三槽');
      expect(after[settingsPromptDefaultsMigrationSlot], '1');
    });

    test('171 派生槽按合并后的权威重新编码', () async {
      final config = ComicSourceSettings.fromSettings(appdata.settings);
      config.enabled['komiic'] = false;
      await ComicSourcePreferences.saveConfig(config);

      final after = await readDisk();
      final decoded = ComicSourceSettings.fromSettings(after);
      expect(decoded.isEnabled('komiic'), isFalse);
      expect(after[comicSourceSettingsIndex], isNotEmpty);
    });

    test('fresh-state 整表替换等待后读取最新权威并保留本地 dirty', () async {
      final sourcePath = '${root.path}/fresh_source.data';
      final source = ComicSource.named(
        key: 'jm',
        name: 'JM fixture',
        requiresLogin: false,
        sourceDataPath: sourcePath,
        data: <String, dynamic>{'old': true},
      );
      await File(sourcePath).writeAsString(
        jsonEncode(<String, dynamic>{'token': 'fresh'}),
        flush: true,
      );
      appdata.settings[4] = 'local-unsaved';
      final reached = Completer<void>();
      final release = Completer<void>();
      ComicSourceCheckIn.afterFreshStateSourceReadOverride = () async {
        reached.complete();
        await release.future;
      };
      try {
        final refresh = ComicSourceCheckIn.readFreshStateForTesting(source);
        await reached.future;
        await appdata.setSearchMode(2);
        release.complete();
        await refresh;

        expect(appdata.settings[1], 'ld',
            reason: '设置 authority 必须在最后一个 await 后读取');
        expect(appdata.settings[4], 'local-unsaved',
            reason: '重新基线不能吞掉真实本地 dirty');
        expect(source.data['token'], 'fresh');
        expect(
            appdata.settingsCommit.captureSnapshotDelta()[4], 'local-unsaved');
      } finally {
        if (!release.isCompleted) release.complete();
        ComicSourceCheckIn.afterFreshStateSourceReadOverride = null;
      }
    });

    test('并发来源保存与搜索模式：互不覆盖', () async {
      await Future.wait(<Future<void>>[
        ComicSourcePreferences.save({20: '1'}),
        appdata.setSearchMode(3),
        ComicSourcePreferences.save({29: '0'}),
      ]);
      final after = await readDisk();
      expect(after[20], '1');
      expect(after[29], '0');
      expect(after[1], 'vd');
    });
  });

  group('AI 标签控制器：真实受保护提交入口', () {
    test('生产接线已注入受保护提交（不是 fallback）', () {
      expect(productionHasProtectedCommit, isTrue);
    });

    test('首次初始化 + 默认项补装一次提交：132/137/180 一致落盘', () async {
      final controller = AiPromptTagSettingsController.instance;
      await controller.initialize();

      final after = await readDisk();
      expect(after[settingsPromptTemplatesInitializedSlot], '1');
      expect(after[settingsPromptDefaultsMigrationSlot], '1',
          reason: '补装完成后必须标记本机已处理，删除才不复活');
      final tags = decodeAiPromptTags(after[settingsPromptTemplatesSlot]);
      expect(tags.map((tag) => tag.name), contains(aiResolveIdPromptTagName));
      expect(await readPrefs(), after);
      expect(controller.isInitialized, isTrue);
      expect(controller.persistenceError, isNull);
    });

    test('删除内置标签后重启不复活（180 已标记）', () async {
      final controller = AiPromptTagSettingsController.instance;
      await controller.initialize();
      await controller.removeTag(aiResolveIdPromptTagName);
      expect(
        controller.promptTags.map((tag) => tag.name),
        isNot(contains(aiResolveIdPromptTagName)),
      );

      // 模拟重启：内存状态清空、重新绑定存储、再初始化。
      SettingsCommitCoordinator.debugResetAllPathState();
      final restarted = AiPromptTagSettingsController.detached(
        settings: appdata.settings,
        commitPromptTagSettings: (changes) =>
            appdata.settingsCommit.commitPromptTagPatch(changes),
      );
      await restarted.initialize();
      expect(
        restarted.promptTags.map((tag) => tag.name),
        isNot(contains(aiResolveIdPromptTagName)),
        reason: '180=1 后不得再补装被用户删除的内置项',
      );
    });

    test('提交失败不发布新列表，且暴露可观察错误', () async {
      final controller = AiPromptTagSettingsController.instance;
      await controller.initialize();
      final before = List<AiPromptTag>.of(controller.promptTags);
      final diskBefore = await readDisk();

      prefsStore.remainingFailures = 1;
      await expectLater(
        controller.addTag(const AiPromptTag(name: '临时', prompt: 'x')),
        throwsA(isA<StateError>()),
      );
      expect(controller.promptTags, before, reason: '失败不发布新列表');
      expect(controller.persistenceError, isNotNull);
      expect(await readDisk(), diskBefore, reason: '三槽回到提交前');
    });

    test('标签提交与普通设置并发：各自字段都保留', () async {
      final controller = AiPromptTagSettingsController.instance;
      await controller.initialize();

      appdata.settings[1] = 'ld';
      await Future.wait(<Future<void>>[
        controller.addTag(const AiPromptTag(name: '并发', prompt: 'y')),
        appdata.updateSettings(),
      ]);

      final after = await readDisk();
      expect(after[1], 'ld');
      expect(
        decodeAiPromptTags(after[settingsPromptTemplatesSlot])
            .map((tag) => tag.name),
        contains('并发'),
      );
      expect(after[settingsPromptDefaultsMigrationSlot], '1');
    });
  });

  group('冷读与恢复', () {
    test('冷读前先恢复 pending：prepared 记录按旧三槽落盘', () async {
      final disk = currentLayoutDisk(Appdata.defaultSettingsValues);
      disk[settingsPromptTemplatesSlot] = '["old"]';
      disk[settingsPromptDefaultsMigrationSlot] = '0';
      await createPreparedCrash(
        diskBefore: disk,
        changes: {
          settingsPromptTemplatesSlot: '["half-written"]',
          settingsPromptDefaultsMigrationSlot: '1',
        },
      );

      final pendingPath =
          '${File(settingsPath).parent.path}/settings_commit/pending.json';
      final pending = jsonDecode(
        await File(pendingPath).readAsString(),
      ) as Map<String, dynamic>;
      expect(pending['phase'], 'prepared');
      expect(
          (await readDisk())[settingsPromptTemplatesSlot], '["half-written"]');

      SettingsCommitCoordinator.debugResetAllPathState();
      bindFixtureAppdata();
      final prefs = await SharedPreferences.getInstance();
      await appdata.readSettings(prefs);

      expect(appdata.settings[settingsPromptTemplatesSlot], '["old"]',
          reason: '冷读必须先恢复，不能把半提交值当成功状态');
      expect(appdata.settings[settingsPromptDefaultsMigrationSlot], '0');
      expect(await File(pendingPath).exists(), isFalse, reason: '恢复成功后记录清理');
    });

    test('恢复失败时冷读仍能启动，但受保护提交被阻断且不发布半状态', () async {
      final disk = currentLayoutDisk(Appdata.defaultSettingsValues);
      disk[settingsPromptTemplatesSlot] = '["old"]';
      disk[settingsPromptDefaultsMigrationSlot] = '0';
      await createPreparedCrash(
        diskBefore: disk,
        changes: {
          settingsPromptTemplatesSlot: '["half"]',
          settingsPromptDefaultsMigrationSlot: '1',
        },
      );
      final pendingPath =
          '${File(settingsPath).parent.path}/settings_commit/pending.json';
      final pending = jsonDecode(
        await File(pendingPath).readAsString(),
      ) as Map<String, dynamic>;
      expect(pending['phase'], 'prepared');

      SettingsCommitCoordinator.debugResetAllPathState();
      bindFixtureAppdata();
      final prefs = await SharedPreferences.getInstance();
      // 注入"磁盘 settings 不可读"：把 settings 文件换成同名目录。恢复路径要写
      // 权威文件时必然失败，本用例才能验到"恢复失败但冷读仍能启动"。
      //
      // 镜像必须保持为空：18 计划接线后 `readSettings` 第一行先判读布局。
      // 磁盘不可读 → 判读只看镜像；若镜像里是合法当前布局（227 + 'a1'），迁移
      // 模块会按补充规则 ①「镜像为源必须写盘恢复磁盘权威」去写那个目录、失败后
      // 按布局阻断直接抛错，就永远到不了本用例要验的 pending 恢复失败路径。
      // 镜像为空 → 判读走全新安装（不写盘），随后才执行 pending 恢复。
      // 半提交值不靠镜像提供：合法 prepared 记录的旧槽由
      // `applyProvisionalProtectedSlots` 给出，与镜像内容无关。
      //
      // setUp 的归一化提交会把镜像写成当前布局，所以这里显式移除 `settings` 键。
      await prefs.remove('settings');
      await File(settingsPath).delete();
      await Directory(settingsPath).create(recursive: true);

      await appdata.readSettings(prefs);
      expect(appdata.settings[settingsPromptTemplatesSlot], '["old"]',
          reason: '合法 prepared phase 可证明必须使用旧槽');
      expect(appdata.settings[settingsPromptDefaultsMigrationSlot], '0');
      expect(appdata.settingsReady, isFalse);
      expect(appdata.settingsReadinessError, isNotNull);

      await expectLater(
        appdata.settingsCommit
            .commitPromptTagPatch({settingsPromptDefaultsMigrationSlot: '1'}),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)),
      );

      await Directory(settingsPath).delete(recursive: true);
      await writeDisk(disk);
      await appdata.ensureSettingsReady();
      expect(appdata.settingsReady, isTrue);
      expect(await File(pendingPath).exists(), isFalse);
    });

    test('坏 pending 冷读不发布标签槽、不补迁移；损坏 journal 永久阻断需重启恢复',
        () async {
      final disk = currentLayoutDisk(Appdata.defaultSettingsValues);
      disk[settingsPromptTemplatesSlot] = '["old"]';
      disk[settingsPromptTemplatesInitializedSlot] = '0';
      disk[settingsPromptDefaultsMigrationSlot] = '0';
      await createPreparedCrash(
        diskBefore: disk,
        changes: {
          settingsPromptTemplatesSlot: '["half"]',
          settingsPromptTemplatesInitializedSlot: '1',
          settingsPromptDefaultsMigrationSlot: '1',
        },
      );
      final pendingPath =
          '${File(settingsPath).parent.path}/settings_commit/pending.json';
      final validPendingRaw = await File(pendingPath).readAsString();
      await File(pendingPath).writeAsString('{bad pending json', flush: true);
      final halfDisk = await readDisk();
      final prefsBefore = await readPrefs();

      SettingsCommitCoordinator.debugResetAllPathState();
      bindFixtureAppdata();
      final prefs = await SharedPreferences.getInstance();
      await appdata.readSettings(prefs);

      expect(appdata.settingsReady, isFalse);
      expect(appdata.settingsReadinessError, isA<SettingsCommitException>());
      // 18 计划接线后 `readSettings` **先采纳** `prepareSettingsLayout` 返回的
      // 当前布局数组（当前布局盘 = 磁盘数组本身），然后才恢复 pending。所以
      // 恢复失败时 live 的受保护槽等于盘上的半提交值——这是"采纳返回值"的必然
      // 结果，不是本次又写了一次盘。「不把半提交状态当成功状态发布」的保证改由
      // readiness 门禁 + 标签控制器拒绝初始化承担（下面两组断言）；恢复成功后
      // live 会被恢复值覆盖（见本用例末尾新增的断言）。
      expect(appdata.settings[settingsPromptTemplatesSlot],
          halfDisk[settingsPromptTemplatesSlot],
          reason: '当前布局盘的值在恢复 pending 之前已被采纳为 live（接线语义）');
      expect(appdata.settings[settingsPromptDefaultsMigrationSlot],
          halfDisk[settingsPromptDefaultsMigrationSlot]);
      // 盘上 / 镜像 / journal 一个字节都不许被"未知 phase"改写：不补迁移、不落盘。
      expect(await readDisk(), halfDisk,
          reason: '未知 phase 不能被冷读写回为某个默认/迁移结果');
      expect(await readPrefs(), prefsBefore);
      expect(await File(pendingPath).readAsString(), '{bad pending json');
      await expectLater(
        appdata.ensureSettingsReady(),
        throwsA(isA<SettingsCommitException>()),
      );

      final controller = AiPromptTagSettingsController.detached(
        settings: appdata.settings,
        ensureStorageReady: () => appdata.ensureSettingsReady(),
        commitPromptTagSettings: (changes) =>
            appdata.settingsCommit.commitPromptTagPatch(changes),
      );
      await controller.initialize();
      expect(controller.isInitialized, isFalse);
      expect(controller.defaultsMigrationBlockedReason, isNotNull);

      await File(pendingPath).writeAsString(validPendingRaw, flush: true);
      await expectLater(
        appdata.settingsCommit.commitPatch({1: 'ordinary-must-not-recover'}),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)),
      );
      expect(await File(pendingPath).exists(), isTrue);
      expect(await readDisk(), halfDisk);

      // 损坏的 journal 在计划 §6.2 / 步骤 1.4 里是 **retryable=false 的永久
      // 阻断**：`recoverPending` 的永久守卫拒绝在同一进程里重试（这是 18 计划
      // 接线新增的契约，旧测试的"同进程 ensureSettingsReady 重试"已不成立）。
      // 生产允许的唯一放行方式是「人工修复磁盘后重启」——这里用
      // `debugResetAllPathState` 模拟重启（同文件其它"模拟重启"处同一做法），
      // 之后由新进程状态下的 ensureSettingsReady 走正常恢复路径。
      SettingsCommitCoordinator.debugResetAllPathState();
      await appdata.ensureSettingsReady();
      expect(appdata.settingsReady, isTrue);
      expect(appdata.settingsReadinessError, isNull);
      expect(await File(pendingPath).exists(), isFalse);
      final recovered = await readDisk();
      expect(recovered[settingsPromptTemplatesSlot], '["old"]');
      expect(recovered[settingsPromptTemplatesInitializedSlot], '0');
      expect(recovered[settingsPromptDefaultsMigrationSlot], '0');
      // 恢复成功必须把 live 里先前采纳的半提交值覆盖成可证明的旧值。
      expect(appdata.settings[settingsPromptTemplatesSlot], '["old"]',
          reason: '恢复成功后 live 必须被旧值覆盖，半提交值不得留存');
      expect(appdata.settings[settingsPromptTemplatesInitializedSlot], '0');
      expect(appdata.settings[settingsPromptDefaultsMigrationSlot], '0');
    });

    test('clearAppdata prefs.clear false 保持门禁，成功 retry 后才放开且不复活旧记录', () async {
      await LocalFavoriteGroupService.instance.init(dataRoots: [App.dataPath]);
      await LocalFavoritesManager().init(dataRoots: [App.dataPath]);
      await appdata.history.init();
      // 这两处 init 是最容易"静默越界"的地方：`groupRootPath` 缺省 →
      // `getCurrentManagedDataRoot()`；`history.init()` → `getManagedDataRoots()`。
      // 两者都回落到 `getApplicationSupportDirectory()`。这里就地钉住落点，
      // 不能只在 tearDownAll 兜底——否则真越界时前面的用例已经写了真实数据。
      expect(groupSidecarPath(), isNotNull,
          reason: '分组 sidecar 必须已打开，才能核验它的物理位置');
      recordManagedPaths();
      final initialManagedPaths =
          pathsOutsideRoot(observedManagedPaths.toList());
      expect(initialManagedPaths, isEmpty,
          reason: '分组 sidecar 与历史库必须落在本用例 root 内，'
              '不得因 path_provider 回落到真实用户目录');
      expect(observedManagedPaths, isNotEmpty,
          reason: '必须真的观测到受管物理路径，否则这条隔离断言是空断言');
      expect(
        p.isWithin(p.normalize(root.path), p.normalize(groupSidecarPath()!)),
        isTrue,
        reason: 'sidecar 必须在 root 内（越界即真实数据风险）',
      );
      // 直接把两处 init 内部真正调用的那个函数也钉住：这是越界的**唯一入口**，
      // 比"事后看它打开了哪个文件"更早、更直接。
      expect(p.equals(await getCurrentManagedDataRoot(), App.dataPath), isTrue,
          reason: '受管根必须等于 App.dataPath，不得由 path_provider 决定');
      expect(await getManagedDataRoots(), <String>[App.dataPath],
          reason: '受管根清单必须只有本用例的 App.dataPath');
      // 下面这份"别的进程在飞文件"替身必须落在本用例私有 temp 里：
      // `clearAppdata → eraseCache` 会把 `<系统临时目录>/picakeep/local_library_cache/
      // archive_covers` 也算进扫描范围，而 `.part` 刻意不受守卫保护。真实共享 temp 上
      // 那可能是别人正在写的文件；覆盖成私有目录后，越界在物理上就不可能发生。
      final externalTemp =
          Directory(p.join(systemTemp.path, 'external-process', 'session-a'));
      await externalTemp.create(recursive: true);
      final externalPart = File(p.join(externalTemp.path, 'sentinel.part'));
      await externalPart.writeAsString('in-flight-bytes', flush: true);
      // 同一份私有 temp 里再放一个**在扫描范围内**的 `.part`：它会被真实
      // `eraseCache` 删掉，用来证明"生产确实会删这种文件"，而删的是我们自己的副本。
      final legacyArchiveRoot = Directory(p.join(systemTemp.path, 'picakeep',
          'local_library_cache', 'archive_covers'));
      await legacyArchiveRoot.create(recursive: true);
      final legacyPart = File(p.join(legacyArchiveRoot.path, 'adopted.part'));
      await legacyPart.writeAsString('legacy-in-flight', flush: true);
      final beforeResetAppdata = appdata;
      final disk = currentLayoutDisk(Appdata.defaultSettingsValues);
      disk[settingsPromptTemplatesSlot] = '["old"]';
      disk[settingsPromptTemplatesInitializedSlot] = '0';
      disk[settingsPromptDefaultsMigrationSlot] = '0';
      await createPreparedCrash(
        diskBefore: disk,
        changes: {
          settingsPromptTemplatesSlot: '["half"]',
          settingsPromptTemplatesInitializedSlot: '1',
          settingsPromptDefaultsMigrationSlot: '1',
        },
      );
      final pendingPath =
          '${File(settingsPath).parent.path}/settings_commit/pending.json';
      expect(
          (jsonDecode(await File(pendingPath).readAsString()) as Map)['phase'],
          'prepared');
      final clearAttempts = prefsStore.clearAttempts;
      prefsStore.failClear = true;
      final clearEntered = Completer<void>();
      final releaseClear = Completer<void>();
      prefsStore.beforeClear = () async {
        clearEntered.complete();
        await releaseClear.future;
      };
      final resetFailed =
          expectLater(clearAppdata(), throwsA(isA<StateError>()));
      try {
        await clearEntered.future;
        await expectLater(
          appdata.updateSettings(),
          throwsA(isA<SettingsCommitException>()),
          reason: 'clear callback 进行中不能插入普通设置写入',
        );
      } finally {
        releaseClear.complete();
        prefsStore.beforeClear = null;
        await resetFailed;
      }

      expect(prefsStore.clearAttempts, clearAttempts + 1);
      expect(appdata, same(beforeResetAppdata),
          reason: 'prefs.clear false 必须在重建 Appdata 前中止');
      expect(
        appdata.settingsCommit.recoveryError,
        isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)
            .having((e) => e.cause, 'cause', isA<StateError>()),
      );
      expect(await File(settingsPath).exists(), isTrue,
          reason: 'prefs.clear false 必须在删除 settings 前中止');
      expect((await readDisk())[settingsPromptTemplatesSlot], '["old"]');
      expect((await readDisk())[settingsPromptDefaultsMigrationSlot], '0');
      expect(await File(pendingPath).exists(), isFalse,
          reason: 'known prepared 已按旧槽恢复并清 record，失败后不能复活');
      SharedPreferences.resetStatic();
      expect(await readPrefs(), await readDisk(),
          reason: '预恢复镜像有效，clear false 不应继续破坏 prefs');
      await expectLater(
          appdata.updateSettings(), throwsA(isA<SettingsCommitException>()),
          reason: '失败的 reset 必须继续拒绝外部 settings mutation');

      prefsStore.failClear = false;
      // 失败路径必须在碰任何实体之前中止：两份替身都还在。
      expect(await externalPart.exists(), isTrue,
          reason: '失败的 reset 不得推进到 eraseCache');
      expect(await legacyPart.exists(), isTrue,
          reason: '失败的 reset 不得推进到 eraseCache（私有 temp 内的在飞文件）');
      await clearAppdata();
      // 成功 reset 会重建 Appdata 并重开分组上下文：这是**最容易二次越界**的时点
      // （`_reopenForRoots` 又走一次 `getCurrentManagedDataRoot()`）。句柄此刻还活着，
      // 就地补记一次实测路径，别等到收尾时凭"当时应该没问题"下结论。
      expect(groupSidecarPath(), isNotNull, reason: '成功 reset 后分组上下文必须已重开');
      recordManagedPaths();
      expect(pathsOutsideRoot(observedManagedPaths.toList()), isEmpty,
          reason: '成功 reset 重开上下文后，受管路径仍必须全部落在本用例 root 内');
      // 真实成功路径：扫描根之外的外部在飞文件必须原样保留。
      expect(await externalPart.exists(), isTrue,
          reason: '真实 clearAppdata 不得删除扫描根之外的外部在飞文件');
      expect(await externalPart.readAsString(), 'in-flight-bytes',
          reason: '外部在飞文件的内容不得被改动');
      // 同一份私有 temp 里、**落在扫描根内**的 `.part` 会被真实 eraseCache 删掉。
      // 这正是修复前会落到共享 `<系统临时目录>/picakeep/...` 上的物理后果；
      // 现在它只落在我们自己的副本上，所以可以用"被删"来证明扫描范围确实覆盖到这里。
      expect(await legacyPart.exists(), isFalse,
          reason: '私有 temp 内的旧封面临时文件应被真实清理覆盖（证明扫描根落在私有 temp）');
      final privateLegacyArchive = CoverCacheGuard.key(p.join(systemTemp.path,
          'picakeep', 'local_library_cache', 'archive_covers'));
      expect(CoverCacheGuard.legacyLocalRoots, contains(privateLegacyArchive),
          reason: '生产按 Directory.systemTemp 解析的旧封面根必须落在私有 temp 内');
      expect(
        CoverCacheGuard.legacyLocalRoots,
        isNot(contains(CoverCacheGuard.key(p.join(sharedSystemTempPath,
            'picakeep', 'local_library_cache', 'archive_covers')))),
        reason: '真实共享临时目录下的旧封面根不得进入本次扫描范围',
      );
      expect(prefsStore.clearAttempts, clearAttempts + 2);
      expect(await File(settingsPath).exists(), isFalse);
      expect(await File(pendingPath).exists(), isFalse);
      expect(appdata.settingsCommit.recoveryError, isNull);
      await appdata.setSearchMode(2);
      expect((await readDisk())[1], 'ld',
          reason: '同一路径记忆里，成功 reset 才释放 settings gate');
      expect((await readDisk())[settingsPromptTemplatesSlot],
          Appdata.defaultSettingsValues[settingsPromptTemplatesSlot]);

      SettingsCommitCoordinator.debugResetAllPathState();
      bindFixtureAppdata();
      await appdata.readSettings(await SharedPreferences.getInstance());
      expect(appdata.settings[settingsPromptTemplatesSlot],
          Appdata.defaultSettingsValues[settingsPromptTemplatesSlot]);
      expect(appdata.settings[settingsPromptDefaultsMigrationSlot], '0');
    });
  });
}
