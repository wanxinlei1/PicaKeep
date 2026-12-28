// ignore_for_file: no_leading_underscores_for_local_identifiers

part of 'settings_page.dart';

void _showSettingMessage(BuildContext context, String message) {
  if (_suppressNextManagedDataSourceBusyMessage) {
    _suppressNextManagedDataSourceBusyMessage = false;
    return;
  }
  LogManager.addLog(LogLevel.info, 'SettingsMessage', message);

  if (Scaffold.maybeOf(context) == null) {
    return;
  }

  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) {
    return;
  }

  try {
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 2),
      ),
    );
  } catch (e, s) {
    LogManager.addLog(
      LogLevel.warning,
      'SettingsMessage',
      'Failed to show snack bar for "$message": $e\n$s',
    );
  }
}

OverlayEntry? _managedDataModeHintEntry;
Timer? _managedDataModeHintTimer;
bool _suppressNextManagedDataSourceBusyMessage = false;

/// 082 P0：空间不足 / 未知时的统一提示。
///
/// 只提示，**不拒绝迁移**：rename 不需要空间，禁令只作用在「rename 失败后复制」
/// 这条回退路径上（真正的闸门在 `migrateDownloadEntries` 入口）。
const String _downloadMigrationSpaceHint = '剩余空间不足，本次迁移不会使用「复制」兜底：'
    'rename 失败的条目会报错并保留源文件。';

void _showManagedDataModeHint(BuildContext context, String message) {
  print('[PicaKeep][ManagedDataSourceMode] show hint: $message');
  final contexts = <BuildContext>[
    context,
    if (App.globalContext != null) App.globalContext!,
  ];
  OverlayState? overlay;
  for (final candidate in contexts) {
    overlay = Overlay.maybeOf(candidate, rootOverlay: true);
    if (overlay != null) {
      break;
    }
  }
  if (overlay == null) {
    LogManager.addLog(
      LogLevel.warning,
      'ManagedDataSourceMode',
      'Failed to show hint because no Overlay was found: $message',
    );
    return;
  }

  _managedDataModeHintTimer?.cancel();
  _managedDataModeHintEntry?.remove();

  final theme = Theme.of(context);
  _managedDataModeHintEntry = OverlayEntry(
    builder: (overlayContext) {
      final media =
          MediaQuery.maybeOf(overlayContext) ?? MediaQuery.of(context);
      final bottom = media.viewPadding.bottom + 16;
      return Positioned(
        left: 12,
        right: 12,
        bottom: bottom,
        child: IgnorePointer(
          child: Material(
            color: Colors.transparent,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.colorScheme.inverseSurface,
                borderRadius: BorderRadius.circular(4),
                boxShadow: const [
                  BoxShadow(
                    blurRadius: 10,
                    color: Color(0x33000000),
                    offset: Offset(0, 4),
                  ),
                ],
              ),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                child: Text(
                  message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onInverseSurface,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
  overlay.insert(_managedDataModeHintEntry!);
  _managedDataModeHintTimer = Timer(const Duration(seconds: 5), () {
    _managedDataModeHintEntry?.remove();
    _managedDataModeHintEntry = null;
  });
}

void _notifyManagedDataViews() {
  try {
    App.notifyLocalDataChanged();
  } catch (e, s) {
    LogManager.addLog(
      LogLevel.error,
      'ManagedDataReload',
      'Failed to notify app local data change: $e\n$s',
    );
  }

  try {
    LocalServerRuntime.instance.markResourceStateDirty();
  } catch (e, s) {
    LogManager.addLog(
      LogLevel.error,
      'ManagedDataReload',
      'Failed to notify local server runtime resource change: $e\n$s',
    );
  }

  try {
    StateController.findOrNull<SimpleController>(tag: 'image_favorites_page')
        ?.update();
  } catch (e, s) {
    LogManager.addLog(
      LogLevel.error,
      'ManagedDataReload',
      'Failed to update image favorites page: $e\n$s',
    );
  }
}

/// 一次"周边数据重载"的逐段结果。
///
/// 为什么不是 `bool`：用户需要知道**哪一段**没成功。历史库重开失败与封面属主
/// 扫描失败对用户的意义完全不同，一句"周边重载失败"既不能指导重试，也会把
/// "只有封面没刷新"夸大成"整个切换失败"。
class _ManagedDataReloadReport {
  _ManagedDataReloadReport({required this.rescanLocalComics});

  final bool rescanLocalComics;

  /// 重扫返回的条目数；未重扫或该段失败时为 null。
  int? scanCount;

  /// 失败段的中文名，按执行顺序排列（用户可见）。
  final List<String> failedSteps = <String>[];

  bool get isComplete => failedSteps.isEmpty;

  String get failedSummary => failedSteps.join('、');
}

/// 重扫/重开"收藏之外"的受管数据（历史、下载、本地库、封面属主）。
///
/// **失败语义（06 §5.3 修订）**：逐段执行、逐段收集，任何一段失败都记入
/// [report.failedSteps]，**不中断后面几段**，也**不向上抛**。原因：
/// - 收藏上下文已由根租约提交，不能因为周边重载失败就回滚（回滚只会制造
///   "盘上新档位、内存旧档位"的第二重分裂）；
/// - 但也不能像旧实现那样在最外层 catch 住只剩一句"失败"：历史/下载/本地库/
///   封面是四条独立链路，必须让调用方把**具体哪条**没成功显示给用户。
///
/// 唯一的"整体失败"是调用方自己加的 `timeout`（见档位切换入口）：那属于未知
/// 状态，由调用方按超时提示处理。
Future<_ManagedDataReloadReport> _reloadManagedDataManagers({
  bool rescanLocalComics = false,
  bool favoritesAlreadyReopened = false,
}) async {
  final report = _ManagedDataReloadReport(rescanLocalComics: rescanLocalComics);
  LogManager.addLog(
    LogLevel.info,
    'ManagedDataReload',
    'start rescan=$rescanLocalComics',
  );

  Future<void> step(String label, Future<void> Function() action) async {
    try {
      await action();
    } catch (e, s) {
      report.failedSteps.add(label);
      LogManager.addLog(
        LogLevel.error,
        'ManagedDataReload',
        '$label failed: $e\n$s',
      );
    }
  }

  await step('本地缓存索引', () async {
    refreshLocalDataCaches();
  });

  // 43 号续：顺手清掉本地库的"无封面"标记。
  //
  // `noCoverSentinel` 是一次性判定：一旦落下，封面解析会**直接短路、永不再试**
  //（`local_library.dart:992` / `:1249`）。而"数据管理-刷新本地漫画"正是用户
  // 表达"我改动了磁盘上的东西，请重新看一遍"的入口 —— 内容归位、手动补封面
  // 都属于这一类。不清的话，归位后封面文件明明在包里、列表却永远是占位图标。
  //
  // `_LocalLibrarySourceCache.clearNoCoverSentinels` 本来就是为这件事写的
  //（注释原文："用于用户主动刷新/重扫——可能手动添加了封面文件"），
  // 但此前**全项目没有任何调用方**，是死代码。
  await step('本地封面标记', () async {
    await LocalLibraryManager().clearAllNoCoverSentinels();
  });

  await step('本地设置', () async {
    LogManager.addLog(
        LogLevel.info, 'ManagedDataReload', 'appdata.readData:start');
    await appdata.readData().timeout(const Duration(seconds: 5));
    LogManager.addLog(
        LogLevel.info, 'ManagedDataReload', 'appdata.readData:ok');
  });

  await step('历史记录', () async {
    LogManager.addLog(
      LogLevel.info,
      'ManagedDataReload',
      'HistoryManager.init:start',
    );
    await HistoryManager().init().timeout(const Duration(seconds: 10));
    LogManager.addLog(
        LogLevel.info, 'ManagedDataReload', 'HistoryManager.init:ok');
  });

  final localLibraryManager = LocalLibraryManager();
  // 下面"本地漫画库"这一段要用它们决定走哪条扫描路径。下载段失败时保留默认值
  // （按"当前下载目录参与"处理），让本地库仍能独立刷新 —— 两段互不连坐。
  var currentDownloadParticipates = true;
  var bypassDirectDownloadManager = false;

  await step('下载记录', () async {
    LogManager.addLog(
      LogLevel.info,
      'ManagedDataReload',
      'prepare current download access:start',
    );
    final mode = normalizeManagedDataSourceMode(
      appdata.settings[managedDataSourceModeSettingIndex],
    );
    currentDownloadParticipates = mode != managedDataSourceModeOriginalOnly;
    if (!currentDownloadParticipates) {
      DownloadManager().dispose();
      LogManager.addLog(
        LogLevel.info,
        'ManagedDataReload',
        'prepare current download access:skip DownloadManager because mode=original_only',
      );
      return;
    }
    bypassDirectDownloadManager = await localLibraryManager
        .shouldBypassDirectDownloadManagerForCurrentDownloads();
    if (bypassDirectDownloadManager) {
      DownloadManager().dispose();
      LogManager.addLog(
        LogLevel.info,
        'ManagedDataReload',
        'prepare current download access:skip DownloadManager for privileged fallback',
      );
      return;
    }
    await DownloadManager().init().timeout(const Duration(seconds: 10));
    LogManager.addLog(
      LogLevel.info,
      'ManagedDataReload',
      'prepare current download access:DownloadManager.init:ok',
    );
  });

  await step('本地漫画库', () async {
    if (rescanLocalComics) {
      final privilegedManagedHandling = await localLibraryManager
          .shouldUsePrivilegedManagedDownloadHandling();
      if (currentDownloadParticipates && bypassDirectDownloadManager) {
        LogManager.addLog(
          LogLevel.info,
          'ManagedDataReload',
          'LocalLibraryManager.refresh:start (privileged fallback rescan)',
        );
        await localLibraryManager.refresh();
        report.scanCount = await localLibraryManager
            .refreshCurrentDownloadsWithShizukuFallback();
        LogManager.addLog(
          LogLevel.info,
          'ManagedDataReload',
          'LocalLibraryManager.refresh:ok count=${report.scanCount} '
              '(privileged fallback)',
        );
      } else if (privilegedManagedHandling) {
        LogManager.addLog(
          LogLevel.info,
          'ManagedDataReload',
          'LocalLibraryManager.refresh:start (managed privileged refresh)',
        );
        await localLibraryManager.refresh();
        report.scanCount =
            (await localLibraryManager.getManagedDownloads()).length;
        LogManager.addLog(
          LogLevel.info,
          'ManagedDataReload',
          'LocalLibraryManager.refresh:ok count=${report.scanCount} '
              '(managed privileged refresh)',
        );
      } else {
        LogManager.addLog(
          LogLevel.info,
          'ManagedDataReload',
          'LocalLibraryManager.rescan:start',
        );
        report.scanCount = await localLibraryManager.rescan();
        LogManager.addLog(
          LogLevel.info,
          'ManagedDataReload',
          'LocalLibraryManager.rescan:ok count=${report.scanCount}',
        );
      }
    } else {
      LogManager.addLog(
        LogLevel.info,
        'ManagedDataReload',
        'LocalLibraryManager.refresh:start',
      );
      await localLibraryManager.refresh();
      LogManager.addLog(
        LogLevel.info,
        'ManagedDataReload',
        'LocalLibraryManager.refresh:ok',
      );
    }
  });

  if (favoritesAlreadyReopened) {
    // 根/模式切换已经由组服务的租约完成：`_finishRootSwitch` 内部执行了
    // `manager.init()` + sidecar 重开，并且是在**同一冻结窗口**里做的。
    // 这里再 init 一次只会把刚打开的句柄关掉再开一遍（storageGeneration 抖动、
    // 封面属主重扫），不会带来任何新状态。
    LogManager.addLog(
      LogLevel.info,
      'ManagedDataReload',
      'LocalFavoritesManager.init:skip (root switch lease already reopened)',
    );
  } else {
    await step('收藏夹', () async {
      LogManager.addLog(
        LogLevel.info,
        'ManagedDataReload',
        'LocalFavoritesManager.init:start',
      );
      await LocalFavoritesManager().init().timeout(const Duration(seconds: 15));
      LogManager.addLog(
        LogLevel.info,
        'ManagedDataReload',
        'LocalFavoritesManager.init:ok',
      );
    });
  }

  // UI 通知本身不参与成败：`_notifyManagedDataViews` 内部逐步 catch 并记日志，
  // 刷不刷新得动界面不该让"数据是否重载成功"变成失败。
  _notifyManagedDataViews();

  // 本地权限/根目录恢复后，重试失败的封面属主扫描；缺权限时恢复函数
  // 保持屏障关闭，不能把暂时不可读解释为空。
  await step('封面关联', () async {
    await retryCoverLifecycleAfterSourceRecovery();
  });
  LogManager.addLog(
    LogLevel.info,
    'ManagedDataReload',
    report.isComplete
        ? 'notifyViews:ok'
        : 'notifyViews:ok failed=${report.failedSummary}',
  );
  return report;
}

Future<void> _refreshLocalComics(BuildContext context) async {
  _showSettingMessage(context, '正在刷新本地漫画'.tl);
  // 不再只弹"已刷新"：重载是分段的，历史/下载/本地库/封面任何一段没成功都要
  // 让用户看见（以前这些失败会一路抛到上层，用户只得到一句无信息的失败）。
  final report = await _reloadManagedDataManagers();
  if (context.mounted) {
    _showSettingMessage(
      context,
      report.isComplete ? '已刷新本地漫画'.tl : '已刷新，但${report.failedSummary}未完成'.tl,
    );
  }
}

/// 切换受管数据源档位（settings[75]）。
///
/// ## 顺序是硬约束（06 §5.3）
///
/// **先**由组服务拿根租约：冻结新结构操作 → 等已 prepare 的操作 settle/恢复 →
/// 冲突就直接抛（此刻一个字节配置都没写）→ 才在租约内持久化 settings[75] →
/// 服务应用新 runtime 并重开 sidecar → 解冻。
///
/// 改动前这里是"先改 live 数组 + 先 `setManagedDataSourceMode` + 先落盘，最后才
/// 重开 manager"：旧根上未完成的收藏夹操作会在配置已经变成新值之后才被发现，
/// 于是"设置里显示新档位、磁盘上还是旧库"这种分裂状态无法自愈。现在旧实现那条
/// 前置写入被整段删除，配置只能由 `persistConfiguration` 在 settle 之后提交。
Future<void> _changeManagedDataSourceMode(
  BuildContext context,
  String value,
) async {
  final nextValue = normalizeManagedDataSourceMode(value);
  final previousValue = normalizeManagedDataSourceMode(
    appdata.settings[managedDataSourceModeSettingIndex],
  );
  LogManager.addLog(
    LogLevel.info,
    'ManagedDataSourceMode',
    'switch request $previousValue -> $nextValue',
  );
  if (nextValue == previousValue) {
    return;
  }
  _showSettingMessage(context, '正在切换数据库路径'.tl);
  try {
    // 这里**不加**人为超时：`requestManagedDataRootSwitch` 的等待时间由真实
    // settle 决定（可能是一整夹复制的时长）。给它套 `timeout` 只会在配置已经
    // 写下去之后回头报"失败"，用户重试就变成第二次切换 —— 那才是真正的分裂。
    await LocalFavoriteGroupService.instance.requestManagedDataRootSwitch(
      nextMode: nextValue,
      // 设置页只切档位，**不**碰受管根：显式声明"不改 override"，
      // 这样既不会把用户的数据源清掉，也不依赖调用方回读当前值。
      updateOverride: false,
      nextOverridePath: null,
      // 纯持久化：只提交 settings[75] 这一个槽。这里**不得**再请求一次根
      // 切换、也不得调用同步 setter —— 那会在租约内自我死锁/触发忙拒绝。
      // 锁顺序固定为"根租约 → 设置提交"，与导入侧一致。
      persistConfiguration: () => appdata.settingsCommit.commitPatch(
        {managedDataSourceModeSettingIndex: nextValue},
        reason: 'managedDataRootSwitch',
      ),
    );
  } on LocalFavoriteGroupBusyException catch (e, s) {
    // 冲突：旧根上还有未完成的收藏夹操作。**配置未写**，盘面仍是旧档位。
    LogManager.addLog(
      LogLevel.warning,
      'ManagedDataSourceMode',
      'switch rejected $previousValue -> $nextValue: ${e.code} ${e.message}\n$s',
    );
    if (context.mounted) {
      _showSettingMessage(context, '有未完成的收藏夹操作，请稍后重试'.tl);
    }
    return;
  } on SettingsCommitException catch (e, s) {
    // 持久化失败：协调器已把本次槽回滚（除非 recoveryRequired）。
    // 只有回滚确认成功时才能说"设置未保存"；恢复未完成的要如实提示。
    LogManager.addLog(
      LogLevel.error,
      'ManagedDataSourceMode',
      'switch persist failed $previousValue -> $nextValue '
          'recoveryRequired=${e.recoveryRequired}: $e\n$s',
    );
    if (context.mounted) {
      _showSettingMessage(
        context,
        (e.recoveryRequired ? '设置写入失败且回滚未完成，请重试恢复' : '切换失败，设置未保存').tl,
      );
    }
    return;
  } catch (e, s) {
    LogManager.addLog(
      LogLevel.error,
      'ManagedDataSourceMode',
      'Failed to switch managed data source mode from $previousValue to $nextValue: $e\n$s',
    );
    if (context.mounted) {
      // 不承诺"已恢复原设置"：配置可能已经落盘成功而 runtime 应用失败，
      // 那种情况只有重启/再次切换才能自愈，谎报恢复会让用户以为盘面没变。
      _showSettingMessage(context, '切换失败，请重试'.tl);
    }
    return;
  }

  // 收藏侧已由租约重开：这里只重扫其它受管数据（历史/下载/本地库/封面属主），
  // 不再把刚打开的收藏句柄关掉重开。
  //
  // 这里的失败**不能**回滚已确定的收藏切换：mode/override 与收藏句柄已经由租约
  // 提交，回滚只会制造"盘上是新档位、内存是旧档位"的第二重分裂。但也不能像以前
  // 那样只写日志再弹"已切换"——用户看到的必须与真实状态一致。
  //
  // 两层信息都要保留：`report.failedSteps` 说明**哪几段**没成功（用户能据此重试
  // 具体功能），`timeout`/未捕获异常说明"连分段结果都拿不到"（未知状态）。
  _ManagedDataReloadReport? report;
  Object? reloadError;
  try {
    report = await _reloadManagedDataManagers(favoritesAlreadyReopened: true)
        .timeout(const Duration(seconds: 20));
  } catch (e, s) {
    reloadError = e;
    LogManager.addLog(
      LogLevel.error,
      'ManagedDataSourceMode',
      'switch applied but surroundings reload did not finish '
          '$previousValue -> $nextValue: $e\n$s',
    );
  }
  if (report == null) {
    LogManager.addLog(
      LogLevel.warning,
      'ManagedDataSourceMode',
      'switch partially applied (favorites switched, surroundings reload unknown) '
          '$previousValue -> $nextValue: ${reloadError?.runtimeType}',
    );
  } else if (!report.isComplete) {
    LogManager.addLog(
      LogLevel.warning,
      'ManagedDataSourceMode',
      'switch partially applied (favorites switched, failed=${report.failedSummary}) '
          '$previousValue -> $nextValue',
    );
  } else {
    LogManager.addLog(
      LogLevel.info,
      'ManagedDataSourceMode',
      'switch success $previousValue -> $nextValue',
    );
  }
  if (context.mounted) {
    // 提示必须与真实状态一致，且**指明失败段**：
    // - 全部成功：旧文案不变（有既有 UI/文档引用）；
    // - 部分段失败：说出段名，用户知道要重试的是历史/下载/本地库/封面中的哪一个；
    // - 超时/未知：不谎称"周边已重载"，也不谎称"设置未保存"（配置已提交）。
    //
    // 用显式 if/else 而不是 `switch` + when 守卫：可空局部变量在守卫里的类型提升
    // 依赖分析器版本，这里不能冒险；分支本身也只有三种。
    final String message;
    if (report == null) {
      message = '收藏已切换，但周边数据未能全部重载，请稍后重试'.tl;
    } else if (report.isComplete) {
      message = '已切换数据库路径'.tl;
    } else {
      message = '收藏已切换，${report.failedSummary}未能重载'.tl;
    }
    _showSettingMessage(context, message);
  }
}

Future<void> _rescanLocalComics(BuildContext context) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('重新扫描'.tl),
      content: Text('将按当前设置重新扫描本应用下载目录、原应用下载目录与自定义本地漫画路径。'.tl),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text('取消'.tl),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text('确定'.tl),
        ),
      ],
    ),
  );
  if (!context.mounted || confirmed != true) {
    return;
  }
  await _runRescanLocalComics(context);
}

Future<void> _runRescanLocalComics(BuildContext context) async {
  _showSettingMessage(context, '正在扫描...'.tl);
  final report = await _reloadManagedDataManagers(rescanLocalComics: true);
  if (!context.mounted) {
    return;
  }
  if (!report.isComplete) {
    // 扫描段失败时不能说"当前共 N 个"：那会把上一次的结果冒充成本次扫描结果。
    // 其余段（历史/下载/封面）失败也不影响本句的主语（扫描），但一并列出。
    _showSettingMessage(
      context,
      report.rescanLocalComics && report.scanCount == null
          ? '扫描未完成：${report.failedSummary}'.tl
          : '扫描已完成，但${report.failedSummary}未完成'.tl,
    );
    return;
  }
  _showSettingMessage(
    context,
    '扫描完成，当前共 ${report.scanCount ?? 0} 个本地项目'.tl,
  );
}

class _AndroidShizukuStatus {
  const _AndroidShizukuStatus({
    required this.installed,
    required this.running,
    required this.permissionGranted,
  });

  final bool installed;
  final bool running;
  final bool permissionGranted;
}

/// 安卓共享存储权限模式。
///
/// - [legacy]：Android 10 及以下，依赖 `READ/WRITE_EXTERNAL_STORAGE` +
///   `requestLegacyExternalStorage`；
/// - [manageAllFiles]：Android 11+，依赖 `MANAGE_EXTERNAL_STORAGE`；
/// - [unavailable]：无法确认（channel 异常/字段缺失），一律按 blocked 处理。
enum AndroidStorageAccessMode { legacy, manageAllFiles, unavailable }

/// 原生 `getStorageAccessStatus` 的 Dart 侧快照。
///
/// `granted` 与 `isLegacy` 是**两个独立维度**：API 29 上可能权限已授予但系统
/// 没启用 legacy（`granted=true, isLegacy=false`），此时裸路径仍会被 scoped
/// storage 拦截，门禁必须 blocked。
class AndroidStorageAccessStatus {
  const AndroidStorageAccessStatus({
    required this.sdkInt,
    required this.mode,
    required this.granted,
    required this.isLegacy,
    required this.canRequest,
    this.externalStorageRoot = kAndroidDefaultSharedStorageRoot,
  });

  final int sdkInt;
  final AndroidStorageAccessMode mode;
  final bool granted;
  final bool isLegacy;
  final bool canRequest;
  final String externalStorageRoot;

  bool get available => mode != AndroidStorageAccessMode.unavailable;

  /// channel 异常/字段缺失时的状态：不可用且不可申请。
  ///
  /// 不能回退成 `legacy + canRequest:true` —— 那会弹一个根本不起作用的系统
  /// 权限框，用户点完还是失败。
  static const AndroidStorageAccessStatus unavailable =
      AndroidStorageAccessStatus(
    sdkInt: 0,
    mode: AndroidStorageAccessMode.unavailable,
    granted: false,
    isLegacy: false,
    canRequest: false,
  );

  factory AndroidStorageAccessStatus.fromChannel(Object? result) {
    if (result is! Map) {
      return unavailable;
    }
    final map = result.cast<Object?, Object?>();
    // 六个字段必须齐全且类型正确；缺任一都视为“无法确认”，绝不能构造出一个
    // 看似合法的 legacy 状态 —— 否则门禁会判成 blockedLegacyNotActive 而不是
    // blockedUnavailable，用户拿到的修复指引是错的。
    final sdkIntValue = map['sdkInt'];
    final grantedValue = map['granted'];
    final isLegacyValue = map['isLegacy'];
    final canRequestValue = map['canRequest'];
    final rootValue = map['externalStorageRoot'];
    if (sdkIntValue is! num ||
        grantedValue is! bool ||
        isLegacyValue is! bool ||
        canRequestValue is! bool ||
        rootValue is! String) {
      return unavailable;
    }
    final mode = switch (map['mode']) {
      'legacy' => AndroidStorageAccessMode.legacy,
      'manageAllFiles' => AndroidStorageAccessMode.manageAllFiles,
      _ => AndroidStorageAccessMode.unavailable,
    };
    if (mode == AndroidStorageAccessMode.unavailable) {
      return unavailable;
    }
    final root = rootValue.trim();
    if (root.isEmpty) {
      return unavailable;
    }
    return AndroidStorageAccessStatus(
      sdkInt: sdkIntValue.toInt(),
      mode: mode,
      granted: grantedValue,
      isLegacy: isLegacyValue,
      canRequest: canRequestValue,
      externalStorageRoot: root,
    );
  }
}

/// 本应用私有数据目录；非 Android 返回 null（避免桌面单测里读未初始化的
/// `App.dataPath`）。
String? _androidAppPrivateRoot() => App.isAndroid ? App.dataPath : null;

class _AndroidStorageAccessController {
  _AndroidStorageAccessController._();

  static final _AndroidStorageAccessController instance =
      _AndroidStorageAccessController._();

  static const MethodChannel _channel =
      MethodChannel('shiki.picakeep/storage_access');

  /// 读取当前共享存储权限状态。
  ///
  /// 非 Android 返回字段完整的“全部可用”状态（桌面不进入 Android 目录
  /// 浏览器，该状态只用于类型完整）；channel 异常返回 [unavailable]。
  Future<AndroidStorageAccessStatus> getStorageAccessStatus() async {
    if (!App.isAndroid) {
      return const AndroidStorageAccessStatus(
        sdkInt: 0,
        mode: AndroidStorageAccessMode.manageAllFiles,
        granted: true,
        isLegacy: true,
        canRequest: false,
      );
    }
    try {
      final result = await _channel.invokeMethod<Object>(
        'getStorageAccessStatus',
      );
      return AndroidStorageAccessStatus.fromChannel(result);
    } catch (_) {
      return AndroidStorageAccessStatus.unavailable;
    }
  }

  /// 申请 Android 10 及以下的 `READ/WRITE_EXTERNAL_STORAGE`。
  Future<({bool granted, bool permanentlyDenied})>
      requestLegacyStoragePermission() async {
    if (!App.isAndroid) {
      return (granted: false, permanentlyDenied: false);
    }
    try {
      final result = await _channel.invokeMethod<Object>(
        'requestLegacyStoragePermission',
      );
      final map = (result as Map?)?.cast<Object?, Object?>();
      return (
        granted: map?['granted'] == true,
        permanentlyDenied: map?['permanentlyDenied'] == true,
      );
    } catch (_) {
      return (granted: false, permanentlyDenied: false);
    }
  }

  /// 打开系统存储权限设置页（pre-R 走应用详情页，R+ 走所有文件访问页）。
  Future<void> openStorageAccessSettings() async {
    if (!App.isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('openStorageAccessSettings');
    } catch (_) {}
  }

  /// 兼容旧调用点；新代码应使用 [getStorageAccessStatus]。
  @Deprecated('use getStorageAccessStatus')
  Future<bool> hasManageAllFilesAccess() async {
    final status = await getStorageAccessStatus();
    return status.available &&
        status.granted &&
        (status.mode == AndroidStorageAccessMode.manageAllFiles ||
            status.isLegacy);
  }

  /// 兼容旧调用点；新代码应使用 [openStorageAccessSettings]。
  @Deprecated('use openStorageAccessSettings')
  Future<void> openManageAllFilesAccessSettings() =>
      openStorageAccessSettings();

  Future<_AndroidShizukuStatus> getShizukuStatus({
    bool forceRefresh = false,
  }) async {
    if (!App.isAndroid) {
      return const _AndroidShizukuStatus(
        installed: false,
        running: false,
        permissionGranted: false,
      );
    }
    try {
      final result = await _channel.invokeMethod<Object>(
        'getShizukuStatus',
        {'forceRefresh': forceRefresh},
      );
      final map = (result as Map?)?.cast<Object?, Object?>() ?? const {};
      return _AndroidShizukuStatus(
        installed: map['installed'] == true,
        running: map['running'] == true,
        permissionGranted: map['permissionGranted'] == true,
      );
    } catch (_) {
      return const _AndroidShizukuStatus(
        installed: false,
        running: false,
        permissionGranted: false,
      );
    }
  }

  Future<bool> isShizukuAvailable() async {
    if (!App.isAndroid) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>('isShizukuAvailable') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> hasShizukuPermission({bool forceRefresh = false}) async {
    if (!App.isAndroid) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>(
            'hasShizukuPermission',
            {'forceRefresh': forceRefresh},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestShizukuPermission() async {
    if (!App.isAndroid) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>('requestShizukuPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> openShizukuApp() async {
    if (!App.isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('openShizukuApp');
    } catch (_) {}
  }

  Future<bool> hasRootAccess({bool forceRefresh = false}) async {
    if (!App.isAndroid) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>(
            'hasRootAccess',
            {'forceRefresh': forceRefresh},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<List<String>> listDirectoriesWithRoot(String path) async {
    if (!App.isAndroid) {
      return const <String>[];
    }
    try {
      final result = await _channel.invokeListMethod<Object>(
        'listDirectoriesWithRoot',
        {'path': path},
      );
      return (result ?? const <Object>[])
          .map((item) => item.toString().trim())
          .where((item) => item.isNotEmpty)
          .toList(growable: false);
    } on PlatformException catch (e) {
      throw Exception((e.message ?? e.code).trim());
    }
  }

  Future<List<Map<String, String>>> listDirectoryEntriesWithRoot(
    String path,
  ) async {
    if (!App.isAndroid) {
      return const <Map<String, String>>[];
    }
    try {
      final result = await _channel.invokeListMethod<Object>(
        'listDirectoryEntriesWithRoot',
        {'path': path},
      );
      return (result ?? const <Object>[])
          .whereType<Map>()
          .map((item) {
            final name = item['name']?.toString().trim() ?? '';
            if (name.isEmpty) {
              return const <String, String>{};
            }
            final type = item['type']?.toString().trim() ?? 'file';
            return <String, String>{
              'name': name,
              'type': type,
            };
          })
          .where((item) => item.isNotEmpty)
          .toList(growable: false);
    } on PlatformException catch (e) {
      throw Exception((e.message ?? e.code).trim());
    }
  }

  Future<List<String>> listDirectoriesWithShizuku(String path) async {
    if (!App.isAndroid) {
      return const <String>[];
    }
    try {
      final result = await _channel.invokeListMethod<Object>(
        'listDirectoriesWithShizuku',
        {'path': path},
      );
      return (result ?? const <Object>[])
          .map((item) => item.toString().trim())
          .where((item) => item.isNotEmpty)
          .toList(growable: false);
    } on PlatformException catch (e) {
      throw Exception((e.message ?? e.code).trim());
    }
  }

  Future<List<Map<String, String>>> listDirectoryEntriesWithShizuku(
    String path,
  ) async {
    if (!App.isAndroid) {
      return const <Map<String, String>>[];
    }
    try {
      final result = await _channel.invokeListMethod<Object>(
        'listDirectoryEntriesWithShizuku',
        {'path': path},
      );
      return (result ?? const <Object>[])
          .whereType<Map>()
          .map((item) {
            final name = item['name']?.toString().trim() ?? '';
            if (name.isEmpty) {
              return const <String, String>{};
            }
            final type = item['type']?.toString().trim() ?? 'file';
            return <String, String>{
              'name': name,
              'type': type,
            };
          })
          .where((item) => item.isNotEmpty)
          .toList(growable: false);
    } on PlatformException catch (e) {
      throw Exception((e.message ?? e.code).trim());
    }
  }

  Future<List<Map<String, String>>>
      listAndroidDataDirectoryWithShizuku() async {
    if (!App.isAndroid) {
      return const <Map<String, String>>[];
    }
    try {
      final result = await _channel.invokeListMethod<Object>(
        'listAndroidDataDirectoryWithShizuku',
      );
      return (result ?? const <Object>[])
          .whereType<Map>()
          .map((item) {
            final name = item['name']?.toString().trim() ?? '';
            if (name.isEmpty) {
              return const <String, String>{};
            }
            final type = item['type']?.toString().trim() ?? 'file';
            return <String, String>{
              'name': name,
              'type': type,
            };
          })
          .where((item) => item.isNotEmpty)
          .toList(growable: false);
    } on PlatformException catch (e) {
      throw Exception((e.message ?? e.code).trim());
    }
  }

  /// 在 Root 权限下创建目录（含缺失的父目录）。目录已存在时视为成功。
  Future<void> createDirectoryWithRoot(String path) async {
    if (!App.isAndroid) {
      return;
    }
    await _invokeCreateDirectory('createDirectoryWithRoot', path);
  }

  /// 在 Shizuku 权限下创建目录（含缺失的父目录）。目录已存在时视为成功。
  Future<void> createDirectoryWithShizuku(String path) async {
    if (!App.isAndroid) {
      return;
    }
    await _invokeCreateDirectory('createDirectoryWithShizuku', path);
  }

  Future<void> _invokeCreateDirectory(String method, String path) async {
    try {
      await _channel.invokeMethod<void>(method, {'path': path});
    } on PlatformException catch (e) {
      throw Exception((e.message ?? e.code).trim());
    }
  }

  Future<bool> existsWithRoot(String path) async {
    if (!App.isAndroid) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>(
            'existsWithRoot',
            {'path': path},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> existsWithShizuku(String path) async {
    if (!App.isAndroid) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>(
            'existsWithShizuku',
            {'path': path},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }
}

bool _isAndroidRootModeEnabled() {
  return normalizeAndroidRootMode(
          appdata.settings[androidRootModeSettingIndex]) ==
      '1';
}

bool _isAndroidShizukuModeEnabled() {
  return normalizeAndroidShizukuMode(
        appdata.settings[androidShizukuModeSettingIndex],
      ) ==
      '1';
}

Future<void> _setAndroidShizukuModeEnabled(bool value) async {
  appdata.settings[androidShizukuModeSettingIndex] = value ? '1' : '0';
  await appdata.updateSettings();
}

Future<bool> _requestAndroidRootAccess({bool forceRefresh = false}) async {
  if (!App.isAndroid) {
    return false;
  }
  return _AndroidStorageAccessController.instance.hasRootAccess(
    forceRefresh: forceRefresh,
  );
}

class _AndroidManageAllFilesAccessTile extends StatefulWidget {
  const _AndroidManageAllFilesAccessTile();

  @override
  State<_AndroidManageAllFilesAccessTile> createState() =>
      _AndroidManageAllFilesAccessTileState();
}

class _AndroidManageAllFilesAccessTileState
    extends State<_AndroidManageAllFilesAccessTile>
    with WidgetsBindingObserver {
  AndroidStorageAccessStatus? _status;
  bool _permanentlyDenied = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      unawaited(_load());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _load();
    }
  }

  Future<void> _load() async {
    // `permanentlyDenied` 只能从一次拒绝结果里得知，原生状态里没有该字段；
    // 进程重启后本页会退回“未授权/点击申请”，再次点击会重新请求（系统可能
    // 直接拒绝）。这是已知的跨重启限制，不做本地持久化，避免把“上次永久拒绝”
    // 当成当前事实。
    final status =
        await _AndroidStorageAccessController.instance.getStorageAccessStatus();
    if (!mounted) {
      return;
    }
    setState(() {
      _status = status;
      if (!status.available || status.granted) {
        _permanentlyDenied = false;
      }
    });
  }

  Future<void> _openSettings() async {
    await _AndroidStorageAccessController.instance.openStorageAccessSettings();
    await _load();
  }

  Future<void> _requestLegacyPermission() async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await _AndroidStorageAccessController.instance
          .requestLegacyStoragePermission();
      if (!mounted) {
        return;
      }
      setState(() => _permanentlyDenied = result.permanentlyDenied);
      await _load();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _showLegacyNotActiveDialog() async {
    // 只有装了 Shizuku 才给“去 Shizuku 设置”，否则按钮点了也打不开。
    final shizukuAvailable =
        await _AndroidStorageAccessController.instance.isShizukuAvailable();
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('系统未启用兼容存储（legacy）'.tl),
        content: Text(
          '即使已授予存储权限，系统仍可能没有启用兼容存储（legacy），'
                  '裸路径会被 scoped storage 拦截。\n\n'
                  'Root/Shizuku 只能提供只读浏览，不能替代下载写入权限；'
                  '如需写入，请改用系统 SAF 目录选择器、换 ROM 或换设备。'
              .tl,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('知道了'.tl),
          ),
          if (shizukuAvailable)
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                unawaited(
                  _AndroidStorageAccessController.instance.openShizukuApp(),
                );
              },
              child: Text('去 Shizuku 设置'.tl),
            ),
        ],
      ),
    );
  }

  String _titleFor(AndroidStorageAccessStatus status) {
    if (!status.available) {
      return '安卓存储权限'.tl;
    }
    return (status.mode == AndroidStorageAccessMode.manageAllFiles
            ? '安卓全部文件访问权限'
            : '安卓存储权限')
        .tl;
  }

  String _subtitleFor(AndroidStorageAccessStatus status) {
    if (!status.available) {
      return '无法确认存储权限状态；点击重试'.tl;
    }
    if (status.mode == AndroidStorageAccessMode.legacy && !status.isLegacy) {
      return '系统未启用兼容存储（legacy）；内置浏览与下载写入不可用，'
              '请用 Shizuku/Root 只读或改用 SAF'
          .tl;
    }
    if (status.mode == AndroidStorageAccessMode.legacy && !status.granted) {
      return (_permanentlyDenied ? '权限被永久拒绝；点击去系统设置' : '未授权；点击申请存储权限').tl;
    }
    if (status.mode == AndroidStorageAccessMode.manageAllFiles &&
        !status.granted) {
      return '未授权；点击这里跳转系统设置页申请权限'.tl;
    }
    return '已授权；长按“浏览”可进入内置文件夹浏览页'.tl;
  }

  Future<void> _handleTap(AndroidStorageAccessStatus status) async {
    if (!status.available) {
      await _load();
      return;
    }
    if (status.mode == AndroidStorageAccessMode.legacy) {
      if (!status.isLegacy) {
        await _showLegacyNotActiveDialog();
        return;
      }
      if (!status.granted) {
        if (_permanentlyDenied) {
          await _openSettings();
        } else {
          await _requestLegacyPermission();
        }
        return;
      }
      await _openSettings();
      return;
    }
    await _openSettings();
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final granted = status != null &&
        status.available &&
        status.granted &&
        (status.mode == AndroidStorageAccessMode.manageAllFiles ||
            status.isLegacy);
    return ListTile(
      leading: const Icon(Icons.folder_copy_outlined),
      title: Text(
        status == null ? '安卓存储权限'.tl : _titleFor(status),
      ),
      subtitle: Text(
        status == null ? '正在检测权限状态'.tl : _subtitleFor(status),
      ),
      trailing: Icon(
        granted ? Icons.check_circle_outline : Icons.chevron_right,
      ),
      onTap: status == null ? null : () => _handleTap(status),
    );
  }
}

const _privilegedCoverCacheNotice = '封面仅在需要特权读取时按需转存到应用内，普通可读封面直接使用。'
    '特权读取保留兼容支持，后续封面维护集中到统一缓存。';

class _AndroidShizukuModeTile extends StatefulWidget {
  const _AndroidShizukuModeTile();

  @override
  State<_AndroidShizukuModeTile> createState() =>
      _AndroidShizukuModeTileState();
}

class _AndroidShizukuModeTileState extends State<_AndroidShizukuModeTile>
    with WidgetsBindingObserver {
  bool _busy = false;
  bool _enabled = _isAndroidShizukuModeEnabled();
  bool? _installed;
  bool? _running;
  bool? _granted;
  bool _wasBackgrounded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      unawaited(_load(forceRefresh: true));
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _wasBackgrounded = true;
      return;
    }
    if (state == AppLifecycleState.resumed) {
      if (!_wasBackgrounded || !(ModalRoute.of(context)?.isCurrent ?? false)) {
        return;
      }
      _wasBackgrounded = false;
      unawaited(_load(forceRefresh: true));
    }
  }

  Future<void> _load({bool forceRefresh = false}) async {
    final controller = _AndroidStorageAccessController.instance;
    final status = await controller.getShizukuStatus(
      forceRefresh: forceRefresh,
    );
    var nextEnabled = _isAndroidShizukuModeEnabled();
    if (nextEnabled && !(status.running && status.permissionGranted)) {
      await _setAndroidShizukuModeEnabled(false);
      nextEnabled = false;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _enabled = nextEnabled;
      _installed = status.installed;
      _running = status.running;
      _granted = status.permissionGranted;
    });
  }

  Future<String?> _askEnableAction() {
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('启用 Shizuku'.tl),
        content: Text('是否先打开 Shizuku 检查服务和授权状态？也可以直接发起授权请求。'.tl),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('取消'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('open'),
            child: Text('打开 Shizuku'.tl),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop('request'),
            child: Text('直接授权'.tl),
          ),
        ],
      ),
    );
  }

  Future<void> _setValue(bool value) async {
    if (_busy || value == _enabled) {
      return;
    }
    setState(() {
      _busy = true;
      _enabled = value;
    });
    try {
      final controller = _AndroidStorageAccessController.instance;
      if (value) {
        final action = await _askEnableAction();
        if (!mounted || action == null) {
          setState(() {
            _enabled = _isAndroidShizukuModeEnabled();
          });
          await _load(forceRefresh: true);
          return;
        }
        if (action == 'open') {
          setState(() {
            _enabled = _isAndroidShizukuModeEnabled();
          });
          await controller.openShizukuApp();
          if (mounted) {
            _showSettingMessage(context, '已打开 Shizuku；回到本应用后会自动重新检测服务和授权状态'.tl);
          }
          return;
        }

        final running = _running ??
            (await controller.getShizukuStatus(forceRefresh: true)).running;
        if (!running) {
          await controller.openShizukuApp();
          if (mounted) {
            _showSettingMessage(
                context, '当前未连接到 Shizuku 服务，已为你打开 Shizuku；启动服务后再返回授权'.tl);
          }
          return;
        }

        final granted = await controller.requestShizukuPermission();
        if (!granted) {
          if (mounted) {
            _showSettingMessage(context, '未获取到 Shizuku 授权'.tl);
          }
          await _setAndroidShizukuModeEnabled(false);
          if (mounted) {
            setState(() {
              _enabled = false;
            });
          }
          await _load(forceRefresh: true);
          return;
        }
        await _setAndroidShizukuModeEnabled(true);
      } else {
        await _setAndroidShizukuModeEnabled(false);
      }
      await _load(forceRefresh: true);
      if (mounted && value) {
        _showSettingMessage(context, 'Shizuku 授权已开启，可用于长按“浏览”的受限目录访问'.tl);
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled;
    final subtitle = switch ((_installed, _running, _granted)) {
      (null, _, _) => '正在检测 Shizuku 状态'.tl,
      (false, _, _) => '未安装 Shizuku；点击开关后会尝试打开 Shizuku'.tl,
      (true, null, _) => '正在检测 Shizuku 状态'.tl,
      (true, false, _) => '已安装但当前未连接到 Shizuku 服务；点击开关可直接打开 Shizuku'.tl,
      (true, true, null) => '正在检测 Shizuku 状态'.tl,
      (true, true, false) => '服务已连接但未授权；点击开关时可选择打开 Shizuku 或直接请求授权'.tl,
      (true, true, true) => '已授权；返回本应用时会自动刷新状态，并用于长按“浏览”的受限目录访问'.tl,
    };
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.verified_user_outlined),
      title: Text('Shizuku 授权'.tl),
      subtitle: Text('$subtitle\n${_privilegedCoverCacheNotice.tl}'),
      trailingWidth: 60,
      trailing: Switch(
        value: enabled,
        onChanged: _busy ? null : _setValue,
      ),
    );
  }
}

class _AndroidRootModeTile extends StatefulWidget {
  const _AndroidRootModeTile();

  @override
  State<_AndroidRootModeTile> createState() => _AndroidRootModeTileState();
}

class _AndroidRootModeTileState extends State<_AndroidRootModeTile>
    with WidgetsBindingObserver {
  bool _busy = false;
  bool _enabled = _isAndroidRootModeEnabled();
  bool _wasBackgrounded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      unawaited(_load(forceRefresh: true));
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _wasBackgrounded = true;
      return;
    }
    if (state == AppLifecycleState.resumed) {
      if (!_wasBackgrounded || !(ModalRoute.of(context)?.isCurrent ?? false)) {
        return;
      }
      _wasBackgrounded = false;
      unawaited(_load(forceRefresh: true));
    }
  }

  Future<void> _load({bool forceRefresh = false}) async {
    var nextEnabled = _isAndroidRootModeEnabled();
    if (nextEnabled &&
        !await _requestAndroidRootAccess(forceRefresh: forceRefresh)) {
      appdata.settings[androidRootModeSettingIndex] = '0';
      await appdata.updateSettings();
      nextEnabled = false;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _enabled = nextEnabled;
    });
  }

  Future<void> _setValue(bool value) async {
    if (_busy || value == _enabled) {
      return;
    }
    setState(() {
      _busy = true;
    });
    try {
      if (value) {
        final granted = await _requestAndroidRootAccess(forceRefresh: true);
        if (!granted) {
          appdata.settings[androidRootModeSettingIndex] = '0';
          await appdata.updateSettings();
          if (mounted) {
            setState(() {
              _enabled = false;
            });
            _showSettingMessage(context, '未获取到 Root 授权，Root 模式未开启'.tl);
          }
          return;
        }
      }

      appdata.settings[androidRootModeSettingIndex] = value ? '1' : '0';
      await appdata.updateSettings();
      if (mounted) {
        setState(() {
          _enabled = value;
        });
        if (value) {
          _showSettingMessage(context, 'Root 模式已开启，可长按“浏览”进入内置文件夹浏览页'.tl);
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled;
    final subtitle = enabled
        ? 'Root 模式已开启；仅在访问受限目录时使用已授权的 su 权限'.tl
        : '关闭状态；只有手动开启这个开关时才会尝试申请 su 权限'.tl;
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.admin_panel_settings_outlined),
      title: Text('Root 模式'.tl),
      subtitle: Text('$subtitle\n${_privilegedCoverCacheNotice.tl}'),
      trailingWidth: 60,
      trailing: Switch(
        value: enabled,
        onChanged: _busy ? null : _setValue,
      ),
    );
  }
}

class _AndroidPermissionSectionTitle extends StatefulWidget {
  const _AndroidPermissionSectionTitle();

  @override
  State<_AndroidPermissionSectionTitle> createState() =>
      _AndroidPermissionSectionTitleState();
}

class _AndroidPermissionSectionTitleState
    extends State<_AndroidPermissionSectionTitle> {
  String? _warningText;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    if (!App.isAndroid) return;
    String? warning;
    if (_isAndroidShizukuModeEnabled()) {
      final ok =
          await _AndroidStorageAccessController.instance.hasShizukuPermission();
      if (!ok) warning = 'Shizuku 未授权';
    }
    if (warning == null && _isAndroidRootModeEnabled()) {
      final ok = await _AndroidStorageAccessController.instance.hasRootAccess();
      if (!ok) warning = 'Root 未授权';
    }
    if (mounted && warning != _warningText) {
      setState(() => _warningText = warning);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SettingsTitle(
      '访问权限（Android）'.tl,
      trailing: _warningText == null
          ? null
          : Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _warningText!,
                style: TextStyle(fontSize: 11, color: cs.onErrorContainer),
              ),
            ),
    );
  }
}

Widget buildAppSettings(double width, BuildContext context) {
  return buildTwoColumnLayout(width, [
    SettingsTitle('日志'.tl),
    ListTile(
      leading: const Icon(Icons.bug_report),
      title: const Text('Logs'),
      trailing: const Icon(Icons.arrow_right),
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const LogSetting()),
        );
      },
    ),
    const NewPageSetting(
      title: '待翻译标签',
      page: UntranslatedTagsPage(),
    ),
    SettingsTitle('存储位置'.tl),
    // 079 P0-6：M4（漫画换下载目录）的入口就在这个分区。与「下载」分区顶部
    // （download_settings.dart 的 `_buildDownloadSettings` 第一项）同构：点
    // 「后台运行」关掉对话框后，用户仍能在这里看到当前任务进度与「查看」，
    // 不必回弹窗或换页。无任务时它返回 `SizedBox.shrink()`，不占高度。
    const MigrationTaskPanel(),
    const _DownloadDirTile(),
    // 080 P2-2：下载根与系统相册的隔离开关（默认关）。
    const _DownloadRootMediaVisibleTile(),
    const _LowStorageMigrationTile(),
    const _PendingDownloadMigrationTile(),
    const _OriginalDownloadDirTile(),
    const _LocalComicPathsTile(),
    SettingsTitle('数据管理'.tl),
    _ManagedDataSourceModeTile(
      width: width,
      onRefresh: () => _refreshLocalComics(context),
      onChanged: (value) => _changeManagedDataSourceMode(context, value),
    ),
    const _LocalLibraryShowAllDatabaseRecordsTile(),
    ListTile(
      leading: const Icon(Icons.sd_storage_rounded),
      title: Text('重新扫描磁盘'.tl),
      subtitle: Text('按当前设置重新扫描本应用下载目录、原应用下载目录与自定义本地漫画路径'.tl),
      onTap: () => _rescanLocalComics(context),
    ),
    const _FixDirectoryNamesTile(),
    const _DeleteBehaviorTile(),
    const _UserDataTransferTiles(),
    if (App.isAndroid) const _AndroidPermissionSectionTitle(),
    if (App.isAndroid) const _AndroidManageAllFilesAccessTile(),
    if (App.isAndroid) const _AndroidShizukuModeTile(),
    if (App.isAndroid) const _AndroidRootModeTile(),
    SettingsTitle('隐私'.tl),
    if (App.isAndroid)
      SwitchSetting(
        leading: const Icon(Icons.screenshot),
        title: '阻止屏幕截图'.tl,
        subTitle: '需要重启App以应用更改'.tl,
        settingsIndex: 12,
      ),
    SwitchSetting(
      leading: const Icon(Icons.security),
      title: '需要身份验证'.tl,
      subTitle: '如果系统中未设置任何认证方法请勿开启'.tl,
      settingsIndex: 13,
    ),
    SettingsTitle('本地搜索'.tl),
    const _LocalSearchSettingsTile(),
    SettingsTitle('其它'.tl),
    const _LanguageSettingTile(),
  ]);
}

/// 本地搜索体验设置：标签点击填写内容 + 智能匹配开关。
///
/// 两项都存**独立 prefs 字段**（`appdata.localTagClickMode` / `localSearchSmartMatch`），
/// 不占 versioned `settings` 数组——见 `base.dart` 字段注释里的阻断原因。
class _LocalSearchSettingsTile extends StatefulWidget {
  const _LocalSearchSettingsTile();

  @override
  State<_LocalSearchSettingsTile> createState() =>
      _LocalSearchSettingsTileState();
}

class _LocalSearchSettingsTileState extends State<_LocalSearchSettingsTile> {
  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.local_offer_outlined),
          title: Text('本地标签点击'.tl),
          subtitle: Text('详情页标签与搜索建议点击后填入搜索框的内容'.tl),
          trailing: DropdownButton<String>(
            value: appdata.localTagClickMode == 'raw' ? 'raw' : 'zh',
            underline: const SizedBox.shrink(),
            items: [
              DropdownMenuItem(value: 'zh', child: Text('中文译文'.tl)),
              DropdownMenuItem(value: 'raw', child: Text('英文原文'.tl)),
            ],
            onChanged: (value) async {
              if (value == null) return;
              await appdata.setLocalTagClickMode(value);
              if (mounted) setState(() {});
            },
          ),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.manage_search_rounded),
          title: Text('本地搜索智能匹配'.tl),
          subtitle: Text('开启后，英文角色名的短形式（如 mari）也会参与中文查询匹配'.tl),
          value: appdata.localSearchSmartMatch,
          onChanged: (value) async {
            await appdata.setLocalSearchSmartMatch(value);
            if (mounted) setState(() {});
          },
        ),
      ],
    );
  }
}

/// 「修正已下载文件夹名」—— **仅用于修正哔咔（picacg）的历史遗留目录名**。
///
/// ## 它为什么存在
///
/// V1.9.32 引入 picacg 全链路时，那个源的下载目录名是**纯作品 id**，
/// 于是配了这个"改成标题"的补救工具。其它来源（jm / ehentai / nhentai / pixiv）
/// 从落地起就用标题或命名模板，**从来没有这个问题** —— 这一条在
/// 原项目源码里也得到印证（`PicaComic_原项目/lib/network/download_model.dart:163`
/// 首次下载用的是 `findValidDirectoryName(path, title)`，即标题）。
///
/// ## 为什么收窄成"只处理哔咔"
///
/// 无差别地对所有源生效会造成**意外改名**：例如把 Pixiv 的
/// `{author}_{title}_{id}_{pages}` 压成纯标题，一口气丢掉 author / id / pages
/// 三段信息。收窄的实现在 `OnlineDownloadManager.fixDirectoryNames`
///（按 `json` 的 `sourceKey` 判据，**不靠 id 前缀猜** —— 猜错就要写盘改名）。
///
/// ## 为什么从「下载」挪到「数据管理」
///
/// 它是一次性的历史数据维护动作，与「刷新本地漫画」「重新扫描磁盘」同类；
/// 原先挂在「下载」设置页「并发下载数」正下方，容易被误认为常规下载参数。
class _FixDirectoryNamesTile extends StatefulWidget {
  const _FixDirectoryNamesTile();

  @override
  State<_FixDirectoryNamesTile> createState() => _FixDirectoryNamesTileState();
}

class _FixDirectoryNamesTileState extends State<_FixDirectoryNamesTile> {
  bool _running = false;

  Future<void> _run() async {
    setState(() => _running = true);
    try {
      final result = await OnlineDownloadManager.instance.fixDirectoryNames();
      if (!mounted) return;
      showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('修正完成'),
          content: Text(
            '已修正：${result.fixed} 个\n'
            '已跳过：${result.skipped} 个\n'
            '失败：${result.failed} 个',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('确定'),
            ),
          ],
        ),
      );
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: _running
          ? const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.drive_file_rename_outline),
      title: Text('修正哔咔的旧文件夹名'.tl),
      subtitle: Text(
        '仅修正哔咔（picacg）早期留下的"纯 ID 目录"；其它来源的命名不受影响'.tl,
      ),
      trailing: _running ? null : const Icon(Icons.arrow_right),
      onTap: _running ? null : _run,
    );
  }
}

class _DeleteBehaviorTile extends StatefulWidget {
  const _DeleteBehaviorTile();

  @override
  State<_DeleteBehaviorTile> createState() => _DeleteBehaviorTileState();
}

class _DeleteBehaviorTileState extends State<_DeleteBehaviorTile> {
  bool _busy = false;

  Future<void> _setValue(String value) async {
    final normalized = normalizeDeleteBehavior(value);
    if (_busy || normalized == appdata.settings[deleteBehaviorSettingIndex]) {
      return;
    }
    setState(() {
      _busy = true;
    });
    try {
      appdata.settings[deleteBehaviorSettingIndex] = normalized;
      await appdata.updateSettings();
      if (mounted) {
        _showSettingMessage(
          context,
          normalized == 'trash' ? '默认将删除项目放进回收站'.tl : '默认直接删除项目'.tl,
        );
      }
    } catch (_) {
      if (mounted) {
        _showSettingMessage(context, '切换失败，已恢复原设置'.tl);
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final value = normalizeDeleteBehavior(
      appdata.settings[deleteBehaviorSettingIndex],
    );
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.delete_outline),
      title: Text('删除行为'.tl),
      subtitle: Text('删除整部漫画时，默认放进回收站或直接删除'.tl),
      trailingWidth: 320,
      // 2 档 × 5 字标签在窄槽位会被省略：`trailingWidth: 320` 在 320dp 屏上
      // 实际只剩约 112（`buildResponsiveSettingTile` 按剩余宽收窄），此处按
      // 实际可用宽把字号降一档兜底；再窄则维持组件「单行 + ellipsis」的下限行为。
      trailing: LayoutBuilder(
        builder: (context, constraints) {
          return AnimatedSegmentedControl<String>(
            segments: [
              AnimatedSegment<String>(value: 'trash', label: '放进回收站'.tl),
              AnimatedSegment<String>(value: 'permanent', label: '直接删除'.tl),
            ],
            selected: value,
            onChanged: _busy ? null : (v) => unawaited(_setValue(v)),
            height: 34,
            fontSize: constraints.maxWidth < 130 ? 11 : 12,
          );
        },
      ),
    );
  }
}

class _LocalLibraryShowAllDatabaseRecordsTile extends StatefulWidget {
  const _LocalLibraryShowAllDatabaseRecordsTile();

  @override
  State<_LocalLibraryShowAllDatabaseRecordsTile> createState() =>
      _LocalLibraryShowAllDatabaseRecordsTileState();
}

class _LocalLibraryShowAllDatabaseRecordsTileState
    extends State<_LocalLibraryShowAllDatabaseRecordsTile> {
  bool _busy = false;

  Future<void> _setValue(bool value) async {
    if (_busy) {
      return;
    }
    final previousValue =
        appdata.settings[localLibraryShowAllDatabaseRecordsSettingIndex];
    setState(() {
      _busy = true;
      appdata.settings[localLibraryShowAllDatabaseRecordsSettingIndex] =
          value ? '1' : '0';
    });
    try {
      await appdata.updateSettings();
    } catch (e, s) {
      // 只有"设置本身没写下去"才回滚内存值：盘面没变，内存也不该变。
      LogManager.addLog(
        LogLevel.error,
        'LocalLibraryShowAllDatabaseRecords',
        'Failed to switch value to $value: $e\n$s',
      );
      appdata.settings[localLibraryShowAllDatabaseRecordsSettingIndex] =
          previousValue;
      if (mounted) {
        _showSettingMessage(context, '切换失败，已恢复原设置'.tl);
      }
      return;
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
    // 设置已经落盘：后面重载失败**不能**把内存值改回去（那会让界面与盘面不一致，
    // 下次冷读又跳回来）。这里只如实提示"哪一段没重载"，用户可再点一次刷新。
    final report = await _reloadManagedDataManagers();
    if (mounted && !report.isComplete) {
      _showSettingMessage(context, '设置已保存，但${report.failedSummary}未重载'.tl);
    }
  }

  @override
  Widget build(BuildContext context) {
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.storage_outlined),
      title: Text('无论有无漫画按照数据库文件显示已下载漫画列表'.tl),
      subtitle: Text(
        '无论（源数据库有没有漫画/漫画文件夹）数据库，始终按照漫画已下载的数据库进行显示'.tl,
      ),
      trailingWidth: 60,
      trailing: Switch(
        value:
            appdata.settings[localLibraryShowAllDatabaseRecordsSettingIndex] ==
                '1',
        onChanged: _busy ? null : _setValue,
      ),
    );
  }
}

class _ManagedDataSourceModeTile extends StatefulWidget {
  const _ManagedDataSourceModeTile({
    required this.width,
    required this.onRefresh,
    required this.onChanged,
  });

  final double width;
  final VoidCallback onRefresh;
  final Future<void> Function(String value) onChanged;

  @override
  State<_ManagedDataSourceModeTile> createState() =>
      _ManagedDataSourceModeTileState();
}

class _ManagedDataSourceModeTileState
    extends State<_ManagedDataSourceModeTile> {
  String? _pendingValue;
  bool _busy = false;

  String get _currentValue => normalizeManagedDataSourceMode(
        _pendingValue ?? appdata.settings[managedDataSourceModeSettingIndex],
      );

  Future<void> _selectValue(String value) async {
    LogManager.addLog(
      LogLevel.info,
      'ManagedDataSourceMode',
      'tap current=$_currentValue target=$value busy=$_busy pending=${_pendingValue ?? ''}',
    );
    if (_busy) {
      return;
    }
    final accessRequirement =
        await LocalLibraryManager().getManagedSourceAccessRequirement(
      value,
      refreshAccess: true,
    );
    if (!mounted) {
      return;
    }
    LogManager.addLog(
      LogLevel.info,
      'ManagedDataSourceMode',
      'access requirement current=$_currentValue target=$value result=$accessRequirement',
    );
    print(
      '[PicaKeep][ManagedDataSourceMode] access current=$_currentValue target=$value result=$accessRequirement',
    );
    String? hintMessage;
    switch (accessRequirement) {
      case ManagedSourceAccessRequirement.rootRequired:
        hintMessage = '该档位的路径需要root权限才能访问'.tl;
        break;
      case ManagedSourceAccessRequirement.shizukuPermissionMissing:
        hintMessage = '权限不足请检查shizuku授权情况'.tl;
        break;
      case ManagedSourceAccessRequirement.ok:
        break;
    }
    if (hintMessage != null) {
      _showManagedDataModeHint(context, hintMessage);
    }
    if (value == _currentValue) {
      return;
    }
    _suppressNextManagedDataSourceBusyMessage =
        accessRequirement != ManagedSourceAccessRequirement.ok;
    setState(() {
      _busy = true;
      _pendingValue = value;
    });
    try {
      // 这里**不设**超时：真正的等待量是"旧根上未完成操作 settle 完"的时长，
      // 可能是一整夹复制。改动前套的 20s 会在切换其实已经成功之后回头报失败，
      // 用户再点一次就变成第二次切换。忙态由租约本身串行化（重复点击会走
      // `LocalFavoriteGroupBusyException` 分支并给出明确提示），不需要靠超时兜底。
      await widget.onChanged(value);
      if (mounted && hintMessage != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _showManagedDataModeHint(context, hintMessage!);
          }
        });
      }
    } catch (e, s) {
      // 用户可见的失败提示已经在切换入口内按失败类型给过（冲突/持久化失败/
      // 其它），这里只留日志：再 rethrow 会让 tap 回调产生未处理异步错误。
      LogManager.addLog(
        LogLevel.error,
        'ManagedDataSourceMode',
        'selectValue failed for target=$value: $e\n$s',
      );
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _pendingValue = null;
        });
      }
    }
  }

  Widget _buildSelector(BuildContext context) {
    // 3 档文案与顺序沿用旧实现（「仅本应用 / 本+原应用 / 仅原应用」）；
    // 翻译在构造时完成——组件只接收纯文本 label。
    final segments = <AnimatedSegment<String>>[
      AnimatedSegment(
        value: managedDataSourceModeCurrentOnly,
        label: '仅本应用'.tl,
      ),
      AnimatedSegment(
        value: managedDataSourceModeCurrentAndOriginal,
        label: '本+原应用'.tl,
      ),
      AnimatedSegment(
        value: managedDataSourceModeOriginalOnly,
        label: '仅原应用'.tl,
      ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        // 横竖排阈值留在调用方：< 210 沿用旧实现「3 档 × 68 + 6」的既有观感。
        // 组件不做自动切换（标签长度差异大会造成隐式重排）。
        final vertical = constraints.maxWidth < 210;
        return AnimatedSegmentedControl<String>(
          segments: segments,
          selected: _currentValue,
          // 忙碌即传 null：组件统一表达禁用（0.5 透明度），调用方不再额外套
          // `Opacity(0.7)`。
          onChanged: _busy ? null : (value) => unawaited(_selectValue(value)),
          height: 34,
          fontSize: widget.width >= 900 ? 13 : 12,
          orientation: vertical ? Axis.vertical : Axis.horizontal,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final selectorMaxWidth = widget.width >= 900 ? 330.0 : 270.0;
    const minimumSelectorWidth = 120.0;
    const reservedRefreshWidth = 180.0;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final narrowLayout = constraints.maxWidth < 560;
          final availableSelectorWidth =
              constraints.maxWidth - reservedRefreshWidth;
          final selectorWidth = narrowLayout
              ? constraints.maxWidth
              : (availableSelectorWidth < minimumSelectorWidth
                  ? minimumSelectorWidth
                  : (availableSelectorWidth < selectorMaxWidth
                      ? availableSelectorWidth
                      : selectorMaxWidth));
          if (narrowLayout) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.refresh),
                  title: Text('数据管理-刷新本地漫画'.tl),
                  subtitle: Text(
                    '重新加载下载目录；数据库路径仅作用于本地收藏、图片收藏和历史数据'.tl,
                  ),
                  onTap: widget.onRefresh,
                ),
                const SizedBox(height: 8),
                _buildSelector(context),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.refresh),
                  title: Text('数据管理-刷新本地漫画'.tl),
                  subtitle: Text(
                    '重新加载下载目录；数据库路径仅作用于本地收藏、图片收藏和历史数据'.tl,
                  ),
                  onTap: widget.onRefresh,
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: selectorWidth,
                child: _buildSelector(context),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _DirectoryPathDialog extends StatefulWidget {
  const _DirectoryPathDialog({
    required this.title,
    required this.hintText,
    required this.helperText,
    required this.controller,
    required this.onBrowse,
    required this.onLongPressBrowse,
    required this.onConfirm,
    required this.onCancel,
    required this.onOpenCurrentDirectory,
    required this.initialPath,
    required this.hasExistingDownloads,
    this.effectivePathText,
    this.onRestoreDefault,
    this.extraSectionBuilder,
    this.onOpenGuide,
  });

  final String title;
  final String hintText;
  final String helperText;
  final TextEditingController controller;
  final Future<void> Function() onBrowse;
  final Future<void> Function() onLongPressBrowse;
  final Future<void> Function(bool migrateDownloads) onConfirm;
  final VoidCallback onCancel;
  final VoidCallback onOpenCurrentDirectory;

  /// 「还原默认路径」（可空）。
  ///
  /// 非空时在「取消 / 确定」**左侧**多出一个按钮 —— 用于"清空自定义值、
  /// 回到该设置项的默认位置"这一类操作（Pixiv 专属下载目录与桌面端
  /// 「本应用下载目录」用它）。
  ///
  /// 之所以做成可选回调而不是硬编码：本弹窗是**通用组件**，
  /// 「原应用下载目录」等处也在用，那里没有"默认路径"可言。
  final Future<void> Function()? onRestoreDefault;

  /// 「现在的路径为: …」提示（可空）。
  ///
  /// 桌面端的「本应用下载目录」用它显示**实际生效路径**：空配置显示
  /// App 数据目录下的默认根，Windows POSIX 配置显示兜底后的默认根。
  final String? effectivePathText;

  /// 打开弹窗时的下载目录配置值，用于判断路径是否真的被改动。
  final String initialPath;

  /// 当前下载目录里是否有可迁移的内容（漫画或 download.db）。
  final bool hasExistingDownloads;

  /// 额外插入的自定义区块（例如「原应用下载目录」的使用方式选择）。
  ///
  /// 之所以是 builder 而不是直接传 Widget：弹窗是**独立路由**，外层的
  /// `setState` 不会重建它。builder 拿到的 `setState` 属于弹窗内部，
  /// 区块里的开关/单选改动时用它刷新，外层只需持有取值。
  final Widget Function(BuildContext context, StateSetter setState)?
      extraSectionBuilder;

  /// 「看不懂？进入引导」入口（可空）。
  ///
  /// 非空时在按钮行**最左侧**多出一个文字按钮，用来打开「下载目录选择引导」。
  /// 做成可选回调而不是必显示：本弹窗是通用组件，「原应用下载目录」（只读
  /// 来源）与「Pixiv 专属下载目录」也在用，那里讲「本应用下载目录怎么选」
  /// 语义完全错位（见 71 号计划 §9.2）。只有「设置本应用下载目录」传值。
  final VoidCallback? onOpenGuide;

  @override
  State<_DirectoryPathDialog> createState() => _DirectoryPathDialogState();
}

class _DirectoryPathDialogState extends State<_DirectoryPathDialog> {
  /// 默认不勾选：转移是有副作用的写操作，必须由用户主动选择。
  bool _migrateDownloads = false;

  bool get _isDesktop =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  /// 路径没变就没什么可转移的，此时不出现这个选项。
  bool get _pathChanged =>
      widget.controller.text.trim() != widget.initialPath.trim();

  bool get _showMigrateOption => widget.hasExistingDownloads && _pathChanged;

  @override
  void initState() {
    super.initState();
    // 路径由输入框和「浏览」共同改写，勾选项的显隐要跟着实时变。
    widget.controller.addListener(_handlePathChanged);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handlePathChanged);
    super.dispose();
  }

  void _handlePathChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Widget _buildMigrateOption(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => setState(() => _migrateDownloads = !_migrateDownloads),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Checkbox(
              value: _migrateDownloads,
              onChanged: (value) =>
                  setState(() => _migrateDownloads = value ?? false),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: 4),
            Text(
              '转移已下载的数据'.tl,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final browseButtonWidth = screenWidth < 420 ? 96.0 : 120.0;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.title,
                  style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 20),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: controller,
                      textInputAction: TextInputAction.done,
                      decoration: InputDecoration(
                        hintText: widget.hintText,
                        border: const OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => widget.onConfirm(_migrateDownloads),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: browseButtonWidth,
                    child: GestureDetector(
                      onLongPress: widget.onLongPressBrowse,
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 56),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        onPressed: widget.onBrowse,
                        icon: const Icon(Icons.folder_open, size: 18),
                        label: Text('浏览'.tl),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                widget.helperText,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (widget.effectivePathText != null) ...[
                const SizedBox(height: 6),
                Text(
                  widget.effectivePathText!,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              if (widget.extraSectionBuilder != null) ...[
                const SizedBox(height: 12),
                widget.extraSectionBuilder!(context, setState),
              ],
              if (_isDesktop) ...[
                const SizedBox(height: 12),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: controller,
                  builder: (context, value, _) {
                    final currentPath = value.text.trim();
                    return OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(double.infinity, 48),
                      ),
                      onPressed: currentPath.isEmpty
                          ? null
                          : widget.onOpenCurrentDirectory,
                      icon: const Icon(Icons.launch, size: 18),
                      label: Text('打开当前目录'.tl),
                    );
                  },
                ),
              ],
              const SizedBox(height: 20),
              // 按钮行：左侧可选的「看不懂？进入引导」+ 右侧「还原默认路径 /
              // 转移勾选项 / 取消 / 确定」。
              //
              // 为什么是 `Row[引导按钮, Expanded(Wrap)]` 而不是 Spacer + Flexible：
              // `Spacer` 与 `Flexible` 默认都是 flex:1，会把主轴剩余空间**平分**，
              // 右侧 Wrap 最大宽度只剩一半 —— 宽屏也会换行、内容短时也贴不到最右。
              // `Expanded(Wrap)` 让右侧组独占全部剩余宽度并 `alignment: end`，
              // 左按钮按自身宽度占位，才是「一左一右」的正确表达。
              //
              // `onOpenGuide == null` 时 Row 里只剩一个 Expanded(Wrap)，等价于
              // 改动前「Wrap 独占整行、靠右」的布局（回归测试 D4 锁住）。
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (widget.onOpenGuide != null)
                    TextButton(
                      key: const ValueKey('directory-path-dialog-guide'),
                      onPressed: widget.onOpenGuide,
                      child: Text('看不懂？进入引导'.tl),
                    ),
                  // 右侧整组独占剩余宽度；仍保留 Wrap，窄屏（勾选项文案 + 按钮）
                  // 放不下时能换行而不是溢出。
                  Expanded(
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        // 「还原默认路径」在这一组里贴最左（用户要求的位置），
                        // 且只在调用方提供了该能力时出现（见 `onRestoreDefault`）。
                        if (widget.onRestoreDefault != null)
                          TextButton(
                            onPressed: () => widget.onRestoreDefault!(),
                            child: Text('还原默认路径'.tl),
                          ),
                        if (_showMigrateOption) _buildMigrateOption(context),
                        TextButton(
                          onPressed: widget.onCancel,
                          child: Text('取消'.tl),
                        ),
                        TextButton(
                          onPressed: () => widget.onConfirm(_migrateDownloads),
                          child: Text('确定'.tl),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 下载目录类设置项「浏览」按钮的统一平台策略签名（生产 = 内置浏览器 /
/// 平台选择器）。
typedef DownloadDirectoryBrowserOpener = Future<String?> Function(
  BuildContext context, {
  required String title,
  required DirectoryBrowserPurpose purpose,
  String? initialPath,
});

/// 「下载目录」类设置项「浏览」按钮的平台 / 选择器注入点。
///
/// 单测跑在桌面上（`Platform.isAndroid` 恒为 false），没有注入点就测不到
/// Android 分支（内置浏览器）与桌面回退分支（系统选择器）。做法对齐
/// `UserDataTransferPlatformOverride` / `UserDataImportBrowserOpenerOverride`：
/// 生产全部为 null → 读真实平台、调真实实现。**仅测试使用**。
@visibleForTesting
class DownloadDirectoryBrowseOverride {
  /// 覆盖 `App.isAndroid`（null = 真实平台）。
  static bool? isAndroid;

  /// 覆盖内置文件夹浏览器（null = 直接调 [openInternalDirectoryBrowser]）。
  static DownloadDirectoryBrowserOpener? internalBrowser;

  /// 覆盖「非 Android 的平台目录选择器」（null = 真实 `FilePicker`）。
  ///
  /// 为什么需要这一层：`FilePicker.platform` 是 `late` 字段，测试进程里从未
  /// 初始化过，**读它的 getter 就会抛 `LateInitializationError`**。所以桌面
  /// 回退分支必须在自己的 seam 上注入，不能靠替换 `FilePicker.platform`。
  static Future<String?> Function()? fallbackPicker;

  @visibleForTesting
  static void reset() {
    isAndroid = null;
    internalBrowser = null;
    fallbackPicker = null;
  }
}

/// 「下载目录」类设置项的浏览入口：**Android 走内置文件夹浏览器，其它平台
/// 回退平台自带目录选择器**。
///
/// ## 为什么必须分平台，而不能无条件改内置
///
/// [openInternalDirectoryBrowser] 在非 Android **直接返回 null**（文档注释也
/// 写明「调用方保留自己的系统选择器回退」）。无条件换成内置会让 Windows /
/// Linux / macOS 上点「浏览」完全没反应 —— 而桌面端的导入/选目录正是主要
/// 场景之一。
///
/// [fallbackPicker] 由调用方传自己的平台选择器（各 State 里既有的
/// `_pickFolder()`），保持「桌面行为与改动前一致」。
///
/// 注意：**长按**「浏览」仍走各自原有的内置浏览器入口，本函数只服务点按。
Future<String?> browseDownloadDirectory(
  BuildContext context, {
  required String title,
  required DirectoryBrowserPurpose purpose,
  String? initialPath,
  required Future<String?> Function() fallbackPicker,
}) async {
  final android = DownloadDirectoryBrowseOverride.isAndroid ?? App.isAndroid;
  if (android) {
    final opener = DownloadDirectoryBrowseOverride.internalBrowser ??
        openInternalDirectoryBrowser;
    return opener(
      context,
      title: title,
      purpose: purpose,
      initialPath: initialPath,
    );
  }
  // 非 Android：回退平台自带目录选择器（行为与改动前一致）。
  return fallbackPicker();
}

/// 「设置本应用下载目录」对话框的提示文案。
///
/// 生产入口与测试 seam 共用同一份，避免测试自己拼一套文案后与真实界面漂移
/// （D 组测试用它断言长按说明与新行为一致）。
const String _appDownloadDirectoryHelperText =
    '点按「浏览」打开内置文件夹浏览（桌面端为系统选择器），支持安卓全部文件访问权限、'
    'Shizuku 授权或 Root 模式。看不清怎么选？看左下角的引导。';

/// 进度文案里的阶段名（M4 的 `phase.name` → 中文）。
String _migrationStageLabel(String stage) => switch (stage) {
      // 079 P0-7：迁移前的元数据预扫（只统计字节，不动文件）。
      'scanning' => '正在统计大小'.tl,
      'preparing' => '正在准备复制'.tl,
      'copying' => '正在复制'.tl,
      'cleaningUp' => '正在清理旧目录'.tl,
      'moving' => '正在转移'.tl,
      _ => '正在迁移'.tl,
    };

/// 迁移进度弹窗：显示"一本本搬"的进度，可退到后台继续。
///
/// 对话框只是进度的一层皮：真正的任务由 [DownloadMigrationController] 持有，
/// 所以点「后台运行」关掉它不会中断搬移。
class _MigrationProgressDialog extends StatefulWidget {
  const _MigrationProgressDialog({
    required this.task,
    this.title = '正在转移下载数据',
    // 088 收官：下载根要等这一轮搬完、库到位之后才切，过程中下载仍用原目录。
    // 旧文案"新目录已经可以使用"在新顺序下是错的（那时 settings[22] 还没动）。
    this.hint = '下载目录会在全部搬完之后才切换；没搬完的部分之后可以继续。',
  });

  /// 正在跑的迁移任务；null 表示已有任务在跑（不会并发搬同一批文件）。
  final Future<DownloadMigrationResult?>? task;

  /// 弹窗标题；复制场景与迁移场景用词不同，所以做成参数。
  final String title;

  /// 标题下方的一句说明。
  final String hint;

  @override
  State<_MigrationProgressDialog> createState() =>
      _MigrationProgressDialogState();
}

class _MigrationProgressDialogState extends State<_MigrationProgressDialog> {
  @override
  void initState() {
    super.initState();
    // 任务结束后自动收起进度框。用户若已点过「后台运行」，这里已经 unmounted。
    widget.task?.whenComplete(() {
      if (mounted) {
        Navigator.of(context).pop();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: false,
      child: AlertDialog(
        insetPadding: migrationDialogInsetPadding(context),
        contentPadding: kMigrationDialogContentPaddingInsets,
        title: Row(
          children: [
            Icon(
              Icons.drive_file_move_outline,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(widget.title.tl)),
          ],
        ),
        content: migrationDialogContent(
          context,
          AnimatedBuilder(
            animation: MigrationTaskController.instance,
            builder: (context, _) {
              // 077：优先读壳里 M4 adapter 的映射；壳里没有时退回
              // `DownloadMigrationController` 的原始进度（例如 startCopy 刚起步）。
              final shell = MigrationTaskController.instance;
              MigrationProgress? progress;
              if (shell.current?.kind == kDownloadMigrationTaskKind) {
                progress = shell.progress;
              }
              final raw = DownloadMigrationController.instance.progress;
              progress ??= raw == null
                  ? null
                  : MigrationProgress(
                      stage: raw.phase.name,
                      completed: raw.completed,
                      total: raw.total,
                      currentEntry: raw.currentEntry,
                      // M4 的 total/completed 单位是**文件数**（迁移引擎口径），
                      // 文案必须写「个文件」。
                      unit: MigrationUnit.files,
                      processedBytes: raw.processedBytes,
                      totalBytes: raw.totalBytes,
                      currentEntryBytes: raw.currentEntryBytes,
                      currentEntryTotalBytes: raw.currentEntryTotalBytes,
                      // total<=0 时 raw.fraction 旧行为返回 1，必须守卫。
                      overallFraction: raw.total > 0 ? raw.fraction : null,
                    );
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MigrationProgressView(
                    progress: progress,
                    value: progress?.displayFraction,
                    stageLabel: progress == null
                        ? '正在准备...'.tl
                        : _migrationStageLabel(progress.stage),
                    // 133：M4 改为 TwinTrack 同款两行（剩余项 + 速度）。
                    // `showRemainingTotals` 为真时视图只渲染这两行，`showByteTotals`
                    // 不参与；这里显式传 true 是为了让"字节总量"语义保持开启 ——
                    // 万一今后关掉两行开关，退回的也是「已处理 / 总量」而不是空白。
                    showByteTotals: true,
                    showRemainingTotals: true,
                    notice: MigrationNotificationController.instance.notice,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    widget.hint.tl,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text('后台运行'.tl),
          ),
        ],
      ),
    );
  }
}

/// 迁移重开判据使用的根路径归一：先做 Android 别名规范化，再统一分隔符并去掉
/// 尾部分隔符。只用于比较，不写回设置。
String _normalizedDownloadRootForSettings(String path) {
  final normalized = normalizeDownloadDestinationPath(
    path,
    appPrivateRoot: _androidAppPrivateRoot(),
  );
  var result = normalized.replaceAll('\\', '/');
  while (result.length > 1 && result.endsWith('/')) {
    result = result.substring(0, result.length - 1);
  }
  return result;
}

/// 日志用的根标记（080 R6）：只出目录 basename，绝不出完整用户路径。
///
/// 空路径 / 根目录没有可辨识的 basename，用固定占位符，避免把 `/` 或空串
/// 原样写进日志后被误读成"路径丢了"。
/// 设置页日志里的下载根标签；规则与迁移内部完全一致（最后两段路径）。
///
/// 直接复用 `downloadRootLogLabel` 而不是各写一份：事故排查时同一轮日志里
/// 会混着两边打的根名字，两份规则一旦漂移就会出现"设置页说 `p`、
/// 迁移说 `picakeep/p`"，反而更难对。
String _logDownloadRootLabel(String path) => downloadRootLogLabel(path);

/// 测试注入：为 true 时「下载目录可写」守卫一律失败（不弹「不可写」对话框）。
///
/// 生产环境永远为 false。用来覆盖「保存失败时设置不变、不写 `.nomedia`」这条
/// 路径 —— 宿主 Windows 上 [ensureWritableDownloadDestination] 对非 Android
/// 直接放行（不碰真实权限），没有这个开关就测不到失败分支。
@visibleForTesting
bool debugForceDownloadRootUnwritable = false;

/// 「保存下载目录」的持久化阶段：校验可写 → 补 `.nomedia` → 写 `settings[22]`。
///
/// 从 [_activateDownloadRoot] 抽出来是为了让单测能跳过「重开活动库」：
/// 宿主测试环境没有 Android 的真实门禁 / 建目录链路，也不需要把全局下载库
/// 拉起来（sqlite + 真实目录 IO）。
///
/// 返回写入前的旧 `settings[22]`；`null` 表示失败（校验未通过，或设置写入异常
/// 已回滚），调用方必须保持原设置不变。
///
/// [debugIsAndroid] 仅测试注入：透传给 [ensureWritableDownloadDestination]
/// 的「是否按 Android 处理」（生产永远不传 = 读真实平台）。
Future<String?> _persistVerifiedDownloadRoot(
  BuildContext context,
  String normalized, {
  required bool alreadyVerified,
  bool? debugIsAndroid,
}) async {
  if (!alreadyVerified) {
    final verified = !debugForceDownloadRootUnwritable &&
        await ensureWritableDownloadDestination(
          context,
          normalized,
          isAndroid: debugIsAndroid,
        );
    if (!verified) {
      return null;
    }
  }
  if (!context.mounted) {
    return null;
  }
  // ── 补 .nomedia（71 号）────────────────────────────────────────────────
  // 此时目录已由 `ensureWritableDownloadDestination` → `probeWritableDirectory`
  // 建好并验证可写（仅 Android 会建；桌面门禁直接放行，目录可能还不存在）。
  // 写不进去**不阻断**保存：相册多扫一遍不影响下载本身。
  if (normalized.trim().isNotEmpty) {
    await DownloadMediaVisibility.instance.load();
    final hidden = await DownloadMediaVisibility.instance.applyRoot(normalized);
    if (!hidden && App.isAndroid && context.mounted) {
      _showSettingMessage(context, '相册隔离未生效：下载内容可能出现在系统相册中'.tl);
    }
  }
  final previousPath = appdata.settings[22];
  appdata.settings[22] = normalized;
  try {
    await appdata.updateSettings();
  } catch (e) {
    appdata.settings[22] = previousPath;
    LogManager.addLog(
      LogLevel.error,
      'DownloadMigration',
      '切换下载根失败：设置写入异常（newRoot=${_logDownloadRootLabel(normalized)}）：$e',
    );
    if (context.mounted) {
      _showSettingMessage(context, '下载目录不可用，已恢复原设置'.tl);
    }
    return null;
  }
  return previousPath;
}

/// 写 `settings[22]` 并把活动库切到 [newPath]；失败回滚设置并提示。
///
/// 与 `_setDownloadPath` 的区别：**不碰 UI**（不 `setState`、不重扫）。迁移
/// prelude 在顶层函数里也要用，拿不到 `_DownloadDirTileState` 的 `setState`。
///
/// [forceReopen] 为 true 时，即使 `settings[22]` 已经等于 [newPath]，也先
/// `dispose()` 再 `init()`。用于 seed 刚把 `to/download.db` 换成新 inode 的
/// 场景：`DownloadManager.init()` 只看路径字符串，不重开就会继续读旧 inode。
///
/// 统一判据（088 第四轮）：
/// `forceReopen || 规范化(lifecycle.path) != 规范化(newPath)` ⇒ dispose → init；
/// 否则保持原来的单次 `init()`，避免每次切根都无谓关开库。
Future<bool> _activateDownloadRoot(
  BuildContext context,
  String newPath, {
  bool alreadyVerified = false,
  bool forceReopen = false,
}) async {
  final normalized = normalizeDownloadDestinationPath(
    newPath,
    appPrivateRoot: _androidAppPrivateRoot(),
  );
  final previousPath = await _persistVerifiedDownloadRoot(
    context,
    normalized,
    alreadyVerified: alreadyVerified,
  );
  if (previousPath == null) {
    return false;
  }

  final lifecycle = downloadManagerLifecycle;
  final activeRoot = _normalizedDownloadRootForSettings(
    lifecycle?.path ?? downloadManager.path ?? '',
  );
  final shouldReopen = forceReopen ||
      activeRoot != _normalizedDownloadRootForSettings(normalized);
  try {
    if (shouldReopen) {
      if (lifecycle != null) {
        // `dispose()` 是同步 `void`，必须在 `init()` 之前执行完。
        lifecycle.dispose();
      } else {
        downloadManager.dispose();
      }
    }
    if (lifecycle != null) {
      await lifecycle.init();
    } else {
      await downloadManager.init();
    }
  } catch (e) {
    LogManager.addLog(
      LogLevel.error,
      'DownloadMigration',
      '切换下载根失败：重开活动库异常（newRoot='
          '${_logDownloadRootLabel(normalized)} forceReopen=$forceReopen）：$e',
    );
    // 新目录打不开就退回原设置，别让应用停在一个不可用的下载目录上。
    appdata.settings[22] = previousPath;
    try {
      await appdata.updateSettings();
    } catch (rollbackError) {
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '切换下载根失败：回滚设置写入异常（previousRoot='
            '${_logDownloadRootLabel(previousPath)}）：'
            '$rollbackError',
      );
    }
    try {
      if (lifecycle != null) {
        await lifecycle.init();
      } else {
        await downloadManager.init();
      }
    } catch (rollbackError) {
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '切换下载根失败：回滚活动库也失败（previousRoot='
            '${_logDownloadRootLabel(previousPath)}）：'
            '$rollbackError',
      );
    }
    if (context.mounted) {
      _showSettingMessage(context, '下载目录不可用，已恢复原设置'.tl);
    }
    return false;
  }
  return true;
}

/// 供「下载目录选择引导」页设置下载目录用。
///
/// 与设置页走同一条 [_activateDownloadRoot] 链路（含权限门禁、建目录、
/// `.nomedia`、写 `settings[22]`、重开活动库、失败回滚）。**不要**在引导页
/// 里自己写 `settings[22]`：那会绕过上述所有保护。
Future<bool> applyDownloadRootFromGuide(BuildContext context, String path) =>
    _activateDownloadRoot(context, path);

/// 仅测试用：跑下载目录保存的「校验 → `.nomedia` → 写 settings[22]」阶段，
/// 跳过活动库重开（宿主测试环境不需要 sqlite，也避免把全局下载库拖进单测）。
///
/// 返回写入前的旧路径；`null` = 校验未通过或设置写入失败（已回滚）。
/// [isAndroid] 用来在桌面上覆盖「按 Android 处理」的门禁/建目录分支。
@visibleForTesting
Future<String?> debugPersistDownloadRootForTest(
  BuildContext context,
  String path, {
  bool alreadyVerified = false,
  bool? isAndroid,
}) {
  final normalized = normalizeDownloadDestinationPath(
    path,
    appPrivateRoot: _androidAppPrivateRoot(),
  );
  return _persistVerifiedDownloadRoot(
    context,
    normalized,
    alreadyVerified: alreadyVerified,
    debugIsAndroid: isAndroid,
  );
}

/// 单测 seam：直接跑迁移 prelude（跳过目录可写探针，使用临时目录夹具）。
///
/// ⚠️ 生产路径已不再调用对应的 prelude（见 [_prepareDownloadMigration] 文档），
/// 保留只为覆盖「seed 前关库 / seed 后强制重开」这套库句柄语义。
@visibleForTesting
Future<bool> debugPrepareDownloadMigrationForTest(
  BuildContext context, {
  required String from,
  required String to,
}) =>
    _prepareDownloadMigration(
      context,
      from: from,
      to: to,
      destinationVerified: true,
    );

/// 单测 seam：直接跑「搬完之后才切根」的判定（跳过可写探针）。
@visibleForTesting
Future<bool> debugCommitDownloadMigrationRootForTest(
  BuildContext context, {
  required DownloadMigrationResult result,
  required String from,
  required String to,
}) =>
    _commitDownloadMigrationRoot(context, result, from: from, to: to);

/// 单测 seam：直接跑迁移结果的**用户提示**（跳过 controller 与切根）。
///
/// 存在的理由：`_reportDownloadMigrationResult` 的文案分支（含
/// `completionCaveat` 的接出）是纯 UI 决定，只有断言屏幕上真出现的文本才能
/// 证明用户看得到；直接经 `_startDownloadMigration` 走一遍要拉起整条迁移。
@visibleForTesting
Future<void> debugReportDownloadMigrationResultForTest(
  BuildContext context, {
  required DownloadMigrationResult result,
  required String from,
  required String to,
  bool rootSwitched = true,
}) =>
    _reportDownloadMigrationResult(
      context,
      result,
      from: from,
      to: to,
      rootSwitched: rootSwitched,
    );

/// 迁移前置：确保目标库到位、`settings[22]` 指向目标、活动库已打开。
///
/// 返回 false 表示前置失败（已向用户提示），调用方直接 return。
///
/// 088 步骤 6：入口 3/4（`_startDownloadMigrationTask`）此前既不 seed 也不切
/// 设置，入口 1/2 的 seed 返回值还被丢弃 —— 源库缺失时流程照样切目录，
/// `_initDb()` 在目标建出空库，列表变 0 本。这里统一收口。
///
/// ⚠️ **088 收官后生产路径不再调用本函数**。它的顺序是 seed → 写
/// `settings[22]` → 重开库，也就是"内容还没搬完就切配置"，与用户规则
/// 「搬完才切」相反。现在设置页与任务面板都改走「引擎搬完 → 结果
/// `databaseSettled` → `_commitDownloadMigrationRoot` 切根」，库的复制由
/// `DownloadMigrationController.start` 自己负责。
///
/// 保留它只为 [debugPrepareDownloadMigrationForTest]：那两条 widget 测试覆盖
/// 的是「seed 前必须关库 / seed 后必须强制重开」这套库句柄语义，仍然有效。
/// 新增调用点请用 [_commitDownloadMigrationRoot]，不要再用这里。
Future<bool> _prepareDownloadMigration(
  BuildContext context, {
  required String from,
  required String to,
  bool destinationVerified = false,
}) async {
  // 1. 进行中下载任务守卫（整目录快路径会短暂关闭活动库）。
  if (OnlineDownloadManager.instance.tasks
      .any((t) => !t.completed && !t.cancelled)) {
    if (context.mounted) {
      await _showMessageDialog(
        context,
        '有未完成的下载任务',
        '迁移下载目录期间会短暂关闭下载数据库，正在下载的任务会写入失败。\n\n'
            '请等待当前下载任务结束（或取消）后再迁移。',
      );
    }
    return false;
  }

  // 2. seed：**必须接收返回值**。false 且源库确实有记录时，说明记录没搬过去，
  //    此时切目录会让目标直接开一个空库 —— 正是真机事故的入口。
  //
  // 088 复查 P1-1：`sourceDownloadDatabaseHasRecords` 的 `null` 表示"读不了"
  // （损坏 / 无 download 表 / 打不开），不是"没有记录"。旧代码只在 `== true`
  // 时中止，`null` 会放行；必须在 seed 之前就拦住，否则会把损坏的源库复制到
  // 目标、再在目标上开出一个不可用的活动库。
  //
  // 088 第五轮：`seedDownloadDatabase` 会把 `to/download.db` **改名**成
  // `.bak-*` 再复制源库。若活动库正开着这个文件，Windows 上 rename 会因共享
  // 冲突失败，Android 上旧 inode 仍被持有、留下孤儿句柄 —— 必须在 seed
  // **之前**先关库（第四轮只在 seed 之后重开，覆盖不到 rename 本身）。
  final seedLifecycle = downloadManagerLifecycle;
  final seedTargetRoot = _normalizedDownloadRootForSettings(to);
  final seedActiveRoot = _normalizedDownloadRootForSettings(
    seedLifecycle?.path ?? downloadManager.path ?? '',
  );
  // 只在活动库确实指向 `to` 时关：指向 `from`（或别的根）时关库没有收益，
  // 只会制造一次无谓的"无库窗口"。
  final closeBeforeSeed =
      seedTargetRoot.isNotEmpty && seedActiveRoot == seedTargetRoot;

  /// 关过库就必须负责开回来：seed 失败/异常时不能让应用停在"无库"状态。
  /// 幂等：同一个前置里最多重开一次（`_activateDownloadRoot` 自己也会 init）。
  var seedReopened = false;
  Future<void> reopenAfterFailedSeed() async {
    if (!closeBeforeSeed || seedReopened) {
      return;
    }
    seedReopened = true;
    try {
      if (seedLifecycle != null) {
        await seedLifecycle.init();
      } else {
        await downloadManager.init();
      }
    } catch (e) {
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '迁移前置失败：seed 失败后重开活动库也失败'
            '（toRoot=${_logDownloadRootLabel(to)}）：$e',
      );
    }
  }

  if (closeBeforeSeed) {
    try {
      // `dispose()` 是同步 `void`，不能 `await`；必须在 seed 的 rename 之前完成。
      if (seedLifecycle != null) {
        seedLifecycle.dispose();
      } else {
        downloadManager.dispose();
      }
    } catch (e) {
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '迁移前置失败：seed 前关闭活动库失败，已中止'
            '（toRoot=${_logDownloadRootLabel(to)}）：$e',
      );
      if (context.mounted) {
        await _showMessageDialog(
          context,
          '无法转移下载记录',
          '关闭当前下载记录库失败，下载目录保持不变。\n\n${_describeError(e)}',
        );
      }
      return false;
    }
  }

  try {
    final hasRecords = await sourceDownloadDatabaseHasRecords(from);
    if (hasRecords == null) {
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '迁移前置失败：源库无法读取，已中止'
            '（fromRoot=${_logDownloadRootLabel(from)}）',
      );
      if (context.mounted) {
        await _showMessageDialog(
          context,
          '无法读取下载记录',
          '旧目录里的下载记录无法读取（可能已损坏或没有访问权限），'
              '下载目录保持不变。\n\n请先恢复旧目录/旧库后再试。',
        );
      }
      await reopenAfterFailedSeed();
      return false;
    }
    final seeded = await seedDownloadDatabase(from: from, to: to);
    if (!seeded && hasRecords) {
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '迁移前置失败：目标库未到位，已中止'
            '（fromRoot=${_logDownloadRootLabel(from)} '
            'toRoot=${_logDownloadRootLabel(to)}）',
      );
      if (context.mounted) {
        await _showMessageDialog(
          context,
          '无法转移下载记录',
          '旧目录里的下载记录没有复制到新目录，下载目录保持不变。\n\n'
              '请确认旧目录仍然可访问后重试。',
        );
      }
      // seed 前关过库 ⇒ 这里必须开回来，否则应用停在"无库"状态。
      await reopenAfterFailedSeed();
      return false;
    }
  } catch (e) {
    LogManager.addLog(
      LogLevel.error,
      'DownloadMigration',
      '迁移前置失败：复制下载记录异常，已中止'
          '（fromRoot=${_logDownloadRootLabel(from)} '
          'toRoot=${_logDownloadRootLabel(to)}）：$e',
    );
    if (context.mounted) {
      await _showMessageDialog(
        context,
        '无法转移下载记录',
        '复制下载记录到新目录失败，下载目录保持不变。\n\n${_describeError(e)}',
      );
    }
    await reopenAfterFailedSeed();
    return false;
  }

  // 3. 切 settings[22] 并打开活动库；失败直接返回。
  if (!context.mounted) {
    // seed 前关过库、seed 已成功但页面没了 ⇒ 不能把库留在关闭状态。
    // 不写设置、不切根，只按原配置重开（下次进设置页会重新走一遍 prelude）。
    await reopenAfterFailedSeed();
    return false;
  }
  // 088 第四轮：seed 之后必须强制重开。settings[22] 可能本来就等于 `to`，
  // 而 seed 已经把 `to/download.db` 改名备份并用源库替换 —— 只调 init()
  // 会命中“路径字符串没变”的快速返回，活动库仍握着旧 inode。
  final activated = await _activateDownloadRoot(
    context,
    to,
    alreadyVerified: destinationVerified,
    forceReopen: true,
  );
  // 切根失败时 `_activateDownloadRoot` 会回滚设置并尝试重开；但它也可能在
  // 写设置之前就返回 false（可写探针失败）。seed 前关过库就必须兜底开回来，
  // 否则应用停在"无库"状态。
  if (!activated && closeBeforeSeed) {
    await reopenAfterFailedSeed();
  }
  return activated;
}

String _describeError(Object error) {
  if (error is DownloadMigrationException) {
    return error.message;
  }
  return error.toString().trim();
}

// （088 收官）原先的 `_downloadMigrationPreludeNeeded` 已删除：它只用来决定
// "这一次要不要重放 prelude（seed + 切设置）"。现在生产路径不再跑 prelude，
// 库的补齐由 `DownloadMigrationController.start` 内部按需执行 —— 那里已经在
// 同一个地方读源库、比行数、决定要不要 seed，再在外面判一次只会重复 IO。

/// 打开进度框并等待这一轮搬完；点「后台运行」只是关掉 UI，任务继续跑。
///
/// 抽成顶层函数是为了让「继续转移」入口（设置页里的独立条目）也能复用，
/// 而不必把整套对话框逻辑挂在某一个 tile 的 State 上。
///
/// **切换顺序（088 收官）**：先让引擎搬完（库由引擎内部 seed），结果里
/// `databaseSettled == true` 才写 `settings[22]`。以前是「先切设置再搬」，
/// 中途失败会把用户留在一个"配置指向新根、内容还在旧根"的半成品状态：
/// 列表按新根扫、库却是空的，看起来像下载全丢了。搬完才切让失败时配置
/// 原封不动，用户看到的仍是**能用**的旧目录。
///
/// 返回这一轮的结果：null 表示没开始 / 前置失败（已向用户提示）。
Future<DownloadMigrationResult?> _startDownloadMigrationTask(
  BuildContext context, {
  required String from,
  required String to,
  // 082 复查：主入口 `_runDownloadMigration` 传 false —— runner 只会在 move 模式
  // 的逐条目回退里算空间，UI 再算一次就是重复的 6.4 s 递归扫描。只有「继续转移」
  // 这类没有上文的入口保留兜底。
  bool checkSpace = true,
}) async {
  // 081 §5.1-10：这是「继续转移」入口，与 `_runDownloadMigration` 共用同一条
  // 守卫（整目录快路径会短暂关闭活动库，下载器并发写库会失败）。
  if (OnlineDownloadManager.instance.tasks
      .any((t) => !t.completed && !t.cancelled)) {
    if (context.mounted) {
      await _showMessageDialog(
        context,
        '有未完成的下载任务',
        '迁移下载目录期间会短暂关闭下载数据库，正在下载的任务会写入失败。\n\n'
            '请等待当前下载任务结束（或取消）后再迁移。',
      );
    }
    return null;
  }
  // 077 §4.2.7/R14：先 touch 壳单例，确保 M4 adapter 已挂监听，
  // 否则 `controller.start` 的首次 notify 会被漏掉。
  final shell = MigrationTaskController.instance;
  if (shell.isRunning) {
    await showMigrationProgressDialog(
      context: context,
      title: '迁移进行中',
      kind: shell.current!.kind,
      stageLabelBuilder: (p) => _migrationStageLabel(p.stage),
    );
    return null;
  }
  final controller = DownloadMigrationController.instance;
  // 082 复查：只有 **move 模式**（rename 失败后复制）才有"空间不足 ⇒ 禁用回退"
  // 这回事。默认 copy 模式全程 `_copyEntity`、一次 rename 都不调，预检与
  // 「不会使用复制兜底」的提示都是空转，还会白付一次 6.4 s 递归扫描。
  if (checkSpace) {
    if (!controller.preferencesLoaded) {
      try {
        await controller.loadPreferences();
      } catch (_) {}
    }
    if (controller.lowStorageMode) {
      DownloadMigrationSpaceCheck? spaceCheck;
      try {
        spaceCheck = await checkDownloadMigrationSpace(from: from, to: to);
      } catch (_) {
        spaceCheck = null;
      }
      if (spaceCheck != null && spaceCheck.reason != 'ok' && context.mounted) {
        _showSettingMessage(context, _downloadMigrationSpaceHint);
      }
    }
  }
  // 上面可能 await 了偏好/空间预检：进对话框前必须确认页面还在。
  if (!context.mounted) {
    return null;
  }
  // 088 收官：这里**不再**跑 `_prepareDownloadMigration`（seed + 切设置）。
  // 库的复制已由 `DownloadMigrationController.start` 内部完成（先关库、再
  // seed、再按需重开），下载根在 controller 的写入冻结窗口内、完全搬完之后
  // 通过 `_commitDownloadMigrationRoot` 切换。prelude 若留着，就会在内容搬完之前
  // 把 settings[22] 指向新根 —— 正是用户明确否掉的那一步。
  var switched = false;
  final task = controller.start(
    from: from,
    to: to,
    activateTarget: (result) async {
      switched = await _commitDownloadMigrationRoot(
        context,
        result,
        from: from,
        to: to,
      );
      return switched;
    },
  );
  // 079 P1-4：M4 入口同样申请/读取一次通知权限（不阻塞迁移）。
  unawaited(
      MigrationNotificationController.instance.ensureNotificationNotice());
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _MigrationProgressDialog(task: task),
  );
  // ⚠️ **必须接住异常**。以前这里是裸的 `await task`：迁移一旦在**开始前**就
  // 失败（最典型的是"目标目录在源目录内部"，参数校验直接抛），异常会从这里
  // 冒到调用方，于是——
  //   · 进度框被 `whenComplete` 收掉了（看不到任何进度）；
  //   · 结果反馈（`_reportDownloadMigrationResult`）**根本不会执行**；
  //   · 续传状态照旧留着，用户再点一次还是同样的结果。
  // 真机反馈原话就是「迁移失败卡在这里」，现象是"点了没反应、状态一直挂着"。
  DownloadMigrationResult? result;
  Object? failure;
  try {
    result = await task;
  } catch (e) {
    failure = e;
  }
  if (!context.mounted) {
    return null;
  }
  if (failure != null) {
    final reason =
        failure is DownloadMigrationException ? failure.message : '$failure';
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('迁移没能开始'.tl),
        content: Text(
          '$reason\n\n旧目录：$from\n新目录：$to\n\n'
                  '内容没有被移动，修好上面这个问题后可以再点一次「继续转移下载数据」。'
              .tl,
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('知道了'.tl),
          ),
        ],
      ),
    );
    return null;
  }
  if (result == null) {
    // 088 收官：`start` 返回 null 有两种语义（真在跑 / 前置失败）。以前前置
    // 检查在 UI 层（`_prepareDownloadMigration`），失败会自己弹窗；现在前置
    // 搬进了 controller，这里必须补上反馈，否则用户点了"继续转移"什么也
    // 看不到。设置保持原值 —— 前置失败本来就不该改配置。
    if (controller.isRunning) {
      _showSettingMessage(context, '下载目录迁移正在进行，请稍后再试'.tl);
    } else {
      await _showMessageDialog(
        context,
        '迁移没有开始',
        '下载记录的前置检查没通过（旧目录的下载记录可能读不了，或目标目录'
            '暂时不可用）。\n\n下载目录保持不变，修好后再点一次即可。',
      );
    }
    return null;
  }
  // 切换成功时，漫画与库都在新根，重扫读的是新目录；没切时重扫的仍是旧根，
  // 只是把这一轮在源侧留下的变化同步进列表，不会误导。
  await _runRescanLocalComics(context);
  if (!context.mounted) {
    return result;
  }
  await _reportDownloadMigrationResult(
    context,
    result,
    from: from,
    to: to,
    rootSwitched: switched,
  );
  return result;
}

/// 迁移结果落定后把 `settings[22]` 切到 [to]（088 收官：搬完才切）。
///
/// 返回是否真的完成了切换：
/// - 结果里 `databaseSettled == false` ⇒ **不切**。库没到位时切过去，活动库
///   会在新根开到一份不完整的记录上，用户看到的是"下载列表少了一大截"，
///   而旧根其实完好无损。
/// - 设置已经等于 [to]（续跑场景）⇒ 视为已切换，不重复写。
/// - 其余情况走 `_activateDownloadRoot`：它负责可写探针、写设置、失败回滚，
///   并按"活动库根是否已经等于新根"决定要不要重开库。
///
/// 刻意**不做** UI 收尾（不 `setState`、不重扫）：调用方可能拿不到 `State`，
/// 而且重扫要统一在切换之后做一次，避免扫两遍。
Future<bool> _commitDownloadMigrationRoot(
  BuildContext context,
  DownloadMigrationResult result, {
  required String from,
  required String to,
}) async {
  if (!result.databaseSettled) {
    LogManager.addLog(
      LogLevel.warning,
      'DownloadMigration',
      '迁移结束但下载记录未到位，保留原目录'
          '（fromRoot=${_logDownloadRootLabel(from)} '
          'toRoot=${_logDownloadRootLabel(to)} '
          'databaseStatus=${result.databaseStatus.name}）',
    );
    return false;
  }
  final normalizedTo = normalizeDownloadDestinationPath(
    to,
    appPrivateRoot: _androidAppPrivateRoot(),
  );
  final configured = normalizeDownloadDestinationPath(
    appdata.settings[22],
    appPrivateRoot: _androidAppPrivateRoot(),
  );
  if (configured == normalizedTo) {
    return true;
  }
  if (!context.mounted) {
    // 内容已就位但页面没了：补一条待续记录，否则下次启动没有任何入口
    // 告诉用户"内容在新目录、配置还在旧目录"。
    await DownloadMigrationController.instance
        .retainPendingRootSwitch(from: from, to: normalizedTo);
    return false;
  }
  // `destinationVerified: true`：迁移本身已经在 [to] 里写入了大量文件，
  // 可写性在这里已经是既成事实，再探一次只是多付一次 IO。
  final switched =
      await _activateDownloadRoot(context, normalizedTo, alreadyVerified: true);
  if (!switched) {
    // 切根失败（设置写入异常 / 重开库失败并已回滚）。内容与库都在新根，配置
    // 却回到旧根 —— 这条待续记录是用户唯一能重试的抓手。
    await DownloadMigrationController.instance
        .retainPendingRootSwitch(from: from, to: normalizedTo);
  }
  return switched;
}

Future<void> _reportDownloadMigrationResult(
  BuildContext context,
  DownloadMigrationResult result, {
  required String from,
  required String to,
  bool rootSwitched = true,
}) async {
  // 以文件系统的实际状态为准：旧目录还有东西就是没搬完。
  // 传 `to` 才能排除"通往目标的那条路径"（目标在源目录内部时它会永远留在源里，
  // 不排除就永远判不出搬完）。
  final remaining = await hasPendingDownloadEntries(from, to: to);
  if (!context.mounted) {
    return;
  }
  // 088：目录空不等于迁移成功 —— 库没到位（databaseSettled == false）或仍有
  // 条目失败时，必须走"未完成"对话框，不能报"已全部在新目录"。
  //
  // 088 收官：还要看下载根有没有真的切过去。`rootSwitched == false` 时
  // 目录与库都**仍在旧根**，"已全部在新目录"是错的 —— 必须走未完成弹窗
  // 并说明"已保留原目录"。
  if (!remaining &&
      result.databaseSettled &&
      result.failures.isEmpty &&
      rootSwitched) {
    // 114：`databaseSettled` 只说明**新根**的记录到位了，它不等于"旧目录可以
    // 随手删"—— copy 模式与「move 逐条目」都不搬也不删源 `download.db`，旧目录
    // 里那份是迁移前的记录副本。三态判定按设计忽略 `download.db`（T9），不会替
    // 用户报警，所以这句必须由这里说出去：否则用户删掉旧目录，那批迁移前的记录
    // 就永久没了（`DownloadMigrationResult.completionCaveat` 是唯一出处）。
    final caveat = result.completionCaveat;
    final banner = result.movedEntries > 0
        ? '已转移 ${result.movedEntries} 项数据到新目录'
        : '下载数据已全部在新目录';
    _showSettingMessage(
      context,
      caveat == null ? banner : '$banner\n$caveat',
    );
    return;
  }
  await _showDownloadMigrationIncomplete(
    context,
    result,
    from: from,
    to: to,
    sourceRemaining: remaining,
    rootSwitched: rootSwitched,
  );
}

Future<void> _showDownloadMigrationIncomplete(
  BuildContext context,
  DownloadMigrationResult result, {
  required String from,
  required String to,
  bool sourceRemaining = true,
  bool rootSwitched = true,
}) async {
  final lines = <String>[
    // 088 收官：`rootSwitched == false` 说明设置与活动库都还留在旧根，此时
    // 别说"下载记录没到位"（那是切到新根之后的说法），要说清楚"仍在原目录"。
    !rootSwitched
        ? '下载记录没有到位，下载目录已保留在原来的位置。'
        : sourceRemaining
            ? '旧目录里还有未转移的内容。'
            : '旧目录里的文件已经搬完，但下载记录还没到位。',
  ];
  if (result.movedEntries > 0) {
    lines.add('本次已转移 ${result.movedEntries} 项。');
  }
  if (result.skippedEntries > 0) {
    lines.add('另有 ${result.skippedEntries} 项此前已经转移。');
  }
  if (result.failures.isNotEmpty) {
    lines.add('');
    // 088 复查 P3：copy 模式在终局闸门之前就删掉了源目录，实际只保住源库；
    // 旧文案"旧目录/旧库已保留"会说谎。
    lines.add('以下项目没有完成（旧库已保留）：');
    for (final failure in result.failures.take(5)) {
      lines.add('· $failure');
    }
    if (result.failures.length > 5) {
      lines.add('· …以及另外 ${result.failures.length - 5} 项');
    }
  }
  lines.add('');
  lines.add(!rootSwitched
      // 没切就别说"新目录已经在用"：配置与活动库都还在旧根。
      ? '下载仍使用原目录，内容可以稍后继续转移。'
      : sourceRemaining
          ? '新目录已经在用，可以稍后继续搬剩下的部分。'
          : '目录已经在新位置；下载记录补齐前列表可能显示不全，可以稍后继续。');

  final again = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('转移未完成'.tl),
      content: SingleChildScrollView(child: Text(lines.join('\n').tl)),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text('稍后继续'.tl),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text('继续转移'.tl),
        ),
      ],
    ),
  );
  if (again == true && context.mounted) {
    await _startDownloadMigrationTask(context, from: from, to: to);
  }
}

/// 「存储紧张时的迁移」开关：只影响迁移方式，其余行为一概不变。
class _LowStorageMigrationTile extends StatefulWidget {
  const _LowStorageMigrationTile();

  @override
  State<_LowStorageMigrationTile> createState() =>
      _LowStorageMigrationTileState();
}

class _LowStorageMigrationTileState extends State<_LowStorageMigrationTile> {
  @override
  void initState() {
    super.initState();
    unawaited(DownloadMigrationController.instance.loadPreferences());
  }

  @override
  Widget build(BuildContext context) {
    final controller = DownloadMigrationController.instance;
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) => SwitchListTile(
        secondary: const Icon(Icons.sd_storage_outlined),
        title: Text('存储紧张时的迁移'.tl),
        subtitle: Text(
          controller.lowStorageMode
              ? '搬一本删一本，峰值占用最小；转移过程中旧目录会逐步变空'.tl
              : '先把全部内容复制过去，确认没失败后再清理旧目录'.tl,
        ),
        value: controller.lowStorageMode,
        onChanged: controller.setLowStorageMode,
      ),
    );
  }
}

/// 「允许系统相册索引下载内容」（080 P2-2）。
///
/// ## 产品语义
///
/// 下载内容是 App 自己的本地库，**默认不该进系统相册**。关：下载根写
/// `.nomedia`，MediaScanner 跳过整棵下载树；开：删掉标记并批量 `scanFile`
/// 让图库重新看到（`.nomedia` 只挡后续扫描，已索引的旧行要靠
/// `forgetPaths`/`scanFiles` 通知）。
///
/// ## 落点
///
/// `SharedPreferences`（`download_root_media_visible`，默认 false），**不新增
/// settings 索引**（0–179 已满、177 不可复用）。开关状态只以它为准，
/// `.nomedia` 存在性只做结果校验。
///
/// ## 失败提示
///
/// 任何根应用失败都会弹 SnackBar（`_showSettingMessage`），不静默。
class _DownloadRootMediaVisibleTile extends StatefulWidget {
  const _DownloadRootMediaVisibleTile();

  @override
  State<_DownloadRootMediaVisibleTile> createState() =>
      _DownloadRootMediaVisibleTileState();
}

/// 测试 seam：`_DownloadRootMediaVisibleTile` 解析"本次要应用开关的根"。
///
/// 生产为 null → 走真实解析（`DownloadManager` 的当前根 + Pixiv 根）。widget
/// 测试里 `DownloadManager.init()` 会开 sqlite、`Directory.list` 是真实 IO，
/// 都会把 `pumpAndSettle` 卡死，所以只注入一个临时目录。
@visibleForTesting
Future<List<String>> Function()? debugDownloadMediaRootsResolver;

class _DownloadRootMediaVisibleTileState
    extends State<_DownloadRootMediaVisibleTile> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(DownloadMediaVisibility.instance.load());
  }

  String _basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    final index = normalized.lastIndexOf('/');
    return index < 0 ? normalized : normalized.substring(index + 1);
  }

  Future<List<String>> _resolveRoots() async {
    final override = debugDownloadMediaRootsResolver;
    if (override != null) return override();
    final roots = <String>[];
    final current = await _resolveCurrentDownloadRoot();
    if (current != null && current.trim().isNotEmpty) {
      roots.add(current.trim());
    }
    final pixiv = effectivePixivDownloadRoot().trim();
    if (pixiv.isNotEmpty && !roots.contains(pixiv)) {
      roots.add(pixiv);
    }
    return roots;
  }

  Future<void> _toggle(bool value) async {
    if (_busy) return;
    setState(() => _busy = true);
    final visibility = DownloadMediaVisibility.instance;
    final roots = await _resolveRoots();
    // 只对**存在**的根写/删标记：不存在的根没有可隐藏/可显示的内容。
    final existing =
        roots.where((root) => Directory(root).existsSync()).toList();
    final failed = await visibility.setVisible(value, roots: existing);
    if (!mounted) return;
    setState(() => _busy = false);
    if (failed.isNotEmpty) {
      _showSettingMessage(
        context,
        '相册索引开关未完全生效：${failed.map(_basename).join('、')}',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final visibility = DownloadMediaVisibility.instance;
    return AnimatedBuilder(
      animation: visibility,
      builder: (context, _) => SwitchListTile(
        secondary: const Icon(Icons.photo_library_outlined),
        title: Text('允许系统相册索引下载内容'.tl),
        subtitle: Text(
          visibility.visible
              ? '下载内容会出现在系统相册；迁移后相册/媒体进程可能反复扫描'.tl
              : '下载内容不进系统相册，相册/媒体进程不会扫描下载目录'.tl,
        ),
        value: visibility.visible,
        onChanged: _busy ? null : _toggle,
      ),
    );
  }
}

/// 用户数据导入 / 导出，**格式与原项目 PicaComic 的 `.picadata` 互通**。
///
/// ## 落盘方式（2026-11-21 用户诉求：导出要能选保存位置）
///
/// - **Android 导出**两个入口并存：
///   1. [UserDataExportMode.internalDirectory]：应用内目录浏览器选目录，
///      写 `<目录>/userData.picadata`；同名先确认覆盖。需要存储权限，
///      浏览器门禁会引导（直接写裸路径的前提）。**首次（无记忆）打开位置为
///      共享存储根，之后按 `user_data_export_directory` 记忆打开**。
///   2. [UserDataExportMode.systemSaveDialog]：系统「保存到…」（SAF
///      `ACTION_CREATE_DOCUMENT`），用户可自选任意位置/云盘并改文件名，
///      **不需要存储权限**——这就是它必须和 1 并存的理由。
///   Android 上**不再提供分享入口**（用户明确不要；两个入口已覆盖场景）。
/// - **桌面**：应用内浏览器不可用（非 Android 直接返回 null），走系统保存
///   对话框；保存对话框起不来时回退分享面板。
/// - **导入**：Android 用应用内文件浏览器（只列 `.picadata`），初始目录恒为
///   设备共享存储根（不记忆上次目录）；其它平台保留系统文件选择器。
///
/// 导出/导入的数据逻辑全部仍在 `UserDataTransfer`，这里只决定“存到哪、怎么选”。
class _UserDataTransferTiles extends StatefulWidget {
  const _UserDataTransferTiles();

  @override
  State<_UserDataTransferTiles> createState() => _UserDataTransferTilesState();
}

/// 导出落盘方式。
enum UserDataExportMode {
  /// Android：应用内目录浏览器 → 写 `<目录>/userData.picadata`。
  internalDirectory,

  /// Android：系统「保存到…」（SAF），不需要存储权限。
  systemSaveDialog,

  /// 桌面：系统保存对话框（file_selector），选完由本应用写字节。
  desktopSaveDialog,

  /// 兜底：系统分享面板（没有可用保存对话框的平台）。
  shareSheet,
}

/// 导入文件来源。
enum UserDataImportMode {
  /// Android：应用内文件浏览器（只列 `.picadata`）。
  internalFileBrowser,

  /// 其它平台：系统文件选择器。
  systemFilePicker,
}

/// 导出/导入的平台判断注入点。
///
/// 单测跑在桌面上（`Platform.isAndroid` 恒为 false），没有注入点就永远测不到
/// Android 分支。做法对齐 `AndroidApplicationId.androidPlatformOverride`：
/// 生产为 null → 读真实平台；测试注入 true/false 覆盖。
@visibleForTesting
class UserDataTransferPlatformOverride {
  static bool? android;
  static bool? desktop;

  @visibleForTesting
  static void reset() {
    android = null;
    desktop = null;
  }
}

/// 导入文件选择器的调用签名（生产 = 直接调 [openInternalDirectoryBrowser]）。
///
/// 桌面单测里 [openInternalDirectoryBrowser] 因非 Android 直接返回 null，看不到
/// 实参；这里给 widget 测试一个可注入的记录型 opener，锁住「导入不传初始目录」。
typedef UserDataImportBrowserOpener = Future<String?> Function(
  BuildContext context, {
  required String title,
  required DirectoryBrowserPurpose purpose,
  List<String>? fileExtensions,
  String? initialPath,
});

/// [UserDataImportBrowserOpener] 的测试注入点。
///
/// 做法对齐 [UserDataTransferPlatformOverride]：生产为 null → 直接调生产实现；
/// 测试注入记录型闭包后即可断言实际传了哪些实参。**仅测试使用**。
@visibleForTesting
class UserDataImportBrowserOpenerOverride {
  static UserDataImportBrowserOpener? opener;

  @visibleForTesting
  static void reset() => opener = null;
}

/// 导出目录选择器的调用签名（生产 = 直接调 [openInternalDirectoryBrowser]）。
///
/// 与 [UserDataImportBrowserOpener] 同一思路：桌面单测里
/// [openInternalDirectoryBrowser] 因非 Android 直接返回 null，看不到实参；
/// 这里给 widget 测试一个可注入的记录型 opener，锁住「首次导出不传初始目录」。
typedef UserDataExportBrowserOpener = Future<String?> Function(
  BuildContext context, {
  required String title,
  required DirectoryBrowserPurpose purpose,
  String? initialPath,
});

/// [UserDataExportBrowserOpener] 的测试注入点。
///
/// 生产 null → 直接调生产实现；测试注入记录型闭包后即可断言实际传了哪些实参。
/// **仅测试使用**。
@visibleForTesting
class UserDataExportBrowserOpenerOverride {
  static UserDataExportBrowserOpener? opener;

  @visibleForTesting
  static void reset() => opener = null;
}

bool _userDataIsAndroid() =>
    UserDataTransferPlatformOverride.android ?? App.isAndroid;

bool _userDataIsDesktop() =>
    UserDataTransferPlatformOverride.desktop ?? App.isDesktop;

/// 把“平台”翻译成“可用的导出入口”，顺序即 UI 展示顺序。
///
/// 纯函数：不读平台、不碰 channel，所以 Android / 桌面两个分支都能直接断言。
List<UserDataExportMode> resolveUserDataExportModes({
  bool? isAndroid,
  bool? isDesktop,
}) {
  final android = isAndroid ?? _userDataIsAndroid();
  final desktop = isDesktop ?? _userDataIsDesktop();
  if (android) {
    // 两个入口都要：应用内选择器适合“我就要存到某个自建目录”，
    // 系统保存适合“存到任意位置/云盘且不想给存储权限”。
    return const <UserDataExportMode>[
      UserDataExportMode.internalDirectory,
      UserDataExportMode.systemSaveDialog,
    ];
  }
  if (desktop) {
    return const <UserDataExportMode>[UserDataExportMode.desktopSaveDialog];
  }
  return const <UserDataExportMode>[UserDataExportMode.shareSheet];
}

/// 导入来源按平台分派。纯函数，理由同上。
UserDataImportMode resolveUserDataImportMode({bool? isAndroid}) =>
    (isAndroid ?? _userDataIsAndroid())
        ? UserDataImportMode.internalFileBrowser
        : UserDataImportMode.systemFilePicker;

class _UserDataTransferTilesState extends State<_UserDataTransferTiles> {
  bool _busy = false;

  static const String _exportDirectoryPrefsKey = 'user_data_export_directory';

  Future<void> _showDetails(
    String title,
    UserDataTransferResult result, {
    String? extraLine,
  }) {
    // warnings 是“没失败但要用户知道”的事（分组元数据缺失已降级等），
    // 只显示 details 会让这类信息彻底丢失。
    final lines = <String>[
      if (extraLine != null && extraLine.trim().isNotEmpty) ...<String>[
        extraLine.trim(),
        '',
      ],
      ...result.details,
      if (result.warnings.isNotEmpty) ...<String>[
        '',
        '注意：',
        ...result.warnings.map((warning) => '· $warning'),
      ],
    ];
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title.tl),
        content: SingleChildScrollView(
          child: Text(
            '${result.message}\n\n${lines.join('\n')}',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('知道了'.tl),
          ),
        ],
      ),
    );
  }

  String _joinPath(String directory, String name) {
    final trimmed = directory.trim();
    if (trimmed.isEmpty) {
      return name;
    }
    return trimmed.endsWith('/') || trimmed.endsWith('\\')
        ? '$trimmed$name'
        : '$trimmed/$name';
  }

  String? _parentOf(String path) {
    final normalized = path.trim().replaceAll('\\', '/');
    final index = normalized.lastIndexOf('/');
    if (index <= 0) {
      return null;
    }
    return normalized.substring(0, index);
  }

  String _cacheUserDataPath() =>
      '${App.cachePath}${Platform.pathSeparator}$kUserDataDefaultFileName';

  Future<String?> _savedDirectory(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final value = prefs.getString(key)?.trim() ?? '';
      return value.isEmpty ? null : value;
    } catch (_) {
      return null;
    }
  }

  Future<void> _rememberDirectory(String key, String? directory) async {
    final value = directory?.trim() ?? '';
    if (value.isEmpty) {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, value);
    } catch (_) {
      // 记住位置只是便利；写不进去不影响导出，下一次首次落共享存储根（无记忆时）。
    }
  }

  Future<bool> _confirmExport() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('导出用户数据'.tl),
        content: Text(
          '将导出设置、账号资料与登录凭据、历史记录与本地收藏。\n\n'
                  '不含已下载的漫画与下载记录。导出的文件可以被原项目导入，反之亦然。'
              .tl,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消'.tl),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('导出'.tl),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  /// 导出到缓存并返回结果；失败时已弹过错误框，返回 null。
  Future<({UserDataTransferResult result, String outFile})?> _exportToCache() async {
    final out = _cacheUserDataPath();
    final result = await UserDataTransfer.export(outFile: out);
    if (!mounted) {
      return null;
    }
    if (!result.ok) {
      await _showDetails('导出失败', result);
      return null;
    }
    return (result: result, outFile: out);
  }

  // ── 入口 1：应用内目录浏览器 ──────────────────────────────────────────

  Future<void> _exportViaInternalDirectory() async {
    if (_busy) {
      return;
    }
    if (!await _confirmExport() || !mounted) {
      return;
    }
    final initial = await _savedDirectory(_exportDirectoryPrefsKey);
    if (!mounted) {
      return;
    }
    final opener =
        UserDataExportBrowserOpenerOverride.opener ??
            openInternalDirectoryBrowser;
    final directory = await opener(
      context,
      title: '选择导出位置'.tl,
      purpose: DirectoryBrowserPurpose.downloadDestination,
      initialPath: initial,
    );
    if (directory == null || !mounted) {
      return;
    }

    final outFile = _joinPath(directory, kUserDataDefaultFileName);
    var exists = false;
    try {
      exists = await File(outFile).exists();
    } catch (_) {
      // 判断失败不当成“已存在”：宁可让写操作自己报错，也不要无谓地弹覆盖确认。
    }
    if (!mounted) {
      return;
    }
    if (exists) {
      final overwrite = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('文件已存在'.tl),
          content: Text('$outFile\n\n覆盖这个文件？原文件内容会被替换。'.tl),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('取消'.tl),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text('覆盖'.tl),
            ),
          ],
        ),
      );
      if (overwrite != true || !mounted) {
        return;
      }
    }

    setState(() => _busy = true);
    try {
      final result = await UserDataTransfer.export(outFile: outFile);
      if (!mounted) {
        return;
      }
      if (!result.ok) {
        await _showDetails('导出失败', result);
        return;
      }
      await _rememberDirectory(_exportDirectoryPrefsKey, directory);
      if (!mounted) {
        return;
      }
      await _showDetails(
        '导出完成',
        result,
        extraLine: '已保存到：$outFile',
      );
      if (!mounted) {
        return;
      }
      _showSettingMessage(context, '已导出到 $outFile');
    } catch (e) {
      if (mounted) {
        _showSettingMessage(context, '导出失败：$e');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  // ── 入口 2：系统「保存到…」（Android SAF） ─────────────────────────────

  Future<void> _exportViaSystemSave() async {
    if (_busy) {
      return;
    }
    if (!await _confirmExport() || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      final exported = await _exportToCache();
      if (exported == null || !mounted) {
        return;
      }
      final bytes = await File(exported.outFile).readAsBytes();
      if (!mounted) {
        return;
      }
      // file_picker 8.x 的 Android 实现是 ACTION_CREATE_DOCUMENT + 自己写
      // bytes（FilePickerDelegate.saveFile → contentResolver.openOutputStream），
      // 所以这里传入 bytes 确实会把文件落盘；返回的是系统算出的参考路径
      // （Downloads/<文件名>），用户可能存到 SD 卡/云盘，故不当成可验证路径。
      final savedPath = await FilePicker.platform.saveFile(
        dialogTitle: '保存用户数据'.tl,
        fileName: kUserDataDefaultFileName,
        type: FileType.any,
        bytes: bytes,
      );
      if (!mounted || savedPath == null) {
        // null = 用户取消，不是失败，不弹错误。
        return;
      }
      await _rememberDirectory(_exportDirectoryPrefsKey, _parentOf(savedPath));
      if (!mounted) {
        return;
      }
      await _showDetails(
        '导出完成',
        exported.result,
        extraLine: '系统保存对话框返回的位置：$savedPath\n'
            '（若你存到 SD 卡/云盘，以系统里实际保存的结果为准）',
      );
      if (!mounted) {
        return;
      }
      _showSettingMessage(context, '已保存 $kUserDataDefaultFileName');
    } catch (e) {
      if (mounted) {
        _showSettingMessage(context, '导出失败：$e');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  // ── 桌面：系统保存对话框（选完自己写字节） ─────────────────────────────

  Future<void> _exportViaDesktopSaveDialog() async {
    if (_busy) {
      return;
    }
    if (!await _confirmExport() || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      final exported = await _exportToCache();
      if (exported == null || !mounted) {
        return;
      }
      FileSaveLocation? location;
      try {
        location = await getSaveLocation(suggestedName: kUserDataDefaultFileName);
      } catch (e) {
        // 没有可用的系统保存对话框（例如 Linux 缺 portal/zenity）：回退分享，
        // 与改动前的行为一致，不让桌面用户失去导出能力。
        await Share.shareXFiles(
          <XFile>[XFile(exported.outFile)],
          text: 'PicaKeep 用户数据',
        );
        if (mounted) {
          _showSettingMessage(context, '已交给系统分享面板：$e');
        }
        return;
      }
      if (location == null || !mounted) {
        return;
      }
      // 桌面版 saveFile 只返回路径、不写字节（file_picker 文档明确），
      // 这里用 XFile.saveTo 自己落盘 —— 与日志导出的既有做法一致。
      await XFile(exported.outFile).saveTo(location.path);
      if (!mounted) {
        return;
      }
      await _rememberDirectory(_exportDirectoryPrefsKey, _parentOf(location.path));
      if (!mounted) {
        return;
      }
      await _showDetails(
        '导出完成',
        exported.result,
        extraLine: '已保存到：${location.path}',
      );
      if (!mounted) {
        return;
      }
      _showSettingMessage(context, '已导出到 ${location.path}');
    } catch (e) {
      if (mounted) {
        _showSettingMessage(context, '导出失败：$e');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _exportViaShareSheet() async {
    if (_busy) {
      return;
    }
    if (!await _confirmExport() || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      final exported = await _exportToCache();
      if (exported == null || !mounted) {
        return;
      }
      await Share.shareXFiles(
        <XFile>[XFile(exported.outFile)],
        text: 'PicaKeep 用户数据',
      );
    } catch (e) {
      if (mounted) {
        _showSettingMessage(context, '导出失败：$e');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  // ── 导入 ──────────────────────────────────────────────────────────────

  Future<void> _import() async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('导入用户数据'.tl),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '将导入设置、账号资料与登录凭据、历史记录与本地收藏。\n\n'
              '· 设置与账号：设置按导入规则覆盖或合并；'
              'R18 内置源开关按「本机已开或导入已开」合并，导入成功后立即生效；\n'
              '· 历史与本地收藏：**合并**，本应用已有的记录不会被删除。\n\n'
              '账号、凭据与部分运行状态仍需彻底关闭应用后重新打开才会完整加载。'
                  .tl,
            ),
            const SizedBox(height: 4),
            // 引导入口放在 content 底部而不是 actions 里：AlertDialog.actions
            // 内部是 OverflowBar，窄屏放不下时会把 Row 换成 Column；此时往
            // actions 里塞 Spacer / Expanded 会因无界高度直接抛布局异常。
            // 放 content 里还能让入口与说明文字左对齐，且不挤占底部操作按钮。
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  minimumSize: const Size(0, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.help_outline, size: 16),
                label: Text('看不懂？进入引导'.tl),
                onPressed: () {
                  // 先关掉确认对话框，避免引导页返回时它还留在栈上。
                  Navigator.of(ctx).pop(false);
                  // ctx 属于即将卸载的对话框子树，入栈要用 State 的 context。
                  Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const ImportGuidePage(),
                  ));
                },
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消'.tl),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('选择文件'.tl),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    if (resolveUserDataImportMode() == UserDataImportMode.internalFileBrowser) {
      final opener =
          UserDataImportBrowserOpenerOverride.opener ??
              openInternalDirectoryBrowser;
      final path = await opener(
        context,
        title: '选择要导入的数据包（.picadata / .venera）'.tl,
        purpose: DirectoryBrowserPurpose.pickFile,
        fileExtensions: const <String>['picadata', 'venera'],
      );
      if (path == null || !mounted) {
        return;
      }
      await _runImport(path);
      return;
    }

    FilePickerResult? picked;
    try {
      picked = await FilePicker.platform.pickFiles();
    } catch (e) {
      if (mounted) {
        _showSettingMessage(context, '打开文件选择器失败：$e');
      }
      return;
    }
    final path = picked?.files.singleOrNull?.path;
    if (path == null || !mounted) return;
    await _runImport(path);
  }

  Future<void> _runImport(String path) async {
    // 两种包的结构不同：`.picadata` 是本应用/原项目互通格式（设置会按规则
    // 合并写回），`.venera` 是 venera 的导出包（**不导入设置**，且三张库表
    // 需要转换后落库）。因此按扩展名分派到两个独立入口。
    final isVenera = path.toLowerCase().endsWith('.venera');
    setState(() => _busy = true);
    try {
      final result = isVenera
          ? await UserDataTransfer.importVenera(path)
          : await UserDataTransfer.import(path);
      if (!mounted) return;
      if (result.ok) {
        if (isVenera) {
          // venera 包不写设置，所以不广播显示设置变更；但收藏/历史/图片收藏
          // 变了，仍需刷新来源可用性与应用级监听者。
          ComicSource.notifyAvailabilityChanged();
          App.updater?.call();
          await _showDetails('导入完成', result);
          if (!mounted) return;
          _showSettingMessage(
              context, '导入已写入。账号、凭据和登录状态请彻底关闭并重新打开应用后检查。');
        } else {
          // 221 已在导入归一化中按「本机已开 OR 导入已开」合并并写回；这里只补
          // 即时刷新通知，覆盖显示类页面、来源列表监听者与 MaterialApp 外壳。
          App.notifyDisplaySettingsChanged();
          ComicSource.notifyAvailabilityChanged();
          App.updater?.call();
          await _showDetails('导入完成，设置已生效', result);
          if (!mounted) return;
          _showSettingMessage(
              context, '导入已写入。R18 内置源开关已按合并规则生效；账号、凭据和登录状态请彻底关闭并重新打开应用后检查。');
        }
      } else {
        await _showDetails('导入失败', result);
      }
    } catch (e) {
      if (mounted) {
        _showSettingMessage(context, '导入失败：$e');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Widget _buildExportActionButton(UserDataExportMode mode) {
    final (IconData icon, String label) = switch (mode) {
      UserDataExportMode.internalDirectory => (
          Icons.folder_open,
          '选择位置导出'.tl,
        ),
      UserDataExportMode.systemSaveDialog => (
          Icons.save_alt,
          '系统保存…'.tl,
        ),
      UserDataExportMode.desktopSaveDialog => (
          Icons.save_alt,
          '保存到…'.tl,
        ),
      UserDataExportMode.shareSheet => (
          Icons.ios_share,
          '分享'.tl,
        ),
    };
    final onPressed = switch (mode) {
      UserDataExportMode.internalDirectory => _exportViaInternalDirectory,
      UserDataExportMode.systemSaveDialog => _exportViaSystemSave,
      UserDataExportMode.desktopSaveDialog => _exportViaDesktopSaveDialog,
      UserDataExportMode.shareSheet => _exportViaShareSheet,
    };
    return SizedBox(
      height: 44,
      child: FilledButton.tonalIcon(
        onPressed: _busy ? null : onPressed,
        icon: Icon(icon, size: 18),
        label: Text(
          label,
          style: const TextStyle(fontSize: 12),
        ),
        style: FilledButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final modes = resolveUserDataExportModes();
    final theme = Theme.of(context);
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.sim_card_download),
          title: Text('导出用户数据'.tl),
          subtitle: Text(
            switch (modes) {
              // Android 两个入口都保留：应用内选目录（需存储权限）/
              // 系统保存（不需要权限，可自选位置与文件名）。
              [_, _] => '设置、账号、历史与本地收藏（不含下载数据）；'
                  '可选应用内目录或系统保存位置'.tl,
              _ => '设置、账号、历史与本地收藏（不含下载数据）'.tl,
            },
          ),
          trailing: _busy
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : null,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final mode in modes) _buildExportActionButton(mode),
            ],
          ),
        ),
        if (theme.useMaterial3) const SizedBox(height: 4),
        ListTile(
          leading: const Icon(Icons.data_object),
          title: Text('导入用户数据'.tl),
          subtitle: Text(
            switch (resolveUserDataImportMode()) {
              UserDataImportMode.internalFileBrowser =>
                '从应用内选择 .picadata / .venera 数据包（原项目导出、本应用备份或 venera 导出）'.tl,
              UserDataImportMode.systemFilePicker =>
                '从原项目导出的数据包、本应用的备份或 venera 导出包导入'.tl,
            },
          ),
          trailing: const Icon(Icons.arrow_right),
          onTap: _busy ? null : _import,
        ),
        // 70 号：导入指引入口。紧跟在导入 tile 之后，让「不知道从哪下手」
        // 的用户可以先跟着引导走一遍，再回到上面的导入动作。
        ListTile(
          leading: const Icon(Icons.auto_awesome),
          title: Text('导入指引'.tl),
          subtitle: Text('不确定怎么导入？跟着走一遍'.tl),
          trailing: const Icon(Icons.arrow_right),
          onTap: _busy
              ? null
              : () => Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const ImportGuidePage(),
                  )),
        ),
      ],
    );
  }
}

/// 仅测试用：把用户数据导入/导出区单独渲染出来。
///
/// `_UserDataTransferTiles` 是库内私有类；整页 `SettingsPage` 会拉起下载库、
/// 迁移面板等重 IO，不适合只为断言“有几个导出按钮”就整页挂载。这个入口与
/// [buildInternalDirectoryBrowserPageForTest] 同做法：只暴露 widget，不碰
/// 生产路径。**不要在生产代码里调用。**
@visibleForTesting
Widget buildUserDataTransferTilesForTest() => const _UserDataTransferTiles();

/// 仅测试用：把「本应用下载目录」tile 单独渲染出来。
///
/// 用于桌面端默认路径呈现 / Windows POSIX 警告的 widget 断言；整页
/// `SettingsPage` 会拉起下载库与迁移面板等重 IO，不适合只为测一个 tile 整页挂载。
@visibleForTesting
Widget buildDownloadDirTileForTest() => const _DownloadDirTile();

/// 仅测试用：把「原应用下载目录」tile 单独渲染出来。
///
/// 与 [buildDownloadDirTileForTest] 同做法：整页 `SettingsPage` 会拉起迁移面板
/// 等重 IO；这里只挂一个 tile。用于断言它的路径对话框**不出现**「进入引导」
/// 按钮（71 号 D3b 回归），以及点按「浏览」时 purpose 是只读来源。
@visibleForTesting
Widget buildOriginalDownloadDirTileForTest() => const _OriginalDownloadDirTile();

/// 未完成的迁移入口。没有待续任务时整条不渲染。
class _PendingDownloadMigrationTile extends StatefulWidget {
  const _PendingDownloadMigrationTile();

  @override
  State<_PendingDownloadMigrationTile> createState() =>
      _PendingDownloadMigrationTileState();
}

class _PendingDownloadMigrationTileState
    extends State<_PendingDownloadMigrationTile> {
  PendingDownloadMigration? _pending;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final controller = DownloadMigrationController.instance;
    final pending = await controller.loadPending();
    if (pending == null) {
      if (mounted) {
        setState(() => _pending = null);
      }
      return;
    }
    // 记录可能已经过期（用户自己把旧目录内容搬走/删了），以文件系统为准。
    // 同样要带上 `to`：目标在源目录内部时，"通往目标的路径"是**应当**留在源里的，
    // 否则这个入口会在迁移真正完成后仍然一直显示（真机实证）。
    final stillPending =
        await hasPendingDownloadEntries(pending.from, to: pending.to);
    if (!mounted) {
      return;
    }
    // 088 收官：配置已经等于 `to` 且源目录确实空了 ⇒ 这条记录只是"上次切根
    // 没写成"的残留（`retainPendingRootSwitch`）。再做一次迁移没有意义，
    // 留着只会让入口一直显示。清掉它（内容与库都在 `to`，配置也指向 `to`）。
    if (!stillPending &&
        _normalizedDownloadRootForSettings(pending.to) ==
            _normalizedDownloadRootForSettings(appdata.settings[22])) {
      await controller.retainPendingRootSwitchDone();
      if (mounted) {
        setState(() => _pending = null);
      }
      return;
    }
    // 088 步骤 7：源目录空了不等于迁移完成 —— 库没到位时 pending 仍在，
    // 入口必须继续显示（否则用户失去唯一的"继续转移"提示）。
    //
    // 088 收尾 P2-2：旧记录可能没有 `databasePending` 字段（缺省 false），
    // 而且 `fromJson` 只能从"旧 gate 写进来的 download.db"推断库状态。
    // 两者都没有时，这里再按文件系统补一条判据：**源空 + 目标无库（或目标
    // 落后于源库）⇒ 显示**。只在"本来要隐藏"时才读库，不给正常路径加开销。
    var databasePending = pending.databasePending;
    if (!stillPending && !databasePending) {
      final targetRows = await downloadDatabaseRowCount(pending.to);
      final sourceRows = await downloadDatabaseRowCount(pending.from);
      if (!mounted) {
        return;
      }
      databasePending = targetRows == null ||
          (sourceRows != null && sourceRows > 0 && targetRows < sourceRows);
    }
    setState(
        () => _pending = (stillPending || databasePending) ? pending : null);
  }

  @override
  Widget build(BuildContext context) {
    final pending = _pending;
    if (pending == null) {
      return const SizedBox.shrink();
    }
    return ListTile(
      leading: Icon(
        Icons.drive_file_move_outline,
        color: Theme.of(context).colorScheme.primary,
      ),
      title: Text('继续转移下载数据'.tl),
      // 088 收官：`databasePending` 现在也覆盖"内容已搬完、但下载根还没切"
      // （`retainPendingRootSwitch`）—— 两者对用户都是"还没收尾，再点一次"，
      // 所以副标题不再断言"下载记录没到位"，只说"上次没做完"。
      subtitle: Text(
        ('上次没做完，仍在使用原目录：${pending.from}').tl,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: const Icon(Icons.arrow_right),
      onTap: () async {
        await _startDownloadMigrationTask(
          context,
          from: pending.from,
          to: pending.to,
        );
        if (mounted) {
          await _refresh();
        }
      },
    );
  }
}

class _DownloadDirTile extends StatefulWidget {
  const _DownloadDirTile();

  @override
  State<_DownloadDirTile> createState() => _DownloadDirTileState();
}

class _DownloadDirTileState extends State<_DownloadDirTile> {
  /// 默认下载根只解析一次（P0：设置页显示实际默认位置）。
  late final Future<String> _defaultRootFuture = defaultDownloadRoot();

  Future<String> _resolveDefaultRootForDialog() async {
    try {
      return await _defaultRootFuture;
    } catch (_) {
      // 取不到默认根时不阻塞对话框；显示空串，路径行为仍由运行时兜底。
      return '';
    }
  }

  /// 有下载目录迁移进行中时，禁止从设置页写 `settings[22]`。
  ///
  /// 迁移引擎会自行切换/回滚下载根，并发写入会破坏「搬完才切」的顺序。
  Future<bool> _ensureNoDownloadMigrationInFlight() async {
    if (!mounted) {
      return false;
    }
    if (MigrationTaskController.instance.isRunning) {
      _showSettingMessage(context, '下载目录迁移进行中，请完成或取消后再修改下载目录');
      return false;
    }
    final pending = DownloadMigrationController.instance.pending ??
        await DownloadMigrationController.instance.loadPending();
    if (!mounted) {
      return false;
    }
    if (pending != null) {
      _showSettingMessage(context, '有未完成的下载目录迁移，请先在「继续转移下载数据」处理');
      return false;
    }
    return true;
  }

  Future<String?> _pickFolder() async {
    // 桌面回退分支的可注入点：`FilePicker.platform` 是 `late` 字段，测试进程里
    // 读 getter 会抛 `LateInitializationError`，必须绕开它注入。
    final override = DownloadDirectoryBrowseOverride.fallbackPicker;
    if (override != null) {
      return override();
    }
    try {
      return await FilePicker.platform.getDirectoryPath();
    } catch (_) {
      return null;
    }
  }

  void _openCurrentDirectory(String path) {
    if (Platform.isWindows) {
      Process.run('explorer', [path]);
    } else if (Platform.isMacOS) {
      Process.run('open', [path]);
    } else if (Platform.isLinux) {
      Process.run('xdg-open', [path]);
    }
  }

  /// 当前下载根目录的解析见文件末尾的顶层函数 [_resolveCurrentDownloadRoot]。
  /// 提到顶层是因为「原应用下载目录 → 复制到本应用」也要用同一个结果。

  Future<void> _showBrowseDialog() async {
    if (!await _ensureNoDownloadMigrationInFlight()) {
      return;
    }
    if (!mounted) {
      return;
    }
    final configuredPath = appdata.settings[22];
    final isDesktop = App.isDesktop;
    final windowsPosix =
        isDesktop && isWindowsPosixDownloadPath(configuredPath);
    final defaultRoot = isDesktop ? await _resolveDefaultRootForDialog() : '';
    if (!mounted) {
      return;
    }
    if (windowsPosix) {
      await _showMessageDialog(
        context,
        '下载目录不可用（Windows）',
        '当前保存的是 Android 路径：“${configuredPath.trim()}”。\n\n'
            'Windows 无法使用该路径，实际使用默认位置：$defaultRoot。\n'
            '点「还原默认路径」可清除该设置；不会删除任何文件。',
      );
      if (!mounted) {
        return;
      }
    }
    // 历史数据可能把挂载父目录（`/storage/emulated` 等）存进了 settings[22]。
    // 只提示 + 预填规范化根，用户点“确定”时才真正改写，不做启动静默迁移。
    final normalizedConfigured = normalizeDownloadDestinationPath(
      configuredPath,
      appPrivateRoot: _androidAppPrivateRoot(),
    );
    final needsRepair = App.isAndroid &&
        configuredPath.trim().isNotEmpty &&
        normalizedConfigured != configuredPath.trim();
    if (needsRepair) {
      await _showMessageDialog(
        context,
        '下载目录需要修正',
        '当前保存的是“${configuredPath.trim()}”，它不是可访问的共享存储根。\n\n'
            '已为你预填为“$normalizedConfigured”；只有点“确定”后才会保存。',
      );
      if (!mounted) {
        return;
      }
    }
    final currentRoot = await _resolveCurrentDownloadRoot();
    final hasExistingDownloads = currentRoot == null
        ? false
        : await hasMigratableDownloadContent(currentRoot);
    if (!mounted) {
      return;
    }
    final controller = TextEditingController(
      text: needsRepair ? normalizedConfigured : configuredPath,
    );
    final effectivePath = configuredPath.trim().isEmpty || windowsPosix
        ? defaultRoot
        : configuredPath.trim();
    await showDialog<void>(
      context: context,
      builder: (ctx) => _DirectoryPathDialog(
        title: '设置本应用下载目录'.tl,
        hintText: isDesktop ? '为空表示使用App数据目录'.tl : '请输入下载目录路径'.tl,
        helperText: _appDownloadDirectoryHelperText.tl,
        controller: controller,
        initialPath: needsRepair ? normalizedConfigured : configuredPath,
        hasExistingDownloads: hasExistingDownloads,
        effectivePathText:
            isDesktop ? '现在的路径为: $effectivePath'.tl : null,
        onRestoreDefault: isDesktop && configuredPath.trim().isNotEmpty
            ? () async {
                Navigator.of(ctx).pop();
                await _restoreDefaultDownloadPath();
              }
            : null,
        // 71 号：左下角引导入口只在这一处显示（原应用目录 / Pixiv 目录不传）。
        // 先关对话框再 push 引导页，避免对话框压在新页面之上。
        onOpenGuide: () {
          unawaited(openDownloadDirectoryGuidePage(ctx, context));
        },
        onBrowse: () async {
          // 点按：Android 走内置文件夹浏览器；桌面回退系统目录选择器。
          final picked = await browseDownloadDirectory(
            context,
            title: '选择本应用下载目录'.tl,
            purpose: DirectoryBrowserPurpose.downloadDestination,
            initialPath: controller.text,
            fallbackPicker: _pickFolder,
          );
          if (picked != null && ctx.mounted) {
            controller.text = picked;
          }
        },
        onLongPressBrowse: () async {
          Navigator.of(ctx).pop();
          final browsed = await openInternalDirectoryBrowser(
            context,
            title: '选择本应用下载目录'.tl,
            purpose: DirectoryBrowserPurpose.downloadDestination,
            initialPath: controller.text,
          );
          if (!mounted || browsed == null) {
            return;
          }
          // 长按浏览是"浏览即应用"的入口，这里同样要经过转移确认，
          // 否则这条路径会绕过上面的勾选框静默切换目录。
          await _applyBrowsedDownloadPath(
            browsed,
            currentRoot: currentRoot,
            hasExistingDownloads: hasExistingDownloads,
          );
        },
        onOpenCurrentDirectory: () {
          _openCurrentDirectory(controller.text.trim());
        },
        onCancel: () => Navigator.of(ctx).pop(),
        onConfirm: (migrateDownloads) => _applyDownloadPathChange(
          dialogContext: ctx,
          newConfiguredPath: controller.text.trim(),
          currentRoot: currentRoot,
          hasExistingDownloads: hasExistingDownloads,
          migrateDownloads: migrateDownloads,
        ),
      ),
    );
  }

  /// 用户主动「还原默认路径」：清空 `settings[22]`（只改设置，不删任何文件）。
  ///
  /// 只从桌面端「本应用下载目录」对话框进入；迁移进行中会被
  /// [_ensureNoDownloadMigrationInFlight] 拦下。
  Future<void> _restoreDefaultDownloadPath() async {
    if (!await _ensureNoDownloadMigrationInFlight()) {
      return;
    }
    final currentRoot = await _resolveCurrentDownloadRoot();
    final hasExistingDownloads = currentRoot == null
        ? false
        : await hasMigratableDownloadContent(currentRoot);
    if (!mounted) {
      return;
    }
    if (hasExistingDownloads) {
      final proceed = await _confirmSwitchWithoutMigration();
      if (!proceed || !mounted) {
        return;
      }
    }
    await _setDownloadPath('');
  }

  /// 「确定」按钮：按是否勾选转移走不同分支。
  Future<void> _applyDownloadPathChange({
    required BuildContext dialogContext,
    required String newConfiguredPath,
    required String? currentRoot,
    required bool hasExistingDownloads,
    required bool migrateDownloads,
  }) async {
    final normalized = normalizeDownloadDestinationPath(
      newConfiguredPath,
      appPrivateRoot: _androidAppPrivateRoot(),
    );
    if (normalized == appdata.settings[22].trim()) {
      // 路径没变，直接关掉；不重扫、不动数据。
      if (dialogContext.mounted) {
        Navigator.of(dialogContext).pop();
      }
      return;
    }
    if (normalized.isEmpty) {
      // 空串表示应用内默认目录：没有可迁移的目标目录，勾选“转移已下载的数据”
      // 也没有意义，直接切换，避免先切目录再迁移失败。
      if (dialogContext.mounted) {
        Navigator.of(dialogContext).pop();
      }
      if (hasExistingDownloads) {
        final proceed = await _confirmSwitchWithoutMigration();
        if (!proceed || !mounted) {
          return;
        }
      }
      await _setDownloadPath('');
      return;
    }
    // 迁移会向目标写 download.db 与漫画，必须先确认目标可写。
    if (!await ensureWritableDownloadDestination(context, normalized)) {
      return;
    }
    if (!mounted) {
      return;
    }

    if (migrateDownloads && currentRoot != null) {
      if (dialogContext.mounted) {
        Navigator.of(dialogContext).pop();
      }
      await _runDownloadMigration(
        from: currentRoot,
        to: normalized,
        destinationVerified: true,
      );
      return;
    }

    // 没勾选：旧目录还有数据时先说清楚"数据不会跟着走"。
    if (hasExistingDownloads) {
      final proceed = await _confirmSwitchWithoutMigration();
      if (!proceed || !mounted) {
        return;
      }
    }
    if (dialogContext.mounted) {
      Navigator.of(dialogContext).pop();
    }
    await _setDownloadPath(normalized, alreadyVerified: true);
  }

  /// 长按浏览选完目录后的应用逻辑，与勾选框路径保持一致。
  Future<void> _applyBrowsedDownloadPath(
    String browsedPath, {
    required String? currentRoot,
    required bool hasExistingDownloads,
  }) async {
    final newPath = normalizeDownloadDestinationPath(
      browsedPath,
      appPrivateRoot: _androidAppPrivateRoot(),
    );
    if (newPath.isEmpty || newPath == appdata.settings[22].trim()) {
      return;
    }
    if (!await ensureWritableDownloadDestination(context, newPath)) {
      return;
    }
    if (!mounted) {
      return;
    }
    if (hasExistingDownloads && currentRoot != null) {
      final migrate = await _askMigrateDownloads();
      if (migrate == null || !mounted) {
        return;
      }
      if (migrate) {
        await _runDownloadMigration(
          from: currentRoot,
          to: newPath,
          destinationVerified: true,
        );
        return;
      }
    }
    await _setDownloadPath(newPath, alreadyVerified: true);
  }

  /// 长按浏览时的三选一：转移 / 不转移 / 取消。返回 null 表示取消。
  Future<bool?> _askMigrateDownloads() {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('转移已下载的数据'.tl),
        content: Text(
          '新目录与当前目录不同。是否把已下载的漫画与记录一起转移到新目录？\n\n'
                  '选择“不转移”：新目录里不会出现这些内容，旧目录的数据仍然完整保留在原位置。'
              .tl,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('取消'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('不转移'.tl),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('转移'.tl),
          ),
        ],
      ),
    );
  }

  /// 未勾选转移时的提示。返回 true 表示用户确认继续切换。
  Future<bool> _confirmSwitchWithoutMigration() async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('已下载的数据不会转移'.tl),
        content: Text(
          '新目录里不会出现旧目录中已下载的漫画和记录，需要重新下载。\n\n'
                  '旧目录里的数据不会被删除，仍然保留在原位置，之后可以手动搬过去。'
              .tl,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('返回'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('仍要切换'.tl),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  /// 勾选转移后的完整流程：**先让新目录可用，再搬旧数据**。
  ///
  /// 1. 复制 `download.db` 到新目录（源库保留一份）；
  /// 2. 立刻把下载目录切到新路径 —— 记录已经在新目录里，它马上就可用；
  /// 3. 逐个把旧目录的漫画搬过去，带进度、可中断、可续。
  ///
  /// 这样安排的好处：即使第 3 步整体失败或被系统杀掉，**记录不会丢**，
  /// 新目录也始终是一个能用的下载目录，剩下的只是"有些漫画还没搬过来"。
  Future<void> _runDownloadMigration({
    required String from,
    required String to,
    bool destinationVerified = false,
  }) async {
    // 081 §5.1-10（085 D1：必须在 082 的空间预检与 seed 之前）：整目录快路径
    // 会短暂关闭活动库。下载器并发写库会直接失败，所以迁移入口先拦住。
    if (OnlineDownloadManager.instance.tasks
        .any((t) => !t.completed && !t.cancelled)) {
      if (!mounted) {
        return;
      }
      await _showMessageDialog(
        context,
        '有未完成的下载任务',
        '迁移下载目录期间会短暂关闭下载数据库，正在下载的任务会写入失败。\n\n'
            '请等待当前下载任务结束（或取消）后再迁移。',
      );
      return;
    }
    // 081 §5.5（085 B2）：源**磁盘上没内容**且**源库也没记录**时，不需要迁移，
    // 直接切路径。只判前者会漏掉「源已搬空、只剩 470 条记录的库」—— 那时
    // seed 会把目标真库改名备份、再复制一个空库过去，470 条记录全部孤儿化。
    try {
      final hasEntries = await hasPendingDownloadEntries(from, to: to);
      final dbHasRecords = await sourceDownloadDatabaseHasRecords(from);
      if (!hasEntries && dbHasRecords == false) {
        final switched = await _setDownloadPath(
          to,
          alreadyVerified: destinationVerified,
        );
        if (switched && mounted) {
          _showSettingMessage(
            context,
            '下载目录已切换（原目录没有可转移的内容）'.tl,
          );
        }
        return;
      }
    } catch (_) {
      // 判定失败就走原路径：宁可按"有内容"处理，也不能误清记录。
    }
    // 082 复查：这里**不做**空间预检。空间闸门只在 runner 的 move 模式逐条目
    // 回退里需要；整目录成功路径与默认 copy 模式都没有"回退复制"。UI 预扫一次
    // 只会让正常入口多付 6.4 s（Android 上还要逐 directory 递归数文件），而且
    // copy 模式下提示文案本身就是错的。
    //
    // 088 收官：**先搬完、再切**。这里不再跑 `_prepareDownloadMigration`
    // （它的顺序是 seed → 写 settings[22] → 重开库，也就是"内容还没搬就把
    // 配置指向新根"）。库的复制由 `DownloadMigrationController.start` 内部
    // 完成（关库 → seed → 按需重开），切根放在这一轮返回之后由
    // `_startDownloadMigrationTask` 统一处理 —— 只有 `databaseSettled` 才切。
    if (!mounted) {
      return;
    }
    await _startDownloadMigrationTask(
      context,
      from: from,
      to: to,
      checkSpace: false,
    );
  }

  /// 切换下载目录：先校验可写，再更新配置，最后让下载库切到新目录并重扫。
  /// 顺序不能反 —— 反了会拿旧库去扫新目录。返回是否切换成功。
  ///
  /// [alreadyVerified] 表示调用方刚刚已经跑过
  /// [ensureWritableDownloadDestination]，避免同一目标连做两次写探针。
  Future<bool> _setDownloadPath(
    String newPath, {
    bool alreadyVerified = false,
  }) async {
    if (!mounted) {
      return false;
    }
    final switched = await _activateDownloadRoot(
      context,
      newPath,
      alreadyVerified: alreadyVerified,
    );
    if (!switched) {
      if (mounted) {
        setState(() {});
      }
      return false;
    }
    if (!mounted) {
      return true;
    }
    setState(() {});
    await _runRescanLocalComics(context);
    return true;
  }

  Widget _buildPathDisplay(BuildContext context, String display) {
    return Container(
      width: double.infinity,
      height: 40,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Theme.of(context).colorScheme.outline),
      ),
      child: Text(
        display,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final path = appdata.settings[22];
    return FutureBuilder<String>(
      future: _defaultRootFuture,
      builder: (context, snapshot) {
        // 异步默认根：首帧/异常按空串占位，不让异常冒泡到整页。
        final defaultRoot = snapshot.data ?? '';
        final view = resolveDownloadDirTileView(
          configuredPath: path,
          defaultRoot: defaultRoot,
          isDesktop: App.isDesktop,
          isWindows: Platform.isWindows,
        );
        return buildResponsiveSettingTile(
          leading: const Icon(Icons.folder),
          title: Text('本应用下载目录'.tl),
          subtitle: view.subtitle.isEmpty
              ? null
              : Text(
                  view.subtitle.tl,
                  style: TextStyle(
                    fontSize: 12,
                    color: view.warning
                        ? Theme.of(context).colorScheme.error
                        : null,
                  ),
                ),
          trailingWidth: 220,
          onTap: _showBrowseDialog,
          trailing: _buildPathDisplay(context, view.display.tl),
        );
      },
    );
  }
}

class _OriginalDownloadDirTile extends StatefulWidget {
  const _OriginalDownloadDirTile();

  @override
  State<_OriginalDownloadDirTile> createState() =>
      _OriginalDownloadDirTileState();
}

class _OriginalDownloadDirTileState extends State<_OriginalDownloadDirTile> {
  /// 使用方式：`true` = 复制一份到本应用，`false` = 直接原地读取（默认）。
  ///
  /// 弹窗是独立路由，这份状态由本 State 持有，弹窗内靠 `setSectionState` 刷新。
  bool _copyMode = appdata.settings[originalDirUsageModeSettingIndex] ==
      originalDirUsageModeCopy;

  Future<String?> _pickFolder() async {
    // 桌面回退分支的可注入点：`FilePicker.platform` 是 `late` 字段，测试进程里
    // 读 getter 会抛 `LateInitializationError`，必须绕开它注入。
    final override = DownloadDirectoryBrowseOverride.fallbackPicker;
    if (override != null) {
      return override();
    }
    try {
      return await FilePicker.platform.getDirectoryPath();
    } catch (_) {
      return null;
    }
  }

  /// 弹窗里的「使用方式」区块。
  Widget _buildUsageModeSection(StateSetter setSectionState) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 1),
        const SizedBox(height: 8),
        Text('使用方式'.tl, style: theme.textTheme.titleSmall),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: _copyMode,
          title: Text('复制到本应用'.tl),
          subtitle: Text(
            _copyMode
                ? '会把原目录内容复制进本应用下载目录，之后不再依赖原目录与权限；'
                        '同一份漫画会占双倍空间。只复制、不动原应用的数据。'
                    .tl
                : '直接原地读取，不复制文件、不占额外空间。原应用目录在它自己的'
                        '私有存储里，读取需要 Shizuku 或 Root 授权。'
                    .tl,
          ),
          onChanged: (value) {
            setSectionState(() {});
            _copyMode = value;
          },
        ),
      ],
    );
  }

  /// 把原应用下载目录的内容复制一份到本应用下载目录。
  ///
  /// 复用下载目录迁移那套进度广播与「后台运行」按钮；关键区别是
  /// [DownloadMigrationController.startCopy] **绝不删除源** —— 那是原应用的数据。
  /// 重复执行是安全的：目标已存在同名条目会被跳过。
  Future<void> _copyOriginalDirIntoApp(String from) async {
    final target = await _resolveCurrentDownloadRoot();
    if (!mounted) {
      return;
    }
    if (target == null) {
      _showSettingMessage(context, '无法确定本应用下载目录，已取消复制'.tl);
      return;
    }
    if (target == from) {
      _showSettingMessage(context, '两边指向同一个目录，无需复制'.tl);
      return;
    }

    final shell = MigrationTaskController.instance;
    if (shell.isRunning) {
      await showMigrationProgressDialog(
        context: context,
        title: '迁移进行中',
        kind: shell.current!.kind,
        stageLabelBuilder: (p) => _migrationStageLabel(p.stage),
      );
      return;
    }
    final controller = DownloadMigrationController.instance;
    final task = controller.startCopy(from: from, to: target);
    // 079 P1-4：复制入口同样申请/读取一次通知权限（不阻塞复制）。
    unawaited(
        MigrationNotificationController.instance.ensureNotificationNotice());
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _MigrationProgressDialog(
        task: task,
        title: '正在复制原应用数据',
        hint: '只复制、不删除原应用的文件；中断后重新执行会跳过已复制的内容。',
      ),
    );
    // MF-4：这条入口现在也走空间预检，**拒绝时会抛** `DownloadMigrationException`
    // （带"要多少 / 剩多少"）。不接住的话异常会从按钮回调里冒出去，用户只看到
    // 进度框消失、没有任何解释 —— 与设置页迁移入口（`start` 的 try/catch）保持
    // 同一套反馈。
    DownloadMigrationResult? result;
    Object? failure;
    try {
      result = await task;
    } catch (e) {
      failure = e;
    }
    if (!mounted) {
      return;
    }
    if (failure != null) {
      final reason =
          failure is DownloadMigrationException ? failure.message : '$failure';
      await _showMessageDialog(
        context,
        '复制没能开始',
        '$reason\n\n原应用目录：$from\n本应用下载目录：$target\n\n'
                '原应用的数据没有被改动，目标目录里也没有新增内容。'
            .tl,
      );
      return;
    }
    if (result == null) {
      return;
    }
    if (result.failures.isNotEmpty) {
      await _showMessageDialog(
        context,
        '复制未完成',
        '已复制 ${result.movedEntries} 项，跳过 ${result.skippedEntries} 项。\n\n'
            '以下条目失败：\n${result.failures.take(5).join('\n')}',
      );
    } else {
      _showSettingMessage(
        context,
        result.movedEntries > 0
            ? '已复制 ${result.movedEntries} 项到本应用下载目录'
            : '没有需要复制的内容',
      );
    }
    if (!mounted) {
      return;
    }
    await _runRescanLocalComics(context);
  }

  void _openCurrentDirectory(String path) {
    if (Platform.isWindows) {
      Process.run('explorer', [path]);
    } else if (Platform.isMacOS) {
      Process.run('open', [path]);
    } else if (Platform.isLinux) {
      Process.run('xdg-open', [path]);
    }
  }

  void _showBrowseDialog() {
    final controller = TextEditingController(
        text: appdata.settings[originalDownloadDirSettingIndex]);
    showDialog<void>(
      context: context,
      builder: (ctx) => _DirectoryPathDialog(
        title: '设置原应用下载目录'.tl,
        hintText: '请输入原应用下载目录路径'.tl,
        // 这里只是扫描来源（只读）：点按同样走内置浏览器（桌面回退系统选择器），
        // 但不会显示「进入引导」—— 引导讲的是本应用下载目录怎么选，语义错位。
        helperText:
            '提示：点按「浏览」打开内置文件夹浏览（桌面端为系统选择器），支持安卓全部文件访问权限、Shizuku 授权或 Root 模式。这里只读取原应用的数据，只用于扫描，不会写入。'
                .tl,
        controller: controller,
        // 「原应用下载目录」只是扫描来源，不是本应用的下载目的地，
        // 换它不涉及搬数据，因此不出现下载转移选项。
        initialPath: appdata.settings[originalDownloadDirSettingIndex],
        hasExistingDownloads: false,
        extraSectionBuilder: (_, setSectionState) =>
            _buildUsageModeSection(setSectionState),
        onBrowse: () async {
          // 只读来源：purpose 必须是 readOnlySource，不能用 downloadDestination
          // （后者会要求真实可写，语义错误）。
          final picked = await browseDownloadDirectory(
            context,
            title: '选择原应用下载目录'.tl,
            purpose: DirectoryBrowserPurpose.readOnlySource,
            initialPath: controller.text,
            fallbackPicker: _pickFolder,
          );
          if (picked != null && ctx.mounted) {
            controller.text = picked;
          }
        },
        onLongPressBrowse: () async {
          Navigator.of(ctx).pop();
          final browsed = await openInternalDirectoryBrowser(
            context,
            title: '选择原应用下载目录'.tl,
            purpose: DirectoryBrowserPurpose.readOnlySource,
            initialPath: controller.text,
          );
          if (!mounted || browsed == null) {
            return;
          }
          final normalizedBrowsed = normalizeReadOnlySourcePath(browsed);
          controller.text = normalizedBrowsed;
          appdata.settings[originalDownloadDirSettingIndex] = normalizedBrowsed;
          await appdata.updateSettings();
          if (!mounted) {
            return;
          }
          setState(() {});
          await _runRescanLocalComics(context);
        },
        onOpenCurrentDirectory: () {
          _openCurrentDirectory(controller.text.trim());
        },
        onCancel: () => Navigator.of(ctx).pop(),
        onConfirm: (migrateDownloads) async {
          // 原应用目录只是扫描来源，不能套用下载目的地的规范化（会把
          // `/data/user/0/...` 钳到共享存储根），只做别名归一。
          final newPath = normalizeReadOnlySourcePath(controller.text.trim());
          final oldPath = appdata.settings[originalDownloadDirSettingIndex];
          final pathChanged = newPath != oldPath;
          final wasCopyMode =
              appdata.settings[originalDirUsageModeSettingIndex] ==
                  originalDirUsageModeCopy;
          final modeChanged = _copyMode != wasCopyMode;

          appdata.settings[originalDownloadDirSettingIndex] = newPath;
          appdata.settings[originalDirUsageModeSettingIndex] =
              _copyMode ? originalDirUsageModeCopy : originalDirUsageModeDirect;
          await appdata.updateSettings();
          if (!ctx.mounted || !mounted) {
            return;
          }
          Navigator.of(ctx).pop();
          setState(() {});

          // 选了"复制到本应用"、且目录非空时执行一次复制。
          // 重复执行安全：目标已存在同名条目会被跳过。
          if (_copyMode && newPath.isNotEmpty && (pathChanged || modeChanged)) {
            await _copyOriginalDirIntoApp(newPath);
            return;
          }
          if (pathChanged) {
            await _runRescanLocalComics(context);
          }
        },
      ),
    );
  }

  Widget _buildPathDisplay(BuildContext context, String display) {
    return Container(
      width: double.infinity,
      height: 40,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Theme.of(context).colorScheme.outline),
      ),
      child: Text(
        display,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final path = appdata.settings[originalDownloadDirSettingIndex];
    final display = path.isEmpty ? '未设置'.tl : path;
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.folder_shared),
      title: Text('原应用下载目录'.tl),
      subtitle: Text('三档切换会决定该目录是否参与扫描'.tl),
      trailingWidth: 220,
      onTap: _showBrowseDialog,
      trailing: _buildPathDisplay(context, display),
    );
  }
}

class _LocalComicPathsTile extends StatelessWidget {
  const _LocalComicPathsTile();

  @override
  Widget build(BuildContext context) {
    final paths = decodeLocalComicPathList(
      appdata.settings[localComicPathsSettingIndex],
    );
    return ListTile(
      leading: const Icon(Icons.photo_library_outlined),
      title: Text('本地漫画路径'.tl),
      subtitle: Text(
        '已配置 @a 个自定义路径；这些路径始终参与扫描'.tlParams(
          {'a': paths.length.toString()},
        ),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const LocalLibraryFilesPage()),
        );
      },
    );
  }
}

class _LanguageSettingTile extends StatelessWidget {
  const _LanguageSettingTile();

  @override
  Widget build(BuildContext context) {
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.language),
      title: Text('语言'.tl),
      trailingWidth: 140,
      trailing: Select(
        width: 140,
        initialValue: appdata.settings[50],
        values: const ['', 'cn', 'tw', 'en'],
        titles: const ['System', '中文(简体)', '中文(繁體)', 'English'],
        onChanged: (value) {
          appdata.settings[50] = value;
          appdata.updateSettings();
          App.updater?.call();
        },
      ),
    );
  }
}

class PermissionSetting extends StatefulWidget {
  const PermissionSetting({super.key});

  @override
  State<PermissionSetting> createState() => _PermissionSettingState();
}

class _PermissionSettingState extends State<PermissionSetting> {
  final LocalAuthentication _localAuthentication = LocalAuthentication();

  Future<bool> _isAuthSupported() async {
    try {
      final isDeviceSupported = await _localAuthentication.isDeviceSupported();
      final canCheckBiometrics = await _localAuthentication.canCheckBiometrics;
      final availableBiometrics =
          await _localAuthentication.getAvailableBiometrics();
      return isDeviceSupported ||
          canCheckBiometrics ||
          availableBiometrics.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<void> _setScreenshotProtection(bool value) async {
    setState(() {
      appdata.settings[12] = value ? '1' : '0';
    });
    await appdata.updateSettings();
    if (value) {
      await blockScreenshot();
    }
    if (mounted) {
      _showSettingMessage(context, '需要重启App以应用更改'.tl);
    }
  }

  Future<void> _setAuthenticationRequired(bool value) async {
    if (value) {
      final supported = await _isAuthSupported();
      if (!supported) {
        if (mounted) {
          _showSettingMessage(context, '当前设备未配置可用的身份验证方式'.tl);
        }
        return;
      }
    }

    setState(() {
      appdata.settings[13] = value ? '1' : '0';
    });
    await appdata.updateSettings();

    if (value && mounted) {
      AuthPage.initial = false;
      AuthPage.lock = true;
      await Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const AuthPage()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopUpWidgetScaffold(
      title: '权限管理'.tl,
      child: ListView(
        children: [
          SettingsTitle('隐私'.tl),
          if (App.isAndroid)
            ListTile(
              leading: const Icon(Icons.screenshot),
              title: Text('阻止屏幕截图'.tl),
              subtitle: Text('需要重启App以应用更改'.tl),
              trailing: Switch(
                value: appdata.settings[12] == '1',
                onChanged: _setScreenshotProtection,
              ),
            ),
          ListTile(
            leading: const Icon(Icons.security),
            title: Text('需要身份验证'.tl),
            subtitle: Text('如果系统中未设置任何认证方法请勿开启'.tl),
            trailing: Switch(
              value: appdata.settings[13] == '1',
              onChanged: _setAuthenticationRequired,
            ),
          ),
        ],
      ),
    );
  }
}

/// 一个只有「知道了」按钮的提示弹窗。
///
/// 提到顶层是因为"下载目录迁移"与"原应用数据复制"两处都要用；留在某个 tile 的
/// State 里，另一个 State 就调不到（私有成员是库级可见，但 State 的方法是实例方法）。
Future<void> _showMessageDialog(
  BuildContext context,
  String title,
  String message,
) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title.tl),
      content: SingleChildScrollView(child: Text(message.tl)),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: Text('知道了'.tl),
        ),
      ],
    ),
  );
}

/// 当前下载根目录（配置为空时解析为应用私有默认目录）。
///
/// 直接采用 DownloadManager 解析后的 path，避免在设置页里重复一份"默认目录"
/// 规则 —— 两处规则一旦漂移，就会把数据搬到错误的目录。
/// 解析失败（例如当前路径不可访问）返回 null，调用方据此跳过相关操作。
///
/// 提到顶层而不是留在某个 tile 的 State 里：下载目录迁移与「原应用下载目录
/// 复制到本应用」都要用同一个结果。
Future<String?> _resolveCurrentDownloadRoot() async {
  final manager = DownloadManager();
  try {
    await manager.init();
  } catch (_) {
    return null;
  }
  final resolved = manager.path?.trim() ?? '';
  if (resolved.isNotEmpty) {
    return resolved;
  }
  final configured = appdata.settings[22].trim();
  return configured.isEmpty ? null : configured;
}
