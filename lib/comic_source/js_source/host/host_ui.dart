// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:url_launcher/url_launcher.dart';

/// 日志标题；与 host_utils.dart 一致，便于按来源过滤。
const String _logTitle = 'JS 漫画源';

/// 由 App 启动时注入的全局导航上下文，供 JS 源 UI 动作使用。
/// 未注入时所有 UI 动作降级为「记录日志 + 返回 null」，不抛错；`navigatorKey` 是备选句柄。
class JsHostUiContext {
  static BuildContext? context;
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();
  /// 当前挂着的 loading 遮罩；同一时刻至多一个，重复 showLoading 会先替换。
  static OverlayEntry? _loadingEntry;
}

/// 处理 JS 漫画源通过 sendMessage 发来的 UI 动作，返回回传给 JS 的结果。
/// 三个对话框返回 Future（flutter_qjs 转 Promise），提示类动作同步返回 null。
/// 字段语义对齐 venera `doc/js_api.md` 的 UI 章节；未知 type 抛 [UnsupportedError]。
Object? hostUi(Map<dynamic, dynamic> message) {
  final type = message['type'];
  if (type is! String) {
    throw ArgumentError.value(type, 'type', 'UI 动作类型必须是字符串');
  }
  switch (type) {
    case 'showMessage':
      // 提示类动作没有返回值，源不会 await；保持同步避免无谓的 Promise。
      _showMessage(message);
      return null;
    case 'showDialog':
      return _showDialog(message);
    case 'showInputDialog':
      return _showInputDialog(message);
    case 'showSelectDialog':
      return _showSelectDialog(message);
    case 'showLoading':
      _showLoading(message);
      return null;
    case 'cancelLoading':
      _cancelLoading();
      return null;
    case 'launchUrl':
      // 打开外部浏览器是纯副作用；失败只记日志，不阻塞源。
      unawaited(_launch(message).catchError((Object error) => Log.warning(_logTitle, 'launchUrl 失败：$error')));
      return null;
    default:
      throw UnsupportedError('未实现的 UI 动作：$type');
  }
}

void _showMessage(Map<dynamic, dynamic> message) {
  final context = _contextFor('showMessage', info: true);
  if (context == null) return;
  final ms = _asInt(message['duration'], 4000);
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(_text(message, 'message')),
      duration: Duration(milliseconds: ms > 0 ? ms : 4000)));
}

/// `actions` 是按钮文本数组：点第 i 个回传 i，遮罩 / 返回键关闭回传 null；缺失或空数组
/// 退化为单个「确定」并回传 0。元素类型不可信，统一 `'$item'` 转字符串，避免脏数据抛错。
Future<int?> _showDialog(Map<dynamic, dynamic> message) => _dialog<int>('showDialog', (dialogContext) {
  final raw = message['actions'];
  final labels = raw is List && raw.isNotEmpty ? <String>[for (final item in raw) '$item'] : const <String>['确定'];
  final content = _optionalText(message, 'content');
  return AlertDialog(
      title: Text(_text(message, 'title')),
      content: content == null ? null : Text(content),
      actions: <Widget>[
        for (var i = 0; i < labels.length; i++)
          TextButton(onPressed: () => Navigator.pop<int>(dialogContext, i), child: Text(labels[i])),
      ]);
});

/// `content` 作输入框上方的说明文字，`initialValue` 作初始值；validator 是 JS 函数，
/// Dart 侧拿不到，校验由源在 await 结果后自行处理。
Future<String?> _showInputDialog(Map<dynamic, dynamic> message) {
  var input = '';
  return _dialog<String>('showInputDialog', (dialogContext) {
    input = _optionalText(message, 'initialValue') ?? '';
    final content = _optionalText(message, 'content');
    return AlertDialog(
        title: Text(_text(message, 'title')),
        content: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
          if (content != null && content.isNotEmpty) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(content)),
          TextFormField(initialValue: input, autofocus: true, onChanged: (value) => input = value,
              onFieldSubmitted: (_) => Navigator.pop<String>(dialogContext, input)),
        ]),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop<String>(dialogContext), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop<String>(dialogContext, input), child: const Text('确定')),
        ]);
  });
}

Future<int?> _showSelectDialog(Map<dynamic, dynamic> message) => _dialog<int>('showSelectDialog', (dialogContext) {
  final options = _stringList(message['options']);
  // initialIndex 可选，只用于高亮预选项；点任意一项仍立即回传其索引。
  final initial = message['initialIndex'] is num ? (message['initialIndex'] as num).toInt() : null;
  final accent = Theme.of(dialogContext).colorScheme.primary;
  return SimpleDialog(
      title: Text(_text(message, 'title')),
      children: <Widget>[
        for (var i = 0; i < options.length; i++)
          SimpleDialogOption(onPressed: () => Navigator.pop<int>(dialogContext, i), child: Text(options[i], style: i == initial ? TextStyle(color: accent, fontWeight: FontWeight.w600) : null)),
      ]);
});

void _showLoading(Map<dynamic, dynamic> message) {
  final context = _contextFor('showLoading', info: true);
  final overlay = JsHostUiContext.navigatorKey.currentState?.overlay ?? (context == null ? null : Overlay.maybeOf(context, rootOverlay: true));
  if (overlay == null) return;
  _cancelLoading();
  final text = _text(message, 'message', '');
  final entry = OverlayEntry(builder: (_) => ColoredBox(
    color: Colors.black45,
    child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
      const CircularProgressIndicator(),
      if (text.isNotEmpty) Text(text, style: const TextStyle(color: Colors.white)),
    ])),
  ));
  JsHostUiContext._loadingEntry = entry;
  overlay.insert(entry);
}

void _cancelLoading() {
  final entry = JsHostUiContext._loadingEntry;
  JsHostUiContext._loadingEntry = null;
  entry?.remove();
}

Future<void> _launch(Map<dynamic, dynamic> message) async {
  final uri = Uri.tryParse(_text(message, 'url'));
  if (uri == null || uri.scheme.isEmpty) throw ArgumentError.value(message['url'], 'url', 'URL 格式非法');
  final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
  if (!opened) Log.warning(_logTitle, 'launchUrl 未能打开：$uri');
}

Future<T?> _dialog<T>(String action, WidgetBuilder builder) {
  final context = _contextFor(action);
  return context == null ? Future<T?>.value() : showDialog<T>(context: context, builder: builder);
}

/// 取 UI 上下文；拿不到时记日志（轻提示 info、界面动作 warning）并返回 null。
/// 不用 `navigatorKey.currentContext`：`Navigator.of` 只向上找祖先，找不到它自身。
BuildContext? _contextFor(String action, {bool info = false}) {
  final injected = JsHostUiContext.context;
  final context = injected != null && injected.mounted
      ? injected
      : JsHostUiContext.navigatorKey.currentState?.overlay?.context;
  if (context == null) {
    final text = '$action 没有可用的 BuildContext，已降级';
    info ? Log.info(_logTitle, text) : Log.warning(_logTitle, text);
  }
  return context;
}

String _text(Map<dynamic, dynamic> message, String key, [String? fallback]) {
  final value = message[key] ?? fallback;
  if (value == null) throw ArgumentError.value(null, key, '缺少必填文本参数');
  return value.toString();
}

int _asInt(Object? value, [int fallback = 0]) {
  if (value == null) return fallback;
  final parsed = value is num ? value.toInt() : num.tryParse(value.toString().trim());
  return parsed?.toInt() ?? (throw ArgumentError.value(value, 'value', '需要整数'));
}

List<String> _stringList(Object? value) {
  if (value is! List) throw ArgumentError.value(value, 'options', '需要字符串数组');
  return <String>[for (final item in value) item?.toString() ?? ''];
}

/// 可选文本字段；缺失或为 null 时返回 null（用于 `content` / `initialValue`）。
String? _optionalText(Map<dynamic, dynamic> message, String key) => message[key]?.toString();
