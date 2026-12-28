// 06 · C2（根生命周期消费者）定向验收。
//
// ## 覆盖什么
//
// 1. **设置页档位切换的真实契约**：`settings[75]` 只能在"旧根已 settle"之后由
//    `persistConfiguration` 写一次；settle 之前盘面/live/runtime 三者都必须是旧值。
// 2. **server 配置入口**（第二个能改受管根的地方）必须走同一根租约，并且只重开
//    一次收藏句柄；没有打开上下文时只应用指针（headless 冷启动语义）。
// 3. **pending 索引优先于 ambient 根**：ambient 根漂移后仍能定位旧 sidecar。
// 4. **只读热路径不重开句柄**：搜索 chips / 搜索 / AI 查询 / 深链都按真实就绪
//    标志判断，`storageGeneration` 不得抖动。
// 5. **应用重置的冻结窗口**：走真实 `base.clearAppdata()`。恢复不掉的 pending 必须在
//    碰任何实体之前拒绝（settings/prefs/legacy 表/组结构全部零变更）；无冲突时按
//    "清 legacy → 清组结构 → 设置重置"的顺序一次做完；重置窗口内发起的新建夹不得
//    插到"legacy 已清、组结构未清"之间。
//
// ## 为什么不用 mock
//
// - `persistConfiguration` 走**真实** `appdata.settingsCommit`：真磁盘权威、真
//   prefs 镜像、真回滚。"配置有没有被提前写"是盘面事实，不是断言桩。
// - 收藏侧是**真实** SQLite（临时受管根 + 真 sidecar），不是内存 fake。
// - 停住点用 `debugSetOperationGate`（test-only，不替换数据层），所以"操作还没
//   settle"是真实状态。
//
// ## 环境硬约束（不要"优化"掉）
//
// `getOriginalManagedDataRoot()` 在 Windows 上固定解析
// `%APPDATA%/com.github.pacalini/pica_comic`，本机该目录**真实存在且含用户收藏库**。
// 因此任何"让 `manager.init()` 按 ambient 根重开"且 ambient mode 为
// `currentAndOriginal`/`originalOnly` 的用例都会去打开/迁移真实用户数据。
// 所以本文件：
// - 所有用例都用**显式 dataRoots** 固定上下文（与生产同一条 `_open`/`init` 代码，
//   只是不按 ambient 解析根）；
// - 需要验证"档位真实变化"时只走 `'1' → '0'` 方向：persist 写盘、setter 应用
//   之后才 `manager.init()`，此时 ambient 已是 `'0'`，只会打开临时根；
// - 需要"另一个根"时**必须**是 workspace 内的新目录，绝不把 override 指向真实
//   原库或任何 workspace 外的既有目录。
// 这也解释了为什么不能在这里写 `'0' → '1'` 的端到端用例：那需要 F2/测试基建提供
// 可注入的原库根 seam，属于 core 的改动面，不在本角色授权内；`IOOverrides` 也改不了
// `Platform.environment`，所以**不能**用它伪造 `%APPDATA%` 去真跑原库路径。
//
// ## 私有系统临时目录（不许省）
//
// 重置用例走真实 `clearAppdata()`，末尾的 `eraseCache()` 会把
// `<系统临时目录>/picakeep/local_library_cache/archive_covers` 这类"旧版本生成目录"
// 也算进清理范围（`LocalCoverCache.installLegacyProtection`）。共享的真实 temp 上，
// 那里可能是别的用例/别的进程正在写的 `.part`。
//
// 因此本文件的 `Directory.systemTemp` 被**全局**改写成 workspace 内的
// `<workspace>/system-temp`：`IOOverrides.global` 对 `Zone.root`（收藏队列用的
// `runExclusive`）同样生效，`PathProvider`/`App.cachePath` 覆盖做不到这一点。
// 全局覆盖在 `setUpAll` 里、`App.init` **之前**装好，并在 `tearDownAll` 的
// `finally` 中恢复，避免影响同进程其它用例。生产 IO 清理语义一个字都没改，
// 只是把"系统临时目录"这个环境量换成私有目录，所以既不需要 `--concurrency=1`，
// 也不可能删到任何人真实共享的缓存。
//
// ## 未覆盖（不得写成通过）
//
// - 每个物理库 commit 窗口处的切根失败（需要 F2 的逐根提交钩子）；
// - 重置窗口内 `persistResetCallback` 自身失败（例如设置文件删不掉）时的处置：
//   服务侧不做跨库回滚，这条只能在 B 的故障注入里跑。
// 这两块由 F2 的 recovery 用例与后续 hook 用例负责，本文件不冒充。
//
// 设置页入口 `_changeManagedDataSourceMode` 是 `settings_page.dart` 的私有函数，
// 本文件验证它依赖的**同一条**服务契约与**同一个** `persistConfiguration` 形状；
// 页面自身的点击链路由 B 的 widget 用例/analyze 覆盖。

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/local_library_ai_query.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_context.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/server/local_server_runtime.dart';
import 'package:picakeep/server/managed_data_root_resolver.dart';
import 'package:picakeep/server/server_config.dart';
import 'package:picakeep/tools/local_app_links.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;

  Future<String> _dir(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => _dir('cache');

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
}

/// 只改写 `Directory.systemTemp` 一项，其余沿用真实 IO，async type 补 SDK 缺失终止符。
///
/// 为什么必须用 `IOOverrides.global` 而不是 `IOOverrides.runZoned`：收藏侧
/// `runExclusive` 显式在 `Zone.root` 上排队，zone 局部覆盖到不了那些任务；
/// `PathProviderPlatform`/`App.cachePath` 覆盖也换不掉 `Directory.systemTemp`。
/// 注意它**改不了** `Platform.environment`，所以不能用它伪造 `%APPDATA%`
/// 去跑真实原库路径（本文件也没有那种用例）。
final class _PrivateSystemTemp extends IOOverrides {
  _PrivateSystemTemp(this.path);

  final String path;

  @override
  Directory getSystemTempDirectory() => Directory(path);

  // Dart 3.11.4 的 `IOOverrides.fseGetType` 基类实现直接 `utf8.encode(path)`，
  // 缺了原生 type 探测要求的 NUL 终止符，装了覆盖后 async 探测会全部
  // `notFound`（B97 实测）；显式补 `\u0000` 后与无覆盖的真实原生结果一致。
  // `followLinks` 原值透传，不 mock 任何类型/目录/文件。
  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) =>
      super.fseGetType('$path\u0000', followLinks);
}

FavoriteItem _item(String id, {String name = 'Fixture'}) => FavoriteItem(
      target: id,
      name: name,
      coverPath: '',
      author: 'Author',
      type: const FavoriteType(2),
      tags: const <String>[],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
  );

  final service = LocalFavoriteGroupService.instance;
  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  final savedOverride = getManagedDataRootOverride();
  final savedSystemTemp = Directory.systemTemp;
  final savedIOOverrides = IOOverrides.current;

  late Directory workspace;
  late Directory systemTemp;
  late String dataPath;
  var serial = 0;

  /// `setUpAll` 走到哪一步：收尾不能假设它一定成功（`late` 字段会抛）。
  var workspaceReady = false;
  var appReady = false;

  /// 覆盖装上之前的真实系统临时目录（workspace 就建在它下面）。
  ///
  /// 只用于"真实共享 temp 必须不在扫描根里"这条断言，**从不**在它下面创建文件。
  late String sharedSystemTempPath;

  /// 所有"可能把结构写挂住"的 gate 的放行句柄。
  final List<void Function()> gateReleases = <void Function()>[];

  /// 放行所有还在飞的 gate，再摘掉静态引用。
  ///
  /// `debugSetOperationGate(null)` **只清静态引用**：已经进入 gate 闭包、正
  /// `await release.future` 的那个结构写不会被唤醒。断言失败后若只清引用，
  /// 后面的 `manager.dispose()` / `service.debugReset()` 会一直等这个永远不会
  /// 到来的 release，`tearDownAll` 就地挂死 —— 测试不是失败而是超时，掩盖真因。
  /// 因此释放必须分两步：先逐个 complete（唤醒在飞任务），再清引用（挡住新任务）。
  void forceReleaseGates() {
    for (final release in List<void Function()>.of(gateReleases)) {
      try {
        release();
      } catch (_) {}
    }
    gateReleases.clear();
    LocalFavoriteGroupService.debugSetOperationGate(null);
  }

  void clearGate() => forceReleaseGates();

  /// 只在指定阶段停住（返回控制句柄）。
  ({Future<bool> hit, void Function() release}) stallAtPhase(
      LocalFavoriteGroupJournalPhase target) {
    final started = Completer<void>();
    final release = Completer<void>();
    void releaseNow() {
      if (!release.isCompleted) release.complete();
    }

    gateReleases.add(releaseNow);
    LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
      if (phase != target) return;
      if (!started.isCompleted) started.complete();
      await release.future;
    });
    return (
      // 15s 只是"等不到就明确失败"的上限，不是业务超时：超时后返回 false，
      // 调用方的 `expect(await gate.hit, isTrue)` 会立刻报出"gate 没停住"，
      // 而不是让整个测试文件卡到全局 timeout。
      hit: started.future
          .then((_) => true)
          .timeout(const Duration(seconds: 15), onTimeout: () => false),
      release: () {
        releaseNow();
        gateReleases.remove(releaseNow);
      },
    );
  }

  /// 三层还原：先摘覆盖（顺序与安装相反），再删 workspace，最后兜底再试一次。
  ///
  /// 为什么三步都要 `finally`：任一步抛都不能让后面的还原被跳过 —— 尤其
  /// `IOOverrides.global`，它一旦留在"指向已删目录"的状态，同进程其它测试文件
  /// 的 `Directory.systemTemp` 全部变成不可创建路径。
  Future<void> restoreOverridesAndWorkspace() async {
    try {
      PathProviderPlatform.instance = savedPaths;
    } catch (_) {}
    try {
      IOOverrides.global = savedIOOverrides;
    } catch (_) {}
    try {
      if (workspaceReady) {
        await workspace.delete(recursive: true);
      }
    } catch (_) {
      // Windows 上 sqlite 句柄可能仍占用；清理失败不算业务失败。
    } finally {
      // 最后兜底：即使上面某一步抛了，也必须确保全局覆盖已被摘掉。
      try {
        IOOverrides.global = savedIOOverrides;
      } catch (_) {}
    }
  }

  setUpAll(() async {
    try {
      sharedSystemTempPath = savedSystemTemp.path;
      workspace = await savedSystemTemp.createTemp('pk06_root_switch_');
      workspaceReady = true;
      // 先有 workspace，再把"系统临时目录"指到它内部的私有目录：顺序反过来的话
      // 覆盖装好时就再没有可用的真实 temp 来创建 workspace 了。
      systemTemp = await Directory(p.join(workspace.path, 'system-temp'))
          .create(recursive: true);
      // 全局安装（不是 runZoned）：收藏队列在 `Zone.root` 上跑，只有
      // `IOOverrides.global` 才能覆盖到那些 `Directory.systemTemp` 读取。
      IOOverrides.global = _PrivateSystemTemp(systemTemp.path);
      PathProviderPlatform.instance = _Paths(workspace);
      await App.init(dataPathOverride: p.join(workspace.path, 'data'));
      dataPath = App.dataPath;
      appReady = true;
      // 断言覆盖真的生效了：否则下面的重置会去清真实共享 temp。
      // `Directory.systemTemp` 必须在 `Zone.root` 上读 —— 收藏侧的队列就是在
      // `Zone.root` 里跑的，只有那里也指向私有目录，覆盖才算真的生效。
      final observedTemp =
          await Zone.root.run(() async => Directory.systemTemp.path);
      expect(p.equals(observedTemp, systemTemp.path), isTrue,
          reason:
              'IOOverrides.global 必须让 Zone.root 的 Directory.systemTemp 指向私有目录');
      expect(p.equals(Directory.systemTemp.path, systemTemp.path), isTrue,
          reason: 'IOOverrides.global 必须让 Directory.systemTemp 指向私有目录');
      expect(p.isWithin(sharedSystemTempPath, systemTemp.path), isTrue,
          reason: '私有 temp 必须建在真实 temp 之下（否则创建它时用的临时目录已不可知）');
    } catch (_) {
      // 半途失败也必须把覆盖还原：否则同进程后续测试文件会继续用"指向一个可能
      // 不存在目录"的 systemTemp，把一个局部失败扩散成整批失败。
      await restoreOverridesAndWorkspace();
      rethrow;
    }
  });

  tearDownAll(() async {
    // 门禁先清：任何卡在 gate 上的结构写都必须被放行，否则下面的 dispose/close
    // 会一直等一个再也不会到来的 release，`tearDownAll` 直接挂死。
    forceReleaseGates();
    try {
      await manager.dispose();
    } catch (_) {}
    try {
      await service.debugReset();
    } catch (_) {}
    try {
      await coverOwnerBindingsSettledForTesting();
    } catch (_) {}
    try {
      if (appReady) {
        await (await CoverLifecycleStore.forCurrentRoot()).close();
      }
    } catch (_) {}
    try {
      setManagedDataRootOverride(savedOverride);
      setManagedDataSourceMode(savedMode);
    } catch (_) {}
    await restoreOverridesAndWorkspace();
  });

  /// 盘上设置文件的全量内容；文件不存在时返回空列表。
  List<String> diskSettings() {
    final file = File(p.join(dataPath, 'settings'));
    if (!file.existsSync()) return <String>[];
    return (jsonDecode(file.readAsStringSync()) as List)
        .map((e) => e.toString())
        .toList();
  }

  /// 读盘上某一槽；文件不存在或槽缺失时返回 null（重置会删文件）。
  String? diskSlot(int index) {
    final values = diskSettings();
    return index < values.length ? values[index] : null;
  }

  /// 播种盘面档位并建立协调器的冷读基线。
  ///
  /// 走真实 `appdata.readSettings`：它会把 settings[75] 应用到 runtime 指针
  /// （生产同一条冷读路径），因此调用方看到的就是"重启后"的状态。
  Future<void> seedDiskMode(String mode) async {
    final values = List<String>.of(Appdata().settings);
    values[managedDataSourceModeSettingIndex] = mode;
    // 18 计划：写盘夹具必须是「227 项 + 226 当前章」。默认数组的 226 是空串，
    // 直接写盘会被紧随其后的 `readSettings` 判成「227 + 空章」永久阻断。
    values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
    await File(p.join(dataPath, 'settings'))
        .writeAsString(jsonEncode(values), flush: true);
    appdata.settings = List<String>.of(values);
    await appdata.readSettings(await SharedPreferences.getInstance());
  }

  /// 用一个**全新临时根**固定本用例的上下文。
  ///
  /// 显式传 `dataRoots` 是本文件的环境硬约束（见文件头）：不按 ambient 解析根，
  /// 避免在 Windows 上打开真实的原应用收藏库。groupRoot 仍走 ambient override，
  /// 与生产的 sidecar 位置完全一致。
  Future<String> freshContext() async {
    final root = await Directory(p.join(workspace.path, 'root-${serial++}'))
        .create(recursive: true);
    setManagedDataRootOverride(root.path);
    await service.debugReset();
    await LocalFavoritePendingContextIndex(App.dataPath).write(const []);
    await service.init(dataRoots: [root.path]);
    await manager.init(dataRoots: [root.path]);
    return root.path;
  }

  group('设置页档位切换（settings[75]）', () {
    setUp(() async {
      clearGate();
      SharedPreferences.setMockInitialValues({});
      // 盘上先放 '1'：这样下面切到 '0' 是一次**真实**的档位变化，
      // 盘面断言才有意义。ambient 在 persist 之后才被 setter 改成 '0'，
      // 所以 `_finishRootSwitch` 里的 manager.init() 只会打开临时根。
      await seedDiskMode(managedDataSourceModeCurrentAndOriginal);
      await freshContext();
    });

    tearDown(() async {
      clearGate();
      await coverOwnerBindingsSettledForTesting();
    });

    test('旧根操作未 settle 前不写 settings[75]，settle 后只写一次', () async {
      final override = getManagedDataRootOverride();
      expect(override, isNotNull, reason: '用例前提：当前有显式受管根');
      final fixtureRoot = override!;
      expect(p.isWithin(workspace.path, fixtureRoot), isTrue,
          reason: '用例受管根必须位于临时 workspace');
      expect(managedDataSourceMode, managedDataSourceModeCurrentAndOriginal,
          reason: '前提：冷读已把盘上档位应用到 runtime');

      // prepare 之后停住 = "操作已 durable 落盘、尚未提交"的真实窗口。
      final gate = stallAtPhase(LocalFavoriteGroupJournalPhase.prepared);
      final pending = service.createFolder('窗口夹');
      expect(await gate.hit, isTrue, reason: 'gate 未在 prepared 停住');

      var persistCalls = 0;
      String? modeSeenInPersist;
      String? overrideSeenInPersist;
      List<String>? rootsSeenInPersist;
      var switched = false;
      final switching = service
          .requestManagedDataRootSwitch(
            // '1' → '0'：真实档位变化，且 setter 生效后 ambient 只会解析到临时根。
            nextMode: managedDataSourceModeCurrentOnly,
            // 设置页只切档位、不动受管根。核心按 updateOverride:false 保留现值，
            // 所以这里不需要回读当前 override，也不会把它清掉。
            updateOverride: false,
            nextOverridePath: null,
            persistConfiguration: () async {
              persistCalls++;
              // 进入持久化的那一刻，runtime 与句柄必须已经是**新**的一组：
              // 核心的顺序是"应用 runtime → 持久化 → 失败整体回滚"，配置只是
              // 把已经生效的切换记到盘上。真正的硬约束是**settle 之前一次都
              // 不写**（下面三条断言），而不是"先写盘再改内存"。
              modeSeenInPersist = managedDataSourceMode;
              overrideSeenInPersist = getManagedDataRootOverride();
              rootsSeenInPersist = manager.rootPaths;
              await appdata.settingsCommit.commitPatch(
                {
                  managedDataSourceModeSettingIndex:
                      managedDataSourceModeCurrentOnly,
                },
                reason: 'managedDataRootSwitch',
              );
            },
          )
          .whenComplete(() => switched = true);

      // 在飞操作还没 settle：配置必须一个字节都没写。
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(persistCalls, 0, reason: 'settle 之前不得调用持久化回调');
      expect(switched, isFalse);
      expect(diskSettings()[managedDataSourceModeSettingIndex],
          managedDataSourceModeCurrentAndOriginal,
          reason: '盘上档位必须仍是旧值');
      expect(appdata.settings[managedDataSourceModeSettingIndex],
          managedDataSourceModeCurrentAndOriginal,
          reason: 'live 数组不得被提前改写');
      expect(managedDataSourceMode, managedDataSourceModeCurrentAndOriginal,
          reason: 'runtime 指针不得被提前改写');

      gate.release();
      await pending;
      await switching;

      expect(persistCalls, 1, reason: '切换只提交一次配置');
      // 核心顺序：应用 runtime → 重开 sidecar → 最后持久化。因此进入持久化时
      // 新档位已经生效、override 仍是原值（updateOverride:false 保留现值）。
      expect(modeSeenInPersist, managedDataSourceModeCurrentOnly,
          reason: '持久化发生在 runtime 应用之后（此时已是新档位）');
      expect(overrideSeenInPersist, override,
          reason: 'updateOverride:false 必须保留当前 override');
      expect(rootsSeenInPersist, [override], reason: '只切档位时受管根不变');
      expect(diskSettings()[managedDataSourceModeSettingIndex],
          managedDataSourceModeCurrentOnly);
      expect(managedDataSourceMode, managedDataSourceModeCurrentOnly);
      // override 没被顺手清掉，上下文仍是同一份 sidecar / 同一个根。
      expect(getManagedDataRootOverride(), override);
      expect(service.isReady, isTrue);
      expect(service.context?.sidecarPath,
          p.join(fixtureRoot, localFavoriteGroupsDatabaseFileName));
      expect(manager.rootPaths.first, override);
      expect(service.hasFolder('窗口夹'), isTrue, reason: '切换后组结构必须还在');
    });

    test('已有租约时新请求被忙拒绝，且零配置写入', () async {
      final override = getManagedDataRootOverride();
      final generationBefore = manager.storageGeneration;
      final lease = await service.beginManagedDataRootSwitch(
        nextMode: managedDataSourceModeCurrentOnly,
        nextOverridePath: override,
      );
      try {
        // 这个"被拒的请求"必须也是**安全**的：万一忙守卫回归（拒绝没生效），
        // 它会被真的执行。因此这里同时避开两件会污染用户数据的事：
        // ① 档位固定 `currentOnly`（`originalOnly` 会让 `_finishRootSwitch` 里的
        //    `manager.init()` 按 ambient 打开真实 %APPDATA% 原库）；
        // ② 目标是 workspace 内的新目录，不是真实原库/任何既有目录。
        final busyTarget =
            await Directory(p.join(workspace.path, 'busy-target-${serial++}'))
                .create(recursive: true);
        await expectLater(
          service.requestManagedDataRootSwitch(
            nextMode: managedDataSourceModeCurrentOnly,
            nextOverridePath: busyTarget.path,
            persistConfiguration: () async {
              await appdata.settingsCommit.commitPatch(
                {
                  managedDataSourceModeSettingIndex:
                      managedDataSourceModeCurrentOnly,
                },
                reason: 'managedDataRootSwitch',
              );
            },
          ),
          throwsA(isA<LocalFavoriteGroupBusyException>()),
        );
        // 忙拒绝发生在任何配置写入之前。
        expect(diskSettings()[managedDataSourceModeSettingIndex],
            managedDataSourceModeCurrentAndOriginal);
        expect(managedDataSourceMode, managedDataSourceModeCurrentAndOriginal);
        expect(getManagedDataRootOverride(), override);
        expect(manager.storageGeneration, generationBefore,
            reason: '忙拒绝不得重开句柄');
        expect(p.isWithin(workspace.path, busyTarget.path), isTrue,
            reason: '被拒请求的目标根必须留在临时 workspace 内');
      } finally {
        // 断言失败也必须解冻：否则后续用例全部卡在"正在切换数据源"的忙拒绝上，
        // 真因会被淹没在一片 Busy 里。
        lease.abort();
      }

      // 解冻后同一请求可以正常完成（拒绝不是永久状态）。
      await service.requestManagedDataRootSwitch(
        nextMode: managedDataSourceModeCurrentOnly,
        nextOverridePath: override,
        persistConfiguration: () => appdata.settingsCommit.commitPatch(
          {managedDataSourceModeSettingIndex: managedDataSourceModeCurrentOnly},
          reason: 'managedDataRootSwitch',
        ),
      );
      expect(diskSettings()[managedDataSourceModeSettingIndex],
          managedDataSourceModeCurrentOnly);
      expect(service.isReady, isTrue);
    });

    test('持久化失败：旧 runtime / 旧 override / 旧根全部回滚', () async {
      final override = getManagedDataRootOverride();
      expect(override, isNotNull, reason: '用例前提：当前有显式受管根');
      final fixtureRoot = override!;
      expect(p.isWithin(workspace.path, fixtureRoot), isTrue,
          reason: '用例受管根必须位于临时 workspace');
      await service.createFolder('失败前夹');
      final generationBefore = manager.storageGeneration;

      await expectLater(
        service.requestManagedDataRootSwitch(
          nextMode: managedDataSourceModeCurrentOnly,
          updateOverride: false,
          nextOverridePath: null,
          persistConfiguration: () async {
            throw SettingsCommitException('fixture: disk write failed');
          },
        ),
        throwsA(isA<SettingsCommitException>()),
      );

      expect(diskSettings()[managedDataSourceModeSettingIndex],
          managedDataSourceModeCurrentAndOriginal,
          reason: '失败不得把新档位留在盘上');
      expect(managedDataSourceMode, managedDataSourceModeCurrentAndOriginal,
          reason: '失败必须回退 runtime 指针');
      expect(getManagedDataRootOverride(), override);
      // 失败回滚会按旧根重开一次句柄（核心的显式回滚动作），因此代际必然前进；
      // 这里断言的是"句柄仍在旧根、旧数据仍可见"，不是"代际不变"。
      expect(manager.storageGeneration, greaterThan(generationBefore),
          reason: '回滚必须显式重开旧根，而不是留在半切换的句柄上');
      expect(manager.rootPaths, [override]);
      expect(service.context?.sidecarPath,
          p.join(fixtureRoot, localFavoriteGroupsDatabaseFileName));
      expect(service.isReady, isTrue);
      expect(service.hasFolder('失败前夹'), isTrue);
      // 解冻了：后续写操作不被永久挡住。
      await service.createFolder('失败后夹');
      expect(service.hasFolder('失败后夹'), isTrue);
    });

    test('只改 override（mode=null）不动档位，且只重开一次收藏句柄', () async {
      // 环境硬约束：本用例刻意让 ambient 档位停在 `currentOnly`。`mode=null` 时
      // `_finishRootSwitch` 里的 `manager.init()` 会**按 ambient 解析根**；若档位是
      // `currentAndOriginal`，那一步就会去打开真实原应用库（本机确实存在），
      // 与"只改 override"的语义无关，却会污染用户数据。
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final modeBefore = managedDataSourceMode;
      final nextRoot =
          await Directory(p.join(workspace.path, 'override-only-${serial++}'))
              .create(recursive: true);
      final generationBefore = manager.storageGeneration;

      await service.requestManagedDataRootSwitch(
        // null = 档位不变（与导入/服务端只换路径的语义一致）。
        nextMode: null,
        nextOverridePath: nextRoot.path,
        persistConfiguration: () async {},
      );

      expect(managedDataSourceMode, modeBefore, reason: 'mode=null 不得改动档位');
      expect(getManagedDataRootOverride(), nextRoot.path);
      expect(manager.rootPaths.first, nextRoot.path);
      expect(service.context?.rootPaths.first, nextRoot.path);
      expect(service.context?.sidecarPath,
          p.join(nextRoot.path, localFavoriteGroupsDatabaseFileName));
      // 租约内部 init 一次即完成重开；多 init 一次会让代际跳两格。
      expect(manager.storageGeneration, generationBefore + 1);
      expect(diskSettings()[managedDataSourceModeSettingIndex],
          managedDataSourceModeCurrentAndOriginal,
          reason: '没有配置回调时不得写 settings[75]');
    });
  });

  group('server 配置入口（第二个换根入口）', () {
    setUp(() async {
      clearGate();
      SharedPreferences.setMockInitialValues({});
      await seedDiskMode(managedDataSourceModeCurrentOnly);
      await freshContext();
    });

    tearDown(() async {
      clearGate();
      await coverOwnerBindingsSettledForTesting();
    });

    test('applyManagedDataRootForServerConfig 走租约并只重开一次收藏', () async {
      final nextRoot =
          await Directory(p.join(workspace.path, 'server-root-${serial++}'))
              .create(recursive: true);
      final generationBefore = manager.storageGeneration;
      final config = PicaKeepServerConfig.defaults()
          .copyWith(managedDataRoot: nextRoot.path);

      final reopened = await applyManagedDataRootForServerConfig(config);
      expect(reopened, ManagedDataRootApplyOutcome.reopened,
          reason: '有打开上下文时必须由租约完成重开');
      expect(getManagedDataRootOverride(), nextRoot.path);
      expect(manager.rootPaths.first, nextRoot.path);
      expect(service.context?.rootPaths.first, nextRoot.path);
      expect(service.context?.sidecarPath,
          p.join(nextRoot.path, localFavoriteGroupsDatabaseFileName));
      // 服务端配置不是 settings[75]：档位不变，且不得写设置。
      expect(managedDataSourceMode, managedDataSourceModeCurrentOnly);
      expect(diskSettings()[managedDataSourceModeSettingIndex],
          managedDataSourceModeCurrentOnly);
      // 租约内 init 一次；`reloadManagedDataStoresForServerConfig` 不能再 init。
      expect(manager.storageGeneration, generationBefore + 1);

      // 同一配置再来一次：根没变，不该再冻结/重开，也**不能**再推进代际。
      // 这条正是把 `bool` 换成三值枚举的原因：旧实现的 `false` 让调用方只能
      // 一律补 `init()`，同配置重复 reload 会让 generation 每次都 +1。
      final again = await applyManagedDataRootForServerConfig(config);
      expect(again, ManagedDataRootApplyOutcome.unchanged);
      expect(manager.storageGeneration, generationBefore + 1);
    });

    test('同根 reload 带 persist：保存前先过 pending 冲突检查', () async {
      final root = getManagedDataRootOverride()!;
      final config =
          PicaKeepServerConfig.defaults().copyWith(managedDataRoot: root);
      final rootKey =
          favoriteGroupStorageRootKey(service.context!.rootPaths.first);
      final generationBefore = manager.storageGeneration;

      // 造一个**恢复不掉**的 pending：把 `同根前夹` 重命名为已存在的 `同根后夹`。
      // 不用 gate 而是直接写 journal：gate 造出的 create_folder journal 是**可恢复**
      // 的（prepared + 表不存在 → 恢复会补建并提交），那样 settle 会成功，测不到
      // "冲突时不写盘"。rename 的新旧两名同时存在是协议里唯一明确拒绝恢复的形态。
      await service.createFolder('同根前夹');
      await service.createFolder('同根后夹');
      const opId = 'pk06-same-root-conflict';
      final store = service.storeOrNull!;
      await LocalFavoritePendingContextIndex(App.dataPath).upsert(
        LocalFavoritePendingContext(
          opId: opId,
          kind: localFavoriteGroupJournalKindRenameFolder,
          sidecarPath: service.context!.sidecarPath,
          rootPaths: service.context!.rootPaths,
          recordedAtMillis: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await store.prepareJournal(
        opId: opId,
        kind: localFavoriteGroupJournalKindRenameFolder,
        input: <String, Object?>{
          'op': 'rename_folder',
          'from': '同根前夹',
          'to': '同根后夹',
          'roots': <String>[rootKey],
        },
      );

      var persistCalls = 0;
      try {
        await expectLater(
          applyManagedDataRootForServerConfig(
            config,
            persistConfiguration: () async {
              persistCalls++;
            },
          ),
          throwsA(isA<LocalFavoriteGroupException>()),
          reason: '同根也必须先过 pending 检查，冲突时如实抛出',
        );
        expect(persistCalls, 0, reason: '恢复冲突时磁盘配置一个字节都不能先写（同根也不例外）');
        // 同根没有换根：指针、句柄数、代际都不能被这次"保存"推动。
        expect(getManagedDataRootOverride(), root);
        expect(manager.storageGeneration, generationBefore,
            reason: '同根走的是"只 settle + 存盘"，不得重开句柄');
        expect(manager.rootPaths.first, root);
        expect(service.isRestricted, isTrue, reason: '恢复不掉的冲突必须显式受限，而不是假装正常');
      } finally {
        // 把冲突收敛成收据，避免污染本组其余用例与后续组的恢复。
        try {
          await store.advanceJournal(
              opId, LocalFavoriteGroupJournalPhase.committed);
          await store.finalizeJournal(opId);
        } catch (_) {}
        await LocalFavoritePendingContextIndex(App.dataPath).remove(opId);
      }
    });

    test('同根 reload 无冲突：真的保存一次，且不动句柄代际', () async {
      final root = getManagedDataRootOverride()!;
      final config =
          PicaKeepServerConfig.defaults().copyWith(managedDataRoot: root);
      final generationBefore = manager.storageGeneration;
      final contextBefore = service.context?.sidecarPath;
      var persistCalls = 0;

      final outcome = await applyManagedDataRootForServerConfig(
        config,
        persistConfiguration: () async {
          persistCalls++;
        },
      );

      expect(outcome, ManagedDataRootApplyOutcome.unchanged);
      expect(persistCalls, 1, reason: 'unchanged 不能等于"跳过保存"：配置文件仍要按最新解析结果落盘');
      expect(manager.storageGeneration, generationBefore,
          reason: '同根保存不得重开句柄/推进代际');
      expect(service.context?.sidecarPath, contextBefore);
      expect(getManagedDataRootOverride(), root);
      // 保存确实发生在冻结窗口里：结束后必须已解冻，后续结构写不被挡住。
      expect(service.isRootSwitchFrozen, isFalse, reason: '保存结束必须解冻');
      await service.createFolder('同根保存后夹');
      expect(service.hasFolder('同根保存后夹'), isTrue);
    });

    test('空声明 + 已有 override：保留 GUI 根，只保存不切根', () async {
      // M1（80b9 独立复审）：`resolveManagedDataRoot` 返回空串表示"这份配置没有
      // 意见"，**不能**据此清掉 GUI 侧已经生效的 override —— 否则启动/刷新一次
      // 服务就会把用户的收藏根悄悄挪回默认目录。
      final guiRoot = getManagedDataRootOverride();
      expect(guiRoot, isNotNull, reason: '前提：GUI 侧已有显式受管根');
      expect(p.isWithin(workspace.path, guiRoot!), isTrue,
          reason: '前提：该根在临时 workspace 内');
      final generationBefore = manager.storageGeneration;
      final contextGenerationBefore = manager.contextGeneration;
      final rootsBefore = List<String>.of(manager.rootPaths);
      final sidecarBefore = service.context?.sidecarPath;
      final handlesBefore = manager.hasOpenHandles;
      expect(handlesBefore, isTrue, reason: '前提：有打开的句柄');

      // 真正的"空声明"：`managedDataRoot` 为空，且下载根/自定义库里也没有可推导
      // 出受管根的 `download.db`。
      final config = PicaKeepServerConfig.defaults();
      expect(resolveManagedDataRoot(config), isEmpty,
          reason: '前提：这份配置解析不出受管根（否则测不到 M1 分支）');

      var persistCalls = 0;
      final outcome = await applyManagedDataRootForServerConfig(
        config,
        persistConfiguration: () async {
          persistCalls++;
        },
      );

      expect(outcome, ManagedDataRootApplyOutcome.unchanged,
          reason: '空声明按"无变化"处理，不是 coldApplied/不是 reopened');
      expect(persistCalls, 1, reason: 'server config 仍要保存一次（权威落盘点）');
      // 核心断言：GUI 根一个字符都不能变。
      expect(getManagedDataRootOverride(), guiRoot,
          reason: '空声明不得清掉 GUI 已生效的 override');
      expect(manager.rootPaths, rootsBefore, reason: '数据根不得变化');
      expect(service.context?.rootPaths, rootsBefore,
          reason: 'sidecar 上下文根不得变化');
      expect(service.context?.sidecarPath, sidecarBefore,
          reason: '不得换 sidecar');
      expect(manager.hasOpenHandles, handlesBefore, reason: '不得重开/关闭句柄');
      expect(manager.storageGeneration, generationBefore,
          reason: '不得推进 storageGeneration（说明没有重开两库）');
      expect(manager.contextGeneration, contextGenerationBefore,
          reason: '不得推进 contextGeneration');
      // 没有拿切根租约：结束后不处于冻结态，新结构写立刻可用。
      expect(service.isRootSwitchFrozen, isFalse, reason: '空声明分支不得冻结上下文');
      await service.createFolder('空声明后夹');
      expect(service.hasFolder('空声明后夹'), isTrue);
    });

    test('空声明 + 已有 override 且无 persist：同样不动 override', () async {
      final guiRoot = getManagedDataRootOverride();
      expect(guiRoot, isNotNull, reason: '前提：GUI 侧已有显式受管根');
      final generationBefore = manager.storageGeneration;

      final outcome = await applyManagedDataRootForServerConfig(
        PicaKeepServerConfig.defaults(),
      );

      expect(outcome, ManagedDataRootApplyOutcome.unchanged);
      expect(getManagedDataRootOverride(), guiRoot,
          reason: '没有 persist 也不得清 override');
      expect(manager.storageGeneration, generationBefore);
      expect(service.isRootSwitchFrozen, isFalse);
    });

    test('空声明保存失败：错误向上传播，且 override 不受影响', () async {
      final guiRoot = getManagedDataRootOverride();
      expect(guiRoot, isNotNull);
      final generationBefore = manager.storageGeneration;

      await expectLater(
        applyManagedDataRootForServerConfig(
          PicaKeepServerConfig.defaults(),
          persistConfiguration: () async {
            throw const FileSystemException('fixture: server config 写入失败');
          },
        ),
        throwsA(isA<FileSystemException>()),
        reason: '保存失败必须传播，不能静默当成"无变化"',
      );
      expect(getManagedDataRootOverride(), guiRoot,
          reason: '保存失败不得改动 override（这支分支本来就没碰它）');
      expect(manager.storageGeneration, generationBefore);
    });

    test('没有打开的收藏上下文时只设指针（headless 冷启动路径）', () async {
      await manager.dispose();
      await service.debugReset();
      expect(manager.hasOpenHandles, isFalse);
      expect(service.isReady, isFalse);

      final nextRoot =
          await Directory(p.join(workspace.path, 'cold-root-${serial++}'))
              .create(recursive: true);
      var persistCalls = 0;
      final reopened = await applyManagedDataRootForServerConfig(
        PicaKeepServerConfig.defaults()
            .copyWith(managedDataRoot: nextRoot.path),
        persistConfiguration: () async {
          persistCalls++;
        },
      );

      expect(reopened, ManagedDataRootApplyOutcome.coldApplied,
          reason: '冷启动没有句柄要重开，也不该顺手打开 sidecar');
      expect(persistCalls, 1, reason: '冷启动仍要把配置落到盘上（runtime start 语义）');
      expect(getManagedDataRootOverride(), nextRoot.path);
      expect(service.isReady, isFalse, reason: '冷启动只应用指针，不打开组上下文');
      expect(manager.hasOpenHandles, isFalse);
    });

    test('冷启动保存失败：指针回到旧值，不留下"盘旧内存新"的半状态', () async {
      await manager.dispose();
      await service.debugReset();
      final previous = getManagedDataRootOverride();
      final nextRoot =
          await Directory(p.join(workspace.path, 'cold-fail-${serial++}'))
              .create(recursive: true);

      await expectLater(
        applyManagedDataRootForServerConfig(
          PicaKeepServerConfig.defaults()
              .copyWith(managedDataRoot: nextRoot.path),
          persistConfiguration: () async {
            throw const FileSystemException('fixture: 配置写入失败');
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(getManagedDataRootOverride(), previous,
          reason: '保存失败必须把 runtime 指针还原，否则下次冷读才突然跳根');
      expect(manager.hasOpenHandles, isFalse);
      expect(service.isReady, isFalse);
    });
  });

  // 服务端 runtime 的落盘路径：`start/restart/refreshResourceState` 都必须通过
  // `_persistResolvedConfig`（同目录临时文件 + rename）写配置，而不是原地覆盖。
  //
  // 这里刻意**不**绑定端口：成功启动/重启的端到端链路已由
  // `test/service_info_local_runtime_test.dart` 覆盖（真 HTTP + 真 UI）。本组只钉
  // 三件与本轮修复直接相关、又不需要网络的事实：
  // ① 暂存写入不留下 `*.pending-*`；
  // ② rename 失败时暂存文件被清理、目标保持原样；
  // ③ 候选切换被忙拒绝时，`start()` 在**任何保存之前**失败（配置字节不变）。
  group('server runtime 配置落盘（暂存 + 替换）', () {
    setUp(() async {
      clearGate();
      SharedPreferences.setMockInitialValues({});
      await seedDiskMode(managedDataSourceModeCurrentOnly);
      await freshContext();
    });

    tearDown(() async {
      LocalServerRuntime.instance.configPathOverride = null;
      try {
        await LocalServerRuntime.instance.stop();
      } catch (_) {}
      clearGate();
      await coverOwnerBindingsSettledForTesting();
    });

    List<String> pendingStagingFiles(Directory directory) {
      if (!directory.existsSync()) return const <String>[];
      return [
        for (final entity in directory.listSync())
          if (p.basename(entity.path).contains('.pending-')) entity.path,
      ];
    }

    test('refreshResourceState 用暂存替换写配置，不留临时文件', () async {
      final root = getManagedDataRootOverride()!;
      final dir = await Directory(p.join(workspace.path, 'runtime-${serial++}'))
          .create(recursive: true);
      final configPath = p.join(dir.path, PicaKeepServerConfig.defaultFileName);
      await PicaKeepServerConfig.save(
        configPath,
        PicaKeepServerConfig.defaults().copyWith(managedDataRoot: root),
      );
      LocalServerRuntime.instance.configPathOverride = configPath;

      await LocalServerRuntime.instance.refreshResourceState();

      final loaded = await PicaKeepServerConfig.load(configPath);
      expect(loaded.managedDataRoot, root, reason: '暂存写入必须落成完整可读配置');
      expect(pendingStagingFiles(dir), isEmpty,
          reason:
              '成功替换后不得残留 ${PicaKeepServerConfig.defaultFileName}.pending-*');
    });

    test('替换失败：暂存文件被清理，目标路径原样保留', () async {
      final dir = await Directory(
              p.join(workspace.path, 'runtime-rename-fail-${serial++}'))
          .create(recursive: true);
      // 让目标路径是一个**目录**：`rename` 到已存在目录必然失败，但外层目录
      // 创建与暂存文件写入都正常 —— 正好只测 catch 分支的清理与 rethrow。
      final blocked =
          Directory(p.join(dir.path, PicaKeepServerConfig.defaultFileName));
      await blocked.create(recursive: true);
      LocalServerRuntime.instance.configPathOverride = blocked.path;

      await expectLater(
        LocalServerRuntime.instance.refreshResourceState(),
        throwsA(isA<FileSystemException>()),
      );

      expect(await blocked.exists(), isTrue, reason: '失败不得动目标');
      expect(pendingStagingFiles(dir), isEmpty, reason: '失败路径必须删掉自己写的临时文件');
      expect(LocalServerRuntime.instance.isRunning, isFalse);
    });

    test('候选切换被忙拒绝：start 在任何保存之前失败', () async {
      final override = getManagedDataRootOverride();
      expect(override, isNotNull);
      final generationBefore = manager.storageGeneration;
      final nextRoot =
          await Directory(p.join(workspace.path, 'runtime-busy-${serial++}'))
              .create(recursive: true);
      final dir = await Directory(
              p.join(workspace.path, 'runtime-busy-cfg-${serial++}'))
          .create(recursive: true);
      final configPath = p.join(dir.path, PicaKeepServerConfig.defaultFileName);
      await PicaKeepServerConfig.save(
        configPath,
        PicaKeepServerConfig.defaults().copyWith(
          host: '127.0.0.1',
          port: 1,
          managedDataRoot: nextRoot.path,
        ),
      );
      LocalServerRuntime.instance.configPathOverride = configPath;
      final before = await File(configPath).readAsBytes();

      // 先占住租约：接着的 `start()` 想换根，一定在 settle 阶段被忙拒绝。
      final lease = await service.beginManagedDataRootSwitch(
        nextMode: null,
        nextOverridePath: override,
      );
      try {
        await expectLater(
          LocalServerRuntime.instance.start(),
          throwsA(isA<LocalFavoriteGroupBusyException>()),
        );
      } finally {
        lease.abort();
      }

      expect(await File(configPath).readAsBytes(), before,
          reason: '候选失败前不得写配置（字节级不变）');
      expect(pendingStagingFiles(dir), isEmpty, reason: '失败前连暂存文件都不该出现');
      expect(getManagedDataRootOverride(), override, reason: '指针不得被提前改掉');
      expect(manager.storageGeneration, generationBefore, reason: '不得重开句柄');
      expect(LocalServerRuntime.instance.isRunning, isFalse,
          reason: '换根没成功就不该起服务');
    });

    test('GUI 同进程播种也用暂存替换，不留临时文件', () async {
      final root = getManagedDataRootOverride()!;
      final previousRuntimeMode = appdata.settings[appRuntimeModeSettingIndex];
      final previousDownloadRoot = appdata.settings[22];
      final downloadRoot =
          await Directory(p.join(workspace.path, 'runtime-gui-${serial++}'))
              .create(recursive: true);
      try {
        // 不设 configPathOverride = GUI 模式：`_seedDesktopGuiPathsIntoEmptyServerConfig`
        // 会把 appdata 的非空下载目录播种进空字段，这条写也走同一个暂存原语。
        // `managedDataRoot` 显式写成当前 fixture 根，避免这条用例顺带触发切根。
        LocalServerRuntime.instance.configPathOverride = null;
        final guiConfigPath =
            p.join(dataPath, PicaKeepServerConfig.defaultFileName);
        await PicaKeepServerConfig.save(
          guiConfigPath,
          PicaKeepServerConfig.defaults().copyWith(managedDataRoot: root),
        );
        appdata.settings[appRuntimeModeSettingIndex] = appRuntimeModeServer;
        appdata.settings[22] = downloadRoot.path;

        await LocalServerRuntime.instance.refreshResourceState();

        final loaded = await PicaKeepServerConfig.load(guiConfigPath);
        expect(loaded.currentDownloadRoot, downloadRoot.path,
            reason: 'GUI 播种必须真的写进配置文件');
        expect(pendingStagingFiles(Directory(dataPath)), isEmpty);
      } finally {
        appdata.settings[appRuntimeModeSettingIndex] = previousRuntimeMode;
        appdata.settings[22] = previousDownloadRoot;
      }
    });
  });

  group('pending 索引与 ambient 根漂移', () {
    setUp(() async {
      clearGate();
      SharedPreferences.setMockInitialValues({});
      await seedDiskMode(managedDataSourceModeCurrentOnly);
      await freshContext();
    });

    tearDown(() async {
      clearGate();
      await LocalFavoritePendingContextIndex(App.dataPath).write(const []);
      await coverOwnerBindingsSettledForTesting();
    });

    test('prepare 登记索引，提交后清除', () async {
      final sidecar = service.context!.sidecarPath;
      final gate = stallAtPhase(LocalFavoriteGroupJournalPhase.prepared);
      final pending = service.createFolder('索引夹');
      expect(await gate.hit, isTrue);

      final entries =
          await LocalFavoritePendingContextIndex(App.dataPath).read();
      expect(entries, isNotEmpty, reason: 'prepare 必须登记 pending 索引');
      expect(entries.first.sidecarPath, sidecar);
      expect(entries.first.rootPaths, isNotEmpty);

      gate.release();
      await pending;
      // 提交完成后索引必须清空：留着会让下次启动去恢复一个已经完成的 op。
      expect(
          await LocalFavoritePendingContextIndex(App.dataPath).read(), isEmpty);
      expect(service.hasFolder('索引夹'), isTrue);
      expect(service.pendingOperationIds, isEmpty);
    });

    test('真实 pending 跨环境漂移：先按旧根还原物理+元数据，再重开新上下文', () async {
      final oldRoot = getManagedDataRootOverride()!;
      final oldSidecar = service.context!.sidecarPath;
      final oldRootKey =
          favoriteGroupStorageRootKey(service.context!.rootPaths.first);
      expect(p.isWithin(oldRoot, oldSidecar), isTrue,
          reason: '前提：sidecar 属于当前受管根');
      expect(manager.legacyHasFolderAt(0, '漂移夹'), isFalse,
          reason: '前提：物理夹还不存在');

      // ① 留一个**真实**的 prepared journal：gate 在 durable 落盘之后抛，
      //    物理夹还没建、metadata 也没写。这正是"上次会话被杀"的现场。
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase != LocalFavoriteGroupJournalPhase.prepared) return;
        throw StateError('fixture: 停在 prepared 之后（journal 已 durable）');
      });
      await expectLater(
          service.createFolder('漂移夹'), throwsA(isA<StateError>()));
      clearGate();
      final storeBefore = service.storeOrNull!;
      expect(
        (await storeBefore.listPendingJournals()).map((e) => e.opId),
        isNotEmpty,
        reason: 'prepared journal 必须留在旧 sidecar',
      );
      expect(service.pendingOperationIds, isNotEmpty,
          reason: '抛出时内存仍记着 pending；真正的"上次会话中断"由下面的 dispose+debugReset 模拟');
      expect(manager.legacyHasFolderAt(0, '漂移夹'), isFalse, reason: '物理提交没发生');

      // ② 真实关闭（不是假装）：句柄与内存状态都丢掉。
      await manager.dispose();
      await service.debugReset();

      // ③ ambient 根漂移到一个**新**目录（workspace 内，绝不碰真实原库）。
      final newRoot =
          await Directory(p.join(workspace.path, 'drifted-${serial++}'))
              .create(recursive: true);
      setManagedDataRootOverride(newRoot.path);

      // ④ 恢复：service 从索引拿旧 sidecar/旧根，manager 先按旧根打开句柄，
      //    把物理夹与 binding 补上，收尾后才按 ambient 重开新上下文。
      await service.init();
      expect(service.context?.sidecarPath, oldSidecar,
          reason: '索引里的旧 sidecar 优先于 ambient 根');
      // 顺序证明：此刻**还没有**碰过新根。只要恢复是"先按 ambient 开新上下文再
      // 回头补旧根"，这里就会看到新根 sidecar 已被创建 —— 那正是错序的物证。
      expect(
        await File(p.join(newRoot.path, localFavoriteGroupsDatabaseFileName))
            .exists(),
        isFalse,
        reason: '恢复必须先还原旧根，再打开新上下文（不得先开新根）',
      );
      expect(manager.hasOpenHandles, isFalse,
          reason: '恢复阶段不得已经打开新根句柄（必须先还原旧根，再开新上下文）');
      await manager.init();
      await manager.settleQueue();

      expect(service.isRestricted, isFalse);
      expect(service.pendingOperationIds, isEmpty, reason: 'pending 必须被真正收敛');
      expect(
          await LocalFavoritePendingContextIndex(App.dataPath).read(), isEmpty,
          reason: '收敛完成后索引条目必须清掉');

      // ⑤ 物理事实：旧根的 legacy 库真的建出了这张表（不是只改了内存）。
      //    注意**不要**在这里用 `service.hasFolder`：manager.init() 收尾会按
      //    ambient 新根重开上下文，那时可见夹列表属于新根，与"旧根是否补好"无关。
      final legacy = sqlite3.open(p.join(oldRoot, 'local_favorite.db'));
      try {
        final tables = legacy
            .select("SELECT name FROM sqlite_master WHERE type='table'")
            .map((row) => row['name'] as String)
            .toList();
        expect(tables, contains('漂移夹'),
            reason: '恢复必须把物理结构写回**旧根**（保存的 root_paths）');
      } finally {
        legacy.dispose();
      }
      // ⑥ 元数据事实：旧 sidecar 里落了 binding，且 journal 已到终态。
      final sidecar = sqlite3.open(oldSidecar);
      try {
        expect(
          sidecar.select(
            'SELECT group_id FROM bindings WHERE storage_root_key = ? AND folder_name = ?',
            [oldRootKey, '漂移夹'],
          ),
          hasLength(1),
          reason: 'binding 必须写在旧根的 sidecar 上',
        );
        expect(
          sidecar
              .select("SELECT op_id FROM group_ops WHERE phase != 'committed'"),
          isEmpty,
          reason: '恢复完成后旧 sidecar 不得留下未提交 journal',
        );
      } finally {
        sidecar.dispose();
      }
      // ⑦ 收尾上下文是新根：恢复只是在旧根上补齐，不把用户钉回旧库。
      expect(manager.rootPaths, [Directory(newRoot.path).absolute.path]);
      expect(
          service.context?.rootPaths, [Directory(newRoot.path).absolute.path]);
      expect(service.context?.sidecarPath,
          p.join(newRoot.path, localFavoriteGroupsDatabaseFileName));

      // ⑧ 不得出现"旧 sidecar + 新根"之外的**第二种**混合配对：新根的 sidecar
      //    里不能出现以旧根 storage_root_key 为键的 binding。那正是恢复走错根
      //    之后留下的典型残迹 —— 物理夹补在旧根、元数据却写在新根，下一次启动
      //    两边都对不上，谁也不会自愈。
      final newSidecarPath =
          p.join(newRoot.path, localFavoriteGroupsDatabaseFileName);
      if (await File(newSidecarPath).exists()) {
        final newSidecar =
            sqlite3.open(newSidecarPath, mode: OpenMode.readOnly);
        try {
          expect(
            newSidecar.select(
              'SELECT folder_name FROM bindings WHERE storage_root_key = ?',
              [oldRootKey],
            ),
            isEmpty,
            reason: '新根 sidecar 不得持有旧根的 binding（混合配对会让恢复永远失败）',
          );
        } finally {
          newSidecar.dispose();
        }
      }
    });

    test('旧根不可达：显式受限、不修 schema、不默认化到新根', () async {
      final oldRoot = getManagedDataRootOverride()!;
      // ① 同样留一个真实 prepared journal，然后真实关闭。
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase != LocalFavoriteGroupJournalPhase.prepared) return;
        throw StateError('fixture: 停在 prepared 之后（journal 已 durable）');
      });
      await expectLater(
          service.createFolder('不可达夹'), throwsA(isA<StateError>()));
      clearGate();
      await manager.dispose();
      await service.debugReset();
      // 封面属主同步是在飞的后台任务：等它落地再动旧根目录，否则 Windows 上
      // 删目录会撞上尚未关闭的句柄。
      await coverOwnerBindingsSettledForTesting();

      // ② 让旧根**真的**不可达：目录删掉，再把同名路径占成文件。
      //    这样 `Directory(root).exists()` 为 false，且任何"顺手重建目录再开库"
      //    的兜底都会撞在文件上失败 —— 不会静默新建一个空 sidecar 冒充恢复。
      await Directory(oldRoot).delete(recursive: true);
      await File(oldRoot).writeAsString('pk06-unreachable-root');

      // ③ 环境漂移到新根。旧根仍然不可达。
      final newRoot =
          await Directory(p.join(workspace.path, 'drifted-gone-${serial++}'))
              .create(recursive: true);
      setManagedDataRootOverride(newRoot.path);

      try {
        expect(await Directory(oldRoot).exists(), isFalse, reason: '前提：旧根不可达');
        // ④ 索引解析层必须显式拒绝，而不是回落到 ambient 根。
        expect(
          await service.indexedRecoveryRootsForManagerInitialization(),
          isNull,
          reason: '旧根不可达时不得返回可用的恢复根',
        );
        expect(service.isRestricted, isTrue);
        expect(service.restrictionReason, contains('不可用'));
        expect(service.canRepairLegacySchema, isFalse,
            reason: '受限上下文必须挡住 schema repair');
        // ⑤ 索引条目必须保留：等根恢复后还能重试，不能被悄悄丢掉。
        expect(
          (await LocalFavoritePendingContextIndex(App.dataPath).read())
              .map((e) => e.opId),
          isNotEmpty,
        );

        // ⑥ manager 打不开可恢复上下文：要么直接拒绝，要么留下未就绪的句柄；
        //    两条路都**不得**把新根当成就绪上下文去补表/默认化。
        try {
          await manager.init();
        } catch (_) {
          // 受限门禁在 schema 修补之前就抛，这是允许的形态之一。
        }
        expect(manager.isStorageReady, isFalse, reason: '旧根不可达时不得把新根当成就绪上下文');
        expect(service.isRestricted, isTrue);
        expect(service.canRepairLegacySchema, isFalse);
        final freshLegacy = File(p.join(newRoot.path, 'local_favorite.db'));
        if (await freshLegacy.exists()) {
          final db = sqlite3.open(freshLegacy.path, mode: OpenMode.readOnly);
          try {
            expect(
              db.select("SELECT name FROM sqlite_master WHERE type='table'"),
              isEmpty,
              reason: '不得在 ambient 新根上补表/默认化',
            );
          } finally {
            db.dispose();
          }
        }
      } finally {
        // 复原旧根路径形态，避免影响后续用例与 workspace 清理。
        try {
          await manager.dispose();
        } catch (_) {}
        try {
          await File(oldRoot).delete();
        } catch (_) {}
        try {
          await Directory(oldRoot).create(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('只读热路径不得重开句柄', () {
    setUp(() async {
      clearGate();
      SharedPreferences.setMockInitialValues({});
      await seedDiskMode(managedDataSourceModeCurrentOnly);
      await freshContext();
      await manager.createFolder('热路径夹');
      await manager.addComic('热路径夹', _item('9001', name: '热路径作品'));
    });

    tearDown(() async {
      clearGate();
      // 深链用例会打开 download.db：不释放会让临时目录删除失败（Windows 句柄）。
      downloadManager.dispose();
      await coverOwnerBindingsSettledForTesting();
    });

    test('搜索 chips + search 连续调用不重开两库', () async {
      final generationBefore = manager.storageGeneration;
      const source = LocalSearchDataSource();

      // 只跑收藏侧范围：本用例要证明的是"已 ready 的只读入口不重开句柄"，
      // 不需要把本地库扫描也拉进来（那会额外依赖下载目录与权限探测）。
      final chips = await source.collectChips(LocalSearchType.favoritesOnly);
      final results = await source.search(
        '热路径',
        LocalSearchType.favoritesOnly,
      );
      // 再跑一遍：第二次必须是"零副作用"的。
      await source.collectChips(LocalSearchType.favoritesOnly);
      await source.search('热路径', LocalSearchType.favoritesOnly);

      expect(chips, isNotEmpty);
      expect(results.map((e) => e.title), contains('热路径作品'));
      expect(manager.storageGeneration, generationBefore,
          reason: '已 ready 的只读入口不得再 init（会重开两库/重跑迁移）');
      expect(manager.isStorageReady, isTrue);
    });

    test('AI 本地查询连续调用不重开两库', () async {
      final generationBefore = manager.storageGeneration;
      const core = AiLocalLibraryQueryCore();

      final first = await core.query(
        query: '热路径',
        scope: AiLocalQueryScope.favorites,
      );
      final second = await core.query(
        query: '热路径',
        scope: AiLocalQueryScope.favorites,
      );

      expect(first.items, isNotEmpty);
      expect(second.items.length, first.items.length);
      expect(manager.storageGeneration, generationBefore);
    });

    test('深链入口补就绪但不重开两库', () async {
      final generationBefore = manager.storageGeneration;
      // 测试环境没有 globalContext：函数在弹窗前返回，正好只测"补就绪"这段。
      await handleLocalAppLinks('https://18comic.vip/album/9001');

      expect(manager.storageGeneration, generationBefore,
          reason: '已 ready 时深链不得重开收藏两库');
      expect(manager.isStorageReady, isTrue);
    });
  });

  // 应用重置（`base.clearAppdata`）的冻结窗口。
  //
  // 协议要求：冻结同步生效 → 队列内重新检查 pending → 恢复不掉的冲突必须在**碰任何
  // 实体之前**抛（settings / prefs / legacy 表 / 组结构全部零变更）→ 无冲突才依序
  // 清 legacy → 清组结构 → 释放 manager 队列项后在**同一冻结窗口**执行设置重置回调。
  //
  // 这里调用的是**真实** `clearAppdata()`：`App.dataPath`、settings 文件、prefs 与
  // 所有已打开 DB 都在本文件的临时 workspace 内（见 setUpAll 的 PathProviderPlatform
  // 与 App.init(dataPathOverride:)），断言路径完全不经过 `getOriginalManagedDataRoot()`。
  //
  // 副作用说明：真实重置末尾会跑 `eraseCache()`，而 `LocalCoverCache` 会把
  // `<系统临时目录>/picakeep/local_library_cache/archive_covers` 登记为旧版本本地
  // 生成目录、一并纳入清理范围。本文件的 `Directory.systemTemp` 已被全局改写成
  // workspace 内的私有目录（见文件头与 `_PrivateSystemTemp`），所以这条清理只会
  // 落在自己的 workspace 里：既不碰共享 temp，也不需要 `--concurrency=1` 才安全。
  // 它同样不涉及任何用户收藏、设置或业务记录。
  group('base.clearAppdata 冻结窗口', () {
    const sentinelSlot = 22; // 下载目录：与收藏/档位无关，适合当"设置被重置"的探针
    const sentinel = 'C:/pk06-reset-sentinel';

    late String rootKey;
    late File externalPart;
    late File legacyPart;

    /// 造两份"在飞文件"替身，用来证明 `eraseCache()` 的清理范围被限制在私有 temp。
    ///
    /// - [externalPart]：**不在**任何扫描根里的 `.part`（模拟另一个进程正在写）；
    /// - [legacyPart]：落在 `CoverCacheGuard.legacyLocalRoots` 里的 `.part`
    ///   （`LocalCoverCache.installLegacyProtection` 会把
    ///   `<systemTemp>/picakeep/local_library_cache/archive_covers` 登记进来）。
    ///
    /// 两者都必须建在**私有** systemTemp 下：真实共享 temp 上同名路径可能是别人
    /// 正在写的数据，本文件不允许碰它。这份私有目录是 `IOOverrides.global` 换出来
    /// 的，所以"生产会删 legacyPart、不会删 externalPart"这件事可以在这里安全复现。
    Future<void> seedInFlightCacheFixtures() async {
      final externalDir = await Directory(
              p.join(systemTemp.path, 'external-process', 'session-a'))
          .create(recursive: true);
      externalPart = File(p.join(externalDir.path, 'sentinel.part'));
      await externalPart.writeAsString('in-flight-bytes', flush: true);
      final legacyDir = await Directory(p.join(systemTemp.path, 'picakeep',
              'local_library_cache', 'archive_covers'))
          .create(recursive: true);
      legacyPart = File(p.join(legacyDir.path, 'adopted.part'));
      await legacyPart.writeAsString('legacy-in-flight', flush: true);
    }

    setUp(() async {
      clearGate();
      SharedPreferences.setMockInitialValues({});
      await seedDiskMode(managedDataSourceModeCurrentOnly);
      await freshContext();
      await seedInFlightCacheFixtures();
      rootKey = favoriteGroupStorageRootKey(service.context!.rootPaths.first);
      // 预置可观察状态：一个自定义组 + 两个夹 + 一条历史 + 一个设置探针，
      // 全部落在临时根与临时数据目录内。
      await service.createGroup('重置组');
      await service.createFolder('重置前夹');
      await service.createFolder('重置后夹');
      await HistoryManager().init();
      // F1：必须写**完整合法行**。`History.fromRow` 把 type/time/ep/page 当 int、
      // readEpisode 当 String 读，3 列 NULL 行会让 `HistoryManager.length` 直接抛
      // （那是测试造脏数据，不是生产缺陷）。下面与生产 `_upsertHistoryInDb` 同形。
      HistoryManager().database.execute(
        'INSERT OR REPLACE INTO history'
        '(target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page)'
        ' VALUES(?,?,?,?,?,?,?,?,?,?)',
        [
          'pk06-reset-history',
          '历史标题',
          '',
          '',
          1700000000000,
          HistoryType.other.value,
          0,
          0,
          '',
          null,
        ],
      );
      await appdata.settingsCommit.commitPatch(
        {sentinelSlot: sentinel},
        reason: 'rootSwitchWorkflowFixture',
      );
    });

    tearDown(() async {
      clearGate();
      // 清掉可能残留的"无法自动恢复"的 journal，避免污染后续用例。
      final store = service.storeOrNull;
      if (store != null) {
        for (final entry in await store.listPendingJournals()) {
          try {
            await store.advanceJournal(
                entry.opId, LocalFavoriteGroupJournalPhase.committed);
            await store.finalizeJournal(entry.opId);
          } catch (_) {}
        }
      }
      await LocalFavoritePendingContextIndex(App.dataPath).write(const []);
      HistoryManager().dispose();
      await coverOwnerBindingsSettledForTesting();
    });

    /// 造一个**真冲突**的 pending：把 `重置前夹` 重命名为已存在的 `重置后夹`。
    ///
    /// 恢复遇到"新旧两名同时存在"会明确拒绝而不是猜，这是协议里唯一允许把
    /// 「恢复不掉」暴露给调用方的形态（见 `_recoverFolderStructure` 的 rename 分支）。
    ///
    /// 索引与 journal 都要写：只有索引里的 `root_paths` 非空时，恢复才会真的进到
    /// rename 分支去比对两个名字；缺索引只会被判成"上下文不匹配"，测不到这条路径。
    Future<void> seedUnrecoverableRenameConflict() async {
      const opId = 'pk06-rename-conflict';
      final store = service.storeOrNull!;
      await LocalFavoritePendingContextIndex(App.dataPath).upsert(
        LocalFavoritePendingContext(
          opId: opId,
          kind: localFavoriteGroupJournalKindRenameFolder,
          sidecarPath: service.context!.sidecarPath,
          rootPaths: service.context!.rootPaths,
          recordedAtMillis: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await store.prepareJournal(
        opId: opId,
        kind: localFavoriteGroupJournalKindRenameFolder,
        input: <String, Object?>{
          'op': 'rename_folder',
          'from': '重置前夹',
          'to': '重置后夹',
          'roots': <String>[rootKey],
        },
      );
    }

    test('恢复不掉的 pending：清 legacy / 清组结构 / 设置全部零变更', () async {
      await seedUnrecoverableRenameConflict();

      final settingsBefore = List<String>.of(appdata.settings);
      final diskBefore = diskSettings();
      // 物理事实用 legacy 表名断言：`visibleFolderNames` 会因"pending 隐藏"与物理
      // 表不同（rename 的 to 名在恢复完成前一律不可见），那不是数据变更。
      final legacyFoldersBefore = manager.legacyFolderNamesAt(0)..sort();
      final groupsBefore = [for (final g in service.groups) g.groupId];
      final sidecarBefore = service.context!.sidecarPath;
      final historyBefore = HistoryManager().length;
      final generationBefore = manager.storageGeneration;
      expect(diskBefore[sentinelSlot], sentinel, reason: '前提：探针已在盘上');
      await expectLater(
        clearAppdata(),
        throwsA(isA<LocalFavoriteGroupException>()),
      );

      // ① 设置一个字节都没变（内存与盘面都是）。
      expect(appdata.settings, settingsBefore, reason: '冲突不得改 live 设置');
      expect(diskSettings(), diskBefore, reason: '冲突不得写设置文件');
      // ② legacy 物理表零变更：两个夹都还在，没有被清空或部分删除。
      expect(manager.legacyFolderNamesAt(0)..sort(), legacyFoldersBefore,
          reason: '冲突不得清 legacy 表');
      expect(
          manager.legacyFolderNamesAt(0), containsAll(<String>['重置前夹', '重置后夹']),
          reason: 'rename 冲突里两个物理表都必须原样保留');
      expect(manager.isStorageReady, isTrue);
      // ③ 组结构与上下文零变更。
      expect([for (final g in service.groups) g.groupId], groupsBefore,
          reason: '冲突不得清组结构');
      expect(service.context!.sidecarPath, sidecarBefore,
          reason: '冲突不得换 sidecar');
      // ④ 历史与句柄也未被触碰。
      expect(HistoryManager().length, historyBefore);
      expect(manager.storageGeneration, generationBefore,
          reason: '冲突在"改物理表之前"就被拒绝，句柄 generation 不得抖动');
      expect(service.isRestricted, isTrue, reason: '恢复失败的上下文必须显式受限，而不是假装正常');
      // 证明命中的是**rename 冲突**分支（新旧两名同时存在），而不是更早的
      // "sidecar/root 上下文不匹配"兜底——后者也能让入口拒绝，但测不到真冲突。
      expect(service.restrictionReason, contains('同时存在'));

      // 冲突解除（把 journal 收敛成收据）后，同一入口可以正常完成：
      // 说明拒绝不是永久状态，也没有把服务卡死。
      final store = service.storeOrNull!;
      await store.advanceJournal(
          'pk06-rename-conflict', LocalFavoriteGroupJournalPhase.committed);
      await store.finalizeJournal('pk06-rename-conflict');
      await LocalFavoritePendingContextIndex(App.dataPath)
          .remove('pk06-rename-conflict');
      await clearAppdata();
      expect(manager.legacyFolderNamesAt(0), isEmpty,
          reason: '冲突解除后重置必须真的清掉 legacy 表');
      expect(
          service.groups.map((g) => g.groupId), [localFavoriteDefaultGroupId]);
      expect(diskSlot(sentinelSlot), isNot(sentinel), reason: '设置重置必须把探针清回默认值');
    });

    test('无冲突：先清 legacy 与组结构，设置重置在最后一步', () async {
      expect(diskSlot(sentinelSlot), sentinel, reason: '前提：探针已在盘上');
      expect(await externalPart.exists(), isTrue, reason: '前提：外部在飞文件已就位');
      expect(await legacyPart.exists(), isTrue, reason: '前提：扫描根内在飞文件已就位');

      await clearAppdata();

      expect(manager.isStorageReady, isTrue, reason: '重置后收藏必须仍可用');
      expect(manager.visibleFolderNames, isEmpty, reason: 'legacy 夹必须被清空');
      expect(
          service.groups.map((g) => g.groupId), [localFavoriteDefaultGroupId],
          reason: '自定义组必须被清空，默认组保留');
      expect(service.allFolders, isEmpty);
      expect(service.isRestricted, isFalse, reason: '重置后不得留在受限态');
      // 设置重置是最后一步：探针被清掉说明前两步都已完成。
      expect(diskSlot(sentinelSlot), isNot(sentinel));
      expect(appdata.settings[sentinelSlot], isNot(sentinel));
      // 重置后 settings 回到默认值，且 runtime 指针被重新应用。
      expect(appdata.settings[managedDataSourceModeSettingIndex],
          managedDataSourceModeCurrentOnly);
      // 真实成功路径的物理后果：扫描根**之外**的在飞文件原样保留（内容也不许改），
      // 扫描根**之内**的 `.part` 被真实 `eraseCache` 删掉（证明扫描根确实落在
      // 私有 temp，而不是"因为没扫到所以什么都没删"）。
      expect(await externalPart.exists(), isTrue,
          reason: '真实 clearAppdata 不得删除扫描根之外的外部在飞文件');
      expect(await externalPart.readAsString(), 'in-flight-bytes',
          reason: '外部在飞文件的内容不得被改动');
      expect(await legacyPart.exists(), isFalse,
          reason: '私有 temp 内的旧封面临时文件应被真实清理覆盖（证明扫描根落在私有 temp）');
      // 扫描根本身也钉住：生产按 `Directory.systemTemp` 解析的旧封面根必须落在
      // 私有 temp 内，且真实共享 temp 下的同名根**不得**进入本次扫描范围。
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
      // 冻结已释放、服务仍可用：新结构写可以正常进行。
      await service.createFolder('重置后新夹');
      expect(service.hasFolder('重置后新夹'), isTrue);
    });

    test('冻结窗口内发起的新建夹不会插进清理中间', () async {
      String? sentinelAtCreate;

      // `clearAppdata()` 的 `_frozen = true` 在第一个 await 之前同步生效，所以
      // 紧接着发起结构写时它必然已冻结；它会挂在解冻 completer 上等整个重置结束。
      final reset = clearAppdata();
      final created = service.createFolder('窗口新夹').then((name) {
        // 进入这次结构写时，设置重置回调（重置的最后一步）必须已经跑完。
        sentinelAtCreate = diskSlot(sentinelSlot);
        return name;
      });

      await reset;
      final name = await created;

      expect(name, '窗口新夹');
      expect(sentinelAtCreate, isNot(sentinel),
          reason: '结构写只能在整个重置（含设置重置回调）结束之后继续；'
              '若被插到清理中间，此刻设置探针还是旧值');
      // 结果自洽：清理确实先发生，新夹是清理之后唯一存在的夹，且**有绑定**。
      // 任何"legacy 已清、上下文未清"的半途插入都会让这条绑定被 unbind 掉。
      expect(manager.legacyFolderNamesAt(0), <String>['窗口新夹'],
          reason: '新夹表必须晚于 legacy 清空创建，否则会被一起清掉');
      expect(manager.visibleFolderNames, <String>['窗口新夹']);
      expect(service.allFolders.map((f) => f.folderName), <String>['窗口新夹'],
          reason: '新夹必须带着绑定活下来；半途插入会被随后的 unbind 清掉');
      expect(service.hasFolder('窗口新夹'), isTrue);
      expect(
          service.groups.map((g) => g.groupId), [localFavoriteDefaultGroupId]);
      expect(service.isRestricted, isFalse, reason: '不得留下半绑定/受限态');
      expect(service.pendingOperationIds, isEmpty,
          reason: '重置窗口后的结构写必须干净收尾，不留 pending');
      expect(diskSlot(sentinelSlot), isNot(sentinel), reason: '设置仍然被重置');
    });

    test('重置只动当前打开的根，不动 dormant 根', () async {
      // 造一个"休眠根"的 legacy 库：它不是当前上下文，但物理上存在且有夹。
      final dormant =
          await Directory(p.join(workspace.path, 'dormant-${serial++}'))
              .create(recursive: true);
      final dormantDb = sqlite3.open(p.join(dormant.path, 'local_favorite.db'));
      dormantDb.execute(
        'CREATE TABLE "休眠夹"(target TEXT, name TEXT, author TEXT, '
        'type INTEGER, tags TEXT, cover_path TEXT, time TEXT, '
        'display_order INTEGER, PRIMARY KEY(target, type))',
      );
      dormantDb.execute(
        "INSERT INTO \"休眠夹\" VALUES('d1','休眠作品','A',2,'','','t',0)",
      );
      dormantDb.dispose();

      await clearAppdata();

      // 当前打开的根被清空。
      expect(manager.visibleFolderNames, isEmpty);
      // 休眠根的物理表与行**原样保留**：重置只按本次实际打开的根清理。
      final reopen = sqlite3.open(p.join(dormant.path, 'local_favorite.db'));
      final tables = reopen
          .select("SELECT name FROM sqlite_master WHERE type='table'")
          .map((row) => row['name'] as String)
          .toList();
      expect(tables, contains('休眠夹'));
      expect(reopen.select('SELECT * FROM "休眠夹"'), hasLength(1));
      reopen.dispose();
    });
  });
}
