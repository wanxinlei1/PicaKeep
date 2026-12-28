// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:uuid/uuid.dart';

/// 安全随机源：random 要求不可预测，用 secure 版本并复用同一实例。
final Random _randomSource = Random.secure();

/// 处理 JS 漫画源通过 sendMessage 发来的简单宿主方法，返回回传给 JS 的结果。
///
/// 除 `delay`、`getClipboard` 外都同步返回：同步值才能被 JS 源直接取用。
/// 返回 null 表示该方法无返回值；未知 method 抛 [UnsupportedError]，
/// 让 JS 侧能区分「方法不存在」与「方法正常返回空」。
Object? hostUtils(Map<dynamic, dynamic> message) {
  final method = message['method'];
  if (method is! String) {
    throw ArgumentError.value(method, 'method', '宿主方法名必须是字符串');
  }
  switch (method) {
    case 'uuid':
      return const Uuid().v4();
    case 'random':
      return _randomValue(message);
    case 'delay':
      final ms = _asInt(message['time']);
      // delay 故意返回 Future：flutter_qjs 会转成 JS Promise，供 setTimeout await。
      // 负数在 Timer 里等价于 0，显式收敛，避免调用方误传。
      return Future<void>.delayed(Duration(milliseconds: max(0, ms)));
    case 'getLocale':
      return _localeName();
    case 'getPlatform':
      return Platform.operatingSystem;
    case 'setClipboard':
      // 源一般不 await 写剪贴板，异步错误不阻塞调用方，也不把 Future 暴露给 JS。
      unawaited(Clipboard.setData(ClipboardData(text: _asString(message['text']))));
      return null;
    case 'getClipboard':
      return _getClipboard();
    case 'log':
      _log(message);
      return null;
    default:
      throw UnsupportedError('未实现的宿主方法：$method');
  }
}

/// 读剪贴板文本；返回 Future，JS 侧 await 后能拿到字符串。
Future<String?> _getClipboard() async {
  final data = await Clipboard.getData(Clipboard.kTextPlain);
  return data?.text;
}

/// 生成闭区间 [min, max] 内的随机数；isDouble 为 true 时返回 double。
num _randomValue(Map<dynamic, dynamic> message) {
  final minValue = _asInt(message['min']);
  final maxValue = _asInt(message['max']);
  if (maxValue < minValue) {
    throw ArgumentError('random 需要 max >= min：min=$minValue, max=$maxValue');
  }
  final span = maxValue - minValue;
  return _asBool(message['isDouble'])
      ? minValue + _randomSource.nextDouble() * span
      : minValue + _randomSource.nextInt(span + 1);
}

/// 平台区域名统一成 `zh_CN` 形式；个别平台给空串时回落到中文。
String _localeName() {
  final name = Platform.localeName;
  return name.isEmpty ? 'zh_CN' : name.replaceAll('-', '_');
}

/// 转发 JS 日志到项目日志。
///
/// 两个入口共用这一条路由：
/// - `console.log/info/warn/error(...)` 发 `message`（已拼好的整行）；
/// - 顶层 `log(level, title, content)` 发 `title` + `content`。真实源用它当命名
///   日志器（manwaba.js 的 this.logger），所以 title 必须原样保留，否则
///   「哪个源打的」这条信息就丢了。
///
/// `message` 优先（兼容老调用方）；缺省时由 title/content 拼成 `title: content`。
/// level 宽容：warning / warn、debug / info 都映射到最近的现有级别，未知级别按 info。
void _log(Map<dynamic, dynamic> message) {
  const title = 'JS 漫画源';
  final level = _asString(message['level'], 'info').toLowerCase();
  final head = _asString(message['title']);
  final body = message['content'];
  String text;
  if (message['message'] != null) {
    text = _asString(message['message']);
  } else if (body != null) {
    final content = _logText(body);
    text = head.isEmpty ? content : '$head: $content';
  } else {
    text = head;
  }
  switch (level) {
    case 'error':
      Log.error(title, text);
    case 'warn' || 'warning':
      Log.warning(title, text);
    default:
      Log.info(title, text);
  }
}

/// content 可能是对象 / 数组（源偶尔写成 log('info', name, {...})）。
/// 结构化值用 JSON 输出，其它一律 toString。
String _logText(Object? value) {
  if (value == null) return 'null';
  if (value is String) return value;
  if (value is Map || value is List) {
    try {
      return jsonEncode(value);
    } catch (_) {
      // 含不可 JSON 化的值（如 Uint8List 已经能编码，函数/循环引用不能）时退回。
      return value.toString();
    }
  }
  return value.toString();
}

/// 宽泛解析 JS 传来的整数（int / num / 数字字符串），非法即抛错。
int _asInt(Object? value, [int fallback = 0]) {
  if (value == null) return fallback;
  if (value is num) return value.toInt();
  if (value is String) {
    final parsed = num.tryParse(value.trim());
    if (parsed != null) return parsed.toInt();
  }
  throw ArgumentError.value(value, 'value', '需要整数，实际是 ${value.runtimeType}');
}

bool _asBool(Object? value, [bool fallback = false]) => switch (value) {
      null => fallback,
      bool v => v,
      num v => v != 0,
      String v => v == '1' || v.toLowerCase() == 'true',
      _ => fallback,
    };

String _asString(Object? value, [String fallback = '']) =>
    value == null ? fallback : value.toString();
