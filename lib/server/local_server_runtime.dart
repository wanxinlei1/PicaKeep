import 'dart:async';
import 'dart:io';

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/image_favorites.dart';
import 'package:picakeep/foundation/picakeep_mdns.dart';

import 'local_resource_scanner.dart';
import 'library_trash_store.dart';
import 'managed_data_root_resolver.dart';
import 'server_app.dart';
import 'server_config.dart';
import 'server_runtime_state.dart';

class LocalServerRuntimeSnapshot {
  const LocalServerRuntimeSnapshot({
    required this.lifecycle,
    required this.statusText,
    required this.detailText,
    required this.configPath,
    required this.host,
    required this.port,
    required this.logRequests,
    required this.currentDownloadRoot,
    required this.originalDownloadRoot,
    required this.customLibraryRoots,
    this.statusUrl,
    this.adminUrl,
    this.comicCount,
    this.connectionCount,
    this.libraryRootCount,
    this.resourceBytes,
    this.totalRequests,
    this.startedAt,
    this.lastError,
  });

  final String lifecycle;
  final String statusText;
  final String detailText;
  final String configPath;
  final String host;
  final int port;
  final bool logRequests;
  final String currentDownloadRoot;
  final String originalDownloadRoot;
  final List<String> customLibraryRoots;
  final String? statusUrl;
  final String? adminUrl;
  final int? comicCount;
  final int? connectionCount;
  final int? libraryRootCount;
  final int? resourceBytes;
  final int? totalRequests;
  final String? startedAt;
  final String? lastError;

  bool get isRunning => lifecycle == serverRuntimeLifecycleRunning;
  bool get hasError => lifecycle == serverRuntimeLifecycleError;
}

class LocalServerRuntime {
  LocalServerRuntime._() {
    _state.onChanged = _scheduleNotify;
    _state.onStatsChanged = _scheduleStatsNotify;
  }

  static final LocalServerRuntime instance = LocalServerRuntime._();

  final ServerRuntimeState _state = ServerRuntimeState();
  Future<void> _operationQueue = Future.value();
  Timer? _pendingNotifyTimer;
  Timer? _pendingStatsNotifyTimer;

  final LocalResourceScanner _scanner = LocalResourceScanner();
  final PicaKeepMdnsAdvertiser _mdnsAdvertiser = PicaKeepMdnsAdvertiser();
  PicaKeepAdminServer? _server;
  ServerResourceSnapshot? _standaloneSnapshot;
  String? _standaloneSnapshotKey;

  bool get isRunning => _server?.isRunning == true;

  /// CLI headless 模式可注入配置文件路径，使数据落在 `--config=` 指定目录
  /// （配置文件同级目录）。GUI 模式不设置，沿用 [App.dataPath] 下的默认路径。
  String? _configPathOverride;

  /// 覆盖配置文件路径。传入空串/null 清除覆盖、恢复默认。
  set configPathOverride(String? value) {
    final trimmed = value?.trim();
    _configPathOverride =
        (trimmed != null && trimmed.isNotEmpty) ? trimmed : null;
  }

  String get configPath =>
      _configPathOverride ??
      '${App.dataPath}${Platform.pathSeparator}${PicaKeepServerConfig.defaultFileName}';

  void markResourceStateDirty() {
    unawaited(refreshResourceState());
  }

  Future<void> refreshResourceState() {
    return _runExclusive(() async {
      _invalidateStandaloneSnapshot();
      final nextConfig = await _resolveEffectiveConfig();
      // 受管根变了就不能在这里提前落盘：`reloadManagedDataStoresForServerConfig`
      // 会把"候选上下文已就绪"作为保存前提，先写盘会让租约冲突/候选失败时盘面
      // 已经指向新根。同根刷新不存在切根窗口，照旧先写（同目录临时文件 + 替换，
      // 避免半截配置）。
      //
      // 判据必须带 `declaresManagedDataRoot`：解析结果为空表示"这份配置没声明
      // 受管根"（文件缺失/字段为空/下载根里也没有 `download.db`）。那种情况下
      // 解析值与 GUI 已有的 override 天然不同，若只看 `isManagedDataRootApplied`
      // 就会把用户的受管根**清成默认目录**。热刷新只处理"明确声明了另一个根"。
      final rootChanges = declaresManagedDataRoot(nextConfig) &&
          !isManagedDataRootApplied(nextConfig);
      final server = _server;
      if (server == null || !server.isRunning) {
        // 服务没在跑：
        // - 同根：照旧把解析后的配置落盘（GUI 播种、端口/目录等覆盖值都要写回去）；
        // - 声明了**另一个**受管根：**不写**。配置文件本身就是这次差异的来源，盘上
        //   已经是那个新根了；真正应用它必须在 `start()`/`restart()` 的根租约里，
        //   不能在"顺便刷新资源状态"时先把 runtime 指向新根或提前触发一次冻结。
        if (!rootChanges) {
          await _persistResolvedConfig(nextConfig);
        } else {
          _state.addLog('config', '受管根变化等待 start/restart 时由根租约应用');
        }
        _notify();
        return;
      }
      final currentConfig = server.config ?? await _loadBaseConfig();
      try {
        if (_hasSameServerBinding(currentConfig, nextConfig)) {
          // 监听不变就不用重启 HTTP 服务；只有受管根真的变了才需要重开数据层，
          // 而且必须把保存放进根租约里（候选上下文就绪后才写盘）。
          if (rootChanges) {
            await reloadManagedDataStoresForServerConfig(
              nextConfig,
              persistConfiguration: () => _persistResolvedConfig(nextConfig),
            );
          } else {
            await _persistResolvedConfig(nextConfig);
          }
          // 这里不再传 persist：上面已经保存过，`applyConfig` 内部的 reload 看到
          // 的根已经生效，只会补就绪（`ensureReady`），不会重开句柄也不会再写盘。
          await server.applyConfig(nextConfig);
        } else {
          // 绑定变化必须重启；保存只发生在 `_restartWithResolvedConfig` 的租约里
          // （根租约成功后才写，且只写一次）。
          await _restartWithResolvedConfig(nextConfig);
        }
      } catch (e, s) {
        _state.addLog('config', '热更新服务配置失败: $e');
        _state.addLog('scan', s.toString());
        if (rootChanges) {
          // 换根失败时不再拿旧 server 去 apply 新配置：那会在旧根上重新扫描，
          // 却把"服务已经应用了新配置"写进状态。保留旧上下文与旧配置，等调用方
          // 重试。
          _notify();
          return;
        }
        try {
          await server.rescanResources();
        } catch (rescanError, rescanStack) {
          _state.addLog('scan', '重新扫描本地资源失败: $rescanError');
          _state.addLog('scan', rescanStack.toString());
        }
      }
      _notify();
    });
  }

  String get _trashIndexPath =>
      '${App.dataPath}${Platform.pathSeparator}library_trash.json';

  Future<LibraryTrashEntry> restoreTrashItem(String trashId) {
    return _runExclusive(() async {
      _invalidateStandaloneSnapshot();
      final server = _server;
      final LibraryTrashEntry restored;
      if (server != null && server.isRunning) {
        restored = await server.restoreTrashItem(trashId);
      } else {
        restored =
            await LibraryTrashStore(_trashIndexPath).restoreItem(trashId);
      }
      _notify();
      return restored;
    });
  }

  Future<void> purgeTrashItem(String trashId) {
    return _runExclusive(() async {
      _invalidateStandaloneSnapshot();
      final server = _server;
      if (server != null && server.isRunning) {
        final deleted = await server.purgeTrashItem(trashId);
        if (deleted == null) {
          throw StateError('trash item not found');
        }
      } else {
        final deleted =
            await LibraryTrashStore(_trashIndexPath).purgeItem(trashId);
        if (deleted == null) {
          throw StateError('trash item not found');
        }
      }
      _notify();
    });
  }

  Future<void> createFavoriteFolder(String name) {
    return _runExclusive(() async {
      final favorites = LocalFavoritesManager();
      await favorites.init();
      await LocalFavoriteGroupService.instance.ensureReady();
      await LocalFavoriteGroupService.instance.createFolder(name);
      _invalidateStandaloneSnapshot();
      _notify();
    });
  }

  Future<void> renameFavoriteFolder(String oldName, String newName) {
    return _runExclusive(() async {
      final favorites = LocalFavoritesManager();
      await favorites.init();
      await LocalFavoriteGroupService.instance.ensureReady();
      await LocalFavoriteGroupService.instance.renameFolder(oldName, newName);
      _invalidateStandaloneSnapshot();
      _notify();
    });
  }

  Future<void> deleteFavoriteFolder(String name) {
    return _runExclusive(() async {
      final favorites = LocalFavoritesManager();
      await favorites.init();
      await LocalFavoriteGroupService.instance.ensureReady();
      await LocalFavoriteGroupService.instance.deleteFolder(name);
      _invalidateStandaloneSnapshot();
      _notify();
    });
  }

  Future<void> addFavoriteItem(String folder, FavoriteItem item) {
    return _runExclusive(() async {
      final favorites = LocalFavoritesManager();
      await favorites.init();
      await LocalFavoriteGroupService.instance.ensureReady();
      final status =
          await LocalFavoriteGroupService.instance.addComicAsync(folder, item);
      // `failed` 是真实业务失败（夹不存在/存储失效）：不能当成功返回给设置页。
      if (status == LocalFavoriteAddStatus.failed) {
        throw StateError('收藏未能写入收藏夹「$folder」，请稍后重试');
      }
      _invalidateStandaloneSnapshot();
      _notify();
    });
  }

  Future<void> deleteFavoriteItem(String folder, FavoriteItem item) {
    return _runExclusive(() async {
      final favorites = LocalFavoritesManager();
      await favorites.init();
      await LocalFavoriteGroupService.instance.ensureReady();
      await LocalFavoriteGroupService.instance
          .deleteComicWithTargetAsync(folder, item.target, item.type.key);
      _invalidateStandaloneSnapshot();
      _notify();
    });
  }

  Future<void> addImageFavorite(ImageFavorite item) {
    return _runExclusive(() async {
      ImageFavoriteManager.add(item);
      _invalidateStandaloneSnapshot();
      _notify();
    });
  }

  Future<void> deleteImageFavorite(ImageFavorite item) {
    return _runExclusive(() async {
      ImageFavoriteManager.delete(item);
      _invalidateStandaloneSnapshot();
      _notify();
    });
  }

  Future<void> start() {
    return _runExclusive(() async {
      if (_server?.isRunning == true) {
        return;
      }
      _invalidateStandaloneSnapshot();
      final config = await _resolveEffectiveConfig();
      // 冷启动（没有打开的收藏上下文）会走 `coldApplied`：先应用指针、再由这里
      // 落盘，落盘失败会把指针还原并让 `start()` 直接失败 —— 不起服务，也不写
      // 半截配置。热上下文则走租约：候选就绪后才保存，冲突时一个字节都不写。
      await reloadManagedDataStoresForServerConfig(config,
          persistConfiguration: () => _persistResolvedConfig(config));
      final server = PicaKeepAdminServer(
        configPath: configPath,
        runtimeState: _state,
      );
      _server = server;
      _notify();
      try {
        await server.start(config: config);
      } catch (e) {
        _server = null;
        await _stopMdnsAdvertisement();
        if (_isPortAlreadyBoundError(e)) {
          _state.markError('端口 ${config.port} 已被占用');
          _notify();
          return;
        }
        _notify();
        rethrow;
      }
      await _startMdnsAdvertisement(config);
      _notify();
    });
  }

  Future<void> stop() {
    return _runExclusive(() async {
      final server = _server;
      if (server == null) {
        _state.markStopped('服务未启动');
        _invalidateStandaloneSnapshot();
        _notify();
        return;
      }
      try {
        await _stopMdnsAdvertisement();
        await server.stop();
      } finally {
        _server = null;
        _invalidateStandaloneSnapshot();
        _notify();
      }
    });
  }

  Future<void> restart() {
    return _runExclusive(() async {
      final config = await _resolveEffectiveConfig();
      await _restartWithResolvedConfig(config);
      _notify();
    });
  }

  bool _isPortAlreadyBoundError(Object error) {
    if (error is! SocketException) {
      return false;
    }
    final message = error.message.toLowerCase();
    return error.osError?.errorCode == 10048 ||
        message.contains('only one usage of each socket address') ||
        message.contains('只允许使用一次');
  }

  Future<LocalServerRuntimeSnapshot> readSnapshot() async {
    final config = await _resolveEffectiveConfig();
    final server = _server;
    if (server != null) {
      final summary = server.buildSummaryPayload();
      return LocalServerRuntimeSnapshot(
        lifecycle: _state.lifecycle,
        statusText:
            (summary['statusText']?.toString().trim().isNotEmpty ?? false)
                ? summary['statusText'].toString()
                : _statusTextForLifecycle(_state.lifecycle),
        detailText: (summary['message']?.toString().trim().isNotEmpty ?? false)
            ? summary['message'].toString()
            : _detailTextForLifecycle(_state),
        configPath: configPath,
        host: summary['host']?.toString() ?? config.host,
        port: _readInt(summary['port']) ?? config.port,
        logRequests: summary['logRequests'] == true,
        currentDownloadRoot: summary['currentDownloadRoot']?.toString() ??
            config.currentDownloadRoot,
        originalDownloadRoot: summary['originalDownloadRoot']?.toString() ??
            config.originalDownloadRoot,
        customLibraryRoots: _readStringList(
            summary['customLibraryRoots'], config.customLibraryRoots),
        statusUrl: summary['statusUrl']?.toString(),
        adminUrl: summary['adminUrl']?.toString(),
        comicCount: _readInt(summary['comicCount']),
        connectionCount: _readInt(summary['connectionCount']),
        libraryRootCount: _readInt(summary['libraryRootCount']),
        resourceBytes: _readInt(summary['resourceBytes']),
        totalRequests: _readInt(summary['totalRequests']),
        startedAt: summary['startedAt']?.toString(),
        lastError: _state.lastError,
      );
    }

    final snapshot = await _readStandaloneSnapshot(config);
    return LocalServerRuntimeSnapshot(
      lifecycle: _state.lifecycle,
      statusText: _statusTextForLifecycle(_state.lifecycle),
      detailText: _detailTextForStandaloneSnapshot(config, snapshot),
      configPath: configPath,
      host: config.host,
      port: config.port,
      logRequests: config.logRequests,
      currentDownloadRoot: config.currentDownloadRoot,
      originalDownloadRoot: config.originalDownloadRoot,
      customLibraryRoots: config.customLibraryRoots,
      statusUrl: _buildStatusUrl(config),
      adminUrl: _buildAdminUrl(config),
      comicCount: snapshot.totalComicCount,
      connectionCount: 0,
      libraryRootCount: config.allLibraryRoots.length,
      resourceBytes: snapshot.totalBytes,
      totalRequests: _state.totalRequests,
      startedAt: _state.startedAt?.toIso8601String(),
      lastError: _state.lastError,
    );
  }

  Future<T> _runExclusive<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final previous = _operationQueue;
    _operationQueue = previous.catchError((_, __) {}).then((_) async {
      try {
        completer.complete(await action());
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  Future<PicaKeepServerConfig> _resolveEffectiveConfig() async {
    final baseConfig = await _loadBaseConfig();

    // Headless / CLI 服务端：配置文件是唯一权威源。网页后台保存只写配置
    // 文件、不写 appdata.settings；若此处再用 appdata 的空值覆盖文件值，
    // 会把网页保存的路径冲掉，重启即丢（详见第一轮 04）。
    if (_isHeadlessConfigOverrideMode) {
      return baseConfig;
    }
    // 桌面同进程 GUI+服务端：只在文件字段为空时，用 GUI appdata 的非空
    // 路径做一次单向播种，并写回配置文件；文件已有值绝不覆盖。
    if (_isDesktopGuiServerMode) {
      return _seedDesktopGuiPathsIntoEmptyServerConfig(baseConfig);
    }

    return _resolveAppdataConfigOverlay(baseConfig);
  }

  bool get _isHeadlessConfigOverrideMode => _configPathOverride != null;

  bool get _isDesktopGuiServerMode =>
      !_isHeadlessConfigOverrideMode &&
      normalizeAppRuntimeMode(
            appdata.settings[appRuntimeModeSettingIndex],
          ) ==
          appRuntimeModeServer;

  Future<PicaKeepServerConfig> _seedDesktopGuiPathsIntoEmptyServerConfig(
    PicaKeepServerConfig baseConfig,
  ) async {
    final appdataConfig = _resolveAppdataConfigOverlay(baseConfig);
    var changed = false;

    var currentDownloadRoot = baseConfig.currentDownloadRoot;
    final appdataCurrentDownloadRoot = appdataConfig.currentDownloadRoot.trim();
    if (currentDownloadRoot.trim().isEmpty &&
        appdataCurrentDownloadRoot.isNotEmpty) {
      currentDownloadRoot = appdataCurrentDownloadRoot;
      changed = true;
    }

    var originalDownloadRoot = baseConfig.originalDownloadRoot;
    final appdataOriginalDownloadRoot =
        appdataConfig.originalDownloadRoot.trim();
    if (originalDownloadRoot.trim().isEmpty &&
        appdataOriginalDownloadRoot.isNotEmpty) {
      originalDownloadRoot = appdataOriginalDownloadRoot;
      changed = true;
    }

    var customLibraryRoots = baseConfig.customLibraryRoots;
    if (customLibraryRoots.every((path) => path.trim().isEmpty)) {
      final appdataCustomLibraryRoots = appdataConfig.customLibraryRoots
          .map((path) => path.trim())
          .where((path) => path.isNotEmpty)
          .toList(growable: false);
      if (appdataCustomLibraryRoots.isNotEmpty) {
        customLibraryRoots = appdataCustomLibraryRoots;
        changed = true;
      }
    }

    var customLibraryCollectionShellModes =
        baseConfig.customLibraryCollectionShellModes;
    if (customLibraryCollectionShellModes.isEmpty &&
        appdataConfig.customLibraryCollectionShellModes.isNotEmpty) {
      customLibraryCollectionShellModes =
          appdataConfig.customLibraryCollectionShellModes;
      changed = true;
    }

    if (!changed) {
      return baseConfig;
    }

    final nextConfig = baseConfig.copyWith(
      currentDownloadRoot: currentDownloadRoot,
      originalDownloadRoot: originalDownloadRoot,
      customLibraryRoots: customLibraryRoots,
      customLibraryCollectionShellModes: customLibraryCollectionShellModes,
    );
    // 这是"把 GUI 已有的非空路径单向播种进空字段"，不改 `managedDataRoot`，
    // 因此不是切根前的提前落盘；但仍然用同一套暂存+替换写，避免留下截断配置。
    await _persistResolvedConfig(nextConfig);
    return nextConfig;
  }

  PicaKeepServerConfig _resolveAppdataConfigOverlay(
    PicaKeepServerConfig baseConfig,
  ) {
    final currentDownloadRoot = _resolveCurrentDownloadRoot();
    final originalDownloadRoot =
        appdata.settings[originalDownloadDirSettingIndex].trim();
    final customLibraryRoots =
        decodeLocalComicPathList(appdata.settings[localComicPathsSettingIndex]);
    final customLibraryCollectionShellModes = decodeLocalCollectionShellPathMap(
      appdata.settings[localLibraryCollectionShellSettingIndex],
    );
    final port = int.tryParse(
          normalizeServiceAdminPortValue(
            appdata.settings[serviceAdminPortSettingIndex],
          ),
        ) ??
        defaultServiceAdminPortInt;
    final mode = normalizeManagedDataSourceMode(
      appdata.settings[managedDataSourceModeSettingIndex],
    );

    return baseConfig.copyWith(
      port: port,
      currentDownloadRoot: switch (mode) {
        managedDataSourceModeCurrentAndOriginal => currentDownloadRoot,
        managedDataSourceModeOriginalOnly => '',
        _ => currentDownloadRoot,
      },
      originalDownloadRoot: switch (mode) {
        managedDataSourceModeCurrentAndOriginal =>
          originalDownloadRoot != currentDownloadRoot
              ? originalDownloadRoot
              : '',
        managedDataSourceModeOriginalOnly => originalDownloadRoot,
        _ => '',
      },
      customLibraryRoots: customLibraryRoots,
      customLibraryCollectionShellModes: customLibraryCollectionShellModes,
    );
  }

  Future<PicaKeepServerConfig> _loadBaseConfig() async {
    final file = File(configPath);
    if (!await file.exists()) {
      return PicaKeepServerConfig.defaults();
    }
    return PicaKeepServerConfig.load(configPath);
  }

  bool _hasSameServerBinding(
    PicaKeepServerConfig currentConfig,
    PicaKeepServerConfig nextConfig,
  ) {
    return currentConfig.host.trim() == nextConfig.host.trim() &&
        currentConfig.port == nextConfig.port;
  }

  /// 只在根租约允许持久化后调用；先完整写同目录临时文件，再替换配置文件。
  /// 临时文件写入或替换失败时向上传播，由根租约恢复旧上下文。
  Future<void> _persistResolvedConfig(PicaKeepServerConfig config) async {
    final destination = File(configPath);
    final staged = File(
        '${destination.path}.pending-$pid-${DateTime.now().microsecondsSinceEpoch}');
    try {
      await PicaKeepServerConfig.save(staged.path, config);
      await staged.rename(destination.path);
    } catch (_) {
      if (await staged.exists()) {
        try {
          await staged.delete();
        } catch (cleanupError) {
          _state.addLog('config', '配置临时文件清理失败：${cleanupError.runtimeType}');
        }
      }
      rethrow;
    }
  }

  /// 用解析后的配置重启 HTTP 服务。
  ///
  /// 顺序是硬约束：**先**做数据层 reload（换根走根租约、保存只在租约内、候选上下文
  /// 就绪后才写），**再**停旧服务、起新服务。理由：
  /// - 反过来的话，换根失败会留下"服务已停、数据层还是旧根"的空窗，用户只能手动重启；
  /// - 旧服务在租约期间照常可读，只是不会被提前关掉 —— 而租约本身已经冻结了新结构写，
  ///   不会有人在这段时间往旧根写结构。
  ///
  /// 保存只发生一次（reload 的 persist 回调），失败即整体失败，不进停服务那一段。
  Future<void> _restartWithResolvedConfig(
    PicaKeepServerConfig config,
  ) async {
    await reloadManagedDataStoresForServerConfig(config,
        persistConfiguration: () => _persistResolvedConfig(config));
    final server = _server;
    if (server != null) {
      try {
        await _stopMdnsAdvertisement();
        await server.stop();
      } finally {
        _server = null;
        _invalidateStandaloneSnapshot();
        _notify();
      }
    }
    _invalidateStandaloneSnapshot();
    final nextServer = PicaKeepAdminServer(
      configPath: configPath,
      runtimeState: _state,
    );
    _server = nextServer;
    _notify();
    try {
      await nextServer.start(config: config);
    } catch (e) {
      _server = null;
      await _stopMdnsAdvertisement();
      if (_isPortAlreadyBoundError(e)) {
        _state.markError('端口 ${config.port} 已被占用');
        _notify();
        return;
      }
      _notify();
      rethrow;
    }
    await _startMdnsAdvertisement(config);
  }

  Future<ServerResourceSnapshot> _readStandaloneSnapshot(
    PicaKeepServerConfig config,
  ) async {
    final cacheKey = _buildStandaloneSnapshotKey(config);
    final snapshot = _standaloneSnapshot;
    if (snapshot != null && _standaloneSnapshotKey == cacheKey) {
      return snapshot;
    }
    final nextSnapshot = await _scanner.scan(
      currentDownloadRoot: config.currentDownloadRoot,
      originalDownloadRoot: config.originalDownloadRoot,
      customLibraryRoots: config.customLibraryRoots,
      customLibraryCollectionShellModes:
          config.customLibraryCollectionShellModes,
    );
    _standaloneSnapshot = nextSnapshot;
    _standaloneSnapshotKey = cacheKey;
    return nextSnapshot;
  }

  String _buildStandaloneSnapshotKey(PicaKeepServerConfig config) {
    return [
      config.currentDownloadRoot.trim(),
      config.originalDownloadRoot.trim(),
      encodeLocalCollectionShellPathMap(
        config.customLibraryCollectionShellModes,
      ),
      ...config.customLibraryRoots.map((path) => path.trim()),
    ].where((path) => path.isNotEmpty).join('\n');
  }

  void _invalidateStandaloneSnapshot() {
    _standaloneSnapshot = null;
    _standaloneSnapshotKey = null;
  }

  String _detailTextForStandaloneSnapshot(
    PicaKeepServerConfig config,
    ServerResourceSnapshot snapshot,
  ) {
    if (_state.lifecycle != serverRuntimeLifecycleStopped) {
      return _detailTextForLifecycle(_state);
    }
    if (snapshot.roots.isEmpty) {
      return '当前服务未启动，且还没有可纳入管理的本地资源目录。配置完成后可通过 ${_buildStatusUrl(config)} 暴露状态接口。';
    }
    final availableRootCount =
        snapshot.roots.where((root) => root.exists).length;
    final missingRootCount = snapshot.roots.length - availableRootCount;
    final buffer = StringBuffer(
      '当前服务未启动，但已预扫描到 ${snapshot.totalComicCount} 本漫画、${snapshot.totalBytes} 字节资源。',
    )..write('可用根目录 $availableRootCount 个');
    if (missingRootCount > 0) {
      buffer.write('，缺失根目录 $missingRootCount 个');
    }
    buffer.write('。启动后将直接基于这些本地资源对外提供服务。');
    return buffer.toString();
  }

  String _resolveCurrentDownloadRoot() {
    final configuredPath = appdata.settings[22].trim();
    if (configuredPath.isNotEmpty) {
      return configuredPath;
    }
    return '';
  }

  String _statusTextForLifecycle(String lifecycle) {
    return switch (lifecycle) {
      serverRuntimeLifecycleStarting => '启动中',
      serverRuntimeLifecycleRunning => '在线',
      serverRuntimeLifecycleStopping => '停止中',
      serverRuntimeLifecycleError => '启动失败',
      _ => '未启动',
    };
  }

  String _detailTextForLifecycle(ServerRuntimeState state) {
    if (state.lastError?.trim().isNotEmpty == true) {
      return state.lastError!.trim();
    }
    if (state.lastMessage?.trim().isNotEmpty == true) {
      return state.lastMessage!.trim();
    }
    return '当前本地服务尚未启动。配置文件与资源路径已准备，可直接在设置或服务信息页启动本地服务。';
  }

  Future<void> _startMdnsAdvertisement(PicaKeepServerConfig config) async {
    try {
      final effectiveHost = config.advertiseHost.trim().isNotEmpty
          ? config.advertiseHost.trim()
          : config.host;
      final effectivePort = config.advertisePort ?? config.port;
      await _mdnsAdvertiser.start(
        host: effectiveHost,
        port: effectivePort,
        explicitAdvertiseHost: config.advertiseHost.trim().isNotEmpty
            ? config.advertiseHost.trim()
            : null,
      );
      _state.addLog('mdns',
          '已发布 mDNS 服务 _picakeep._tcp.local:$effectiveHost:$effectivePort');
    } catch (error) {
      _state.addLog('mdns', 'mDNS 服务发布失败：$error');
    }
  }

  Future<void> _stopMdnsAdvertisement() async {
    try {
      await _mdnsAdvertiser.stop();
    } catch (error) {
      _state.addLog('mdns', 'mDNS 服务撤销失败：$error');
    }
  }

  String _buildStatusUrl(PicaKeepServerConfig config) {
    return 'http://${_buildDisplayHost(config.host)}:${config.port}/status';
  }

  String _buildAdminUrl(PicaKeepServerConfig config) {
    return 'http://${_buildDisplayHost(config.host)}:${config.port}/admin-view';
  }

  String _buildDisplayHost(String host) {
    final trimmed = host.trim();
    if (trimmed.isEmpty ||
        trimmed == '0.0.0.0' ||
        trimmed == '::' ||
        trimmed == '::0') {
      return '<当前设备IP>';
    }
    return trimmed;
  }

  List<String> _readStringList(Object? value, List<String> fallback) {
    if (value is List) {
      final seen = <String>{};
      return value
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty && seen.add(e))
          .toList(growable: false);
    }
    return fallback;
  }

  int? _readInt(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    return int.tryParse(value?.toString() ?? '');
  }

  void _scheduleNotify() {
    _pendingNotifyTimer?.cancel();
    _pendingNotifyTimer = Timer(const Duration(milliseconds: 250), _notifyNow);
  }

  void _scheduleStatsNotify() {
    _pendingStatsNotifyTimer?.cancel();
    _pendingStatsNotifyTimer =
        Timer(const Duration(milliseconds: 500), _notifyStatsNow);
  }

  void _notify() {
    _pendingNotifyTimer?.cancel();
    _notifyNow();
  }

  void _notifyNow() {
    App.notifyServiceRuntimeChanged();
  }

  void _notifyStatsNow() {
    App.notifyServiceStatsChanged();
  }
}
