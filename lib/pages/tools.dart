import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_reorderable_grid_view/widgets/reorderable_builder.dart';
import 'package:picakeep/base.dart' hide eraseCache;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/archive/archive_memory_cache.dart';
import 'package:picakeep/foundation/archive/archive_reading_service.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/cache_file_inventory.dart';
import 'package:picakeep/foundation/cache_size_refresh.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/local_cover_cache.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/image_pipeline/derived_image_store.dart';
import 'package:picakeep/foundation/online_cover_pin_store.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/pages/app_capabilities_page.dart';
import 'package:picakeep/pages/eh_subscription_page.dart';
import 'package:picakeep/pages/icon_motion_lab_page.dart';
import 'package:picakeep/pages/local_library_page.dart';
import 'package:picakeep/pages/lost_downloads_page.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/webview.dart';
import 'package:picakeep/pages/service_info_page.dart';
import 'package:picakeep/pages/settings/archive_settings_page.dart';
import 'package:picakeep/pages/tool_display_config.dart';
import 'package:picakeep/pages/trash_page.dart';
import 'package:picakeep/pages/venera_import_management_page.dart';
import 'package:picakeep/tools/io_tools.dart';
import 'package:picakeep/tools/translations.dart';

/// 所有缓存清理使用同一确认边界，只有明确确认才执行传入动作。
Future<bool> confirmCacheCleanup(BuildContext context,
    {required String title,
    required String description,
    required Future<void> Function() onConfirmed}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      content: Text(description),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text('取消'.tl),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text('清理'.tl),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return false;
  await onConfirmed();
  return true;
}

class _ToolsCacheSnapshot extends CacheSizeSnapshot {
  const _ToolsCacheSnapshot(super.totalBytes, super.purposeBytes, this.covers,
      this.legacyPins, this.unresolvedLegacyPins, this.legacyLocalCount,
      this.legacyLocalBytes);
  final CoverLifecycleStatistics covers;
  final int legacyPins;
  final bool unresolvedLegacyPins;
  final int legacyLocalCount;
  final int legacyLocalBytes;
}

/// 工具页统计只读取占用，展开和清理后刷新都不能额外触发其它用途的回收。
Future<CacheSizeSnapshot> loadToolsCacheSnapshot() async {
  LocalCoverCache.installLegacyProtection();
  await CoverCache.instance.initialize();
  final pins = await OnlineCoverPinStore.instance.pinnedPaths();
  final inventory = await scanCacheFiles([
    App.cachePath,
    '${App.dataPath}${Platform.pathSeparator}cache',
    '${App.dataPath}${Platform.pathSeparator}local_library_cache'
        '${Platform.pathSeparator}covers',
    '${App.dataPath}${Platform.pathSeparator}cover_lifecycle'
        '${Platform.pathSeparator}files',
    ...CoverCacheGuard.legacyLocalRoots,
  ]);
  final covers = await CoverCache.instance.statistics();
  final legacy = inventory.files
      .where((item) => CoverCacheGuard.isLegacyLocalProtected(item.path))
      .toList();
  return _ToolsCacheSnapshot(inventory.totalBytes, inventory.purposeBytes,
      covers, pins.length, OnlineCoverPinStore.instance.hasUnresolvedIndex,
      legacy.length, legacy.fold(0, (sum, item) => sum + item.size));
}

const _cachePurposeLabels = {
  'cover': '封面文件',
  'preview': '预览',
  'readerLevel': '阅读清晰层',
  'readerTile': '阅读分块',
  'original': '原图临时文件',
  'workspace': '图片处理临时文件',
  'other': '其它缓存',
};

const _coverCategoryLabels = {
  CoverOwnerKind.history: '历史',
  CoverOwnerKind.localFavorite: '本地收藏',
  CoverOwnerKind.networkFavorite: '网络收藏',
  CoverOwnerKind.aiConversation: 'AI 对话',
  CoverOwnerKind.aiDownloadQueue: 'AI 下载清单',
  CoverOwnerKind.downloadQueue: '下载队列',
  CoverOwnerKind.downloadedWork: '已下载作品',
  CoverOwnerKind.localWork: '本地作品',
  CoverOwnerKind.comicExplore: '漫画探索',
  CoverOwnerKind.illustrationExplore: '插画探索',
  CoverOwnerKind.legacy: '旧版关联',
};

class ToolsPage extends StatefulWidget {
  const ToolsPage({super.key, this.startInCustomizeMode = false});

  final bool startInCustomizeMode;

  @override
  State<ToolsPage> createState() => _ToolsPageState();
}

class _ToolsPageState extends State<ToolsPage> {
  final ScrollController _scrollController = ScrollController();

  bool _customizingExternalTools = false;
  bool _cacheManagementExpanded = false;
  bool _onlineToolsExpanded = false;
  int? _cacheSizeBytes;
  Map<String, int> _cachePurposeBytes = const {};
  CoverLifecycleStatistics? _coverStatistics;
  int _legacyPins = 0;
  bool _unresolvedLegacyPins = false;
  int _legacyLocalCount = 0;
  int _legacyLocalBytes = 0;
  bool _cleaningCache = false;
  late final CacheSizeRefreshController _cacheRefresh;
  late List<String> _orderedExternalIds;
  late Set<String> _visibleExternalIds;

  @override
  void initState() {
    super.initState();
    _customizingExternalTools = widget.startInCustomizeMode;
    _cacheRefresh = CacheSizeRefreshController(scanner: loadToolsCacheSnapshot);
    final preferences = readToolDisplayPreferences();
    _orderedExternalIds = List<String>.from(preferences.orderedExternalIds);
    _visibleExternalIds = Set<String>.from(preferences.visibleExternalIds);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _toggleCustomizeMode() {
    setState(() {
      _customizingExternalTools = !_customizingExternalTools;
    });
  }

  void _exitCustomizeMode() {
    if (!_customizingExternalTools) {
      return;
    }
    setState(() {
      _customizingExternalTools = false;
    });
  }

  void _enterCustomizeMode() {
    if (_customizingExternalTools) {
      return;
    }
    setState(() {
      _customizingExternalTools = true;
    });
  }

  void _toggleExternalToolVisibility(String id) {
    setState(() {
      if (_visibleExternalIds.contains(id)) {
        _visibleExternalIds.remove(id);
      } else {
        _visibleExternalIds.add(id);
      }
    });
    unawaited(_saveExternalToolPreferences());
  }

  Future<void> _saveExternalToolPreferences() {
    return saveToolDisplayPreferences(
      ToolDisplayPreferences(
        orderedExternalIds: _orderedExternalIds,
        visibleExternalIds: _visibleExternalIds,
      ),
    );
  }

  void _toggleCacheManagement() {
    setState(() {
      _cacheManagementExpanded = !_cacheManagementExpanded;
    });
    if (_cacheManagementExpanded) {
      unawaited(_refreshCacheSize());
    }
  }

  void _toggleOnlineTools() {
    setState(() {
      _onlineToolsExpanded = !_onlineToolsExpanded;
    });
  }

  /// 刷新总占用与七项小计，并让两者**来自同一次扫描**。
  ///
  /// 闸门与"排队一次补跑"的语义在 [CacheSizeRefreshController] 里：正在扫描时
  /// 到达的请求不会被丢弃，而是合并成一次补跑——"改完缓存上限立刻点清除缓存"
  /// 这类顺序不会出现"清完了数字还是旧的"。
  ///
  /// [discardCurrent] 用于"清完缓存"：先把已有结果作废，让 UI **立刻**退回
  /// "计算中"，而不是在全盘扫描的这段可感知耗时里继续画清空前的旧数字。
  Future<void> _refreshCacheSize({bool discardCurrent = false}) async {
    // 立刻进入"计算中"：全盘 stat 走 Isolate.run，有可感知耗时，没有这一帧
    // 用户点完会以为卡住。
    if (mounted) {
      setState(() {
        if (discardCurrent) {
          _cacheRefresh.reset();
          _cacheSizeBytes = null;
          _cachePurposeBytes = const {};
          _coverStatistics = null;
          _legacyLocalCount = 0;
          _legacyLocalBytes = 0;
        }
      });
    }
    await _cacheRefresh.refresh();
    if (!mounted) {
      return;
    }
    final snapshot = _cacheRefresh.value;
    if (snapshot == null) {
      return;
    }
    setState(() {
      _cacheSizeBytes = snapshot.totalBytes;
      _cachePurposeBytes = snapshot.purposeBytes;
      if (snapshot is _ToolsCacheSnapshot) {
        _coverStatistics = snapshot.covers;
        _legacyLocalCount = snapshot.legacyLocalCount;
        _legacyLocalBytes = snapshot.legacyLocalBytes;
        _legacyPins = snapshot.legacyPins;
        _unresolvedLegacyPins = snapshot.unresolvedLegacyPins;
      }
    });
  }

  String get _cacheLimitText {
    final current = _cacheSizeBytes == null
        ? (_cacheRefresh.isScanning ? '计算中'.tl : '--')
        : bytesLengthToReadableSize(_cacheSizeBytes!);
    final limit =
        bytesLengthToReadableSize(appdata.appSettings.cacheLimit * 1024 * 1024);
    return '总占用 $current · 普通缓存上限 $limit';
  }

  /// 七项小计的同一行文案。
  ///
  /// 计算中时显示"计算中"而不是 `0 B`——后者会和上方的总占用自相矛盾
  /// （"0 B / 524 MB"配着七个"0 B"，或总占用已更新而小计还是旧值）。
  String _cachePurposeText(String key) {
    if (_cacheRefresh.isScanning) {
      return '计算中'.tl;
    }
    return bytesLengthToReadableSize(_cachePurposeBytes[key] ?? 0);
  }

  Future<void> _editCacheLimit(BuildContext context) async {
    final controller =
        TextEditingController(text: appdata.appSettings.cacheLimit.toString());
    final value = await showDialog<int>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('缓存大小限制'.tl),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: InputDecoration(
            suffixText: 'MB',
            hintText: '请输入缓存大小限制'.tl,
          ),
          onSubmitted: (raw) {
            final parsed = int.tryParse(raw.trim());
            if (parsed != null && parsed > 0) {
              Navigator.of(dialogContext).pop(parsed);
            }
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('取消'.tl),
          ),
          FilledButton(
            onPressed: () {
              final parsed = int.tryParse(controller.text.trim());
              if (parsed != null && parsed > 0) {
                Navigator.of(dialogContext).pop(parsed);
              }
            },
            child: Text('确定'.tl),
          ),
        ],
      ),
    );
    controller.dispose();
    if (value == null) {
      return;
    }
    appdata.appSettings.cacheLimit = value;
    await appdata.updateSettings();
    // 只有用户确认修改上限才主动按新限额回收；统计刷新保持只读。
    await RemoteLibraryDataSource.trimCacheToLimit();
    if (mounted) {
      setState(() {});
      unawaited(_refreshCacheSize());
    }
  }

  /// 工具入口的来源可见性防御。
  ///
  /// 卡片/子项按 `isListed` 隐藏，但外显工具、已弹出的入口或旧路由仍可能
  /// 直接调到 [_openTool]；进入页面前再拦一次，避免「入口没了仍能打开」。
  bool _ensureSourceListed(BuildContext context, String sourceKey) {
    final listed = ComicSourceSettings.fromSettings(appdata.settings)
        .isSourceListed(sourceKey);
    if (listed) return true;
    _showSourceHiddenHint(context);
    return false;
  }

  void _showSourceHiddenHint(BuildContext context) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('该工具对应的来源已隐藏，请先在设置中开启 R18 内置源'.tl)),
    );
  }

  /// 「打开链接」按四个内置 R18 源任一可见决定是否可用（总开关语义下四源同显隐）。
  bool _openLinkAvailable() {
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    return builtInR18ComicSourceKeys.any((key) => config.isSourceListed(key));
  }

  Future<void> _openTool(BuildContext context, String id) {
    switch (id) {
      case serviceInfoToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => const ServiceInfoPage(standalone: true),
          ),
        );
      case localFilesToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => const LocalLibraryFilesPage(),
          ),
        );
      case localStorageToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => const LocalLibraryStoragePage(),
          ),
        );
      case appCapabilitiesToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const AppCapabilitiesPage()),
        );
      case trashToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const TrashPage()),
        );
      case clearCacheToolId:
        return _clearCache(context);
      case archiveSettingsToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ArchiveSettingsPage()),
        );
      case lostDownloadsToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const LostDownloadsPage()),
        );
      case iconMotionLabToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const IconMotionLabPage()),
        );
      case ehSubscriptionToolId:
        if (!_ensureSourceListed(context, 'ehentai')) {
          return Future.value();
        }
        return Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const EhSubscriptionPage()),
        );
      case imageSearchBotToolId:
        return _openWebview(context, 'https://soutubot.moe/', '搜图bot酱');
      case imageSearchSauceToolId:
        return _openWebview(context, 'https://saucenao.com/', 'SauceNAO');
      case openLinkToolId:
        if (!_openLinkAvailable()) {
          _showSourceHiddenHint(context);
          return Future.value();
        }
        return _showOpenLinkDialog(context);
      case jmComicIdToolId:
        if (!_ensureSourceListed(context, 'jm')) {
          return Future.value();
        }
        return _showJmIdDialog(context);
      case veneraImportManagementToolId:
        return Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => const VeneraImportManagementPage(),
          ),
        );
      default:
        return Future.value();
    }
  }

  Future<void> _runCacheCleanup(BuildContext context,
      {required String title,
      required String description,
      required Future<void> Function() action}) async {
    if (_cleaningCache) return;
    setState(() => _cleaningCache = true);
    try {
      final cleared = await confirmCacheCleanup(context,
          title: title, description: description, onConfirmed: action);
      if (!cleared || !context.mounted) return;
      // 清理仍会保留在用和受保护文件，必须重算，不能乐观归零。
      await _refreshCacheSize(discardCurrent: true);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('清理完成，已保留受保护和正在使用的文件'.tl)));
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('清理未完成，请稍后重试'.tl)));
      }
    } finally {
      if (mounted) setState(() => _cleaningCache = false);
    }
  }

  Future<void> _clearCache(BuildContext context, {String? purpose}) =>
      _runCacheCleanup(context,
          title:
              purpose == null ? '清除缓存'.tl : '清理${_cachePurposeLabels[purpose]}',
          description: purpose == null
              ? '清理可回收的图片和阅读缓存。历史、收藏、AI 清单等业务记录保留，本地封面、旧版保护和正在使用的文件保留。'
              : '只清理${_cachePurposeLabels[purpose]}中的可回收缓存；业务记录、本地封面和正在使用的文件保留，需要时会重新生成或下载。',
          action: () => eraseCache(purpose: purpose));

  Future<void> _clearCoverCategory(BuildContext context, CoverOwnerKind kind) =>
      _runCacheCleanup(context,
          title: '清理${_coverCategoryLabels[kind]}封面',
          description: '只解除该分类的封面缓存保留。业务记录、本地封面及其他分类仍在使用的共享封面保留；再次查看时可重新缓存。',
          action: () async {
        await CoverCache.instance.clear(category: kind);
      });

  Future<void> _editArchiveCacheLimit(BuildContext context) async {
    final current = int.tryParse(
          appdata.settings[archiveReadingCacheLimitMbSettingIndex],
        ) ??
        32;
    final controller = TextEditingController(text: current.toString());
    final value = await showDialog<int>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('压缩包阅读缓存大小限制'.tl),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          decoration:
              const InputDecoration(suffixText: 'MB', hintText: '8~256'),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('取消'.tl),
          ),
          TextButton(
            onPressed: () {
              final v = int.tryParse(controller.text);
              Navigator.of(dialogContext).pop(v);
            },
            child: Text('确定'.tl),
          ),
        ],
      ),
    );
    if (value != null) {
      final clamped = value.clamp(8, 256);
      appdata.settings[archiveReadingCacheLimitMbSettingIndex] =
          clamped.toString();
      await appdata.updateSettings();
      ArchiveMemoryCache.instance.setLimitMB(clamped);
      if (mounted) setState(() {});
    }
  }

  Future<void> _clearArchiveCache(BuildContext context) => _runCacheCleanup(
      context,
      title: '清理压缩包阅读缓存'.tl,
      description: '清理压缩包阅读时的临时解码缓存，压缩包原件和阅读记录保留。',
      action: () async =>
          ArchiveReadingService.instance.clearAllReadingState());

  Future<void> _clearPinnedCovers(BuildContext context) => _runCacheCleanup(
      context,
      title: '解除旧版封面保护'.tl,
      description:
          '解除旧版本保存的路径保护，不立即删除图片，也不影响当前封面分类和业务记录。无法读取的旧记录也会放弃保护，后续清理可回收这些旧缓存。',
      action: OnlineCoverPinStore.instance.clearAll);

  Future<void> _openWebview(
      BuildContext context, String url, String title) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AppWebview(
          initialUrl: url,
          singlePage: false,
          onTitleChange: (pageTitle, controller) {
            // 可以在这里更新标题
          },
        ),
      ),
    );
  }

  Future<void> _showOpenLinkDialog(BuildContext context) async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('打开链接'.tl),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: '输入 EH/NH/Hitomi/JM 链接'.tl,
          ),
          onSubmitted: (value) {
            if (value.trim().isNotEmpty) {
              Navigator.of(dialogContext).pop(value.trim());
            }
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('取消'.tl),
          ),
          FilledButton(
            onPressed: () {
              final value = controller.text.trim();
              if (value.isNotEmpty) {
                Navigator.of(dialogContext).pop(value);
              }
            },
            child: Text('打开'.tl),
          ),
        ],
      ),
    );
    controller.dispose();

    if (result == null || !context.mounted) {
      return;
    }

    // 解析链接并跳转
    final uri = Uri.tryParse(result);
    if (uri == null) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('无效的链接'.tl),
            duration: const Duration(seconds: 2),
          ),
        );
      }
      return;
    }

    // 根据域名判断来源；链接所属源已隐藏时拒绝打开（入口隐藏之外的第二道防线）。
    final host = uri.host.toLowerCase();
    if (host.contains('e-hentai.org') || host.contains('exhentai.org')) {
      // EH链接：https://e-hentai.org/g/123456/abcdef/
      final pathSegments = uri.pathSegments;
      if (pathSegments.length >= 3 && pathSegments[0] == 'g') {
        if (!_ensureSourceListed(context, 'ehentai')) return;
        App.pushInner(() => EhentaiComicPageV2(result));
        return;
      }
    } else if (host.contains('nhentai')) {
      // NH链接：https://nhentai.net/g/123456/ 或 https://nhentai.xxx/g/123456/
      final match = RegExp(r'/g/(\d+)').firstMatch(uri.path);
      if (match != null) {
        final id = match.group(1)!;
        if (!_ensureSourceListed(context, 'nhentai')) return;
        App.pushInner(() => NhentaiComicPageV2(id));
        return;
      }
    } else if (host.contains('18comic.vip') ||
        host.contains('18comic.org') ||
        host.contains('jmcomic') ||
        result.toLowerCase().contains('jm')) {
      // JM链接：https://18comic.vip/album/123456/ 或包含 jm 关键字
      final match = RegExp(r'/album/(\d+)|/(\d+)').firstMatch(uri.path);
      if (match != null) {
        final id = match.group(1) ?? match.group(2);
        if (id != null) {
          if (!_ensureSourceListed(context, 'jm')) return;
          App.pushInner(() => JmComicPageV2(id));
          return;
        }
      }
    }

    // 无法识别
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('无法识别的链接'.tl),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _showJmIdDialog(BuildContext context) async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('禁漫漫画ID'.tl),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            hintText: '输入漫画 ID（纯数字）'.tl,
          ),
          onSubmitted: (value) {
            if (value.trim().isNotEmpty) {
              Navigator.of(dialogContext).pop(value.trim());
            }
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('取消'.tl),
          ),
          FilledButton(
            onPressed: () {
              final value = controller.text.trim();
              if (value.isNotEmpty) {
                Navigator.of(dialogContext).pop(value);
              }
            },
            child: Text('打开'.tl),
          ),
        ],
      ),
    );
    controller.dispose();

    if (result == null || !context.mounted) {
      return;
    }

    final id = int.tryParse(result);
    if (id == null) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('请输入有效的数字 ID'.tl),
            duration: const Duration(seconds: 2),
          ),
        );
      }
      return;
    }

    App.pushInner(() => JmComicPageV2(result));
  }

  Widget _buildCoverCacheManagement(BuildContext context) {
    final statistics = _coverStatistics;
    String size(int bytes) => bytesLengthToReadableSize(bytes);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      ListTile(
        leading: const Icon(Icons.collections_outlined),
        title: const Text('封面分类'),
        subtitle: Text(statistics == null
            ? '计算中'
            : '总占用 ${size(statistics.totalBytes)}（共享文件只计一次）\n'
                '本地 ${size(statistics.localBytes)} · 持久 ${size(statistics.persistentBytes)} · '
                '会话 ${size(statistics.sessionBytes)}'
                '${statistics.unknownBytes > 0 ? '\n待核实 ${size(statistics.unknownBytes)}，暂时保护' : ''}'),
      ),
      const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16),
        child: Text('本地展示封面不占普通缓存配额。分类占用包含共享文件；可释放量已排除本地、在用及其他分类保留的文件。'),
      ),
      if (_legacyLocalCount > 0)
        ListTile(
          dense: true,
          title: const Text('待核实旧本地封面'),
          subtitle: Text('$_legacyLocalCount 个 · ${size(_legacyLocalBytes)}，保留至来源确认'),
        ),
      for (final category in _coverCategoryLabels.entries)
        ListTile(
          dense: true,
          title: Text(category.value),
          subtitle: Text(statistics == null
              ? '计算中'
              : '实际关联 ${statistics.categories[category.key]!.associationCount} · '
                  '占用 ${size(statistics.categories[category.key]!.byteLength)} · '
                  '可释放 ${size(statistics.categories[category.key]!.reclaimableBytes)}'),
          trailing: IconButton(
            tooltip: '清理${category.value}封面',
            icon: const Icon(Icons.delete_outline),
            onPressed: _cleaningCache || statistics == null
                ? null
                : () => _clearCoverCategory(context, category.key),
          ),
        ),
    ]);
  }

  Widget _buildCacheManagementCard(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card.outlined(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ListTile(
            leading: const Icon(Icons.delete_sweep),
            title: Text('缓存管理'.tl),
            subtitle: Text('管理本地缓存数据'.tl),
            trailing: AnimatedRotation(
              turns: _cacheManagementExpanded ? 0.25 : 0,
              duration: const Duration(milliseconds: 180),
              child: const Icon(Icons.chevron_right),
            ),
            onTap: _toggleCacheManagement,
            onLongPress: _enterCustomizeMode,
          ),
          AnimatedCrossFade(
            firstChild: const SizedBox.shrink(),
            secondChild: Column(
              children: [
                Divider(height: 1, color: colorScheme.outlineVariant),
                ListTile(
                  leading: const Icon(Icons.sd_storage_outlined),
                  title: Text('缓存大小限制'.tl),
                  subtitle: Text(_cacheLimitText),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _editCacheLimit(context),
                ),
                ListTile(
                  leading: const Icon(Icons.delete_outline),
                  title: Text('清除缓存'.tl),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _cleaningCache ? null : () => _clearCache(context),
                ),
                for (final category in _cachePurposeLabels.entries)
                  ListTile(
                    dense: true,
                    title: Text(category.value.tl),
                    subtitle: Text(_cachePurposeText(category.key)),
                    trailing: IconButton(
                      tooltip: '清理${category.value}',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: _cleaningCache
                          ? null
                          : () => _clearCache(context, purpose: category.key),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Text(
                      '${'正在处理的临时空间'.tl}：${bytesLengthToReadableSize(ImageTemporaryPool.shared.reservedBytes)} / '
                      '${bytesLengthToReadableSize(ImageTemporaryPool.shared.maximumBytes)}'),
                ),
                _buildCoverCacheManagement(context),
                ListTile(
                  leading: const Icon(Icons.folder_zip_outlined),
                  title: Text('压缩包阅读缓存大小限制'.tl),
                  subtitle: Text(
                    '${appdata.settings[archiveReadingCacheLimitMbSettingIndex]} MB',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _editArchiveCacheLimit(context),
                ),
                ListTile(
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: Text('清理压缩包阅读缓存'.tl),
                  trailing: const Icon(Icons.chevron_right),
                  onTap:
                      _cleaningCache ? null : () => _clearArchiveCache(context),
                ),
                if (_legacyPins > 0 || _unresolvedLegacyPins)
                  ListTile(
                    leading: const Icon(Icons.image_not_supported_outlined),
                    title: Text('解除旧版封面保护'.tl),
                    subtitle: Text(_unresolvedLegacyPins
                        ? '旧索引无法完整读取，暂时保护旧缓存；可明确解除此兼容保护。'
                        : '旧版保护 $_legacyPins 个路径；解除后可由后续清理回收。'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _cleaningCache
                        ? null
                        : () => _clearPinnedCovers(context),
                  ),
              ],
            ),
            crossFadeState: _cacheManagementExpanded
                ? CrossFadeState.showSecond
                : CrossFadeState.showFirst,
            duration: const Duration(milliseconds: 180),
          ),
        ],
      ),
    );
  }

  Widget _buildOnlineToolsCard(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    final ehentaiVisible = config.isSourceListed('ehentai');
    final jmVisible = config.isSourceListed('jm');
    // 四个内置 R18 源任一可见即保留「打开链接」；具体链接所属源是否可见在
    // 提交时再按 isListed 拒绝，防止从剪切板/旧弹层带进隐藏源链接。
    final openLinkVisible =
        builtInR18ComicSourceKeys.any((key) => config.isSourceListed(key));
    return Card.outlined(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ListTile(
            leading: const Icon(Icons.language),
            title: Text('在线工具'.tl),
            subtitle: Text('使用工具发现更多漫画'.tl),
            trailing: AnimatedRotation(
              turns: _onlineToolsExpanded ? 0.25 : 0,
              duration: const Duration(milliseconds: 180),
              child: const Icon(Icons.chevron_right),
            ),
            onTap: _toggleOnlineTools,
            onLongPress: _enterCustomizeMode,
          ),
          AnimatedCrossFade(
            firstChild: const SizedBox.shrink(),
            secondChild: Column(
              children: [
                Divider(height: 1, color: colorScheme.outlineVariant),
                if (ehentaiVisible)
                  ListTile(
                    leading: const Icon(Icons.subscriptions_outlined),
                    title: Text('EH订阅'.tl),
                    subtitle: Text('订阅 EHentai 标签、上传者并在首页展示'.tl),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _openTool(context, ehSubscriptionToolId),
                  ),
                ListTile(
                  leading: const Icon(Icons.image_search),
                  title: Text('搜图bot酱'.tl),
                  subtitle: Text('使用搜图bot酱以图搜图'.tl),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openTool(context, imageSearchBotToolId),
                ),
                ListTile(
                  leading: const Icon(Icons.search),
                  title: Text('SauceNAO搜图'.tl),
                  subtitle: Text('使用 SauceNAO 以图搜图'.tl),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openTool(context, imageSearchSauceToolId),
                ),
                if (openLinkVisible)
                  ListTile(
                    leading: const Icon(Icons.link),
                    title: Text('打开链接'.tl),
                    subtitle: Text('输入 EH/NH/Hitomi/JM 链接跳转到详情页'.tl),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _openTool(context, openLinkToolId),
                  ),
                if (jmVisible)
                  ListTile(
                    leading: const Icon(Icons.tag),
                    title: Text('禁漫漫画ID'.tl),
                    subtitle: Text('输入禁漫天堂漫画 ID 跳转到详情页'.tl),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _openTool(context, jmComicIdToolId),
                  ),
              ],
            ),
            crossFadeState: _onlineToolsExpanded
                ? CrossFadeState.showSecond
                : CrossFadeState.showFirst,
            duration: const Duration(milliseconds: 180),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildRegularToolCards(BuildContext context) {
    return _orderedExternalIds
        .map((id) => toolDisplayDefinitionMap[id])
        .whereType<ToolDisplayDefinition>()
        .map(
          (definition) => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: definition.id == clearCacheToolId
                ? _buildCacheManagementCard(context)
                : definition.id == onlineToolsToolId
                    ? _buildOnlineToolsCard(context)
                    : _ToolCard(
                        key: ValueKey('tool_${definition.id}'),
                        icon: definition.icon,
                        title: definition.title.tl,
                        subtitle: definition.subtitle.tl,
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _openTool(context, definition.id),
                        onLongPress: _enterCustomizeMode,
                      ),
          ),
        )
        .toList(growable: false);
  }

  List<Widget> _buildCustomizeEditorCards(BuildContext context) {
    return _orderedExternalIds
        .map((id) => toolDisplayDefinitionMap[id])
        .whereType<ToolDisplayDefinition>()
        .map(
          (definition) => Padding(
            key: ValueKey('external_${definition.id}'),
            padding: const EdgeInsets.only(bottom: 12),
            child: _ToolCard(
              icon: definition.icon,
              title: definition.title.tl,
              subtitle: definition.subtitle.tl,
              trailing: const Icon(Icons.menu),
              selected: _visibleExternalIds.contains(definition.id),
              onTap: () => _toggleExternalToolVisibility(definition.id),
            ),
          ),
        )
        .toList(growable: false);
  }

  Widget _buildNormalBody(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
      children: _buildRegularToolCards(context),
    );
  }

  Widget _buildCustomizeBody(BuildContext context) {
    return ReorderableBuilder(
      scrollController: _scrollController,
      longPressDelay: const Duration(milliseconds: 500),
      onReorder: (reorderFunc) {
        setState(() {
          _orderedExternalIds = List<String>.from(
            reorderFunc(List<String>.from(_orderedExternalIds)),
          );
        });
        unawaited(_saveExternalToolPreferences());
      },
      dragChildBoxDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
      ),
      builder: (children) {
        return ListView(
          controller: _scrollController,
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
          children: children,
        );
      },
      children: _buildCustomizeEditorCards(context),
    );
  }

  PreferredSizeWidget _buildAppBar(BuildContext context) {
    if (_customizingExternalTools) {
      return AppBar(
        leading: IconButton(
          tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
          onPressed: _exitCustomizeMode,
          icon: const Icon(Icons.close),
        ),
        titleSpacing: 0,
        title: Text('外显按钮与排序'.tl),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Center(
              child: Text(
                '${'已选择'.tl} ${_visibleExternalIds.length} ${'个项目'.tl}',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
          ),
        ],
      );
    }

    return AppBar(
      title: Text('工具'.tl),
      actions: [
        IconButton(
          tooltip: '外显按钮与排序'.tl,
          onPressed: _toggleCustomizeMode,
          icon: const Icon(Icons.tune_outlined),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _buildAppBar(context),
      // 预返回动画（predictive back）会缩放整页。工具页 body 内有多张
      // Card.outlined(Clip.antiAlias) + AnimatedCrossFade，动画期间每张卡片
      // 各自触发离屏 saveLayer（profile 录制见 saveLayer×52），120Hz 下 raster
      // 超 8.33ms 预算导致返回动画卡顿。用 RepaintBoundary 把整页栅格化成单层，
      // 返回缩放只合成这一层纹理，避免每帧重做几十个 saveLayer。
      body: RepaintBoundary(
        child: _customizingExternalTools
            ? _buildCustomizeBody(context)
            : _buildNormalBody(context),
      ),
    );
  }
}

class _ToolCard extends StatelessWidget {
  const _ToolCard({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.onLongPress,
    this.trailing,
    this.selected = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Widget? trailing;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card.outlined(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          ListTile(
            leading: Icon(icon),
            title: Text(title),
            subtitle: Text(subtitle),
            trailing: trailing,
            onTap: onTap,
            onLongPress: onLongPress,
          ),
          if (selected)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colorScheme.primary.withValues(alpha: 0.15),
                    border: Border.all(
                      color: colorScheme.primary,
                      width: 1.6,
                    ),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          colorScheme.primary.withValues(alpha: 0.09),
                          colorScheme.primary.withValues(alpha: 0.19),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
