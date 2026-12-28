// 通用「网页登录」页（宿主兜底）：用 WebView 打开站点，让用户自己完成登录
// （含滑动验证码 / 二次验证这类宿主编排不了的步骤），点「我已登录」后抓走该站点
// 当前的全部 Cookie，交给「粘贴 Cookie 登录」同一套验证 / 落盘逻辑。
//
// ## 为什么需要它
//
// venera 的网页登录判据是源自己声明的 `loginWithWebview`（登录页 URL +
// `checkStatus(url, title)`）。但很多源只有 `account.login`（或只有
// `loginWithCookies`），没有 `loginWithWebview`：
// - 绅士漫畫（wnacg）的登录带滑动验证码，源的 `account.login` 永远拿不到
//   「登錄成功」（venera 同样失败）；
// - 只有 Cookie 字段的源要求用户自己去浏览器抠 Cookie，本来可以自动抓。
// 这两类站点都没有可用的网页登录入口。宿主的兜底就是：打开网页让用户手动登录，
// 再把登录态（Cookie）搬进源自己的 CookieJar。
//
// ## 为什么「登录成功」要用户手动确认
//
// 宿主不知道任意站点的「登录成功」长什么样：venera 靠源声明的
// `checkStatus(url, title)`，这里没有声明就无从判断。用「Cookie 数量变多 / 出现
// 某个 Cookie 名」这类启发式判据，会在没登上时也提示成功，用户下一次请求才发现
// 还是游客——比不做更糟。所以出口只有一个：用户看到页面已经登录，自己点确认。
//
// ## 为什么抓 Cookie 走 CookieManager 而不是 document.cookie
//
// HttpOnly 的会话 Cookie（多数站点的登录态）在 `document.cookie` 里读不到；
// WebView 自己的 CookieManager 里是有的。
//
// ## 与「粘贴 Cookie 登录」的关系
//
// 抓到的 name/value 序列化回标准 Cookie 串，交给 `submitFreeCookieLogin`
// （`pages/settings/source_cookie_login_dialog.dart`）——站点验证、写 jar、
// token 镜像、「验证失败不落盘」的口径只有那一份实现，两条兜底入口不能各写一半。
//
// ## 平台差异
//
// 移动端：`AppWebview`（flutter_inappwebview）嵌在本页里，底部常驻「我已登录」。
// 桌面端：`DesktopWebview` 是**独立原生窗口**，本页给说明 +「重新打开登录窗口」；
// Cookie 从那个窗口的浏览器里读。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart'
    show InAppWebViewController;
import 'package:picakeep/comic_source/js_source/cookie_domain_inference.dart';
import 'package:picakeep/comic_source/js_source/cookie_login_probe.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/settings/source_cookie_login_dialog.dart';
import 'package:picakeep/tools/translations.dart';

import 'webview.dart';

/// 「网页登录」按钮 / 地址确认对话框标题的文字。
///
/// 抽成常量让登录页与测试按同一字符串断言。
const String kGenericWebviewLoginLabel = '网页登录';

/// 网页登录页里「我已登录」确认按钮的文字。
const String kGenericWebviewConfirmLabel = '我已登录';

/// 把用户输入的站点地址规范成可打开的 URL；非法返回 null。
///
/// 为什么接受「裸域名」：对话框的默认值是从源设置里猜出来的域名（如
/// `wnacg.com`），让用户为了打开网页还得手打 `https://` 没有意义。补全后必须是
/// http/https：WebView 打不开其它 scheme，Cookie 也无从按 host 归档。
Uri? normalizeGenericWebviewLoginUrl(String raw) {
  final text = raw.trim();
  // 含空白的输入按非法处理：`Uri.tryParse` 对部分空白（如主机名里的空格）也可能
  // 返回一个对象，交给 WebView 只会得到一个打不开的地址。
  if (text.isEmpty || RegExp(r'\s').hasMatch(text)) return null;
  final withScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*://').hasMatch(text)
      ? text
      : 'https://$text';
  final uri = Uri.tryParse(withScheme);
  if (uri == null) return null;
  if (uri.scheme != 'https' && uri.scheme != 'http') return null;
  if (uri.host.isEmpty) return null;
  return uri;
}

/// 用猜出来的域名拼对话框的默认地址（只是提示值，用户可改）；猜不到返回空串。
String defaultGenericWebviewLoginUrl(String host) {
  final normalized = normalizeCookieHost(host);
  if (normalized == null || normalized.isEmpty) return '';
  return 'https://$normalized/';
}

/// 抓 Cookie 用的「站点根」：scheme + host（+ 端口），路径固定为 `/`。
///
/// 为什么不用用户填的完整地址：登录页可能在 `/users-login.html` 这类子路径上，
/// 而 Cookie 是按 host / path 归档的；用站点根去读才能拿到对该 host 生效的全部
/// Cookie（含 `path=/` 的会话 Cookie）。
Uri genericWebviewCookieOrigin(Uri url) => Uri(
      scheme: url.scheme,
      host: url.host,
      port: url.hasPort ? url.port : null,
      path: '/',
    );

/// 把 WebView 抓到的 `name → value` 序列化成标准 Cookie 串。
///
/// 值里出现分号时用双引号包住：`parseCookieHeader`（粘贴入口的解析器）支持引号内
/// 的分号，而 `document.cookie` / `Set-Cookie` 也允许这种写法。
///
/// 值里出现引号或反斜杠时**丢弃该条**：Cookie 串没有可用的转义方式（解析器不做
/// 反转义），硬写会把值改坏——写进 jar 的就不是站点真正认的那串凭据了。RFC 6265
/// 的合法 cookie-octet 本来就不含这两个字符，现实中的会话 Cookie 不会命中。
String serializeWebviewCookies(Map<String, String> cookies) {
  final parts = <String>[];
  for (final entry in cookies.entries) {
    final name = entry.key.trim();
    if (name.isEmpty) continue;
    final value = entry.value;
    if (value.contains('"') || value.contains('\\')) continue;
    parts.add(value.contains(';') ? '$name="$value"' : '$name=$value');
  }
  return parts.join('; ');
}

/// 「我已登录」之后的一次收尾结果。
///
/// 成功时带上 [FreeCookieLoginResult]（条数用于提示文案），失败时 [message] 是
/// 给用户看的原因，页面据此留在网页页上让用户重试。
class GenericWebviewLoginOutcome {
  const GenericWebviewLoginOutcome._({this.result, this.message = ''});

  const GenericWebviewLoginOutcome.success(FreeCookieLoginResult result)
      : this._(result: result);

  const GenericWebviewLoginOutcome.failure(String message)
      : this._(message: message);

  final FreeCookieLoginResult? result;
  final String message;

  bool get ok => result?.ok ?? false;
}

/// 抓 Cookie 的最多尝试次数。
///
/// ## 为什么要重试
///
/// 真机实测（2026-12-12）：在网页里登录成功后**立刻**点「我已登录」，常常抓不到
/// 会话 Cookie；等几秒、或在网页里刷新一次才拿得到。成因是站点登录后的
/// `Set-Cookie` 有延迟（多为一次 302 跳到首页、或服务端建会话要一小段时间），
/// 而 `getCookies(origin)` 读的是**当下**的 WebView cookie store。
///
/// 所以「一次没抓到就报错」对用户不公平——他没做错任何事。改成短间隔重试：
/// 五次覆盖约 2 秒，足够一次登录跳转 + 会话建立落地；仍拿不到才提示用户。
///
/// 重试只解决抓取时机。手动确认触发提交，Cookie 名只能初筛，身份由提交层检查。
const int _kCookieHarvestAttempts = 5;

/// 重试之间的等待：够一次短跳转落地，又不至于让用户觉得卡住。
const Duration _kCookieHarvestRetryDelay = Duration(milliseconds: 400);

/// 点「我已登录」后的完整收尾：抓 Cookie → 初筛 → 序列化 → 交给宿主验证并落盘。
///
/// 抽成顶层函数（不写在页面 State 里）是为了**不起 Widget 树**就能验证顺序语义：
/// 抓取必须在前、空 Cookie 不提交、写入失败不 pop。真实 WebView 在单测环境不可用，
/// 页面 State 只负责把它和 UI 状态接起来。
///
/// ## 为什么还要判「像不像登录态」
///
/// 真机实测（2026-12-12）：用户先在网页里点了**退出登录**，再回 App 点「我已登录」，
/// 竟然还是把 Cookie 写了进去、标记成已登录。
///
/// 原因是 `getCookies(origin)` 拿的是该域**全部** Cookie —— 已登出的站点仍会留着
/// Cloudflare 的 `cf_clearance` / `__cf_bm` 之类非登录用途的 Cookie。于是
/// 「非空」就通过，而落盘前的验证只到「请求站点根返回 2xx/3xx」，站点根对**未登录**
/// 访问同样返回 200。两道关都拦不住「其实没登录」。
///
/// [requiredCookieNames] 非空时用**源声明的字段**精确判（`loginWithCookies.fields`，
/// 如 ehentai 的 `ipb_member_id` / `ipb_pass_hash`）；否则退回「会话类 Cookie 名」
/// 启发式（见 [hasLikelySessionCookie]）。
Future<GenericWebviewLoginOutcome> finishGenericWebviewLogin({
  required Future<Map<String, String>> Function() readCookies,
  required Future<FreeCookieLoginResult> Function(String cookieText)
      persistCookies,
  List<String> requiredCookieNames = const <String>[],
}) async {
  // 抓取 + 判据合并成「重试到拿到会话 Cookie 为止」：两个失败原因（读失败 / 只有
  // 非会话 Cookie）都可能是登录跳转还没落地，逐轮重试；最后一轮的结果用于报错措辞。
  Map<String, String> cookies = const <String, String>{};
  Object? readError;
  var sawSessionCookie = false;
  for (var attempt = 0; attempt < _kCookieHarvestAttempts; attempt++) {
    readError = null;
    try {
      cookies = await readCookies();
    } catch (error) {
      readError = error;
      cookies = const <String, String>{};
    }
    sawSessionCookie = cookies.isNotEmpty &&
        hasLikelySessionCookie(cookies, requiredNames: requiredCookieNames);
    if (sawSessionCookie) break;
    if (attempt + 1 < _kCookieHarvestAttempts) {
      // 让位给 WebView 的登录跳转 / 会话建立。
      await Future<void>.delayed(_kCookieHarvestRetryDelay);
    }
  }

  if (readError != null) {
    final message = readError is StateError ? readError.message : '$readError';
    return GenericWebviewLoginOutcome.failure('读取网页 Cookie 失败：$message');
  }
  if (cookies.isEmpty) {
    return const GenericWebviewLoginOutcome.failure(
        '没有读到任何 Cookie：请确认已经在该网页里完成登录，并且页面已加载完成');
  }
  if (!sawSessionCookie) {
    return GenericWebviewLoginOutcome.failure(requiredCookieNames.isEmpty
        ? '没有检测到登录状态：网页里只留下 ${cookies.length} 条非登录用途的 Cookie'
            '（如 Cloudflare 的缓存校验）。请确认已在该网页里**成功登录**'
            '（而不是刚退出），并在登录完成后稍等页面跳转结束再点「我已登录」。'
        : '没有检测到登录状态：该源需要 ${requiredCookieNames.join("、")} '
            '这几项 Cookie，但网页里没有读到（可能还没登录成功，或登录跳转未结束）。');
  }
  final cookieText = serializeWebviewCookies(cookies);
  if (cookieText.isEmpty) {
    return const GenericWebviewLoginOutcome.failure(
        '读到的 Cookie 都无法写入（名称或值格式不合法），请刷新网页后重试');
  }
  try {
    final result = await persistCookies(cookieText);
    if (!result.ok) return GenericWebviewLoginOutcome.failure(result.message);
    return GenericWebviewLoginOutcome.success(result);
  } catch (error) {
    final message = error is StateError ? error.message : '$error';
    return GenericWebviewLoginOutcome.failure('写入 Cookie 失败：$message');
  }
}

/// 同一次确认只使用同一站点的证据和 Cookie。读取期间若发生跳转，丢弃快照再试。
Future<GenericWebviewLoginOutcome> finishWnacgWebviewLogin({
  required Uri loginUrl,
  required Future<Object?> Function() readPage,
  required Future<Map<String, String>> Function(Uri origin) readCookies,
  required Future<FreeCookieLoginResult> Function(
          String cookieText, WnacgWebviewPage page)
      persistCookies,
  List<String> requiredCookieNames = const <String>[],
}) {
  WnacgWebviewPage? capturedPage;
  return finishGenericWebviewLogin(
    requiredCookieNames: requiredCookieNames,
    readCookies: () async {
      capturedPage = null;
      Future<WnacgWebviewPage?> readSnapshot() async {
        try {
          return WnacgWebviewPage.decode(await readPage());
        } catch (_) {
          return null;
        }
      }

      final before = await readSnapshot();
      if (before == null) throw StateError('请等待网页加载完成后重试');
      if (!before.matchesLoginUrl(loginUrl)) {
        throw StateError('网页已跳转到另一个站点，请返回并确认实际登录域名');
      }
      final Map<String, String> cookies;
      try {
        cookies = await readCookies(before.origin);
      } catch (_) {
        throw StateError('暂时无法获取网页会话，请刷新网页后重试');
      }
      final after = await readSnapshot();
      if (after == null ||
          after.origin != before.origin ||
          after.path != before.path ||
          after.verified != before.verified) {
        throw StateError('网页正在跳转，请等待页面加载完成后重试');
      }
      capturedPage = after;
      return cookies;
    },
    persistCookies: (cookieText) => persistCookies(cookieText, capturedPage!),
  );
}

/// Cookie 名里出现这些片段就认为「可能是登录态」。
///
/// ## 为什么是启发式而不是精确判据
///
/// 源只有声明了 `loginWithCookies.fields` 时才给出精确字段名（那时走精确判据）。
/// 像 `wnacg.js` 这种只用 `account.login`、靠站点 `Set-Cookie` 发会话的源，宿主
/// 无从知道会话 Cookie 叫什么，只能用常见命名兜底。
///
/// 覆盖到的真实形态：`PHPSESSID`（含 `sess`）、`ipb_member_id`（含 `member`）、
/// `access_token` / `refresh_token`（含 `token`）、`uid` / `user_id`（含 `uid`/`user`）。
/// 被排除的典型误判源：Cloudflare 的 `cf_clearance` / `__cf_bm` / `_cfuvid`、
/// 统计类的 `_ga` / `_gid` —— 这些在**登出后仍然存在**，正是本次误判的来源。
final RegExp _sessionCookieNameHint = RegExp(
  r'session|sess|token|auth|login|member|pass|user|uid|account|credential|jwt|sid',
  caseSensitive: false,
);

/// 抓到的 Cookie 里有没有「像登录态」的。
///
/// [requiredNames] 非空 = 源声明了精确字段（`loginWithCookies.fields`），要求**每一项
/// 都有非空值**；为空则用 [_sessionCookieNameHint] 的命名启发式，命中任意一项即可。
bool hasLikelySessionCookie(
  Map<String, String> cookies, {
  List<String> requiredNames = const <String>[],
}) {
  if (requiredNames.isNotEmpty) {
    for (final name in requiredNames) {
      if ((cookies[name] ?? '').isEmpty) return false;
    }
    return true;
  }
  for (final entry in cookies.entries) {
    if ((entry.value).isEmpty) continue;
    if (_sessionCookieNameHint.hasMatch(entry.key)) return true;
  }
  return false;
}

/// 地址输入框下方的说明文字：告诉用户这个默认值**从哪一级推断来**、该不该信。
///
/// 为什么值得单独抽成一个纯函数：文案本身就是这次改动的交付物。默认值可能来自
/// 源声明的注册页（很可信），也可能来自静态扫源文件（可能不准）——两者在输入框里
/// 长得一模一样，用户只能靠这句话判断「要不要改成站点主页」。
String genericWebviewLoginHelperText(
  CookieDomainSource source, {
  bool resolving = false,
}) {
  if (resolving && source == CookieDomainSource.none) {
    return '正在从源声明推断默认地址…';
  }
  return source.hint;
}

/// 「网页登录」前的地址确认框。
///
/// 为什么必须先问：源没有声明 `loginWithWebview.url`，宿主不知道它该打开哪个
/// 页面。猜一个直接打开，猜错就是 404 白页，用户会以为功能坏了；而源设置里的
/// 域名只是默认值——wnacg 的 `domain0` 可能被改成镜像 / 自定义域名。所以把地址
/// 显式摆出来，让用户确认或修改。
///
/// 默认值由 `js_source/cookie_domain_inference.dart` 的四级推断给出：同步部分
/// （①注册页 / ②baseUrl / ③设置默认值）作为首帧初值，[resolveDefault] 再异步补
/// ④读源文件；只有**更可信**的结果才会替换眼前的值（见 [_fillDefault]）。
class GenericWebviewLoginUrlDialog extends StatefulWidget {
  const GenericWebviewLoginUrlDialog({
    super.key,
    this.sourceName = '',
    this.initialGuess = CookieDomainGuess.none,
    this.resolveDefault,
  });

  /// 展示用的源名（为空时不显示）。
  final String sourceName;

  /// 同步推断出的默认值；[CookieDomainGuess.none] 表示同步没结论。
  final CookieDomainGuess initialGuess;

  /// 异步补默认值（读源文件静态扫描等）。返回空结果表示猜不到。
  ///
  /// 只作为**输入框默认值**：用户已经输入的内容不会被覆盖。
  final Future<CookieDomainGuess> Function()? resolveDefault;

  @override
  State<GenericWebviewLoginUrlDialog> createState() =>
      _GenericWebviewLoginUrlDialogState();
}

class _GenericWebviewLoginUrlDialogState
    extends State<GenericWebviewLoginUrlDialog> {
  final _controller = TextEditingController();
  bool _resolvingDefault = false;
  String? _error;

  /// 当前默认值来自哪一级（决定输入框下方的可信度说明）。
  CookieDomainSource _source = CookieDomainSource.none;

  /// 上一次由推断结果**自动填入**的文本。
  ///
  /// 用来区分「用户没动过、可以替换」与「用户已经改过、绝不覆盖」：只比较
  /// `text.isEmpty` 不够——同步默认值填进去之后输入框就非空了，但那一刻用户
  /// 还没看过它。
  String _autoFilled = '';

  @override
  void initState() {
    super.initState();
    final initial = widget.initialGuess;
    if (initial.isNotEmpty) {
      _controller.text = initial.defaultUrl;
      _autoFilled = _controller.text;
      _source = initial.source;
    }
    // ①（注册页）已经是最可信的一级，没有更可信的级别可以再来覆盖它；其余情况
    // 都可能被异步补到更好的结果（②baseUrl / ④静态扫描）。
    if (widget.resolveDefault != null &&
        _source != CookieDomainSource.registerWebsite) {
      _resolvingDefault = true;
      unawaited(_fillDefault());
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _fillDefault() async {
    try {
      final guess = await widget.resolveDefault!();
      if (!mounted || guess.isEmpty) return;
      // ⚠️ 只接受**更可信**的结果：同步已经拿到「设置默认值」时，异步的静态扫描
      // 不能把它冲掉（否则等于让最不可靠的一级反过来覆盖可靠的一级）。
      if (!guess.source.isMoreReliableThan(_source)) return;
      // 用户已经开始输入就不覆盖：默认值只是提示。
      if (_controller.text.trim().isNotEmpty &&
          _controller.text != _autoFilled) {
        return;
      }
      setState(() {
        _controller.text = guess.defaultUrl;
        _autoFilled = _controller.text;
        _source = guess.source;
      });
    } catch (_) {
      // 猜不到默认值不该阻断对话框：用户自己填地址即可。
    } finally {
      if (mounted) setState(() => _resolvingDefault = false);
    }
  }

  void _submit() {
    final uri = normalizeGenericWebviewLoginUrl(_controller.text);
    if (uri == null) {
      setState(() => _error = '请输入有效的站点地址（如 https://example.com/）');
      return;
    }
    Navigator.of(context).pop(uri.toString());
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(kGenericWebviewLoginLabel.tl),
      // 320dp + 大字号时内容会很长：整块可滚动，不靠裁切。
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'App 会用应用内网页打开下面的地址，请你在网页里完成登录'
              '（含验证码）。登录完成后回到 App 点「我已登录」，'
              'App 会抓取该站点的 Cookie 并写入这个源。',
            ),
            if (widget.sourceName.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text('源：${widget.sourceName}',
                  style: TextStyle(fontSize: 12, color: colorScheme.outline)),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: _controller,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.go,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: '登录页地址'.tl,
                hintText: 'https://example.com/',
                helperText: genericWebviewLoginHelperText(
                  _source,
                  resolving: _resolvingDefault,
                ).tl,
                // 说明可能有两行（「从源声明的注册页推断；若打不开，请改成站点主页」），
                // 限死 1 行会被裁成省略号，用户看不到「请改成站点主页」这半句。
                helperMaxLines: 3,
                border: const OutlineInputBorder(),
                suffixIcon: _resolvingDefault
                    ? const Padding(
                        padding: EdgeInsets.all(12),
                        child: SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : null,
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(color: colorScheme.error)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消'.tl),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text('打开'.tl),
        ),
      ],
    );
  }
}

/// 通用网页登录页（见文件头）。
class GenericWebviewLoginPage extends StatefulWidget {
  const GenericWebviewLoginPage({
    super.key,
    required this.url,
    required this.sourceName,
    required this.onConfirm,
    this.requiredCookieNames = const <String>[],
    this.verifyWnacgPage = false,
  });

  /// 要打开的完整地址（已由 [normalizeGenericWebviewLoginUrl] 校验）。
  final Uri url;

  /// 展示用源名。
  final String sourceName;

  /// 源声明的 Cookie 字段名（`loginWithCookies.fields`）。
  ///
  /// 非空时「读到的 Cookie 算不算登录态」用这些字段**精确判**（如 ehentai 的
  /// `ipb_member_id` / `ipb_pass_hash`）；为空则退回会话类 Cookie 名的启发式。
  /// 这里只做提交前初筛。即使命中，访客也可能持有同名 Cookie。
  final List<String> requiredCookieNames;

  /// wnacg 额外验证当前网页，并将 Cookie 限定在实际站点。
  final bool verifyWnacgPage;

  /// 由调用方使用共用入口完成身份验证和 Cookie 落盘。
  final Future<FreeCookieLoginResult> Function(
      String cookieText, WnacgWebviewPage? page) onConfirm;

  @override
  State<GenericWebviewLoginPage> createState() =>
      _GenericWebviewLoginPageState();
}

class _GenericWebviewLoginPageState extends State<GenericWebviewLoginPage> {
  /// 移动端 WebView 的控制器（桌面端不用）。
  InAppWebViewController? _controller;

  /// 桌面端的原生登录窗口（移动端为 null）。
  DesktopWebview? _desktopWindow;

  bool _busy = false;
  bool _desktopOpening = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (!App.isMobile) {
      // 桌面端的 WebView 是独立原生窗口，不在本页 Widget 树里：进入页面就打开，
      // 用户可以立刻开始登录。放在首帧后创建，避免与路由动画抢窗口。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_openDesktopWindow());
      });
    }
  }

  @override
  void dispose() {
    // 页面关闭（返回 / 登录完成）时把桌面窗口一并收掉，不留下一个孤立的浏览器。
    final window = _desktopWindow;
    if (window != null) unawaited(window.close());
    super.dispose();
  }

  Future<void> _openDesktopWindow() async {
    if (_desktopOpening) return;
    setState(() {
      _desktopOpening = true;
      _error = null;
    });
    try {
      if (!await DesktopWebview.isAvailable()) {
        if (!mounted) return;
        setState(() => _error = '当前设备不支持 Webview 登录，请改用「粘贴 Cookie 登录」');
        return;
      }
      if (!mounted) return;
      // 关旧窗口（重新打开时）；close() 是幂等的。
      final previous = _desktopWindow;
      if (previous != null) unawaited(previous.close());
      final window = DesktopWebview(
        initialUrl: widget.url.toString(),
        // 用户关窗不代表登录成功，只影响能不能继续读 Cookie；提交必须由用户
        // 在本页点「我已登录」触发。
        onClose: () {
          if (mounted) setState(() {});
        },
      );
      _desktopWindow = window;
      await window.open();
    } catch (error) {
      if (mounted) setState(() => _error = '打开登录窗口失败：$error');
    } finally {
      if (mounted) setState(() => _desktopOpening = false);
    }
  }

  /// 读当前站点根的全部 Cookie（见文件头「为什么走 CookieManager」）。
  Future<Map<String, String>> _readCookies(Uri origin) async {
    if (App.isMobile) {
      final controller = _controller;
      if (controller == null) {
        throw StateError('网页还没加载完成，请稍候再试');
      }
      return await controller.getCookies(origin.toString()) ?? const {};
    }
    final window = _desktopWindow;
    if (window == null) {
      throw StateError('登录窗口还没打开，请稍候再试');
    }
    return await window.getCookies(origin.toString());
  }

  Future<Object?> _readWnacgPage() async {
    if (App.isMobile) {
      final controller = _controller;
      if (controller == null) return null;
      final raw = await controller.evaluateJavascript(
          source: wnacgWebviewEvidenceScript);
      final page = WnacgWebviewPage.decode(raw);
      final currentUrl = await controller.getUrl();
      if (page == null ||
          currentUrl == null ||
          !currentUrl.isValidUri ||
          page.origin != genericWebviewCookieOrigin(currentUrl.uriValue) ||
          page.path != (currentUrl.path.isEmpty ? '/' : currentUrl.path)) {
        return null;
      }
      return raw;
    }
    final window = _desktopWindow;
    return window == null
        ? null
        : await window.evaluateJavascript(wnacgWebviewEvidenceScript);
  }

  Future<void> _confirm() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final outcome = widget.verifyWnacgPage
        ? await finishWnacgWebviewLogin(
            loginUrl: widget.url,
            readPage: _readWnacgPage,
            readCookies: _readCookies,
            persistCookies: widget.onConfirm,
            requiredCookieNames: widget.requiredCookieNames,
          )
        : await finishGenericWebviewLogin(
            readCookies: () =>
                _readCookies(genericWebviewCookieOrigin(widget.url)),
            persistCookies: (text) => widget.onConfirm(text, null),
            requiredCookieNames: widget.requiredCookieNames,
          );
    if (!mounted) return;
    final result = outcome.result;
    if (!outcome.ok || result == null) {
      setState(() {
        _busy = false;
        _error = outcome.message;
      });
      return;
    }
    setState(() => _busy = false);
    final route = ModalRoute.of(context);
    if (route?.isCurrent != true) return;
    Navigator.of(context).pop(result);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 提交中禁止返回：`submitFreeCookieLogin` 是一次网络往返 + 落盘，中途退出会
      // 让用户看到「已返回」但登录态是否写成无人知晓。与账号页其它登录的「门禁
      // 跟随真实操作」同一口径。
      canPop: !_busy,
      child: Scaffold(
        appBar: App.isMobile
            ? null
            : AppBar(title: Text('${widget.sourceName} 网页登录')),
        body: App.isMobile ? _buildMobileBody() : _buildDesktopBody(),
        bottomNavigationBar: _buildConfirmBar(),
      ),
    );
  }

  Widget _buildMobileBody() => AppWebview(
        initialUrl: widget.url.toString(),
        // singlePage 让 WebView 自带标题栏（页面标题 + 更多菜单），本页只额外提供
        // 底部确认条。
        singlePage: true,
        onStarted: (controller) => _controller = controller,
        onTitleChange: (_, controller) => _controller = controller,
      );

  /// ## 为什么**不做**自动完成登录（2026-12-12 真机撤回）
  ///
  /// 曾经加过一条「标题变化就自动抓、命中会话 Cookie 就自动完成登录」的路径，
  /// 想复刻内置 EH/NH 的「秒成」体验（它们确实把 `(title, reader)` 挂给 WebView
  /// 事件驱动抓取）。**真机立刻暴露问题**：用户只是打开网页、且在网页里已经退出
  /// 登录，页面却自己跳回并标成已登录。
  ///
  /// 根因是宿主**没有**内置源那种权威判据——内置源靠源声明的
  /// `loginWithWebview.checkStatus(url, title)` 判断「这一页是不是登录成功后的页」，
  /// 而通用版只能靠 Cookie 名的启发式（[hasLikelySessionCookie]）。会话类 Cookie
  /// 恰恰不可靠：PHP 站点（`PHPSESSID`）登出后 **session id 往往仍然存在**，只是
  /// 服务端标记为未登录；Cloudflare 的 `cf_clearance` 更是长期驻留。
  ///
  /// 所以自动完成必然误判。**登录是用户的明确意图，只能由用户点「我已登录」表达**；
  /// 抓取延迟的问题改在 [finishGenericWebviewLogin] 里用重试解决，不动判定权。

  Widget _buildDesktopBody() {
    final colorScheme = Theme.of(context).colorScheme;
    final opening = _desktopOpening;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (opening)
              const SizedBox.square(
                dimension: 48,
                child: CircularProgressIndicator(),
              )
            else
              Icon(Icons.open_in_browser, size: 48, color: colorScheme.primary),
            const SizedBox(height: 16),
            Text(
              opening
                  ? '正在打开登录窗口…'
                  : '登录窗口是独立的原生窗口：请在窗口里完成登录（含验证码），'
                      '然后回到本页点「我已登录」。'
                      'Cookie 是从那个窗口读取的，读取前请先不要关闭它。',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: opening ? null : _openDesktopWindow,
              icon: const Icon(Icons.refresh, size: 18),
              label: Text('重新打开登录窗口'.tl),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConfirmBar() {
    final colorScheme = Theme.of(context).colorScheme;
    return Material(
      elevation: 8,
      color: colorScheme.surfaceContainer,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error != null) ...[
                Text(
                  _error!,
                  style: TextStyle(color: colorScheme.error, fontSize: 13),
                ),
                const SizedBox(height: 8),
              ],
              Text(
                widget.verifyWnacgPage
                    ? '在网页登录后点「我已登录」。若首页无法确认，请进入「我的空间」再试。'
                    : '在网页里完成登录后点右边按钮：App 会抓取该站点的 Cookie，'
                        '验证通过后写入 ${widget.url.host}。',
                style: TextStyle(fontSize: 12, color: colorScheme.outline),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                  onPressed: _busy ? null : _confirm,
                  child: _busy
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(kGenericWebviewConfirmLabel.tl),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
