// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_qjs/flutter_qjs.dart';

import 'host/host_html.dart';

/// 拼出「读取实例上某个属性路径」的 JS 表达式。
///
/// ## 为什么单独抽成顶层函数
///
/// 这段拼接规则曾经把空路径拼成 `globalThis.__jsSource.`（末尾多一个点），
/// 产生 `SyntaxError: expecting field name`；而两个调用方都把异常吞成「读不到」，
/// 于是**所有** JS 源的账号元信息都读不到（见 `test/js_engine_path_join_test.dart`
/// 顶部的完整事故说明）。抽成纯函数后，测试可以直接断言生成结果，不必起真引擎
/// （`flutter_qjs` 的原生库在测试环境不可用）。
///
/// ⚠️ 空 [path] 表示**读取实例本身**，不带尾点。
String readPathScript(String globalName, String path) =>
    path.isEmpty ? 'globalThis.$globalName' : 'globalThis.$globalName.$path';

/// 拼出「调用实例上某个方法」的 JS 表达式。
///
/// [path] 不能为空：空路径意味着调用实例本身，而实例是对象不是函数，
/// 拼出来一定是语法错误。这里显式拒绝，避免又产生一条会被上层 catch 吞掉的
/// SyntaxError。
String callPathScript(String globalName, String path,
    {List<String> encodedArgs = const <String>[]}) {
  if (path.isEmpty) {
    throw ArgumentError.value(path, 'path', 'callPath 不能接受空路径');
  }
  return 'globalThis.$globalName.$path(${encodedArgs.join(', ')})';
}

/// 单个 JS 源的运行宿主：一个源一个实例，彼此隔离。
/// 基于 FlutterQjs（不是 IsolateQjs，没有宿主回调通道）；JS 跑在 UI isolate，timeout 是 UI 冻结的尽力兜底。
class JsEngineHost {
  /// 临时安装和正式运行可能重名或交叠，节点按引擎实例隔离。
  final htmlNodes = HtmlNodeStore();

  JsEngineHost({required this.sourceKey, this.timeout = const Duration(seconds: 20)});

  final String sourceKey;

  /// 安全网：单次 eval 的最长执行时间。⚠️ 只覆盖「纯计算」死循环（实测 `while(true){}` 能在 timeout 内被中断）。
  /// 带字符串参数或方法式的宿主调用会重置内部计时器，所以 `while(true) Network.get(...)`
  /// 这类真实源**不受此保护**；真正的兜底靠 dispatch 层的每源累计预算（HostBudget）。
  final Duration timeout;

  FlutterQjs? _qjs;
  bool _initialized = false;
  // 同步签名：dispatch 自己决定返回普通值（JS 同步取值）还是 Future（JS 拿到 Promise）。
  Object? Function(Map<dynamic, dynamic> message)? _dispatch;

  /// 创建引擎、载入 init.js、把 Dart 回调注册成全局 JS 函数 sendMessage；initJs 由调用方读好传入。
  ///
  /// [dispatchMessage] 必须是**同步**签名：异步宿主方法由它自己返回 Future，
  /// 绝不能在引擎层把整个分发声明成 async（否则同步宿主全变成 Promise）。
  Future<void> init({
    required String initJs,
    required Object? Function(Map<dynamic, dynamic> message) dispatchMessage,
  }) async {
    if (_qjs != null) throw StateError('$sourceKey 的 JS 引擎已初始化');
    // stackSize 必须显式设：默认 1MB 等于 Windows 线程栈，源里的无限递归会打挂进程。
    final qjs = FlutterQjs(
        timeout: timeout.inMilliseconds, stackSize: 256 * 1024);
    _qjs = qjs;
    _dispatch = dispatchMessage;
    // dispatch() 是常驻事件循环，port 关闭前不会返回；await 会让 init 永远挂起。
    unawaited(qjs.dispatch());
    try {
      // 先注册再载入 init.js：胶水顶层若调用 sendMessage 也不会因未注册而失败。
      final setGlobal = eval('(f) => { globalThis.sendMessage = f; }', name: '<register>');
      if (setGlobal is! JSInvokable) throw JsSourceError('$sourceKey 注册 sendMessage 失败');
      try {
        // JS 调用时 Dart 收到的是位置参数（message），不能按 (List args) 接收。
        setGlobal.invoke([_onMessage]);
      } finally {
        setGlobal.free();
      }
      eval(initJs, name: '<init>');
      _initialized = true;
    } catch (error) {
      _dispatch = null;
      _qjs = null;
      htmlNodes.releaseAllNodes();
      _closeQuietly(qjs);
      if (error is JsSourceError) rethrow;
      throw JsSourceError('$sourceKey 初始化失败：$error');
    }
  }

  /// 执行一段 JS 并返回 Dart 值（Promise 会以 Dart Future 返回，本层不 await）；出错抛 JsSourceError。
  Object? eval(String code, {String name = '<eval>'}) {
    final qjs = _qjs;
    if (qjs == null) throw JsSourceError('$sourceKey 的 JS 引擎尚未初始化');
    try {
      return qjs.evaluate(code, name: name);
    } catch (error) {
      // 实测中断抛 JSError("InternalError: interrupted")，JS 的 try/catch 吞不掉。
      throw JsSourceError('$sourceKey 执行 $name 失败：$error',
          isTimeout: error.toString().contains('interrupted'));
    }
  }

  /// 把源的类实例挂到 JS 全局，返回全局名（后续用 [readPath] / [callPath] 访问）。
  ///
  /// 为什么不用 JSInvokable：实测 flutter_qjs 的 evaluate 会把 JS 对象按值转成
  /// Dart Map，拿不到可调用句柄。所以实例留在 JS 侧，Dart 侧只发访问代码。
  String installInstance(String className, {String globalName = '__jsSource'}) {
    eval('globalThis.$globalName = new $className();', name: '<install $className>');
    return globalName;
  }

  /// 读取实例上的属性路径，如 'key' / 'comic' / 'settings'。
  /// JS 对象会被转成 Dart Map；基本类型原样返回。
  ///
  /// 拼接规则见 [readPathScript]（空路径读实例本身，不带尾点）。
  Object? readPath(String globalName, String path) =>
      eval(readPathScript(globalName, path), name: '<read $path>');

  /// 调用实例上的方法或能力对象成员，如 'comic.loadInfo' / 'search.load'。
  ///
  /// [args] 用 JSON 逐个序列化后拼成调用实参；异步方法返回的 Promise 会被
  /// flutter_qjs 转成 Dart Future，由调用方 await。
  ///
  /// 拼接规则见 [callPathScript]（空路径会抛 [ArgumentError]）。
  Object? callPath(String globalName, String path, [List<Object?> args = const []]) {
    final encoded = args.map(_encodeArg).toList();
    return eval(callPathScript(globalName, path, encodedArgs: encoded),
        name: '<call $path>');
  }

  /// 判断实例上某个路径是否存在且为函数。
  ///
  /// 注意：**先判父对象存在再读 `typeof`**。源里没有 `account` 的写法是
  /// `account = null` 或根本未声明，直接写 `typeof null.login` 会让引擎抛
  /// TypeError（访问 null 的属性），`typeof` 救不了。父路径逐级判断，
  /// 路径上的对象都不一定真的存在（漏写某一级时同样不能抛）。
  bool hasPath(String globalName, String path) =>
      eval(_existsScript(globalName, path), name: '<has $path>') == true;

  /// 构造「父对象链都存在且末节点是函数」的一段 JS 表达式。
  ///
  /// 生成形如
  /// `(typeof g.a === "object" && g.a !== null && typeof g.a.b === "function")`；
  /// 单段路径（如 `key`）就是 `typeof g.key === "function"`。
  String _existsScript(String globalName, String path) {
    final segments = path.split('.');
    final tests = <String>[];
    final access = StringBuffer('globalThis.$globalName');
    for (var i = 0; i < segments.length; i++) {
      final isLeaf = i == segments.length - 1;
      access.write('.${segments[i]}');
      tests.add(isLeaf
          ? 'typeof $access === "function"'
          // 中间节点必须是非 null 对象/函数，否则下一段的访问就抛了。
          : '(typeof $access === "object" || typeof $access === "function") &&'
              ' $access !== null');
    }
    return '(${tests.join(' && ')})';
  }

  /// 释放引擎（幂等）；close() 的 reference leak 异常在原生运行时释放后抛出，这里静默吞掉。
  void dispose() {
    final qjs = _qjs;
    _qjs = null;
    _initialized = false;
    _dispatch = null;
    htmlNodes.releaseAllNodes();
    if (qjs != null) _closeQuietly(qjs);
  }

  bool get isInitialized => _initialized;

  /// 处理一次 sendMessage：按 dispatch 的返回值形态交给 flutter_qjs 自动转换。
  ///
  /// 同步宿主（Convert / Html / UI 等）返回普通值，JS 侧同步取值；
  /// 异步宿主（网络 / 延时）返回 Future，JS 侧拿到 Promise 后自行 await。
  /// 引擎层不做区分，也**不能**整体 async 化。
  Object? _onMessage(dynamic message) {
    if (message is! Map) throw ArgumentError('sendMessage 需要一条对象消息');
    final dispatch = _dispatch;
    if (dispatch == null) throw JsSourceError('$sourceKey 的 JS 引擎尚未初始化');
    // 返回 Future 时 flutter_qjs 会自动转成 JS Promise，由源 await；
    // 返回普通值时 JS 同步取值。两种都合法，这里不做区分。
    return dispatch(message);
  }
}

/// 把 Dart 值编码成 JS 字面量实参。
///
/// 字符串/数字/布尔/null 走 JSON；Uint8List 转成 JS 的 Uint8Array 字面量
/// （源的加密函数需要 ArrayBuffer/Uint8Array，直接 JSON 化会变成对象）。
String _encodeArg(Object? value) {
  if (value == null) return 'null';
  if (value is Uint8List) {
    return 'new Uint8Array([${value.join(',')}])';
  }
  if (value is num || value is bool) return '$value';
  if (value is String) return jsonEncode(value);
  if (value is List) {
    return '[${value.map(_encodeArg).join(', ')}]';
  }
  if (value is Map) {
    final entries = value.entries
        .map((e) => '${jsonEncode('${e.key}')}: ${_encodeArg(e.value)}')
        .join(', ');
    return '{$entries}';
  }
  return jsonEncode('$value');
}

/// 关闭引擎；引用泄漏异常不影响资源回收（原生运行时在抛错前已释放）。
void _closeQuietly(FlutterQjs qjs) {
  try {
    qjs.close();
  } catch (_) {
    // 残留 JSRef 只会让 close() 报 reference leak，运行时不因此保留。
  }
  qjs.port.close();
}

/// 引擎层统一异常。
class JsSourceError implements Exception {
  JsSourceError(this.message, {this.isTimeout = false});

  final String message;
  final bool isTimeout;

  @override
  String toString() => 'JsSourceError: $message';
}
