// PicaKeep「AI 页」设计台预览入口。
//
// **零侵入**：不改 lib/、不改现有 test；本文件只在 `flutter run -d windows -t`
// 这类手动预览里被编译，正式构建（lib/main.dart）不会引用它。
//
// 设计台用法（dart_live 把本入口投到画布）：
//   flutter run -d windows -t test/preview/_ai/preview.dart
//
// 预览内容 = `lib/pages/ai` 下的全部 5 屏，顶部一条页签可直接点选，页面保持
// 真实交互（聊天输入/会话抽屉、下载队列多选、结果清单长按多选、插件诊断、
// 工具调试调用都能点）：
//   1. AI 助手      — AiPage → AiChatPage
//   2. 下载队列     — AiDownloadListPage
//   3. 结果清单     — AiItemListPage（4 条预览示例数据，仅用于看列表形态）
//   4. 工具插件     — AiToolPluginsPage
//   5. 工具调试     — AiToolDebugPage（ai_page.dart 内）
//
// 为什么需要单独入口：这些页面依赖应用级全局（App.dataPath、settings、翻译、
// AI 下载队列、ComicSource 装配）。直接 render 空壳会白屏或崩。本入口照抄
// lib/main.dart 的启动初始化，只去掉三块与 AI 预览无关、且会干扰设计台宿主的
// 东西：
//   - 窗口管理器（`initWindowManagerIfDesktop` 会设最小窗口 500×600，设计台
//     要把客户区钉成 390×844 的手机画幅，会被它顶住）；
//   - 本地服务/系统托盘（预览不提供后台服务）；
//   - Android 专属逻辑（显示模式、动态取色等，桌面为 no-op）。
//
// 注意：预览读的是真实数据目录（对话记录、下载队列、插件配置），页面交互是
// 真的会写盘的。看界面没问题，但不要在这个入口里对真实数据做破坏性操作
// （清空对话 / 删除插件 / 下载等）。

library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_download_queue.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/ai/ai_sources.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/archive/archive_registry.dart';
import 'package:picakeep/foundation/cover_startup.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/image_pipeline/background_image_preparer.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_coordinator.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/pages/ai/ai_download_list_page.dart';
import 'package:picakeep/pages/ai/ai_item_list_page.dart';
import 'package:picakeep/pages/ai/ai_page.dart';
import 'package:picakeep/pages/ai/ai_tool_plugins_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/tools/translations.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _raiseImageCacheLimits();
  await _bootstrapPreviewEnvironment();
  runApp(const AiPagesPreviewApp());
}

/// 与 lib/main.dart 的 `_configureGlobalImageCache` 同口径：AI 结果清单会同时
/// 铺多张封面，默认缓存太小会反复抖动解码。
void _raiseImageCacheLimits() {
  final imageCache = PaintingBinding.instance.imageCache;
  if (imageCache.maximumSizeBytes < 192 * 1024 * 1024) {
    imageCache.maximumSizeBytes = 192 * 1024 * 1024;
  }
  if (imageCache.maximumSize < 180) {
    imageCache.maximumSize = 180;
  }
}

/// 照抄 lib/main.dart 的 `_initializeApplication`（顺序不能换），但把重活分档：
///
/// - **await**：AI 页首帧就要读的东西（数据目录、settings、下载队列、翻译）；
/// - **unawaited**：封面生命周期、ComicSource 装配、标签翻译预热。它们只影响
///   后续网络/封面能力，不挡首屏；让它们后台跑，设计台能更快出画面。
Future<void> _bootstrapPreviewEnvironment() async {
  AppStartupTrace.log('aiPreview.bootstrap.start');

  await App.init();
  // 下载迁移的写屏障：AI 下载页的「加入队列/迁移」路径会查它，桌面预览里也
  // 不能是 null（否则点下载会走异常分支）。
  downloadMigrationAcquireWriteBarrier = ({required from, required to}) async {
    final lease = await OnlineDownloadManager.instance
        .acquireDownloadMigration(from: from, to: to);
    return (committed) => lease.release(committed: committed);
  };

  await appdata.readEssentialData();
  ArchiveRegistry.initDefaults();
  await LogFileService.instance.init();
  await loadTranslations();
  // AI 下载页 build 时直接读单例里的队列，必须先 load 完再 runApp。
  await AiDownloadQueue.instance.load();
  unawaited(OnlineDownloadManager.instance.loadQueue());

  // 以下三步与 lib/main.dart 的 _initializeOnlineFoundation 同源，只是不阻塞首帧。
  BackgroundImagePreparer.instance.activate();
  SingleInstanceCookieJar(
      '${App.dataPath}${Platform.pathSeparator}cookies.db');
  unawaited(_activateOnlineFoundation());
  unawaited(initializeCoverLifecycle().catchError((Object error, StackTrace stack) {
    _logFailure('initializeCoverLifecycle', error, stack);
  }));
  unawaited(restoreCoverLifecycle());

  AppStartupTrace.log('aiPreview.bootstrap.done');
}

/// `_initializeOnlineFoundation` 里与 AI 相关的那部分（不含探索页绑定、JM
/// 预热、签到等纯网络预热）。
Future<void> _activateOnlineFoundation() async {
  try {
    await ComicSource.init();
  } catch (error, stack) {
    _logFailure('ComicSource.init', error, stack);
  }
  try {
    await loadTagTranslations();
    await UntranslatedTagCoordinator.instance.flushPending();
  } catch (error, stack) {
    // 翻译资源缺失不应挡住预览。
    _logFailure('loadTagTranslations', error, stack);
  }
}

void _logFailure(String stage, Object error, StackTrace stack) {
  debugPrint('[ai-preview] $stage failed: $error\n$stack');
}

// ───────────────────────────── 主题（照 lib/main.dart）────────────────────────────

const List<Color> _seedColors = <Color>[
  Colors.blue,
  Colors.red,
  Colors.pink,
  Colors.purple,
  Colors.indigo,
  Colors.blue,
  Colors.cyan,
  Colors.teal,
  Colors.green,
  Colors.lime,
  Colors.yellow,
  Colors.amber,
  Colors.orange,
];

Color _seedColor() {
  final index = int.tryParse(appdata.settings[27]) ?? 0;
  if (index <= 0 || index >= _seedColors.length) {
    return Colors.blue;
  }
  return _seedColors[index];
}

ThemeMode _themeMode() {
  switch (appdata.settings[32]) {
    case '1':
      return ThemeMode.light;
    case '2':
      return ThemeMode.dark;
    default:
      return ThemeMode.system;
  }
}

ThemeData _buildTheme(Brightness brightness) {
  final scheme =
      ColorScheme.fromSeed(seedColor: _seedColor(), brightness: brightness);
  // 与 lib/main.dart 的 `_getPureBlack` 同口径：暗色 + 纯黑开关时压掉表面色。
  final pureBlack =
      brightness == Brightness.dark && appdata.settings[84] == '1';
  return ThemeData(
    colorScheme: pureBlack
        ? scheme.copyWith(
            surface: Colors.black,
            surfaceContainerHighest: const Color(0xFF121212),
          )
        : scheme,
    scaffoldBackgroundColor: pureBlack ? Colors.black : null,
    useMaterial3: true,
  );
}

// ───────────────────────────── 预览壳 ─────────────────────────────

/// 顶部页签顺序 = [_pageBuilders] 的顺序。
const List<String> _tabLabels = <String>[
  'AI 助手',
  '下载队列',
  '结果清单',
  '工具插件',
  '工具调试',
];

/// 结果清单的预览数据：只借 4 条把格子、标题、作者、标签、来源角标铺满，
/// 封面地址留空 → `AiResultCover` 走本地未命中路径，显示统一占位图标，
/// 不发任何网络请求。
final List<AiResultItem> _previewResultItems = <AiResultItem>[
  const AiResultItem(
    id: 'preview-1001',
    title: '示例 · 夏日回忆 1',
    author: '预览作者 A',
    coverUrl: '',
    source: aiSourcePicacg,
    tags: <String>['原创', '全彩', '短篇'],
    availability: <String, dynamic>{'remoteDownloaded': false},
  ),
  const AiResultItem(
    id: 'preview-1002',
    title: '示例 · 冬日手记 2',
    author: '预览作者 B',
    coverUrl: '',
    source: aiSourceJm,
    tags: <String>['同人', '黑白'],
    availability: <String, dynamic>{'remoteDownloaded': true},
  ),
  const AiResultItem(
    id: 'preview-1003',
    title: '示例 · 插画合集 3',
    author: '预览作者 C',
    coverUrl: '',
    source: aiSourcePixiv,
    tags: <String>['插画', '画集'],
    availability: <String, dynamic>{'remoteDownloaded': false},
  ),
  const AiResultItem(
    id: 'preview-1004',
    title: '示例 · 短篇选集 4',
    author: '预览作者 D',
    coverUrl: '',
    source: aiSourceEhentai,
    tags: <String>['短篇', '翻译'],
    availability: <String, dynamic>{'remoteDownloaded': false},
  ),
];

class AiPagesPreviewApp extends StatelessWidget {
  const AiPagesPreviewApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PicaKeep · AI 页预览',
      debugShowCheckedModeBanner: false,
      // 复用应用根的 navigatorKey：页面里 `App.globalTo` / `App.globalContext`
      // 这类全局跳转在预览里同样可用。
      navigatorKey: App.navigatorKey,
      locale: App.locale,
      supportedLocales: const <Locale>[
        Locale('zh', 'CN'),
        Locale('zh', 'TW'),
        Locale('en', 'US'),
      ],
      localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: _buildTheme(Brightness.light),
      darkTheme: _buildTheme(Brightness.dark),
      themeMode: _themeMode(),
      home: const AiPagesPreviewShell(),
    );
  }
}

/// 预览外壳：顶部一条页签 + `IndexedStack` 内容区。
///
/// 用 `IndexedStack` 而不是每次重建当前页：切回来时聊天草稿、列表滚动位置、
/// 多选状态都还在，和真实应用里切 tab 的体感一致。
class AiPagesPreviewShell extends StatefulWidget {
  const AiPagesPreviewShell({super.key});

  @override
  State<AiPagesPreviewShell> createState() => _AiPagesPreviewShellState();
}

class _AiPagesPreviewShellState extends State<AiPagesPreviewShell> {
  int _index = 0;

  late final List<Widget> _pages = <Widget>[
    const AiPage(),
    const AiDownloadListPage(),
    AiItemListPage(title: '工具结果', items: _previewResultItems),
    const AiToolPluginsPage(),
    const AiToolDebugPage(),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: <Widget>[
          _PreviewTabBar(
            labels: _tabLabels,
            selectedIndex: _index,
            onSelected: (index) => setState(() => _index = index),
          ),
          Expanded(
            child: IndexedStack(index: _index, children: _pages),
          ),
        ],
      ),
    );
  }
}

/// 设计台顶部的页签条。高 44：足够点到，又不至于把 390×844 的画幅吃掉太多
/// 高度；每个页签独立命中区，方便设计台的点击注入点选。
class _PreviewTabBar extends StatelessWidget {
  const _PreviewTabBar({
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      child: SizedBox(
        height: 44,
        child: Row(
          children: <Widget>[
            for (var index = 0; index < labels.length; index++)
              Expanded(
                child: InkWell(
                  onTap: () => onSelected(index),
                  child: Container(
                    height: 36,
                    margin:
                        const EdgeInsets.symmetric(horizontal: 3, vertical: 4),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: index == selectedIndex
                          ? scheme.primaryContainer
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      labels[index],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: index == selectedIndex
                            ? scheme.onPrimaryContainer
                            : scheme.onSurfaceVariant,
                        fontWeight: index == selectedIndex
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
