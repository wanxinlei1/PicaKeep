/// 网络可用性探针（124 §124.14 / §124.15）。
///
/// 用户 2026-12-26 真机反馈：断网 / 没开代理时，导入引导页在「导入包内数据…」
/// 之后的「匹配已下载作品…」会白跑一堆失败；匹配入口（匹配覆盖档 / 未覆盖档 /
/// 仅重试失败 / 匹配全部未匹配）也会在没有网络时开跑、批量失败。用户要求
/// 「导入包内数据前先检查网络可用性；不通就暂停、等用户开代理后点继续」，
/// 匹配入口同理。
///
/// ## 判据（必须保持）
/// - 探针目标是**无需登录就能访问的公开站点**（见 [defaultNetworkProbeHosts]，
///   首选 Pixiv 首页）；只发一个轻量 HEAD 请求。**任意一个 host 收到任意
///   HTTP 响应**（状态码任意，403 / Cloudflare 挑战 / 405 / 5xx 都算）就判
///   「网络通」——站点自身被 CF 拦 / 未登录是源的问题，交给
///   `venera_match_precheck` 的静态预检提示，不混为一谈。
/// - **全部**候选 host 都超时 / 连接失败 / DNS 失败 / TLS 失败（没有任何一个
///   拿到 HTTP 响应）= 「网络不通」。
/// - 不看任何源的登录态、不按「已启用源」筛目标：登录与源可用性是预检的事，
///   而且已启用源可能全部需要登录或全部被停用，拿它们当探针会误判。
///
/// 纯函数 + 注入点：判定（[checkNetworkReachability]）、闸门循环
/// （[runNetworkReachabilityGate]）都不做真实 IO；真实 HTTPS 只在
/// [probeNetworkHost] / [defaultNetworkReachabilityProbe]，测试注入替身。
library;

import 'dart:async';
import 'dart:io';

import 'package:picakeep/base.dart' show appdata;

/// 单个 host 的探测函数：返回 true = 从该 host 拿到了 HTTP 响应（状态码任意）。
typedef NetworkHostReachability = Future<bool> Function(String host);

/// 网络可用性探针函数：返回 true = 网络可用。
typedef NetworkReachabilityProbe = Future<bool> Function();

/// 默认探测超时：单个 host 从发请求到拿到响应头的总上限（短超时，不拖住
/// 导入 / 匹配入口太久）。
const Duration defaultNetworkProbeTimeout = Duration(seconds: 5);

/// 默认探测目标（按优先级；并发探测，任意一个拿到 HTTP 响应即算通）：
///
/// 1. `www.pixiv.net` —— Pixiv 首页，无需登录即可访问，日常网络下稳定；
/// 2. `nhentai.net`；
/// 3. `e-hentai.org` —— 表站首页，不要求登录。
///
/// ⚠️ 只用**无需登录就能访问**的公开站点；不要换成需要登录才判定的源，也
/// 不要看登录态（登录 / 源可用性仍交给匹配前预检）。
const List<String> defaultNetworkProbeHosts = <String>[
  'www.pixiv.net',
  'nhentai.net',
  'e-hentai.org',
];

/// 从站点地址（完整 URL 或裸 host[:port]）里取出可探测的 host；空 / 非法 → null。
///
/// 保留显式端口（单测用本地 HTTP server 时传 `127.0.0.1:<port>`），去掉
/// scheme / 路径 / 大小写差异。
String? probeHostFromSiteUrl(String? url) {
  final raw = url?.trim() ?? '';
  if (raw.isEmpty) return null;
  final withScheme = raw.contains('://') ? raw : 'https://$raw';
  final uri = Uri.tryParse(withScheme);
  if (uri == null) return null;
  final host = uri.host.trim().toLowerCase();
  if (host.isEmpty) return null;
  return uri.hasPort ? '$host:${uri.port}' : host;
}

/// 判定网络是否可用：对 [hosts] 并发探测，**任意一个**拿到 HTTP 响应 → true；
/// **全部**失败 → false。
///
/// [probeHost] 抛出的任何异常都按「该 host 不通」处理，不向外冒泡；候选为空
/// 时没有探测目标，按「不通」处理（调用方负责不把空候选当成真实网络不可用——
/// 生产固定候选见 [defaultNetworkProbeHosts]，不会为空）。
Future<bool> checkNetworkReachability({
  required List<String> hosts,
  required NetworkHostReachability probeHost,
}) async {
  final candidates = <String>[];
  for (final host in hosts) {
    final normalized = probeHostFromSiteUrl(host);
    if (normalized == null || candidates.contains(normalized)) continue;
    candidates.add(normalized);
  }
  if (candidates.isEmpty) return false;
  final results = await Future.wait<bool>(
    candidates.map((host) async {
      try {
        return await probeHost(host);
      } catch (_) {
        return false;
      }
    }),
  );
  return results.any((reachable) => reachable);
}

/// 网络可用性闸门的控制流（124 §124.14）：探针不通 → 调 [onUnavailable] 等用户
/// 决定；返回 true（用户点「继续」）→ 重新探；返回 false（用户取消）→ 闸门
/// 返回 false，调用方中止后续流程。探针 / 弹窗回调抛异常都按「不通 / 取消」处理。
///
/// 循环只在这里，页面只负责「弹暂停框、等用户点按钮」这一件事——导入引导页
/// 与匹配入口共用同一套控制流。
Future<bool> runNetworkReachabilityGate({
  required Future<bool> Function() probe,
  required Future<bool> Function() onUnavailable,
}) async {
  while (true) {
    var reachable = false;
    try {
      reachable = await probe();
    } catch (_) {
      reachable = false;
    }
    if (reachable) return true;
    var retry = false;
    try {
      retry = await onUnavailable();
    } catch (_) {
      retry = false;
    }
    if (!retry) return false;
  }
}

/// 生产默认探针：并发探测 [defaultNetworkProbeHosts]（Pixiv 首页优先，nhentai /
/// e-hentai 备用），任意一个拿到 HTTP 响应即算网络可用；全部超时 / 连接失败
/// 才算不通。
Future<bool> defaultNetworkReachabilityProbe() {
  return checkNetworkReachability(
    hosts: defaultNetworkProbeHosts,
    probeHost: (host) => probeNetworkHost(host),
  );
}

/// 对一个 host 做真实轻量探测：HEAD `/`，短超时。
///
/// 收到**任意 HTTP 响应**（含 403 / Cloudflare 挑战 / 405 / 5xx）→ true；
/// 超时 / 连接失败 / DNS 失败 / TLS 失败 → false。不跟随重定向：3xx 也是
/// 「拿到了响应」，没必要再去连重定向目标。
///
/// 代理口径与 App 在线请求一致：手填代理 `settings[8]` 优先（与
/// `app_dio.dart` 的 `RetryHttpClientAdapter` 同写法），否则由 dart:io 默认的
/// `findProxyFromEnvironment` 走系统代理 / 直连。
///
/// [secure] 只为单测用本地明文 HTTP server 验证「403 算通 / 挂起算超时」；
/// 生产固定 HTTPS。
Future<bool> probeNetworkHost(
  String host, {
  Duration timeout = defaultNetworkProbeTimeout,
  bool secure = true,
}) async {
  final target = probeHostFromSiteUrl(host);
  if (target == null) return false;
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final manualProxy = _manualProxyAddress();
    if (manualProxy != null) {
      client.findProxy = (_) => 'PROXY $manualProxy';
    }
    return await _headReachable(client, target, secure: secure).timeout(timeout);
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// 发出 HEAD 请求并等到响应头；收到任何状态码都返回 true。
Future<bool> _headReachable(
  HttpClient client,
  String target, {
  required bool secure,
}) async {
  final request = await client.headUrl(
    Uri.parse('${secure ? 'https' : 'http'}://$target/'),
  );
  request.followRedirects = false;
  final response = await request.close();
  // HEAD 没有响应体；把流交出去是防连接被挂住，失败也不影响「已经收到响应」。
  unawaited(response.drain<void>().then<void>((_) {}, onError: (Object _) {}));
  return true;
}

/// 手填代理（settings[8]，与 App 在线请求同口径）；空 / '0' / 设置未就绪 → null。
String? _manualProxyAddress() {
  try {
    final manual = appdata.settings[8].trim();
    if (manual.isEmpty || manual == '0') return null;
    return manual;
  } catch (_) {
    return null;
  }
}
