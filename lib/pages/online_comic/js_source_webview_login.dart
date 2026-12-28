// JS 源的网页登录页（venera `account.loginWithWebview` 的宿主实现）。
//
// 为什么单独一个页面、没有复用内置源的 `collectAndSubmit`：
// 那套框架强绑 `AccountLoginSite` 枚举（只有 ehentai / nhentai 两个分支，按固定
// 域名抓固定 cookie 名、按固定标题判断登录成功）。JS 源是任意站点，但**源自己
// 声明了判定规则** `loginWithWebview.checkStatus(url, title)`——所以这里只做通用
// 的事：把 webview 的 URL 与标题喂给源，源说成了就成了，然后调 `onLoginSuccess()`。
//
// 与 venera 的行为对齐：venera 也是在 webview 标题/URL 变化时回调 checkStatus。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart'
    show InAppWebViewController;
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/log.dart';

import 'webview.dart';

/// 登录页打开时把 webview 的「当前 URL + 标题」交给源的 `checkStatus` 判定。
class JsSourceWebviewLoginPage extends StatefulWidget {
  const JsSourceWebviewLoginPage({
    super.key,
    required this.runtime,
    required this.url,
    required this.sourceName,
    required this.onLoggedIn,
  });

  final JsSourceRuntime runtime;

  /// 源声明的登录页地址（`loginWithWebview.url`）。
  final String url;

  /// 展示用源名。
  final String sourceName;

  /// 判定登录成功后的收尾（写本地登录态）。
  final Future<void> Function() onLoggedIn;

  @override
  State<JsSourceWebviewLoginPage> createState() =>
      _JsSourceWebviewLoginPageState();
}

class _JsSourceWebviewLoginPageState extends State<JsSourceWebviewLoginPage> {
  /// 主动轮询间隔。
  ///
  /// 为什么不能只依赖 `onTitleChange`：登录成功后的跳转**常常不改标题**
  /// （nhentai 的判定是 `url === "https://nhentai.net/"`，标题仍是 “Login” 之类），
  /// 只看标题会永远等不到。400ms 是「用户无感」与「不无谓空转」的折中。
  static const Duration _pollInterval = Duration(milliseconds: 400);

  /// 单次 checkStatus 的最短间隔：webview 标题连续变化时避免把源调用打爆。
  static const Duration _minCheckGap = Duration(milliseconds: 250);

  Timer? _poll;
  bool _closed = false;
  bool _checking = false;
  bool _done = false;
  String? _status;

  /// 上一次喂给 checkStatus 的 `url\ntitle`，用来跳过完全没变化的轮询。
  String? _lastSeen;
  DateTime _lastCheckAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _poll = Timer.periodic(_pollInterval, (_) => _tick());
  }

  @override
  void dispose() {
    _closed = true;
    _poll?.cancel();
    _poll = null;
    super.dispose();
  }

  Future<void> _tick() async {
    if (_closed || _checking || _done) return;
    final controller = _controller;
    if (controller == null) return;
    try {
      final url = await controller.getUrl();
      final title = await controller.evaluateJavascript(source: 'document.title');
      if (_closed || _done) return;
      await _check(
        url?.toString() ?? '',
        title is String ? title : '',
      );
    } catch (_) {
      // 页面跳转中的读取失败按噪声收束：下一次轮询会重试。
    }
  }

  /// 把当前 URL / 标题交给源的 `checkStatus`；返回 true 表示登录成功。
  Future<void> _check(String url, String title) async {
    final seen = '$url\n$title';
    final now = DateTime.now();
    if (seen == _lastSeen && now.difference(_lastCheckAt) < const Duration(seconds: 2)) {
      return;
    }
    if (now.difference(_lastCheckAt) < _minCheckGap) return;
    _lastSeen = seen;
    _lastCheckAt = now;

    final host = widget.runtime.host;
    bool? result;
    _checking = true;
    try {
      if (host.hasPath('__jsSource', 'account.loginWithWebview.checkStatus')) {
        // `beginOperation()` 会把该源接下来的宿主调用归入本次登录操作，所以它必须
        // **先于**任何一次 checkStatus 调用，且只在最外层重置一次。
        widget.runtime.beginOperation();
        final raw = host.callPath(
            '__jsSource', 'account.loginWithWebview.checkStatus', [url, title]);
        final value = raw is Future ? await raw : raw;
        result = value == true;
      }
    } catch (error) {
      Log.warning('JS源', '${widget.runtime.jsKey} 的 checkStatus 调用失败：$error');
      result = null;
    } finally {
      _checking = false;
    }
    if (_closed || _done) return;
    if (result == true) {
      await _onLoggedIn();
    }
  }

  Future<void> _onLoggedIn() async {
    if (_done) return;
    _done = true;
    _poll?.cancel();
    final host = widget.runtime.host;
    // 源的登录后处理（如 EH 把论坛 cookie 复制到 exhentai 域）。失败不阻断登录：
    // cookie 已经进了源自己的 jar，最多是部分子站不可用。
    try {
      if (host.hasPath('__jsSource', 'account.loginWithWebview.onLoginSuccess')) {
        widget.runtime.beginOperation();
        final raw =
            host.callPath('__jsSource', 'account.loginWithWebview.onLoginSuccess');
        if (raw is Future) await raw;
      }
    } catch (error) {
      Log.warning('JS源', '${widget.runtime.jsKey} 的 onLoginSuccess 调用失败：$error');
    }
    try {
      await widget.onLoggedIn();
    } catch (error) {
      Log.warning('JS源', '${widget.runtime.jsKey} 写本地登录态失败：$error');
    }
    if (!mounted) return;
    setState(() => _status = '登录成功');
    // 让用户看见结果再关页面；期间用户自己点返回也不会出错（pop 前再判一次）。
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route?.isCurrent != true) return;
    Navigator.of(context).pop();
  }

  InAppWebViewController? _controller;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('${widget.sourceName} 网页登录')),
      body: Column(
        children: [
          if (_status != null)
            Container(
              width: double.infinity,
              color: Theme.of(context).colorScheme.primaryContainer,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(_status!),
            ),
          Expanded(
            child: AppWebview(
              initialUrl: widget.url,
              singlePage: true,
              onStarted: (controller) => _controller = controller,
              onTitleChange: (title, controller) {
                if (_closed || _done) return;
                unawaited(() async {
                  try {
                    final url = await controller.getUrl();
                    if (_closed || _done) return;
                    await _check(url?.toString() ?? '', title);
                  } catch (_) {
                    // 同上：标题回调期间的读取失败不改变登录流程。
                  }
                }());
              },
            ),
          ),
        ],
      ),
    );
  }
}
