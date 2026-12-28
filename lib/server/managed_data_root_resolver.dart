import 'dart:io';

import '../foundation/local_data_source.dart';
import '../foundation/local_favorite_group_models.dart';
import '../foundation/local_favorite_group_service.dart';
import '../foundation/local_favorites.dart';
import '../foundation/history.dart';
import 'server_config.dart';

String resolveManagedDataRoot(PicaKeepServerConfig config) {
  final configuredRoot = config.managedDataRoot.trim();
  if (configuredRoot.isNotEmpty) {
    return Directory(configuredRoot).absolute.path;
  }

  final downloadRoot = config.currentDownloadRoot.trim();
  if (downloadRoot.isNotEmpty) {
    final downloadDirectory = Directory(downloadRoot).absolute;
    if (_looksLikeDownloadDbRoot(downloadDirectory)) {
      final parent = downloadDirectory.parent.path;
      if (parent.isNotEmpty) {
        return parent;
      }
    }
  }

  for (final rawRoot in config.allLibraryRoots) {
    final candidate = rawRoot.trim();
    if (candidate.isEmpty) {
      continue;
    }
    final directory = Directory(candidate).absolute;
    if (_looksLikeDownloadDbRoot(directory)) {
      final parent = directory.parent.path;
      if (parent.isNotEmpty) {
        return parent;
      }
    }
    final nestedDownload = Directory(
      '${directory.path}${Platform.pathSeparator}download',
    );
    if (_looksLikeDownloadDbRoot(nestedDownload)) {
      return directory.path;
    }
  }

  return '';
}

/// 配置解析出的受管根是否**已经**是 runtime 的当前 override。
///
/// 只读判断：不改指针、不拿租约、不碰句柄。runtime 用它区分"同根刷新"与
/// "真正的切根"，从而决定落盘能不能先于根租约（同根刷新不存在切根窗口，
/// 切根则必须等候选上下文就绪后才写）。
bool isManagedDataRootApplied(PicaKeepServerConfig config) {
  return (getManagedDataRootOverride() ?? '') == resolveManagedDataRoot(config);
}

/// 服务端配置是否**明确声明**了一个受管根。
///
/// `resolveManagedDataRoot` 返回空串时表示"这份配置没有意见"（文件缺失、字段
/// 为空、下载根里也没有 `download.db`）。这种配置**不能**用来清掉 GUI 侧已有的
/// override：那会把用户的收藏根悄悄挪回默认目录，而配置里其实什么都没说。
///
/// 因此：
/// - runtime 的热刷新只在"声明了根且与当前不同"时才走切根租约；
/// - [applyManagedDataRootForServerConfig] 在"空声明 + 已有 override"时按无变化
///   处理（只保存、不动指针），见该函数内的 M1 分支；
/// - 只有"空声明 + 当前没有 override"（真正的 headless 冷启动）才把指针置空，
///   与历史行为一致。
bool declaresManagedDataRoot(PicaKeepServerConfig config) {
  return resolveManagedDataRoot(config).isNotEmpty;
}

/// [applyManagedDataRootForServerConfig] 的处理结果。
///
/// 三种结果必须分开，因为它们对调用方的后续动作要求不同：
/// - [reopened]：租约已经重开过 sidecar 与 legacy 句柄，调用方**不得**再 init；
/// - [unchanged]：根没变（或这份配置根本没声明根），任何句柄与代际都没动
///   （保存可能发生，但不影响上下文）；
/// - [coldApplied]：没有任何打开的收藏上下文，只应用了 runtime 指针。
///
/// 此前这里用 `bool`：`false` 同时表示"冷启动只设指针"和"同根什么都不用做"，
/// 调用方无法区分，只能一律补一次 `init()` —— 那会让真正的同配置重复 reload
/// 也重开两库、重跑迁移与封面属主同步，`storageGeneration` 每次 +1。
enum ManagedDataRootApplyOutcome {
  /// 根租约已经完成 manager 的重开（调用方不要再 init）。
  reopened,

  /// 根没变、或配置未声明受管根：没有冻结、没有重开句柄、没有改指针。
  unchanged,

  /// 没有任何打开的收藏上下文（headless/冷启动首次应用）：只应用了指针。
  coldApplied,
}

/// 把服务端配置解析出的受管根应用到 runtime。
///
/// ## 为什么不能只 `setManagedDataRootOverride`
///
/// 服务端配置是**第二个**能改受管根的入口（第一个是设置页/导入的 settings[75]）。
/// 直接改全局指针会让"收藏分组还没 settle 的 journal"落在旧根上：sidecar 与
/// legacy 两库都还是旧根的句柄，而 ambient 根已经指向新目录，之后的恢复会去新根
/// 找 journal，旧 journal 就永远补不上。
///
/// 因此有打开的收藏上下文时，这里必须走组服务的根租约：冻结结构写 → settle/恢复
/// pending → 冲突直接抛（服务端此时**尚未**改任何指针、也**尚未**写盘）→ 应用新
/// override 并重开 sidecar 与 legacy 句柄 → 在租约内保存 → 解冻。
///
/// 没有任何打开的收藏上下文时，指针赋值就是全部工作：与 `Appdata.readSettings`
/// 的冷读同一语义（此时不存在 pending 操作，也没有句柄会被打断），不能为了
/// "切根"在 headless 启动路径上顺手把 sidecar 打开。
///
/// [persistConfiguration] 的调用时机分四种：
/// - **空声明**（解析结果为空且当前已有 override）：只保存，不动 override、不拿租约
///   （见下方 M1 分支）；
/// - 冷启动：先应用指针、再保存；保存失败则把指针还原（两边都回到旧值）；
/// - 同根：仍然要在**恢复冲突检查之后**保存（见 [_persistAfterPendingSettled]），
///   不能因为"根没变"就无条件先写；
/// - 真正切根：由租约在候选上下文就绪后调用，失败整体回滚且不写。
Future<ManagedDataRootApplyOutcome> applyManagedDataRootForServerConfig(
  PicaKeepServerConfig config, {
  Future<void> Function()? persistConfiguration,
}) async {
  final nextOverride = resolveManagedDataRoot(config);
  final manager = LocalFavoritesManager();
  final service = LocalFavoriteGroupService.instance;

  if (nextOverride.isEmpty && getManagedDataRootOverride() != null) {
    // M1（80b9 独立复审）：解析结果为空 == 这份配置**没有意见**（文件缺失、
    // `managedDataRoot` 为空、下载根与自定义库里也没有可推导的 `download.db`）。
    // 这种配置**不能**用来清掉 GUI 侧已经生效的 override —— 否则启动/刷新一次
    // 服务就会把用户的收藏根悄悄挪回默认目录，而配置里其实什么都没说。
    //
    // 语义按"同根无变化"处理，因此：
    // - 保留当前 override，不调 `setManagedDataRootOverride`；
    // - 不拿切根租约、不重开 sidecar/legacy 句柄、不推进 `storageGeneration`；
    // - 若调用方传了 `persistConfiguration`，仍然把这份配置原样保存下去（它是
    //   runtime 的权威落盘点，跳过保存会让别处的改动丢失），但**直接保存**：
    //   这次写入没有对受管根做任何声明，不存在"保存后才发现恢复冲突"的分裂，
    //   为它冻结整个收藏上下文没有收益、只有代价。
    // - 保存失败照常向上抛（不吞），与其它分支一致。
    await persistConfiguration?.call();
    return ManagedDataRootApplyOutcome.unchanged;
  }

  if (!service.isReady && !manager.hasOpenHandles) {
    // 冷启动没有任何句柄与 pending，因此不存在"先写盘、后才发现恢复冲突"的窗口。
    // 这里仍然把**盘**当提交点：先应用指针，再写盘；写盘失败就把指针还原，
    // 于是"失败"对调用方与下一轮冷读都是同一个事实（旧配置、旧根）。
    // 反过来先写盘会让失败留下"盘上新、运行时旧"的半状态，下次启动才突然跳根。
    final previousOverride = getManagedDataRootOverride();
    setManagedDataRootOverride(nextOverride);
    try {
      await persistConfiguration?.call();
    } catch (_) {
      setManagedDataRootOverride(previousOverride);
      rethrow;
    }
    return ManagedDataRootApplyOutcome.coldApplied;
  }

  if (isManagedDataRootApplied(config)) {
    // 根没变：不改指针、不重开句柄。但"保存"本身仍必须排在上一次结构写之后 ——
    // 否则恢复冲突时磁盘会先落到新配置上（split brain 的来源之一）。
    if (persistConfiguration != null) {
      if (service.isReady && manager.isStorageReady) {
        await _persistAfterPendingSettled(service, persistConfiguration);
      } else {
        // 没有**就绪**的 legacy 句柄：`beginManagedDataRootSwitch` 在这种情况下会
        // 先 `manager.init()`（那正是重开两库），而这里只想要一次保存。没有就绪
        // 句柄也就没有可 settle 的结构写，直接保存即可。
        await persistConfiguration();
      }
    }
    return ManagedDataRootApplyOutcome.unchanged;
  }

  await service.requestManagedDataRootSwitch(
    // 服务端配置**不是** settings[75]：这里不改数据源档位。
    // `null` 在租约里的语义就是"档位不变"。
    nextMode: null,
    // 服务端配置是真正在改受管根：显式声明"这次就是要替换 override"
    // （`null` 在这里表示**清除** override，不是"没变化"）。
    updateOverride: true,
    nextOverridePath: nextOverride,
    // 实际 caller 的保存也在租约内：pending/候选失败时不先写新配置。
    persistConfiguration: persistConfiguration ?? () async {},
  );
  return ManagedDataRootApplyOutcome.reopened;
}

/// 在"已 settle、无恢复冲突"的冻结窗口里保存配置，然后只解冻。
///
/// 复用 `beginManagedDataRootSwitch` 的前置条件（冻结 → `settleQueue` →
/// `_settlePendingForSwitch`），但**不** `commit`：这里没有任何指针变化，
/// 所以不能走 `_finishRootSwitch`（那会 `manager.init()` 重开两库并推进代际）。
/// `abort()` 只解冻、不改指针，正好等价于"检查通过后什么都不做"。
///
/// 副作用只有一个，且与切根时完全相同：`_settlePendingForSwitch` 会**恢复**可恢复的
/// pending journal（幂等），并拒绝恢复不掉的冲突。这正是我们要的语义 —— 保存配置
/// 之前必须确认"旧根上没有未完成的收藏夹操作"，否则会出现"配置文件已指向新值、
/// 旧根还有半截操作"的分裂。
///
/// 前置条件由调用方保证：[LocalFavoritesManager.isStorageReady] 为 true（否则
/// `beginManagedDataRootSwitch` 会先 `manager.init()` 重开两库，与本函数的"只保存"
/// 意图相反）。
///
/// 冲突时 `beginManagedDataRootSwitch` 自己会解冻并抛出，`persist` 一次都不会被
/// 调用 —— 这正是"恢复冲突时磁盘配置不先写"的合同。
Future<void> _persistAfterPendingSettled(
  LocalFavoriteGroupService service,
  Future<void> Function() persist,
) async {
  // 并发刷新（后台扫描/回收站/设置页可能同时触发）会抢同一个租约：被忙拒绝时
  // 等当前租约结束再重试，而不是把一次纯保存变成用户可见的失败。
  // 上限 8 次只为避免"租约源源不断"时无限等待；真正的冲突（pending 恢复不掉）
  // 由 `_settlePendingForSwitch` 抛出，不会走重试分支。
  const maxAttempts = 8;
  Object? lastBusy;
  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    while (service.isRootSwitchFrozen) {
      await service.waitForContextLease();
    }
    LocalFavoriteRootSwitchLease lease;
    try {
      lease = await service.beginManagedDataRootSwitch(
        // 不切档位、不碰 override：全部字段都显式声明"保持不变"。
        nextMode: null,
        nextOverridePath: null,
        updateOverride: false,
      );
    } on LocalFavoriteGroupBusyException catch (error) {
      // 区分两种 Busy：
      // - 别人正拿着租约（`isRootSwitchFrozen` 已同步为 true）：等它结束再排队；
      // - 旧根上还有恢复不掉的 pending：这是**真冲突**，重试只会再失败 8 次，
      //   必须立刻抛给调用方（且 persist 一次都还没执行）。
      if (service.pendingOperationIds.isNotEmpty) rethrow;
      lastBusy = error;
      continue;
    }
    try {
      await persist();
    } finally {
      lease.abort();
    }
    return;
  }
  // 走到这里说明连续 8 次都被别人抢先拿到租约：如实向上报，不要静默"保存成功"。
  Error.throwWithStackTrace(
    lastBusy ?? const LocalFavoriteGroupBusyException('收藏数据源正在切换，请稍后重试'),
    StackTrace.current,
  );
}

Future<void> reloadManagedDataStoresForServerConfig(
  PicaKeepServerConfig config, {
  Future<void> Function()? persistConfiguration,
}) async {
  final outcome = await applyManagedDataRootForServerConfig(config,
      persistConfiguration: persistConfiguration);
  // `reopened` 之外的两种结果都不保证句柄已经就绪：
  // - `unchanged`：`ensureReady()` 在已就绪时只等一次上下文租约，不会重开两库，
  //   因此"同一份配置重复 reload"的 storageGeneration 必须保持不变；
  // - `coldApplied`：没有存活上下文时补一次就绪（不能再用会无条件重开句柄的
  //   `init()`，那会让热路径每 reload 一次就重跑迁移与封面属主同步）。
  if (outcome != ManagedDataRootApplyOutcome.reopened) {
    await LocalFavoritesManager().ensureReady();
  }
  await HistoryManager().init();
}

bool _looksLikeDownloadDbRoot(Directory directory) {
  return File(
    '${directory.path}${Platform.pathSeparator}download.db',
  ).existsSync();
}
