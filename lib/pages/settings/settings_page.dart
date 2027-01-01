import 'comic_sources_settings.dart';
import 'package:picakeep/pages/share_plaza/plaza_settings.dart';
import 'favorite_query_display_setting.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/jm_recombine_schedule.dart';
import 'package:picakeep/foundation/image_loader/jm_image_recombine.dart';
import 'package:picakeep/foundation/image_pipeline/jm_recombine_schedule_policy.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
// 40 号计划 §6.4：R18 内置源开关行与来源可见性谓词（`explore_settings.dart`
// 是 part 文件，import 只能落在本库根）。
import 'package:picakeep/components/consent_gate.dart';
// 71 号：下载目录选择引导页复用「整页分步引导」通用壳（part 文件共用）。
import 'package:picakeep/components/guide_page_scaffold.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/components/operation_feedback.dart';
// 066：`PkProgressBar` 原由本库 import 供 part 文件共用；077 起 M1/M2/M4 的
// 进行态统一到 `MigrationProgressView`（它在自己的文件里 import
// `progress_bar.dart`），本库与 part 文件均无直接引用，故移除该 import。
// 077：迁移任务面板 / 统一进度视图与对话框（part 文件共用）。
import 'package:picakeep/components/migration_progress_dialog.dart';
import 'package:picakeep/components/migration_progress_view.dart';
import 'package:picakeep/components/migration_task_panel.dart';
import 'package:picakeep/foundation/migration_task.dart';
// 079 P1-4：迁移进度视图的"通知已关闭"提示（part 文件共用）。
import 'package:picakeep/tools/migration_notification_controller.dart';
import 'package:picakeep/foundation/ai/ai_tool_plugin_store.dart';
import 'package:picakeep/pages/illust_folder_selector.dart';
import 'dart:async';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/tools/translations.dart';
import 'package:picakeep/components/select.dart' hide AnimatedContainer;
import 'package:picakeep/components/animated_segmented_control.dart';
import 'package:picakeep/components/scrollable.dart';
import 'package:picakeep/components/reader_large_image_policy_setting.dart';
import 'package:picakeep/components/reader_background_setting.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/onboarding_settings.dart';
import 'package:picakeep/pages/onboarding/onboarding_page.dart';
import 'package:picakeep/foundation/app_update.dart';
import 'package:picakeep/foundation/app_update_service.dart';
import 'package:picakeep/foundation/changelog_service.dart';
import 'package:picakeep/pages/settings/about_update_section.dart';
import 'package:picakeep/pages/settings/changelog_page.dart';
// 70 号：venera 导入指引页（8 步通用引导）。`app_settings.dart` 等设置子页是
// part 文件、不能自带 import，入口所需的 `ImportGuidePage` 只能落在本库根。
import 'package:picakeep/pages/settings/import_guide_page.dart';
import 'package:picakeep/foundation/appearance_settings.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_spec.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/illust_card_info_config.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
// 080 P2-2：「允许系统相册索引下载内容」开关（part 文件共用）。
import 'package:picakeep/foundation/download_media_visibility.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:picakeep/foundation/download_export/download_export_models.dart';
import 'package:picakeep/foundation/download_export/download_export_preferences.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
// 57 计划 D：操作队列通知 4 个扩展槽（227..230）的索引常量与合法值域，
// 供本库根与 part 子页 `operation_queue_notification_settings_page.dart` 共用。
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/pages/favorites/favorite_group_bridge.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/cover_startup.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_bookmark_feedback_settings.dart';
import 'package:picakeep/foundation/pixiv_detail_feed_settings.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/foundation/pixiv_download_root.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/foundation/ui_mode.dart';
import 'package:picakeep/pages/app_capabilities_page.dart';
import 'package:picakeep/pages/auth_page.dart';
import 'package:picakeep/pages/local_library_page.dart';
import 'package:picakeep/pages/settings/untranslated_tags_page.dart';
import 'package:picakeep/pages/settings/settings_common_widgets.dart';
import 'package:picakeep/server/local_server_runtime.dart';
import 'package:picakeep/tools/app_icon_channel.dart';
import 'package:picakeep/tools/block_screenshot.dart';
import 'package:picakeep/tools/night_mode_channel.dart';
import 'package:share_plus/share_plus.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_js_sources.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/foundation/ai/model_list_client.dart';
import 'package:picakeep/pages/ai/ai_page.dart';
import 'package:picakeep/pages/ai/ai_tool_plugins_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

part 'app_settings.dart';
part 'log_settings.dart';
part 'internal_directory_browser.dart';
part 'app_capabilities_settings.dart';
part 'explore_settings.dart';
part 'comic_card_display_settings.dart';
part 'reading_settings.dart';
part 'local_favorite_settings.dart';
part 'download_settings.dart';
part 'illust_card_info_settings.dart';
part 'waterfall_tag_settings.dart';
part 'cover_motion_settings_page.dart';
part 'network_settings.dart';
part 'ai_settings_page.dart';
// 71 号：「下载目录选择引导」页。与设置页共用同一条 `_activateDownloadRoot`
// 链路，做成 part 是为了直接复用库内的浏览/写入实现（不跨库循环 import）。
part 'download_directory_guide_page.dart';
// 57 计划 D2：「设置 → 外观 → 操作队列通知」子页。
part 'operation_queue_notification_settings_page.dart';

void refreshLocalDataCaches() {
  // Managers are reinitialized in place so mounted widgets never observe
  // closed database handles during a mode switch.
}

const double _settingsWideLayoutBreakpoint = 900;

typedef PackageInfoLoader = Future<PackageInfo> Function();
typedef AboutUrlLauncher = Future<bool> Function(Uri uri, LaunchMode mode);

String formatAboutVersionText({
  required String version,
  required String buildNumber,
}) {
  final normalizedVersion = version.trim();
  if (normalizedVersion.isEmpty) {
    return '版本未知';
  }

  final normalizedBuildNumber = buildNumber.trim();
  final versionText = 'V$normalizedVersion';
  if (normalizedBuildNumber.isEmpty || normalizedBuildNumber == '0') {
    return versionText;
  }
  return '$versionText ($normalizedBuildNumber)';
}

Widget _buildSettingColorDot(Color color) {
  return Container(
    width: 16,
    height: 16,
    decoration: BoxDecoration(
      color: color,
      shape: BoxShape.circle,
    ),
  );
}

/// 颜色圆点预览。`black` 在深色模式下显示为白点（与卡片上的实际取值一致）。
Widget cardDisplayIdColorDot(BuildContext context, String colorKey) {
  return _buildSettingColorDot(resolveComicTileIdColor(context, colorKey));
}

Color _themeColorForValue(String value) {
  return switch (value) {
    '1' => Colors.red,
    '2' => Colors.pink,
    '3' => Colors.purple,
    '4' => Colors.indigo,
    '5' => Colors.blue,
    '6' => Colors.cyan,
    '7' => Colors.teal,
    '8' => Colors.green,
    '9' => Colors.lime,
    '10' => Colors.yellow,
    '11' => Colors.amber,
    '12' => Colors.orange,
    _ => Colors.grey,
  };
}

class SettingsPage extends StatefulWidget {
  static void open([int initialPage = -1]) {
    App.globalTo(() => SettingsPage(initialPage: initialPage));
  }

  const SettingsPage({
    this.initialPage = -1,
    this.packageInfoLoader,
    this.aboutUrlLauncher,
    this.updateLoader,
    this.changelogLoader,
    super.key,
  });

  final int initialPage;
  final PackageInfoLoader? packageInfoLoader;
  final AboutUrlLauncher? aboutUrlLauncher;
  final AppUpdateLoader? updateLoader;

  /// 「更新日志」页的数据 loader（测试注入）；为空时由页面自行读取
  /// 内置 asset（[ChangelogService]，**离线，不联网**）。
  final ChangelogLoader? changelogLoader;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  int currentPage = -1;

  ColorScheme get colors => Theme.of(context).colorScheme;

  bool get enableTwoViews =>
      !UiMode.m1(context) &&
      MediaQuery.of(context).size.width >= _settingsWideLayoutBreakpoint;

  final categories = <String>[
    "浏览",
    "阅读",
    "外观",
    "本地收藏",
    "APP",
    "网络",
    "AI",
    "漫画源",
    "下载",
    "APP能力",
    "关于",
    "广场",
  ];

  // initialPage 是既有深链的稳定编号（例如迁移通知固定打开 8 下载）。
  // 只调整显示顺序，保留已有页编号。
  static const _categoryOrder = [0, 1, 2, 3, 4, 5, 11, 6, 7, 8, 9, 10];

  final icons = <IconData>[
    Icons.explore,
    Icons.book,
    Icons.color_lens,
    Icons.collections_bookmark_rounded,
    Icons.apps,
    Icons.wifi,
    Icons.smart_toy_outlined,
    Icons.source_outlined,
    Icons.download_outlined,
    Icons.cloud_sync_outlined,
    Icons.info,
    Icons.public,
  ];

  double offset = 0;
  bool _isDraggingPage = false;
  int _pageTransitionToken = 0;
  LocalHistoryEntry? _subPageHistoryEntry;
  bool _isRemovingSubPageHistoryEntry = false;

  late final HorizontalDragGestureRecognizer gestureRecognizer;
  late final Future<PackageInfo> _packageInfoFuture;

  static final Uri _projectUrl =
      Uri.parse('https://github.com/cliallo-shiki/PicaKeep');
  static final Uri _issuesUrl =
      Uri.parse('https://github.com/cliallo-shiki/PicaKeep/issues');

  void _openPage(int id) {
    if (enableTwoViews) {
      _removeSubPageHistoryEntry();
      setState(() {
        currentPage = id;
        offset = 0;
        _isDraggingPage = false;
      });
      return;
    }
    final width = MediaQuery.of(context).size.width;
    final transitionToken = ++_pageTransitionToken;
    setState(() {
      currentPage = id;
      offset = width;
      _isDraggingPage = false;
    });
    _ensureSubPageHistoryEntry();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || transitionToken != _pageTransitionToken) {
        return;
      }
      setState(() {
        offset = 0;
      });
    });
  }

  void _closePage({bool animate = true, bool removeHistoryEntry = true}) {
    if (currentPage == -1) {
      return;
    }
    if (removeHistoryEntry) {
      _removeSubPageHistoryEntry();
    }
    if (enableTwoViews || !animate) {
      setState(() {
        currentPage = -1;
        offset = 0;
        _isDraggingPage = false;
      });
      return;
    }
    final width = MediaQuery.of(context).size.width;
    final transitionToken = ++_pageTransitionToken;
    setState(() {
      offset = width;
      _isDraggingPage = false;
    });
    Future<void>.delayed(const Duration(milliseconds: 220), () {
      if (!mounted || transitionToken != _pageTransitionToken) {
        return;
      }
      setState(() {
        currentPage = -1;
        offset = 0;
      });
    });
  }

  void _ensureSubPageHistoryEntry() {
    if (enableTwoViews || currentPage == -1 || _subPageHistoryEntry != null) {
      return;
    }
    final route = ModalRoute.of(context);
    if (route == null) {
      return;
    }
    final entry = LocalHistoryEntry(onRemove: _handleSubPageHistoryRemoved);
    route.addLocalHistoryEntry(entry);
    _subPageHistoryEntry = entry;
  }

  void _removeSubPageHistoryEntry() {
    final entry = _subPageHistoryEntry;
    if (entry == null) {
      return;
    }
    _subPageHistoryEntry = null;
    _isRemovingSubPageHistoryEntry = true;
    entry.remove();
    _isRemovingSubPageHistoryEntry = false;
  }

  void _handleSubPageHistoryRemoved() {
    _subPageHistoryEntry = null;
    if (_isRemovingSubPageHistoryEntry ||
        !mounted ||
        enableTwoViews ||
        currentPage == -1) {
      return;
    }
    _closePage(removeHistoryEntry: false);
  }

  @override
  void initState() {
    super.initState();
    currentPage = widget.initialPage;
    _packageInfoFuture = Future<PackageInfo>.sync(
      () => widget.packageInfoLoader?.call() ?? PackageInfo.fromPlatform(),
    );
    gestureRecognizer = HorizontalDragGestureRecognizer(debugOwner: this)
      ..onUpdate = (details) {
        final width = MediaQuery.of(context).size.width;
        setState(() {
          _isDraggingPage = true;
          offset = (offset + details.delta.dx).clamp(0.0, width);
        });
      }
      ..onEnd = (details) {
        final width = MediaQuery.of(context).size.width;
        final shouldClose =
            details.velocity.pixelsPerSecond.dx >= 0 || offset > width / 2;
        if (shouldClose) {
          _closePage();
          return;
        }
        setState(() {
          offset = 0;
          _isDraggingPage = false;
        });
      }
      ..onCancel = () {
        if (offset == 0) {
          return;
        }
        setState(() {
          offset = 0;
          _isDraggingPage = false;
        });
      };
  }

  @override
  dispose() {
    _removeSubPageHistoryEntry();
    gestureRecognizer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      if (currentPage != -1 && !enableTwoViews) {
        _ensureSubPageHistoryEntry();
      } else {
        _removeSubPageHistoryEntry();
      }
    });
    return Material(
      child: buildBody(),
    );
  }

  Widget buildBody() {
    if (enableTwoViews) {
      return Row(
        children: [
          SizedBox(
            width: 320,
            height: double.infinity,
            child: buildLeft(),
          ),
          Container(
            width: 0.6,
            height: double.infinity,
            color: context.colorScheme.outlineVariant,
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                return buildRight(constraints.maxWidth);
              },
            ),
          )
        ],
      );
    } else {
      return LayoutBuilder(
        builder: (context, constraints) {
          final pageWidth = constraints.maxWidth;
          final pageHeight = constraints.maxHeight;
          return Stack(
            children: [
              Positioned.fill(child: buildLeft()),
              if (currentPage != -1)
                AnimatedPositioned(
                  duration: _isDraggingPage
                      ? Duration.zero
                      : const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  left: offset,
                  width: pageWidth,
                  height: pageHeight,
                  child: Listener(
                    onPointerDown: handlePointerDown,
                    child: buildRight(pageWidth),
                  ),
                ),
            ],
          );
        },
      );
    }
  }

  void handlePointerDown(PointerDownEvent event) {
    if (currentPage != -1 && event.position.dx < 20) {
      gestureRecognizer.addPointer(event);
    }
  }

  Widget buildLeft() {
    return Material(
      child: Column(
        children: [
          SizedBox(
            height: MediaQuery.of(context).padding.top,
          ),
          SizedBox(
            height: 56,
            child: Row(children: [
              const SizedBox(width: 8),
              Tooltip(
                message: "Back",
                child: IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => App.back(context),
                ),
              ),
              const SizedBox(width: 24),
              Text(
                "设置".tl,
                style: Theme.of(context).textTheme.headlineSmall,
              )
            ]),
          ),
          const SizedBox(height: 4),
          Expanded(child: buildCategories())
        ],
      ),
    );
  }

  Widget buildCategories() {
    Widget buildItem(String name, int id) {
      final bool selected = id == currentPage;

      Widget content = AnimatedContainer(
        key: ValueKey(id),
        duration: const Duration(milliseconds: 300),
        width: double.infinity,
        height: 48,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
        decoration: BoxDecoration(
            color: selected ? colors.primaryContainer : null,
            borderRadius: BorderRadius.circular(16)),
        child: Row(children: [
          Icon(icons[id]),
          const SizedBox(width: 16),
          Text(name, style: Theme.of(context).textTheme.titleMedium),
          const Spacer(),
          if (selected) const Icon(Icons.arrow_right)
        ]),
      );

      return Padding(
        padding: enableTwoViews
            ? const EdgeInsets.fromLTRB(16, 0, 16, 0)
            : EdgeInsets.zero,
        child: InkWell(
          onTap: () => _openPage(id),
          borderRadius: BorderRadius.circular(16),
          child: content,
        ).paddingVertical(4),
      );
    }

    return SmoothScrollProvider(
      builder: (context, controller, physics) => ListView.builder(
        controller: controller,
        physics: physics,
        padding: EdgeInsets.zero,
        cacheExtent: 320,
        itemCount: _categoryOrder.length,
        itemBuilder: (context, index) {
          final id = _categoryOrder[index];
          return buildItem(categories[id].tl, id);
        },
      ),
    );
  }

  Widget buildRight(double availableWidth) {
    Widget buildContent(double width) {
      return switch (currentPage) {
        -1 => const SizedBox(),
        0 => buildExploreSettings(width, context),
        1 => ReadingSettings(width: width),
        2 => buildAppearanceSettings(width),
        3 => LocalFavoritesSettings(width: width),
        4 => buildAppSettings(width, context),
        5 => buildNetworkSettings(width, context),
        6 => AiSettingsPage(width: width),
        7 => const ComicSourcesSettings(),
        8 => _buildDownloadSettings(width),
        9 => buildAppCapabilitiesSettings(width, context),
        10 => buildAbout(width),
        11 => const PlazaSettingsPage(),
        _ => throw UnimplementedError()
      };
    }

    if (currentPage != -1) {
      return Material(
        child: SmoothCustomScrollView(
          cacheExtent: 640,
          slivers: [
            SliverAppBar(
                title: Text(categories[currentPage].tl),
                automaticallyImplyLeading: false,
                scrolledUnderElevation: enableTwoViews ? 0 : null,
                leading: enableTwoViews
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.arrow_back),
                        onPressed: () => _closePage(),
                      )),
            SliverToBoxAdapter(
              child: buildContent(availableWidth),
            )
          ],
        ),
      );
    }

    return buildContent(availableWidth);
  }

  Widget buildAppearanceSettings(double width) => buildTwoColumnLayout(
        width,
        [
          SelectSetting(
            leading: const Icon(Icons.color_lens),
            title: "主题选择".tl,
            settingsIndex: 27,
            initialValue: (int.tryParse(appdata.settings[27]) ?? 0).toString(),
            values: const [
              "0",
              "1",
              "2",
              "3",
              "4",
              "5",
              "6",
              "7",
              "8",
              "9",
              "10",
              "11",
              "12"
            ],
            titles: const [
              "dynamic",
              "red",
              "pink",
              "purple",
              "indigo",
              "blue",
              "cyan",
              "teal",
              "green",
              "lime",
              "yellow",
              "amber",
              "orange"
            ],
            controlWidth: 136,
            leadingBuilder: (value) => _buildSettingColorDot(
              value == '0'
                  ? Theme.of(context).colorScheme.primary
                  : _themeColorForValue(value),
            ),
            tailing: const Icon(Icons.arrow_drop_down),
            onChanged: (value) {
              App.updater?.call();
            },
          ),
          if (App.isAndroid) _AppIconSetting(),
          SelectSetting(
            leading: const Icon(Icons.format_size),
            title: "字号".tl,
            settingsIndex: appTextScaleSettingIndex,
            values: const ["0", "1", "2", "3", "4"],
            titles: ["跟随系统".tl, "小".tl, "标准".tl, "大".tl, "特大".tl],
            controlWidth: 120,
            tailing: const Icon(Icons.arrow_drop_down),
            onChanged: (value) {
              App.updater?.call();
            },
          ),
          SelectSetting(
            leading: const Icon(Icons.dark_mode),
            title: "深色模式".tl,
            settingsIndex: 32,
            values: const ["0", "1", "2"],
            titles: ["跟随系统".tl, "禁用".tl, "启用".tl],
            controlWidth: 108,
            centerTextWhenPlain: true,
            onChanged: (value) {
              // Push the new preference to UiModeManager so the next cold-start
              // splash (drawn by system_server) follows the in-app setting.
              unawaited(NightModeChannel.instance.setMode(value));
              setState(() {});
              App.updater?.call();
            },
          ),
          if (appdata.settings[32] == "0" || appdata.settings[32] == "2")
            ListTile(
              leading: const Icon(Icons.remove_red_eye),
              title: Text("纯黑色模式".tl),
              trailing: Switch(
                value: appdata.settings[84] == "1",
                onChanged: (value) {
                  setState(() {
                    appdata.settings[84] = value ? "1" : "0";
                  });
                  appdata.updateSettings();
                  App.updater?.call();
                },
              ),
            ),
          if (App.isAndroid)
            ListTile(
              leading: const Icon(Icons.smart_screen_outlined),
              title: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text("高刷新率模式".tl),
                  const SizedBox(width: 4),
                  InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () {
                      showDialog<void>(
                        context: context,
                        builder: (dialogContext) => AlertDialog(
                          title: Text("高刷新率模式".tl),
                          content: Text(
                            "尝试强制设置高刷新率，可能不起作用".tl,
                          ),
                          actions: [
                            TextButton(
                              onPressed: () =>
                                  Navigator.of(dialogContext).pop(),
                              child: Text("确定".tl),
                            ),
                          ],
                        ),
                      );
                    },
                    child: const Icon(Icons.info_outline, size: 18),
                  ),
                ],
              ),
              trailing: Switch(
                value: appdata.settings[38] == "1",
                onChanged: (value) async {
                  setState(() {
                    appdata.settings[38] = value ? "1" : "0";
                  });
                  await appdata.updateSettings();
                  await App.applyDisplayModePreference();
                },
              ),
            ),
          // 57 计划 D1：操作队列通知的 4 个可配置项收进独立子页。它只影响
          // 悬浮胶囊（53 号）的显示，属于显示类设置，所以入口放在「外观」页
          // 末尾；不能和深色/高刷新率混在同一组（那两个是整页外观）。
          SettingsTitle('通知'.tl),
          NewPageSetting(
            title: '操作队列通知'.tl,
            page: const OperationQueueNotificationSettingsPage(),
          ),
          Padding(
            padding:
                EdgeInsets.only(bottom: MediaQuery.of(context).padding.bottom),
          ),
        ],
      );

  Widget _buildAboutVersion() {
    return FutureBuilder<PackageInfo>(
      future: _packageInfoFuture,
      builder: (context, snapshot) {
        // Each state uses the same text style and a single line, so the header
        // reserves space while the platform channel is still resolving.
        final versionText = snapshot.hasData
            ? formatAboutVersionText(
                version: snapshot.data!.version,
                buildNumber: snapshot.data!.buildNumber,
              )
            : snapshot.hasError
                ? '版本未知'
                : '版本读取中';
        return Center(
          child: Semantics(
            liveRegion: true,
            child: Text(
              versionText,
              key: const ValueKey('about-version'),
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
        );
      },
    );
  }

  Future<void> _openAboutUrl(Uri url, String failureMessage) async {
    var launched = false;
    try {
      launched = await (widget.aboutUrlLauncher?.call(
            url,
            LaunchMode.externalApplication,
          ) ??
          launchUrl(url, mode: LaunchMode.externalApplication));
    } catch (_) {
      launched = false;
    }
    if (!mounted || launched) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(failureMessage.tl)),
    );
  }

  /// 「重新进入引导」：清完成标记 → 落盘成功 → 整栈重置进引导页。
  ///
  /// * **为什么用 `commitOnboardingSettings` 而不是先改 live 再 `updateSettings`**：
  ///   前者在协调器队列内与磁盘权威合并、只写本次槽，成功才发布 live；失败时
  ///   磁盘与 live 都不会留下「标记已被清掉」的脏状态（用户下次启动仍在主页）。
  /// * **为什么落盘失败要留在关于页**：清标记没成功却仍然进引导，用户走完一次
  ///   后标记仍是旧值，重看等于无效——必须先确认落盘再导航。
  /// * **为什么 `App.offAll` 而不是 push**：引导完成后要回主页，不能回到
  ///   「设置 → 关于」的旧栈；`offAll` 清栈后由引导页的完成动作决定落点。
  Future<void> _restartOnboarding() async {
    try {
      await commitOnboardingSettings(<int, String>{
        kOnboardingCompletedSettingIndex: '0',
      });
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('无法重新进入引导：$error')),
      );
      return;
    }
    if (!mounted) return;
    App.offAll(() => const OnboardingPage());
  }

  Widget buildAbout(double width) => buildTwoColumnLayout(
        width,
        [
          const SizedBox(height: 32),
          Center(
            child: Image.asset(
              'assets/app_icon.png',
              width: 96,
              height: 96,
              semanticLabel: 'PicaKeep 应用图标',
            ),
          ),
          const SizedBox(height: 16),
          const Center(
            child: Text(
              'PicaKeep',
              style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
            ),
          ),
          const SizedBox(height: 4),
          _buildAboutVersion(),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Text(
                  '把喜欢的漫画好好留在身边。\n专注本地收藏、整理与阅读，也支持多源下载和局域网跨设备浏览。',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            ),
          ),
          AboutUpdateSection(
            packageInfo: _packageInfoFuture,
            loadLatest: widget.updateLoader ?? loadLatestAppUpdate,
            urlLauncher: widget.aboutUrlLauncher,
          ),
          // 更新日志：单独一页按版本分节展示各 GitHub Release 的正文。
          // 与「检查更新」并列放在更新区块之后、项目地址之前（调研 §2 定位）。
          // 页面自身只在打开时请求一次并带缓存降级，这里不做任何预取。
          ListTile(
            minTileHeight: 48,
            key: const ValueKey('about-changelog'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 24),
            leading: const Icon(Icons.history),
            title: Text('更新日志'.tl),
            trailing: const Icon(Icons.chevron_right),
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => ChangelogPage(loader: widget.changelogLoader),
                ),
              );
            },
          ),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 24),
            leading: const Icon(Icons.link),
            title: Text('项目地址'.tl),
            trailing: const Icon(Icons.open_in_new),
            onTap: () => _openAboutUrl(_projectUrl, '无法打开项目地址'),
          ),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 24),
            leading: const Icon(Icons.bug_report_outlined),
            title: Text('问题反馈 (GitHub)'.tl),
            trailing: const Icon(Icons.open_in_new),
            onTap: () => _openAboutUrl(_issuesUrl, '无法打开问题反馈页面'),
          ),
          // 「重新进入引导」（调研 01 §4.2 / 决策 A4）：入口只放关于页。
          // 动作 = 清标记 → 落盘成功 → 整栈重置进引导页；不在当前页内直接
          // 切换，避免导航栈混乱（清标记失败时留在关于页并提示）。
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 24),
            leading: const Icon(Icons.restart_alt),
            title: Text('重新查看引导'.tl),
            trailing: const Icon(Icons.chevron_right),
            onTap: _restartOnboarding,
          ),
          Padding(
            padding:
                EdgeInsets.only(bottom: MediaQuery.of(context).padding.bottom),
          ),
        ],
      );

  void handlePopInvoked(bool didPop) {
    if (didPop) {
      return;
    }
    if (currentPage != -1) {
      _closePage();
    }
  }
}

class SwitchSetting extends StatefulWidget {
  const SwitchSetting({
    super.key,
    this.leading,
    required this.title,
    this.subTitle,
    required this.settingsIndex,
    this.onChanged,
  });

  final Widget? leading;
  final String title;
  final String? subTitle;
  final int settingsIndex;
  final ValueChanged<bool>? onChanged;

  @override
  State<SwitchSetting> createState() => _SwitchSettingState();
}

class _SwitchSettingState extends State<SwitchSetting> {
  @override
  Widget build(BuildContext context) {
    return buildResponsiveSettingTile(
      leading: widget.leading,
      title: Text(widget.title),
      subtitle: widget.subTitle != null ? Text(widget.subTitle!) : null,
      trailingWidth: 60,
      trailing: Switch(
        value: appdata.settings[widget.settingsIndex] == '1',
        onChanged: (value) {
          setState(() {
            appdata.settings[widget.settingsIndex] = value ? '1' : '0';
          });
          appdata.updateSettings();
          widget.onChanged?.call(value);
        },
      ),
    );
  }
}

class SelectSetting extends StatefulWidget {
  const SelectSetting({
    super.key,
    this.leading,
    required this.title,
    this.subTitle,
    required this.settingsIndex,
    required this.values,
    required this.titles,
    this.controlWidth = 140,
    this.initialValue,
    this.leadingBuilder,
    this.tailing,
    this.centerTextWhenPlain = false,
    this.onChanged,
  });

  final Widget? leading;
  final String title;

  /// 可选的说明行（与 [SwitchSetting.subTitle] 同款）。
  ///
  /// 用在"选项含义无法自解释"的设置上，例如探索页缓存策略要说明三档各自的
  /// 行为边界与当前实现范围。不传时布局与改动前逐字节一致。
  final String? subTitle;

  final int settingsIndex;
  final List<String> values;
  final List<String> titles;
  final double controlWidth;
  final String? initialValue;
  final Widget Function(String value)? leadingBuilder;
  final Widget? tailing;
  final bool centerTextWhenPlain;
  final void Function(String value)? onChanged;

  @override
  State<SelectSetting> createState() => _SelectSettingState();
}

class _SelectSettingState extends State<SelectSetting> {
  @override
  Widget build(BuildContext context) {
    return buildResponsiveSettingTile(
      leading: widget.leading,
      title: Text(widget.title),
      subtitle: widget.subTitle != null ? Text(widget.subTitle!) : null,
      trailingWidth: widget.controlWidth,
      trailing: Select(
        width: widget.controlWidth,
        initialValue:
            widget.initialValue ?? appdata.settings[widget.settingsIndex],
        values: widget.values,
        titles: widget.titles,
        leadingBuilder: widget.leadingBuilder,
        tailing: widget.tailing,
        centerTextWhenPlain: widget.centerTextWhenPlain,
        onChanged: (value) {
          setState(() {
            appdata.settings[widget.settingsIndex] = value;
            appdata.updateSettings();
          });
          widget.onChanged?.call(value);
        },
      ),
    );
  }
}

class _AppIconSetting extends StatefulWidget {
  @override
  State<_AppIconSetting> createState() => _AppIconSettingState();
}

class _AppIconSettingState extends State<_AppIconSetting> {
  static const Map<String, Color> _iconColors = {
    'blue': Colors.blue,
    'coral': Color(0xFFFF7F7F),
    'red': Colors.red,
    'pink': Colors.pink,
    'purple': Colors.purple,
    'indigo': Colors.indigo,
    'cyan': Colors.cyan,
    'teal': Colors.teal,
    'green': Colors.green,
    'lime': Colors.lime,
    'yellow': Colors.yellow,
    'amber': Colors.amber,
    'orange': Colors.orange,
  };

  List<AppIconInfo> _icons = const [];
  String? _currentId;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final results = await Future.wait<dynamic>([
      AppIconChannel.instance.list(),
      AppIconChannel.instance.current(),
    ]);
    if (!mounted) {
      return;
    }
    setState(() {
      _icons = results[0] as List<AppIconInfo>;
      _currentId = results[1] as String?;
      _loading = false;
    });
  }

  Future<void> _selectIcon(String id) async {
    await AppIconChannel.instance.set(id);
    if (!mounted) {
      return;
    }
    setState(() {
      _currentId = id;
    });
  }

  AppIconInfo? get _currentIcon {
    for (final icon in _icons) {
      if (icon.id == _currentId) {
        return icon;
      }
    }
    return _icons.isNotEmpty ? _icons.first : null;
  }

  Widget _buildColorDot(String id) {
    final color = _iconColors[id] ?? Theme.of(context).colorScheme.outline;
    return _buildSettingColorDot(color);
  }

  @override
  Widget build(BuildContext context) {
    final currentIcon = _currentIcon;
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.apps),
      title: Text("应用图标".tl),
      trailingWidth: 136,
      trailing: _loading
          ? const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2.4),
            )
          : Select(
              width: 136,
              enabled: _icons.isNotEmpty,
              initialValue: currentIcon?.id ?? '',
              values: [for (final icon in _icons) icon.id],
              titles: [for (final icon in _icons) icon.label],
              leadingBuilder: _buildColorDot,
              tailing: const Icon(Icons.arrow_drop_down),
              onChanged: _selectIcon,
            ),
    );
  }
}

class NewPageSetting extends StatelessWidget {
  const NewPageSetting({
    super.key,
    required this.title,
    required this.page,
  });

  final String title;
  final Widget page;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      title: Text(title),
      trailing: const Icon(Icons.arrow_right),
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => page),
        );
      },
    );
  }
}

class PopUpWidgetScaffold extends StatelessWidget {
  const PopUpWidgetScaffold({
    super.key,
    required this.title,
    required this.child,
  });

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () {
            if (Navigator.of(context).canPop()) {
              Navigator.of(context).pop();
            }
          },
        ),
      ),
      body: child,
    );
  }
}
