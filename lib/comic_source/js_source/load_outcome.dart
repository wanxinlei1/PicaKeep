// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// 「引擎取不到」的唯一归因入口。
//
// ---------------------------------------------------------------------------
// 为什么需要这个文件
// ---------------------------------------------------------------------------
//
// 引擎取不到有两种完全不同的原因，过去所有调用方都把它压成一个 `null`：
//
//   1. **源根本不在这儿**——没装、存储不可用、或者这个版本的 QuickJS 跑不了它。
//      这是确定性事实：重试一万次也一样，必须告诉用户「重装 / 更新应用」的出路。
//   2. **这次没建起来**——建引擎、执行 init.js、执行源文件、调用源自己的
//      `init()` 任一步抛错。它**可能**是暂时的（引擎忙、超时、偶发异常）。
//
// 两者对用户的意义完全不同，而调用方手里只有那个 null。null 随后被包装成
// 「JS 源初始化失败，请重试」——对"没装"的源永远重试不出来，对一个写法超出引擎
// 能力的源也一样。用户看到的是一句既没有病因、也给不出出路的诊断。
//
// 所以这里要求调用方把**准备阶段**（同步查索引、读源文件）与**建造阶段**（建引擎）
// 分开说清楚：只有建造阶段才 `catch`，准备阶段的错误带自己的原因上抛。
// ---------------------------------------------------------------------------
library;

import 'package:picakeep/foundation/log.dart';

import 'engine.dart';
import 'sources.dart';

/// 一次「取源引擎」的三种结局。
///
/// 调用方用 `switch` 分派，编译期就保证三种都被处理——这正是它存在的原因：
/// 过去每个调用点都自己判 `runtime == null` 然后拼一句含糊的「初始化失败」。
sealed class JsRuntimeOutcome {
  const JsRuntimeOutcome();

  /// 成功时拿到运行时；失败时为 null。
  ///
  /// 只用于日志与诊断；**分派请用 `switch`**，不要靠这个 getter 判空——那样就
  /// 退回到"把三种结局压成一个 null"的老毛病。
  JsSourceRuntime? get runtimeOrNull =>
      this is JsRuntimeReady ? (this as JsRuntimeReady).runtime : null;
}

/// 引擎正常返回（已建或本次刚建好）。
class JsRuntimeReady extends JsRuntimeOutcome {
  const JsRuntimeReady(this.runtime);

  final JsSourceRuntime runtime;
}

/// 源**不可能**被这个引擎跑起来：没装、存储不可用、源文件语法超出引擎能力……
///
/// [reason] 是给用户看的中文句子（不是日志），由这里统一给：同一种缺失在探索、
/// 搜索、下载、详情四处必须说同一句话，否则同一个坏源在不同页面是不同说法。
class JsRuntimeUnavailable extends JsRuntimeOutcome {
  const JsRuntimeUnavailable(this.reason, {this.cause});

  /// 用户可见的中文原因。
  final String reason;

  /// 原始错误（只进日志 / 诊断详情）；没有则为 null。
  final Object? cause;

  /// 出路是不是「等一等 / 重试」。见 [JsSources.isTransientUnusableReason]。
  ///
  /// 为 false 时 UI 不应再给「重试」：那会让确定性缺失看起来像暂时故障。
  bool get canRetry => JsSources.isTransientUnusableReason(reason);

  /// 界面该给的可执行出路（中文短句），与 [reason] 一起展示。
  String get remedy => _remedyFor(reason);

  @override
  String toString() => 'JsRuntimeUnavailable($reason)';
}

/// 建造阶段失败：`runtimeFor` 已经尽力，但这次没成（异常或超时）。
///
/// 与 [JsRuntimeUnavailable] 的分界不看错误类型、只看**发生在哪个阶段**：
/// 建造阶段的失败可能是暂时的，所以 UI 该保留「重试」。例外见 [isIncompatible]。
class JsRuntimeBuildFailed extends JsRuntimeOutcome {
  const JsRuntimeBuildFailed({this.cause});

  /// `runtimeFor` 抛出的原始错误（它自己记过 error 日志）。
  final Object? cause;

  /// 失败原因是不是「这个引擎跑不了这个源」（语法/特性超出 QuickJS 能力）。
  ///
  /// 这类失败**不是**暂时的：源文件写了一个引擎不认识的语法，重试多少次都是
  /// 同一个 SyntaxError。必须给「更新应用 / 换一个源」，而不是让用户反复点重试。
  bool get isIncompatible => looksLikeEngineIncompatibility(cause);

  @override
  String toString() => 'JsRuntimeBuildFailed(${cause ?? 'unknown'})';
}

/// 原始错误是不是「源请求了一个没登记过的设置项」。
///
/// ## 为什么单列这一类
///
/// `load_setting` 找不到声明时的抛错（`Setting not found: <key>`）**不是暂态**：
/// 它=「源文件要的设置项不在安装记录里」。典型成因是用户那份源比索引新（或老），
/// 或者导入时设置声明没采全；重试、重启、换网络都不会好，**重新安装该源**立刻就好。
///
/// 现实触发点集中在 `init()` 里读设置的那批源：`jm.js` / `wnacg.js`（紳士漫畫）
/// 都在 `async init()` 里 `loadSetting('refreshDomainsOnStart')`，一旦缺声明，
/// **整个引擎建不起来**，于是该源的搜索/详情/探索/登录全部失败——用户看到的
/// 就是「未初始化」。把这类归成「设置声明与安装记录不一致，请重新安装」，才是
/// 用户真正能照做的一步。
bool looksLikeStaleSettingDeclaration(Object? error) {
  final text = error is JsSourceError
      ? error.message
      : (error?.toString() ?? '');
  if (text.isEmpty) return false;
  final lower = text.toLowerCase();
  return lower.contains('setting not found') ||
      (lower.contains('setting') && lower.contains('not found'));
}

/// 原始错误看起来像「引擎不支持这种语法」，而不是网络/磁盘等暂态问题。
///
/// 判据只认 QuickJS 在**解析阶段**给出的固定措辞。刻意**不**按 `SyntaxError`
/// 一概而论：源里 `JSON.parse` 之类的运行时错误也是 `SyntaxError`，那种是源作者
/// 的问题、重装同一份文件也没用，归到这里会给出错误建议。
///
/// 为什么要能识别：`flutter_qjs` 内置的 QuickJS 版本决定支持哪些 ES 特性
/// （实测没有 `class` 字面量时，源的 `class X extends ComicSource` 会直接
/// `SyntaxError: unexpected token 'extends'`）。源作者用上了比引擎更新的语法时，
/// 用户能做的只有「更新应用」，而过去这条路径的提示是「初始化失败，请重试」。
bool looksLikeEngineIncompatibility(Object? error) {
  final text = error is JsSourceError
      ? error.message
      : (error?.toString() ?? '');
  if (text.isEmpty) return false;
  final lower = text.toLowerCase();
  if (!lower.contains('syntaxerror')) return false;
  // ⚠️ 必须排除 `JSON.parse` 的报错：V8 / QuickJS 都写成
  // `SyntaxError: Unexpected token  in JSON at position 0`，它同时含
  // "SyntaxError" 与 "unexpected token"，但那是**源自己**喂了非法 JSON，
  // 重装同一份文件没用、更新应用也没用。不排除就会给出错的建议。
  if (lower.contains('in json')) return false;
  // QuickJS 的**解析期**措辞（这些只可能来自引擎读源文件这一步）。
  return lower.contains('unexpected token') ||
      lower.contains('unexpected character') ||
      lower.contains('unexpected identifier') ||
      lower.contains('unsupported') ||
      lower.contains('not supported');
}

/// 取某源引擎，并把「为什么取不到」分门别类带出来。
///
/// 本函数**不做**业务动作：不重置预算、不记业务日志（`runtimeFor` 已经记过），
/// 调用方拿到 [JsRuntimeReady] 后再按自己的语义 `beginOperation`。
Future<JsRuntimeOutcome> acquireJsRuntime(String jsKey) async {
  // ⓞ 已经建好的运行时永远优先：它本身就证明「源在、引擎跑得起来」。
  // 放在准备阶段判定之前，是为了让"运行时已注入但装载标记没跑"的路径（测试夹具、
  // 以及运行期热装配）不被误判成"未装载"。
  final existing = JsSources.runtimes[jsKey];
  if (existing != null) return JsRuntimeReady(existing);
  // ① 准备阶段：全是同步的内存判断，失败原因确定。**这里不能 catch 成**
  //    「初始化失败」——那会让"没装"的源看起来像"装坏了"。
  final unavailable = JsSources.unusableReason(jsKey);
  if (unavailable != null) {
    return JsRuntimeUnavailable(unavailable);
  }
  // ② 建造阶段：只有这里可能出现暂时性失败。
  try {
    final runtime = await JsSources.runtimeFor(jsKey);
    if (runtime != null) return JsRuntimeReady(runtime);
    final cause = JsSources.lastInitFailureOf(jsKey);
    // 引擎没建起来、且**没有**初始化异常：先确认源文件还在不在。文件缺失是
    // "装坏了"（确定性），重试永远不会恢复；把它和真正的引擎异常分开，用户才
    // 知道该「重新安装」还是该「稍后重试」。
    if (cause == null && !await JsSources.hasSourceFile(jsKey)) {
      return const JsRuntimeUnavailable(
        '该 JS 源的源文件缺失（可能被磁盘清理、安装中断或被外部删除）',
      );
    }
    // 有初始化异常则按建造失败处理：可能是暂时的，重试有意义（重装也可）。
    // 但「源请求了未登记的设置项」是确定性事实（见 [looksLikeStaleSettingDeclaration]）：
    // 它让 init() 抛错、整个引擎建不起来，重试一万次也一样，必须给「重新安装」。
    if (looksLikeStaleSettingDeclaration(cause)) {
      return JsRuntimeUnavailable(
        '该源的设置声明与安装记录不一致（源请求了未登记的设置项），导致引擎无法初始化',
        cause: cause,
      );
    }
    return JsRuntimeBuildFailed(cause: cause ?? _NullCause(jsKey));
  } catch (error) {
    Log.warning('JS源', '$jsKey 取运行时失败：$error');
    return JsRuntimeBuildFailed(cause: error);
  }
}

/// 取不到引擎时抛出的异常：带**用户可见原因 + 出路 + 能否重试**。
///
/// 为什么要有独立类型而不是 `StateError`：调用方需要保留「确定性缺失 vs 暂态」
/// 这个区别来决定给不给重试入口。普通 `StateError` 一进通用 `catch` 就丢了这层
/// 语义，界面只能回到含糊的「失败，请重试」。
class JsRuntimeUnavailableException implements Exception {
  const JsRuntimeUnavailableException(
    this.reason, {
    required this.remedy,
    required this.canRetry,
    this.cause,
  });

  /// 病因（中文短句），如「该 JS 源未安装」。
  final String reason;

  /// 出路（中文短句），如「请在设置 → 漫画源重新安装该源」。
  final String remedy;

  /// 「重试」是否有意义。false 表示确定性缺失（没装 / 引擎不支持该语法）。
  final bool canRetry;

  /// 原始错误（只进日志 / 诊断详情）。
  final Object? cause;

  /// UI 直接展示的一句话：病因 + 出路。
  String get userMessage => '$reason。$remedy';

  /// 从 [JsRuntimeOutcome] 构造；传入 [JsRuntimeReady] 是调用方 bug，抛
  /// [ArgumentError] 而不是硬编一个假原因。
  factory JsRuntimeUnavailableException.fromOutcome(JsRuntimeOutcome outcome) {
    switch (outcome) {
      case JsRuntimeReady():
        throw ArgumentError.value(outcome, 'outcome', '引擎已就绪，不是失败');
      case JsRuntimeUnavailable(:final reason, :final remedy):
        return JsRuntimeUnavailableException(reason,
            remedy: remedy, canRetry: outcome.canRetry);
      case JsRuntimeBuildFailed():
        return JsRuntimeUnavailableException(
          'JS 源引擎没能初始化',
          remedy: buildFailureRemedy(outcome),
          canRetry: !outcome.isIncompatible,
          cause: outcome.cause,
        );
    }
  }

  @override
  String toString() => 'JsRuntimeUnavailableException($reason)';
}

/// 取某源引擎；取不到就抛 [JsRuntimeUnavailableException]（带中文原因与出路）。
///
/// 给「必须 throw 而不能返回 null」的路径用（登录、搜索、下载）：返回 null 会让
/// 每个调用点各自发挥，最后拼出「该源不支持 X」「未安装或引擎初始化失败」这类
/// 既不能定位、也不给出路的句子。
Future<JsSourceRuntime> requireJsRuntime(String jsKey) async {
  final outcome = await acquireJsRuntime(jsKey);
  if (outcome is JsRuntimeReady) return outcome.runtime;
  throw JsRuntimeUnavailableException.fromOutcome(outcome);
}

/// [JsRuntimeBuildFailed.isIncompatible] 与「出路」的辅助：把失败翻译成一句
/// 用户能照做的话。**只有**引擎确实解析不了源文件时才说"更新应用"。
String buildFailureRemedy(JsRuntimeBuildFailed failure) {
  if (failure.isIncompatible) {
    return '这个源用到了当前版本 JS 引擎不支持的语法，请更新应用，或换用其它源';
  }
  return '稍后重试；若持续失败，可重新安装该源';
}

/// 把一次「取引擎」的结局翻译成**用户能直接读**的一句话（原因 + 出路）。
///
/// 供详情页 / 登录页 / 下载等「必须一次性说清楚」的界面使用；探索层的
/// `_guard` 不走这里，它按错误码分派（见 `js_explore_provider.dart`）。
///
/// [outcome] 为 null 表示 FutureBuilder 还没拿到结果（加载中或 builder 异常）。
String jsRuntimeFailureMessage(JsRuntimeOutcome? outcome) {
  switch (outcome) {
    case null:
      return 'JS 源没有启动完成，请稍后重试';
    case JsRuntimeReady():
      // 拿得到引擎却走到错误页，说明调用方自己把 runtime 弄丢了；按暂态处理。
      return 'JS 源已就绪，但页面未能打开，请稍后重试';
    case JsRuntimeUnavailable(:final reason, :final remedy):
      return '$reason。$remedy';
    case JsRuntimeBuildFailed():
      return buildFailureRemedy(outcome);
  }
}

/// 把「取引擎失败」翻译成**只含病因**的一句中文（不含出路）；成功返回 null。
///
/// 与 [jsRuntimeFailureMessage] 的分工：那个是「病因 + 出路」的完整一句，给只有
/// 一段文字的界面用；这里只给病因，因为调用方（网络收藏 / 搜索）会在自己的
/// 错误对象里补行动（重试按钮、去重装入口），出路在那里表达更合适。
String? jsRuntimeUnavailableReason(JsRuntimeOutcome outcome) {
  switch (outcome) {
    case JsRuntimeReady():
      return null;
    case JsRuntimeUnavailable(:final reason):
      return reason;
    case JsRuntimeBuildFailed():
      return outcome.isIncompatible
          ? '这个源用到了当前版本 JS 引擎不支持的语法'
          : 'JS 源引擎没能初始化';
  }
}

/// 一次「不能直接建 Widget」的失败要不要给「重试」：确定性缺失（没装 / 语法
/// 不支持）给重试是骗人的，此时调用方应给「重新安装 / 更新应用」的入口。
bool jsRuntimeOutcomeCanRetry(JsRuntimeOutcome? outcome) {
  switch (outcome) {
    case JsRuntimeReady():
      return true;
    case JsRuntimeUnavailable():
      return outcome.canRetry;
    case JsRuntimeBuildFailed():
      return !outcome.isIncompatible;
    case null:
      return true;
  }
}

String _remedyFor(String reason) {
  if (reason.contains('设置声明与安装记录')) return '请在「设置 → 漫画源」重新安装该源';
  if (reason.contains('源文件缺失')) return '请在「设置 → 漫画源」重新安装该源';
  if (reason.contains('未安装')) return '请在「设置 → 漫画源」重新安装该源';
  if (reason.contains('还没有装载') || reason.contains('存储不可用')) {
    return '请重启应用后再试';
  }
  return '请重新安装该源后再试';
}

/// `runtimeFor` 返回 null 且没留下原始错误时的占位原因（只进日志 / 诊断详情）。
///
/// 为什么不用 null 表示「未知」：调用方要根据 cause 是不是真有错误来写日志，
/// null 会让「建引擎失败」和「没写日志」混在一起。
class _NullCause implements Exception {
  const _NullCause(this.jsKey);

  final String jsKey;

  @override
  String toString() => '$jsKey: runtimeFor returned null';
}