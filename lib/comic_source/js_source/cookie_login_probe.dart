import 'dart:convert';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart';
import 'package:dio_cookie_manager/dio_cookie_manager.dart';
import 'package:html/parser.dart' as html;

/// 网页内仅读取身份判据和站点地址，账号、正文与 Cookie 均不经 JS 桥返回。
const wnacgWebviewEvidenceScript = r'''(() => {
  function visible(element) {
    if (!element || element.getClientRects().length === 0) return false;
    const style = getComputedStyle(element);
    return style.visibility === 'visible' && style.opacity !== '0';
  }

  let verified = false;
  if (document.body && document.readyState !== 'loading') {
    const blocker = Array.from(document.querySelectorAll(
        'input[name="login_pass"], input[type="password"], #challenge-form, #challenge-running'
    )).some(visible);
    if (!blocker) {
      const logoutLabel = /^退出\s*登[入錄录]$/;
      const sameSiteLogoutLink = Array.from(document.links).some(link =>
          link.origin === location.origin && link.pathname === '/users-logout.html' &&
          logoutLabel.test(link.innerText.trim()) && visible(link));
      const profileTitle = /^我的空[間间](?:\s*[-–—|｜].*|\s*)$/.test(document.title.trim());
      if (sameSiteLogoutLink) {
        verified = true;
      } else if (profileTitle) {
        const accountLabel = /^\s*[帳账賬][號号][ \t]*[:：][ \t]*[^\s：:]/;
        const profileMenu = /^\s*(?:個人資料|个人资料|我的書架|我的书架)\s*$/;
        const lines = document.body.innerText.split('\n');
        const logoutControl = Array.from(document.querySelectorAll(
            'a, button, input[type="submit"], [role="button"], [onclick]'
        )).some(element => logoutLabel.test((element.innerText || element.value || '').trim()) &&
            visible(element) && (element.tagName !== 'A' || !element.hasAttribute('href') ||
                element.origin === location.origin || element.protocol === 'javascript:'));
        verified = logoutControl && lines.some(line => accountLabel.test(line)) &&
            lines.some(line => profileMenu.test(line));
      }
    }
  }
  return JSON.stringify({origin: location.origin, path: location.pathname, verified});
})()''';

/// wnacg 的官方域名集合（裸域 / www / 移动版）。
///
/// 登录页与登录后页面可能落在其中任意一个：站点会把裸域 302 到 `www.wnacg.com`，
/// 移动端是 `m.wnacg.com`；而源 `wnacg.js` 的 `baseUrl` 默认是裸域（`domain0` 默认
/// 值 `wnacg.com`），收藏等请求都发往裸域。因此登录地址校验与 Cookie 落盘（官方域
/// 统一写父域 `.wnacg.com`，见 `pages/settings/source_cookie_login_dialog.dart`）
/// 必须共用同一份名单，不能在别处再写一份字面量。
const Set<String> wnacgOfficialHosts = <String>{
  'wnacg.com',
  'www.wnacg.com',
  'm.wnacg.com',
};

/// 确认按钮采集的一次站点身份快照，后续读 Cookie 与验证使用同一个 origin。
class WnacgWebviewPage {
  const WnacgWebviewPage._(this.origin, this.path, this.verified);

  final Uri origin;
  final String path;
  final bool verified;

  /// 部分桌面 WebView 会把 JS 返回的 JSON 字符串再编码一层。
  static WnacgWebviewPage? decode(Object? value) {
    try {
      for (var i = 0; i < 2 && value is String; i++) {
        value = jsonDecode(value);
      }
    } on FormatException {
      return null;
    }
    if (value is! Map) return null;
    final rawOrigin = value['origin'];
    final path = value['path'];
    final verified = value['verified'];
    if (rawOrigin is! String ||
        path is! String ||
        !path.startsWith('/') ||
        verified is! bool) {
      return null;
    }
    final uri = Uri.tryParse(rawOrigin);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return null;
    }
    return WnacgWebviewPage._(uri.replace(path: '/'), path, verified);
  }

  /// 接受原站点及其 HTTPS 升级。已知官方站点的移动版和 www 可各自保留会话。
  /// 自定义镜像发生跨域跳转时，由用户确认实际域名再读 Cookie。
  bool matchesLoginUrl(Uri url) {
    if (url.userInfo.isNotEmpty) return false;
    if (url.host == origin.host) {
      return (url.scheme == origin.scheme && url.port == origin.port) ||
          (url.scheme == 'http' &&
              url.port == 80 &&
              origin.scheme == 'https' &&
              origin.port == 443);
    }
    return wnacgOfficialHosts.contains(url.host) &&
        wnacgOfficialHosts.contains(origin.host) &&
        ((url.scheme == 'https' && url.port == 443) ||
            (url.scheme == 'http' && url.port == 80)) &&
        origin.scheme == 'https' &&
        origin.port == 443;
  }
}

/// 仅保留身份判断需要的响应字段。
typedef CookieProbeResponse = ({int status, String body});

/// 测试替换 HTTP 收发，保留与生产相同的状态码和正文判断。
typedef FreeCookieProbe = Future<CookieProbeResponse> Function(
    Uri uri, List<Cookie> cookies);

/// 只读验证使用独立临时 jar，避免旧账号凭据使访客请求也通过。
/// 通用源只检查站点可达。wnacg 1.0.6 使用源的 loadFolders 只读页面，
/// 不能直接调用 loadFolders，因为它对 200 登录页也会返回空集合。
Future<String?> checkFreeCookies(
  String jsKey,
  Uri origin,
  List<Cookie> cookies, {
  FreeCookieProbe? probe,
  WnacgWebviewPage? webviewPage,
}) async {
  final wnacg = jsKey == 'wnacg';
  if (wnacg && webviewPage != null) {
    if (webviewPage.origin != origin) {
      return '登录页面和 Cookie 的站点地址不一致，请重新打开网页登录';
    }
    if (webviewPage.verified) return null;
  }
  final webviewHint = wnacg && webviewPage != null ? _wnacgWebviewHint : null;
  final uri = wnacg ? origin.resolve('/users-addfav-id-210814.html') : origin;
  try {
    final response = probe != null
        ? await probe(uri, cookies)
        : await _request(uri, cookies, followRedirects: !wnacg);
    final status = response.status;
    if (wnacg && status >= 300 && status < 400) {
      return webviewHint ?? '收藏页面发生跳转，无法确认登录。请确认站点域名，并在登录完成后重试';
    }
    if (status == 401 || status == 403) {
      return webviewHint ?? '站点返回 HTTP $status，请确认登录状态和站点域名';
    }
    if (status < 200 || status >= 400 || (wnacg && status != 200)) {
      return webviewHint ?? '站点返回 HTTP $status，未通过验证，请确认域名是否正确';
    }
    if (!wnacg) return null;
    final error = _checkWnacgFolderPage(origin, response.body);
    return error == null ? null : webviewHint ?? error;
  } on DioException catch (error) {
    return webviewHint ?? '无法访问 ${uri.host}（${error.type.name}），请检查网络与域名';
  } catch (_) {
    // 不向 UI 或日志传递可能含请求头、响应正文的异常。
    return webviewHint ?? '无法验证 ${uri.host} 的登录状态，请稍后重试';
  }
}

const _wnacgWebviewHint = '当前页面无法确认登录，请打开网页里的「我的空间」，再点「我已登录」';

/// 只认收藏夹控件或明确的退出链接，忽略脚本、正文和其它下拉列表。
/// 登录表单优先于正向信号。空白、验证页、页面改版均不能确认身份。
String? _checkWnacgFolderPage(Uri origin, String body) {
  final document = html.parse(body);
  if (document.querySelector('input[name="login_pass"], '
          'form[action*="users-check_login"], a[href*="users-login.html"]') !=
      null) {
    return '网页仍显示登录入口，请先在网页中完成登录后重试';
  }
  const unknown = '未能从收藏页面确认登录，未保存 Cookie。请确认域名和登录状态后重试';
  if (document.querySelector('#challenge-form, #challenge-running, '
          'script[src*="/cdn-cgi/challenge-platform/"]') !=
      null) {
    return unknown;
  }
  for (final select in document.querySelectorAll(
      'select[name="favc_id"], select#favc_id, form[action*="users-save_fav-id-"] select')) {
    if (select.querySelectorAll('option').any(
        (option) => (option.attributes['value'] ?? '').trim().isNotEmpty)) {
      return null;
    }
  }
  // 没有任何收藏夹时，不能靠空列表推定已登录或已退出。
  for (final link in document.querySelectorAll('a[href]')) {
    final target = Uri.tryParse(link.attributes['href']!);
    if (target == null) continue;
    final url = origin.resolveUri(target);
    if (url.scheme == origin.scheme &&
        url.host == origin.host &&
        url.port == origin.port &&
        url.path == '/users-logout.html') {
      return null;
    }
  }
  return unknown;
}

Future<CookieProbeResponse> _request(Uri uri, List<Cookie> cookies,
    {required bool followRedirects}) async {
  final jar = CookieJar();
  await jar.saveFromResponse(uri.replace(path: '/'), cookies);
  final dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 10),
    followRedirects: followRedirects,
    responseType: ResponseType.plain,
    headers: const <String, Object>{
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36',
    },
    validateStatus: (_) => true,
  ));
  dio.interceptors.add(CookieManager(jar));
  try {
    final response = await dio.getUri<String>(uri);
    return (status: response.statusCode ?? 0, body: response.data ?? '');
  } finally {
    dio.close(force: true);
  }
}
