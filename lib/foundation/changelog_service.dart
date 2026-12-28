import 'package:flutter/services.dart' show rootBundle;
import 'package:picakeep/foundation/log.dart';

/// 「更新日志」页的 loader：成功返回结果；内置资源读取/解析失败返回 null
/// （页面据此显示失败态并提供重试）。
typedef ChangelogLoader = Future<ChangelogLoadResult?> Function();

/// 一个更新日志章节。
///
/// 章节来自打包进 App 的 [ChangelogService.assetPath]，是**离线静态内容**：
/// markdown 文件里每个行首 `## <版本号>` 切出一章，标题行即版本号，标题到下一个
/// 标题之间的 markdown 就是该版本的正文。因此这里只保留页面渲染需要的字段，
/// 不再有网络来源的发布时间、预发布标记等元数据。
class ChangelogEntry {
  const ChangelogEntry({
    required this.version,
    this.title = '',
    required this.body,
  });

  /// 章节标题文本，即版本号（如 `1.10.0`）。
  ///
  /// 「更早版本」这类汇总章节也会原样放在这里，不做 SemVer 校验：更新日志要能
  /// 展示任何历史章节，无法解析的版本号最多影响展示，不应让整页取不到。
  final String version;

  /// 章节展示标题；内置文件的标题行就是版本号，解析结果与 [version] 相同。
  ///
  /// 保留该字段是为了兼容注入式 loader：调用方可以提供与版本号不同的展示标题，
  /// 页面会把它作为副标题展示（见 changelog_page.dart）。
  final String title;

  /// 章节正文 markdown（不含 `## ` 标题行），已裁掉首尾空行。
  final String body;
}

/// 一次「更新日志」加载的结果。
class ChangelogLoadResult {
  const ChangelogLoadResult({required this.entries});

  /// 章节列表，顺序与内置文件一致（新版本在前）；不做二次排序。
  final List<ChangelogEntry> entries;
}

/// 更新日志的数据源：打包进 App 的 [assetPath]。
///
/// ## 为什么改成内置离线
///
/// 更新日志是随 App 发布的静态内容，打开「关于 → 更新日志」时不应该依赖网络：
/// 这里用 `rootBundle` 直接读打包进来的 markdown，不再请求 GitHub Releases，
/// 也不再读写 `shared_preferences` 缓存。没有「网络失败降级到上次缓存」这条
/// 路径，页面状态从四种（加载中/成功/失败/缓存降级）收敛成三种（加载中/成功/
/// 失败重试），失败面更小，且内容版本永远与应用版本一致。
///
/// ## 发版时怎么追加章节
///
/// 在 `assets/CHANGELOG.md` 顶部（维护说明注释之后、最新版本章节之前）追加
/// `## <版本号>` 章节，写明面向用户的变更要点；章节按「新版本在前」排列。
/// 只需要改 markdown，不需要改代码，asset 已在 pubspec.yaml 注册。
///
/// ## 解析边界
///
/// - 只有**行首**的 `## ` 才切章节；`###` 及更下级标题属于当前章节正文。
/// - 第一个 `## ` 之前的内容（维护说明注释、文件级简介）整体忽略。
/// - 标题文本（去掉 `## ` 与首尾空白）即版本号；`## ` 后为空的标题是格式错误，
///   跳过该行，不生成空版本号章节。
/// - 空文件 / 没有任何 `## ` 章节 → 返回空列表（页面显示「暂无更新日志」）。
/// - 章节正文为空也保留该章节（页面显示「该版本暂未提供更新说明」）。
class ChangelogService {
  ChangelogService({Future<String> Function()? assetLoader})
      : _assetLoader = assetLoader ?? _loadBundledChangelog;

  /// 内置更新日志的 asset 路径；必须与 pubspec.yaml 的 `assets:` 声明一致。
  static const assetPath = 'assets/CHANGELOG.md';

  /// 章节标题前缀（仅行首匹配，不会误切 `###`）。
  static const _headingPrefix = '## ';

  final Future<String> Function() _assetLoader;

  /// 读取并解析内置更新日志。
  ///
  /// 返回值约定：成功返回章节列表（可能为空）；资源缺失、解码失败等任何异常
  /// 都记一条告警并返回 null，绝不把异常抛给 UI（页面显示失败态 + 重试）。
  /// 静态资源读取很快，调用方直接 await 即可，不需要缓存层。
  Future<ChangelogLoadResult?> loadChangelog() async {
    try {
      final source = await _assetLoader();
      return ChangelogLoadResult(entries: parseChangelog(source));
    } catch (error) {
      // 只记录异常类型与消息，不把整份更新日志正文写进日志。
      Log.warning('更新日志', '读取内置更新日志失败：$error');
      return null;
    }
  }

  /// 把 markdown [source] 拆成章节列表，顺序与文件一致（新版本在前）。
  ///
  /// 纯函数，不碰 asset 与平台通道，便于直接对边界内容写单测。
  static List<ChangelogEntry> parseChangelog(String source) {
    // 先把换行统一成 \n：文件若被 Windows 编辑器保存为 CRLF，`\r` 会粘在版本号
    // 与正文行尾，导致版本号不可见地「不相等」，也会污染 markdown 渲染。
    final lines =
        source.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');

    final entries = <ChangelogEntry>[];
    String? version;
    var bodyLines = <String>[];

    void flush() {
      final current = version;
      if (current == null) return;
      entries.add(ChangelogEntry(
        version: current,
        title: current,
        body: _joinTrimmedLines(bodyLines),
      ));
      bodyLines = <String>[];
    }

    for (final line in lines) {
      if (line.startsWith(_headingPrefix)) {
        flush();
        final heading = line.substring(_headingPrefix.length).trim();
        // `## ` 后没有文本属于格式错误：跳过该标题、不生成空版本号章节；它到
        // 下一个合法标题之间的内容不属于任何章节，一并丢弃。
        version = heading.isEmpty ? null : heading;
        continue;
      }
      // 还没有遇到第一个合法标题：文件头部的维护说明/简介，整体忽略。
      if (version != null) {
        bodyLines.add(line);
      }
    }
    flush();
    return entries;
  }

  /// 去掉首尾空行后按行拼回 markdown；内部空行与缩进保持原样。
  static String _joinTrimmedLines(List<String> lines) {
    var start = 0;
    var end = lines.length;
    while (start < end && lines[start].trim().isEmpty) {
      start++;
    }
    while (end > start && lines[end - 1].trim().isEmpty) {
      end--;
    }
    return lines.sublist(start, end).join('\n');
  }
}

/// 默认 asset loader：从打包资源读取；抽成顶层函数以便构造器默认值引用。
Future<String> _loadBundledChangelog() =>
    rootBundle.loadString(ChangelogService.assetPath);
