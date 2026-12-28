// venera `account.loginWithCookies` 的宿主实现：按源声明的 `fields` 收集 Cookie 值，
// 交给源自己的 `validate(values)` 判定。
//
// ## 表单 UI 为什么不在本文件里（2026-12-11 收敛）
//
// 本文件原本还带一个 `CookieLoginDialog` 弹窗：自定源的登录流程是「设置页 →
// 登录方式选择页 → 粘贴 Cookie 弹窗」。用户反馈「多一级界面」后，整条链路收成了
// 一页（对齐 venera `_LoginPage` 与内置源）：Cookie 字段直接画在
// `pages/accounts/login_page.dart` 的登录表单里，与账密框 / 「通过网页登录」同页。
// 那个弹窗没有调用者了，留着就是会腐坏的死代码，所以删掉；**协议这一半**（下面三个
// 函数 + [submitCookieLogin]）原样保留，登录页提交 Cookie 走的就是它们。
//
// ## 为什么「写 Cookie」这件事不归宿主做
//
// venera 的约定是「宿主把 values 按 `fields` 顺序写进 Cookie，再调 `validate`」。
// 但真实源并不这么用：`ehentai.js` 的 `validate` 自己构造 `Cookie` 对象、自己指定
// 域（同一组值写 `.e-hentai.org` 与 `.exhentai.org` 两份），先 `deleteCookies` 再
// `setCookies` 把旧值刷掉，然后发一次请求验证登录态。宿主若抢先把值写进某个域，
// 只会留下一份源**没有要求**的 Cookie；而「该写哪个域」这件事情根本没有可读的
// 声明——`JsAccountCapability` 里没有 domain 字段，实现期也不能靠读源码猜（注入
// 的源文件是任意第三方代码，猜错了就是给错误域名塞凭据）。
//
// 所以宿主做的是**源真正需要的那一半**：把用户输入按字段名整理成 `values` 交出去，
// Cookie 写到哪、怎么验证、要不要跨域复制，全部由源自己的 `validate` 决定。这样
// 宿主的代码里没有一处「猜域名」。
//
// ## 唯一的例外：源没有声明 Cookie 登录时的「自由粘贴」（2026-12-11 追加）
//
// 上面那条「不替源写 Cookie」只适用于**源声明了 `loginWithCookies`** 的情形——
// 那时源自己会写、会校验。但有些站点的登录流程带滑动验证码（`wnacg`），源的
// `account.login` 永远失败，源又没有声明 `loginWithCookies`，用户就没有任何登录
// 入口。此时宿主提供一条兜底：让用户贴一整段浏览器 Cookie、自己确认域名，宿主
// 直接写进该源的 jar（见本文件后半的 [submitFreeCookieLogin]）。这条路径不碰源的
// 任何声明、不猜域名（域名由用户确认，默认值只从源设置默认值里取），也不会与源
// 自己的 Cookie 逻辑冲突。
//
// ## 判定成功的口径
//
// - `validate` 返回 `true` → 登录成功；宿主镜像本地登录态：
//   `data['token'] = 'logged_in'`，账号名留空（Cookie 登录没有名字可写）。
// - `false` / 抛错 / 源没有 `isLogged` 能力 → 失败，给可读原因。
//
// ⚠️ 额外调一次源的 `isLogged()`：`validate` 返回值是终判。但一部分源的 `validate`
// 返回 false 只是因为「值不对」，另一部分（如 ehentai）是真的把 Cookie 写进 jar 后
// 发请求确认——后者即便返回值语义有偏差，源自己的登录态也已经为真了。所以：

import 'dart:async';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/cookie_domain_inference.dart';
import 'package:picakeep/comic_source/js_source/cookie_login_probe.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/host/host_cookie.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/log.dart';

// 域名规范化与「默认站点」推断的实现已下沉到
// `js_source/cookie_domain_inference.dart`：网页登录与粘贴 Cookie 两条入口要用
// 同一套四级推断（注册页 → baseUrl → 设置默认值 → 静态扫描），只该有一份实现。
// 这里只重新导出 `normalizeCookieHost`——粘贴 Cookie 的提交路径与本文件的既有测试
// 需要它；推断结果类型（CookieDomainGuess / CookieDomainSource）由调用方直接从
// 新文件 import，不从本文件绕一层。
export 'package:picakeep/comic_source/js_source/cookie_domain_inference.dart'
    show normalizeCookieHost;
export 'package:picakeep/comic_source/js_source/cookie_login_probe.dart'
    show CookieProbeResponse, FreeCookieProbe;

/// 一次 Cookie 登录提交的结果。用类而不是 `bool`：失败原因要原样带回界面。
class CookieLoginResult {
  const CookieLoginResult._({required this.ok, required this.message});

  const CookieLoginResult.success() : this._(ok: true, message: '');

  const CookieLoginResult.failure(String message)
      : this._(ok: false, message: message);

  final bool ok;
  final String message;
}

/// `validate` 单次调用的等待上限。
///
/// 为什么要设上限：`validate` 的真实实现里常有 `Network.get`（ehentai 就是发一次
/// 论坛首页请求确认登录态）；断网或站点挂掉时它可能很久不返回，登录页会一直停在
/// 「登录中」。30 秒与设置回调（`kSettingCallbackTimeout`）取同一个量级：宿主
/// 预算是 60 秒 / 20000 次调用，取一半保证**先由这里超时**、能给出可读原因。
///
/// ⚠️ 它是放弃等待，不是强杀：JS 跑在 UI isolate，Dart 侧没有中断手段。
const Duration kCookieLoginTimeout = Duration(seconds: 30);

/// 把用户填的值按 `fields` 顺序排成 `validate(values)` 的入参。
///
/// 为什么必须按声明顺序：`ehentai.js` 的 validate 是**按位置取**的
/// （`values[0]` 是 `ipb_member_id`、`values[1]` 是 `ipb_pass_hash`），它在开头先判
/// `values.length !== 4`。顺序错了不会报错，只会得到「登录失败」。
List<String> cookieLoginValues(
  List<String> fields,
  Map<String, String> values,
) =>
    [for (final field in fields) (values[field] ?? '').trim()];

/// 提交前的本地校验：`ehentai` 这类源要求前两个字段非空，这里提前拦住，
/// 不必等一次 30 秒的网络往返才告诉用户「必填项没填」。
///
/// 只判「有没有填」，不判格式：格式由源的 `validate` 说了算，宿主猜不出
/// （`ipb_pass_hash` 是 MD5 十六进制、`igneous` 是任意串，各源不同）。
String? validateCookieLoginInput(
  List<String> fields,
  Map<String, String> values,
) {
  if (fields.isEmpty) return '该源没有声明需要填写的 Cookie 字段';
  if (values[fields.first]?.trim().isEmpty ?? true) {
    return '请填写 ${fields.first}';
  }
  if (fields.length > 1 && (values[fields[1]]?.trim().isEmpty ?? true)) {
    return '请填写 ${fields[1]}';
  }
  return null;
}

/// 真正提交：调源的 `account.loginWithCookies.validate(values)`，成功则镜像登录态。
///
/// 抽成顶层函数（而不是留在某个 State 里）是为了能在**不起 Widget 树**的情况下
/// 测到「拿到了什么参数、按什么顺序、成功了写没写 token」——`flutter_qjs` 的原生库
/// 在测试环境不可用，这里只能靠注入的 [runtimeResolver] 替身验协议细节。
///
/// [runtimeResolver] 只为测试暴露：[submitCookieLogin] 正常走
/// `JsSources.runtimeFor`。
Future<CookieLoginResult> submitCookieLogin(
  ComicSource source,
  String jsKey,
  List<String> fields,
  Map<String, String> values, {
  Future<JsSourceRuntime?> Function(String jsKey)? runtimeResolver,
}) async {
  final ordered = cookieLoginValues(fields, values);
  final JsSourceRuntime? runtime;

  /// 拿不到引擎时的「病因 + 出路」（中文整句），失败信息直接用它。
  String? unavailableDetail;
  try {
    if (runtimeResolver != null) {
      // 测试替身：只验协议，拿不到时给中性原因（不冒充某个真实病因）。
      runtime = await runtimeResolver(jsKey);
      if (runtime == null) {
        unavailableDetail = '本次取不到源运行时（测试替身返回空）；请重新安装该源后再试';
      }
    } else {
      // 统一归因：过去只拿到 null，于是不论「没装」「引擎跑不了这个源」还是
      // 「这次没建起来」，都只说一句「还没装载完成，请稍后重试」——前两种
      // 重试一万次也不会变，用户被卡在登录上（这正是"是不是没登录的问题"的由来）。
      final outcome = await acquireJsRuntime(jsKey);
      runtime = outcome.runtimeOrNull;
      if (runtime == null) unavailableDetail = jsRuntimeFailureMessage(outcome);
    }
  } catch (error) {
    Log.warning('JS源', '$jsKey 建引擎失败，无法提交 Cookie：$error');
    return CookieLoginResult.failure('源「${source.name}」的引擎启动失败：$error');
  }
  if (runtime == null) {
    return CookieLoginResult.failure('源「${source.name}」的引擎没能启动，本次无法提交 Cookie：'
        '${unavailableDetail ?? '请重新安装该源或更新应用后再试'}');
  }
  final host = runtime.host;
  const path = 'account.loginWithCookies.validate';
  if (!host.hasPath('__jsSource', path)) {
    return CookieLoginResult.failure(
        '源「${source.name}」没有声明 Cookie 校验函数（loginWithCookies.validate），'
        '无法确认登录是否成功');
  }
  // 这是一次用户操作：不重置预算会沿用上一次搜索累计的调用数与计时，
  // 源里的 validate 往往带一次网络请求，很容易被误判「宿主调用超预算」。
  runtime.beginOperation();

  bool? accepted;
  try {
    final raw = host.callPath('__jsSource', path, [ordered]);
    final result = raw is Future ? await raw.timeout(kCookieLoginTimeout) : raw;
    accepted = result == true;
  } on TimeoutException {
    Log.warning(
        'JS源', '$jsKey 的 Cookie 校验超过 ${kCookieLoginTimeout.inSeconds} 秒未返回');
    return CookieLoginResult.failure(
        '校验 Cookie 超时（${kCookieLoginTimeout.inSeconds} 秒）：源可能在等待网络');
  } on JsSourceError catch (error) {
    Log.warning('JS源', '$jsKey 的 Cookie 校验抛错：${error.message}');
    return CookieLoginResult.failure('校验 Cookie 时源报错：${error.message}');
  } catch (error) {
    Log.warning('JS源', '$jsKey 的 Cookie 校验抛错：$error');
    return CookieLoginResult.failure('校验 Cookie 时源报错：$error');
  }
  if (!accepted) {
    // 值不对是最常见的原因，但源的 validate 可以因为任何理由返回 false
    // （Cookie 过期、站点要求登录、网络抖动）。不把原因说成一个具体结论。
    return const CookieLoginResult.failure(
        'Cookie 未通过该源的校验：请确认复制的是完整值，且这些 Cookie 仍然有效');
  }

  // 镜像本地登录态。为什么必须镜像：`ComicSource.isLoggedIn` 只读 `data['token']`
  // （源自己的登录态在 `js_sources/<key>.data` 里），不写这一项，登录成功后
  // 「立即尝试签到」、收藏等按账号身份判断的入口会继续当成未登录。
  //
  // 账号名不写：Cookie 登录没有名字可用，写一个假名字（如源名）会让账号页把
  // 源名当用户名显示。`AccountConfig.infoItems` 取不到 `name` 时不产出行。
  try {
    source.data.remove('unverifiedCookies');
    source.data['token'] = jsKey == 'wnacg' ? 'verified_cookie' : 'logged_in';
    await source.saveData();
  } catch (error) {
    // 登录本身已经成功（源的 Cookie 已在 jar 里），只是本地镜像没写成。
    // 不把成功说成失败，但要让用户知道下一次打开可能仍显示未登录。
    Log.warning('JS源', '$jsKey 的本地登录态写入失败：$error');
    return const CookieLoginResult.success();
  }
  Log.info('JS源', '$jsKey 通过 Cookie 登录成功');
  return const CookieLoginResult.success();
}

// ─────────────────────────────────────────────────────────────────────────────
//  通用「粘贴 Cookie 登录」：源没有声明 `loginWithCookies` 时也能用
// ─────────────────────────────────────────────────────────────────────────────
//
// ## 为什么需要这一套
//
// 有些站点的登录流程带滑动验证码（`wnacg` 的 `/users-check_login.html` 就是），
// 源的 `account.login` 永远拿不到「登錄成功」，而源又没声明 `loginWithCookies`
// 或 `loginWithWebview`——用户在本 App 里没有任何可用的登录方式（venera 同样）。
//
// 但登录态最终就是一串 Cookie：用户可以在浏览器里正常登录后，把 Cookie 复制
// 过来直接写进该源的 CookieJar，之后源的所有请求都会带上它。这条路径不依赖源的
// 任何登录声明，所以做成**始终可用**的兜底入口。
//
// ## 域名：为什么必须让用户确认
//
// CookieJar 按 host 归档（见 `host_cookie.dart`），没有域名就无处可写。源声明的
// 账号能力里以前没有可读的域名字段，静态扫描源文件也不可靠：`url = "..."` 是
// **源更新地址**（wnacg 指向 jsdelivr CDN），`baseUrl` 多数是 getter 动态拼接。
// 现在默认值的推断集中在 `js_source/cookie_domain_inference.dart`，按可靠性降序：
//
// 1. 源声明的注册页（`account.registerWebsite`）：源作者写给用户点开的站点地址；
// 2. 执行源的 `baseUrl`：源自己算出来的站点根（只读已建好的运行时，不新建引擎）；
// 3. 源声明的设置默认值（wnacg 的 `domain0: 'wnacg.com'` 正好命中）；
// 4. 静态扫源文件里的字面量（最后兜底，过了噪声过滤，宁可空也不给错地址）。
//
// 无论哪一级给出值，它都**只是默认值**：是否打开 / 写成哪个 host 由用户在界面上
// 确认，提交时再校验一次合法性。
//
// 不做「写到一个通配域」：`cookie_jar` 按 host / domain 匹配，通配域不存在，
// 写进去等于没写，还会让用户以为登录成功了。

/// 浏览器 Cookie 字符串里**不是 Cookie** 的标准属性名（`document.cookie` 不会
/// 带它们，但用户常从 DevTools 的 `Set-Cookie` / 请求头整行复制）。
///
/// 命中就跳过：把它们当成 Cookie 写进 jar 只会给站点发一个叫 `Path` 的怪 cookie。
const Set<String> _cookieAttributeNames = <String>{
  'path',
  'domain',
  'expires',
  'max-age',
  'secure',
  'httponly',
  'samesite',
  'priority',
  'partitioned',
  'comment',
  'version',
};

/// 解析标准 Cookie 字符串（`name=value; name2=value2`）为键值对。
///
/// 支持的输入形态：
/// - `document.cookie` 的原样输出；
/// - DevTools 请求头里的整行 `Cookie: a=1; b=2`（去掉前缀）；
/// - `Set-Cookie` 风格（属性项被 [_cookieAttributeNames] 过滤）。
///
/// 值里含 `;` 的引号包裹形态按引号状态切分，不误拆；引号本身去掉——Dart 的
/// [Cookie] 不接受带引号的值，而站点实际需要的是引号里的内容。
///
/// 不认识的片段（没有 `=`、名字为空）直接跳过：宁可少写一条，也不要给站点发
/// 一条名字是整段随机文本的 cookie。
Map<String, String> parseCookieHeader(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return const <String, String>{};
  if (text.toLowerCase().startsWith('cookie:')) {
    text = text.substring('cookie:'.length).trim();
  }
  final out = <String, String>{};
  for (final segment in _splitCookieSegments(text)) {
    final part = segment.trim();
    if (part.isEmpty) continue;
    final equals = part.indexOf('=');
    if (equals <= 0) continue;
    final name = part.substring(0, equals).trim();
    var value = part.substring(equals + 1).trim();
    if (name.isEmpty) continue;
    if (_cookieAttributeNames.contains(name.toLowerCase())) continue;
    // 去掉成对的引号（RFC 6265 允许引号包裹的值）。
    if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    out[name] = value;
  }
  return out;
}

/// 按分号切分 Cookie 串，引号内的分号不切。
List<String> _splitCookieSegments(String text) {
  final out = <String>[];
  final buffer = StringBuffer();
  var inQuotes = false;
  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    if (ch == '\\' && inQuotes && i + 1 < text.length) {
      buffer
        ..write(ch)
        ..write(text[++i]);
      continue;
    }
    if (ch == '"') {
      inQuotes = !inQuotes;
      buffer.write(ch);
      continue;
    }
    if (ch == ';' && !inQuotes) {
      out.add(buffer.toString());
      buffer.clear();
      continue;
    }
    buffer.write(ch);
  }
  out.add(buffer.toString());
  return out;
}

/// 从源声明的设置默认值里猜站点域名（**仅作输入框默认值**，用户可改）。
///
/// 这是四级推断里的第 ③ 级。完整推断（注册页 → baseUrl → 设置默认值 → 静态扫描）
/// 见 `js_source/cookie_domain_inference.dart` 的 `resolveCookieDomain`：表单里两个
/// 入口（「网页登录」的地址确认框、「粘贴 Cookie」的站点域名）都走那一份，本函数
/// 只是它第 ③ 级的同步薄包装。
///
/// 保留同步入口的原因：粘贴 Cookie 的输入框在首帧就要有默认值，不能等异步磁盘扫描。
String guessSourceCookieDomain(String jsKey) =>
    guessCookieDomainFromSettings(jsKey).host;

/// 异步版默认域名：完整四级推断后取 host；四级都没结论时返回空串。
///
/// 与 [guessSourceCookieDomain] 的差别只有「多试了 ①注册页 / ②baseUrl / ④扫源文件」。
/// 返回值只是提示值，绝不直接当成 Cookie 的写入目标。
Future<String> guessSourceCookieDomainAsync(String jsKey) async =>
    (await resolveCookieDomain(jsKey)).host;

/// 「自由粘贴 Cookie」一次提交的结果。
class FreeCookieLoginResult {
  const FreeCookieLoginResult._({
    required this.ok,
    required this.message,
    this.count = 0,
    this.skipped = 0,
    this.verified = false,
  });

  const FreeCookieLoginResult.success({
    int count = 0,
    int skipped = 0,
    bool verified = false,
  }) : this._(
            ok: true,
            message: '',
            count: count,
            skipped: skipped,
            verified: verified);

  /// 站点是否确认了账号身份。保存成功仅表示本地写入完成。
  final bool verified;

  /// 网页和粘贴入口共用保存结果文案。
  String get confirmation {
    final skippedNote = skipped > 0 ? '，跳过 $skipped 条格式不合法的条目' : '';
    return verified
        ? '已确认登录，已保存 $count 条 Cookie$skippedNote'
        : '已保存 $count 条 Cookie，账号登录状态尚未验证$skippedNote';
  }

  const FreeCookieLoginResult.failure(String message)
      : this._(ok: false, message: message);

  final bool ok;
  final String message;

  /// 成功写入的 Cookie 条数。
  final int count;

  /// 因名字 / 值格式非法被系统拒绝的条数（不阻断其余条目）。
  final int skipped;
}

/// wnacg 官方域统一写入的父域。
///
/// ## 为什么不能写 host-only（2026-12-14 真机反馈「登录成功但暂无收藏夹」）
///
/// 站点登录页 / 登录后的「我的空间」都在 `www.wnacg.com`（输入裸域也会 302 到 www），
/// 用户实际是在 `www.wnacg.com` 下登录的。但源 `wnacg.js` 的 `baseUrl` 默认是裸域
/// `https://wnacg.com`（`domain0` 默认值就是 `wnacg.com`），`favorites.loadFolders`
/// 与 `loadComics` 都把请求发到裸域。cookie_jar 对没有 `domain` 的 Cookie 按
/// `origin.host` 归档成 host-only（只匹配 `www.wnacg.com`），于是裸域请求
/// `https://wnacg.com/users-addfav-id-210814.html` 不带 Cookie → 站点返回登录页 / 空
/// 页面（HTTP 200）→ 源解析不到 `<option>` → 空收藏夹 → 网络收藏页显示「暂无收藏夹」。
///
/// 写父域 `.wnacg.com` 后，裸域、`www`、`m` 三个官方域都会携带该 Cookie。非官方域
/// （用户自定义的镜像）**不**扩大作用域，仍按用户确认的 host 写 host-only。
const String _wnacgSharedCookieDomain = '.wnacg.com';

/// 清掉 wnacg 官方域上旧的 host-only Cookie。
///
/// 修复前登录过的用户，jar 里还留着 `www.wnacg.com`（或 `m` / 裸域）的 host-only
/// 副本。改成父域后，`loadForRequest(www.wnacg.com)` 会同时命中旧 host-only 与新父域
/// 两份同名 Cookie，请求头里出现重复项、服务端取哪份不确定。cookie_jar 4.0.9 没有
/// 「按名字删除」的接口，但 `delete(uri)`（默认 `withDomainSharedCookie: false`）正好
/// 只清该 host 的 host-only 条目、不碰父域 Cookie；三个官方域都清一遍，覆盖旧版可能
/// 登录过的任一域名。
Future<void> _clearLegacyHostOnlyCookies(CookieJar jar) async {
  for (final host in wnacgOfficialHosts) {
    await jar.delete(Uri(scheme: 'https', host: host));
  }
}

/// 两个兜底入口共用。先用独立临时容器检查本次提交，失败时保留原账号和 jar。
/// [probe] 只替换 HTTP 收发，[jarOverride] 用于离线验证写入边界。
Future<FreeCookieLoginResult> submitFreeCookieLogin(
  ComicSource source,
  String jsKey, {
  required String host,
  required String cookieText,
  CookieJar? jarOverride,
  FreeCookieProbe? probe,
  WnacgWebviewPage? webviewPage,
}) async {
  final normalizedHost = normalizeCookieHost(host);
  if (normalizedHost == null) {
    return const FreeCookieLoginResult.failure(
        '请填写站点域名（如 example.com）：Cookie 必须写到具体域名下才能生效');
  }
  final parsed = parseCookieHeader(cookieText);
  if (parsed.isEmpty) {
    return const FreeCookieLoginResult.failure(
        '没有解析出任何 Cookie。格式应为 name=value; name2=value2');
  }
  // 实际采集站点：网页登录取快照 origin（可能是 www / m），粘贴入口取用户确认的
  // host。父域判据看的是**实际采集站点**，而不是输入框里手填的字符串。
  final origin = webviewPage?.origin ?? Uri.parse('https://$normalizedHost/');
  // wnacg 官方域统一写父域（见 [_wnacgSharedCookieDomain]）：登录在 www、源请求裸域，
  // host-only 在裸域请求上会丢失。别的源、以及 wnacg 的非官方镜像保持 host-only。
  final sharedDomain =
      jsKey == 'wnacg' && wnacgOfficialHosts.contains(origin.host)
          ? _wnacgSharedCookieDomain
          : null;
  final cookies = <Cookie>[];
  final rejected = <String>[];
  for (final entry in parsed.entries) {
    try {
      final cookie = Cookie(entry.key, entry.value);
      if (sharedDomain != null) cookie.domain = sharedDomain;
      cookies.add(cookie);
    } catch (_) {
      // 名字不是合法 token，或值里有控制字符：单条丢弃，不影响其它条目。
      rejected.add(entry.key);
    }
  }
  if (cookies.isEmpty) {
    return FreeCookieLoginResult.failure(
        'Cookie 名称或值的格式不合法（被系统拒绝：${rejected.join('、')}）');
  }
  if (webviewPage != null &&
      (jsKey != 'wnacg' || webviewPage.origin.host != normalizedHost)) {
    return const FreeCookieLoginResult.failure(
        '登录页面和 Cookie 的站点地址不一致，请重新打开网页登录');
  }
  // 先验证再落盘：验证失败时不在 jar 里留半套凭据，用户重试也不会撞上旧数据。
  final probeError = await checkFreeCookies(jsKey, origin, cookies,
      probe: probe, webviewPage: webviewPage);
  if (probeError != null) {
    return FreeCookieLoginResult.failure(probeError);
  }
  final jar = jarOverride ?? cookieJarFor(jsKey);
  try {
    // Cookie 写到实际采集站点。无 path 的条目默认归档到「/」；wnacg 官方域写父域，
    // 其余仍为 host-only。
    await jar.saveFromResponse(origin, cookies);
    if (sharedDomain != null) {
      // 新父域 Cookie 已落盘后再清旧 host-only 副本，避免同名 Cookie 并存。
      // 清理失败不阻断登录：父域凭据已写入，残留的旧副本只会造成重复项。
      try {
        await _clearLegacyHostOnlyCookies(jar);
      } catch (error) {
        Log.warning(
            'JS源', '$jsKey 清理旧 host-only Cookie 失败：${error.runtimeType}');
      }
    }
    // 写后读回：确认 cookie_jar 真的按 host 归档了（domain / path 规则都参与匹配）。
    // 读不回来说明这个 jar 实现下写入没生效，不能当成成功。
    final loaded = await jar.loadForRequest(origin);
    if (!cookies.every((candidate) => loaded.any((item) =>
        item.name == candidate.name && item.value == candidate.value))) {
      return const FreeCookieLoginResult.failure(
          'Cookie 写入后读不回来（CookieJar 未生效），请重试');
    }
  } catch (error) {
    Log.warning(
        'JS源', '$jsKey 写入 Cookie 失败（$normalizedHost）：${error.runtimeType}');
    return const FreeCookieLoginResult.failure('写入 Cookie 失败，请检查存储后重试');
  }
  // wnacg 的旧版匿名标记没有身份证据，用独立标记区分本次验证结果。
  final verified = jsKey == 'wnacg';
  final previous = source.data['token'];
  final unverified = source.data.remove('unverifiedCookies');
  try {
    source.data['token'] = verified ? 'verified_cookie' : 'logged_in';
    await source.saveData();
  } catch (_) {
    if (unverified != null) source.data['unverifiedCookies'] = unverified;
    if (previous == null) {
      source.data.remove('token');
    } else {
      source.data['token'] = previous;
    }
    Log.warning('JS源', '$jsKey 的本地登录状态保存失败');
    return const FreeCookieLoginResult.failure('Cookie 已写入，但账号状态保存失败，请重试');
  }
  // 认证日志补上 Cookie 作用域：父域 / host-only 与采集站点是排查「登录成功却
  // 未带 Cookie」的第一现场。只打域名，**不打 Cookie 值**。
  final cookieScope = sharedDomain == null ? 'host-only' : '父域 $sharedDomain';
  Log.info(
      'JS源',
      '$jsKey 已写入 ${cookies.length} 条 Cookie，账号验证：$verified，'
      'Cookie 域：$cookieScope（采集站点 ${origin.host}）');
  return FreeCookieLoginResult.success(
      count: cookies.length, skipped: rejected.length, verified: verified);
}
