// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
import 'dart:convert';

import 'package:picakeep/foundation/log.dart';

/// compute 消息里正文允许的最大字符数。
///
/// 源的用法是把一段小函数（几十行异或 / 解包代码）拼成字符串传进来，正常不过几 KB。
/// 给 256KB 是防呆上限：万一源误把整份 HTML 当函数传进来，这里直接报错比让
/// quickjs 去编译几十万字符好。
const int _maxSourceLength = 256 * 1024;

/// 处理 JS 的 `compute(func, ...args)`：把函数源码求值成函数，再把参数数组传给
/// 后端计算，返回值原样交回 JS。
///
/// ⚠️ 本宿主是**同步执行**，没有并行——和 venera 的语义存在一处故意保留的差异：
///
/// - venera 的做法是维护一个独立的 `IsolateJsEngine` 池（每个 isolate 一个完整
///   qjs 引擎），把函数字符串和参数发过去执行，从而不占 UI 线程。
/// - 本项目做不到：`JsEngineHost` 跑在 UI isolate（`FlutterQjs` 而非
///   `IsolateQjs`，没有宿主回调通道），源里的闭包和状态无法搬进另一个 isolate；
///   靠 `Isolate.run` 也只能搬字符串，等于每算一次就冷启动一个引擎。
/// - 因此这里在本引擎里同步求值 + 调用。对源来说**返回值完全一致**，代价是耗时
///   计算会占用 UI。真实源当前只有 comic_walker 一处用法（一段 O(n) 异或解密，
///   几百 KB 量级），同步执行可以接受。
///
/// 调用约定严格照 doc：`func` 求值出来的函数收到**一个**参数，即 `args` 数组
/// （不是把 args 摊开成多参）。求值结果或调用结果不是函数时按错误抛出，
/// 不静默返回 null——源拿到 undefined 后更难查。
///
/// 引擎在未初始化 / 已释放时 `host.eval` 会抛 [StateError]，交由 flutter_qjs 的
/// channel 转换成 JS 异常，源可以用 try/catch 接住。
Object? hostCompute(
  Map<dynamic, dynamic> message, {
  required Object? Function(String code, {String name}) evaluate,
}) {
  final source = message['source'];
  if (source is! String || source.trim().isEmpty) {
    throw ArgumentError('compute 需要非空的函数源码字符串');
  }
  if (source.length > _maxSourceLength) {
    throw ArgumentError(
        'compute 的函数源码过长（${source.length} 字符，上限 $_maxSourceLength）');
  }
  final args = message['args'];
  final argList = args is List ? args : const <Object?>[];
  // args 是 JS 值（可能含 Uint8List），只能序列化成 JSON 字面量再拼进 JS 源码。
  // 源码本身用 jsonEncode 包一层：它含换行 / 引号 / 模板串，直接拼接会破语法。
  final call = '((__src) => {'
      ' const __fn = eval(__src);'
      ' if (typeof __fn !== "function")'
      ' throw new TypeError("compute 的源码求值结果不是函数");'
      ' return __fn(${jsonEncode(argList)});'
      '})(${jsonEncode(source)})';
  final result = evaluate(call, name: '<compute>');
  if (result is Future) {
    // 函数本身是 async 时结果会是一个没 await 的 Promise，JS 侧再 await 也拿不到
    // 已解析值。真实源写法都是同步函数，遇到异步就给一条明确日志而不是假装成功。
    Log.warning('JS源', 'compute 的函数返回了 Promise，本项目不会等待它完成');
  }
  return result;
}
