import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'dart:convert';
import 'dart:io' show Cookie;
import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:html/dom.dart';
import 'package:picakeep/foundation/explore/providers/nhentai_explore_options.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/cloudflare.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/nhentai_network/tags.dart';
import 'package:picakeep/network/network_error_text.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/tools/extensions.dart';
import 'package:picakeep/tools/translations.dart';
import '../app_dio.dart';
import 'models.dart';
import 'nhentai_page_classifier.dart';
import 'package:html/parser.dart';

export 'models.dart';

/// 把上传时间格式化成相对时间（X 天前 / X 个月前）。
///
/// 内联自上游 `tools/time.dart` 的 timeToString —— PicaKeep 的 time.dart 不含该
/// 函数（仅一个 TimeExtension），故在网络层内本地化，避免改公共 time.dart。
String _nhTimeToString(DateTime time) {
  var current = DateTime.now();
  if (current.millisecondsSinceEpoch < time.millisecondsSinceEpoch) {
    return "Error";
  }
  final diff = current.difference(time);
  if (diff.inDays > 360) {
    return "@year 年前".tlParams({"year": (diff.inDays ~/ 360).toString()});
  } else if (diff.inDays > 30) {
    return "@month 个月前".tlParams({"month": (diff.inDays ~/ 30).toString()});
  } else if (diff.inHours > 24) {
    return "@day 天前".tlParams({"day": diff.inDays.toString()});
  } else if (diff.inMinutes > 60) {
    return "@hour 小时前".tlParams({"hour": diff.inHours.toString()});
  } else if (diff.inSeconds > 60) {
    return "@minute 分钟前".tlParams({"minute": diff.inMinutes.toString()});
  } else {
    return "刚刚".tl;
  }
}

/// nhentai 语言类 tag id → 展示语言名（`Unknown` 表示判定不出，不入表）。
///
/// 与 v2 API 的 `tag_ids`、HTML 的 `data-tags` 共用同一份映射：两处判定口径
/// 必须一致，否则同一本书在首页与搜索页会显示不同语言。
const Map<String, String> nhentaiLanguageTagNames = {
  '12227': 'English',
  '6346': '日本語',
  '29963': '中文',
};

/// v2 列表与随机详情共用的轻量元数据解析；不补发逐本详情请求。
/// 列表主要给 tag_ids，详情/部分响应可直接给具名 tags。
@visibleForTesting
NhentaiComicBrief? parseNhentaiV2Gallery(
  Map<String, dynamic> item, {
  required String cdnServer,
}) {
  final id = item['id']?.toString() ?? '';
  if (!RegExp(r'^\d+$').hasMatch(id) || int.tryParse(id) == 0) return null;

  final titles = item['title'];
  final title = <Object?>[
    item['english_title'],
    if (titles is Map) titles['english'],
    item['japanese_title'],
    if (titles is Map) titles['japanese'],
    if (titles is Map) titles['pretty'],
    if (titles is String) titles,
  ].whereType<String>().map((value) => value.trim()).firstWhere(
        (value) => value.isNotEmpty,
        orElse: () => id,
      );

  String imagePath(Object? value) {
    if (value is String) return value.trim();
    if (value is Map) return imagePath(value['path'] ?? value['url']);
    return '';
  }

  var rawCover = imagePath(item['thumbnail']);
  if (rawCover.isEmpty) rawCover = imagePath(item['cover']);
  final cdn = cdnServer.replaceAll(RegExp(r'/+$'), '');
  final cover = rawCover.isEmpty
      ? ''
      : rawCover.startsWith('//')
          ? 'https:$rawCover'
          : Uri.tryParse(rawCover)?.hasScheme == true
              ? rawCover
              : '$cdn/${rawCover.replaceAll(RegExp(r'^/+'), '')}';

  final tagIds = <String>{};
  final namesById = <String, String>{};
  final namedTags = <String>{};
  String? language;
  const languageNames = {
    'english': 'English',
    'japanese': '日本語',
    'chinese': '中文',
  };
  final rawIds = item['tag_ids'];
  if (rawIds is List) {
    tagIds.addAll(rawIds.where((value) => value != null).map((e) => '$e'));
  }
  final rawTags = item['tags'];
  if (rawTags is List) {
    for (final tag in rawTags) {
      if (tag is! Map) continue;
      final tagId = tag['id']?.toString();
      final name = tag['name'] is String ? (tag['name'] as String).trim() : '';
      if (tagId != null) {
        tagIds.add(tagId);
        if (name.isNotEmpty) namesById[tagId] = name;
      }
      if (tag['type'] == 'language') {
        language ??= languageNames[name.toLowerCase()];
      } else if (name.isNotEmpty) {
        namedTags.add(name);
      }
    }
  }
  final tags = <String>{};
  for (final tagId in tagIds) {
    final mappedLanguage = nhentaiLanguageTagNames[tagId];
    if (mappedLanguage != null) {
      language ??= mappedLanguage;
      continue;
    }
    final name = namesById[tagId] ?? nhentaiTags[tagId];
    if (name != null && name.isNotEmpty) tags.add(name);
  }
  tags.addAll(namedTags);
  return NhentaiComicBrief(
      title, cover, id, language ?? 'Unknown', tags.toList());
}

/// 探索首页单本 `div.gallery` 的**容错解析**（顶层函数，便于直接用 HTML 夹具测试）。
///
/// 与 [NhentaiNetwork.parseComic] 的**唯一差异是容错性，不是字段口径**：
/// - 字段口径完全一致：`a > img` 取封面、`div.caption` 取标题、`a[href]` 取数字
///   id、`data-tags` 按空格切分后经 [nhentaiTags] 映射成英文标签名、语言按
///   [nhentaiLanguageTagNames] 判定（判定不出为 `Unknown`）。
/// - 容错差异：`parseComic` 对四个元素一律 `!` 强制解包，缺任何一个就抛异常
///   （调用方整页失败）；本函数缺字段不崩、能用多少用多少，id 非法时才返回
///   `null`（且**只因此一处**返回 null，调用方据此跳过坏条目）。
///
/// 注意：`data-tags` 缺失或为空时返回**空标签列表 + `Unknown`**，不补发详情
/// 请求、也不把数字 id 当标签名——这是"允许未知"，不是功能回退。
@visibleForTesting
NhentaiComicBrief? parseNhentaiHomeComic(Element comicDom) {
  try {
    // id：href 里抠数字，空 / 非数字一律判坏（唯一返回 null 的出口）。
    final anchor = comicDom.querySelector("a");
    final id = anchor?.attributes["href"]?.nums ?? '';
    if (id.isEmpty || int.tryParse(id) == null) return null;

    // 封面：懒加载时 `src` 是空串或内联 `data:` 占位，回退 `data-src`。
    final img = comicDom.querySelector("a > img");
    var cover = img?.attributes["src"] ?? '';
    if (cover.isEmpty || cover.startsWith('data:')) {
      final lazy = img?.attributes["data-src"] ?? '';
      if (lazy.isNotEmpty) cover = lazy;
    }

    final name = comicDom.querySelector("div.caption")?.text ?? '';

    // 标签 / 语言同源：都从 data-tags 的空格分隔 id 列表读。
    final tagIds = (comicDom.attributes["data-tags"] ?? '')
        .split(RegExp(r'\s+'))
        .where((e) => e.isNotEmpty)
        .toList();

    // 只保留 nhentaiTags 里有英文名的 id，未知数字 id 直接丢弃（不落地数字）。
    final tags =
        tagIds.map((tag) => nhentaiTags[tag]).whereType<String>().toList();

    var lang = 'Unknown';
    for (final tag in tagIds) {
      final mapped = nhentaiLanguageTagNames[tag];
      if (mapped != null) {
        lang = mapped;
        break;
      }
    }

    return NhentaiComicBrief(
      name.trim().isEmpty ? id : name,
      cover,
      id,
      lang,
      tags,
    );
  } catch (_) {
    return null;
  }
}

/// 分类结果 → 写入 `Res.errorMessage` 的中文 hint 常量（与映射层精确匹配）。
String _nhHintForPageKind(NhentaiHtmlPageKind kind) => switch (kind) {
      NhentaiHtmlPageKind.ageGate => OnlineSourceErrorHints.nhentaiAgeGate,
      NhentaiHtmlPageKind.challenge =>
        OnlineSourceErrorHints.nhentaiChallenge,
      _ => OnlineSourceErrorHints.nhentaiStructureChanged,
    };

String _nhBodyHead(String body, [int max = 200]) =>
    body.length <= max ? body : body.substring(0, max);

/// 日志用 URL：与 MyLogInterceptor 同一套凭据脱敏，避免查询串泄露凭据。
String _nhRedactedUrl(String url) {
  final uri = Uri.tryParse(url);
  return uri == null ? url : NetworkLogRedactor.redactUri(uri).toString();
}

/// HTML 收藏按钮文案 → 收藏态（仅作 v2 API 不可用时的兜底）。
///
/// 真实站点文案带收藏数：已收藏 `"Unfavorite (1596)"`、未收藏 `"Favorite (1596)"`
/// （2026-12-15 用户浏览器截图）。旧判据 `text != "Favorite"` 在带计数时会把
/// **未收藏误判成已收藏**（12-14「任意一本都已收藏」的来源之一）；选择器失效时
/// 旧代码的 `null != "Favorite"` 更是恒真。改 null 安全后，选择器失效/空文本又
/// 变成「全部未收藏」。因此这里只认明确前缀：`Unfavorite*` → true、`Favorite*`
/// → false，其余（空/未知）→ null，由调用方按「宁可漏报不误报」记 false。
bool? _favoriteFromButtonText(String? text) {
  final normalized = text?.trim().toLowerCase() ?? '';
  if (normalized.isEmpty) return null;
  if (normalized.startsWith('unfavorite')) return true;
  if (normalized.startsWith('favorite')) return false;
  return null;
}

/// 日志用短文本：折叠空白、去掉控制字符并截断（绝不让日志变多行/刷屏）。
String _nhLogShortText(String? value, {int max = 80}) {
  final collapsed = (value ?? '')
      .replaceAll(RegExp(r'[\u0000-\u001F\u007F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (collapsed.length <= max) return collapsed;
  return '${collapsed.substring(0, max)}...';
}

/// 非目标页日志：path（不含 query）/ status / len / kind / body 前 200。
///
/// 日志是事后判断「年龄门 / 挑战 / 改版」的唯一证据（真机 T3），字段名固定
/// `kind=` 与 `head=`，不要改成自由文本。
void _logNhPageMismatch({
  required String scope,
  required String path,
  required String body,
  required String kind,
  int? status,
}) {
  LogManager.addLog(
    LogLevel.warning,
    scope,
    'path=$path status=${status ?? 'unknown'} len=${body.length} '
        'kind=$kind head=${_nhBodyHead(body)}',
  );
}

/// 200 但页面不是目标页：中文 hint + `parse` 码 + 真实状态码。
Res<T> _nhPageMismatch<T>({
  required String scope,
  required String path,
  required String body,
  required NhentaiHtmlPageKind kind,
  int? status,
}) {
  _logNhPageMismatch(
    scope: scope,
    path: path,
    body: body,
    kind: kind.name,
    status: status,
  );
  return Res<T>(
    null,
    errorMessage: _nhHintForPageKind(kind),
    errorCode: ResErrorCode.parse,
    statusCode: status,
  );
}

/// 目标页缺少关键字段/结构异常：与「页面结构无法识别」同一 hint 与错误码。
Res<T> _nhStructureError<T>({
  required String scope,
  required String path,
  required String body,
  required String reason,
  int? status,
}) {
  _logNhPageMismatch(
    scope: scope,
    path: path,
    body: body,
    kind: 'structureChanged:$reason',
    status: status,
  );
  return Res<T>(
    null,
    errorMessage: OnlineSourceErrorHints.nhentaiStructureChanged,
    errorCode: ResErrorCode.parse,
    statusCode: status,
  );
}

/// 从任意异常里取出 Cloudflare 挑战异常；不是挑战时返回 null。
///
/// [CloudflareInterceptor] 用 `handler.next(...)` 把 403 挑战响应换成
/// [CloudflareException]。该异常**自身实现** [DioException]（`error` 指向自身、
/// `response` 为 null），dio 的 `assureDioException` 对已经是 DioException 的对象
/// 原样透传，所以正常情况下 `e is CloudflareException` 直接成立。
///
/// 这里额外识别 `e is DioException && e.error is CloudflareException`
/// （外层再包一层的形态），避免将来 dio/拦截器改动后归类静默退回「连接失败」。
CloudflareException? _cloudflareChallengeOf(Object error) {
  if (error is CloudflareException) return error;
  final inner = error is DioException ? error.error : null;
  return inner is CloudflareException ? inner : null;
}

/// CF 挑战 → 统一的 [Res] 错误；不是挑战时返回 null，交回调用方原有分类。
///
/// 为什么不能让它走 [describeNetworkError]：它是 `badResponse` 类型但
/// `response == null`，会落进「服务端返回异常状态：CloudflareException: <url>」
/// 分支，把「需要人机验证」说成「网络连接失败」，用户被引导去换节点/查网络。
/// 归到 [OnlineSourceErrorHints.nhentaiChallenge] 后，错误页显示「站点验证页」
/// 并可复制诊断，才和真实原因对齐。
///
/// [diag] 是调用方追加的请求诊断片段（只含 UA 类别 / 是否带 `cf_clearance` /
/// method，绝不含 UA 全文或 cookie 值）。挑战异常自身没有 response（见
/// [CloudflareException]），这里补记 `status=403` 与 `cfMitigated=true`：该异常
/// 只在响应 403 且 `cf-mitigated: challenge` 时由拦截器产生，二者是定义保证的。
Res<T>? _cloudflareChallengeRes<T>(
  Object error, {
  required String scope,
  String diag = '',
}) {
  final challenge = _cloudflareChallengeOf(error);
  if (challenge == null) return null;
  LogManager.addLog(
    LogLevel.warning,
    scope,
    'kind=challenge url=${challenge.url} status=403 cfMitigated=true'
        '${diag.isEmpty ? '' : ' $diag'}',
  );
  return Res<T>.error(
    OnlineSourceErrorHints.nhentaiChallenge,
    errorCode: ResErrorCode.network,
    statusCode: 403,
  );
}

class NhentaiNetwork {
  factory NhentaiNetwork() => _cache ?? (_cache = NhentaiNetwork._create());

  NhentaiNetwork._create();

  /// 测试入口：注入 [get] 行为，或给 `get` / `post` 注入一个不触网的 [Dio]。
  ///
  /// - [get] 非空时 [get] 方法整体走它（既有夹具用法不变）；
  /// - [dio] 非空时 [get] / [post] 用该 Dio 发请求并**跳过 [init]**：测试环境
  ///   没有真实的 `SingleInstanceCookieJar` 与 appdata 设置，走 init 会去读写
  ///   真实 jar、并覆盖注入的 Dio。
  @visibleForTesting
  NhentaiNetwork.forTesting({
    Future<Res<String>> Function(String url)? get,
    Dio? dio,
  })  : _getOverride = get,
        _dioOverride = dio;

  Future<Res<String>> Function(String url)? _getOverride;

  /// 测试注入的 Dio（生产为 null）。见 [NhentaiNetwork.forTesting]。
  Dio? _dioOverride;

  /// `get` / `post` 实际使用的客户端：测试注入优先，否则用 [init] 建好的实例。
  Dio get _client => _dioOverride ?? dio;

  static NhentaiNetwork? _cache;

  SingleInstanceCookieJar? cookieJar;

  bool logged = false;

  String baseUrl = "https://nhentai.net";

  /// 从 /api/v2/cdn 动态获取的缩略图 CDN 服务器前缀，避免硬编码子域名。
  String? _cdnServer;

  late Dio dio;

  /// 把 UA 归类成日志标签（`webUA` / `webview` / `dart`）；**绝不输出 UA 全文**。
  ///
  /// - `webUA`：内置 Chrome 桌面 UA（`appdata.implicitData[3]` 的默认值）；
  /// - `webview`：WebView 登录/过盾抓到的真实浏览器 UA；
  /// - `dart`：空 UA 或 Dart 默认 UA。
  ///
  /// 回滚后（114 §10，2026-12-15 真机对比）内置 nhentai 请求**不再显式设
  /// User-Agent**，正常请求由 Dart `HttpClient` 默认发 `Dart/3.x (dart:io)` →
  /// 日志应是 `dart`；只有旧设备 jar 里还残留 `cf_clearance`、
  /// `CloudflareInterceptor` 按公共逻辑用 `implicitData[3]` 覆盖请求 UA 时，
  /// 才会出现 `webUA` / `webview`。日志只打类别，不打全文。
  static String uaSourceOf(String ua) {
    final trimmed = ua.trim();
    if (trimmed.isEmpty || trimmed.startsWith('Dart/')) return 'dart';
    if (trimmed == webUA) return 'webUA';
    return 'webview';
  }

  Future<void> init() async {
    cookieJar = SingleInstanceCookieJar.instance;
    _syncLoggedFromJar();
    dio = logDio(BaseOptions(
      headers: {
        // ⚠️ 回滚（114 §10，2026-12-15 真机对比）：这里**只保留旧版三个头**，
        // 不要再加 `User-Agent` / `Sec-Fetch-*` / `Upgrade-Insecure-Requests` /
        // `sec-ch-ua*`。同一时段、同一节点、同一 URL `/g/507064/`：旧版（本三头 +
        // Dart 默认 UA）能打开，新版显式浏览器 UA + 浏览器头反被 CF 403 挑战
        // （`api/v2/*` 却通过）。浏览器头与 Dart HttpClient 的 TLS/HTTP1.1 指纹
        // 不匹配，至少在没有可靠浏览器指纹前不要再加；防回归见 114 §10.4。
        "Accept":
            "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7",
        "Accept-Language": "zh-CN,zh-TW;q=0.9,zh;q=0.8,en-US;q=0.7,en;q=0.6",
        "Referer": "$baseUrl/",
      },
      validateStatus: (i) => i == 200 || i == 301 || i == 302 || i == 308,
    ));
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      if (!ComicSourceSettings.fromSettings(appdata.settings)
          .isEnabled('nhentai')) {
        handler.reject(DioException(requestOptions: options, error: '漫画源已停用'));
      } else {
        handler.next(options);
      }
    }));
    dio.interceptors.add(CookieManagerSql(cookieJar!));
    dio.interceptors.add(CloudflareInterceptor());
    // 链尾只做请求留痕，**不改写任何请求头**：`[NH Request]` 记录实际发出的
    // header 名、UA 类别（`dart`/`webUA`/`webview`）与是否带 `cf_clearance`。
    // 放在链尾的原因：CookieManagerSql 已写入 `cookie`、CloudflareInterceptor 已按
    // 旧 clearance 决定是否回填 UA、调用方 extraHeaders 已合并，日志才能自证
    // 「回滚后的请求形态」。拦截器 onRequest 顺序：MyLogInterceptor → 源开关 →
    // CookieManagerSql → CloudflareInterceptor → 本拦截器。
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      _logNhRequest(options);
      handler.next(options);
    }));
  }

  /// 用 cookie jar 里的 JWT 校准 [logged]。
  ///
  /// nhentai 新版用 JWT：登录后下发 `access_token` + `refresh_token`（不再是旧版
  /// Django session 的 `sessionid`），任一非空即视为已登录——**jar 是唯一事实来源**。
  ///
  /// 为什么不能只在 [init] 里判一次：
  /// - [init] 只在 `cookieJar == null` 时被调用。登录页 `_prepare` 为了确保 jar
  ///   就绪会先调 [init]，随后又把 `logged` **还原成进入前的值**（那次读取旧 jar
  ///   不算本次登录）。若用户随后取消登录，进程内就留下「jar 里有 token，但
  ///   logged 仍为 false」的错位状态；
  /// - 之后 `cookieJar != null`，[get] / [getFavorites] 都不会再走 [init]，于是
  ///   收藏列表被直接判成未登录、详情页收藏态恒为 false。用户看到的就是「明明
  ///   登录了，有时却像没登录」。
  ///
  /// 所以所有依赖 [logged] 的入口在用之前都先校准一次，而不是信任一次性的赋值。
  void _syncLoggedFromJar() {
    final jar = cookieJar;
    if (jar == null) {
      logged = false;
      return;
    }
    logged = jar.loadForRequest(Uri.parse(baseUrl)).any((cookie) =>
        (cookie.name == 'access_token' || cookie.name == 'refresh_token') &&
        cookie.value.isNotEmpty);
  }

  /// 退出登录：清除新版 JWT token cookie（access_token + refresh_token）。
  ///
  /// - 返回可 await 的 Future：调用方必须等它结束才报"已退出"；
  /// - 删除落在根路径 `/`：[CookieJarSql.delete] 严格按 path 精确匹配，而
  ///   baseUrl 自身的 path 为空，写库时 Cookie 默认落在 `/`，用不带 `/` 的 Uri 删不到；
  /// - jar 未绑定时取应用初始化好的共享 jar（只取用，不新建或重置整个库）；
  ///   确实没有可用 jar 时抛错，由调用方显示"退出失败"，不静默谎报已退出。
  Future<void> logout() async {
    logged = false;
    final jar = cookieJar ?? SingleInstanceCookieJar.instance;
    if (jar == null) {
      throw StateError('Cookie 存储尚未初始化，无法退出登录');
    }
    // 保持未初始化状态：只绑定 jar 会让下次请求跳过尚未完成的 Dio 初始化。
    final uri = Uri.parse(baseUrl).replace(path: '/');
    jar.delete(uri, 'access_token');
    jar.delete(uri, 'refresh_token');
  }

  /// 从 cookieJar 读取 CSRF token。
  ///
  /// Django 以 `csrftoken` cookie（非 httpOnly）下发 CSRF token，在
  /// `getComicInfo` 的 script 解析失败时作为 fallback，确保收藏操作有 token。
  String getCsrfToken() {
    if (cookieJar == null) return '';
    final cookies = cookieJar!.loadForRequest(Uri.parse(baseUrl));
    try {
      return cookies.firstWhere((c) => c.name == 'csrftoken').value;
    } catch (_) {
      return '';
    }
  }

  /// Stable account identity for modal operations.  The source's token field
  /// can remain unchanged while the persisted JWT or CSRF cookie changes.
  String get identitySnapshot {
    final jar = cookieJar;
    if (jar == null) return '';
    final values = jar
        .loadForRequest(Uri.parse(baseUrl))
        .where((cookie) => const {
              'access_token',
              'refresh_token',
              'csrftoken',
            }.contains(cookie.name))
        .map((cookie) => '${cookie.name}=${cookie.value}')
        .toList()
      ..sort();
    return sha256
        .convert(utf8.encode(jsonEncode([baseUrl, values])))
        .toString();
  }

  /// 用 refresh_token 刷新 access_token（JWT 过期时调用）。
  /// 返回新 access_token，失败返回空字符串。
  Future<String> _refreshAccessToken() async {
    if (cookieJar == null) return '';
    final cookies = cookieJar!.loadForRequest(Uri.parse(baseUrl));
    String refreshToken = '';
    try {
      refreshToken = cookies.firstWhere((c) => c.name == 'refresh_token').value;
    } catch (_) {
      return '';
    }
    if (refreshToken.isEmpty) return '';

    try {
      final res = await post('$baseUrl/api/v2/auth/refresh', {
        'refresh_token': refreshToken,
      });
      if (res.error) return '';
      final json = const JsonDecoder().convert(res.data);
      final newAccessToken = json['access_token'] as String?;
      if (newAccessToken == null || newAccessToken.isEmpty) return '';

      // 更新 cookieJar 里的 access_token cookie
      final uri = Uri.parse(baseUrl);
      final newCookie = Cookie('access_token', newAccessToken)
        ..domain = uri.host
        ..path = '/'
        ..httpOnly = true;
      cookieJar!.saveFromResponse(uri, [newCookie]);

      // 若响应包含新 refresh_token，也更新
      final newRefreshToken = json['refresh_token'] as String?;
      if (newRefreshToken != null && newRefreshToken.isNotEmpty) {
        final refreshCookie = Cookie('refresh_token', newRefreshToken)
          ..domain = uri.host
          ..path = '/'
          ..httpOnly = true;
        cookieJar!.saveFromResponse(uri, [refreshCookie]);
      }

      return newAccessToken;
    } catch (e) {
      LogManager.addLog(LogLevel.error, 'TokenRefresh', 'Failed: $e');
      return '';
    }
  }

  /// 从 /api/v2/cdn 动态取 CDN 服务器前缀，结果缓存在 [_cdnServer]。
  /// API 文档明确禁止硬编码子域名，CDN 服务器列表可能变动。
  Future<void> _fetchCdnServer() async {
    if (_cdnServer != null) return;
    try {
      // CDN 端点是公开的，不需要认证
      final res = await get('$baseUrl/api/v2/cdn');
      if (!res.error) {
        final data = const JsonDecoder().convert(res.data);
        // 实际响应字段名是 thumb_servers（用于缩略图），不是 servers
        final servers =
            (data['thumb_servers'] as List?) ?? (data['servers'] as List?);
        if (servers != null && servers.isNotEmpty) {
          _cdnServer = (servers.first as String).replaceAll(RegExp(r'/$'), '');
        }
      }
    } catch (_) {}
    // 若请求失败，回退到已知的 CDN 地址（历史观测值，作为兜底）
    _cdnServer ??= 'https://t.nhentai.net';
  }

  /// 从 cookieJar 读取 access_token 值。
  String _getAccessToken() {
    final jar = cookieJar;
    if (jar == null) return '';
    final cookies = jar.loadForRequest(Uri.parse(baseUrl));
    try {
      return cookies.firstWhere((c) => c.name == 'access_token').value;
    } catch (_) {
      return '';
    }
  }

  /// 查询 v2 收藏态：`GET /api/v2/galleries/{id}/favorite`（Check Favorite）。
  ///
  /// 依据（`docs/API/nhentai.json`，nhentai OpenAPI 2.0.0+e6c54d1，2026-12-15 抓取；
  /// 摘要见 `docs/API/README.md`）：该接口需 `Authorization: User <token>`，响应 `FavoriteResponse`
  /// `{ "favorited": bool, "num_favorites": int|null }`；限速 15/min/user，未授权
  /// 与超限分别为 401/429。真机日志已证明 `api/v2/*` 不被 CF 挑战（114 §10），
  /// 且同一 `Authorization` 头的 `favorites`/`favorite` 请求成功（114 §11）。
  ///
  /// 返回 `value == null` 表示「不可用」（未登录/无 token/非数字 id/请求失败/
  /// 解析失败），调用方回退 HTML 按钮解析；`note` 只用于 `[NH Favorite]` 日志
  /// （`true`/`false`/`unavailable(...)`），绝不包含 token 或响应原文。
  Future<({bool? value, String note})> _queryFavoriteFromApi(String id) async {
    // v2 路径参数是 integer；非数字 id 不发请求，避免 422 噪音。
    if (!RegExp(r'^\d+$').hasMatch(id)) {
      return (value: null, note: 'unavailable(non-numeric-id)');
    }
    final token = _getAccessToken();
    if (token.isEmpty) {
      return (value: null, note: 'unavailable(no-token)');
    }
    final res = await get(
      '$baseUrl/api/v2/galleries/$id/favorite',
      {'Authorization': 'User $token'},
    );
    if (res.error) {
      final status = res.statusCode;
      return (
        value: null,
        note: status == null
            ? 'unavailable(error)'
            : 'unavailable(http-$status)',
      );
    }
    try {
      final json = const JsonDecoder().convert(res.data);
      final raw = json is Map ? json['favorited'] : null;
      if (raw is bool) return (value: raw, note: '$raw');
      // 文档是 bool；兼容 0/1 形态（旧实现或中间层可能给整数）。
      if (raw is num) {
        final value = raw != 0;
        return (value: value, note: '$value');
      }
      return (value: null, note: 'unavailable(invalid)');
    } catch (_) {
      return (value: null, note: 'unavailable(invalid)');
    }
  }

  /// 日志用：本次 `/g/{id}/` 请求会带哪些 cookie **名**（绝不含值）。
  ///
  /// `CookieManagerSql` 用同一个 jar + 同一个 URI 组装 `cookie` 头，所以这里列出
  /// 的名字就是详情请求实际携带的名字；用于核实 `/g/` 是否带 `access_token`。
  String _cookieNamesForLog(Uri uri) {
    final jar = cookieJar;
    if (jar == null) return '[]';
    try {
      final names = jar
          .loadForRequest(uri)
          .map((cookie) => cookie.name)
          .toSet()
          .toList()
        ..sort();
      return '[${names.join(', ')}]';
    } catch (_) {
      return '[?]';
    }
  }

  /// 本次请求是否会带 `cf_clearance`（只看 cookie 名与非空，不读出值）。
  ///
  /// `CookieManagerSql` 发请求时按同一个 jar 的 `loadForRequest` 取 cookie，
  /// 所以这里的判断与真实请求头一致。回滚后登录成功会清掉 jar 里的 clearance
  /// （114 §10），正常请求应为 `false`；日志里 `true` 即旧值残留。
  bool _hasCfClearanceCookie(Uri uri) {
    final jar = cookieJar;
    if (jar == null) return false;
    return jar.loadForRequest(uri).any(
        (cookie) => cookie.name == 'cf_clearance' && cookie.value.isNotEmpty);
  }

  /// 失败/挑战日志用的请求 UA 类别，口径与真实发出时一致（按拦截器顺序）：
  /// 1. jar 带 `cf_clearance` 时，`CloudflareInterceptor` 会把 UA 覆盖为
  ///    `appdata.implicitData[3]`（回滚后登录不保留 clearance，这是旧值残留的
  ///    过渡形态；`implicitData[3]` 为空时实际 UA 为空 → 归 `dart`）；
  /// 2. 否则调用方显式 `user-agent`（`extraHeaders` / `headers`）生效；
  /// 3. 都没有时 Dart `HttpClient` 默认发 `Dart/3.x (dart:io)` → `dart`。
  ///
  /// 链尾 `[NH Request]` 直接读 `RequestOptions` 里的实际头，不走本函数。
  String _effectiveRequestUaSource(String url, Map<String, String>? headers) {
    try {
      final uri = Uri.tryParse(url);
      if (uri != null && _hasCfClearanceCookie(uri)) {
        final implicit = appdata.implicitData;
        return uaSourceOf(implicit.length > 3 ? implicit[3] : '');
      }
    } catch (_) {
      // 读 jar 失败：请求不会带 clearance，也就不会触发 CF 拦截器回填 UA。
    }
    if (headers != null) {
      for (final entry in headers.entries) {
        if (entry.key.toLowerCase() == 'user-agent') {
          return uaSourceOf(entry.value);
        }
      }
    }
    return 'dart';
  }

  /// 请求诊断片段：仅 UA 类别与是否带 `cf_clearance`（绝不含 UA 全文/cookie 值）。
  ///
  /// [ua] 必须是实际请求 UA 的类别（`dart` / `webUA` / `webview`）：请求日志取
  /// `RequestOptions` 头，失败/挑战日志取 [_effectiveRequestUaSource]。
  /// 诊断读取失败（如 jar 已关闭）不能影响请求或错误归类：读 jar 异常时 `cf`
  /// 记 `unknown`，`ua` 照常输出。
  String _requestDiag(String url, {required String ua}) {
    bool cf;
    try {
      final uri = Uri.tryParse(url);
      cf = uri != null && _hasCfClearanceCookie(uri);
    } catch (_) {
      return 'ua=$ua cf=unknown';
    }
    return 'ua=$ua cf=$cf';
  }

  /// 请求头诊断片段：只输出实际携带的 header 名（小写、排序），**绝不输出值**。
  ///
  /// 回滚后（114 §10）不再发 `Sec-Fetch-*` / `Upgrade-Insecure-Requests` /
  /// `sec-ch-ua*`，因此删除了 `secFetch=` / `upgradeInsecure=` / `acceptLang=` /
  /// `chUa=` 等摘要字段；保留 `headers=[...]` 让真机日志直接确认当前请求头集合
  /// ——正常页面请求应为 `accept, accept-language, cookie, referer`（无
  /// `user-agent`，除非旧 clearance 让 CF 拦截器回填）。cookie / authorization
  /// 只出现名字，绝不出现值。
  String _requestHeadersDiag(Map<String, dynamic> headers) {
    final keys =
        headers.keys.map((key) => key.toLowerCase()).toSet().toList()..sort();
    return 'headers=[${keys.join(', ')}]';
  }

  /// 请求前留痕（INFO，每条请求一行）：URL（脱敏）、UA 类别、是否带
  /// `cf_clearance`、method 与实际 header 名。
  ///
  /// 在请求拦截器链尾调用（见 [init]），记录的是最终会发出的 header：回滚后
  /// 不再改写请求头，这里只负责观测。`ua` 取 `RequestOptions` 里实际的
  /// `user-agent` 头归类；没有该头时 Dart `HttpClient` 发默认 UA，记 `dart`。
  void _logNhRequest(RequestOptions options) {
    final url = options.uri.toString();
    final ua = uaSourceOf('${options.headers['user-agent'] ?? ''}');
    LogManager.addLog(
      LogLevel.info,
      'NH Request',
      'nh request url=${_nhRedactedUrl(url)} ${_requestDiag(url, ua: ua)} '
          'method=${options.method} ${_requestHeadersDiag(options.headers)}',
    );
  }

  /// 非挑战失败留痕（WARNING）：原始异常已由 MyLogInterceptor 写入 `Network`
  /// 日志；这里补 status、`cf-mitigated` 头是否存在与 UA/clearance 类别，用于
  /// 区分「被挑战（403 + cf-mitigated）」与「普通 403/5xx/传输失败」。
  ///
  /// [ua] 由调用方按 [_effectiveRequestUaSource] 给出，与实际发出时同口径。
  void _logNhFailure(String method, String url, Object error, String ua) {
    final dioError = error is DioException ? error : null;
    final response = dioError?.response;
    final cfMitigatedHeader = response?.headers['cf-mitigated'];
    final cfMitigated =
        cfMitigatedHeader != null && cfMitigatedHeader.isNotEmpty;
    final status = response?.statusCode;
    final type = dioError?.type.name ?? error.runtimeType.toString();
    LogManager.addLog(
      LogLevel.warning,
      'NH Request',
      'nh fail url=${_nhRedactedUrl(url)} status=${status ?? 'unknown'} '
          'cfMitigated=$cfMitigated ${_requestDiag(url, ua: ua)} method=$method '
          'type=$type',
    );
  }

  Future<Res<String>> get(String url,
      [Map<String, String>? extraHeaders]) async {
    if (_getOverride != null) return _getOverride!(url);
    if (cookieJar == null && _dioOverride == null) {
      await init();
    }
    // 请求前校准登录态：登录页准备阶段会把 logged 还原成进入前的值，
    // 只靠 init() 一次性判定会留下「jar 有 token 但 logged=false」（见该方法注释）。
    _syncLoggedFromJar();
    // 失败/挑战日志用的实际请求 UA 类别（链尾请求日志直接读 RequestOptions 头）。
    final ua = _effectiveRequestUaSource(url, extraHeaders);
    // 请求日志（ua/cf + 实际 header 名）由链尾拦截器在真正发出时写入，见 [init]。
    try {
      var res = await _client.get<String>(
        url,
        options: Options(
          followRedirects: false,
          headers: extraHeaders,
        ),
      );
      if (res.statusCode == 301 ||
          res.statusCode == 302 ||
          res.statusCode == 308) {
        final location = res.headers["Location"]?.first ??
            res.headers["location"]?.first ??
            "";
        // Location 可能是绝对 URL 或相对路径。
        // 不能用 Uri.replace(path:) —— 它会把 ? 当 path 字符 encode 成 %3F。
        final origin = Uri.parse(url).origin;
        final target =
            location.startsWith('http') ? location : '$origin$location';
        return get(target, extraHeaders);
      }
      // 成功响应也带上状态码：调用方（详情/图片解析）要在日志里写真实 status。
      return Res(res.data, statusCode: res.statusCode);
    } catch (e) {
      // CF 人机验证先归类：它不是传输失败，不能落到 describeNetworkError
      // 的「服务端返回异常状态」分支（详见 [_cloudflareChallengeRes]）。
      // 挑战日志补 method/ua/cf 诊断；CloudflareException 无 response，status 与
      // cfMitigated 由异常定义保证（见 [_cloudflareChallengeRes]）。
      final challenge = _cloudflareChallengeRes<String>(
        e,
        scope: 'NH Cloudflare',
        diag: 'method=GET ${_requestDiag(url, ua: ua)}',
      );
      if (challenge != null) return challenge;
      // 非挑战失败：补 status / cf-mitigated / UA / clearance 诊断（只打类别）。
      _logNhFailure('GET', url, e, ua);
      // 先看响应本身是否能给出确定结论，再退回通用网络文案。
      if (e is DioException) {
        final response = e.response;
        final status = response?.statusCode;
        // 站点下线旧接口：403 + 纯文本「Use new API …」。这不是权限问题，
        // 必须归为「接口已升级」，否则用户会被引导去换节点/重登。
        if (status == 403 && '${response?.data}'.contains('Use new API')) {
          return const Res.error(
            OnlineSourceErrorHints.nhentaiLegacyEndpoint,
            errorCode: ResErrorCode.unsupported,
            statusCode: 403,
          );
        }
        // 429 的 Retry-After 只做日志（接口文档未证实该头，不承诺等待秒数）。
        if (status == 429) {
          final retryAfter = response?.headers.value('retry-after');
          if (retryAfter != null && retryAfter.trim().isNotEmpty) {
            LogManager.addLog(
              LogLevel.info,
              'NH RateLimit',
              'path=${Uri.tryParse(url)?.path} status=429 '
                  'retryAfter=${retryAfter.trim()}',
            );
          }
        }
        // 拦截器用 `error: '漫画源已停用'` 这类**中文业务拒绝**（不是传输失败）：
        // 原样保留它，不能让 describeNetworkError 拼出一段英文兜底。
        final inner = e.error;
        if (inner is String &&
            inner.trim().isNotEmpty &&
            inner.contains(RegExp(r'[\u4e00-\u9fff]'))) {
          return Res(null,
              errorMessage: inner,
              errorCode: ResErrorCode.network,
              statusCode: status);
        }
      }
      // 传输层失败复用统一中文映射（保留 errorCode network / statusCode），
      // 原始异常仍由 MyLogInterceptor 进日志。
      return Res(null,
          errorMessage: describeNetworkError(e, host: 'nhentai.net'),
          errorCode: ResErrorCode.network,
          statusCode: e is DioException ? e.response?.statusCode : null);
    }
  }

  Future<Res<String>> post(String url, dynamic data,
      [Map<String, String>? headers]) async {
    if (cookieJar == null && _dioOverride == null) {
      await init();
    }
    // 与 get() 对齐：失败/挑战日志用的实际请求 UA 类别；请求日志由链尾拦截器写。
    final ua = _effectiveRequestUaSource(url, headers);
    try {
      var res = await _client.post<String>(url,
          data: data, options: Options(headers: headers));
      return Res(res.data);
    } catch (e) {
      // 与 get() 对齐：CF 挑战归「站点验证页」，不把原始异常直接丢给用户。
      // 收藏/取消收藏的旧版 CSRF 回退走这里，挑战时同样会返回这句提示。
      final challenge = _cloudflareChallengeRes<String>(
        e,
        scope: 'NH Cloudflare',
        diag: 'method=POST ${_requestDiag(url, ua: ua)}',
      );
      if (challenge != null) return challenge;
      _logNhFailure('POST', url, e, ua);
      return Res(null, errorMessage: e.toString());
    }
  }

  /// 详情页推荐位 `div.gallery` → [NhentaiComicBrief]（**容错解析**）。
  ///
  /// 与首页/分类的 `parseNhentaiHomeComic` 字段口径一致（`a > img` 封面、
  /// `div.caption` 标题、`a[href]` 数字 id、`data-tags` 标签），区别只在这份
  /// 详情页 DOM 的容错策略：**任一必需字段缺失时返回 null**，由调用方跳过该
  /// 推荐项，绝不因为一个坏推荐块让整页详情失败（旧实现是 4 处裸 `!`）。
  NhentaiComicBrief? parseComic(Element comicDom) {
    final img = comicDom.querySelector("a > img");
    final cover = img?.attributes["src"] ?? '';
    final caption = comicDom.querySelector("div.caption");
    final id = comicDom.querySelector("a")?.attributes["href"]?.nums ?? '';
    // 推荐项没有可用 id 时无法跳转/下载，直接判坏；封面或标题缺失同样跳过。
    if (id.isEmpty || cover.isEmpty || caption == null) return null;
    final name = caption.text.trim();
    var lang = "Unknown";
    var tags = comicDom.attributes["data-tags"] ?? "";
    if (tags.contains("12227")) {
      lang = "English";
    } else if (tags.contains("6346")) {
      lang = "日本語";
    } else if (tags.contains("29963")) {
      lang = "中文";
    }
    var tagsRes = <String>[];
    for (var tag in tags.split(" ")) {
      if (nhentaiTags[tag] != null) {
        tagsRes.add(nhentaiTags[tag]!);
      }
    }
    return NhentaiComicBrief(name.isEmpty ? id : name, cover, id, lang, tagsRes);
  }

  List<T> removeNullValue<T extends Object>(List<T?> list) {
    while (list.remove(null)) {}
    return List.from(list);
  }

  Future<Res<NhentaiHomePageData>> getHomePage([int? page]) async {
    return getHomePageData(page ?? 1);
  }

  Future<Res<bool>> loadMoreHomePageData(NhentaiHomePageData data) async {
    final res = await getHomePageData(data.page + 1);
    if (res.error) return Res.fromErrorRes(res);
    if (res.data.latestError != null) {
      return Res.fromErrorRes(res.data.latestError!);
    }
    data.latest.addAll(res.data.latest);
    data.page = res.data.page;
    return const Res(true);
  }

  Future<Res<List<NhentaiComicBrief>>> search(String keyword, int page,
      [NhentaiSort sort = NhentaiSort.recent]) async {
    // 改用 v2 API，规避 HTML 抓取 data-tags 属性已消失导致标签/语言全空的问题
    await _fetchCdnServer();
    // 认证依赖 cookie interceptor，不发 Authorization header（access_token 值≠ v2 User Token）
    final res = await get(
      '$baseUrl/api/v2/search'
      '?query=${Uri.encodeComponent(keyword)}&page=$page&sort=${nhentaiSortParam(sort)}',
    );
    if (res.error) return Res.fromErrorRes(res);
    return _parseV2SearchResponse(res.data);
  }

  /// v2 search 响应解析（榜单与关键字搜索共用）。
  Res<List<NhentaiComicBrief>> _parseV2SearchResponse(String data) {
    try {
      final json = const JsonDecoder().convert(data);
      final rawResult = json is List ? json : json['result'];
      if (rawResult is! List) {
        return const Res.error('搜索响应缺少 result 数组',
            errorCode: ResErrorCode.parse);
      }
      final items = rawResult
          .whereType<Map<String, dynamic>>()
          .map(_parseV2GalleryItem)
          .whereType<NhentaiComicBrief>()
          .where((comic) => comic.id.isNotEmpty)
          .toList();
      if (rawResult.isNotEmpty && items.isEmpty) {
        return const Res.error('搜索响应非空但无有效条目', errorCode: ResErrorCode.parse);
      }
      final numPages =
          json is Map ? int.tryParse('${json['num_pages']}') ?? 1 : 1;
      return Res(items, subData: numPages);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res.error("Failed to Parse Data: $e",
          errorCode: ResErrorCode.parse);
    }
  }

  /// 热门榜单：空关键词 + 四种热门排序，走 `/api/v2/search`。
  ///
  /// 这是**榜单**语义，与首页 Popular 推荐块是两件事：首页 Popular 不冒充榜期。
  /// [sort] 必须是四种热门排序之一；传入 [NhentaiSort.recent] 属调用方错误。
  Future<Res<List<NhentaiComicBrief>>> getPopularRanking(
    NhentaiSort sort,
    int page,
  ) async {
    if (sort == NhentaiSort.recent) {
      return const Res.error('榜单不支持"最新"排序',
          errorCode: ResErrorCode.invalidArgument);
    }
    return search('', page, sort);
  }

  /// 语言分类：单个 `language:<lang>` 查询（**不把三种语言拼成一个字符串**）。
  Future<Res<List<NhentaiComicBrief>>> getLanguageComics(
    NhentaiLanguage language,
    int page, {
    NhentaiSort sort = NhentaiSort.recent,
  }) {
    return search('language:${language.tag}', page, sort);
  }

  /// 本地标签目录的具名搜索：**发送原始词**（不发送中文翻译）。
  ///
  /// 多词 / 标点 / 引号由 [buildNhentaiTagQuery] 统一组装，URI 编码由网络层
  /// 的 `Uri.encodeComponent` 完成。
  Future<Res<List<NhentaiComicBrief>>> searchTag(
    String rawTag,
    int page, {
    NhentaiSort sort = NhentaiSort.recent,
  }) {
    final query = buildNhentaiTagQuery(rawTag);
    if (query == null) {
      return Future.value(
          const Res.error('标签为空', errorCode: ResErrorCode.invalidArgument));
    }
    return search(query, page, sort);
  }

  /// 首页：Popular 推荐块（**仅第一页**）+ 最新列表。
  ///
  /// v2 列表直接提供 tag_ids；HTML 首页已经不再保证提供 data-tags。
  /// Popular 仍来自独立推荐端点，不用榜期搜索代替，也不逐本查详情。
  Future<Res<NhentaiHomePageData>> getHomePageData(int page) async {
    final normalizedPage = page < 1 ? 1 : page;
    await _fetchCdnServer();
    final responses = await Future.wait([
      _getV2List('$baseUrl/api/v2/galleries?page=$normalizedPage'),
      if (normalizedPage == 1) _getHomePopular(),
    ]);
    final latest = responses.first;
    final popular = normalizedPage == 1 ? responses[1] : null;
    return Res(
      NhentaiHomePageData(
        popular?.dataOrNull ?? <NhentaiComicBrief>[],
        latest.dataOrNull ?? <NhentaiComicBrief>[],
        popularError: popular?.error == true ? popular : null,
        latestError: latest.error ? latest : null,
      )..page = normalizedPage,
      subData: responses.first.subData,
    );
  }

  Future<Res<List<NhentaiComicBrief>>> getLatest(int page) async {
    await _fetchCdnServer();
    return _getV2List('$baseUrl/api/v2/galleries?page=$page');
  }

  Future<Res<List<NhentaiComicBrief>>> _getV2List(String url) async {
    final response = await get(url);
    if (response.error) return Res.fromErrorRes(response);
    return _parseV2SearchResponse(response.data);
  }

  Future<Res<List<NhentaiComicBrief>>> _getHomePopular() async {
    // 站点 v2 的热门端点是 `/api/v2/galleries/popular`（返回裸数组）；
    // `/api/v2/popular` 路由不存在，曾经的首探+404/405 回退会让每次首页加载
    // 多一条必失败的请求与 error 日志。直接打正确端点；
    // 429 / 登录 / 网络失败不额外重试（沿用原有语义）。
    return _getV2List('$baseUrl/api/v2/galleries/popular');
  }

  /// 单本随机推荐。
  ///
  /// v2 随机端点已经返回完整标签，不需要再取一次详情页。
  Future<Res<NhentaiComicBrief>> getRandomComic() async {
    await _fetchCdnServer();
    final res = await get('$baseUrl/api/v2/galleries/random');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final json = const JsonDecoder().convert(res.data);
      final comic =
          json is Map<String, dynamic> ? _parseV2GalleryItem(json) : null;
      if (comic == null) {
        return const Res.error('随机推荐未返回有效 id', errorCode: ResErrorCode.parse);
      }
      return Res(comic);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res.error("Failed to Parse Data: $e",
          errorCode: ResErrorCode.parse);
    }
  }

  Future<Res<NhentaiComic>> getComicInfo(String id) async {
    final path = id == "" ? '/random' : '/g/$id/';
    Res<String> res;
    if (id == "") {
      res = await get("$baseUrl/random");
    } else {
      res = await get("$baseUrl/g/$id/");
    }
    if (res.error) {
      return Res.fromErrorRes(res);
    }
    final html = res.data;
    final status = res.statusCode;
    // 200 也可能是年龄门/挑战页/改版页：先分类，非目标页**绝不继续解析**。
    final kind = classifyNhentaiDetailHtml(html);
    if (kind != NhentaiHtmlPageKind.gallery) {
      return _nhPageMismatch<NhentaiComic>(
        scope: 'NH Detail',
        path: path,
        body: html,
        kind: kind,
        status: status,
      );
    }
    try {
      String combineSpans(Element? title) {
        var res = "";
        for (var span in title?.children ?? []) {
          res += span.text;
        }
        return res;
      }

      var document = parse(html);

      // 空 id（/random）分支依赖页面里的真实 gallery id；缺失即结构错误。
      if (id == "") {
        final galleryId =
            document.querySelector("h3#gallery_id")?.text.nums ?? '';
        if (galleryId.isEmpty) {
          return _nhStructureError<NhentaiComic>(
            scope: 'NH Detail',
            path: path,
            body: html,
            reason: 'missing h3#gallery_id',
            status: status,
          );
        }
        id = galleryId;
      }

      final coverImage = document.querySelector("div#cover > a > img");
      final cover = coverImage?.attributes["src"] ?? '';
      if (cover.isEmpty) {
        return _nhStructureError<NhentaiComic>(
          scope: 'NH Detail',
          path: path,
          body: html,
          reason: 'missing div#cover > a > img[src]',
          status: status,
        );
      }

      final titleElement = document.querySelector("h1.title");
      if (titleElement == null) {
        return _nhStructureError<NhentaiComic>(
          scope: 'NH Detail',
          path: path,
          body: html,
          reason: 'missing h1.title',
          status: status,
        );
      }
      var title = combineSpans(titleElement);
      if (title.trim().isEmpty) title = titleElement.text.trim();
      if (title.isEmpty) {
        return _nhStructureError<NhentaiComic>(
          scope: 'NH Detail',
          path: path,
          body: html,
          reason: 'empty h1.title',
          status: status,
        );
      }

      var subTitle = combineSpans(document.querySelector("h2.title"));

      Map<String, List<String>> tags = {};
      for (var field in document.querySelectorAll("div.tag-container")) {
        final fieldName =
            field.firstChild?.text?.removeAllBlank.replaceLast(":", "") ?? "";
        // 分组名取不到时只跳过该组，不整页失败（标签属于附加信息）。
        if (fieldName.isEmpty) continue;
        if (fieldName == "Uploaded") {
          var timeStr = document.querySelector("time")?.attributes["datetime"];
          if (timeStr != null) {
            tags["时间".tl] = [_nhTimeToString(DateTime.parse(timeStr))];
            continue;
          }
        }
        tags[fieldName] = [];
        for (var span in field.querySelectorAll("span.name")) {
          tags[fieldName]!.add(span.text);
        }
      }

      // 收藏态：**以 v2 API 为主来源**（Check Favorite），HTML 按钮文案只作兜底。
      //
      // 2026-12-15 真机（114 §11）：登录后 `/g/` 已能打开，但已收藏/未收藏一律显示
      // 未收藏。浏览器里已收藏条目的按钮文案是 "Unfavorite (1596)"（带收藏数），
      // 不是纯 "Unfavorite"；旧判据 `?.text != "Favorite"`（12-14）在 null 或带计数
      // 的 "Favorite (N)" 下都会误判成已收藏，改 null 安全后又在选择器失效/占位文本
      // 时退化成「全未收藏」。真实 HTML 的按钮结构与文案不可靠（SvelteKit 前端），
      // 因此直接查账号维度的 `favorited`：
      //   GET /api/v2/galleries/{id}/favorite → {favorited: bool, num_favorites}
      // （`Authorization: User <access_token>`；`api/v2/*` 在真机不被 CF 挑战，
      //  同一 token 的 favorite POST / favorites GET 已验证成功，见 114 §10/§11）。
      // 未登录、401/429、解析失败等只影响收藏态，绝不阻断详情页：回退 HTML 前缀判定。
      final favoriteButton = document.querySelector("button#favorite");
      final favoriteSpan = document.querySelector("button#favorite > span.text");
      final hasBtn = favoriteButton != null;
      final hasSpanText = favoriteSpan != null;
      final spanText = favoriteSpan?.text.trim();
      final buttonText = favoriteButton?.text.trim();
      // span.text 优先；它缺失或为空时退回整个按钮文本（真实按钮可能把计数/文案
      // 直接放在 button 内，而不是 span.text 里）。未知文案由前缀判定返回 null → false。
      final favoriteText = (spanText != null && spanText.isNotEmpty)
          ? spanText
          : buttonText;
      final parsedFavoriteText = _favoriteFromButtonText(favoriteText);
      final htmlFavorite = logged && parsedFavoriteText == true;

      ({bool? value, String note}) apiFavorite =
          (value: null, note: 'unavailable(error)');
      try {
        apiFavorite = await _queryFavoriteFromApi(id);
      } catch (_) {
        // 收藏态是辅助信息：v2 查询异常不能阻断详情页打开。
      }
      final favorite = apiFavorite.value ?? htmlFavorite;
      final favoriteSource = apiFavorite.value != null ? 'api' : 'html';

      // 每个详情解析一条 INFO，供下次真机日志定案：
      // - hasBtn/hasSpanText/text：选择器与文案是否还匹配；
      // - apiFavorited/source：v2 是否可用、最终采用谁；
      // - cookieNames：`/g/` 请求实际会带的 cookie 名（核实 token 是否随 HTML 请求发出）。
      // 只输出短字段；选择器判不出文案时附截断后的按钮 HTML（≤200 字符），
      // 不含 cookie/token 值与整页 HTML。
      final selectorUnclear =
          hasBtn && (!hasSpanText || parsedFavoriteText == null);
      final buttonHtmlDiag = selectorUnclear
          ? ' btnHtml=${_nhLogShortText(favoriteButton.outerHtml, max: 200)}'
          : '';
      LogManager.addLog(
        LogLevel.info,
        'NH Favorite',
        'id=$id logged=$logged hasBtn=$hasBtn hasSpanText=$hasSpanText '
            'text=${_nhLogShortText(favoriteText)} htmlFavorite=$htmlFavorite '
            'apiFavorited=${apiFavorite.note} source=$favoriteSource '
            'cookieNames=${_cookieNamesForLog(Uri.parse('$baseUrl/g/$id/'))}'
            '$buttonHtmlDiag',
      );

      final previews =
          parseNhentaiPreviews(html, Uri.parse('$baseUrl/g/$id/'));
      final thumbnails =
          previews.entries.map((e) => e.thumbnail?.toString() ?? '').toList();

      // 推荐区结构异常只跳过坏条目（旧实现一个坏块就让整页失败）。
      final recommendations = <NhentaiComicBrief>[];
      for (var comic in document.querySelectorAll("div.gallery")) {
        final parsed = parseComic(comic);
        if (parsed != null) recommendations.add(parsed);
      }
      String token = "";
      try {
        var script = document
            .querySelectorAll("script")
            .firstWhere((element) => element.text.contains("csrf_token"))
            .text;
        token = script.split("csrf_token: \"")[1].split("\",")[0];
      } catch (e) {
        // ignore
      }
      // Fallback：script 解析失败时从 cookie jar 读 csrftoken cookie。
      // Django 同时以非 httpOnly cookie 下发 CSRF token，jar 里一定有。
      if (token.isEmpty) token = getCsrfToken();

      return Res(NhentaiComic(id, title, subTitle, cover, tags, favorite,
          thumbnails, recommendations, token)
        ..previews = previews);
    } catch (e, s) {
      LogManager.addLog(
        LogLevel.error,
        'NH Detail',
        'parse failed path=$path status=${status ?? 'unknown'} '
            'len=${html.length} head=${_nhBodyHead(html)}\n$e\n$s',
      );
      return Res(null,
          errorMessage: OnlineSourceErrorHints.nhentaiStructureChanged,
          errorCode: ResErrorCode.parse,
          statusCode: status);
    }
  }

  Future<Res<List<NhentaiComment>>> getComments(String id) async {
    // nhentai 已废弃旧的 /api/gallery/{id}/comments（返回 403 + "Use new API"）。
    // 新 API：GET /api/v2/galleries/{id}/comments，返回 {result:[...], num_pages, ...}。
    var res = await get("$baseUrl/api/v2/galleries/$id/comments");
    if (res.error) {
      return Res.fromErrorRes(res);
    }
    try {
      var json = const JsonDecoder().convert(res.data);
      // v2 把评论数组包在 result 字段里（旧版是裸数组），做兼容取值。
      var list = json is Map ? (json["result"] as List? ?? const []) : json;
      var comments = <NhentaiComment>[];
      for (var c in list) {
        var avatar = c["poster"]?["avatar_url"]?.toString() ?? "";
        // avatar_url 可能已是完整 URL，也可能是相对路径，后者才拼 CDN 前缀。
        if (avatar.isNotEmpty && !avatar.startsWith("http")) {
          avatar = "https://i3.nhentai.net/$avatar";
        }
        comments.add(NhentaiComment(
            c["poster"]?["username"]?.toString() ?? "",
            avatar,
            c["body"]?.toString() ?? "",
            (c["post_date"] as num?)?.toInt() ?? 0));
      }
      return Res(comments);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res(null,
          errorMessage: "Failed to Parse Data: $e",
          errorCode: ResErrorCode.parse);
    }
  }

  Future<Res<List<String>>> getImages(String id) async {
    final path = '/g/$id/1/';
    var res = await get("$baseUrl$path");
    if (res.error) {
      return Res.fromErrorRes(res);
    }
    final html = res.data;
    final status = res.statusCode;
    // 读图页同样可能落到年龄门/挑战页；先分类，非目标页不解析。
    final kind = classifyNhentaiReaderHtml(html);
    if (kind != NhentaiHtmlPageKind.gallery) {
      return _nhPageMismatch<List<String>>(
        scope: 'NH Reader',
        path: path,
        body: html,
        kind: kind,
        status: status,
      );
    }
    try {
      var document = parse(html);

      // 安全查找带 media_id 的读图脚本；找不到即结构变化（旧实现会抛 StateError）。
      String? script;
      for (var element in document.querySelectorAll("script")) {
        if (element.text.contains("media_id")) {
          script = element.text;
          break;
        }
      }
      if (script == null) {
        return _nhStructureError<List<String>>(
          scope: 'NH Reader',
          path: path,
          body: html,
          reason: 'missing media_id script',
          status: status,
        );
      }

      final dynamic decoded;
      try {
        decoded = json.decode(json.decode(script)["body"]);
      } catch (error) {
        // 脚本内容不是预期 JSON：归解析失败（页面结构变化），不是网络问题。
        return _nhStructureError<List<String>>(
          scope: 'NH Reader',
          path: path,
          body: html,
          reason: 'invalid gallery script json: $error',
          status: status,
        );
      }

      var image = document.querySelector("#image-container > a > img");
      var url = image?.attributes["src"] ?? '';
      if (url.isEmpty) {
        return _nhStructureError<List<String>>(
          scope: 'NH Reader',
          path: path,
          body: html,
          reason: 'missing #image-container > a > img[src]',
          status: status,
        );
      }

      final pages = decoded is Map ? decoded["pages"] : null;
      if (pages is! List) {
        return _nhStructureError<List<String>>(
          scope: 'NH Reader',
          path: path,
          body: html,
          reason: 'missing pages array',
          status: status,
        );
      }

      String baseUrl = url.split('/galleries')[0];

      var images = <String>[];
      for (var page in pages) {
        final pagePath = page is Map ? page["path"]?.toString() ?? '' : '';
        if (pagePath.isEmpty) continue;
        images.add("$baseUrl/$pagePath");
      }
      if (images.isEmpty) {
        return _nhStructureError<List<String>>(
          scope: 'NH Reader',
          path: path,
          body: html,
          reason: 'no usable page paths',
          status: status,
        );
      }

      return Res(images);
    } catch (e, s) {
      LogManager.addLog(
        LogLevel.error,
        'NH Reader',
        'parse failed path=$path status=${status ?? 'unknown'} '
            'len=${html.length} head=${_nhBodyHead(html)}\n$e\n$s',
      );
      return Res(null,
          errorMessage: OnlineSourceErrorHints.nhentaiStructureChanged,
          errorCode: ResErrorCode.parse,
          statusCode: status);
    }
  }

  // ── v2 收藏列表（带 token 刷新）──────────────────────────────────────
  Future<Res<List<NhentaiComicBrief>>> getFavorites(int page) async {
    if (cookieJar == null && _dioOverride == null) await init();
    // 校准登录态：cookieJar 可能早已就绪，单靠 init() 的一次性判定会漏掉
    // 「登录页准备后取消」留下的错位状态（见 [_syncLoggedFromJar]）。
    _syncLoggedFromJar();
    if (!logged) {
      return const Res(null,
          errorMessage: 'login required',
          errorCode: ResErrorCode.loginRequired);
    }
    await _fetchCdnServer();

    // 首次尝试
    final token = _getAccessToken();
    if (token.isEmpty) {
      return const Res(null,
          errorMessage: 'login required',
          errorCode: ResErrorCode.loginRequired);
    }

    final res = await get(
      '$baseUrl/api/v2/favorites?page=$page',
      {'Authorization': 'User $token'},
    );

    // 若401，尝试刷新 token 后重试一次
    if (res.error &&
        res.errorMessage != null &&
        res.errorMessage!.contains('401')) {
      final newToken = await _refreshAccessToken();
      if (newToken.isEmpty) {
        return const Res(null, errorMessage: 'Token expired, please re-login');
      }
      final retryRes = await get(
        '$baseUrl/api/v2/favorites?page=$page',
        {'Authorization': 'User $newToken'},
      );
      if (retryRes.error) return Res.fromErrorRes(retryRes);
      return _parseFavoritesV2(retryRes.data);
    }

    if (res.error) return Res.fromErrorRes(res);
    return _parseFavoritesV2(res.data);
  }

  /// 解析 v2 favorites 响应
  Res<List<NhentaiComicBrief>> _parseFavoritesV2(String data) {
    return _parseV2SearchResponse(data);
  }

  /// v2 GalleryListItem → NhentaiComicBrief
  NhentaiComicBrief? _parseV2GalleryItem(Map<String, dynamic> e) {
    return parseNhentaiV2Gallery(
      e,
      cdnServer: _cdnServer ?? 'https://t.nhentai.net',
    );
  }

  // ── v2 收藏/取消收藏（替代旧版 /api/gallery/{id}/favorite）────────────────
  Future<Res<bool>> favoriteComic(String id, String token) async {
    final accessToken = _getAccessToken();
    if (accessToken.isNotEmpty) {
      try {
        final res = await dio.post<String>(
          '$baseUrl/api/v2/galleries/$id/favorite',
          options: Options(
            validateStatus: (s) => s != null && s < 500,
            headers: {'Authorization': 'User $accessToken'},
          ),
        );
        if (res.statusCode == 200) return const Res(true);
      } catch (_) {}
    }
    // 旧版 CSRF fallback
    final res = await post('$baseUrl/api/gallery/$id/favorite', null, {
      'Referer': '$baseUrl/g/$id',
      'X-Csrftoken': token,
      'X-Requested-With': 'XMLHttpRequest',
    });
    return res.error ? Res.fromErrorRes(res) : const Res(true);
  }

  Future<Res<bool>> unfavoriteComic(String id, String token) async {
    final accessToken = _getAccessToken();
    if (accessToken.isNotEmpty) {
      try {
        final res = await dio.delete<String>(
          '$baseUrl/api/v2/galleries/$id/favorite',
          options: Options(
            validateStatus: (s) => s != null && s < 500,
            headers: {'Authorization': 'User $accessToken'},
          ),
        );
        if (res.statusCode == 200) return const Res(true);
      } catch (_) {}
    }
    // 旧版 CSRF fallback
    final res = await post('$baseUrl/api/gallery/$id/unfavorite', null, {
      'Referer': '$baseUrl/g/$id',
      'X-Csrftoken': token,
      'X-Requested-With': 'XMLHttpRequest',
    });
    return res.error ? Res.fromErrorRes(res) : const Res(true);
  }

  Future<Res<List<NhentaiComicBrief>>> getCategoryComics(
      String path, int page, NhentaiSort sort) async {
    var param = switch (sort) {
      NhentaiSort.recent => '/',
      NhentaiSort.popularToday => '/popular-today',
      NhentaiSort.popularWeek => '/popular-week',
      NhentaiSort.popularMonth => '/popular-month',
      NhentaiSort.popularAll => '/popular'
    };
    var res = await get("$baseUrl$path$param?page=$page");
    if (res.error) {
      return Res.fromErrorRes(res);
    }
    try {
      var document = parse(res.data);

      var comicDoms = document.querySelectorAll("div.gallery");

      var lastPagination = document
          .querySelector("section.pagination > a.last")
          ?.attributes["href"]
          ?.nums;

      if (comicDoms.isEmpty) {
        return const Res([], subData: 0);
      }

      // `parseComic` 返回可空：过滤 null 与空 id（removeNullValue 只去 null）。
      final comics = <NhentaiComicBrief>[];
      for (final comicDom in comicDoms) {
        final parsed = parseComic(comicDom);
        if (parsed != null && parsed.id.isNotEmpty) comics.add(parsed);
      }
      return Res(comics,
          subData: lastPagination == null ? 1 : int.parse(lastPagination));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res(null,
          errorMessage: "Failed to Parse Data: $e",
          errorCode: ResErrorCode.parse);
    }
  }
}

enum NhentaiSort {
  recent(""),
  popularToday("&sort=popular-today"),
  popularWeek("&sort=popular-week"),
  popularMonth("&sort=popular-month"),
  popularAll("&sort=popular");

  final String value;

  const NhentaiSort(this.value);

  /// 旧搜索页选项的兼容解析：只认 `&sort=` 前缀形态。
  ///
  /// 探索**不要**把裸稳定 ID 送进来 —— 用 [nhentaiSortFromOptionId]。
  static NhentaiSort fromValue(String value) {
    switch (value) {
      case "":
        return NhentaiSort.recent;
      case "&sort=popular-today":
        return NhentaiSort.popularToday;
      case "&sort=popular-week":
        return NhentaiSort.popularWeek;
      case "&sort=popular-month":
        return NhentaiSort.popularMonth;
      case "&sort=popular":
        return NhentaiSort.popularAll;
      default:
        final stable = nhentaiSortFromOptionId(value);
        if (stable != null) return stable;
        throw FormatException('不支持的 NH 排序: $value');
    }
  }
}

/// 探索使用的**裸稳定 option ID** → v2 API 的 sort 参数值。
///
/// 实现在纯 Dart 的 `nhentai_explore_options.dart`：这里只做转发，让纯层测试
/// 不必 import 本文件（本文件依赖 Flutter）。
String? nhentaiSortParamForOptionId(String optionId) =>
    nhentaiSortOptionIdToParam[optionId.trim()];

/// 裸稳定 option ID → [NhentaiSort]；未知返回 `null`（不静默回落）。
NhentaiSort? nhentaiSortFromOptionId(String optionId) {
  switch (optionId.trim()) {
    case NhentaiSortOptionIds.recent:
      return NhentaiSort.recent;
    case NhentaiSortOptionIds.popularToday:
      return NhentaiSort.popularToday;
    case NhentaiSortOptionIds.popularWeek:
      return NhentaiSort.popularWeek;
    case NhentaiSortOptionIds.popularMonth:
      return NhentaiSort.popularMonth;
    case NhentaiSortOptionIds.popularAll:
      return NhentaiSort.popularAll;
    default:
      return null;
  }
}

/// [NhentaiSort] → v2 API 的 sort 查询参数值。
String nhentaiSortParam(NhentaiSort sort) {
  switch (sort) {
    case NhentaiSort.recent:
      return 'date';
    case NhentaiSort.popularToday:
      return 'popular-today';
    case NhentaiSort.popularWeek:
      return 'popular-week';
    case NhentaiSort.popularMonth:
      return 'popular-month';
    case NhentaiSort.popularAll:
      return 'popular';
  }
}

/// NH 语言分类。**只允许这三种**，分别生成单个 `language:<tag>` 查询。
enum NhentaiLanguage {
  chinese(NhentaiLanguageIds.chinese, '中文'),
  japanese(NhentaiLanguageIds.japanese, '日本語'),
  english(NhentaiLanguageIds.english, 'English');

  const NhentaiLanguage(this.tag, this.label);

  final String tag;
  final String label;

  static NhentaiLanguage? tryFromId(String id) {
    for (final language in NhentaiLanguage.values) {
      if (language.name == id) return language;
    }
    return null;
  }
}
