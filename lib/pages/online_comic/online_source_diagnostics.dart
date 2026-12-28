/// 详情页错误态的「网页排查 / 去登录 / 复制诊断」入口（pages 层）。
///
/// ## 为什么要放在 pages 层
///
/// 打开网页需要 `BuildContext`、WebView 组件与源注册表（`ComicSource`），
/// 属于 UI/平台能力；映射层（`foundation/online_source_error/`）只负责判定与
/// 文案，不反向依赖页面，避免新增 `foundation → pages` 反向依赖。
///
/// ## 能力边界（必须保留，否则会制造新的误判）
///
/// WebView 使用独立 cookie/profile（移动端系统 WebView、桌面端
/// `App.dataPath\webview`），与 App 的 CookieJar 不共享：
/// - 网页能打开只说明站点在浏览器里可达，**不代表** App 的接口或登录态可用；
/// - 在网页里登录/确认年龄也**不会**同步给 App，修复仍要靠应用内重新登录/换节点。
/// UI 文案（`OnlineComicErrorView.channelNote`）已写明这一点，改动本文件时不要删。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/pages/accounts/account_page_route.dart';
import 'package:url_launcher/url_launcher_string.dart';

import 'webview.dart';

/// 持有桌面 WebView 引用，防止 `open()` 返回后窗口被提前回收；关闭时移除。
final Set<DesktopWebview> _desktopDiagnosticWebviews = <DesktopWebview>{};

/// 打开诊断网页：移动端用内嵌 [AppWebview]，桌面端用 [DesktopWebview]，
/// 其余情况（不支持的平台、桌面 WebView 不可用、创建失败）降级系统外链。
Future<void> openOnlineSourceWebDiagnostics(
  BuildContext context,
  String url,
) async {
  final target = url.trim();
  if (target.isEmpty) return;
  if (App.isMobile) {
    await Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute<void>(builder: (_) => AppWebview(initialUrl: target)),
    );
    return;
  }
  if (App.isDesktop) {
    DesktopWebview? webview;
    try {
      if (await DesktopWebview.isAvailable()) {
        webview = DesktopWebview(
          initialUrl: target,
          onClose: () {
            final closed = webview;
            if (closed != null) _desktopDiagnosticWebviews.remove(closed);
          },
        );
        _desktopDiagnosticWebviews.add(webview);
        await webview.open();
        return;
      }
    } catch (error) {
      LogManager.addLog(
        LogLevel.warning,
        'OnlineSourceDiagnostics',
        '桌面 WebView 打开失败，降级系统浏览器：$error',
      );
      final failed = webview;
      if (failed != null) _desktopDiagnosticWebviews.remove(failed);
    }
  }
  // 上面的可用性探测/窗口创建都是异步的；context 可能已在等待期间失效。
  if (!context.mounted) return;
  await _openExternalUrl(context, target);
}

/// 打开当前源的登录入口；源没有登录入口时只提示，不强行跳转。
///
/// 三种登录形态都要覆盖（P0-9 全源 401 提示）：
/// - 源声明了网页登录（内置 ehentai / nhentai / pixiv，或 JS 源的
///   `loginWithWebview`）：直接开网页登录；
/// - 只有账密表单的源（jm / picacg / komiic）：没有网页登录，账号管理容器
///   里就是它们的登录表单，打开容器让用户登录；
/// - 什么都没声明：只提示。
///
/// ⚠️ 必须先 `await account.resolveLoginCapability()` 再判断，不能只看
/// `account.onLogin`：JS 源为了兼容这条入口一律挂着 onLogin（内部现探），据此
/// 判断会把「只有账密」的源也当成有网页登录；而老版本装的 JS 源真实能力只能
/// 在这一刻现探出来（只建那一个源的引擎，不影响启动）。
///
/// 调用方（详情页）在登录返回后会自行重试，因此这里只负责把登录页打开。
Future<void> openOnlineSourceLogin(
  BuildContext context,
  String sourceKey,
) async {
  final account = ComicSource.find(sourceKey)?.account;
  if (account == null) {
    showOperationFeedback(context, '该源没有网页登录入口，请在设置中检查登录状态');
    return;
  }
  // 解析失败时 resolveLoginCapability 内部已回退成保守估计，不会抛错。
  final capability = await account.resolveLoginCapability();
  if (!context.mounted) return;
  final openWebview = account.webviewLoginActionFor(capability);
  if (openWebview == null) {
    // 没有网页登录：退回账号容器（账密表单在那里）。
    await showAccountsPage(context);
    return;
  }
  try {
    await openWebview(context);
  } catch (error) {
    LogManager.addLog(
      LogLevel.warning,
      'OnlineSourceDiagnostics',
      '打开登录页失败：$error',
    );
    if (context.mounted) {
      showOperationFeedback(context, '打开登录页失败，请稍后重试');
    }
  }
}

/// 复制诊断信息（标题 + 正文 + 原始错误/状态/来源/诊断地址）。
Future<void> copyOnlineSourceDiagnostics(
  BuildContext context,
  OnlineSourceError error,
) async {
  try {
    await Clipboard.setData(ClipboardData(text: error.diagnosticText));
    if (context.mounted) showOperationFeedback(context, '诊断信息已复制');
  } catch (error_) {
    LogManager.addLog(
      LogLevel.warning,
      'OnlineSourceDiagnostics',
      '复制诊断信息失败：$error_',
    );
    if (context.mounted) {
      showOperationFeedback(
        context,
        '复制失败，请重试',
        status: OperationFeedbackStatus.failed,
      );
    }
  }
}

/// 系统外链降级。失败时用 Overlay 轻提示给出可手动访问的地址。
Future<void> _openExternalUrl(BuildContext context, String url) async {
  try {
    final opened = await launchUrlString(
      url,
      mode: LaunchMode.externalApplication,
    );
    if (!opened) throw StateError('系统未接受外部浏览器请求');
  } catch (error) {
    LogManager.addLog(
      LogLevel.warning,
      'OnlineSourceDiagnostics',
      '打开外部浏览器失败：$error',
    );
    if (context.mounted) {
      showOperationFeedback(context, '无法打开浏览器，请手动访问：$url');
    }
  }
}
