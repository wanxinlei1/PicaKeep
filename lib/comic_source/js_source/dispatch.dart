// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// ---------------------------------------------------------------------------
// 统一分发层：把 sendMessage 的 method 路由到各组宿主实现，并做每源累计预算。
//
// ⚠️ 这里的**同步性就是契约**：flutter_qjs 按 Dart 回调的返回值形态决定 JS 侧语义
// （wrapper.dart:69）——返回普通值 → JS 同步拿到；返回 Future → JS 拿到 Promise。
// 所以本文件不能整体声明成 async：Convert / Html / UI 等同步宿主必须同步返回，
// 否则 `Convert.md5(str)` 拿到的是 Promise，拼进 URL 会变成 "[object Promise]"。
// 只有网络、延时这类天然异步的宿主方法才返回 Future，由源自己 await。
import 'host/host_compute.dart';
import 'host/host_convert.dart';
import 'host/host_cookie.dart';
import 'host/host_html.dart';
import 'host/host_image.dart';
import 'host/host_network.dart';
import 'host/host_ui.dart';
import 'host/host_utils.dart';

/// 每源、每次「用户操作」的宿主调用预算。
///
/// 为什么需要它：引擎的 timeout 只能拦住纯计算死循环；带字符串参数或方法式的
/// 宿主调用会重置 quickjs 内部计时器（实测 `while(true) Network.get(...)` 永不
/// 超时）。而宿主调用必经 Dart，所以这里是主 isolate 下唯一真正生效的兜底。
///
/// 预算按「每次用户操作」计：调用方在开始一次搜索 / 详情 / 阅读前要调 [reset]，
/// 否则计数与计时会跨操作累计。超预算抛 [StateError]，flutter_qjs 的 channel
/// catch 会把它转成 JS 异常（engine.dart），从而打断源里的循环。
///
/// ⚠️ 它是尽力兜底，不是强杀：源若自己 try/catch 吞掉异常，只能保证此后每次
/// 宿主调用都立即失败，无法从 Dart 强行终止 JS 循环。别对外宣称「源卡死会被
/// 自动终止」。
class HostBudget {
  HostBudget({
    this.maxCalls = 20000,
    this.maxElapsed = const Duration(seconds: 60),
  });

  /// 单次操作最多允许多少次宿主调用。
  final int maxCalls;

  /// 单次操作最多允许多少累计耗时。
  final Duration maxElapsed;

  int _calls = 0;
  // 不经引擎直接分发的调用仍按原接口工作，表与本源预算一同回收。
  late final _standaloneNodes = HtmlNodeStore();
  final Stopwatch _elapsed = Stopwatch();

  /// 开始一次新的用户操作：计数清零、计时重新开始。
  void reset() {
    _calls = 0;
    _elapsed
      ..reset()
      ..start();
  }

  /// 每次宿主调用前调用一次；超出预算即抛 [StateError]。
  void tick() {
    // 计时器惰性启动：调用方忘了 reset 时，时间预算也不会永远不生效（从首次调用起算）。
    if (!_elapsed.isRunning) _elapsed.start();
    _calls++;
    if (_calls > maxCalls || _elapsed.elapsed > maxElapsed) {
      throw StateError(
          'JS 源宿主调用超预算（$_calls 次 / ${_elapsed.elapsed.inSeconds}s），已强制中断');
    }
  }
}

/// 每源一个预算器，key = 源的内部 key（如 'jm'）。
final Map<String, HostBudget> _budgets = {};

/// 取（不存在则创建）某源的预算器。
HostBudget budgetFor(String sourceKey) =>
    _budgets.putIfAbsent(sourceKey, HostBudget.new);

/// 释放某源的预算器；源卸载时调用，未创建过则静默忽略。
void disposeBudget(String sourceKey) => _budgets.remove(sourceKey);

/// 统一分发：把 JS 的 sendMessage 消息路由到各组宿主实现。
///
/// 返回普通值 = JS 同步取值；返回 Future = JS 拿到 Promise（源需 await）。
/// 未实现的方法一律抛错——静默返回 null 会让源拿到 undefined 后行为诡异。
///
/// [evaluate]：在**本源自己的引擎**里执行一段 JS 源码，供 `compute` 复用。
/// 由 RuntimeState 注入（那里持有 host 与 jsKey），不在本层建依赖，避免
/// dispatch ↔ engine ↔ runtime 之间的循环引用。缺省时 `compute` 明确报错，
/// 不静默降级成 null——源拿到 undefined 后更难查。
Object? dispatchMessage(
  Map<dynamic, dynamic> message, {
  required String sourceKey,
  HtmlNodeStore? htmlNodes,
  Object? Function(String code, {String name})? evaluate,
}) {
  final budget = budgetFor(sourceKey)..tick();

  final method = message['method'];
  if (method is! String) {
    throw ArgumentError('sendMessage 缺少 method 字段');
  }

  return switch (method) {
    'convert' => hostConvert(message),
    'html' => (htmlNodes ?? budget._standaloneNodes).handleMessage(message),
    'UI' => hostUi(message),
    'http' => hostHttp(message, sourceKey: sourceKey),
    'cookie' => hostCookie(message, sourceKey: sourceKey),
    'uuid' ||
    'random' ||
    'delay' ||
    'getLocale' ||
    'getPlatform' ||
    'setClipboard' ||
    'getClipboard' ||
    'log' =>
      hostUtils(message),
    // 由 76 号计划（存储与导入）接管，P0 阶段直接报错而不是假装成功。
    'load_setting' ||
    'load_data' ||
    'save_data' ||
    'delete_data' ||
    'isLogged' =>
      throw UnimplementedError('$method 由 76 号计划（存储与导入）接管'),
    // 同步执行：本项目的引擎跑在 UI isolate，没有可承载 JS 的函数池，
    // 并行方案见 host_compute.dart 的说明。语义（入参 / 返回值）与 venera 一致。
    'compute' => hostCompute(
        message,
        evaluate: evaluate ??
            (code, {String name = '<compute>'}) => throw UnsupportedError(
                'compute 需要引擎上下文（未注入 evaluate），疑似在安装期被调用'),
      ),
    // 这是 venera 的 `Image` 类（copyRange / copyAndRotate90 / fillImageAt /
    // width / height / emptyImage），服务 `ImageLoadingConfig.modifyImage`
    // 脚本。必须同步返回：脚本里的 `Image.xxx(...)` 若是 Promise 就拿不到宽高。
    // 与 `comic.onImageLoad`（取请求头）是两回事——后者已由
    // JsSourceRuntime.imageConfig 直接调用，不走本通道。
    'image' => hostImage(message),
    _ => throw UnsupportedError('未实现的宿主方法：$method'),
  };
}
