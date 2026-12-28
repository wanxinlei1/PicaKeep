import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/app_dio.dart';
import 'package:picakeep/network/github_release_client.dart'
    show defaultGitHubUserAgent;
import 'package:shared_preferences/shared_preferences.dart';

/// 公告主源：`raw.githubusercontent.com` 上的仓库根 `ANNOUNCEMENT.md`。
///
/// 作者在 GitHub 网页上直接编辑该文件即可发布公告，不需要发版、不需要
/// GitHub API 权限，也不消耗未认证 API 的每小时额度。
const announcementPrimaryUrl =
    'https://raw.githubusercontent.com/cliallo-shiki/PicaKeep/main/ANNOUNCEMENT.md';

/// 公告备源：jsDelivr 对同一文件的 `@main` 分支引用。
///
/// jsDelivr 的 `@main` 引用带 CDN 缓存（约 12h，二手来源），所以它只做
/// 「raw 不可达」时的兜底；公告要立即生效仍靠主源。
const announcementFallbackUrl =
    'https://cdn.jsdelivr.net/gh/cliallo-shiki/PicaKeep@main/ANNOUNCEMENT.md';

/// 抓取**单个**公告源并返回纯文本 markdown。
///
/// 约定：
/// - 返回 `null` 表示「确认不存在」——HTTP 404/410，或内容为空（作者删除或
///   清空了公告）。调用方据此判断公告是否已被下架；
/// - 抛出任意异常表示「暂时失败」——超时、断网、403、5xx 等，调用方继续走
///   降级链。
///
/// 与 [AnnouncementLoader] 的区别：fetcher 只负责一个 URL；loader 负责整条
/// 降级链（主源 → 备源 → 缓存 → null）。
typedef AnnouncementFetcher = Future<String?> Function(Uri uri);

/// 公告区 loader：返回 null 表示「没有可展示的公告」，UI 整块隐藏。
typedef AnnouncementLoader = Future<AnnouncementLoadResult?> Function();

/// 解析后的公告内容。只承载展示需要的三部分：标题、要点、正文。
///
/// 为什么不让 UI 直接拿原始 markdown：公告区默认是「标题 + 几个要点」的紧凑
/// 形态，需要从 markdown 里先把标题与列表项摘出来；只有用户点「查看全文」
/// 时才需要完整正文。
class Announcement {
  const Announcement({
    required this.title,
    required this.summary,
    required this.body,
    required this.hasDetails,
  });

  /// 标题：取第一条 markdown 标题行（`# 公告`）的纯文本。
  ///
  /// 为空表示文件里没有标题行，由 UI 用本地化的「公告」兜底，不在这里拼
  /// 中文 —— service 层不应该依赖界面语言。
  final String title;

  /// 要点：文件里的列表项（`-`/`*`/`+`/有序列表）的纯文本，最多取
  /// [_maxSummaryLines] 条。markdown 内联标记已收敛成纯文本。
  final List<String> summary;

  /// 正文：完整 markdown（已去掉标题行）。「查看全文」展开时渲染。
  final String body;

  /// 除标题和要点外是否还有别的正文（或列表项超过展示上限）。
  ///
  /// 为 false 时公告区不显示「查看全文」——展开后只是重复已展示的内容，
  /// 多一个按钮反而碍事。为 true 时展开可看到作者写的完整说明。
  final bool hasDetails;

  /// 要点展示上限；超出部分通过「查看全文」看正文，不在卡片里无限堆。
  static const _maxSummaryLines = 6;

  /// 把 `ANNOUNCEMENT.md` 的 markdown 文本解析成公告模型。
  ///
  /// 解析规则刻意保持宽松：公告是作者手写的短文本，格式稍有偏差也应该能显示
  /// 出来，而不是因为一个不认识的行就让整块公告消失。
  ///
  /// - 标题：第一条 `#`~`######` 标题行；没有标题行时为空字符串；
  /// - 要点：其余行里所有列表项，保留出现顺序，最多 [_maxSummaryLines] 条；
  /// - 正文：完整 markdown 去掉标题行；
  /// - 无法得到任何可展示文本时返回 null（调用方按「无公告」处理）。
  static Announcement? parse(String markdown) {
    final normalized = markdown.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
    if (normalized.isEmpty) return null;
    final lines = normalized.split('\n');

    var title = '';
    var titleIndex = -1;
    for (var index = 0; index < lines.length; index++) {
      final heading = _headingPattern.firstMatch(lines[index]);
      if (heading == null) continue;
      final text = _inlinePlainText(heading.group(1) ?? '');
      if (text.isEmpty) continue;
      title = text;
      titleIndex = index;
      break;
    }

    final bulletTexts = <String>[];
    for (var index = 0; index < lines.length; index++) {
      if (index == titleIndex) continue;
      final bullet = _bulletPattern.firstMatch(lines[index]);
      if (bullet == null) continue;
      final text = _inlinePlainText(bullet.group(1) ?? '');
      if (text.isEmpty) continue;
      bulletTexts.add(text);
    }

    final body = <String>[
      for (var index = 0; index < lines.length; index++)
        if (index != titleIndex) lines[index],
    ].join('\n').trim();

    // 有没有「要点之外」的内容：决定是否给「查看全文」。
    var hasNonBulletContent = false;
    for (var index = 0; index < lines.length; index++) {
      if (index == titleIndex) continue;
      if (lines[index].trim().isEmpty) continue;
      if (_bulletPattern.hasMatch(lines[index])) continue;
      hasNonBulletContent = true;
      break;
    }

    final summary =
        bulletTexts.take(_maxSummaryLines).toList(growable: false);
    final hasDetails =
        hasNonBulletContent || bulletTexts.length > _maxSummaryLines;

    // 例如整份文件只有分隔线 / HTML 注释：标题、要点、正文都无法展示，
    // 按「没有公告」处理，避免关于页出现一个空卡片。
    if (title.isEmpty && summary.isEmpty) {
      final plain = _plainBlock(body);
      if (plain.trim().isEmpty) return null;
    }

    return Announcement(
      title: title,
      summary: summary,
      body: body,
      hasDetails: hasDetails,
    );
  }

  /// 纯文本正文：保留段落换行，把标题/列表/引用标记换成可读前缀。
  ///
  /// 用在「内容较短时更稳」的兜底渲染（长文才上 MarkdownBody），这样短公告
  /// 既不会露出 `**`、`-` 这类记号，也不需要完整的 markdown 渲染栈。
  String get plainBody {
    final rendered = <String>[];
    for (final line in body.split('\n')) {
      final plain = _plainMarkdownLine(line);
      if (plain.isEmpty) {
        // 段落之间最多保留一个空行，避免正文被空白撑得很长。
        if (rendered.isNotEmpty && rendered.last.isNotEmpty) rendered.add('');
      } else {
        rendered.add(plain);
      }
    }
    while (rendered.isNotEmpty && rendered.last.isEmpty) {
      rendered.removeLast();
    }
    return rendered.join('\n');
  }
}

/// 一次公告加载的结果。
class AnnouncementLoadResult {
  const AnnouncementLoadResult({
    required this.announcement,
    this.fromCache = false,
    this.cachedAt,
  });

  final Announcement announcement;

  /// 是否来自本地缓存（网络失败降级）。
  ///
  /// 公告是附加信息，UI 不做「缓存内容」提示；保留该字段是为了让测试能断言
  /// 降级路径确实走了缓存，而不是恰好又抓到了一份相同内容。
  final bool fromCache;

  /// 缓存写入时间；仅 [fromCache] 为 true 时可能有值。
  final DateTime? cachedAt;
}

/// 关于页公告区的数据源、降级链与本地缓存（仓库根 `ANNOUNCEMENT.md`）。
///
/// ## 降级链（按顺序，任何一步拿到内容就停）
///
/// 1. **主源** `raw.githubusercontent.com/.../main/ANNOUNCEMENT.md`；
/// 2. **备源** `cdn.jsdelivr.net/gh/...@main/ANNOUNCEMENT.md`（主源网络类失败时）；
/// 3. **上次成功的缓存**（`shared_preferences`，网络失败时）；
/// 4. **返回 null**（UI 整块隐藏公告区，不报错）。
///
/// ## 404 / 文件不存在的处理（与网络失败不同）
///
/// 主源明确返回 404/410 或内容为空，是**权威的「公告不存在」判定**：作者删除
/// 或清空了公告。此时直接隐藏并清掉本地缓存，**不再请求备源** —— 否则
/// jsDelivr 的分支缓存可能把已经下架的旧公告继续展示一段时间，与作者意图
/// 相反。网络类失败（超时、断网、403、5xx）才继续走备源与缓存。
///
/// ## 缓存策略
///
/// - **成功才写**：只有拿到可解析的非空内容才写 `shared_preferences`；写入
///   「原始 markdown + 保存时间」。存原文而不是解析结果，是为了升级解析规则
///   后旧缓存还能重新解析。
/// - **失败读缓存**：主源网络失败、备源也无内容时读上次成功缓存；缓存损坏
///   （结构版本不符、字段缺失、无法解析）按无缓存处理。
/// - **权威不存在时清缓存**：见上一条，避免旧公告「复活」。
/// - **不做自动过期/自动刷新**：公告只在打开关于页时请求一次；不轮询、不在
///   启动时预取。缓存只是失败兜底，不按时间失效。
///
/// ## 请求口径
///
/// 复用应用统一的 [RetryHttpClientAdapter]（尊重「设置 → 网络 → 手动代理」
/// 配置），但带 `noRetry: true`：公告有主备两源加缓存四层降级，单源再自动
/// 重试 2 次只会让用户多等几秒，重试的职责交给降级链而不是单次请求。
class AnnouncementService {
  AnnouncementService({
    AnnouncementFetcher? fetcher,
    Dio? dio,
    Future<SharedPreferences> Function()? preferencesLoader,
    DateTime Function()? clock,
  })  : _fetcher = fetcher,
        _dio = dio,
        _ownsDio = dio == null,
        _preferencesLoader = preferencesLoader ?? SharedPreferences.getInstance,
        _clock = clock ?? DateTime.now;

  /// 缓存键：最近一次成功获取的公告原文 + 保存时间。
  static const cacheKey = 'announcement_cache_v1';

  /// 缓存结构版本；与代码不一致时整份缓存作废，不做迁移。
  static const cacheSchemaVersion = 1;

  final AnnouncementFetcher? _fetcher;
  final Future<SharedPreferences> Function() _preferencesLoader;
  final DateTime Function() _clock;
  final bool _ownsDio;

  Dio? _dio;

  /// 加载公告。
  ///
  /// 返回值约定：
  /// - 主源或备源拿到内容：返回公告，`fromCache == false`；
  /// - 主源确认不存在（404/空内容）：返回 null（UI 隐藏），并清掉缓存；
  /// - 网络失败但有缓存：返回缓存公告，`fromCache == true`；
  /// - 网络失败且无可用缓存：返回 null。
  ///
  /// 本方法**不会向外抛异常**：公告是附加信息，任何失败都只导致「不显示」，
  /// 不允许把关于页拖进错误态。
  Future<AnnouncementLoadResult?> loadAnnouncement() async {
    final fetcher = _fetcher ?? _fetch;
    try {
      final primary = await _loadSource(_primaryUri, fetcher);
      if (primary.announcement != null) return _accept(primary);
      if (primary.status == _SourceStatus.absent) {
        // 权威的「公告不存在」：隐藏并清缓存，不再问备源（见类注释）。
        await _clearCache();
        return null;
      }

      final fallback = await _loadSource(_fallbackUri, fetcher);
      if (fallback.announcement != null) return _accept(fallback);

      return _readCache();
    } finally {
      // 只关闭自己创建的连接；注入的 Dio 归调用方管理。
      if (_ownsDio) _closeDio();
    }
  }

  static final Uri _primaryUri = Uri.parse(announcementPrimaryUrl);
  static final Uri _fallbackUri = Uri.parse(announcementFallbackUrl);

  /// 抓取一个公告源并解析；任何失败都被收敛成状态，不向上抛。
  Future<_SourceResult> _loadSource(
    Uri uri,
    AnnouncementFetcher fetcher,
  ) async {
    try {
      final text = await fetcher(uri);
      if (text == null || text.trim().isEmpty) {
        return const _SourceResult.absent();
      }
      final announcement = Announcement.parse(text);
      if (announcement == null) return const _SourceResult.absent();
      return _SourceResult.content(text, announcement);
    } catch (error) {
      // 只记录异常本身，不记录公告正文；日志用于排障，不是内容缓存。
      Log.warning('公告', '读取 ${uri.host} 上的公告失败：$error');
      return const _SourceResult.failed();
    }
  }

  /// 网络成功：先写缓存再返回，保证「刚成功就断网」也能拿到这份内容。
  Future<AnnouncementLoadResult> _accept(_SourceResult source) async {
    await _saveCache(source.markdown!);
    return AnnouncementLoadResult(announcement: source.announcement!);
  }

  /// 默认的 HTTP 抓取：raw / jsDelivr 都是纯文本，不需要 JSON 解析。
  Future<String?> _fetch(Uri uri) async {
    final dio = _dio ??= Dio()..httpClientAdapter = RetryHttpClientAdapter();
    final response = await dio.get<String>(
      uri.toString(),
      options: Options(
        responseType: ResponseType.plain,
        followRedirects: true,
        // 4xx 不抛异常，由下面显式区分「不存在」与「暂时失败」：
        // 404/410 是作者已下架公告，属于确定结果，不是网络故障。
        validateStatus: (status) => status != null && status < 500,
        sendTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 15),
        extra: const {'noRetry': true},
        headers: const {
          // 与检查更新共用同一个有意义的 UA；GitHub 对完全无 UA 的请求会 403。
          'User-Agent': defaultGitHubUserAgent,
          'Accept': 'text/plain, text/markdown, */*',
          // raw 本身带短缓存；显式 no-cache 让公告修改尽快生效。
          'Cache-Control': 'no-cache',
        },
      ),
    );
    final status = response.statusCode ?? 0;
    if (status == 404 || status == 410) return null;
    final data = response.data;
    if (status < 200 || status >= 300 || data == null) {
      throw _FetchFailure('公告源返回了非 2xx 状态：$status');
    }
    return data.trim().isEmpty ? null : data;
  }

  /// 释放底层连接；只在 service 自己创建了 Dio 时生效。
  void _closeDio() {
    final dio = _dio;
    _dio = null;
    dio?.close(force: true);
  }

  /// 只在网络成功后写缓存。
  ///
  /// 缓存是「可用性增强」而非数据源，写失败（平台通道缺失、磁盘满、测试环境
  /// 未 mock prefs）绝不能让已经加载成功的公告变成失败，所以这里吞掉异常，
  /// 只记一条不包含公告正文的告警。
  Future<void> _saveCache(String markdown) async {
    try {
      final store = await _preferencesLoader();
      final payload = jsonEncode(<String, dynamic>{
        'version': cacheSchemaVersion,
        'savedAt': _clock().toUtc().toIso8601String(),
        'markdown': markdown,
      });
      final saved = await store.setString(cacheKey, payload);
      if (!saved) Log.warning('公告缓存', '写入缓存返回失败，本次不落盘');
    } catch (error) {
      Log.warning('公告缓存', '写入缓存异常：$error');
    }
  }

  /// 清掉缓存（公告被作者下架时用）。失败不影响隐藏判定。
  Future<void> _clearCache() async {
    try {
      final store = await _preferencesLoader();
      await store.remove(cacheKey);
    } catch (error) {
      Log.warning('公告缓存', '清除缓存异常：$error');
    }
  }

  /// 网络失败时读上次成功的缓存。
  ///
  /// 无缓存、结构版本不符、字段缺失、原文无法解析都返回 null（按无缓存
  /// 处理）；读取过程自身的异常同样不能向上抛，否则临时失败会变成崩溃。
  Future<AnnouncementLoadResult?> _readCache() async {
    try {
      final store = await _preferencesLoader();
      final raw = store.getString(cacheKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      if (decoded['version'] != cacheSchemaVersion) return null;
      final markdown = decoded['markdown'];
      if (markdown is! String || markdown.trim().isEmpty) return null;
      final announcement = Announcement.parse(markdown);
      if (announcement == null) return null;
      final savedAtRaw = decoded['savedAt'];
      final savedAt =
          savedAtRaw is String ? DateTime.tryParse(savedAtRaw) : null;
      return AnnouncementLoadResult(
        announcement: announcement,
        fromCache: true,
        cachedAt: savedAt,
      );
    } catch (error) {
      Log.warning('公告缓存', '读取缓存异常：$error');
      return null;
    }
  }
}

/// 抓取失败（非 404）：只带可安全记录的状态说明，不携带响应正文。
class _FetchFailure implements Exception {
  const _FetchFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 单个公告源的三种结局：有内容 / 确认不存在 / 暂时失败。
enum _SourceStatus { content, absent, failed }

class _SourceResult {
  const _SourceResult.content(this.markdown, this.announcement)
      : status = _SourceStatus.content;

  const _SourceResult.absent()
      : status = _SourceStatus.absent,
        markdown = null,
        announcement = null;

  const _SourceResult.failed()
      : status = _SourceStatus.failed,
        markdown = null,
        announcement = null;

  final _SourceStatus status;
  final String? markdown;
  final Announcement? announcement;
}

/// markdown 标题行：`# 公告`、`## 更新说明` 等（`#` 后可无空格）。
final RegExp _headingPattern = RegExp(r'^#{1,6}[ \t]*(.*)$');

/// 列表项：`- 文本` / `* 文本` / `+ 文本` / `1. 文本`，允许少量前导缩进。
final RegExp _bulletPattern =
    RegExp(r'^\s{0,3}(?:[-*+]|\d{1,3}[.)])[ \t]+(.*)$');

/// 引用行：`> 文本`。
final RegExp _quotePattern = RegExp(r'^\s{0,3}>[ \t]?(.*)$');

/// 分隔线：`---` / `***` / `___`（3 个以上）。纯文本渲染时丢掉。
final RegExp _horizontalRule = RegExp(r'^\s{0,3}(?:[-*_]\s*){3,}$');

/// 图片 `![替代文字](地址) → 替代文字`。
final RegExp _inlineImage = RegExp(r'!\[([^\]]*)\]\([^)]*\)');

/// 链接 `[文本](地址) → 文本`。
final RegExp _inlineLink = RegExp(r'\[([^\]]*)\]\([^)]*\)');

/// 自动链接 `<https://…> → https://…`。
final RegExp _autolink = RegExp(r'<((?:https?|ftp)://[^>\s]+)>');

/// 行内代码 `` `code` `` → code。
final RegExp _inlineCode = RegExp(r'`([^`\n]+)`');

/// 粗体 `**文本**` → 文本。
final RegExp _boldStar = RegExp(r'\*\*([^*\n]+)\*\*');

/// 斜体 `*文本*` → 文本。
final RegExp _italicStar = RegExp(r'\*([^*\n]+)\*');

/// 行内 HTML 标签（公告里偶尔混入 `<br>` 之类）→ 去掉，避免纯文本里露标签。
final RegExp _inlineHtmlTag = RegExp(r'<[^>]+>');

/// 把一行 markdown 收敛成可直接放进 `Text` 的纯文本。
///
/// 只覆盖公告里常见的内联标记，不追求完整 CommonMark：公告是作者手写的短
/// 文本，过度解析反而可能吞掉正文（例如下划线强调会误伤 `file_name`，所以
/// 这里刻意不处理 `__` / `_`）。
String _inlinePlainText(String line) {
  var text = line.trim();
  text = text.replaceAllMapped(_inlineImage, (match) => match.group(1) ?? '');
  text = text.replaceAllMapped(_inlineLink, (match) => match.group(1) ?? '');
  text = text.replaceAllMapped(_autolink, (match) => match.group(1) ?? '');
  text = text.replaceAllMapped(_inlineCode, (match) => match.group(1) ?? '');
  text = text.replaceAllMapped(_boldStar, (match) => match.group(1) ?? '');
  text = text.replaceAllMapped(_italicStar, (match) => match.group(1) ?? '');
  text = text.replaceAll(_inlineHtmlTag, '');
  return text.trim();
}

/// 单行 markdown → 带可读前缀的纯文本行（标题去 `#`、列表加 `•`）。
String _plainMarkdownLine(String line) {
  final trimmed = line.trim();
  if (trimmed.isEmpty) return '';
  if (_horizontalRule.hasMatch(trimmed)) return '';
  final heading = _headingPattern.firstMatch(trimmed);
  if (heading != null) return _inlinePlainText(heading.group(1) ?? '');
  final bullet = _bulletPattern.firstMatch(line);
  if (bullet != null) {
    final text = _inlinePlainText(bullet.group(1) ?? '');
    return text.isEmpty ? '' : '• $text';
  }
  final quote = _quotePattern.firstMatch(line);
  if (quote != null) return _inlinePlainText(quote.group(1) ?? '');
  return _inlinePlainText(line);
}

/// 多行 markdown → 纯文本（保留段落，去掉空白与分隔线）。
String _plainBlock(String text) =>
    text.split('\n').map(_plainMarkdownLine).join('\n');