import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/components/animated_segmented_control.dart';
import 'package:picakeep/foundation/announcement_service.dart';
import 'package:picakeep/foundation/app_update.dart';
import 'package:picakeep/foundation/app_update_version.dart';
import 'package:picakeep/foundation/update_channel.dart';
import 'package:picakeep/pages/settings/app_update_download_dialog.dart';
import 'package:picakeep/tools/translations.dart';
import 'package:url_launcher/url_launcher.dart';

/// 关于页里所有「需要联网、离开关于页就该作废」的区块：
///
/// - **公告**：仓库根 `ANNOUNCEMENT.md`，加载失败/为空时整块隐藏；
/// - **检查更新**：GitHub Releases（手动触发）；
/// - **更新下载渠道**：正式 / 测试两档选择器（决定检查更新请求哪个端点）。
///
/// 与 [SettingsPage] 分开，是为了让离开关于页时连带丢弃这些区块的 pending UI
/// 状态；页面本身不预取任何网络内容。
class AboutUpdateSection extends StatefulWidget {
  const AboutUpdateSection({
    required this.packageInfo,
    required this.loadLatest,
    this.urlLauncher,
    this.announcementLoader,
    this.isAndroidPlatform,
    this.downloadTransport,
    super.key,
  });

  final Future<PackageInfo> packageInfo;
  final AppUpdateLoader loadLatest;
  final Future<bool> Function(Uri uri, LaunchMode mode)? urlLauncher;

  /// 公告区 loader（测试注入）；为空时用 [AnnouncementService.loadAnnouncement]。
  ///
  /// 公告只在这一层加载：进入关于页请求一次，失败/为空即隐藏，不报错。
  final AnnouncementLoader? announcementLoader;

  /// 平台判断（测试注入）；为空时用 `Platform.isAndroid`。
  ///
  /// Widget 测试跑在桌面上，`Platform.isAndroid` 恒为 false，所以「应用内直接
  /// 下载」必须在测试里显式注入才能覆盖。
  final bool? isAndroidPlatform;

  /// 下载桥 transport（测试注入，原样传给 [AppUpdateDownloadDialog]）。
  ///
  /// 真实运行时为空，由下载弹窗走 `shiki.picakeep/app_update_download` 通道。
  final UpdateDownloadTransport? downloadTransport;

  @override
  State<AboutUpdateSection> createState() => _AboutUpdateSectionState();
}

class _AboutUpdateSectionState extends State<AboutUpdateSection> {
  bool _checking = false;
  String _status = '从 GitHub Releases 获取最新版本';

  /// 已加载到的公告；为 null 时公告区整块不渲染（加载中也不占位）。
  AnnouncementLoadResult? _announcement;
  bool _announcementExpanded = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadAnnouncement());
  }

  /// 加载公告。失败/为空一律隐藏，不显示错误、不影响其它入口。
  Future<void> _loadAnnouncement() async {
    try {
      final loader =
          widget.announcementLoader ?? AnnouncementService().loadAnnouncement;
      final result = await loader();
      if (!mounted || result == null) return;
      setState(() {
        _announcement = result;
        _announcementExpanded = false;
      });
    } catch (_) {
      // 公告是附加信息，任何异常都只意味着「不显示」，不允许冒泡到界面。
    }
  }

  bool get _isAndroid => widget.isAndroidPlatform ?? Platform.isAndroid;

  /// 是否具备应用内直接下载的条件：Android + release 里挑到了 arm64-v8a APK。
  ///
  /// 其它平台（Windows/Linux/macOS）或 release 缺资产时不提供「直接下载」，
  /// 由弹窗里的「打开 Release 页面」用浏览器打开兜底（调研 §6-5 口径）。
  bool _supportsDirectDownload(AppUpdateRelease release) {
    final fileName = release.fileName;
    return _isAndroid &&
        fileName != null &&
        fileName.isNotEmpty &&
        release.downloadUrl != null;
  }

  Future<void> _check() async {
    if (_checking) return;
    setState(() {
      _checking = true;
      _status = '正在检查，请稍候…';
    });
    try {
      final installed = await _installedVersion();
      if (!mounted) return;
      final release = await widget.loadLatest().timeout(
            const Duration(seconds: 30),
            onTimeout: () => throw const AppUpdateException('检查更新超时，请检查网络后重试'),
          );
      if (!mounted) return;
      final comparison = release.version.compareTo(installed);
      setState(() {
        // The network operation is finished before opening a modal. Keeping an
        // indeterminate spinner underneath it wastes frames and hides completion.
        _checking = false;
        // 版本方向的口径（2026-11-28 用户拍板）：只有远端严格更高才算新版本；
        // 远端更低或相等都显示「当前已是最新版本」。为什么更低也算最新：
        // 发版前线上最新 release 必然落后于本地待发布版本（例如本地 1.10.0、
        // GitHub 仍停在 v1.9.24），这不是渠道故障，报「当前版本高于线上」只会
        // 让用户以为检查更新坏了；等正式 Release 上传后方向自然追平。
        // 相等时也不区分构建号：Release tag 形如 v1.10.0 不带 versionCode，
        // 与本地 1.10.0+17 的 compareTo 结果为 0，同样视为已是最新。
        _status = comparison > 0
            ? '发现新版本 ${_displayVersion(release.version)}'
            : '当前已是最新版本';
      });
      if (comparison > 0 && ModalRoute.of(context)?.isCurrent != false) {
        await _showNewVersion(release);
      }
    } on AppUpdateException catch (error) {
      if (mounted) setState(() => _status = error.message);
    } catch (_) {
      if (mounted) {
        setState(() => _status = '检查更新失败，请检查网络后重试');
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<AppUpdateVersion> _installedVersion() async {
    try {
      final info =
          await widget.packageInfo.timeout(const Duration(seconds: 10));
      return AppUpdateVersion.parse(info.version,
          buildNumber: info.buildNumber);
    } catch (_) {
      throw const AppUpdateException('无法读取当前版本，请重新打开关于页面后重试');
    }
  }

  String _displayVersion(AppUpdateVersion version) {
    final raw = version.version;
    return raw.startsWith('v') || raw.startsWith('V')
        ? 'V${raw.substring(1)}'
        : 'V$raw';
  }

  static const _buttonStyle = ButtonStyle(
    minimumSize: WidgetStatePropertyAll(Size(48, 48)),
  );

  Future<void> _openUrl(String url, String label) async {
    var opened = false;
    try {
      final uri = Uri.parse(url);
      opened = await (widget.urlLauncher?.call(
            uri,
            LaunchMode.externalApplication,
          ) ??
          launchUrl(uri, mode: LaunchMode.externalApplication));
    } catch (_) {
      // Do not include a raw platform or HTTP exception in the UI.
    }
    if (!mounted || opened) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('无法打开 $label，请稍后重试')),
    );
  }

  /// 打开 markdown 正文里的链接（公告与 release 更新说明共用）；只放行
  /// http/https。
  ///
  /// 两处正文都是外部内容（仓库里的文件 / GitHub release body），不允许
  /// `file:`、`javascript:` 或自定义 scheme 进入应用；打开失败也只给一次轻
  /// 提示，不暴露原始异常。
  Future<void> _openMarkdownLink(String? href) async {
    if (href == null || href.isEmpty) return;
    final uri = Uri.tryParse(href);
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) return;
    var opened = false;
    try {
      opened = await (widget.urlLauncher?.call(
            uri,
            LaunchMode.externalApplication,
          ) ??
          launchUrl(uri, mode: LaunchMode.externalApplication));
    } catch (_) {
      opened = false;
    }
    if (!mounted || opened) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('无法打开链接，请稍后重试'.tl)),
    );
  }

  /// 新版本弹窗：版本、来源、更新说明与下载入口。
  ///
  /// 下载路径的降级（调研 §5.1 / §6-5）：
  /// - Android 且 release 带名称含 `arm64-v8a` 的 APK → 弹窗给「直接下载」，
  ///   交给系统 DownloadManager 下载，下载完成后由用户在下载弹窗点「安装」
  ///   触发系统安装界面（不会自动安装）；
  /// - 非 Android 或资产缺失 → 不给「直接下载」，用「打开 Release 页面」
  ///   在浏览器里兜底；
  /// - release 连 html_url 都没有时不显示浏览器按钮，只保留「关闭」。
  Future<void> _showNewVersion(AppUpdateRelease release) async {
    final canDirectDownload = _supportsDirectDownload(release);
    final action = await showDialog<_NewVersionAction>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: const Text('发现新版本'),
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '${_displayVersion(release.version)}'
                '${release.version.buildNumber.isEmpty ? '' : ' (${release.version.buildNumber})'}',
                style: Theme.of(dialogContext).textTheme.titleLarge,
              ),
              const SizedBox(height: 8),
              Text('版本来源：${release.sourceName}'),
              const SizedBox(height: 16),
              // release body 是 markdown（标题、列表、链接）：原先直接丢给 Text
              // 会把 `##`/`-` 原样显示；这里用 MarkdownBody 渲染，与「更新日志」
              // 页保持一致的展示口径。为空时仍给明确占位文案。
              if (release.notes.isEmpty)
                const Text('该版本暂未提供更新说明。')
              else
                MarkdownBody(
                  data: release.notes,
                  styleSheet: _releaseNotesMarkdownStyleSheet(dialogContext),
                  softLineBreak: true,
                  onTapLink: (text, href, linkTitle) =>
                      unawaited(_openMarkdownLink(href)),
                ),
              const SizedBox(height: 24),
              Text(
                canDirectDownload
                    ? '可直接在应用内下载该版本，下载完成后点「安装」触发系统安装界面。'
                        .tl
                    : '可在浏览器中打开 Release 页面，查看该版本的完整说明与下载资产。',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            style: _buttonStyle,
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
          // 有直接下载时不再并排一个「打开 Release 页面」：下载弹窗自带
          // 「浏览器下载」兜底，少一个按钮在 2 倍字号下也不会把弹窗撑坏。
          if (canDirectDownload)
            FilledButton.icon(
              style: _buttonStyle,
              onPressed: () => Navigator.of(dialogContext)
                  .pop(_NewVersionAction.directDownload),
              icon: const Icon(Icons.download_outlined),
              label: Text('直接下载'.tl),
            )
          else if (release.releaseUrl != null)
            FilledButton.icon(
              style: _buttonStyle,
              onPressed: () =>
                  _openUrl(release.releaseUrl!.toString(), 'GitHub Release 页面'),
              icon: const Icon(Icons.open_in_new),
              label: const Text('打开 Release 页面'),
            ),
        ],
      ),
    );
    if (!mounted || action != _NewVersionAction.directDownload) return;
    // 先关掉新版本弹窗再开下载弹窗：两层 AlertDialog 叠着会让返回键语义混乱。
    await _showDownload(release);
  }

  /// 应用内下载：把 GitHub asset 组装成下载桥认识的 `{url, fileName, headers}`。
  ///
  /// headers 为空对象是刻意的：release 资产是公开下载地址，不需要认证头；
  /// 桥与下载弹窗的接口不改，只是换了数据源（B1 已拆除蓝奏云链路）。
  Future<void> _showDownload(AppUpdateRelease release) async {
    final downloadUrl = release.downloadUrl;
    final fileName = release.fileName;
    // 调用方 [_supportsDirectDownload] 已保证两者非空；这里只是防呆。
    if (downloadUrl == null || fileName == null || fileName.isEmpty) return;
    final releaseUrl = release.releaseUrl;
    await showDialog<void>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (_) => AppUpdateDownloadDialog(
        resolve: () async => <String, Object?>{
          'url': downloadUrl.toString(),
          'fileName': fileName,
          'headers': const <String, Object?>{},
        },
        openBrowser: () async {
          if (releaseUrl == null) return;
          await _openUrl(releaseUrl.toString(), 'GitHub Release 页面');
        },
        transport: widget.downloadTransport,
      ),
    );
  }

  /// 当前「更新下载渠道」：每次都读 live 设置并归一化。
  ///
  /// 222 是预留位、默认空串；归一化把空串/缺失/脏值都当正式渠道（见
  /// `parseUpdateChannel`），所以这里不需要额外的初值。
  UpdateChannel get _updateChannel {
    final settings = appdata.settings;
    final raw = kUpdateChannelSettingIndex < settings.length
        ? settings[kUpdateChannelSettingIndex]
        : null;
    return parseUpdateChannel(raw);
  }

  /// 切换渠道并落盘；落盘失败回滚 live 内存值。
  ///
  /// 与同页其它设置项同款：先改 live 再 `updateSettings()`；区别是这里 await
  /// 并处理失败——渠道决定下一次检查更新请求哪个端点，界面显示「已切换」而
  /// 盘上仍是旧档时，用户重启后会得到与刚才不同的结果，因此必须回滚。
  Future<void> _setUpdateChannel(UpdateChannel channel) async {
    final previous = appdata.settings[kUpdateChannelSettingIndex];
    if (previous == channel.value) return;
    if (!mounted) return;
    setState(() {
      appdata.settings[kUpdateChannelSettingIndex] = channel.value;
    });
    try {
      await appdata.updateSettings();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        appdata.settings[kUpdateChannelSettingIndex] = previous;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('切换失败，已恢复原设置'.tl)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final announcement = _announcement;
    return Column(
      children: [
        // 位置：版本号/简介之后、更新区块之上（调研 §6-6）。
        // 加载中与失败都不占位：公告是附加信息，不让它把关于页撑出空洞。
        if (announcement != null)
          _AnnouncementCard(
            announcement: announcement.announcement,
            expanded: _announcementExpanded,
            onToggle: () =>
                setState(() => _announcementExpanded = !_announcementExpanded),
            onOpenLink: _openMarkdownLink,
          ),
        ListTile(
          minTileHeight: 48,
          key: const ValueKey('about-check-update'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          leading: const Icon(Icons.system_update_outlined),
          title: Text(_checking ? '正在检查更新' : '检查更新'),
          subtitle: Semantics(liveRegion: true, child: Text(_status)),
          enabled: !_checking,
          trailing: _checking
              ? SizedBox.square(
                  dimension: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    value: MediaQuery.disableAnimationsOf(context) ? 0.5 : null,
                    semanticsLabel: '正在检查更新',
                  ),
                )
              : const Icon(Icons.chevron_right),
          onTap: _checking ? null : _check,
        ),
        // 「更新下载渠道」：两档选择器决定检查更新走哪个 GitHub 端点。
        // 只留选择器可点（tile 本身没有 onTap）；150 宽是 2 档标签在 12 号字下
        // 既够读、又给 title/subtitle 留出正常宽度的折中值。
        ListTile(
          minTileHeight: 48,
          key: const ValueKey('about-update-channel'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          leading: const Icon(Icons.download_outlined),
          title: const Text('更新下载渠道'),
          subtitle: const Text('GitHub Releases'),
          trailing: SizedBox(
            width: 150,
            child: AnimatedSegmentedControl<String>(
              segments: [
                AnimatedSegment<String>(
                  value: UpdateChannel.stable.value,
                  label: '正式'.tl,
                ),
                AnimatedSegment<String>(
                  value: UpdateChannel.beta.value,
                  label: '测试'.tl,
                ),
              ],
              selected: _updateChannel.value,
              onChanged: (value) =>
                  unawaited(_setUpdateChannel(parseUpdateChannel(value))),
              height: 34,
              fontSize: 12,
            ),
          ),
        ),
      ],
    );
  }
}

/// 新版本弹窗里用户选择的动作。
///
/// 只有「直接下载」需要在弹窗关闭后继续打开下载弹窗；其它按钮要么自己处理
/// 完（打开浏览器），要么直接关闭弹窗。
enum _NewVersionAction { directDownload }

/// 关于页公告卡片：标题 + 要点，内容多时给「查看全文 / 收起」。
///
/// 公告以卡片形式呈现（与更新区块的 ListTile 区分开），用 secondary 色块提示
/// 这是作者主动发布的信息，而不是设置项。
class _AnnouncementCard extends StatelessWidget {
  const _AnnouncementCard({
    required this.announcement,
    required this.expanded,
    required this.onToggle,
    required this.onOpenLink,
  });

  final Announcement announcement;
  final bool expanded;
  final VoidCallback onToggle;
  final Future<void> Function(String? href) onOpenLink;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final contentColor = colorScheme.onSecondaryContainer;
    // 公告没有标题行时用本地化文案兜底（service 层不拼中文）。
    final title = announcement.title.isEmpty ? '公告'.tl : announcement.title;
    final collapsedLines = _collapsedLines(announcement);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
      child: Semantics(
        container: true,
        label: '公告'.tl,
        child: Container(
          key: const ValueKey('about-announcement'),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
          decoration: BoxDecoration(
            color: colorScheme.secondaryContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      Icons.campaign_outlined,
                      size: 20,
                      color: contentColor,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: contentColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              if (collapsedLines.isNotEmpty) ...[
                const SizedBox(height: 6),
                for (final line in collapsedLines)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('• ', style: _bodyStyle(theme, contentColor)),
                        Expanded(
                          child: Text(
                            line,
                            style: _bodyStyle(theme, contentColor),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
              if (announcement.hasDetails)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    key: const ValueKey('about-announcement-toggle'),
                    style: const ButtonStyle(
                      minimumSize: WidgetStatePropertyAll(Size(48, 48)),
                    ),
                    onPressed: onToggle,
                    child: Text(expanded ? '收起'.tl : '查看全文'.tl),
                  ),
                ),
              if (announcement.hasDetails && expanded) ...[
                Divider(height: 1, color: colorScheme.onSecondaryContainer),
                Padding(
                  padding: const EdgeInsets.only(top: 10, bottom: 10),
                  child: _AnnouncementBody(
                    announcement: announcement,
                    onOpenLink: onOpenLink,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  static TextStyle? _bodyStyle(ThemeData theme, Color color) =>
      theme.textTheme.bodyMedium?.copyWith(color: color);

  /// 折叠态展示的内容：优先用解析出的要点；没有列表项时退回正文前几行，
  /// 避免「标题下面什么都没有」的空卡片。
  static List<String> _collapsedLines(Announcement announcement) {
    if (announcement.summary.isNotEmpty) return announcement.summary;
    final plain = announcement.plainBody;
    if (plain.isEmpty) return const [];
    return plain
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .take(3)
        .toList(growable: false);
  }
}

/// 展开后的公告正文。
///
/// 内容短时用纯 `Text` 更稳（不引入 markdown 块级布局与间距），长文才用
/// `MarkdownBody` 渲染完整格式（列表、链接、粗体等）。
class _AnnouncementBody extends StatelessWidget {
  const _AnnouncementBody({
    required this.announcement,
    required this.onOpenLink,
  });

  final Announcement announcement;
  final Future<void> Function(String? href) onOpenLink;

  /// 低于该长度走纯文本渲染；超过再交给 markdown。
  static const _markdownThreshold = 240;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final plain = announcement.plainBody;
    if (plain.isNotEmpty && plain.length <= _markdownThreshold) {
      return Text(
        plain,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSecondaryContainer,
        ),
      );
    }
    return MarkdownBody(
      data: announcement.body,
      styleSheet: _announcementMarkdownStyleSheet(context),
      softLineBreak: true,
      onTapLink: (text, href, linkTitle) => unawaited(onOpenLink(href)),
    );
  }
}

/// 公告正文的 markdown 样式：层级收敛到卡片内文字，颜色跟随卡片前景色。
MarkdownStyleSheet _announcementMarkdownStyleSheet(BuildContext context) {
  final theme = Theme.of(context);
  final color = theme.colorScheme.onSecondaryContainer;
  final textTheme = theme.textTheme;
  final body = textTheme.bodyMedium?.copyWith(color: color);
  return MarkdownStyleSheet.fromTheme(theme).copyWith(
    p: body,
    h1: textTheme.headlineSmall?.copyWith(color: color, fontWeight: FontWeight.w700),
    h2: textTheme.titleLarge?.copyWith(color: color, fontWeight: FontWeight.w700),
    h3: textTheme.titleMedium?.copyWith(color: color, fontWeight: FontWeight.w700),
    h4: textTheme.titleSmall?.copyWith(color: color, fontWeight: FontWeight.w700),
    h5: textTheme.bodyLarge?.copyWith(color: color, fontWeight: FontWeight.w700),
    h6: textTheme.bodyMedium?.copyWith(color: color, fontWeight: FontWeight.w700),
    strong: body?.copyWith(fontWeight: FontWeight.w700),
    em: body?.copyWith(fontStyle: FontStyle.italic),
    listBullet: body,
    listIndent: 18,
    blockSpacing: 4,
  );
}

/// 「发现新版本」弹窗里 release body 的 markdown 样式。
///
/// release body 常以 `## PicaKeep v1.10.1-beta`、`### 更新内容`、`- xxx` 组织，
/// 标题层级要收敛到弹窗正文大小，避免把 440 宽的弹窗撑成一张大标题海报。
MarkdownStyleSheet _releaseNotesMarkdownStyleSheet(BuildContext context) {
  final theme = Theme.of(context);
  final textTheme = theme.textTheme;
  return MarkdownStyleSheet.fromTheme(theme).copyWith(
    p: textTheme.bodyMedium,
    h1: textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
    h2: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
    h3: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
    h4: textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w700),
    h5: textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
    h6: textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
    strong: textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
    em: textTheme.bodyMedium?.copyWith(fontStyle: FontStyle.italic),
    listBullet: textTheme.bodyMedium,
    listIndent: 18,
    blockSpacing: 6,
  );
}