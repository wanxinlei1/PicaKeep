import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/components/scrollable.dart';
import 'package:picakeep/foundation/changelog_service.dart';
import 'package:picakeep/tools/translations.dart';
import 'package:url_launcher/url_launcher.dart';

/// 关于页「更新日志」子页：把内置 markdown 按版本章节渲染出来。
///
/// 数据由 [ChangelogService] 从打包进 App 的 asset 读取，**不联网**，所以页面只有
/// 三种状态：加载中 / 成功 / 加载失败（带重试）。失败只可能是安装包内的资源缺失
/// 或损坏，仍给「重试」是因为它是最低成本的恢复动作。不做自动重试，也不在页面
/// 重建 / 回到前台时重复读取——[State.initState] 只读一次，之后的再次读取只由
/// 用户点「重试」触发。
class ChangelogPage extends StatefulWidget {
  const ChangelogPage({super.key, this.loader});

  /// 注入 loader（测试用）；为空时使用 [ChangelogService.loadChangelog]。
  final ChangelogLoader? loader;

  @override
  State<ChangelogPage> createState() => _ChangelogPageState();
}

class _ChangelogPageState extends State<ChangelogPage> {
  bool _loading = true;
  ChangelogLoadResult? _result;

  /// 请求序号：连续两次加载时，旧 loader 的结果不能覆盖新请求的。
  int _requestId = 0;

  @override
  void initState() {
    super.initState();
    // 初始加载不算「重试」：进来时 _loading 已为 true，无需再 setState。
    unawaited(_load(showLoading: false));
  }

  Future<void> _load({bool showLoading = true}) async {
    final requestId = ++_requestId;
    if (showLoading && mounted) {
      setState(() {
        _loading = true;
      });
    }
    ChangelogLoadResult? result;
    try {
      final loader = widget.loader ?? ChangelogService().loadChangelog;
      result = await loader();
    } catch (_) {
      // service 已把资源读取/解析失败转成 null；这里兜住注入 loader 的意外异常：
      // 页面只显示「加载失败」，不崩溃，也不把原始异常文本暴露给用户。
      result = null;
    }
    if (!mounted || requestId != _requestId) return;
    setState(() {
      _loading = false;
      _result = result;
    });
  }

  void _retry() {
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SmoothCustomScrollView(
        slivers: [
          SliverAppbar(title: Text('更新日志'.tl)),
          ..._buildContentSlivers(context),
        ],
      ),
    );
  }

  List<Widget> _buildContentSlivers(BuildContext context) {
    if (_loading) {
      return const [
        SliverFillRemaining(hasScrollBody: false, child: _LoadingView()),
      ];
    }
    final result = _result;
    if (result == null) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: _FailureView(onRetry: _retry),
        ),
      ];
    }
    final entries = result.entries;
    if (entries.isEmpty) {
      return const [
        SliverFillRemaining(hasScrollBody: false, child: _EmptyView()),
      ];
    }
    return [
      SliverList.list(
        children: [
          for (var index = 0; index < entries.length; index++)
            _ChangelogSection(
              entry: entries[index],
              isLast: index == entries.length - 1,
            ),
        ],
      ),
      SliverToBoxAdapter(
        child: SizedBox(height: MediaQuery.of(context).padding.bottom + 24),
      ),
    ];
  }
}

/// 加载中：整块内容区居中一个进度圈，不铺骨架屏（内容长度未知）。
class _LoadingView extends StatelessWidget {
  const _LoadingView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox.square(
            dimension: 32,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              semanticsLabel: '加载中'.tl,
              // 系统开启「减少动画」时用静态半环，避免无限转圈。
              value: MediaQuery.disableAnimationsOf(context) ? 0.5 : null,
            ),
          ),
          const SizedBox(height: 16),
          Text('加载中'.tl, style: theme.textTheme.bodyMedium),
        ],
      ),
    );
  }
}

/// 内置资源读取失败：原因是安装包内的资源缺失/损坏，只给一个重试入口。
class _FailureView extends StatelessWidget {
  const _FailureView({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          32,
          32,
          32,
          MediaQuery.of(context).padding.bottom + 32,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.error_outline,
                size: 48,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 16),
              Semantics(
                liveRegion: true,
                child: Text(
                  '更新日志加载失败'.tl,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyLarge,
                ),
              ),
              const SizedBox(height: 20),
              OutlinedButton.icon(
                style: const ButtonStyle(
                  minimumSize: WidgetStatePropertyAll(Size(48, 48)),
                ),
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: Text('重试'.tl),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 内置文件解析后没有任何章节（理论上不会发生，属于资源异常）：明确说没内容，
/// 不给重试——资源没变的话重试结果也不会变。
class _EmptyView extends StatelessWidget {
  const _EmptyView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Center(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          32,
          32,
          32,
          MediaQuery.of(context).padding.bottom + 32,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.history_toggle_off,
              size: 48,
              color: colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Text('暂无更新日志'.tl, style: theme.textTheme.bodyLarge),
          ],
        ),
      ),
    );
  }
}

/// 一个版本章节：章节标题 + 该章节的 markdown 正文。
class _ChangelogSection extends StatelessWidget {
  const _ChangelogSection({required this.entry, required this.isLast});

  final ChangelogEntry entry;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final title = entry.title.trim();
    // 内置文件的章节标题就是版本号；只有调用方提供了不同的展示标题才多显示一行
    // 副标题，避免每节看起来有两份版本号。
    final showTitle = title.isNotEmpty &&
        title != entry.version &&
        title != 'v${entry.version}' &&
        title != 'V${entry.version}';
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 20, bottom: 12),
                child: Semantics(
                  header: true,
                  child: Text(
                    _sectionHeading(entry.version),
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              if (showTitle)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    title,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              if (entry.body.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 20),
                  child: Text(
                    '该版本暂未提供更新说明。'.tl,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(bottom: 20),
                  child: SelectionArea(
                    child: MarkdownBody(
                      data: entry.body,
                      styleSheet: _markdownStyleSheet(context),
                      softLineBreak: true,
                      onTapLink: (text, href, linkTitle) {
                        unawaited(_openLink(context, href));
                      },
                    ),
                  ),
                ),
              if (!isLast)
                Divider(height: 1, color: colorScheme.outlineVariant),
            ],
          ),
        ),
      ),
    );
  }
}

/// 版本号形如 `1.10.0`（数字 + 点开头）；只给这类标题加 `V` 前缀。
final _versionHeadingPattern = RegExp(r'^\d+\.\d+');

/// 章节标题展示文本：形如版本号的加 `V` 前缀；其余标题（如「更早版本」这类
/// 汇总章节）原样展示，避免出现「V更早版本」。
String _sectionHeading(String version) =>
    _versionHeadingPattern.hasMatch(version) ? 'V$version' : version;

/// 章节正文的 markdown 样式：标题收紧到与正文协调的字号阶梯。
MarkdownStyleSheet _markdownStyleSheet(BuildContext context) {
  final theme = Theme.of(context);
  final colorScheme = theme.colorScheme;
  final textTheme = theme.textTheme;
  return MarkdownStyleSheet.fromTheme(theme).copyWith(
    p: textTheme.bodyMedium,
    h1: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
    h2: textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
    h3: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
    h4: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
    h5: textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w700),
    h6: textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
    strong: textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
    em: textTheme.bodyMedium?.copyWith(fontStyle: FontStyle.italic),
    listBullet: textTheme.bodyMedium,
    listIndent: 20,
    blockSpacing: 6,
    code: textTheme.bodySmall?.copyWith(
      fontFamily: 'monospace',
      backgroundColor: colorScheme.surfaceContainerHighest,
    ),
    codeblockDecoration: BoxDecoration(
      color: colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(6),
    ),
    blockquoteDecoration: BoxDecoration(
      color: colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(6),
    ),
    blockquotePadding: const EdgeInsets.all(10),
  );
}

/// 打开章节正文里的链接；只放行 http/https。
///
/// 内置 markdown 也会写到 GitHub Releases 等外部地址：不允许 `file:`、
/// `javascript:` 或自定义 scheme 进入应用；打开失败也不把原始异常暴露给用户，
/// 只给一次轻提示。
Future<void> _openLink(BuildContext context, String? href) async {
  if (href == null || href.isEmpty) return;
  final uri = Uri.tryParse(href);
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) return;
  var opened = false;
  try {
    opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    opened = false;
  }
  if (opened || !context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text('无法打开链接，请稍后重试'.tl)),
  );
}
