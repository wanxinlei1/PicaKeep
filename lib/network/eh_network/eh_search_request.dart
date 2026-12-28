/// Preserves user expressions and only normalizes the documented quoted alias
/// form `namespace:"first | alias"`. Bare pipes/extra colons stay literal.
String normalizeEhSearchAliases(String keyword) => keyword.replaceAllMapped(
      RegExp(r'''([a-zA-Z]+):(["'])([^"']* \| [^"']*)\2'''),
      (match) => '${match[1]}:"${match[3]!.split(' | ').first}\$"',
    );

/// 关闭站点服务端过滤的三个参数，等价于列表页上的 `[Disable Filters]`。
///
/// **由用户开关控制，默认关闭**（`ehSiteFilterBypass` 源数据键）：
/// - 关闭时请求与 036 之前逐字一致，尊重 EH 账号侧的排除语言 / 标签 /
///   上传者过滤；
/// - 打开后由 [buildEhSearchUri] 与续页的 [applyEhSiteFilterBypass] 追加，
///   避免登录态搜索结果被**用户不可见**的第二层过滤凭空清空
///   （站点显示 `Filtered N galleries from this page.` / `No unfiltered
///   results found.`，应用只拿到合法但为空的列表页）；
/// - 对未登录用户无副作用（站点本来就没有账号过滤设置，参数会被忽略）；
/// - 站点若改参数名，只需改这一处。
const Map<String, String> ehSiteFilterBypassParams = {
  'f_sft': 'on', // tags
  'f_sfu': 'on', // uploaders
  'f_sfl': 'on', // languages
};

/// [bypassSiteFilters] 默认 `false`：默认路径只含 `f_search` 与显式筛选条件。
Uri buildEhSearchUri(String base, String keyword,
        {int? fCats,
        int? startPages,
        int? endPages,
        int? minStars,
        int? expunged,
        bool bypassSiteFilters = false}) =>
    Uri.parse(base).replace(path: '/', queryParameters: {
      'f_search': normalizeEhSearchAliases(keyword),
      if (fCats != null) 'f_cats': '$fCats',
      if (startPages != null) 'f_spf': '$startPages',
      if (endPages != null) 'f_spt': '$endPages',
      if (minStars != null) 'f_srdd': '$minStars',
      if (expunged == 1) 'f_sh': 'on',
      // 顺序：f_search 首位、条件参数依次、旁路三参数在开关打开时固定末尾。
      // Uri.replace 的 query 顺序与 map 迭代顺序一致。
      if (bypassSiteFilters) ...ehSiteFilterBypassParams,
    });

/// 给已存在的列表 URL 幂等补上三个站点过滤旁路参数。
///
/// 站点返回的 `#dnext` 游标不保证携带首页的查询参数；第 2 页起若丢掉
/// `f_sft/f_sfu/f_sfl`，登录态仍会在翻页时被重新过滤掉。
/// 键已存在时覆盖为 `on`，其余 query 参数与顺序保持不变。
Uri applyEhSiteFilterBypass(Uri uri) => uri.replace(
    queryParameters: {...uri.queryParameters, ...ehSiteFilterBypassParams});
