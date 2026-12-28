/// 在线源失败的**统一中文呈现**：分类、文案、行动集合、诊断入口。
///
/// ## 职责边界
///
/// - 本模块属于 `foundation/`，只做纯数据转换：`Res` / `ExploreError` → 可展示模型。
/// - **不 import Flutter、pages、组件**：UI 如何渲染由调用方决定；网络层只负责
///   在拿到响应时写入中文 hint 常量（见 [OnlineSourceErrorHints]），不反向依赖这里。
/// - 不修改 `Res` / `ResErrorCode` 公共契约；请求层已判定的结构化信息（`errorCode` /
///   `statusCode`）原样透传，只在缺失时按规则兜底。
///
/// ## 判定顺序（不得改动，否则行动按钮会错位）
///
/// hint 常量 → 401 → 403 → 404（按上下文档位）→ 429 → 400/422 → 5xx →
/// `ResErrorCode` → 兜底。状态码优先于错误码是**有意设计**：探索层
/// `exploreErrorFromRes` 对 404/429 会先给出 `network` 码，若改成纯 code 判断，
/// 404 会被当成网络错误、429 会被当成网络错误。
library;

import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/network/res.dart';

import 'online_source_error_hints.dart';

/// 失败的分类。分类决定文案、行动集合与诊断 URL。
enum OnlineSourceErrorKind {
  /// 详情/阅读场景的 404：作品不存在或已删除。
  notFound,

  /// 列表/接口场景的 404/405：路由失效、应用过旧。
  endpointInvalid,

  /// 401：凭据缺失或站点明确判定未登录。
  loginRequired,

  /// 403：权限限制 / Cloudflare 拦截 / 代理节点问题（**不**断言登录失效）。
  accessDenied,

  /// 403 且站点明确要求使用新 API：旧接口已下线。
  endpointUpgraded,

  /// 429：被限流。
  rateLimited,

  /// 400/422：请求参数被站点拒绝。
  badRequest,

  /// 响应到达但不是目标页（年龄门 / 挑战页 / 站点改版）。
  pageMismatch,

  /// 连接、超时、DNS、5xx 等传输层失败。
  network,

  /// 探索续页句柄过期（列表页应「从头刷新」，不是结构错误）。
  continuationExpired,

  /// **源自己执行失败**（JS 自定源的 `comic.loadInfo` 抛错、返回值不合契约）。
  ///
  /// 与 [network] / [accessDenied] 的区别是「错在哪一层」：这里请求可能已经
  /// 成功、甚至在浏览器里站点完全正常，是**源脚本**没能把页面解析成详情
  /// （页面改版、未登录拿到风控页、源没做空值检查）。给用户的出路是
  /// 「重新登录该源 / 检查源更新」，而不是「检查网络」。
  sourceExecution,

  /// **站点明确拒绝了源的请求**（源侧 HTTP 401/403）。
  ///
  /// 与 [accessDenied] 的差别只在「谁被判了 403」：内置源的 403 由请求层把关，
  /// 走 [accessDenied]；JS 源是自己请求页面，被拒时最可操作的出路是重新登录
  /// 该源，所以单独成一类并带「去登录」行动。
  sourceRejected,

  /// 无法归类的兜底。
  unknown,
}

/// 分类内部的细分。状态码相同、文案与出路不同的情况靠它区分。
///
/// 目前用于两组：
/// - [OnlineSourceErrorKind.pageMismatch]：200 页面到底是年龄门 / 挑战页 / 改版；
/// - [OnlineSourceErrorKind.sourceExecution]（JS 自定源）：解析失败 / 能力缺失；
/// - [OnlineSourceErrorKind.network]：只有「网络不可达」这一种需要改写文案。
enum OnlineSourceErrorVariant {
  none,
  ageGate,
  challenge,
  structureChanged,

  /// 源请求页面时网络不可达（DNS / 连接失败 / 超时）。
  unreachable,

  /// 源解析页面时抛错：页面结构变了，或需要重新登录该源。
  scriptParse,

  /// 源文件没有实现该能力（不是执行失败）。
  capabilityMissing,
}

/// 用户可执行的下一步。
enum OnlineSourceErrorAction {
  retry,
  login,
  openWebDiagnostics,
  copyDiagnostics,
}

/// 失败发生的场景，影响 404 的分类与诊断 URL 的选择。
enum OnlineSourceErrorContext { detail, reader, list, api }

/// 阅读数据加载失败的轻量异常：把请求层的结构化信息带到阅读器 UI。
///
/// 阅读器的 `ReadingData.loadEpNetwork` 以异常表达失败，若直接抛
/// `Exception(errorMessage)`，`errorCode` / `statusCode` 会在这一跳丢失，
/// 阅读页只能把原始串（可能是英文）直接显示出来。本类 additive，不改变
/// `ReadingData` 既有接口；调用方 catch 后用 [describeOnlineSourceError] 映射成
/// 中文标题/正文，原始串只进诊断详情与日志。
class OnlineComicLoadException implements Exception {
  const OnlineComicLoadException({
    required this.message,
    this.errorCode,
    this.statusCode,
  });

  /// 请求层返回的原始错误文案（可能是英文异常，只进诊断详情）。
  final String message;

  final ResErrorCode? errorCode;
  final int? statusCode;

  @override
  String toString() => message;
}

/// 一次失败的完整呈现。
class OnlineSourceError {
  const OnlineSourceError({
    required this.kind,
    required this.variant,
    required this.title,
    required this.message,
    required this.detail,
    required this.actions,
    required this.sourceKey,
    this.diagnosticUrl,
    this.statusCode,
    this.itemId,
  });

  final OnlineSourceErrorKind kind;
  final OnlineSourceErrorVariant variant;

  /// 中文标题（只说明「哪里不对」）。
  final String title;

  /// 中文正文（发生了什么 + 下一步做什么）。**不得**含英文异常栈。
  final String message;

  /// 诊断详情：原始错误、HTTP 状态、来源、作品 ID、诊断地址。
  /// 默认折叠展示，原始英文只出现在这里。
  final String detail;

  /// 建议的行动集合（已按源能力过滤：未登记诊断能力时不含 [openWebDiagnostics]）。
  final Set<OnlineSourceErrorAction> actions;

  /// 诊断网页地址；`null` 表示该源/该场景没有诊断入口。
  final String? diagnosticUrl;

  final int? statusCode;
  final String sourceKey;
  final String? itemId;

  /// 复制诊断按钮使用的整段文本（标题 + 正文 + 详情）。
  String get diagnosticText => '【$title】\n$message\n\n$detail';

  @override
  String toString() => 'OnlineSourceError(${kind.name}, $sourceKey, '
      'status: $statusCode, actions: ${actions.map((a) => a.name).join(',')})';
}

/// 把详情页/阅读页/接口调用拿到的失败转成中文呈现。
OnlineSourceError describeOnlineSourceError({
  required String sourceKey,
  required OnlineSourceErrorContext context,
  required String rawMessage,
  ResErrorCode? errorCode,
  int? statusCode,
  String? itemId,
}) {
  final raw = rawMessage.trim();
  final hint = _hintOf(raw);
  // 提示与原始异常文本可以写在同一个 message 的两行里（见
  // [OnlineSourceErrorHints] 的多行约定）：首行只用来分类，诊断详情只展示
  // 除首行以外的原始文本，避免把分类提示当成「原始错误」重复一遍。
  final original = hint == null ? raw : _textAfterFirstLine(raw);
  late final OnlineSourceErrorKind kind;
  late final OnlineSourceErrorVariant variant;
  if (hint != null) {
    kind = hint.kind;
    variant = hint.variant;
  } else if (statusCode == 401 || errorCode == ResErrorCode.loginRequired) {
    kind = OnlineSourceErrorKind.loginRequired;
    variant = OnlineSourceErrorVariant.none;
  } else if (statusCode == 403) {
    kind = OnlineSourceErrorKind.accessDenied;
    variant = OnlineSourceErrorVariant.none;
  } else if (statusCode == 404) {
    kind = context == OnlineSourceErrorContext.detail ||
            context == OnlineSourceErrorContext.reader
        ? OnlineSourceErrorKind.notFound
        : OnlineSourceErrorKind.endpointInvalid;
    variant = OnlineSourceErrorVariant.none;
  } else if (statusCode == 429) {
    kind = OnlineSourceErrorKind.rateLimited;
    variant = OnlineSourceErrorVariant.none;
  } else if (statusCode == 400 || statusCode == 422) {
    kind = OnlineSourceErrorKind.badRequest;
    variant = OnlineSourceErrorVariant.none;
  } else if (errorCode == ResErrorCode.accessDenied) {
    kind = OnlineSourceErrorKind.accessDenied;
    variant = OnlineSourceErrorVariant.none;
  } else if (errorCode == ResErrorCode.parse) {
    kind = OnlineSourceErrorKind.pageMismatch;
    variant = OnlineSourceErrorVariant.none;
  } else if (errorCode == ResErrorCode.invalidArgument) {
    kind = OnlineSourceErrorKind.badRequest;
    variant = OnlineSourceErrorVariant.none;
  } else if (errorCode == ResErrorCode.unsupported) {
    kind = OnlineSourceErrorKind.endpointInvalid;
    variant = OnlineSourceErrorVariant.none;
  } else if (errorCode == ResErrorCode.network ||
      (statusCode != null && statusCode >= 500) ||
      (errorCode == null && statusCode == null)) {
    kind = OnlineSourceErrorKind.network;
    variant = OnlineSourceErrorVariant.none;
  } else {
    kind = OnlineSourceErrorKind.unknown;
    variant = OnlineSourceErrorVariant.none;
  }
  return _assemble(
    sourceKey: sourceKey,
    context: context,
    kind: kind,
    variant: variant,
    rawMessage: raw,
    originalText: original,
    hinted: hint != null,
    statusCode: statusCode,
    itemId: itemId,
  );
}

/// 探索层用：`ExploreError` 已带 code/statusCode/message，转成同一呈现。
///
/// 只服务列表/结果页上下文，因此 404 一律 `endpointInvalid`（不会出现 `notFound`）。
/// 顺序与 [describeOnlineSourceError] 一致：状态码优先，再判 `ExploreErrorCode`；
/// `expiredContinuation` 必须映射成「续页已过期」，不得被当作结构错误。
OnlineSourceError onlineSourceErrorFromExplore({
  required String sourceKey,
  required ExploreError error,
  required OnlineSourceErrorContext context,
  String? itemId,
}) {
  final raw = error.message.trim();
  final hint = _hintOf(raw);
  final original = hint == null ? raw : _textAfterFirstLine(raw);
  late final OnlineSourceErrorKind kind;
  late final OnlineSourceErrorVariant variant;
  if (hint != null) {
    kind = hint.kind;
    variant = hint.variant;
  } else if (error.statusCode == 401) {
    kind = OnlineSourceErrorKind.loginRequired;
    variant = OnlineSourceErrorVariant.none;
  } else if (error.statusCode == 403) {
    kind = OnlineSourceErrorKind.accessDenied;
    variant = OnlineSourceErrorVariant.none;
  } else if (error.statusCode == 404) {
    kind = OnlineSourceErrorKind.endpointInvalid;
    variant = OnlineSourceErrorVariant.none;
  } else if (error.statusCode == 429) {
    kind = OnlineSourceErrorKind.rateLimited;
    variant = OnlineSourceErrorVariant.none;
  } else if (error.statusCode == 400 || error.statusCode == 422) {
    kind = OnlineSourceErrorKind.badRequest;
    variant = OnlineSourceErrorVariant.none;
  } else if (error.statusCode != null && error.statusCode! >= 500) {
    kind = OnlineSourceErrorKind.network;
    variant = OnlineSourceErrorVariant.none;
  } else {
    switch (error.code) {
      case ExploreErrorCode.loginRequired:
        kind = OnlineSourceErrorKind.loginRequired;
      case ExploreErrorCode.accessDenied:
        kind = OnlineSourceErrorKind.accessDenied;
      case ExploreErrorCode.parse:
        kind = OnlineSourceErrorKind.pageMismatch;
      case ExploreErrorCode.invalidArgument:
        kind = OnlineSourceErrorKind.badRequest;
      case ExploreErrorCode.unsupported:
        kind = OnlineSourceErrorKind.endpointInvalid;
      case ExploreErrorCode.network:
        kind = OnlineSourceErrorKind.network;
      case ExploreErrorCode.expiredContinuation:
        kind = OnlineSourceErrorKind.continuationExpired;
    }
    variant = OnlineSourceErrorVariant.none;
  }
  final presentation = _assemble(
    sourceKey: sourceKey,
    context: context,
    kind: kind,
    variant: variant,
    rawMessage: raw,
    originalText: original,
    hinted: hint != null,
    statusCode: error.statusCode,
    itemId: itemId,
  );
  // §7.1 #8 口径（G4 复审裁定）：列表/分页的 network 失败应能打开站点首页 /
  // API 文档做诊断；详情页 network 仍不给「网页排查」（T2 裁定）。行动集合是
  // UI 的唯一行动来源，因此在这里补齐，而不是让各入口各自判断 URL。
  if (presentation.kind == OnlineSourceErrorKind.network &&
      presentation.diagnosticUrl != null) {
    return _withWebDiagnostics(presentation);
  }
  return presentation;
}

/// 给已经确认可诊断的呈现补「网页排查」行动（复制其余字段，不改其它语义）。
OnlineSourceError _withWebDiagnostics(OnlineSourceError error) {
  return OnlineSourceError(
    kind: error.kind,
    variant: error.variant,
    title: error.title,
    message: error.message,
    detail: error.detail,
    actions: {...error.actions, OnlineSourceErrorAction.openWebDiagnostics},
    diagnosticUrl: error.diagnosticUrl,
    statusCode: error.statusCode,
    sourceKey: error.sourceKey,
    itemId: error.itemId,
  );
}

/// 诊断 URL 能力表。返回 `null` = 该源/该场景没有诊断入口（调用方不显示按钮）。
///
/// 登记口径：只登记**有稳定公开网页**的源。域名会漂移（JM，见 30 号计划）或
/// 没有稳定公开网页（Picacg / Komiic）的源一律返回 `null`，UI 行为与改动前一致。
/// - nhentai：详情/阅读 → 作品页；列表/接口 → API 文档或站点首页。
/// - pixiv：详情/阅读 → `https://www.pixiv.net/artworks/{id}`；列表/接口 → 站点首页。
/// - ehentai：详情/阅读 → 作品完整链接（详情页 `id` 就是 `…/g/{id}/{token}/`，
///   裸 gid 没有 token 不能拼出稳定网页）；列表/接口 → 站点首页。
String? onlineSourceDiagnosticUrl({
  required String sourceKey,
  required OnlineSourceErrorContext context,
  required OnlineSourceErrorKind kind,
  String? itemId,
}) {
  switch (sourceKey) {
    case 'nhentai':
      switch (context) {
        case OnlineSourceErrorContext.detail:
        case OnlineSourceErrorContext.reader:
          final id = itemId?.trim() ?? '';
          if (id.isEmpty) return null;
          return switch (kind) {
            OnlineSourceErrorKind.notFound ||
            OnlineSourceErrorKind.accessDenied ||
            OnlineSourceErrorKind.pageMismatch =>
              'https://nhentai.net/g/$id/',
            _ => null,
          };
        case OnlineSourceErrorContext.list:
        case OnlineSourceErrorContext.api:
          return switch (kind) {
            OnlineSourceErrorKind.endpointInvalid ||
            OnlineSourceErrorKind.endpointUpgraded ||
            OnlineSourceErrorKind.pageMismatch =>
              'https://nhentai.net/api/v2/docs',
            _ => 'https://nhentai.net/',
          };
      }
    case 'pixiv':
      switch (context) {
        case OnlineSourceErrorContext.detail:
        case OnlineSourceErrorContext.reader:
          final id = itemId?.trim() ?? '';
          if (id.isEmpty) return null;
          return switch (kind) {
            OnlineSourceErrorKind.notFound ||
            OnlineSourceErrorKind.accessDenied ||
            OnlineSourceErrorKind.pageMismatch =>
              'https://www.pixiv.net/artworks/$id',
            _ => null,
          };
        case OnlineSourceErrorContext.list:
        case OnlineSourceErrorContext.api:
          return 'https://www.pixiv.net/';
      }
    case 'ehentai':
      switch (context) {
        case OnlineSourceErrorContext.detail:
        case OnlineSourceErrorContext.reader:
          return switch (kind) {
            OnlineSourceErrorKind.notFound ||
            OnlineSourceErrorKind.accessDenied ||
            OnlineSourceErrorKind.pageMismatch =>
              _ehGalleryWebUrl(itemId),
            _ => null,
          };
        case OnlineSourceErrorContext.list:
        case OnlineSourceErrorContext.api:
          return 'https://e-hentai.org/';
      }
    default:
      return null;
  }
}

/// e-hentai 作品网页：只接受详情页传入的完整画廊链接（含 token）。
///
/// 裸 gid 拼 `https://e-hentai.org/g/{id}/` 没有 token，不能保证打开的是该作品，
/// 因此宁可不给按钮也不给错链接（URL 能力表是唯一来源，UI 不得自行拼接）。
String? _ehGalleryWebUrl(String? itemId) {
  final raw = itemId?.trim() ?? '';
  if (raw.isEmpty) return null;
  final uri = Uri.tryParse(raw);
  if (uri == null || !uri.hasScheme) return null;
  final host = uri.host.toLowerCase();
  if (host != 'e-hentai.org' && host != 'exhentai.org') return null;
  final segments = uri.pathSegments;
  if (segments.length < 3 || segments.first != 'g') return null;
  return raw;
}

/// 该源是否具备「网页排查」能力（nhentai / pixiv / ehentai）。
///
/// 未登记的源（jm / picacg / komiic）保持 `false`：探索列表不换文案、不加按钮，
/// 详情错误页也不出现「网页排查」——这是 P1-4 的防回归契约。
bool hasOnlineSourceDiagnostics(String sourceKey) =>
    sourceKey == 'nhentai' || sourceKey == 'pixiv' || sourceKey == 'ehentai';

// ============================================================
// 内部实现
// ============================================================

({OnlineSourceErrorKind kind, OnlineSourceErrorVariant variant})? _hintOf(
  String raw,
) {
  // 提示只认**首行**：写提示的一层可以把原始异常文本跟在第二行起（见
  // [OnlineSourceErrorHints] 的多行约定）。单行 message 仍然整体参与匹配，
  // 因此既有 nhentai 提示的行为不变。
  switch (_firstLine(raw)) {
    case OnlineSourceErrorHints.nhentaiAgeGate:
      return (
        kind: OnlineSourceErrorKind.pageMismatch,
        variant: OnlineSourceErrorVariant.ageGate,
      );
    case OnlineSourceErrorHints.nhentaiChallenge:
      return (
        kind: OnlineSourceErrorKind.pageMismatch,
        variant: OnlineSourceErrorVariant.challenge,
      );
    case OnlineSourceErrorHints.nhentaiStructureChanged:
      return (
        kind: OnlineSourceErrorKind.pageMismatch,
        variant: OnlineSourceErrorVariant.structureChanged,
      );
    case OnlineSourceErrorHints.nhentaiLegacyEndpoint:
      return (
        kind: OnlineSourceErrorKind.endpointUpgraded,
        variant: OnlineSourceErrorVariant.none,
      );
    // JS 自定源详情失败的四类真实原因（见 hints 文件里的真机事故说明）。
    case OnlineSourceErrorHints.jsDetailNetworkUnreachable:
      return (
        kind: OnlineSourceErrorKind.network,
        variant: OnlineSourceErrorVariant.unreachable,
      );
    case OnlineSourceErrorHints.jsDetailAccessRejected:
      return (
        kind: OnlineSourceErrorKind.sourceRejected,
        variant: OnlineSourceErrorVariant.none,
      );
    case OnlineSourceErrorHints.jsDetailScriptParseFailed:
      return (
        kind: OnlineSourceErrorKind.sourceExecution,
        variant: OnlineSourceErrorVariant.scriptParse,
      );
    case OnlineSourceErrorHints.jsDetailScriptFailed:
      return (
        kind: OnlineSourceErrorKind.sourceExecution,
        variant: OnlineSourceErrorVariant.none,
      );
    case OnlineSourceErrorHints.jsDetailCapabilityMissing:
      return (
        kind: OnlineSourceErrorKind.sourceExecution,
        variant: OnlineSourceErrorVariant.capabilityMissing,
      );
  }
  return null;
}

/// 首行（提示行）。没有换行时就是整个文本。
String _firstLine(String raw) {
  final index = raw.indexOf('\n');
  return (index < 0 ? raw : raw.substring(0, index)).trim();
}

/// 提示行之后的内容；没有内容时退回整个文本（宁可重复一遍提示，也不丢原始错误）。
String _textAfterFirstLine(String raw) {
  final index = raw.indexOf('\n');
  if (index < 0) return raw;
  final rest = raw.substring(index + 1).trim();
  return rest.isEmpty ? raw : rest;
}

OnlineSourceError _assemble({
  required String sourceKey,
  required OnlineSourceErrorContext context,
  required OnlineSourceErrorKind kind,
  required OnlineSourceErrorVariant variant,
  required String rawMessage,
  required String originalText,
  required bool hinted,
  int? statusCode,
  String? itemId,
}) {
  final copy = _copyFor(kind, variant);
  final diagnosticUrl = onlineSourceDiagnosticUrl(
    sourceKey: sourceKey,
    context: context,
    kind: kind,
    itemId: itemId,
  );
  final actions = Set<OnlineSourceErrorAction>.of(copy.actions);
  // 能力表没有诊断入口的源/场景，不保留「网页排查」行动：UI 只按行动集合渲染，
  // 这里过滤比让 UI 再判一次更不容易漏。
  if (diagnosticUrl == null) {
    actions.remove(OnlineSourceErrorAction.openWebDiagnostics);
  }
  final message = _mainMessage(
    kind: kind,
    variant: variant,
    rawMessage: rawMessage,
    originalText: originalText,
    fallback: copy.message,
    // 命中提示 = 已经知道确切原因：文案表说了算，原始英文/异常栈不许透到主文案。
    hinted: hinted,
  );
  return OnlineSourceError(
    kind: kind,
    variant: variant,
    title: copy.title,
    message: message,
    detail: _buildDetail(
      originalText: originalText,
      sourceKey: sourceKey,
      statusCode: statusCode,
      itemId: itemId,
      diagnosticUrl: diagnosticUrl,
      kind: kind,
    ),
    actions: actions,
    diagnosticUrl: diagnosticUrl,
    statusCode: statusCode,
    sourceKey: sourceKey,
    itemId: itemId,
  );
}

/// 主文案正文。三类来源优先用文案表，其余按需复用原始文案：
/// - `network`/`unknown` 的原始文案本身是中文时直接复用（NH/Komiic 已中文化）；
/// - 明确分类（命中提示）的一律用文案表，原始英文/异常栈只进诊断详情；
/// - **源执行失败且无更细分类**时，把原始错误摘要拼进正文：只说「源执行失败，
///   请重试」等于什么都没说，用户既不知道该重新登录还是等源更新，开发者拿不到
///   任何线索。摘要只取第一行并截断，完整文本仍在诊断详情里。
String _mainMessage({
  required OnlineSourceErrorKind kind,
  required OnlineSourceErrorVariant variant,
  required String rawMessage,
  required String originalText,
  required String fallback,
  required bool hinted,
}) {
  if (kind == OnlineSourceErrorKind.sourceExecution &&
      variant == OnlineSourceErrorVariant.none) {
    final summary = _singleLineSummary(originalText);
    if (summary.isNotEmpty) return '源执行失败：$summary';
    return fallback;
  }
  if (hinted) return fallback;
  if (kind != OnlineSourceErrorKind.network &&
      kind != OnlineSourceErrorKind.unknown) {
    return fallback;
  }
  final raw = rawMessage.trim();
  if (raw.isNotEmpty && _looksChinese(raw)) return raw;
  return fallback;
}

/// 单行摘要：原始异常的第一行 + 截断。
///
/// 为什么只取第一行：JS 异常第二行起是 `at loadInfo (<wnacg>:640:34)` 这类栈，
/// 放进主文案就变成英文栈裸奔；而第一行（如
/// `TypeError: cannot read property 'text' of null`）本身就是最有信息量的部分。
///
/// Dart 侧的 `Bad state: ` / `Exception: ` 前缀对用户没有意义（它只是 Dart 的
/// 异常类型名），去掉后「源执行失败：源返回的详情不是对象…」才是可读的句子；
/// JS 侧前缀（`TypeError:` / `ReferenceError:`）要保留——那是判断病因的关键。
String _singleLineSummary(String text) {
  var firstLine = text.trim().split('\n').first.trim();
  for (final prefix in const ['Bad state: ', 'Exception: ']) {
    if (firstLine.startsWith(prefix)) {
      firstLine = firstLine.substring(prefix.length).trim();
      break;
    }
  }
  if (firstLine.isEmpty) return '';
  const limit = 160;
  if (firstLine.length <= limit) return firstLine;
  return '${firstLine.substring(0, limit)}…';
}

bool _looksChinese(String text) {
  var cjk = 0;
  var meaningful = 0;
  for (final rune in text.runes) {
    if (rune <= 0x20) continue;
    final isCjk = (rune >= 0x4E00 && rune <= 0x9FFF) ||
        (rune >= 0x3400 && rune <= 0x4DBF) ||
        (rune >= 0x3000 && rune <= 0x303F) ||
        (rune >= 0xFF00 && rune <= 0xFFEF);
    final isAsciiWord = (rune >= 0x30 && rune <= 0x39) ||
        (rune >= 0x41 && rune <= 0x5A) ||
        (rune >= 0x61 && rune <= 0x7A);
    if (isCjk) {
      cjk++;
      meaningful++;
    } else if (isAsciiWord) {
      meaningful++;
    }
    // 其他标点/符号不计入分母：否则「连接失败：…」会被英文标点拉低占比。
  }
  if (meaningful == 0) return false;
  return cjk * 10 >= meaningful * 3;
}

String _buildDetail({
  required String originalText,
  required String sourceKey,
  required int? statusCode,
  required String? itemId,
  required String? diagnosticUrl,
  required OnlineSourceErrorKind kind,
}) {
  final id = itemId?.trim() ?? '';
  return [
    '原始错误：${originalText.isEmpty ? '（无）' : originalText}',
    '错误类型：${_errorTypeLabel(kind, statusCode)}',
    'HTTP 状态：${_httpStatusText(kind, statusCode)}',
    '来源：$sourceKey',
    if (id.isNotEmpty) '作品：$id',
    '诊断地址：${_diagnosticUrlText(diagnosticUrl)}',
  ].join('\n');
}

/// 诊断详情里的「错误类型」：中文分类，**不**写 enum 名或「未提供」。
///
/// 为什么先看状态码：状态码是站点/接口真实返回过的事实，比上层猜的分类更可
/// 核对（例：5xx 在界面上归到「网络」，但诊断里必须说清这是 HTTP 错误，否则
/// 复制给开发者的信息会把人往「断网」方向带）。
String _errorTypeLabel(OnlineSourceErrorKind kind, int? statusCode) {
  if (statusCode != null) return 'HTTP 错误';
  return switch (kind) {
    OnlineSourceErrorKind.network => '网络错误',
    OnlineSourceErrorKind.sourceExecution => '源执行异常',
    OnlineSourceErrorKind.pageMismatch => '页面结构异常',
    OnlineSourceErrorKind.continuationExpired => '续页过期',
    OnlineSourceErrorKind.sourceRejected ||
    OnlineSourceErrorKind.loginRequired ||
    OnlineSourceErrorKind.accessDenied ||
    OnlineSourceErrorKind.notFound ||
    OnlineSourceErrorKind.endpointInvalid ||
    OnlineSourceErrorKind.endpointUpgraded ||
    OnlineSourceErrorKind.rateLimited ||
    OnlineSourceErrorKind.badRequest =>
      'HTTP 错误',
    OnlineSourceErrorKind.unknown => '未能归类',
  };
}

/// 诊断详情里的「HTTP 状态」：有状态码就写数字，没有就写**为什么没有**。
///
/// 老实现写「未知」，在源执行失败（请求甚至没发出去 / 页面解析途中抛错）时是
/// 假信息：它不是"不知道"，而是"这一步根本不该有 HTTP 状态"。写清不适用原因，
/// 用户才知道该往哪个方向排查。
String _httpStatusText(OnlineSourceErrorKind kind, int? statusCode) {
  if (statusCode != null) return '$statusCode';
  return switch (kind) {
    OnlineSourceErrorKind.sourceExecution => '不适用（源执行阶段失败）',
    OnlineSourceErrorKind.network => '不适用（未收到 HTTP 响应）',
    OnlineSourceErrorKind.continuationExpired => '不适用（续页句柄过期）',
    _ => '不适用',
  };
}

/// 诊断详情里的「诊断地址」。
///
/// 有登记过网页能力表（nhentai / pixiv / ehentai）时给可打开的网页；否则写清
/// 「该源未提供作品地址」——不写「无」：那看起来像把已有信息丢弃了，而 JS 自定源
/// 的详情模型本来就没有作品页 URL 字段（venera `ComicDetails` 同样没有）。
String _diagnosticUrlText(String? diagnosticUrl) {
  final url = diagnosticUrl?.trim() ?? '';
  if (url.isNotEmpty) return url;
  return '该源未提供作品地址';
}

/// 中文文案表（计划 64 §4.1）。措辞可微调，但语义与行动不得缩水。
({String title, String message, Set<OnlineSourceErrorAction> actions}) _copyFor(
  OnlineSourceErrorKind kind,
  OnlineSourceErrorVariant variant,
) {
  const retry = OnlineSourceErrorAction.retry;
  const login = OnlineSourceErrorAction.login;
  const web = OnlineSourceErrorAction.openWebDiagnostics;
  const copy = OnlineSourceErrorAction.copyDiagnostics;
  if (kind == OnlineSourceErrorKind.pageMismatch) {
    return switch (variant) {
      OnlineSourceErrorVariant.ageGate => (
          title: '需要年龄确认',
          message: '站点返回的是年龄确认页（18+），应用拿到的是确认页而不是作品页。'
              '可打开网页排查确认站点状态；重新登录可能刷新凭据。',
          actions: const {retry, web, login, copy},
        ),
      OnlineSourceErrorVariant.challenge => (
          title: '站点验证页',
          message: '站点返回了 Cloudflare 人机验证页。请更换代理节点或稍后重试；'
              '可在网页排查里查看验证页状态。',
          actions: const {retry, web, copy},
        ),
      OnlineSourceErrorVariant.structureChanged => (
          title: '页面结构无法识别',
          message: '站点返回的页面不是作品页（可能已改版）。请更新应用；'
              '可打开网页确认，或复制诊断信息反馈。',
          actions: const {retry, web, copy},
        ),
      OnlineSourceErrorVariant.none ||
      // 新增的几个 variant 只服务其它 kind；pageMismatch 下不该出现，
      // 按「结构无法识别」兜底，避免 switch 不穷尽。
      OnlineSourceErrorVariant.unreachable ||
      OnlineSourceErrorVariant.scriptParse ||
      OnlineSourceErrorVariant.capabilityMissing => (
          title: '页面结构无法识别',
          message: '站点返回的内容无法解析（可能已改版）。请更新应用或稍后重试；'
              '可复制诊断信息反馈。',
          actions: const {retry, web, copy},
        ),
    };
  }
  return switch (kind) {
    OnlineSourceErrorKind.notFound => (
        title: '作品不存在',
        message: '该作品可能已被删除或下架（HTTP 404）。'
            '可返回列表换一本，或打开网页确认作品页状态。',
        actions: const {retry, web, copy},
      ),
    OnlineSourceErrorKind.endpointInvalid => (
        title: '接口不可用',
        message: '接口地址已失效，常见于站点升级或应用版本过旧（HTTP 404/405）。'
            '请更新应用后重试，或打开接口文档确认。',
        actions: const {retry, web, copy},
      ),
    OnlineSourceErrorKind.loginRequired => (
        title: '需要登录',
        message: '登录态已失效或尚未登录（HTTP 401）。请重新登录后再打开。',
        actions: const {login, retry, copy},
      ),
    OnlineSourceErrorKind.accessDenied => (
        title: '访问被拒绝',
        message: '站点拒绝了这次请求（HTTP 403）。'
            '可能是权限限制、Cloudflare 拦截或代理节点问题；可更换节点或稍后重试。',
        actions: const {retry, web, copy},
      ),
    OnlineSourceErrorKind.endpointUpgraded => (
        title: '接口已升级',
        message: '站点已下线旧接口（HTTP 403，要求使用新 API）。'
            '请更新应用；可打开接口文档查看现状。',
        actions: const {web, copy},
      ),
    OnlineSourceErrorKind.rateLimited => (
        title: '请求过于频繁',
        message: '站点正在限流（HTTP 429）。请稍等一段时间再试；'
            '频繁切换节点也可能触发限流。',
        actions: const {retry, copy},
      ),
    OnlineSourceErrorKind.badRequest => (
        title: '请求参数无效',
        message: '请求被站点拒绝（HTTP 400）。可能是作品 ID 或参数异常；'
            '请重新进入作品页，若持续出现请复制诊断信息反馈。',
        actions: const {retry, copy},
      ),
    OnlineSourceErrorKind.network => switch (variant) {
      // 「网络不可达」是用户能直接对上的事实（DNS/连接失败/超时），比笼统的
      // 「网络连接失败」更能指导行动：换网络、开/关 VPN。
      OnlineSourceErrorVariant.unreachable => (
          title: '网络不可达',
          message: '网络不可达，请检查网络或 VPN 后重试。',
          actions: const {retry, copy},
        ),
      _ => (
          title: '网络连接失败',
          message: '无法访问站点（连接失败/超时/DNS/服务端 5xx）。'
              '请检查网络或代理后重试。',
          actions: const {retry, copy},
        ),
    },
    // 解析异常不能证明登录失效：错误的作品路径和页面改版也可能让源找不到元素。
    OnlineSourceErrorKind.sourceExecution => switch (variant) {
      OnlineSourceErrorVariant.scriptParse => (
          title: '源加载失败',
          message: '源解析页面失败：没有找到详情所需的内容。'
              '请从搜索结果重新打开；若仍失败，请检查源更新或复制诊断信息。',
          actions: const {retry, copy},
        ),
      OnlineSourceErrorVariant.capabilityMissing => (
          title: '源不支持详情',
          message: '该源没有实现详情接口（comic.loadInfo）。'
              '请检查源是否有更新，或重新安装该源。',
          actions: const {retry, copy},
        ),
      // 其它脚本异常：正文由 `_mainMessage` 拼上原始错误摘要（见那里的说明）。
      _ => (
          title: '源加载失败',
          message: '源执行失败。请重试；若持续出现请复制诊断信息反馈。',
          actions: const {retry, copy},
        ),
    },
    // 站点明确拒绝了源的请求（401/403）：最可操作的出路是重新登录该源。
    OnlineSourceErrorKind.sourceRejected => (
        title: '被站点拒绝',
        message: '站点拒绝了该源的请求（可能需要登录）。请先重新登录该源；'
            '若登录后仍被拒绝，可能是站点风控、地区限制或代理节点问题。',
        actions: const {login, retry, copy},
      ),
    OnlineSourceErrorKind.continuationExpired => (
        title: '续页已过期',
        message: '这次的分页请求已经过期，重新从头加载列表即可。',
        actions: const {retry},
      ),
    OnlineSourceErrorKind.unknown => (
        title: '加载失败',
        message: '出现了未归类的错误。请重试；若持续出现请复制诊断信息反馈。',
        actions: const {retry, copy},
      ),
    // pageMismatch 已在上方提前返回，这里只是让 switch 穷尽。
    OnlineSourceErrorKind.pageMismatch => (
        title: '页面结构无法识别',
        message: '站点返回的内容无法解析（可能已改版）。请更新应用或稍后重试；'
            '可复制诊断信息反馈。',
        actions: const {retry, web, copy},
      ),
  };
}
