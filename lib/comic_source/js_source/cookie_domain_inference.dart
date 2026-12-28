// 「网页登录 / 粘贴 Cookie」的默认站点地址推断（全应用唯一实现）。
//
// ## 为什么需要分级，为什么按这个可靠性顺序
//
// 两个入口都先要回答同一件事：**这个源的站点在哪**。网页登录要打开一个能登录的
// 页面，粘贴 Cookie 要知道把凭据归到哪个 host。但源的能力声明里**没有**域名字段
// （`JsAccountCapability` 只有 url / fields / registerWebsite），宿主只能推断。
//
// 推断错比空着更糟：一个错的默认值会让用户点进 404 白页（网页登录），或把 Cookie
// 写到别人的域（粘贴 Cookie）——用户会以为功能坏了，还得先手删错值。所以这里按
// **可靠性降序**逐级尝试，第一个成功的就用；全都不可靠就返回空，让用户自己填。
//
// ### ① `account.registerWebsite`（源声明的注册页）—— 最准
//
// 这是源作者写给**用户在浏览器里打开**的地址，天然是人可访问的站点；而且它由源在
// 运行期算出来（`baozi` 是 getter，依赖语言 / 域名设置），比任何静态文本都贴近
// 真实配置。登录页解析能力那次探测已经拿到它，不需要额外建引擎。
//
// ### ② 执行源的 `baseUrl` —— 次之
//
// 源自己算出来的站点根（含用户改过的自建地址 / 镜像域名），比「设置默认值」更贴近
// **当前配置**。代价是它常是 getter，会抛错：`wnacg` 在 `domain0` 为空时
// `throw 'Custom domain is not set'`；`jm` 在域名列表未刷新时拼出 `https://undefined`。
// 所以必须 try/catch，失败就落到下一级。
//
// ⚠️ **不为这一级专门建引擎**：建引擎要读文件 + 执行 init()，为一个提示值太重；
// 只有运行时已经存在（登录页解析能力时建过）才读，否则直接跳过。
// 唯一的例外是「网页登录」地址确认框：用户主动点开、且马上就*要用*这个源的引擎，
// 此时允许现建一次再读（见 [resolveCookieDomainForWebviewLogin]）。
//
// ### ③ 源声明的设置默认值里的域名类项
//
// 源作者写下的默认值（`wnacg` 的 `domain0: 'wnacg.com'`、kavita / komga 的
// `base_url`）。不是运行期实际值（用户可能改过），但仍是作者明确的声明。
//
// ### ④ 静态扫源文件里的字面量 —— 最后一层兜底
//
// 最不可靠：纯字形匹配，源里到处是与「登录站点」无关的地址（源更新地址、代码仓库、
// 对象存储、CDN、API 端点）。只有在 ①②③ 全空时才用，且必须过噪声过滤——
// **宁可返回空，也不返回错地址**（见 [scanHostFromSourceText]）。
//
// ## 与旧实现的关系
//
// 旧版只有 ③ + ④（`guessSourceCookieDomain` / `_scanDomainFromSourceText`）。实测
// 12 个会显示「网页登录」的源里只有 3 个猜对：`jm` 扫出对象存储域名
// （`rup4a04-c02.tos-cn-hongkong.bytepluses.com`），`zaimanhua` 扫出源仓库地址
// （`git.nyne.dev`），2 个指向 demo 服务器，6 个猜不到。①② 是本次新增的两级，
// ④ 的噪声过滤也重做了。
//
// ## 边界
//
// 本文件只做「推测」：不写 Cookie、不发网络、不建引擎。返回值一律只是输入框里的
// **默认值 / 提示值**，用户可改；界面按 [CookieDomainSource] 告诉用户该值有多可信。
library;

import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/log.dart';

/// 一次默认站点推断的**来源**，界面据此告诉用户「这个默认值有多可信」。
///
/// 声明顺序 = 可靠性降序（[index] 越小越可信）。覆盖逻辑（异步结果该不该替换
/// 已有的同步默认值）直接比较它，所以**不要重排**这个枚举。
enum CookieDomainSource {
  /// ① 源声明的注册页（`account.registerWebsite`）。
  registerWebsite('从源声明的注册页推断；若打不开，请改成站点主页'),

  /// ② 执行源自己算出来的 `baseUrl`。
  baseUrl('从源的 baseUrl 推断；若打不开，请改成站点主页'),

  /// ③ 源声明的设置默认值里的域名类项。
  settingDefault('从源设置的默认值推断；若打不开，请改成站点主页'),

  /// ④ 静态扫描源文件里的字面量地址（可能不准）。
  sourceTextScan('从源文件推断，可能不准；请确认或改成站点主页'),

  /// 什么都没推断出来，输入框留空由用户填。
  none('请填写站点地址（例如 https://example.com/）');

  const CookieDomainSource(this.hint);

  /// 输入框下方的提示语（中文）。`none` 时是「请填写」而非「这是推断值」。
  final String hint;

  /// 本来源是否比 [other] 更可靠。
  ///
  /// 用途：对话框先显示同步推断（①③），异步补到 ②④ 后，只有更可信的结果才替换
  /// 用户眼前的默认值——否则异步的静态扫描会把「源声明的默认值」冲掉。
  bool isMoreReliableThan(CookieDomainSource other) => index < other.index;
}

/// 一次推断的结果：归一化后的 host + 它来自哪一级。
class CookieDomainGuess {
  const CookieDomainGuess(this.host, this.source);

  /// 什么都没猜到：输入框留空。
  static const CookieDomainGuess none =
      CookieDomainGuess('', CookieDomainSource.none);

  /// 归一化后的 host（无 scheme / 路径 / 端口），见 [normalizeCookieHost]。
  final String host;

  /// 这个 host 是推断链的哪一级给出的。
  final CookieDomainSource source;

  bool get isEmpty => host.isEmpty;

  bool get isNotEmpty => host.isNotEmpty;

  /// 网页登录输入框的默认值：`https://<host>/`；没猜到时为空串（不硬造地址）。
  String get defaultUrl => host.isEmpty ? '' : 'https://$host/';

  @override
  String toString() => 'CookieDomainGuess($host, ${source.name})';
}

/// 把用户输入的域名 / 站点地址规范成 CookieJar 需要的 host；非法返回 null。
///
/// 接受 `wnacg.com`、`.wnacg.com`、`https://wnacg.com/albums.html`、
/// `wnacg.com:443` 这几种写法，统一成小写裸 host。Cookie 只按 host 归档，路径与
/// 端口不参与匹配（`cookie_jar` 的 host 键就是 `uri.host`）。
///
/// 它同时是「从注册页 URL 里取 host」的实现（见 [hostFromSiteUrl]），两条路必须
/// 用同一套规则：用户手填的域名与源声明的 URL 归一化口径不同，会出现「默认值看着
/// 对、写进 jar 的却是另一个 host」这种最难查的问题。
String? normalizeCookieHost(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return null;
  text = text.replaceFirst(RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*://'), '');
  final cut = text.indexOf(RegExp(r'[/?#]'));
  if (cut >= 0) text = text.substring(0, cut);
  text = text.replaceFirst(RegExp(r':\d+$'), '');
  while (text.startsWith('.')) {
    text = text.substring(1);
  }
  text = text.toLowerCase();
  if (text.isEmpty || text.contains(RegExp(r'\s'))) return null;
  // 只允许 host 合法字符；拒绝 `..` 与首尾横线这类明显错误的写法。
  if (!RegExp(r'^[a-z0-9._\-]+$').hasMatch(text)) return null;
  if (text.contains('..') || text.startsWith('-') || text.endsWith('-')) {
    return null;
  }
  // ⚠️ 必须含至少一个点才算域名（`localhost` 例外）。
  //
  // 不加这道闸，`domainSelection` 这类 **select 设置**的 `default: "0"`（那是
  // 选项的 value，不是地址）会被当成合法 host —— 实测「网页登录」因此给绅士漫画
  // 猜出 `https://0/`，用户看到一个明显错的默认值只能手打。
  // 真实域名一定带点（`wnacg.com` / `exhentai.org`）；纯数字 / 单词都不是。
  final looksLikeHostname = text == 'localhost' || text.contains('.');
  if (!looksLikeHostname) return null;
  return text;
}

/// 从「人可访问的站点地址」（注册页 / 登录页 URL）里取 host。
///
/// ⚠️ **保留原 host，不剥 `api.` / `account-api.` 之类前缀**：剥错比不剥更糟——
/// 有些站点的 API 子域直连也能打开，而剥出来的裸域未必是用户能登录的那一个；
/// 而一个打不开的地址会让用户以为功能坏了。推断结果只作默认值，输入框下方会说明
/// 「若打不开请改成站点主页」。
String? hostFromSiteUrl(String? url) {
  if (url == null) return null;
  final host = normalizeCookieHost(url);
  return (host == null || host.isEmpty) ? null : host;
}

/// ① 源声明的注册页 → host。空 / 非法 → [CookieDomainGuess.none]。
CookieDomainGuess guessCookieDomainFromRegisterWebsite(String? registerWebsite) {
  final host = hostFromSiteUrl(registerWebsite);
  if (host == null) return CookieDomainGuess.none;
  return CookieDomainGuess(host, CookieDomainSource.registerWebsite);
}

/// ② 读源自己算出来的 `baseUrl`；取不到 / 抛错 / 不是合法地址 → null。
///
/// ⚠️ 必须 catch 且只记 warning：`baseUrl` 常是 getter，源会在这里读用户设置、
/// 查镜像域名，条件不满足时**主动抛错**（`wnacg` 的 `Custom domain is not set`）。
/// 那是「这个源此刻没有可用地址」，不是程序错误，更不该阻断下一级推断。
///
/// 返回值不是 String 也算「本极无结论」：源没声明 `baseUrl` 时 `readPath` 得到
/// undefined，`jm.js` 在域名列表未刷新时会拼出 `https://undefined`（归一化失败）。
String? readJsSourceBaseUrl(JsSourceRuntime runtime) {
  try {
    // readPath 直接求值 `globalThis.__jsSource.baseUrl`：同步 getter 会在此执行。
    final value = runtime.host.readPath('__jsSource', 'baseUrl');
    if (value is String) {
      final host = normalizeCookieHost(value);
      if (host != null && host.isNotEmpty) return host;
    }
  } catch (error) {
    Log.warning('JS源', '${runtime.jsKey} 的 baseUrl 取值失败，跳过该级推断：$error');
  }
  return null;
}

/// ③ 从源声明的设置默认值里找域名。
///
/// 只认「键名像域名 / 地址」且默认值是裸域名或 URL 的设置项：
/// - `wnacg.js`：`domain0` 默认 `wnacg.com`；
/// - komga / kavita：`base_url` 默认 `http://localhost:25600` / demo 地址（host 取
///   `localhost` 或 demo 域，作为默认值仍比空着好，用户可改成真实地址）。
///
/// 猜不到返回 [CookieDomainGuess.none]。**不**拿索引里的 `url`（那是源更新地址，
/// 指向 jsdelivr 之类的 CDN，写进去只会把登录 Cookie 发错地方）。
CookieDomainGuess guessCookieDomainFromSettings(String jsKey) {
  final record = JsSources.index[jsKey];
  if (record == null) return CookieDomainGuess.none;
  final preferred = <String>[];
  final others = <String>[];
  for (final entry in record.declaredSettings.entries) {
    // `select` 的 `default` 是**选项的 value**（常见 `'0'` / `'1'` 表示"用第几项
    // 域名"），不是地址本身。绅士漫画的 `domainSelection` 就是这样：它的 `'0'`
    // 意为"使用下方 domain0 的自定义域名"，真正地址在 `domain0.default`。
    // 不跳过它，猜出来的就是 `0`。
    if (entry.value['type'] == 'select') continue;
    final defaultValue = entry.value['default'];
    if (defaultValue is! String) continue;
    final host = normalizeCookieHost(defaultValue);
    if (host == null || host.isEmpty) continue;
    final looksLikeAddress =
        RegExp(r'domain|host|site|server|url|base', caseSensitive: false)
            .hasMatch(entry.key);
    (looksLikeAddress ? preferred : others).add(host);
  }
  if (preferred.isNotEmpty) {
    return CookieDomainGuess(preferred.first, CookieDomainSource.settingDefault);
  }
  if (others.isNotEmpty) {
    return CookieDomainGuess(others.first, CookieDomainSource.settingDefault);
  }
  return CookieDomainGuess.none;
}

/// ④ 静态扫源文件文本里的字面量地址；没有干净候选返回 null。
///
/// ## 为什么按「模式分档」而不是直接找第一个 http 地址
///
/// 源文件里第一个出现的绝对地址往往是**源的更新地址**（`url = "https://cdn.jsdelivr
/// .net/..."`），它指向代码托管，不是站点。按「像不像可浏览的站点根」分档：
/// 注册页字面量 → `baseUrl` 字面量 → 登录页地址 → 通用 `url` 字段。每一档里
/// 第一个**通过噪声过滤**的候选就用；全部被排除就返回 null。
///
/// ## 噪声过滤（为什么必须有）
///
/// 真机实测的两个错例：
/// - `jm.js` 里 `let url = "https://rup4a04-c02.tos-cn-hongkong.bytepluses.com/..."`
///   是**域名列表的下载地址**（对象存储上的 txt），旧实现把它当成站点，用户看到
///   一个根本打不开登录页的域名；
/// - `zaimanhua.js` 里 `url = "https://git.nyne.dev/.../zaimanhua.js"` 是**源仓库**，
///   旧实现扫出 `git.nyne.dev`。
/// 这类地址还有 CDN、图片站、API 端点。全部由 [isNonSiteHost] 排除。
///
/// ⚠️ 不要在这里「再猜主域」（把 `account-api.zaimanhua.com` 剥成
/// `zaimanhua.com`）：剥错会返回一个打不开的地址，比返回空更难排查——用户会以为
/// 是功能坏了，还要手删。宁可返回空让用户填。
String? scanHostFromSourceText(String text) {
  if (text.isEmpty) return null;
  for (final pattern in _sitePatterns) {
    for (final match in RegExp(pattern).allMatches(text)) {
      final url = match.group(1);
      if (url == null || url.isEmpty) continue;
      // 源仓库里的文件地址（`.../raw/branch/main/x.js`）：路径本身就是证据，
      // 不用等 host 判定（自建代码仓不一定叫 `git.xxx`）。
      if (_looksLikeSourceFileUrl(url)) continue;
      final host = normalizeCookieHost(url);
      if (host == null || host.isEmpty) continue;
      if (isNonSiteHost(host)) continue;
      return host;
    }
  }
  return null;
}

/// 静态扫描的正向模式，**按可靠性降序**。
///
/// 每条都必须有 `group(1)` = 完整 URL（后续统一 [normalizeCookieHost]）。
const List<String> _sitePatterns = <String>[
  // ① 源自己写的注册页字面量：最像「给用户点开的页面」。
  r'''register_?[Ww]ebsite\s*[:=]\s*["'`](https?://[^"'`\s]+)''',
  // ② 站点根的字面量赋值（`baseUrl` / `serverUrl` / `siteUrl`）。
  r'''(?:baseUrl|base_url|serverUrl|server_url|siteUrl|site_url)\s*[:=]\s*["'`](https?://[^"'`\s]+)''',
  // ③ 登录页地址：路径里带 `/login` 的绝对地址。API 登录端点也会在这里出现，
  //    但它的 host 是 API 子域，交给 [isNonSiteHost] 排除。
  r'''["'`](https?://[^"'`\s]*/login[^"'`\s]*)["'`]''',
  // ④ 通用 `url` 字段：最杂（源更新地址 / 图片站 / 下载地址都可能是它）。
  r'''\burl\s*[:=]\s*["'`](https?://[^"'`\s]+)''',
];

/// 源仓库文件地址常见的路径标记（`.../raw/branch/main/x.js` 之类）。
const List<String> _sourceFileUrlMarkers = <String>[
  '/raw/',
  '/blob/',
  '/branch/',
  '/tree/',
  '/-/raw/',
];

bool _looksLikeSourceFileUrl(String url) {
  final lower = url.toLowerCase();
  return _sourceFileUrlMarkers.any(lower.contains);
}

/// 代码托管 / CDN 的整域（含其子域，见 [isNonSiteHost]）。
///
/// 这些域只放源文件或其他项目产物，永远不是「用户要登录的站点」。
const Set<String> _codeHostingDomains = <String>{
  'cdn.jsdelivr.net',
  'raw.githubusercontent.com',
  'github.com',
  'gitee.com',
  'gitlab.com',
  'cdn.statically.io',
  'unpkg.com',
  'storage.googleapis.com',
};

/// 自建代码仓库的常见首标签（`git.nyne.dev` / `gitea.example.com`）。
const Set<String> _gitHostLabels = <String>{'git', 'gitlab', 'gitea', 'gogs'};

/// 首标签是这些值时，host 是 CDN / 静态资源 / 对象存储 / 图片站，不是可浏览站点。
///
/// 按「**完整标签**等于」判定，不做子串包含：`cross.example.com` 不该因为含
/// `oss` 被误杀。
const Set<String> _assetHostLabels = <String>{
  'cdn',
  'static',
  'assets',
  'asset',
  'storage',
  'oss',
  'cos',
  's3',
  'img',
  'image',
  'images',
  'pic',
  'pics',
  'file',
  'files',
  'media',
  'download',
  'downloads',
  'upload',
  'uploads',
  'res',
  'resource',
  'resources',
};

/// host 是不是「不可能是登录站点」的地址：代码托管 / 对象存储 / CDN / API 子域。
///
/// 命中即跳过该候选。宁可多排除（结果为空、让用户填）也不要放过一个错地址。
bool isNonSiteHost(String host) {
  if (host.isEmpty) return true;
  for (final blocked in _codeHostingDomains) {
    if (host == blocked || host.endsWith('.$blocked')) return true;
  }
  final labels = host.split('.');
  if (labels.isEmpty) return true;
  // 自建代码仓库：`git.nyne.dev` 这类（实测 zaimanhua 的源仓库就扫出它）。
  if (_gitHostLabels.contains(labels.first)) return true;
  for (final label in labels) {
    // 对象存储服务商与桶名：
    // - `bytepluses.com` 是火山引擎对象存储的域名（jm 的域名列表 txt 就放在上面）；
    // - `tos-` 前缀是 TOS 的桶名（`rup4a04-c02.tos-cn-hongkong...`）；
    // - `oss-` / `cos-` / `s3-` 是阿里云 / 腾讯云 / AWS 的桶名写法。
    if (label.contains('bytepluses')) return true;
    if (label.startsWith('tos-')) return true;
    if (label.startsWith('oss-') ||
        label.startsWith('cos-') ||
        label.startsWith('s3-')) {
      return true;
    }
  }
  final first = labels.first;
  if (_assetHostLabels.contains(first)) return true;
  if (first.startsWith('cdn-') || first.endsWith('-cdn')) return true;
  // API 子域：`api.x.com` / `account-api.x.com` / `v4api.x.com` / `picaapi.x.com`。
  // 这些是给程序调的端点，浏览器打开只会 404 或返回 JSON。**不剥前缀**去猜主域。
  if (_looksLikeApiLabel(first)) return true;
  return false;
}

bool _looksLikeApiLabel(String label) =>
    label == 'api' ||
    label.startsWith('api-') ||
    label.endsWith('-api') ||
    (label.length > 3 && label.endsWith('api'));

/// 同步可用的三级推断：① 注册页 → ② 已建好的运行时的 `baseUrl` → ③ 设置默认值。
///
/// 登录页拿它做输入框首帧初值，避免「先空着转圈」；② 只读**已经存在**的运行时，
/// 绝不为一个默认值新建引擎。磁盘扫描（④）是异步的，见 [resolveCookieDomain]。
CookieDomainGuess guessCookieDomainSync(
  String jsKey, {
  String? registerWebsite,
}) =>
    _guessBeforeSourceScan(jsKey, registerWebsite: registerWebsite);

/// 完整四级推断（异步只为了最后一级「读源文件」）。
///
/// 前三级与 [guessCookieDomainSync] 完全同一份实现，所以「同步初值 + 异步补值」
/// 不会出现两套顺序。
///
/// [baseUrlReader] 只为测试注入：正常路径走 [readJsSourceBaseUrl]（真引擎读取）。
///
/// ⚠️ **本函数永远不建引擎**：它服务的是「提示值」，可能被登录页首帧、粘贴 Cookie
/// 的默认域名等被动路径调用。需要「为了这一次网页登录现建引擎」时用
/// [resolveCookieDomainForWebviewLogin]（只有用户主动点「网页登录」才走那条）。
Future<CookieDomainGuess> resolveCookieDomain(
  String jsKey, {
  String? registerWebsite,
  String? Function(JsSourceRuntime runtime)? baseUrlReader,
}) async {
  final beforeScan = _guessBeforeSourceScan(
    jsKey,
    registerWebsite: registerWebsite,
    baseUrlReader: baseUrlReader,
  );
  if (beforeScan.isNotEmpty) return beforeScan;
  final store = JsSources.store;
  if (store == null) return CookieDomainGuess.none;
  try {
    final text = await store.readSource(jsKey);
    if (text == null) return CookieDomainGuess.none;
    final host = scanHostFromSourceText(text);
    if (host == null || host.isEmpty) return CookieDomainGuess.none;
    return CookieDomainGuess(host, CookieDomainSource.sourceTextScan);
  } catch (error) {
    Log.warning('JS源', '$jsKey 读取源文件推断默认站点失败：$error');
    return CookieDomainGuess.none;
  }
}

/// 「网页登录」地址确认框专用：四级推断都没结论时，**现建一次引擎**再读源自己算的
/// `baseUrl`（②级）。
///
/// ## 为什么允许在这里建引擎（而 [resolveCookieDomain] 不允许）
///
/// 网页登录是**用户主动点出来的**，而且点它的目的就是「在这个源上打开站点登录」：
/// 这个源的引擎早晚要建（登录后的搜索 / 详情 / 阅读都要用），此刻对话框已经打开、
/// 有「正在从源声明推断默认地址…」的转圈，多等一次建引擎用户看得见，也随时可以
/// 手填地址（建失败就退回手填，不阻断）。
///
/// 相比之下 [resolveCookieDomain] 可能被被动路径调用（登录页首帧、粘贴 Cookie 的
/// 默认域名），为一个提示值建引擎太重（要读源文件 + 执行 `init()`）。
///
/// ## 为什么这能修好「包子漫画的地址是空」
///
/// `baozi.js` 的 `registerWebsite` 是 getter（`${this.baseUrl}/user/signup`）：安装期
/// 读它时若 `baseUrl` 依赖的设置还没就绪，索引里就没有注册页；而登录页首次打开时
/// 该源的运行时也还没建，② 级被跳过——四级全空，地址框空白。建好引擎后 `baseUrl`
/// 就能读出来，这一格随之填上。
///
/// [acquireRuntime] / [baseUrlReader] 只为测试注入：正常路径走
/// `acquireJsRuntime`（含归因、失败不抛）与 [readJsSourceBaseUrl]。
Future<CookieDomainGuess> resolveCookieDomainForWebviewLogin(
  String jsKey, {
  String? registerWebsite,
  Future<JsSourceRuntime?> Function(String jsKey)? acquireRuntime,
  String? Function(JsSourceRuntime runtime)? baseUrlReader,
}) async {
  final guess = await resolveCookieDomain(
    jsKey,
    registerWebsite: registerWebsite,
    // 测试注入的读法对「运行时已存在」的那一级同样生效，两处不能各用一套。
    baseUrlReader: baseUrlReader,
  );
  if (guess.isNotEmpty) return guess;
  final JsSourceRuntime? runtime;
  try {
    runtime = await (acquireRuntime ?? _acquireRuntimeForInference)(jsKey);
  } catch (error) {
    // 推断失败不该挡住用户：对话框留空、用户手填即可。
    Log.warning('JS源', '$jsKey 为网页登录推断地址时建引擎失败：$error');
    return CookieDomainGuess.none;
  }
  if (runtime == null) return CookieDomainGuess.none;
  final host = (baseUrlReader ?? readJsSourceBaseUrl)(runtime);
  if (host == null || host.isEmpty) return CookieDomainGuess.none;
  return CookieDomainGuess(host, CookieDomainSource.baseUrl);
}

/// [resolveCookieDomainForWebviewLogin] 的默认取运行时：只认「真的建好了」。
///
/// 失败原因（没装 / 源文件缺失 / 建不起来）对默认地址没有可操作价值——用户能做的
/// 就是手填地址，所以这里只记一条日志（归因文案留给登录页的能力探测去说）。
Future<JsSourceRuntime?> _acquireRuntimeForInference(String jsKey) async {
  final outcome = await acquireJsRuntime(jsKey);
  if (outcome is JsRuntimeReady) return outcome.runtime;
  Log.warning('JS源', '$jsKey 为网页登录推断地址时取不到运行时：$outcome');
  return null;
}

/// ①②③ 的共用实现（不碰磁盘）。
CookieDomainGuess _guessBeforeSourceScan(
  String jsKey, {
  String? registerWebsite,
  String? Function(JsSourceRuntime runtime)? baseUrlReader,
}) {
  final fromRegister = guessCookieDomainFromRegisterWebsite(registerWebsite);
  if (fromRegister.isNotEmpty) return fromRegister;
  final runtime = JsSources.runtimes[jsKey];
  if (runtime != null) {
    final host = (baseUrlReader ?? readJsSourceBaseUrl)(runtime);
    if (host != null && host.isNotEmpty) {
      return CookieDomainGuess(host, CookieDomainSource.baseUrl);
    }
  }
  return guessCookieDomainFromSettings(jsKey);
}
