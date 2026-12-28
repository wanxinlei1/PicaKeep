import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart'
    show CookieManager, WebUri;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/tools/translations.dart';

import 'account_webview_login.dart';

/// 登录诊断——WebView 候选 Cookie 摘要：只输出 cookie **名**与 UA 类别/长度，
/// **绝不输出 cookie 值或 UA 全文**。
///
/// 为什么：2026-12-15 真机重登后内置源仍被 CF 挑战，下次日志要能回答
/// 「这次 WebView 登录有没有拿到 `cf_clearance`」「抓到的 UA 是不是真实浏览器
/// UA」。回滚后（114 §10）内置请求不再使用 WebView UA、也不保留 `cf_clearance`，
/// 但这两个字段仍是判断「登录 WebView 自身是否被挑战 / 抓到的是否真实浏览器」
/// 的关键证据：`cfFromWebview=false` 只说明 WebView 未被挑战（正常现象），不再
/// 意味着要保留 clearance；`_submit` 会在保存成功后清掉 jar 里旧 `cf_clearance`
/// （见 [clearStaleNhentaiCfClearance]），落库摘要里的 `cfCleared=true` 证明清理
/// 确实发生。
@visibleForTesting
String nhentaiLoginCandidateDiag({
  required Iterable<String> cookieNames,
  required String userAgent,
}) {
  final names = cookieNames.toList()..sort();
  return 'webview cookies=[${names.join(', ')}] '
      'cfFromWebview=${names.contains('cf_clearance')} '
      'ua=${NhentaiNetwork.uaSourceOf(userAgent)} uaLen=${userAgent.length}';
}

/// 登录诊断——落库后 jar 摘要：只输出 cookie **名**与旧 clearance 清理结果。
///
/// 回滚后（114 §10）请求不再使用 `implicitData[3]` 里的 WebView UA，因此这里
/// 不再输出 `ua=`（避免把「已持久化的登录 UA」误读成「请求实际 UA」；请求实际
/// UA 类别以 `[NH Request]` 的 `ua=` 为准）。登录 UA 仍由
/// `persistAccountCookies` 写入 `implicitData[3]`，其类别/长度见候选摘要
/// [nhentaiLoginCandidateDiag]。
///
/// [cfCleared] 为 null 时省略该字段（保持旧格式，供只关心名称的调用/测试）；
/// 生产 `_submit` 会传：`true` = jar 里原有旧 `cf_clearance` 且已删除；
/// `false` = 原本没有旧值 / 清理失败（此时 `cfInJar` 如实反映旧值是否仍在）。
@visibleForTesting
String nhentaiLoginJarDiag(
  Iterable<String> cookieNames, {
  bool? cfCleared,
}) {
  final names = cookieNames.toList()..sort();
  final cleared = cfCleared == null ? '' : ' cfCleared=$cfCleared';
  return 'saved jar=[${names.join(', ')}] '
      'cfInJar=${names.contains('cf_clearance')}$cleared';
}

/// 清掉 jar 里现有的 `cf_clearance`；返回是否真的删掉了一份旧值。
///
/// 为什么回滚后仍要清（114 §10）：2026-12-15 三份真机日志显示，旧版（Dart 默认
/// UA、无浏览器头、无 clearance）在同节点同时段能打开 `/g/507064/`；新版带着
/// 旧 clearance 或新 WebView clearance + 浏览器 UA/头都被 CF 403 挑战。旧值会
/// 跨版本残留（用户设备上可能还留着 15:47 存下的 clearance），而
/// `persistAccountCookies` 只替换本次提交的 cookie、**不会删**不在 `replacements`
/// 里的旧值；因此保存成功后无条件删除它，保证「登录成功 → jar 无 clearance」，
/// 请求回到旧版形态。
///
/// 为什么不影响保存失败回滚：`persistAccountCookies` 失败时只回滚 `replacements`
/// 推出的 cookie 集合；旧 `cf_clearance` 不在提交集合里，删除放在成功之后，失败
/// 路径根本不会走到这里，旧值原样保留。
///
/// `CookieJarSql.delete` 按 `(name, domain, path)` 精确匹配；clearance 由
/// `persistAccountCookies` 与 `passCloudflare` 写入时都在根路径 `/`、`.nhentai.net`
/// 域，故与 `NhentaiNetwork.logout` 同口径用根 URI（`https://nhentai.net/`）。
@visibleForTesting
bool clearStaleNhentaiCfClearance({
  required CookieJarSql jar,
  required Uri uri,
}) {
  final hadOld = jar.loadForRequest(uri).any(
        (cookie) => cookie.name == 'cf_clearance',
      );
  if (!hadOld) return false;
  jar.delete(uri, 'cf_clearance');
  return true;
}

class NhentaiLoginPage extends StatefulWidget {
  const NhentaiLoginPage({
    super.key,
    this.webviewFactory = createAccountLoginWebview,
    this.submitCredentials,
    this.prepareWebview,
  });

  final AccountLoginWebviewFactory webviewFactory;
  final AccountLoginSubmit? submitCredentials;
  final Future<void> Function()? prepareWebview;

  @override
  State<NhentaiLoginPage> createState() => _NhentaiLoginPageState();
}

class _NhentaiLoginPageState extends AccountCookieLoginState<NhentaiLoginPage> {
  @override
  String get sourceKey => 'nhentai';

  Future<void> _prepare() async {
    final network = NhentaiNetwork();
    if (network.cookieJar == null) {
      final wasLogged = network.logged;
      try {
        await network.init();
      } finally {
        // Reading an old jar while preparing a new login is not authentication.
        network.logged = wasLogged;
      }
    }
    // Desktop WebView uses a separate profile; only the mobile plugin owns this jar.
    if (!App.isMobile) return;
    final manager = CookieManager.instance();
    final url = WebUri('${network.baseUrl}/');
    for (final name in const ['access_token', 'refresh_token']) {
      await manager.deleteCookie(url: url, name: name, domain: '.nhentai.net');
      await manager.deleteCookie(url: url, name: name);
    }
  }

  Future<void> _submit(AccountLoginCandidate candidate) async {
    final network = NhentaiNetwork();
    final jar = network.cookieJar;
    if (jar == null) throw StateError('Cookie 存储尚未初始化'.tl);
    // ⚠️ 回滚（114 §10）：恢复旧版行为——**始终移除** WebView 给的 `cf_clearance`，
    // 不把它提交给 Dio 使用。
    //
    // 为什么（2026-12-15 三份真机日志对比，同节点、同时段、同 URL `/g/507064/`）：
    // - 主力机旧版（Dart 默认 UA、无浏览器头、登录不保留 clearance）能打开 `/g/`；
    // - 备用机新版清掉旧 clearance 后（`cf=false`）仍 403；主力机新版即使 WebView
    //   拿到新 clearance（`cfFromWebview=true`）也 403；`api/v2/*` 却都通过。
    // 结论：保留 `cf_clearance` + 浏览器 UA/头与 Dart 的 TLS/HTTP1.1 指纹不匹配，
    // 反而让 `/g/` 被 CF 挑战；§4.1「保留 clearance 才能过盾」的结论已被推翻。
    // 登录 UA 仍照常由 [persistAccountCookies] 持久化到 `implicitData[3]`，但内置
    // 请求不再显式使用它（见 `NhentaiNetwork.init` 的 BaseOptions）。
    final cookies = Map<String, String>.of(candidate.cookies)
      ..remove('cf_clearance');
    final uri = Uri.parse(network.baseUrl).replace(path: '/');
    // 诊断：只记录 cookie **名**与 UA 类别/长度，绝不记录值（见
    // [nhentaiLoginCandidateDiag]）。候选摘要按 WebView 原始 cookie 记录
    // `cfFromWebview`（空值 clearance 不算），供事后确认「WebView 这次是否被挑战」；
    // 无论是否拿到 clearance，本次提交都会丢弃它。
    final candidateNames = candidate.cookies.entries
        .where((entry) =>
            entry.key != 'cf_clearance' || entry.value.trim().isNotEmpty)
        .map((entry) => entry.key);
    LogManager.addLog(
      LogLevel.info,
      'NH Login',
      nhentaiLoginCandidateDiag(
        cookieNames: candidateNames,
        userAgent: candidate.userAgent ?? '',
      ),
    );
    await persistAccountCookies(
      jar: jar,
      source: ComicSource.require(sourceKey),
      replacements: {uri: cookies},
      identityCookieNames: const {'access_token', 'refresh_token'},
      userAgent: candidate.userAgent,
      authenticate: () async {
        final actual = jar.loadForRequest(uri);
        final matches = actual.any((cookie) =>
            (cookie.name == 'access_token' || cookie.name == 'refresh_token') &&
            cookie.value.isNotEmpty &&
            cookies[cookie.name] == cookie.value);
        if (!matches) {
          throw StateError('未检测到本次登录会话，请重试'.tl);
        }
        return {'token': 'ok'};
      },
    );
    // ⚠️ 旧 `cf_clearance` 清理必须放在 `persistAccountCookies` **成功之后**：
    // - 为什么清：回滚后本次提交已不含 clearance，但 `persistAccountCookies` 只
    //   替换 `replacements` 里的 cookie，不删 jar 里旧值（用户设备可能还留着
    //   15:47 存下的 clearance）。2026-12-15 真机显示旧 clearance 会跨版本残留，
    //   且旧版在无 clearance 时反而能过 `/g/`；登录成功后无条件删除它，保证后续
    //   请求回到「Dart 默认 UA + 无浏览器头 + 无 clearance」的旧版形态。
    // - 为什么不影响回滚：`persistAccountCookies` 失败时只回滚 `replacements` 推出
    //   的 cookie 集合（旧 clearance 不在其中）。删除放在成功之后，失败路径不会
    //   执行到这里，旧值原样保留。
    // - 清理失败（sqlite 异常等）不应把已保存成功的登录判成失败：只记 WARNING；
    //   最终 jar 摘要里的 `cfInJar` 会如实反映旧值是否仍在。
    var cfCleared = false;
    try {
      cfCleared = clearStaleNhentaiCfClearance(jar: jar, uri: uri);
    } catch (error) {
      LogManager.addLog(
        LogLevel.warning,
        'NH Login',
        'cf_clearance cleanup failed: ${error.runtimeType}',
      );
    }
    network.logged = true;
    // 落库后再记一条：确认 jar 里最终有哪些 cookie 名，以及本次是否清掉了旧
    // clearance（`cfCleared=true` 即日志可证的「已清理旧值」）。诊断读取失败只记
    // WARNING，不把已保存成功的登录判成失败。
    try {
      LogManager.addLog(
        LogLevel.info,
        'NH Login',
        nhentaiLoginJarDiag(
          jar.loadForRequest(uri).map((cookie) => cookie.name),
          cfCleared: cfCleared,
        ),
      );
    } catch (error) {
      LogManager.addLog(
        LogLevel.warning,
        'NH Login',
        'jar summary failed: ${error.runtimeType}',
      );
    }
  }

  Future<void> _loginWithWebview() => runLogin(() => collectAndSubmit(
        site: AccountLoginSite.nhentai,
        url: '${NhentaiNetwork().baseUrl}/login/?next=/',
        factory: widget.webviewFactory,
        prepare: widget.prepareWebview ?? _prepare,
        submit: widget.submitCredentials ?? _submit,
      ));

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return withLoginBackHandling(Scaffold(
      appBar: AppBar(title: Text('Nhentai 登录'.tl)),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Center(
          child: SizedBox(
            width: 460,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Nhentai 使用网页登录。点击下方按钮，在打开的网页中完成登录，登录成功后关闭网页即可自动返回。'.tl,
                  style: const TextStyle(fontSize: 15),
                ),
                const SizedBox(height: 20),
                if (loginError != null) ...[
                  Text(loginError!, style: TextStyle(color: colorScheme.error)),
                  const SizedBox(height: 12),
                ],
                FilledButton.icon(
                  onPressed: logging ? null : _loginWithWebview,
                  icon: logging
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.arrow_outward, size: 16),
                  label: Text(logging ? '等待网页登录…'.tl : '在 Webview 中登录'.tl),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
  }
}
