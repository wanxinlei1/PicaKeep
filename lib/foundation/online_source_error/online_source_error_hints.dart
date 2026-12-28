/// 网络层写入 `Res.errorMessage` 的**中文提示常量**。
///
/// ## 为什么要有这一层
///
/// 同一个 HTTP 状态码可能对应完全不同的真实原因：`200` 既可能是正常详情页，
/// 也可能是年龄确认页、Cloudflare 挑战页或改版后的未知页面；`403` 既可能是
/// 权限限制，也可能是站点下线旧接口。状态码本身分辨不了，只有**抓到响应的
/// 网络层**能分辨。
///
/// 本项目的公共契约（`Res` / `ResErrorCode`）冻结，不能为一个展示细分新增字段，
/// 因此网络层把判定结果写成这里的中文常量放进 `Res.errorMessage`，映射层
/// （`online_source_error.dart`）再**精确匹配**常量还原出分类。
///
/// ## 约束
///
/// - 只放常量，不做逻辑；本文件必须保持纯 Dart（禁止 Flutter / pages 依赖）。
/// - 网络层必须**原样**返回这些字符串，不得改写、拼接前缀或翻译后再写入，
///   否则精确匹配会静默失效（200 年龄门/挑战/改版会全部落成「页面结构无法识别」）。
/// - 新增源的前缀按 `源名 + 现象` 命名，避免跨源同文案造成误判。
/// - **多行约定**：写提示的一层可以把提示放在 `Res.errorMessage` 的**第一行**，
///   后面换行跟原始异常文本。映射层（`online_source_error.dart`）按首行精确匹配
///   得到分类，其余文本只进诊断详情。改首行匹配规则前先读那边的说明。
abstract final class OnlineSourceErrorHints {
  /// 详情/阅读请求拿到的是年龄确认页（站点匿名访问 18+ 作品时的 200 页面）。
  static const nhentaiAgeGate = 'NH 返回年龄确认页（缺少 age_verified 凭据）';

  /// 详情/阅读请求拿到的是 Cloudflare 人机验证页。
  static const nhentaiChallenge = 'NH 返回 Cloudflare 人机验证页';

  /// 详情/阅读请求拿到的是 200，但页面不是作品页（站点改版 / 结构未知）。
  static const nhentaiStructureChanged = 'NH 返回的页面不是作品页（站点可能改版）';

  /// 站点返回 403 且明确要求改用新 API（旧接口已下线）。
  static const nhentaiLegacyEndpoint = 'NH 旧接口已下线，站点要求使用新 API';

  // ==========================================================================
  // JS 自定源：详情（comic.loadInfo）失败
  // --------------------------------------------------------------------------
  // 为什么这几条必须存在（2026-12-12 真机事故）：
  //
  // JS 源在 `comic.loadInfo` 里自己请求页面、自己解析。它抛出的异常既不是
  // 「网络层失败」也不是「HTTP 失败」，而是**源脚本自己坏了**（页面结构变了 /
  // 未登录时元素不存在 / 源没做空值检查）。老实现把异常吞成 null，详情页只能
  // 报「JS 源详情为空，请检查源配置」；`Res` 又没有 errorCode/statusCode，
  // 映射层于是落进「双空 → network」兜底，界面标题变成「网络连接失败」，
  // 把用户推去排查网络（实际是 `wnacg.js` 的 `querySelector(...).text` 抛了
  // `TypeError: cannot read property 'text' of null`）。
  //
  // 这里给每条真实原因一个可精确匹配的首行提示；原始异常文本跟在第二行起，
  // 只进诊断详情（可复制给开发者），主文案用各自的行动建议。
  // ==========================================================================

  /// 源请求页面时网络不可达（DNS / 连接失败 / 超时）。
  static const jsDetailNetworkUnreachable = 'JS 源网络不可达';

  /// 源被站点拒绝（HTTP 401/403，通常需要重新登录或换节点）。
  static const jsDetailAccessRejected = 'JS 源请求被站点拒绝';

  /// 源解析页面时抛错（典型：`cannot read property 'text' of null`）——
  /// 页面结构变了，或未登录拿到的是风控/登录页而不是作品页。
  static const jsDetailScriptParseFailed = 'JS 源解析页面失败';

  /// 源脚本其它执行异常（非解析类：`ReferenceError`、源返回形态不合契约等）。
  static const jsDetailScriptFailed = 'JS 源执行失败';

  /// 源文件根本没有实现 `comic.loadInfo`（能力缺口，不是执行失败）。
  static const jsDetailCapabilityMissing = 'JS 源未实现详情接口';
}
