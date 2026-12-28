import 'package:picakeep/network/cookie_jar.dart';

/// igneous cookie 名。网络层不能 import pages/，故此处独立定义；
/// 值必须与 `eh_cookie_management_view.dart` 的 kEhIgneousCookieName 一致
/// （由 `test/eh_igneous_fetch_test.dart` 锁定）。
const String ehIgneousName = 'igneous';

/// 是否为可用的 igneous 值：非空、且不是站点受限标记 `mystery` / `null`
/// （大小写不敏感）。
bool isUsableEhIgneous(String? value) {
  if (value == null) return false;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return false;
  final lower = trimmed.toLowerCase();
  return lower != 'mystery' && lower != 'null';
}

/// 从 Set-Cookie 响应头里取 igneous 的原始值。
///
/// 手工按 `;` 切出第一段 `name=value`，不依赖 `Cookie.fromSetCookieValue`
/// 的属性解析：站点下发的属性（expires 等）格式异常时不应丢掉值本身。
/// 多条头按顺序取第一条值为非空的 igneous；没有则返回 null。
String? igneousValueFromSetCookieHeaders(List<String> setCookieHeaders) {
  for (final header in setCookieHeaders) {
    final firstSegment = header.split(';').first;
    final separator = firstSegment.indexOf('=');
    if (separator < 0) continue;
    final name = firstSegment.substring(0, separator).trim();
    if (name != ehIgneousName) continue;
    final value = firstSegment.substring(separator + 1).trim();
    if (value.isNotEmpty) return value;
  }
  return null;
}

/// 读取两域 jar 中任意同名 cookie 的原始值：preferredHost 优先，缺则另一域。
///
/// host 顺序为 `[preferredHost, 'e-hentai.org', 'exhentai.org']` 去重；每个
/// host 取 `loadForRequest` 返回列表里**最后一个**同名 cookie（与
/// [CookieJarSql.loadForRequest] 上 `getCookies` 的「后者覆盖」语义一致），
/// 值 trim 后非空即返回。
String? readStoredEhCookie(
  CookieJarSql jar,
  String name, {
  String? preferredHost,
}) {
  final hosts = <String>[
    if (preferredHost != null && preferredHost.trim().isNotEmpty)
      preferredHost.trim().toLowerCase(),
    'e-hentai.org',
    'exhentai.org',
  ];
  final seen = <String>{};
  for (final host in hosts) {
    if (!seen.add(host)) continue;
    final cookies = jar.loadForRequest(Uri.parse('https://$host/'));
    final matches = cookies.where((cookie) => cookie.name == name);
    if (matches.isEmpty) continue;
    final value = matches.last.value.trim();
    if (value.isNotEmpty) return value;
  }
  return null;
}

/// 读取两域 jar 中的 igneous 原始值：委托 [readStoredEhCookie]。
String? readStoredEhIgneous(CookieJarSql jar, {String? preferredHost}) =>
    readStoredEhCookie(jar, ehIgneousName, preferredHost: preferredHost);

/// 候选 cookie 缺 igneous 且旧值可用时合并旧值；返回新 map，不修改入参。
///
/// 候选已有非空 igneous（用户手填/登录抓取）时原样返回候选值，不用旧值
/// 覆盖；旧值不可用（空 / mystery / 'null'）时不合并。
Map<String, String> mergeEhIgneousCandidate({
  required Map<String, String> candidate,
  required String? stored,
}) {
  final existing = candidate[ehIgneousName];
  if (existing != null && existing.trim().isNotEmpty) {
    return Map<String, String>.of(candidate);
  }
  if (!isUsableEhIgneous(stored)) {
    return Map<String, String>.of(candidate);
  }
  return {...candidate, ehIgneousName: stored!.trim()};
}
