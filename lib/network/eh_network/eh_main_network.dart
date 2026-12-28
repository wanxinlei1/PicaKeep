import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'package:picakeep/network/app_dio.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/eh_network/eh_igneous.dart';
import 'package:picakeep/network/eh_network/eh_list_parsing.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/eh_network/eh_site.dart';
import 'eh_search_request.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';
import 'package:picakeep/network/eh_network/js.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/tools/extensions.dart';

// 列表页解析与逐条校验已下沉到纯 Dart 的 `eh_list_parsing.dart`：本文件依赖
// Flutter 与 base.dart，解析留在里面会让纯层测试无法用 `dart test` 运行。
// 这里再导出一次，既有 import 点无需改动。
export 'package:picakeep/network/eh_network/eh_list_parsing.dart';

/// e-hentai / exhentai 站点的全部 HTTP 交互单例。
///
/// 移植自上游 PicaComic 的 `EhNetwork`，按 PicaKeep 网络骨架（logDio +
/// 自实现 CookieJarSql + Res<T>）重写，并解耦了上游对 `ehentai` comic_source
/// 对象的依赖（源注册归 08 计划）。HTML 解析逻辑与容错 try/catch 逐行照搬。
class EhNetwork {
  factory EhNetwork() => _cache ??= EhNetwork._create();

  static EhNetwork? _cache;

  @visibleForTesting
  Dio Function(BaseOptions)? dioFactoryOverride;

  EhNetwork._create() {
    folderNames = List.generate(10, (index) => 'Favorite $index');
    getCookies(true);
  }

  bool get sourceEnabled =>
      ComicSourceSettings.fromSettings(appdata.settings).isEnabled('ehentai');

  /// 收藏夹名（运行期由收藏夹页解析回填；08 接入源后可改为持久化）。
  late List<String> folderNames;

  /// 站点根 URL：settings[20]=='0' 普通站，否则里站（公共契约）。
  ///
  /// 判定收敛到 `eh_site.dart` 的单一来源，避免与搜索入口
  /// （`comic_source/built_in/ehentai.dart`）各自写一份三元表达式后口径漂移。
  String get ehBaseUrl =>
      ehSelectedSiteOrigin(publicSite: ehPublicSiteSelected(appdata.settings[20]));

  /// api.php 地址（随站点切换）。
  String get ehApiUrl =>
      ehSelectedSiteApi(publicSite: ehPublicSiteSelected(appdata.settings[20]));

  /// ehentai 全链路统一 User-Agent：取 Webview 登录时抓到并回填的真实 UA
  /// （appdata.implicitData[3]，默认值即 const webUA）。
  /// 抓 cookie 与后续 API/图片请求必须用同一 UA，否则里站 / imagedispatch
  /// 解密可能因 UA 不一致被风控拒绝。网络层与详情页/阅读器/下载器都应取此值。
  static String get ehUA {
    final ua = appdata.implicitData[3];
    return ua.isNotEmpty ? ua : webUA;
  }

  /// 独立 CookieJar（公共契约铁律：禁用 SingleInstanceCookieJar，避免多源串库）。
  final cookieJar = CookieJarSql(
    '${App.dataPath}${Platform.pathSeparator}comic_source'
    '${Platform.pathSeparator}eh_cookies.db',
  );

  /// 给图片加载 / api.php 手动塞 Header 用的 Cookie 字符串。
  String cookiesStr = '';

  /// Snapshot authentication for this gallery, including mixed-site queues.
  Map<String, String> galleryHeaders(String link) {
    final origin = ehSiteOrigin(link, fallback: ehBaseUrl);
    final cookies = cookieJar.loadForRequest(Uri.parse(origin));
    return {
      'Cookie': cookies.map((c) => '${c.name}=${c.value}').join('; '),
      'User-Agent': ehUA,
      'Referer': origin,
    };
  }

  /// Stable account identity for UI operations.  Preference cookies such as
  /// `nw`/`sp` are deliberately excluded because requests may update them
  /// while keeping the authenticated account unchanged.
  String galleryIdentitySnapshot(String link) {
    final origin = ehSiteOrigin(link, fallback: ehBaseUrl);
    final values = cookieJar
        .loadForRequest(Uri.parse(origin))
        .where((cookie) => const {
              'ipb_member_id',
              'ipb_pass_hash',
              'igneous',
            }.contains(cookie.name))
        .map((cookie) => '${cookie.name}=${cookie.value}')
        .toList()
      ..sort();
    return sha256.convert(utf8.encode(jsonEncode([origin, values]))).toString();
  }

  // 账号详情页面显示用（04 登录后回填）。
  String id = '';
  String hash = '';
  String igneous = '';

  /// 是否已登录：cookieJar 中存在 ipb_member_id 即视为已登录。
  ///
  /// 注：源级登录态（data['token']）由 08 接入 comic_source 后统一判定，
  /// 本计划网络层仅按 cookie 存在性做自洽判断。
  bool get isLogin {
    final cookies = cookieJar.loadForRequest(Uri.parse(ehBaseUrl));
    return cookies.any((c) => c.name == 'ipb_member_id' && c.value.isNotEmpty);
  }

  /// 读取 / 刷新当前身份 cookie，拼成 [cookiesStr]。
  ///
  /// [setNW] 决定是否写入 nw=1（绕过 Content Warning）。
  Future<String> getCookies(bool setNW, [String? url]) async {
    url ??= ehBaseUrl;

    var shouldAdd = <Cookie>[
      if (setNW) Cookie('nw', '1') else Cookie('nw', '0'),
      if (appdata.settings[75] != '' && appdata.settings[75] != '0')
        Cookie('sp', appdata.settings[75]),
    ];
    cookieJar.saveFromResponse(Uri.parse(url), shouldAdd);

    var cookies = cookieJar.loadForRequest(Uri.parse(url));

    // 重建显示快照前先清空：本次 cookie 里缺某个键时必须留空，
    // 不能残留上一个账号/上一次登录的身份值（切换账号或退出后尤其明显）。
    id = '';
    hash = '';
    igneous = '';

    var res = '';
    for (var cookie in cookies) {
      res += '${cookie.name}=${cookie.value}; ';
      if (cookie.name == 'ipb_member_id') {
        id = cookie.value;
      } else if (cookie.name == 'ipb_pass_hash') {
        hash = cookie.value;
      } else if (cookie.name == 'igneous') {
        igneous = cookie.value;
      }
    }
    if (res.length < 2) {
      cookiesStr = '';
      return '';
    }
    cookiesStr = res.substring(0, res.length - 2);
    return cookiesStr;
  }

  /// 页 HTML 内存缓存：仅供 [useCache] 显式开启的调用方使用。
  ///
  /// 【安全约束】只能缓存列表/画廊列表类只读页。取 showKey/imgKey/api 等鉴权
  /// 相关请求绝不能传 useCache=true——EH 的 showKey/imgKey 有时效，缓存这类
  /// 页面会导致复用过期 key 而下载失败。key = 请求 URL，value = 响应体 +
  /// 写入时刻，TTL 5 分钟，容量上限 [_htmlCacheMaxSize]，超出按最旧淘汰。
  final Map<String, ({DateTime at, String body, String finalUri})> _htmlCache =
      {};

  static const Duration _htmlCacheTtl = Duration(minutes: 5);
  static const int _htmlCacheMaxSize = 64;

  void clearResponseCache() => _htmlCache.clear();

  void _putHtmlCache(String url, String body, String finalUri) {
    if (_htmlCache.length >= _htmlCacheMaxSize &&
        !_htmlCache.containsKey(url)) {
      String? oldestKey;
      DateTime? oldestAt;
      for (final entry in _htmlCache.entries) {
        if (oldestAt == null || entry.value.at.isBefore(oldestAt)) {
          oldestAt = entry.value.at;
          oldestKey = entry.key;
        }
      }
      if (oldestKey != null) {
        _htmlCache.remove(oldestKey);
      }
    }
    _htmlCache[url] = (at: DateTime.now(), body: body, finalUri: finalUri);
  }

  /// 共享下载 dio 的首次初始化参数（[sharedDownloadDio] 的 options 仅首次生效）。
  ///
  /// dio 5.x 的 per-request [Options] 不含 connectTimeout，该字段只能配在
  /// BaseOptions 上，而共享实例被「EH 页 HTML 请求」与「图片字节下载」共用，
  /// 故取两者折中的 15s：比 EH 页原先的 8s 略宽松，但对原本完全没有连接超时
  /// 的字节下载是收紧。online_download_manager.dart 的调用点必须传相同值，
  /// 这样无论哪一侧先触发初始化，最终配置都一致。
  static BaseOptions sharedDownloadBaseOptions() =>
      BaseOptions(connectTimeout: const Duration(seconds: 15));

  /// 从 url 获取 HTML 文本，请求时设置 cookie。
  ///
  /// 失效判定覆盖：空数据 / bounce_login / IP ban / redirect loop。
  ///
  /// [useCache] 默认关闭；仅列表/画廊列表类只读页可显式传 true 走内存缓存
  /// （见 [_htmlCache] 文档的安全约束），其余调用方（尤其取 showKey/imgKey/
  /// api 的请求）必须保持默认值，禁止缓存鉴权相关页面。
  Future<Res<String>> request(
    String url, {
    Map<String, String>? headers,
    bool? setNW,
    bool useCache = false,
  }) async {
    final wrapped = await requestWithUri(url,
        headers: headers, setNW: setNW, useCache: useCache);
    if (wrapped.error) return Res.fromErrorRes(wrapped);
    return Res(wrapped.data.body);
  }

  /// 与 [request] 同源，但额外返回**本次最终响应地址**。
  ///
  /// 列表页的相对 `next` 游标必须按最终响应地址解析（重定向后 origin 可能不同），
  /// 因此新增这个内部包装给列表请求使用；旧的 `request(): Res<String>` 继续
  /// 委托它只取正文，调用点行为不变。
  ///
  /// 说明：这里**不**复用 `Res.subData` 承载 URL —— `subData` 在既有链路里已有
  /// "收藏夹名 / 分页"语义，改语义会静默破坏老调用方。
  Future<Res<EhHtmlResponse>> requestWithUri(
    String url, {
    Map<String, String>? headers,
    bool? setNW,
    bool useCache = false,
    CancelToken? cancelToken,
    /// 本次请求**期望**拿到一个列表页。开启时会做"非预期页面"前置识别
    /// （论坛跳转 / remoteapi.php / ?poni=no / 详情页 / 封禁页 / 空壳正文 /
    /// 3xx-4xx），命中即按登录态或网络错误返回，不把详情页/跳转页交给解析器。
    /// 正文长度**不再**单独判登录（见 `classifyEhListPage`）。
    ///
    /// 默认关闭：详情页、showKey、api 等请求的正常正文形态与列表页不同，
    /// 统一开这层识别会误伤。
    bool requireListPage = false,
  }) async {
    if (!sourceEnabled) return const Res.error('漫画源已停用');
    if (useCache) {
      final cached = _htmlCache[url];
      if (cached != null &&
          DateTime.now().difference(cached.at) < _htmlCacheTtl) {
        return Res(EhHtmlResponse(
          body: cached.body,
          finalUri: cached.finalUri,
        ));
      }
    }
    await getCookies(setNW ?? appdata.settings[47] == '1', url);
    // 共享下载 dio：复用连接池/keep-alive，避免每页 HTML 都重新 TLS 握手。
    // 注意不能往共享实例上 add(CookieManagerSql)——共享 dio 被多源下载复用，
    // 挂拦截器既会随每次调用无界累积，也会把其它源响应的 set-cookie 写进 EH
    // 库（违反「禁用共享 cookieJar」契约）。故这里把拦截器的两步（请求前注入
    // cookie header、响应后落库 set-cookie）就地内联，语义与原先一致。
    final dio = dioFactoryOverride?.call(sharedDownloadBaseOptions()) ??
        sharedDownloadDio(options: sharedDownloadBaseOptions());
    final requestUri = Uri.parse(url);
    final cookieHeader = cookieJar.loadForRequestCookieHeader(requestUri);
    try {
      var res = await dio.get<String>(
        url,
        cancelToken: cancelToken,
        options: Options(
          sendTimeout: const Duration(seconds: 8),
          receiveTimeout: const Duration(seconds: 8),
          followRedirects: true,
          responseType: ResponseType.plain,
          headers: {
            'user-agent': ehUA,
            ...?headers,
            'host': requestUri.host,
            if (cookieHeader.isNotEmpty) 'cookie': cookieHeader,
          },
        ),
      );
      cookieJar.saveFromResponseCookieHeader(
        res.requestOptions.uri,
        res.headers['set-cookie'] ?? const <String>[],
      );
      var data = res.data ?? '';
      if (data.isEmpty) {
        throw Exception('Empty Data. '
            'No permission to access this page.\n'
            'Please check your account and cookie.');
      }

      if (res.realUri.toString().contains('bounce_login.php')) {
        throw Exception('未登录或登录到期');
      }

      await getCookies(true);
      if (data.length >= 4 && data.substring(0, 4) == 'Your') {
        return const Res(null,
            errorMessage: 'Your IP address has been temporarily banned',
            errorCode: ResErrorCode.accessDenied);
      }
      final finalUri =
          res.realUri.toString().isEmpty ? url : res.realUri.toString();

      // 前置识别非预期页面：拿到的不是列表页时**当场**定性，别让解析器去猜。
      // 历史缺陷：这类页面（详情页 / 论坛跳转页）会被交给列表解析器，命中
      // "有容器却零数据行"的宽判定后报"页面结构已变化"——把登录态问题说成改版。
      if (requireListPage) {
        // 只打 path，不打完整 query（含用户搜索词）；正文只截前 80 字符，
        // 用于事后区分「短 IP 页 / CF 挑战页 / 节点截断」。长度**只做日志**：
        // 分类器的登录判据已不再由长度决定（见 `classifyEhListPage`）。
        LogManager.addLog(
          LogLevel.info,
          'EH List',
          'classify path=${Uri.tryParse(finalUri)?.path} '
              'status=${res.statusCode} len=${data.length} '
              'head=${data.length <= 80 ? data : data.substring(0, 80)}',
        );
        final kind = classifyEhListPage(
          finalUri: finalUri,
          body: data,
          statusCode: res.statusCode,
        );
        if (kind == EhListPageKind.loginRequired) {
          return Res(
            null,
            errorMessage: '未登录或登录已失效，请重新登录后再试（里站需要有效 Cookie）',
            errorCode: ResErrorCode.loginRequired,
            statusCode: res.statusCode,
          );
        }
        if (kind != EhListPageKind.normal) {
          // `network`：封禁/拦截/截断空壳——**不是**登录失效，文案不得含「登录」。
          // `unexpectedEndpoint`：落到了论坛/API/自环/详情页，仍提示检查登录态。
          final networkish = kind == EhListPageKind.network;
          return Res(
            null,
            errorMessage: networkish
                ? '站点返回的响应不完整（网络或访问受限），请稍后重试或更换网络节点'
                : '站点返回了非列表页（通常是登录态失效或站点跳转），请重新登录后再试',
            errorCode: ResErrorCode.network,
            statusCode: res.statusCode,
          );
        }
      }

      if (useCache) {
        _putHtmlCache(url, data, finalUri);
      }
      return Res(EhHtmlResponse(body: data, finalUri: finalUri));
    } on DioException catch (e) {
      String? message;
      if (e.type != DioExceptionType.unknown) {
        message = e.message ?? '未知';
      } else {
        message = e.toString().split('\n').elementAtOrNull(1);
      }
      return Res(null,
          errorMessage: message ?? 'Network Error',
          errorCode: ResErrorCode.network,
          statusCode: e.response?.statusCode);
    } catch (e) {
      String? message;
      if (e.toString() != 'null') {
        message = e.toString();
      }
      if (message?.contains('Redirect loop') ?? false) {
        message = 'Redirect loop: No permission to view this page. \n'
            'Check your account and cookie.';
      }
      final looksLogin = message?.contains('未登录') ?? false;
      return Res(null,
          errorMessage: message ?? 'Network Error',
          errorCode:
              looksLogin ? ResErrorCode.loginRequired : ResErrorCode.network);
    }
  }

  /// ehentai api.php 请求（POST JSON）。
  ///
  /// api.php 不走自动 cookieJar 注入，需在 Header 里手填 [cookiesStr]。
  Future<Res<String>> apiRequest(
    Map<String, dynamic> data, {
    Map<String, String>? headers,
    String? galleryLink,
  }) async {
    if (!sourceEnabled) return const Res.error('漫画源已停用');
    final apiUrl = ehSiteApi(galleryLink, fallback: ehBaseUrl);
    final cookies = await getCookies(false, apiUrl);
    // 与 `post` 同一测试接缝：override 默认 null，线上行为不变。
    var dio = dioFactoryOverride?.call(BaseOptions()) ?? logDio(BaseOptions());
    try {
      var res = await dio.post<String>(
        apiUrl,
        data: data,
        options: Options(headers: {
          'user-agent': ehUA,
          ...?headers,
          'host': Uri.parse(apiUrl).host,
          'Cookie': cookies,
        }),
      );
      return Res(res.data);
    } on DioException catch (e) {
      String? message;
      if (e.type != DioExceptionType.unknown) {
        message = e.message ?? '未知';
      } else {
        message = e.toString().split('\n').elementAtOrNull(1);
      }
      return Res(null, errorMessage: message ?? 'Network Error');
    } catch (e) {
      String? message;
      if (e.toString() != 'null') {
        message = e.toString();
      }
      return Res(null, errorMessage: message ?? 'Network Error');
    }
  }

  /// 表单 POST，接受 302 重定向，挂 CookieManagerSql 让响应 set-cookie 落库。
  Future<Res<String>> post(
    String url,
    dynamic data, {
    Map<String, String>? headers,
  }) async {
    if (!sourceEnabled) return const Res.error('漫画源已停用');
    await getCookies(appdata.settings[47] == '1', url);
    var options = BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      sendTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
      receiveDataWhenStatusError: true,
      validateStatus: (status) => status == 200 || status == 302,
      responseType: ResponseType.plain,
      headers: {'user-agent': ehUA, ...?headers},
    );
    var dio = (dioFactoryOverride?.call(options) ?? logDio(options))
      ..interceptors.add(CookieManagerSql(cookieJar));
    try {
      var res = await dio.post<String>(url, data: data);
      return Res(res.data ?? '');
    } on DioException catch (e) {
      String? message;
      if (e.type != DioExceptionType.unknown) {
        message = e.message ?? '未知';
      } else {
        message = e.toString().split('\n').elementAtOrNull(1);
      }
      return Res(null, errorMessage: message ?? 'Network Error');
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Network', '$e\n$s');
      String? message;
      if (e.toString() != 'null') {
        message = e.toString();
      }
      return Res(null, errorMessage: message ?? 'Network Error');
    }
  }

  /// 校验当前 cookie 是否构成有效登录态（供 04 登录链路使用）。
  ///
  /// GET home.php 且 `followRedirects: false`：已登录返回 200，未登录会 302
  /// 跳回登录页。解耦了上游对 ehentai comic_source 的依赖（仅返回 bool）。
  /// 抓取当前登录用户名。
  ///
  /// 移植自上游：请求 forums.e-hentai.org 首页，解析 div#userlinks > p.home > b > a。
  /// 返回真实用户名；失败或解析不到返回 null（调用方决定是否写入 source.data，
  /// 网络层不依赖 comic_source 以保持解耦）。
  Future<String?> getUserName() async {
    const url = 'https://forums.e-hentai.org/';
    final options = BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      sendTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
      validateStatus: (status) => true,
      responseType: ResponseType.plain,
      headers: {
        'referer': 'https://forums.e-hentai.org/index.php?',
        'accept-language': 'zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7',
        'user-agent': ehUA,
      },
    );
    final dio = logDio(options)..interceptors.add(CookieManagerSql(cookieJar));
    try {
      final res = await dio.get<String>(url);
      if (res.statusCode != 200 || res.data == null) {
        return null;
      }
      final html = parse(res.data);
      final name = html.querySelector('div#userlinks > p.home > b > a');
      final text = name?.text.trim() ?? '';
      return text.isEmpty ? null : text;
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Network', '$e\n$s');
      return null;
    }
  }

  Future<bool> validateCookies() async {
    final url = '$ehBaseUrl/home.php';
    await getCookies(false, url);
    final options = BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      sendTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
      followRedirects: false,
      validateStatus: (status) => true,
      responseType: ResponseType.plain,
      headers: {'user-agent': ehUA},
    );
    final dio = logDio(options)..interceptors.add(CookieManagerSql(cookieJar));
    try {
      final res = await dio.get<String>(url);
      return res.statusCode == 200;
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Network', '$e\n$s');
      return false;
    }
  }

  /// 主动向 exhentai.org 请求并获取可用的 igneous cookie。
  ///
  /// - [force] = false 且 jar 里已有可用 igneous 时直接返回成功，不发请求；
  ///   用户手填的合法值同样视为可用（刻意避免每次登录覆盖手填值），需要强制
  ///   重取时由账号页「刷新 igneous」传 `force: true`。
  /// - 请求只带 nw=1 + ipb_member_id + ipb_pass_hash（剔除旧 igneous），
  ///   否则站点不会重签。
  /// - 成功判据：Set-Cookie 含 igneous 且非 mystery/null，且响应正文非空、
  ///   状态码 200；不能只判 statusCode（无权限时站点返回 200 + 空正文）。
  /// - 成功后才落库：两域分别写入（host 形式 domain），随后 getCookies(true)。
  /// - 失败只返回错误，不写坏 cookie；调用方决定是否提示。
  /// - 不写重试循环；logDio 自带的有限重试保留。
  Future<Res<bool>> fetchIgneous({bool force = false}) async {
    if (!sourceEnabled) return const Res.error('漫画源已停用');

    final preferredHost = Uri.parse(ehBaseUrl).host;
    final stored =
        readStoredEhIgneous(cookieJar, preferredHost: preferredHost);
    if (!force && isUsableEhIgneous(stored)) {
      return const Res(true);
    }

    final ipbMemberId = readStoredEhCookie(
      cookieJar,
      'ipb_member_id',
      preferredHost: preferredHost,
    );
    final ipbPassHash = readStoredEhCookie(
      cookieJar,
      'ipb_pass_hash',
      preferredHost: preferredHost,
    );
    if (ipbMemberId == null || ipbPassHash == null) {
      return const Res.error(
        '请先登录 E-Hentai 后再刷新 igneous',
        errorCode: ResErrorCode.loginRequired,
      );
    }

    try {
      final options = BaseOptions(
        connectTimeout: const Duration(seconds: 8),
        sendTimeout: const Duration(seconds: 8),
        receiveTimeout: const Duration(seconds: 12),
        followRedirects: true,
        responseType: ResponseType.plain,
        validateStatus: (_) => true,
      );
      final dio = dioFactoryOverride?.call(options) ?? logDio(options);
      final res = await dio.get<String>(
        'https://exhentai.org/',
        options: Options(
          headers: {
            'user-agent': ehUA,
            'cookie':
                'nw=1; ipb_member_id=$ipbMemberId; ipb_pass_hash=$ipbPassHash',
          },
        ),
      );

      final value = igneousValueFromSetCookieHeaders(
        (res.headers['set-cookie'] ?? const <String>[]).toList(),
      );
      final bodyOk = (res.data ?? '').trim().isNotEmpty;

      if (value != null &&
          isUsableEhIgneous(value) &&
          bodyOk &&
          res.statusCode == 200) {
        for (final host in const ['e-hentai.org', 'exhentai.org']) {
          final uri = Uri.parse('https://$host/');
          cookieJar.delete(uri, ehIgneousName);
          cookieJar.saveFromResponse(uri, [
            Cookie(ehIgneousName, value)
              ..domain = host
              ..path = '/',
          ]);
        }
        await getCookies(true);
        return const Res(true);
      }

      // mystery / 'null'：出口被站点判定为受限，值绝不能落库。
      if (value != null && !isUsableEhIgneous(value)) {
        return const Res.error(
          '里站权限或网络出口受限（mystery），请更换网络后重试',
          errorCode: ResErrorCode.accessDenied,
        );
      }
      // 无 Set-Cookie 且正文为空：典型的「账号无里站权限」形态。
      if (value == null && !bodyOk) {
        return const Res.error(
          '未获得里站权限（账号无里站访问权限或站点未签发）',
          errorCode: ResErrorCode.accessDenied,
        );
      }
      return const Res.error(
        '获取 igneous 失败（网络或站点异常）',
        errorCode: ResErrorCode.network,
      );
    } catch (e) {
      final firstLine = e.toString().split('\n').first.trim();
      return Res.error(
        '获取 igneous 失败：${firstLine.isEmpty ? '未知错误' : firstLine}',
        errorCode: ResErrorCode.network,
      );
    }
  }

  /// 解析星星 html 元素的位置属性，返回评分。
  double getStarsFromPosition(String position) {
    int i = 0;
    while (position[i] != ';') {
      i++;
      if (i == position.length) {
        break;
      }
    }
    switch (position.substring(0, i)) {
      case 'background-position:0px -1px':
        return 5;
      case 'background-position:0px -21px':
        return 4.5;
      case 'background-position:-16px -1px':
        return 4;
      case 'background-position:-16px -21px':
        return 3.5;
      case 'background-position:-32px -1px':
        return 3;
      case 'background-position:-32px -21px':
        return 2.5;
      case 'background-position:-48px -1px':
        return 2;
      case 'background-position:-48px -21px':
        return 1.5;
      case 'background-position:-64px -1px':
        return 1;
      case 'background-position:-64px -21px':
        return 0.5;
    }
    return 0.5;
  }

  /// 从一个列表页链接中获取所有画廊，同时获得下一页游标。
  ///
  /// 支持四种排版：compact(gltc) / thumbnail(gl1t) / extended(glte) / minimal(gltm)；
  /// 榜单页（toplist）的 compact 表格多一列名次，由 [parseEhGalleryList] 处理。
  Future<Res<Galleries>> getGalleries(
    String url, {
    bool favoritePage = false,
    bool leaderboard = false,
  }) async {
    // 列表请求开启"非预期页面"前置识别与登录态判定。
    var res = await requestWithUri(url, requireListPage: true);
    if (res.error) {
      // 请求层已定性（loginRequired / network / accessDenied），原样上抛：
      // 这里**不**再统一改写成 parse，否则登录态问题又会被说成"结构变了"。
      return Res(null,
          errorMessage: res.errorMessage,
          errorCode: res.errorCode,
          statusCode: res.statusCode);
    }
    try {
      final parsed = parseEhGalleryList(
        res.data.body,
        responseUri: res.data.finalUri,
        leaderboard: leaderboard,
      );
      // 解析故障必须**报错**，不能伪装成"空列表"：
      // - 识别到数据行却全部失败（行结构变了）；
      // - 页面里有列表容器却一行都没识别出来（布局不再匹配）；
      // - 整篇文档里有画廊链接却一条都没解析出来（**文档级**兜底，容器类名
      //   被整体换掉时前两条同时失效，只有这一条还能报出真改版）。
      // `containerRows` 是「容器内的**候选**行数」（画廊形状的行）：只有表头的
      // 空文件夹、只有 `table.ptt` 页码表的空结果页、表体内只有一行提示的
      // 登录态空结果页都计为 0，不会再被报成改版。
      // `documentGalleryLinks` 是整篇文档的 `/g/` 链接数（只与 0 比较）：
      // 它与 `containerRows=0` 一起出现，才说明"页面有内容但布局全不匹配"，
      // 与"登录态空结果页"在日志里可分辨。
      // 早先这里无条件返回成功，界面因此只显示"没有内容"，把解析故障说成
      // 空结果（用户真机反馈"EH 加载不出任何内容"）。
      if (parsed.isParseFailure) {
        LogManager.addLog(
          LogLevel.warning,
          'Data Analysis',
          'EH 列表解析失败：rows=${parsed.rawRowCount} '
              'failed=${parsed.failedRowCount} '
              'containerFound=${parsed.containerFound} '
              'containerRows=${parsed.containerRowCount} '
              'documentGalleryLinks=${parsed.documentGalleryLinkCount} '
              'finalUri=${res.data.finalUri} '
              'bodyLength=${res.data.body.length} url=$url',
        );
        return const Res.error(
          '画廊列表解析失败（页面结构可能已变化）',
          errorCode: ResErrorCode.parse,
        );
      }
      var g = Galleries();
      g.galleries = parsed.galleries;
      g.next = parsed.next;

      // 获取收藏夹名称
      if (favoritePage && isLogin) {
        var names = <String>[];
        try {
          var document = parse(res.data.body);
          var folderDivs = document.querySelectorAll('div.fp');
          for (var folderDiv in folderDivs) {
            var name = folderDiv.children.elementAtOrNull(2)?.text ??
                'Favorite ${names.length}';
            var length = folderDiv.children.elementAtOrNull(0)?.text;
            if (length != null) {
              length = ' ($length)';
            }
            length ??= '';
            names.add('$name$length');
          }
          if (names.length > 10) {
            names = names.sublist(0, 10);
          }
          if (names.length == 10) {
            folderNames = names;
          }
        } catch (e) {
          // 忽视
        }
        return Res(g, subData: folderNames);
      }
      return Res(g);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Data Analysis', '$e\n$s');
      return Res.error(e.toString(), errorCode: ResErrorCode.parse);
    }
  }

  /// 获取列表的下一页并追加到 [galleries]。
  Future<bool> getNextPageGalleries(Galleries galleries) async {
    if (galleries.next == null) return true;
    var next = await getGalleries(galleries.next!);
    if (next.error) return false;
    galleries.galleries.addAll(next.data.galleries);
    galleries.next = next.data.next;
    return true;
  }

  Comment _parseComment(dom.Element e) {
    var name = e
            .getElementsByClassName('c3')[0]
            .getElementsByTagName('a')
            .elementAtOrNull(0)
            ?.text ??
        '未知';
    var time = e
            .getElementsByClassName('c3')
            .elementAtOrNull(0)
            ?.text
            .split('Posted on')
            .elementAtOrNull(1)
            ?.split('by')
            .elementAtOrNull(0)
            ?.trim() ??
        'unknown';
    var content = e.getElementsByClassName('c6')[0].text;
    var score = int.parse(e.querySelector('div.c5 > span')?.text ?? '0');
    var id = e.previousElementSibling?.attributes['name']?.nums ?? '0';
    bool voteUp = e
            .querySelector('a#comment_vote_up_$id')
            ?.attributes['style']
            ?.isNotEmpty ==
        true;
    bool voteDown = e
            .querySelector('a#comment_vote_down_$id')
            ?.attributes['style']
            ?.isNotEmpty ==
        true;
    bool? vote;
    if (voteUp) {
      vote = true;
    } else if (voteDown) {
      vote = false;
    }
    return Comment(id, name, content, time, score, vote);
  }

  /// 从画廊详情页链接获取完整 [Gallery]（最重的解析块，逐解析项保留 try/catch）。
  Future<Res<Gallery>> getGalleryInfo(String link, [bool? setNW]) async {
    try {
      final response = await requestWithUri(link, setNW: setNW);
      if (response.error) return Res.fromErrorRes(response);
      var res = Res(response.data.body);
      final responseUri = Uri.parse(response.data.finalUri);
      if (res.error) {
        return Res(null, errorMessage: res.errorMessage);
      }
      if (res.data.contains('Content Warning') &&
          res.data.contains('Never Warn Me Again')) {
        return const Res(null, errorMessage: 'Content Warning');
      }
      var document = parse(res.data);
      // tags：按 namespace 分桶
      var tags = <String, List<String>>{};
      var tagLists =
          document.querySelectorAll('div#taglist > table > tbody > tr');
      for (var tr in tagLists) {
        var list = <String>[];
        for (var div in tr.children[1].children) {
          list.add(div.children[0].attributes['onclick']!
              .split(':')[1]
              .split("'")[0]);
        }
        tags[tr.children[0].text.substring(0, tr.children[0].text.length - 1)] =
            list;
      }
      String maxPage = '1';

      for (var element in document.querySelectorAll('td.gdt2')) {
        if (element.text.contains('pages')) {
          maxPage = element.text.nums;
        }
      }

      bool favorite = true;
      if (document.getElementById('favoritelink')?.text ==
          ' Add to Favorites') {
        favorite = false;
      }
      var coverPath = document
          .querySelector('div#gleft > div#gd1 > div')!
          .attributes['style']!;
      coverPath =
          RegExp(r'https?://([-a-zA-Z0-9.]+(/\S*)?\.(?:jpg|jpeg|gif|png|webp))')
              .firstMatch(coverPath)![0]!;
      // 评论
      var comments = <Comment>[];
      for (var c in document.getElementsByClassName('c1')) {
        comments.add(_parseComment(c));
      }
      // 上传者
      var uploader =
          document.getElementById('gdn')!.children.elementAtOrNull(0)?.text ??
              '未知';

      // 星星
      var stars = getStarsFromPosition(
          document.getElementById('rating_image')!.attributes['style']!);

      // 平均分数
      var rating = document.getElementById('rating_label')?.text;
      // 类型
      var type = document.getElementsByClassName('cs')[0].text;
      // 时间
      var time = document
          .querySelector('div#gdd > table > tbody > tr > td.gdt2')!
          .text;
      // 身份认证数据
      var auth = getVariablesFromJsCode(res.data);
      auth['galleryLink'] = link;
      var thumbnailUrls = <String>[];
      var title = document.querySelector('h1#gn')!.text;
      var subTitle = document.querySelector('h1#gj')?.text;
      if (subTitle != null && subTitle.removeAllBlank == '') {
        subTitle = null;
      }

      var pageSize = 20;
      var width = 200;
      var ext = 'webp';

      var archiveDownload = document
          .querySelectorAll('a')
          .firstWhereOrNull((element) => element.text == 'Archive Download')
          ?.attributes['onclick'];
      if (archiveDownload != null) {
        archiveDownload = archiveDownload.split("'")[1];
        if (archiveDownload.isURL) {
          auth['archiveDownload'] = archiveDownload;
        }
      }
      return Res(Gallery(
        title,
        type,
        time,
        uploader,
        stars,
        rating,
        coverPath,
        tags,
        comments,
        auth,
        favorite,
        link,
        maxPage,
        pageSize,
        thumbnailUrls,
        ext,
        width,
        subTitle,
      )..previews = parseEhPreviews(res.data, responseUri));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Data Analysis', '$e\n$s');
      // 请求层已定性过的错误在上面直接返回；走到这里说明响应已到达但详情页
      // 字段/结构不符 → parse（页面结构变化），不再落网络兜底误导用户换节点。
      return Res(null,
          errorMessage: e.toString(), errorCode: ResErrorCode.parse);
    }
  }

  Future<Res<List<Comment>>> getComments(String url) async {
    var res = await request('$url?hc=1');
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var document = parse(res.data);
      var resComments = <Comment>[];
      var comments = document.getElementsByClassName('c1');
      for (var c in comments) {
        resComments.add(_parseComment(c));
      }
      return Res(resComments);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Data Analysis', '$e\n$s');
      return Res(null, errorMessage: e.toString());
    }
  }

  Set<String> loadingReaderLinks = {};

  /// ehgt.org 在途请求计数（公共契约铁律：ehgt.org 限 3 并发，封面/缩略图/页图共用）。
  ///
  /// 沿用上游 `ImageManager.ehgtLoading` 语义。指向 ehgt.org 的图片请求进入前
  /// 经 [acquireEhgtSlot] 获取配额，完成后 [releaseEhgtSlot] 释放。
  int ehgtLoading = 0;

  /// 判断 url 是否走 ehgt.org（封面会把 s.exhentai.org 替换为 ehgt.org）。
  bool _isEhgtUrl(String url) =>
      url.contains('ehgt.org') || url.contains('s.exhentai.org');

  /// 获取一个 ehgt.org 并发配额（最多 3 并发），未获取到则轮询等待。
  Future<void> acquireEhgtSlot(String url) async {
    if (!_isEhgtUrl(url)) return;
    while (ehgtLoading >= 3) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    ehgtLoading++;
  }

  /// 释放一个 ehgt.org 并发配额。
  void releaseEhgtSlot(String url) {
    if (!_isEhgtUrl(url)) return;
    if (ehgtLoading > 0) {
      ehgtLoading--;
    }
  }

  /// 获取第 [page] 页的 reader 页链接（供 05 阅读链路使用）。
  Future<Res<String>> getReaderLink(String gLink, int page) async {
    var res = await _getReaderLinks(gLink, 1);
    if (res.error) {
      return Res.fromErrorRes(res);
    }
    if (page <= res.data.length) {
      return Res(res.data[page - 1]);
    }
    var urlsOnePage = res.data.length;

    final shouldLoadPage = (page - 1) ~/ urlsOnePage + 1;
    final urlsRes = await _getReaderLinks(gLink, shouldLoadPage);
    if (urlsRes.error) {
      return Res.fromErrorRes(urlsRes);
    }
    return Res(urlsRes.data[(page - 1) % urlsOnePage]);
  }

  /// page 从 1 开始。
  ///
  /// 同一 URL 并发调用时，仅首个真正发起网络请求并写入 [_htmlCache]；
  /// 其余等待者被 [loadingReaderLinks] 挡住醒来后，直连缓存读取（由
  /// `request(url, useCache: true)` 内部判定命中），不会各自重新拉整页。
  /// 这也是本方法唯一显式传 `useCache: true` 的调用点——列表/画廊列表类
  /// 只读页缓存安全，取 showKey/imgKey/api 的请求绝不能走此缓存。
  Future<Res<List<String>>> _getReaderLinks(String link, int page) async {
    String url = link;
    if (page != 1) {
      url = url.contains('?') ? '$url&p=${page - 1}' : '$url?p=${page - 1}';
    }
    while (loadingReaderLinks.contains(url)) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    loadingReaderLinks.add(url);
    var res = await request(url, useCache: true);
    loadingReaderLinks.remove(url);
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var urls = <String>[];
      var temp = parse(res.data);
      var links = temp.querySelectorAll('div#gdt > a');
      for (var l in links) {
        urls.add(l.attributes['href']!);
      }
      return Res(urls);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Data Analysis', '$e\n$s');
      return Res(null, errorMessage: e.toString());
    }
  }

  @visibleForTesting
  Future<Res<String>> Function(String url)? profileRequestOverride;
  @visibleForTesting
  Future<void> Function(String url)? originalImageVerifierOverride;

  Future<Res<Map<String, String>>> getProfiles() async {
    final url = '$ehBaseUrl/uconfig.php';
    final res = profileRequestOverride != null
        ? await profileRequestOverride!(url)
        : await request(url, setNW: appdata.settings[47] == '1');
    if (res.error) return Res.fromErrorRes(res);
    final options =
        parse(res.data).querySelectorAll('select[name=profile_set] > option');
    if (options.isEmpty) return const Res.error('没有找到网页配置，请确认登录状态');
    return Res({
      for (final option in options)
        if (option.attributes['value'] != null)
          option.attributes['value']!: option.text
    });
  }

  /// Prefer the complete original URL from the server. Permission/quota errors
  /// fall back to the resampled version and are diagnosed explicitly.
  @visibleForTesting
  Future<String> resolvePreferredOriginalImage(
      String html, String base, String resampled) async {
    if (appdata.settings[29] != '1') return resampled;
    final links = parseFragment(html).querySelectorAll('a');
    final original = links
        .where((a) =>
            a.text.toLowerCase().contains('original') ||
            (a.attributes['href']?.contains('fullimg.php') ?? false))
        .firstOrNull;
    final href = original?.attributes['href'];
    if (href == null || href.isEmpty) {
      LogManager.addLog(LogLevel.info, 'EH Original', '原图链接不可用，使用站点缩放图');
      return resampled;
    }
    final parsed = Uri.parse(base).resolve(href);
    if (parsed.scheme != 'https' ||
        parsed.userInfo.isNotEmpty ||
        !['e-hentai.org', 'exhentai.org'].contains(parsed.host)) {
      return resampled;
    }
    final url = parsed.toString();
    try {
      if (originalImageVerifierOverride != null) {
        await originalImageVerifierOverride!(url);
      } else {
        await _verifyImageReachable(
            sharedDownloadDio(options: sharedDownloadBaseOptions()), url,
            headers: galleryHeaders(base));
      }
      return url;
    } catch (_) {
      LogManager.addLog(
          LogLevel.warning, 'EH Original', '原图权限、配额或链接检查失败，使用站点缩放图');
      return resampled;
    }
  }

  /// 带 nl 参数换 CDN 节点重试取图片直链（供 05 图片解密状态机使用）。
  Future<(String image, String? nl)> getImageLinkWithNL(
      String gid, String imgKey, int p, String nl,
      {String? galleryLink}) async {
    final origin = ehSiteOrigin(galleryLink, fallback: ehBaseUrl);
    var res = await request('$origin/s/$imgKey/$gid-$p?nl=$nl');
    if (res.error) {
      throw res.errorMessage ?? 'error';
    } else {
      var document = parse(res.data);
      var image = document.querySelector('div#i3 > a > img')?.attributes['src'];
      var newNl = document
          .querySelector('div#i6 > div > a#loadfail')
          ?.attributes['onclick']
          ?.split('\'')
          .firstWhereOrNull((element) => element.contains('-'));
      return (
        await resolvePreferredOriginalImage(
            res.data, origin, image ?? (throw 'Failed to get image.')),
        newNl
      );
    }
  }

  /// 画廊级 showKey 获取锁：同一画廊串行取 showKey/mpvKey，避免并发重复请求
  /// 触发风控或拿到失效 key（公共契约铁律：showKey 获取为画廊级加锁串行）。
  ///
  /// 用 `auth['showKey']=='loading'` 作占位互斥（照搬上游语义）。
  final _showKeyLocks = <String, Future<void>>{};

  /// 解密并返回第 [page] 页（1-based）的真实图片直链与下一次重试用的 nl。
  ///
  /// 状态机完整移植自上游 `ImageManager.getEhImageNew`（foundation/image_manager.dart
  /// 148-450），但**只负责解密 + 直链可用性验证 + nl 换节点重试**，不下载字节、
  /// 不写缓存（字节下载交给 [OnlineImageManager]，保持其源无关）。
  ///
  /// 流程：
  /// 1. `getReaderLink` 取该页 reader 页 URL，`split('/')[4]` 得 imgKey。
  /// 2. 画廊级加锁取 showKey / mpvKey（普通画廊得 showKey，MPV 画廊得 mpvKey+imgKey 列表）。
  /// 3. showKey 模式 → `apiRequest('showpage')` 解析 i3(图)/i6(原图+nl)；
  ///    mpvKey 模式 → `apiRequest('imagedispatch')` 解析 i(图)/s(nl)。
  /// 4. [preflightVerify] 为 true（阅读链路默认值）时，对解析出的直链发试探性 GET
  ///    （仅读响应头判 509/text-html），命中失败用 nl 换 CDN 节点重试，最多 4 次；
  ///    4 次仍失败抛异常。
  ///
  /// [preflightVerify] 为 false（下载链路）时跳过第 4 步，直接返回 API 解析出的直链：
  /// 可用性改由真实下载请求的响应头判定（`OnlineDownloadManager._downloadFileOnce`
  /// 读状态码 + Content-Type），命中 509 后由下载侧调 [retryEhImageUrlWithNL] 换节点
  /// 重试。这样每张图只发一次图片请求，ehgt 配额与 `[Network]` 日志条数都减半。
  ///
  /// **调用方契约**：[preflightVerify] 为 false 时返回的直链**未经任何校验**，可能是
  /// 空串（showpage 回退到 html 解析、reader 页结构变化/被风控页替换时
  /// `div#i3 > a > img` 选不到）或字面量 `"null"`（MPV 分支 `apiJson['i']` 为 null）。
  /// 调用方必须自行判空并按「节点不可用」处理（下载侧走 nl 换节点重试），不能把它
  /// 直接当有效 URL 发出去。
  ///
  /// 返回 `(imageUrl, 最近一次 nl)`。
  Future<(String imageUrl, String? nl)> getEhImageUrl(Gallery gallery, int page,
      {bool preflightVerify = true}) async {
    gallery.auth ??= <String, String>{};
    final galleryLink = gallery.link;
    final gid = getGalleryId(galleryLink).split('-').first;

    final readerLinkRes = await getReaderLink(galleryLink, page);
    if (readerLinkRes.error) {
      throw readerLinkRes.errorMessage ?? 'Failed to get reader link';
    }
    final readerLink = readerLinkRes.data;

    // imgKey：reader 页 URL 形如 .../s/{imgKey}/{gid}-{page}，第 4 段即 imgKey。
    final imgKey = readerLink.split('/')[4];

    await _acquireShowKey(gallery, readerLink);
    assert(gallery.auth!['showKey'] != null || gallery.auth!['mpvKey'] != null);

    // 试探性 GET（仅 preflightVerify 路径走到）：共享下载 dio 复用连接池，
    // 原先挂在 BaseOptions 上的 header / 超时改为 per-request 下发，
    // 共享实例本身不被改写。
    Future<void> verifyReachable(String image) => _verifyImageReachable(
          sharedDownloadDio(options: sharedDownloadBaseOptions()),
          image,
          headers: galleryHeaders(gallery.link),
        );

    if (gallery.auth!['mpvKey'] != null) {
      // MPV 画廊：imagedispatch。
      var (image, nl) = await _getMpvImageFromApi(gallery, gid, page);
      if (appdata.settings[29] == '1') {
        final html = await request(readerLink);
        if (!html.error) {
          image =
              await resolvePreferredOriginalImage(html.data, readerLink, image);
        }
      }
      if (!preflightVerify) {
        return (image, nl);
      }
      int retryTimes = 0;
      while (true) {
        try {
          await verifyReachable(image);
          return (image, nl);
        } catch (e) {
          retryTimes++;
          if (retryTimes == 4) {
            throw 'Failed to load image.\nMaximum number of retries reached.';
          }
          (image, nl) = await _getMpvImageFromApi(gallery, gid, page, nl);
        }
      }
    } else {
      // 普通画廊：showpage。
      Future<(String image, String? nl)> getImageFromApi() async {
        final apiRes = await apiRequest({
          'gid': int.parse(gid),
          'imgkey': imgKey,
          'method': 'showpage',
          'page': page,
          'showkey': gallery.auth!['showKey'],
        }, galleryLink: galleryLink);
        if (apiRes.error &&
            (apiRes.errorMessage?.contains('handshake') ?? false)) {
          throw 'Failed to make api request.\n'
              'This may be due to too frequent requests.\n'
              'Try to wait for some time and retry.';
        }
        if (apiRes.error) {
          throw apiRes.errorMessage ?? 'Failed to make api request';
        }
        final apiJson = const JsonDecoder().convert(apiRes.data);
        final i6 = apiJson['i6'] as String;
        final nl = RegExp(r"nl\('(.+?)'\)").firstMatch(i6)?.group(1);
        var image = apiJson['i3'] as String;
        image = image.substring(
            image.indexOf('src="') + 5, image.indexOf('" style'));
        image = await resolvePreferredOriginalImage(i6, readerLink, image);
        return (image, nl);
      }

      // api 解析失败时回退到直接解析 reader 页 HTML（照搬上游容错）。
      Future<(String image, String? nl)> getImageFromHtml() async {
        final res = await request(readerLink);
        if (res.error) {
          throw res.errorMessage ?? 'error';
        }
        final document = parse(res.data);
        final image =
            document.querySelector('div#i3 > a > img')?.attributes['src'];
        final nl = document
            .querySelector('div#i6 > div > a#loadfail')
            ?.attributes['onclick']
            ?.split('\'')
            .firstWhereOrNull((element) => element.contains('-'));
        return (
          await resolvePreferredOriginalImage(
              res.data, readerLink, image ?? ''),
          nl
        );
      }

      String image;
      String? nl;
      try {
        (image, nl) = await getImageFromApi();
      } catch (e) {
        (image, nl) = await getImageFromHtml();
      }

      if (image.contains('509.gif')) {
        throw 'Image loading limit reached (509).';
      }

      if (!preflightVerify) {
        return (image, nl);
      }

      int retryTimes = 0;
      while (true) {
        try {
          await verifyReachable(image);
          return (image, nl);
        } catch (e) {
          retryTimes++;
          if (retryTimes == 4) {
            throw 'Failed to load image.\nMaximum number of retries reached.';
          }
          if (nl == null) {
            rethrow;
          }
          final (newImage, newNl) = await getImageLinkWithNL(
              gid, imgKey, page, nl,
              galleryLink: gallery.link);
          image = newImage;
          if (kDebugMode) {
            print('Get new eh image: $image, new nl $newNl');
          }
          if (newNl != null) {
            nl = newNl;
          }
        }
      }
    }
  }

  /// MPV 画廊取第 [page] 页（1-based）直链：imagedispatch 解析 i(图)/s(nl)。
  ///
  /// [nl] 非空即"换 CDN 节点重取"；为空是首次取图。依赖 `gallery.auth` 里已由
  /// [_acquireShowKey] 填好的 mpvKey / imgKey 列表。
  Future<(String image, String? nl)> _getMpvImageFromApi(
      Gallery gallery, String gid, int page,
      [String? nl]) async {
    final apiRes = await apiRequest({
      'gid': int.parse(gid),
      'imgkey': gallery.auth!['imgKey']!.split(',')[page - 1],
      'method': 'imagedispatch',
      'page': page,
      'mpvkey': gallery.auth!['mpvKey'],
      if (nl != null) 'nl': nl,
    }, galleryLink: gallery.link);
    if (apiRes.error) {
      throw apiRes.errorMessage ?? 'Failed to make api request';
    }
    final apiJson = const JsonDecoder().convert(apiRes.data);
    return (apiJson['i'].toString(), apiJson['s']?.toString());
  }

  /// 用上一次的 [nl] 换 CDN 节点重取第 [page] 页（1-based）直链，不发试探性 GET。
  ///
  /// 供下载链路使用：`getEhImageUrl(..., preflightVerify: false)` 拿到的直链若在
  /// 真实下载时返回 text/html（509 限流页 / 失效节点），下载侧调本方法换节点，
  /// 等价于 [getEhImageUrl] 内部原本由 [_verifyImageReachable] 触发的那一轮重试。
  ///
  /// 与 [getEhImageUrl] 共用同一套 showKey/mpvKey 状态机：`gallery.auth` 已在首次
  /// 解析时填好，这里只补 nl 参数重发解析请求，不重取 showKey/mpvKey（保持画廊级
  /// 串行取 key 的铁律不受影响）。
  /// - MPV 画廊 → imagedispatch 带 nl；nl 为空时也能重发，服务端会重新派发节点
  ///   （照搬原 MPV 重试循环语义：新 nl 可能为 null，下一轮就是无 nl 重发）。
  /// - 普通画廊 → `/s/{imgKey}/{gid}-{page}?nl=` 换节点；nl 为空则无从换节点，抛异常
  ///   （照搬原 showpage 重试循环里 `if (nl == null) rethrow` 的语义），新 nl 为空
  ///   时沿用旧 nl。
  Future<(String imageUrl, String? nl)> retryEhImageUrlWithNL(
      Gallery gallery, int page, String? nl) async {
    gallery.auth ??= <String, String>{};
    final gid = getGalleryId(gallery.link).split('-').first;

    if (gallery.auth!['mpvKey'] != null) {
      return _getMpvImageFromApi(gallery, gid, page, nl);
    }

    if (nl == null) {
      throw 'Failed to load image.\nNo nl token to switch CDN node.';
    }
    final readerLinkRes = await getReaderLink(gallery.link, page);
    if (readerLinkRes.error) {
      throw readerLinkRes.errorMessage ?? 'Failed to get reader link';
    }
    final imgKey = readerLinkRes.data.split('/')[4];
    final (newImage, newNl) = await getImageLinkWithNL(gid, imgKey, page, nl,
        galleryLink: gallery.link);
    if (kDebugMode) {
      print('Get new eh image: $newImage, new nl $newNl');
    }
    return (newImage, newNl ?? nl);
  }

  /// 画廊级串行获取 showKey / mpvKey。同一画廊并发调用会复用同一个 future，
  /// 保证只发一次解析请求（公共契约铁律：showKey 获取为画廊级加锁串行）。
  Future<void> _acquireShowKey(Gallery gallery, String readerLink) {
    final existing = _showKeyLocks[gallery.link];
    if (existing != null) {
      return existing;
    }
    final future = _doAcquireShowKey(gallery, readerLink).whenComplete(() {
      _showKeyLocks.remove(gallery.link);
    });
    _showKeyLocks[gallery.link] = future;
    return future;
  }

  Future<void> _doAcquireShowKey(Gallery gallery, String readerLink) async {
    if (gallery.auth!['showKey'] != null || gallery.auth!['mpvKey'] != null) {
      return;
    }
    final res = await request(readerLink);
    if (res.error) {
      throw res.errorMessage ?? 'Failed to get showKey';
    }
    final html = parse(res.data);
    final script = html
        .querySelectorAll('script')
        .firstWhereOrNull((element) => element.text.contains('showkey'));
    if (script != null) {
      final match = RegExp(r'showkey="(.*?)"').firstMatch(script.text);
      gallery.auth!['showKey'] = match!.group(1)!;
    } else {
      // MPV 画廊：从内联脚本解析 mpvkey 与 imagelist（每页的 k 拼成 imgKey 列表）。
      final mpvScript = html
          .querySelectorAll('script')
          .firstWhereOrNull((element) => element.text.contains('mpvkey'))
          ?.text;
      if (mpvScript == null) {
        throw Exception('Failed to get showKey or mpvkey');
      }
      final mpvKey = mpvScript
          .split(';')
          .firstWhere((element) => element.contains('mpvkey'));
      gallery.auth!['mpvKey'] = mpvKey.removeAllBlank
          .replaceFirst('varmpvkey=', '')
          .replaceAll('"', '');
      final imageListScript = mpvScript
          .split(';')
          .firstWhere((element) => element.contains('imagelist'))
          .removeAllBlank
          .replaceFirst('varimagelist=', '');
      gallery.auth!['imgKey'] =
          (jsonDecode(imageListScript) as List).map((e) => e['k']).join(',');
    }
  }

  /// 试探性 GET 校验直链可用：只读响应头，命中 text/html（509 限流页/失效节点）即判失败。
  ///
  /// 指向 ehgt.org 的请求受 [acquireEhgtSlot] 3 并发闸控制；校验完立即取消流，
  /// 不读完整字节（完整下载由 [OnlineImageManager] 负责）。
  ///
  /// 仅阅读链路（`getEhImageUrl(..., preflightVerify: true)`）走这里：阅读侧的字节
  /// 下载在 [OnlineImageManager] 内，拿不到响应头做 509 判定，只能靠这次预检。
  /// 下载链路已改为直接读真实下载请求的响应头，不再预检（省一次请求 + 一份日志）。
  Future<void> _verifyImageReachable(
    Dio dio,
    String image, {
    Map<String, String>? headers,
  }) async {
    if (image.isEmpty) {
      throw 'empty url';
    }
    await acquireEhgtSlot(image);
    final cancelToken = CancelToken();
    try {
      final res = await dio.get<ResponseBody>(
        image,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: true,
          headers: headers,
        ),
        cancelToken: cancelToken,
      );
      final contentType = res.data?.headers['Content-Type']?[0] ??
          res.data?.headers['content-type']?[0];
      if (contentType == 'text/html; charset=UTF-8') {
        throw 'Image loading limit reached.';
      }
    } finally {
      // 只需响应头，取消未读完的流，避免重复拉全量字节。
      cancelToken.cancel('verified');
      releaseEhgtSlot(image);
    }
  }

  /// 搜索 e-hentai / exhentai。
  ///
  /// [addToHistory] 默认 `true` 保持旧行为；探索 / 标签浏览必须传 `false`，
  /// 否则点一个标签就会污染用户的手工搜索历史。
  Future<Res<Galleries>> search(
    String keyword, {
    int? fCats,
    int? startPages,
    int? endPages,
    int? minStars,
    int? expunged,
    bool addToHistory = true,
  }) async {
    if (keyword != '' && addToHistory) {
      appdata.searchHistory.remove(keyword);
      appdata.searchHistory.add(keyword);
      appdata.writeHistory();
    }
    // 分类浏览 / 标签目录 / AI 在线搜索都走这里，跟随同一个 EH 源偏好。
    // 默认关闭时请求与 036 之前逐字一致。
    final requestUrl = buildEhSearchUri(ehBaseUrl, keyword,
            fCats: fCats,
            startPages: startPages,
            endPages: endPages,
            minStars: minStars,
            expunged: expunged,
            bypassSiteFilters: readEhSiteFilterBypass())
        .toString();
    return getGalleries(requestUrl);
  }

  // ── 探索：主页 / 热门 / 榜单 / 分类 ───────────────────────────────────────

  /// 站点主页列表（跟随当前选择的表站 / 里站）。
  Future<Res<Galleries>> getHomeGalleries() => getGalleries(ehBaseUrl);

  /// 站点热门 `/popular`。有无 next 由服务端决定，**不预设它必定多页**。
  Future<Res<Galleries>> getPopularGalleries() =>
      getGalleries('$ehBaseUrl/popular');

  /// toplist 榜单。
  ///
  /// 站点固定为**表站** `https://e-hentai.org`（即使全局选里站）；页面需要向
  /// 用户说明这一点。数据层第 1 页映射 `p=0`、第 2 页映射 `p=1` —— 原项目直接
  /// 传 1-based page 与"首次不带 p"的老方法口径不一致，这里统一为 0 基。
  Future<Res<Galleries>> getToplist(
    EhToplistPeriod period, {
    int page = 0,
  }) async {
    if (page < 0) {
      return const Res.error('页码越界', errorCode: ResErrorCode.invalidArgument);
    }
    return getGalleries(
      'https://e-hentai.org/toplist.php?tl=${period.value}&p=$page',
      leaderboard: true,
    );
  }

  /// 画廊类型分类列表（跟随当前选择的站点）。
  ///
  /// [category] 为 null 表示全部（`f_cats=0`）；否则用反码只保留该类型。
  /// 复用 [search] 的 URL 构造，但**不写搜索历史**。
  Future<Res<Galleries>> getCategoryGalleries(EhGalleryCategory? category) {
    return search(
      '',
      fCats: category?.singleFCats ?? EhGalleryCategory.allFCats,
      addToHistory: false,
    );
  }

  /// 具名标签搜索（探索标签目录用；不写搜索历史）。
  ///
  /// [keyword] 已经是按 EH 查询语法组装好的词（含 `namespace:` 前缀与必要的
  /// 引号 / `$` 精确匹配后缀），本方法只负责发请求。
  Future<Res<Galleries>> searchTag(String keyword) =>
      search(keyword, addToHistory: false);

  /// 评分。
  Future<bool> rateGallery(Map<String, String> auth, int rating) async {
    var res = await apiRequest({
      'method': 'rategallery',
      'apiuid': auth['apiuid'],
      'apikey': auth['apikey'],
      'gid': auth['gid'],
      'token': auth['token'],
      'rating': rating,
    }, galleryLink: auth['galleryLink']);
    return !res.error;
  }

  /// 收藏。
  Future<bool> favorite(String gid, String token,
      {String id = '0', String? galleryLink}) async {
    final origin = ehSiteOrigin(galleryLink, fallback: ehBaseUrl);
    var res = await post(
        '$origin/gallerypopups.php?gid=$gid&t=$token&act=addfav',
        'favcat=$id&favnote=&apply=Add+to+Favorites&update=1',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'});
    if (res.error) {
      return false;
    }
    if (res.data.isEmpty || res.data[0] != '<') {
      return false;
    } else {
      return true;
    }
  }

  /// 取消收藏（画廊弹窗路径）。
  Future<bool> unfavorite(String gid, String token,
      {String? galleryLink}) async {
    final origin = ehSiteOrigin(galleryLink, fallback: ehBaseUrl);
    var res = await post(
        '$origin/gallerypopups.php?gid=$gid&t=$token&act=addfav',
        'favcat=favdel&favnote=&apply=Apply+Changes&update=1',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'});
    if (res.error || res.data.isEmpty || res.data[0] != '<') {
      return false;
    } else {
      return true;
    }
  }

  /// 取消收藏（收藏夹页批量路径）。
  Future<bool> unfavorite2(String gid) async {
    var res = await post(
        '$ehBaseUrl/favorites.php', 'ddact=delete&modifygids%5B%5D=$gid',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'});
    if (res.error) {
      return false;
    } else {
      return true;
    }
  }

  /// 发表评论。
  Future<Res<bool>> comment(String content, String link) async {
    var res = await post(
        link, 'commenttext_new=${Uri.encodeComponent(content)}',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'});

    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    var document = parse(res.data);
    if (document.querySelector('p.br') != null) {
      return Res(null, errorMessage: document.querySelector('p.br')!.text);
    }
    return const Res(true);
  }

  /// 评论投票。
  Future<Res<int>> voteComment(
      Map<String, String> auth, String cid, bool isUp) async {
    var res = await apiRequest({
      'method': 'votecomment',
      'apikey': auth['apikey'],
      'apiuid': auth['apiuid'],
      'comment_id': cid,
      'gid': auth['gid'],
      'token': auth['token'],
      'comment_vote': isUp ? '1' : '-1',
    }, galleryLink: auth['galleryLink']);
    if (res.error) {
      return Res.fromErrorRes(res);
    }
    try {
      var json = jsonDecode(res.data);
      var newScore = json['comment_score'];
      if (newScore is! int) {
        return const Res.error('Failed to get new score');
      }
      return Res(newScore);
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  /// 取归档下载页信息（供 07 下载器调用，本计划不接执行流程）。
  Future<Res<ArchiveDownloadInfo>> getArchiveDownloadInfo(String url) async {
    var res = await request(url);
    if (res.error) {
      return Res.fromErrorRes(res);
    }
    try {
      var document = parse(res.data);
      var body = document.querySelector('div#db')!;
      int index = url.contains('exhentai') ? 1 : 3;
      var origin = body.children[index].children[0];
      var originCost = origin.querySelector('div > strong')!.text;
      var originSize = origin.querySelector('p > strong')!.text;
      var resample = body.children[index].children[1];
      var resampleCost = resample.querySelector('div > strong')!.text;
      var resampleSize = resample.querySelector('p > strong')!.text;
      return Res(ArchiveDownloadInfo(
        originSize,
        resampleSize,
        originCost,
        resampleCost,
        document.querySelector('form#invalidate_form')?.attributes['action'],
      ));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Network', '$e\n$s\n${res.data}');
      return Res.error(e.toString());
    }
  }

  /// 取消并重载归档信息（供 07 调用）。
  Future<Res<ArchiveDownloadInfo>> cancelAndReloadArchiveInfo(
      ArchiveDownloadInfo info) async {
    var url = info.cancelUnlockUrl!;
    var res = await post(url, 'invalidate_sessions=1', headers: {
      'content-type': 'application/x-www-form-urlencoded',
    });
    if (res.error) {
      return Res.fromErrorRes(res);
    }
    try {
      var document = parse(res.data);
      var body = document.querySelector('div#db')!;
      int index = url.contains('exhentai') ? 1 : 3;
      var origin = body.children[index].children[0];
      var originCost = origin.querySelector('div > strong')!.text;
      var originSize = origin.querySelector('p > strong')!.text;
      var resample = body.children[index].children[1];
      var resampleCost = resample.querySelector('div > strong')!.text;
      var resampleSize = resample.querySelector('p > strong')!.text;
      return Res(ArchiveDownloadInfo(
        originSize,
        resampleSize,
        originCost,
        resampleCost,
        document.querySelector('form#invalidate_form')?.attributes['action'],
      ));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'Network', '$e\n$s\n${res.data}');
      return Res.error(e.toString());
    }
  }

  /// 取归档下载真实链接（供 07 调用）。
  Future<Res<String>> getArchiveDownloadLink(String apiUrl, int type) async {
    try {
      var data = type == 1
          ? 'dltype=org&dlcheck=Download+Original+Archive'
          : 'dltype=res&dlcheck=Download+Resample+Archive';
      var res = await post(apiUrl, data, headers: {
        'content-type': 'application/x-www-form-urlencoded',
      });
      if (res.error) {
        return Res.fromErrorRes(res);
      }
      var document = parse(res.data);
      var link = document.querySelector('a')?.attributes['href'];
      if (link == null) {
        return const Res.error('Failed to get download link');
      }
      var res2 = await logDio().get<String>(link);
      document = parse(res2.data);
      var link2 = document.querySelector('a')?.attributes['href'];
      var host = Uri.parse(link).host;
      return Res('https://$host$link2');
    } catch (e) {
      return Res.error(e.toString());
    }
  }
}
