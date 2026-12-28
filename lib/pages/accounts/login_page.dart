// 登录页 —— 全应用**唯一**的登录表单页（内置源的账密表单 + 自定源的全部登录方式）。
//
// ## 为什么自定源也用它（2026-12-11 收敛，对齐 venera）
//
// 过去自定源（JS 源）的「登录」点进去是一个**方式选择页**
// （`js_source_login_page.dart`：一行「网页登录」、一行「粘贴 Cookie 登录」），
// 再点其中一行才进表单。于是同一个「登录」动作在两处形态不同：
// - venera：漫画源页 → `Log in` → **一页**（`_LoginPage`，账密 / Cookie / 网页链接
//   在同一页里按源声明组合渲染）；
// - 内置源（Picacg / JM）：漫画源页 → 直接进账密表单，**没有**选择页；
// - 我们过去：自定源多出中间那一层，用户也能明显看出「和内置源不一样」。
//
// 现在自定源的「登录」直接推开本页，当天能力（[AccountLoginCapability]）一次解析完，
// 由 [buildLoginFormPlan] 纯函数决定这一页画哪几个区块。
//
// ## 三种方式的组合规则（纯函数 [buildLoginFormPlan]，单测直接断言它）
//
// | 源声明 | 页面内容 |
// |---|---|
// | 只有 `account.login`（jm.js / picacg.js 等） | 账密框 + 「继续」+ **「网页登录」** |
// | 只有 `loginWithCookies`（Cookie 字段非空） | Cookie 框 + 「继续」+ **「网页登录」** |
// | 只有 `loginWithWebview`（nhentai.js） | 「通过网页登录」一行，没有表单 |
// | `login` + `webview`（ccc.js） | 账密框 + 「继续」+「通过网页登录」 |
// | `webview` + `loginWithCookies`（ehentai.js） | **只有 Cookie 框** +「继续」+「通过网页登录」 |
// | 什么都没声明 | 一句「该源没有提供登录方式」+「返回」（绝不画表单，也不给「粘贴 Cookie」，见 [LoginFormPlan.noLoginMethod]） |
// | 探测失败（`observed == false`） | **具体病因** + 可执行按钮（重试 / 重新安装此源）+「账号管理」入口（不按猜测画表单） |
//
// ## 「网页登录」是宿主侧兜底，不是源声明（2026-12-12）
//
// 用户要求：**所有没配置网页登录的源**都要能用「网页登录」——用 WebView 打开站点、
// 用户自己手动登录（含滑动验证码），宿主抓 Cookie 写进该源的 CookieJar。
// 判据的核心因此是「源没有声明 `loginWithWebview`」，**不看**它有没有
// `account.login`（见 [LoginFormPlan.showGenericWebviewLogin]）：
// - 只有账密的源（wnacg）站点带验证码，源的 `login` 永远失败；
// - 只有 `loginWithCookies` 的源本来要用户去浏览器抠 Cookie，网页登录能自动抓。
// 已有 `loginWithWebview` 的源（ehentai / nhentai / ccc）不显示：它们源码里有站点
// 专属的登录页 URL 与 `checkStatus` 判定，再给一个通用入口会让用户面对两个网页入口。
// 另有两道前提：探测必须成功（`observed == true`，否则连「有没有配置网页登录」都
// 不知道），源必须真的声明了登录能力（`account = null` 的源不写假登录态）。
//
// ## 探测失败时显示什么（2026-12-11 第二轮）
//
// 上一轮把「引擎取不到」拆成了三态（`js_source/load_outcome.dart`），但登录页仍显示
// 静态的「暂时读不到该源的登录方式」——用户不知道是没装、是源坏了、还是网络问题。
// 现在 `AccountLoginCapability.unavailableReason`（归因层给的「病因 + 出路」整句）与
// `canRetry` 一起传进来：
//
// | 真实病因 | 显示 | 按钮 |
// |---|---|---|
// | 源未安装 / 源文件缺失 / 设置声明与安装记录不一致 | 对应那句病因+出路 | 重新安装此源 |
// | 语法超出当前 JS 引擎 | 「请更新应用，或换用其它源」 | 重新安装此源（病因句自己说明更新应用） |
// | 建造超时 / 临时异常 / 启动装载未完成 | 「稍后重试；若持续失败，可重新安装该源」 | 重试 |
// | 能力读不到但归因层也没给原因 | 兜底 [kUnknownLoginCapabilityNotice] | 无（老形态） |
//
// ⚠️ 关键不变量（与 venera 一致）：**Cookie 字段非空时绝不同时画账密框**。
// 这是 venera `_LoginPage` 里 `if (config.cookieFields == null)` 的那道闸；理由不是
// 审美——同一个源若两套凭据都能提交，用户会先试一套、失败再试另一套，而这个源
// 根本没有 `account.login`，账密框填了也只会得到「该源不支持账号密码登录」。
//
// ## 「误报不能账号密码登录」是怎么来的（已修）
//
// 旧链路：`account_page._openLogin` → `webviewLoginActionFor(capability)` 只看
// **capability 里的 webview URL**，不认「源真正的登录首选项」→ 对 ehentai 直接开
// 网页登录；同一个解析结果交给本页时只喂 `supportsPasswordLogin`（= `hasLogin` =
// false），于是本页掉进 `_buildWebviewOnlyNotice`，画出**一句说明**，绝不可能是
// 用户截图里那四个输入框。真正的「误报」出现在另一条路径上：旧选择页的
// 「账号密码登录」入口（`SourceLoginEntryKind.password`）——或在 `maybe()` 保守估计
// 下（老安装、索引里没有账号元信息，`hasLogin` 被保守置真）本页画出的账密表单——
// 提交时走到 `ComicSource._jsAccountConfig` 的 `login` 里，发现源没有
// `account.login` 只有 `loginWithWebview`，返回
// 「该源不支持账号密码登录，请改用网页登录」。修复方式不是改那句话（它说得是对的），
// 而是**不再给出这条错误入口**：账密框只在源真的声明了 `account.login` 时才画。
//
// ## 样式为什么是「居中 + maxWidth 400 + 24 号标题」
//
// 逐项对齐 venera `_LoginPage`：`Center` + `Container(padding: 16,
// constraints: maxWidth 400)` + `AutofillGroup` + `Column(minAxisSize: min)`，
// 输入框一律 `labelText` + `OutlineInputBorder`，Cookie 字段 `obscureText: true`
// （venera 就是这么做的——这几个值是凭据，不是可见的业务数据），提交按钮居中。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/cookie_domain_inference.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/pages/accounts/accounts_page.dart';
import 'package:picakeep/pages/online_comic/generic_webview_login_page.dart';
import 'package:picakeep/pages/settings/source_cookie_login_dialog.dart';
import 'package:picakeep/pages/settings/source_repository_page.dart';
import 'package:picakeep/tools/translations.dart';

import 'account_operation_scope.dart';

/// 「源确实没有任何登录方式」时的提示：这个源没有登录概念，不需要登录。
///
/// 比旧文案「不支持账号密码登录，也没有声明 Cookie 字段」更贴近事实：能力为空意味着
/// 源既没有 `account.login`、也没有网页登录 / Cookie 字段，用户在这一页做任何事都
/// 不会产生登录态。与 [kUnknownLoginCapabilityNotice] 区分：那是「读不到」，这是
/// 「明确没有」。
const String kNoLoginMethodNotice = '该源没有提供登录方式，不需要登录';

/// 探测失败（`observed == false`）时的**兜底**提示。
///
/// 为什么单独一条：`maybe()` 的保守估计会把 `hasLogin` 置真，照着它画账密表单正是
/// 「填完才被告知不支持」的来源。此时应当如实说「读不到」，而不是猜。
///
/// ⚠️ 现在这句话只是**兜底**：探测层通常会在 `AccountLoginCapability.unavailableReason`
/// 里带上具体病因（如「该源设置声明与安装记录不一致……请重新安装该源」），登录页优先
/// 显示那一句。保留本常量是为了两种情况仍有一句能读的话——探测层自己也没能归因，
/// 或调用方构造能力时没带原因（测试夹具、将来的其它源类型）。
const String kUnknownLoginCapabilityNotice = '暂时读不到该源的登录方式，请稍后重试，或到账号管理页查看';

/// 探测失败时，「重试」按钮的文字。
///
/// 只有 `canRetry == true`（暂态：引擎忙 / 初始化超时 / 启动装载未完成）才给这个。
const String kRetryLoginCapabilityLabel = '重试';

/// 探测失败且**重试无用**（确定性缺失）时的按钮文字。
///
/// 指向「重新安装该源」——源没装 / 源文件缺失 / 设置声明与安装记录不一致，这三类
/// 只有重装能修；语法超出引擎则重装也修不好，但那是「更新应用」的事，由
/// `unavailableReason` 那句文案自己说清楚（这里不另造一条出路）。
const String kReinstallSourceLabel = '重新安装此源';

/// 登录页「没有表单」时要给的那句说明。
enum LoginFormNotice {
  /// 源确实什么都没声明（`observed == true`）。
  noneDeclared,

  /// 能力读不到（`observed == false`）：不知道 ≠ 没有。
  unknown,
}

/// 登录表单要画的区块（纯数据）。
///
/// ## 为什么把它做成对象而不是三组 bool
///
/// 「哪几个区块一起出现」本身就是规则（见文件头的组合表），把它算成一个对象后，
/// 页面 `build` 只负责排版、测试只断言这个对象，两边不必各自复述一遍规则。
/// [capability] 为 null 时表示「还没解析出来」，此时画加载态而不是空表单——空表单
/// 会让用户以为这个源不能登录。
class LoginFormPlan {
  const LoginFormPlan._({
    required this.capability,
    required this.password,
    required this.cookieFields,
    required this.cookieEditable,
    required this.webviewUrl,
    required this.registerWebsite,
    required this.legacyAccounts,
    required this.notice,
    required this.noticeMessage,
    required this.capabilityFailure,
  });

  /// 还没拿到能力：画加载态。
  const LoginFormPlan.loading()
      : this._(
          capability: null,
          password: false,
          cookieFields: const <String>[],
          cookieEditable: false,
          webviewUrl: null,
          registerWebsite: null,
          legacyAccounts: false,
          notice: null,
          noticeMessage: null,
          capabilityFailure: false,
        );

  /// 本次用来决定渲染的能力；null = 还在解析。
  final AccountLoginCapability? capability;

  /// 画账密框。与 [cookieFields] 非空**互斥**（见文件头的不变量）。
  final bool password;

  /// 要画的 Cookie 字段名，顺序即源 `validate(values)` 的入参顺序。
  final List<String> cookieFields;

  /// Cookie 字段是否可编辑。源没声明 `validate` 时无从确认登录是否成功，字段禁用、
  /// 只把话说明白（与 venera 的 `enabled: config.validateCookies != null` 同一意思）。
  final bool cookieEditable;

  /// 「通过网页登录」的地址；null 表示不给这一行。
  final String? webviewUrl;

  /// 注册页地址；null 时不给「注册」。
  final String? registerWebsite;

  /// 给一条降级入口（能力读不到时去账号管理页）。
  final bool legacyAccounts;

  /// [legacyAccounts] 为 false 时，这里说明为什么没有表单可填。
  final LoginFormNotice? notice;

  /// [notice] == [LoginFormNotice.unknown] 时要显示的具体那句话；其它情况为 null。
  ///
  /// 优先是 `capability.unavailableReason`（归因层给的「病因 + 出路」整句），
  /// 为空时回退到 [kUnknownLoginCapabilityNotice]。**放在 plan 里算好**而不是让
  /// 页面自己判：这样「显示哪一句」和「给不给重试按钮」两件事在同一个纯函数里决定，
  /// 单测不必起 Widget 树就能锁住。
  final String? noticeMessage;

  /// 探测失败**并已归因**（`unavailableReason` 有值）。
  ///
  /// 页面据此画「重试 / 重新安装此源」按钮。为什么只要 `notice == unknown` 不够：
  /// 兜底文案说的是「稍后重试，或到账号管理页查看」——那句里没有任何按钮承诺；
  /// 而有病因时用户拿到的应该是一个**能立刻做**的动作，不是再翻一页。
  final bool capabilityFailure;

  /// 有没有任何可提交的表单（账密或 Cookie）。
  bool get hasForm => password || cookieFields.isNotEmpty;

  /// 这一页是不是还有任何可操作的入口（表单 / 网页登录 / 注册 / 降级）。
  bool get hasAnyAction =>
      hasForm ||
      webviewUrl != null ||
      registerWebsite != null ||
      legacyAccounts;

  /// 是否给「网页登录」入口（WebView 打开站点、用户手动登录、宿主抓 Cookie）。
  ///
  /// ## 判据（2026-12-12 用户修正）
  ///
  /// **源没有声明 `loginWithWebview.url`，且源确实声明了至少一种登录能力。**
  /// 不看它有没有 `account.login`：只有账密的源（wnacg / jm 等）站点可能带滑动
  /// 验证码，账密接口永远过不去；只有 `loginWithCookies` 的源也应当能自动抓
  /// Cookie，而不是让用户从浏览器手动拷贝。
  ///
  /// ## 必须排除的两种情况
  ///
  /// 1. **已有 `loginWithWebview`**（ehentai / nhentai / ccc）：源自己写了登录页
  ///    URL 与 `checkStatus` 判定，页面上已有「通过网页登录」，再给一个通用入口
  ///    等于让用户面对两个网页入口，而且通用入口没有源的 `onLoginSuccess` 收尾；
  /// 2. **源没有任何登录声明**（`account = null` / 空对象，如 `manga_dex.js`）：
  ///    通用入口技术上点得通（它不依赖源的声明），但给一个没有登录概念的源写
  ///    Cookie + 标 `token`，只会让账号页多出一个假的「已登录」状态。⚠️ 不能用
  ///    `source.account != null` 判断：JS 源的 [AccountConfig] 是**无条件挂上**的
  ///    （`refreshJsSourceRegistrations` 对每个 JS 源都调 `_jsAccountConfig`），
  ///    所以只能看解析出的能力是否为空（[AccountLoginCapability.isEmpty]）。
  ///
  /// 探测失败（`observed == false`）时也不给：那时连「有没有声明网页登录」都不
  /// 知道，页面上已经有「重试 / 重新安装此源」两个确定性动作，再给一个依赖未知
  /// 前提的入口只会互相矛盾。
  bool get showGenericWebviewLogin =>
      capability != null &&
      capability!.observed &&
      webviewUrl == null &&
      !capability!.isEmpty;

  /// 源**明确没有任何登录方式**（探测成功、能力为空）。
  ///
  /// ## 这一页该怎么处理它
  ///
  /// 什么都不给：没有表单、没有网页登录、也没有「粘贴 Cookie」兜底（后者是宿主
  /// 代写凭据，给一个没有登录概念的源写 Cookie + 标 `token` 只会造出假登录态，
  /// 与 [showGenericWebviewLogin] 排除第 2 条同一个理由）。页面只留一句
  /// [kNoLoginMethodNotice] + 「返回」按钮。
  ///
  /// ⚠️ **不自动 pop**：用户可能只是点错了入口，页面自己弹回去比停在说明上更
  /// 莫名其妙——他会以为"点了一下什么都没发生"。
  bool get noLoginMethod =>
      capability != null && capability!.observed && capability!.isEmpty;
}

/// 把「本次解析出的能力」换算成这一页要画的内容。
///
/// 纯函数：[capability] 为 null 时给加载态，`observed == false` 时给降级入口 +
/// **具体病因**（`unavailableReason` 有值时用它，否则退回 [kUnknownLoginCapabilityNotice]），
/// 其余按文件头的组合表展开。**不要**在这里读 `source` 或环境状态。
LoginFormPlan buildLoginFormPlan(AccountLoginCapability? capability) {
  if (capability == null) return const LoginFormPlan.loading();
  // 探测失败：`maybe()` 会把 supportsPasswordLogin 保守置真。照着它画账密表单正是
  // 「填完才被告知不支持」的来源，所以这里只给一句说明 + 账号管理入口。
  final observed = capability.observed;
  final cookieFields = observed ? capability.cookieFields : const <String>[];
  // ⚠️ 不变量：Cookie 字段非空 → 不画账密框（venera 的 `cookieFields == null` 闸）。
  final password =
      observed && capability.supportsPasswordLogin && cookieFields.isEmpty;
  final webviewUrl =
      observed && capability.hasWebview ? capability.webviewLoginUrl : null;
  final cookieEditable =
      cookieFields.isNotEmpty && capability.hasCookieValidate;
  final hasNativeRoute = password ||
      cookieFields.isNotEmpty ||
      cookieEditable ||
      webviewUrl != null;
  final registerWebsite = observed ? capability.registerWebsite : null;
  // 探测失败的**具体病因**：来自归因层（`jsRuntimeFailureMessage`），探测层原样
  // 装进 capability。为空时才回退到那句含糊的兜底文案——宁可说「读不到」，也不能
  // 编一个病因（编错会把人引向"重装"或"重试"里错的那条）。
  final unavailableReason = observed ? null : capability.unavailableReason;
  return LoginFormPlan._(
    capability: capability,
    password: password,
    cookieFields: cookieFields,
    cookieEditable: cookieEditable,
    webviewUrl: webviewUrl,
    registerWebsite: registerWebsite,
    // 能力读不到 + 源侧确实有 account：给降级入口（账号管理页会再解析一次）。
    // 源侧连 account 都没有时给入口只会白跑一趟，此时只说明。
    legacyAccounts: !observed,
    notice: observed
        ? (hasNativeRoute ? null : LoginFormNotice.noneDeclared)
        : LoginFormNotice.unknown,
    noticeMessage:
        observed ? null : (unavailableReason ?? kUnknownLoginCapabilityNotice),
    capabilityFailure: unavailableReason != null,
  );
}

/// 这一页要不要画「网页登录」按钮。
///
/// [LoginFormPlan.showGenericWebviewLogin] 只看源的声明；这里再补一个**宿主侧**
/// 前提：必须是 JS 源。抓到的 Cookie 要写进按 sourceKey 隔离的
/// `cookieJarFor(jsKey)`（`js_source/host/host_cookie.dart`），内置源（原生
/// Picacg / JM）没有这套 jar，也没有源引擎会去消费它——给它们画按钮只会把凭据
/// 写进一个没人读的地方，还标上「已登录」。内置源自己的账密表单本来就是可用的。
bool shouldShowGenericWebviewLogin(LoginFormPlan plan, String sourceKey) =>
    plan.showGenericWebviewLogin && jsKeyOfSourceKey(sourceKey) != null;

/// 登录页。
///
/// [source] 是**本次要登录的那一个源**。两种入口都推到本页：
/// 1. 内置源（Picacg / JM）与通用账密源：能力是静态字段，第一帧就画对；
/// 2. 自定源（JS 源）：首帧后异步解析能力（`ComicSource.accountCapabilityFor`，
///    只为这一个源、必要时建一次引擎），期间画加载态。
class LoginPage extends StatefulWidget {
  const LoginPage({
    super.key,
    required this.source,
    this.operations,
    this.loginCapability,
  });

  final ComicSource source;

  /// 账号容器提供的单源操作协调器。
  ///
  /// 非 null 时，真实登录提交会登记到它上面：同源在途操作期间禁止再次提交，
  /// 且子页返回不会释放在途操作。为 null（非账号入口）时页内自行控制。
  final AccountOperationController? operations;

  /// 上层已经解析出的能力（自定源那条路会先解析再推本页）。为 null 时本页自己
  /// 解析：[AccountConfig.resolveLoginCapabilitySync] 能给内置源立即作答，给不了
  /// （JS 源）才异步现探。
  ///
  /// 为什么要允许传进来：账号页 / 设置页在决定「点登录该做什么」时已经解析过一次，
  /// 再让本页解析一次会重复建引擎；更重要的是两边用同一份结果，才不会出现
  /// 「入口按 A 判断、表单按 B 渲染」。
  final AccountLoginCapability? loginCapability;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _accountController = TextEditingController();
  final _passwordController = TextEditingController();

  /// Cookie 字段的输入控制器，按源声明的字段名索引（顺序由字段表决定）。
  final Map<String, TextEditingController> _cookieControllers = {};

  /// 通用「粘贴 Cookie」的域名与 Cookie 输入控制器。
  ///
  /// 只在**源没有声明 Cookie 字段**时出现（见 [_buildFreeCookieSection]）：源声明了
  /// 字段时用源的正确字段表单，多给一个自由粘贴框会让用户把错误格式的 Cookie
  /// 写进去，反而更难排查。
  final _freeCookieDomainController = TextEditingController();
  final _freeCookieController = TextEditingController();

  /// 通用粘贴是否正在提交，提交期间与其它登录方式互斥。
  bool _freeCookieBusy = false;

  /// 通用粘贴的域名默认值来自四级推断的哪一级（决定要不要异步再补一次）。
  CookieDomainSource _freeCookieDomainSource = CookieDomainSource.none;

  /// 上一次由推断结果**自动填入**的域名文本。
  ///
  /// 用来区分「用户没动过、可以替换」与「用户已经改过、不要覆盖」：默认值填进去
  /// 之后输入框就非空了，只看 `isEmpty` 不够。
  String _freeCookieAutoDomain = '';

  /// 通用粘贴的就地错误（与主表单的 [_error] 分开：两套表单互不影响）。
  String? _freeCookieError;

  bool _loading = false;

  /// 能力探测进行中（含「重试」按钮触发的那一次）。
  ///
  /// 与 `_loading` 分开：那个是**提交**登录的门禁，这个是**解析**能力。
  /// 复用同一个标志会让「重试点一下」也禁用提交按钮，状态语义混在一起。
  bool _resolving = false;

  String? _error;
  final _ownOperations = AccountOperationController();

  /// 本页实际用来决定「渲染哪几个区块」的能力。
  ///
  /// 优先用上层传进来的 [LoginPage.loginCapability]；没传时先试同步解析（内置源），
  /// 同步解析不出（JS 源）才异步现探。非 null 后不再重复解析。
  AccountLoginCapability? _capability;

  @override
  void initState() {
    super.initState();
    _capability = widget.loginCapability ??
        widget.source.account?.resolveLoginCapabilitySync();
    _resetFreeCookieFields();
    if (_capability == null) _resolveCapability();
  }

  /// 解析登录方式；失败也不能卡在加载态——[AccountConfig.resolveLoginCapability]
  /// 内部已把探测失败转成保守估计，本身不会抛错。
  ///
  /// 加载态由 `_capability == null` 表达（`LoginFormPlan.loading()`），所以这里
  /// 不再另设一个「解析中」标志：那只会多出一个可能与能力对象不同步的状态位。
  /// 例外是 [_retryCapability]：它显式把能力置空再探，此时用 [_resolving] 只用于禁用按钮，
  /// 不进渲染分支。
  Future<void> _resolveCapability() async {
    final account = widget.source.account;
    if (account == null) return;
    // 记下发起解析时的源：解析要等一次（可能建引擎），期间用户已换源时结果必须丢弃。
    final probedSource = widget.source;
    final capability = await account.resolveLoginCapability();
    if (!mounted || !identical(widget.source, probedSource)) return;
    setState(() => _capability = capability);
    // 能力解析完成后，「粘贴 Cookie」的默认域名可能还空着（首帧时 registerWebsite
    // 与运行时都拿不到）：用网页登录那条更强的推断再补一次，避免用户看到一个空
    // 域名输入框（与「包子漫画的没有网址」同一类问题）。
    final jsKey = jsKeyOfSourceKey(widget.source.key);
    if (jsKey != null && _freeCookieDomainSource == CookieDomainSource.none) {
      unawaited(_fillFreeCookieDomain(jsKey, allowEngineBuild: true));
    }
  }

  /// 换源时必须重算：Flutter 会复用同类型 State（本页在测试与真实路由里都可能被
  /// 原地换 source），沿用上一份 capability 会把 A 源的注册入口 / 表单形态显示到
  /// B 源上，连 Cookie 输入框的控制器都会对不上字段名。
  @override
  void didUpdateWidget(covariant LoginPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.source, widget.source) &&
        identical(oldWidget.loginCapability, widget.loginCapability)) {
      return;
    }
    _disposeCookieControllers();
    _capability = widget.loginCapability ??
        widget.source.account?.resolveLoginCapabilitySync();
    _error = null;
    _resetFreeCookieFields();
    if (_capability == null) _resolveCapability();
  }

  AccountOperationController get _operations =>
      widget.operations ?? _ownOperations;

  @override
  void dispose() {
    _accountController.dispose();
    _passwordController.dispose();
    _disposeCookieControllers();
    _freeCookieDomainController.dispose();
    _freeCookieController.dispose();
    _ownOperations.dispose();
    super.dispose();
  }

  /// 重置「粘贴 Cookie」的两个输入与状态（初始化 / 换源时调用）。
  ///
  /// 域名默认值走四级推断（`js_source/cookie_domain_inference.dart`，与「网页登录」
  /// 的地址确认框同一份实现）：
  /// - 同步部分给 ①注册页 / ②已建好的运行时里的 baseUrl / ③设置默认值，首帧就有值；
  /// - ② 若因引擎没建好而跳过、④ 静态扫源文件要读盘，都交给
  ///   [_fillFreeCookieDomain] 异步补，**只在更可信时**替换。
  ///
  /// 结果只是**提示值**，用户可改——源没有声明域名，宿主不能替用户决定把凭据写到
  /// 哪个域。**不**覆盖用户已经输入的内容：本方法只在 init / 换源时跑。
  void _resetFreeCookieFields() {
    final jsKey = jsKeyOfSourceKey(widget.source.key);
    final guess = jsKey == null
        ? CookieDomainGuess.none
        : guessCookieDomainSync(jsKey,
            registerWebsite: _capability?.registerWebsite);
    _freeCookieDomainController.text = guess.host;
    _freeCookieAutoDomain = guess.host;
    _freeCookieDomainSource = guess.source;
    _freeCookieController.clear();
    _freeCookieError = null;
    _freeCookieBusy = false;
    // ①注册页已经是最可信的一级，没有更可信的级别可以再来覆盖它；其余情况异步
    // 再试 ②/④，异步补，不阻塞首帧。
    if (jsKey != null && guess.source != CookieDomainSource.registerWebsite) {
      unawaited(_fillFreeCookieDomain(jsKey));
    }
  }

  /// 异步补「粘贴 Cookie」的默认域名（四级推断的第 ②/④ 级）。
  ///
  /// 只在结果**更可信**时替换：同步已经拿到的注册页 / 设置默认值不能被更差的静态
  /// 扫描冲掉；用户已经改过的内容同样不覆盖。
  ///
  /// [allowEngineBuild] 只在**能力解析完成之后**传 true（见 [_resolveCapability]）：
  /// 那时该源的引擎可能已经因为老源能力探测建好了，② baseUrl 能直接读；仍为空时
  /// 才会现建一次（与网页登录地址确认框同一条判据——用户已经打开这个源的登录页，
  /// 引擎早晚要建，见 `cookie_domain_inference.dart`）。
  Future<void> _fillFreeCookieDomain(String jsKey,
      {bool allowEngineBuild = false}) async {
    try {
      final guess = allowEngineBuild
          ? await resolveCookieDomainForWebviewLogin(jsKey,
              registerWebsite: _capability?.registerWebsite)
          : await resolveCookieDomain(
              jsKey,
              registerWebsite: _capability?.registerWebsite,
            );
      if (!mounted || guess.isEmpty) return;
      if (!guess.source.isMoreReliableThan(_freeCookieDomainSource)) return;
      final current = _freeCookieDomainController.text.trim();
      if (current.isNotEmpty && current != _freeCookieAutoDomain) return;
      setState(() {
        _freeCookieDomainController.text = guess.host;
        _freeCookieAutoDomain = guess.host;
        _freeCookieDomainSource = guess.source;
      });
    } catch (error) {
      // 补不上默认值不影响用户手填，也不该把登录页打断。
      Log.warning('JS源', '$jsKey 异步补默认域名失败：$error');
    }
  }

  void _disposeCookieControllers() {
    for (final controller in _cookieControllers.values) {
      controller.dispose();
    }
    _cookieControllers.clear();
  }

  /// 取（必要时创建）某个 Cookie 字段的控制器。
  ///
  /// 为什么按字段名懒建：字段表来自异步解析的能力，`build` 里才第一次知道要哪些。
  TextEditingController _cookieController(String field) =>
      _cookieControllers.putIfAbsent(field, TextEditingController.new);

  /// 提交：按本次计划里**实际画出来的那个表单**选路径。
  ///
  /// 两条路径互斥（见 [buildLoginFormPlan]），所以这里不会出现「两个表单都想提交」。
  Future<void> _submit(LoginFormPlan plan) async {
    if (_loading || _operations.isBusy(widget.source.key)) return;
    if (plan.cookieFields.isNotEmpty) {
      await _submitCookies(plan);
    } else if (plan.password) {
      await _submitPassword();
    }
  }

  Future<void> _submitPassword() async {
    final route = ModalRoute.of(context);
    final account = _accountController.text.trim();
    // 密码原样提交，不做 trim。
    final password = _passwordController.text;
    if (account.isEmpty || password.isEmpty) {
      setState(() {
        _error = '请输入用户名和密码'.tl;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      // 门禁跟随真实提交和写盘，子页返回不会提前释放它。
      await _operations.execute<void>(widget.source.key, () async {
        final result = await widget.source.account!.login(account, password);
        if (result.error) throw StateError(result.errorMessageWithoutNull);
        if (result.dataOrNull != true) {
          throw StateError('登录未完成，请重试'.tl);
        }
      }, operation: 'login');
      if (mounted && route?.isCurrent == true) {
        Navigator.of(context).pop(true);
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error is StateError ? error.message : error.toString();
      });
    }
  }

  /// Cookie 提交：把用户填的值按声明顺序交给源自己的 `validate`。
  ///
  /// 提交本身不在 [AccountOperationController] 的死锁面上——Cookie 校验是一次网络
  /// 往返（`validate` 里常有请求），而门禁要覆盖整个往返。所以登记成一次真实操作，
  /// 期间同源的其它入口一律不可点。
  Future<void> _submitCookies(LoginFormPlan plan) async {
    final fields = plan.cookieFields;
    final values = <String, String>{
      for (final field in fields) field: _cookieController(field).text,
    };
    // 必填拦截放在提交前：`validate` 往往带一次网络请求，不该为「没填」等 30 秒。
    final inputError = validateCookieLoginInput(fields, values);
    if (inputError != null) {
      setState(() => _error = inputError);
      return;
    }
    final jsKey = jsKeyOfSourceKey(widget.source.key);
    if (jsKey == null) {
      setState(() => _error = '该源不是 JS 源，无法提交 Cookie');
      return;
    }
    final route = ModalRoute.of(context);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await _operations.execute<CookieLoginResult>(
        widget.source.key,
        () => submitCookieLogin(widget.source, jsKey, fields, values),
        operation: 'cookie-login',
      );
      if (!mounted) return;
      if (!result.ok) {
        setState(() {
          _loading = false;
          _error = result.message;
        });
        return;
      }
      if (route?.isCurrent == true) Navigator.of(context).pop(true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error is StateError ? error.message : error.toString();
      });
    }
  }

  /// 提交「粘贴 Cookie」：把一整段浏览器 Cookie 校验后写进该源的 CookieJar。
  ///
  /// ## 为什么这条入口不走 [submitCookieLogin]
  ///
  /// 那条协议是给**声明了 `loginWithCookies`** 的源用的：宿主把值交给源的
  /// `validate`，由源决定怎么写、怎么校验。这里恰恰是**源什么都没声明**的情形
  /// （`wnacg` 的登录有滑动验证码，源的 `login` 永远失败），只能由宿主直接写 jar。
  /// 域名由用户确认（默认值走四级推断，见 [guessCookieDomainSync] /
  /// [resolveCookieDomain]；域名字段本身只是提示值）。
  ///
  /// ## 成功后的动作
  ///
  /// 成功后通知账号页刷新，提示区分站点已确认和仅保存。
  Future<void> _submitFreeCookies() async {
    if (_freeCookieBusy) return;
    final jsKey = jsKeyOfSourceKey(widget.source.key);
    if (jsKey == null) return;
    final route = ModalRoute.of(context);
    setState(() {
      _freeCookieBusy = true;
      _freeCookieError = null;
    });
    try {
      final result = await _operations.execute(
        widget.source.key,
        () => submitFreeCookieLogin(
          widget.source,
          jsKey,
          host: _freeCookieDomainController.text,
          cookieText: _freeCookieController.text,
        ),
        operation: 'cookie-login',
      );
      if (!mounted) return;
      if (!result.ok) {
        setState(() {
          _freeCookieBusy = false;
          _freeCookieError = result.message;
        });
        return;
      }
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(result.confirmation),
        duration: const Duration(seconds: 3),
      ));
      if (route?.isCurrent == true) {
        Navigator.of(context).pop(true);
      } else if (mounted) {
        setState(() => _freeCookieBusy = false);
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _freeCookieBusy = false;
        _freeCookieError = '写入 Cookie 失败：$error';
      });
    }
  }

  /// 「通过网页登录」：交给源自己的网页登录链路（WebView + 源自带的 `checkStatus`）。  ///
  /// 为什么不在本页直接开网页：网页登录必须由 `openWebviewLogin`（JS 源，持有源的
  /// 引擎与登录后收尾）或 [AccountConfig.onLogin]（内置源自带登录页）来驱动；
  /// 本页只负责把这件事转交出去，登录成功后由那条链路写回登录态。
  Future<void> _openWebviewLogin(LoginFormPlan plan) async {
    final account = widget.source.account;
    if (account == null) return;
    final open = account.webviewLoginActionFor(plan.capability);
    if (open == null) {
      // 源声明了网页登录但没写 URL（只有 checkStatus 之类）：拿空地址开网页只会
      // 白屏，所以退回账号管理页，由那边给出同样的判断。
      await _openAccountsPage();
      return;
    }
    setState(() => _loading = true);
    try {
      await open(context);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openAccountsPage() async {
    await Navigator.push(context,
        MaterialPageRoute(builder: (_) => const AccountsPage()));
  }

  /// 「返回」：这一页对当前源没有可做的事时给用户的唯一动作。
  ///
  /// 用 `maybePop` 而不是 `pop`：本页也可能是导航栈底（测试夹具 / 将来的嵌入式
  /// 宿主），此时 `pop` 会抛。`maybePop` 在无处可退时什么都不做，比崩溃好。
  Widget _buildBackButton() => OutlinedButton.icon(
        onPressed: () => Navigator.of(context).maybePop(),
        icon: const Icon(Icons.arrow_back, size: 18),
        label: Text('返回'.tl),
      );

  /// 「网页登录」：源没有声明 `loginWithWebview` 时，宿主用 WebView 打开站点，
  /// 让用户手动完成登录（含滑动验证码这类宿主编排不了的步骤），再抓 Cookie 写进
  /// 该源的 CookieJar。
  ///
  /// ## 为什么地址要用户确认
  ///
  /// 源没声明登录页 URL，宿主只能推断。推断按可靠性降序四级（见
  /// `js_source/cookie_domain_inference.dart`）：①源声明的注册页（最准）→ ②执行源的
  /// baseUrl → ③源声明的设置默认值 → ④静态扫源文件。同步先给前三里能同步拿到的，
  /// 避免输入框先空一帧；④要读盘，异步补且只在更可信时替换。
  ///
  /// ## 四级全空时才允许**为这一次操作现建引擎**（2026-12-12）
  ///
  /// `baozi.js` 的 `registerWebsite` 是 getter（`${this.baseUrl}/user/signup`）：
  /// 安装期若 `baseUrl` 依赖的设置还没就绪，索引里就没有注册页；而登录页首次打开
  /// 时该源的运行时也还没建，② 又被跳过——四级全空，地址框空白。用户反馈的
  /// 「包子漫画的没有网址」就是这一格。点「网页登录」本来就是**要在这个源上打开
  /// 站点登录**，这个源的引擎早晚要建（登录后的搜索 / 详情 / 阅读都要用），所以
  /// 此处允许 `resolveCookieDomainForWebviewLogin` 现建一次再读 baseUrl：
  /// 对话框已经开着、有「正在从源声明推断默认地址…」的转圈，用户看得见，也随时
  /// 可以手填地址（建引擎失败就退回手填，不阻断）。
  ///
  /// 猜错会打开 404 页面、用户会以为功能坏了，所以推断值只做输入框**默认值**，
  /// 是否打开由用户确认（[GenericWebviewLoginUrlDialog]），输入框下方会说明这个
  /// 默认值来自哪一级。
  ///
  /// ## Cookie 的验证与落盘
  ///
  /// 抓取与确认在 [GenericWebviewLoginPage] 里；拿到 Cookie 串后走
  /// [submitFreeCookieLogin]，与「粘贴 Cookie 登录」共用提交前验证和保存流程。
  Future<void> _openGenericWebviewLogin() async {
    final jsKey = jsKeyOfSourceKey(widget.source.key);
    if (jsKey == null) return;
    final route = ModalRoute.of(context);
    // 注册页地址来自能力探测那次解析：登录页已经拿到 capability，不必为此再建引擎。
    final registerWebsite = _capability?.registerWebsite;
    final initial =
        guessCookieDomainSync(jsKey, registerWebsite: registerWebsite);
    final url = await showDialog<String>(
      context: context,
      builder: (_) => GenericWebviewLoginUrlDialog(
        sourceName: widget.source.name,
        initialGuess: initial,
        // ①（注册页）已经最准，没有再异步补的必要；其余情况可能被 ②baseUrl /
        // ④静态扫描改善（② 在四级全空时会现建一次引擎，见方法文档）。
        resolveDefault: initial.source == CookieDomainSource.registerWebsite
            ? null
            : () => resolveCookieDomainForWebviewLogin(jsKey,
                registerWebsite: registerWebsite),
      ),
    );
    if (!mounted || url == null) return;
    final uri = normalizeGenericWebviewLoginUrl(url);
    if (uri == null) return;
    final result = await Navigator.of(context).push<FreeCookieLoginResult>(
      MaterialPageRoute(
        builder: (_) => GenericWebviewLoginPage(
          url: uri,
          sourceName: widget.source.name,
          // 字段和名称仅作初筛。访客也可能持有 PHPSESSID，提交层还需验证。
          requiredCookieNames: _capability?.cookieFields ?? const <String>[],
          verifyWnacgPage: jsKey == 'wnacg',
          onConfirm: (cookieText, page) => _operations.execute(
            widget.source.key,
            () => submitFreeCookieLogin(
              widget.source,
              jsKey,
              host: page?.origin.host ?? uri.host,
              cookieText: cookieText,
              webviewPage: page,
            ),
            operation: 'cookie-login',
          ),
        ),
      ),
    );
    if (!mounted || result == null || !result.ok) return;
    // 与「粘贴 Cookie」同一套收尾：说明写了多少条，再关登录页让账号页刷新。
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
      content: Text(result.confirmation),
      duration: const Duration(seconds: 3),
    ));
    if (route?.isCurrent == true) {
      Navigator.of(context).pop(true);
    }
  }

  /// 「重试」：把能力探测重新跑一遍（暂态失败时这就够了）。
  ///
  /// ## 为什么重试**不是**简单地再 await 一次同一个 Future
  ///
  /// `accountCapabilityFor` 按「安装时间」缓存探测结果，而缓存命中优先于重新探测。
  /// 若只调 `resolveLoginCapability()`，拿到的还是缓存里那个失败结论——按钮点了
  /// 什么也没发生，用户会以为"重试没用"。
  ///
  /// 所以这里先丢掉两层缓存再探：
  /// 1. `ComicSource.forgetJsAccountCapabilityCache`：`ComicSource` 层的探测结果；
  /// 2. `JsSources.forgetInitFailure`：上一次失败留下的原始错误（只影响日志与归因，
  ///    不清会让本次重试的病因仍是上一次那个）；
  /// 3. 引擎层不用特殊处理：建造失败本来就不留可复用的运行时，下一次 `runtimeFor`
  ///    会真的重走「读文件 + 建引擎」。
  ///
  /// ⚠️ 不要在这里调 `JsSources.resetStoreForTesting`：那是测试接缝，会把已装载的
  /// 存储拆掉，重试反而变成「存储不可用」。
  ///
  /// 期间回到加载态（`_capability = null`）：让用户看见「在重试」，而不是盯着同一句
  /// 失败文案发呆——后者与"按钮坏了"在界面上无法区分。
  ///
  /// ⚠️ 不能改用 `widget.loginCapability`：那是上层（账号页）在**打开本页之前**
  /// 探的那一份，带着它的是同一句旧病因，重试会原地不动地"再探一次"。
  Future<void> _retryCapability() async {
    if (_resolving) return;
    final jsKey = jsKeyOfSourceKey(widget.source.key);
    if (jsKey != null) {
      ComicSource.forgetJsAccountCapabilityCache(jsKey);
      // 上一次失败留下的错误只用于诊断；不清掉的话本次重试若仍是「读不到」，
      // 归因会沿用旧错误，把病因说成上一次那个（见 `JsSources.forgetInitFailure`）。
      JsSources.forgetInitFailure(jsKey);
    }
    setState(() {
      _capability = null;
      _error = null;
      _resolving = true;
    });
    await _resolveCapability();
    if (mounted) setState(() => _resolving = false);
  }

  /// 「重新安装此源」：打开**装源入口**，让用户自己重装（不在登录页里静默重装）。
  ///
  /// ## 为什么不在本页直接调 `JsSources.install`
  ///
  /// 重装需要源文件（`SourceRepositoryPage` 从仓库拉、`JsSourcesPage` 从本地 `.js`
  /// 导入），登录页手里没有这个文件；而且"装谁的、什么版本"应当由用户在装源页里
  /// 看清楚——静默覆盖一个正在用的源是不可接受的副作用。
  ///
  /// 先开「装源」页而不是「已装源列表」：确定性缺失的出路是**装回/装新**，直接在
  /// 列表里找源名字多一步。
  Future<void> _openReinstallEntry() async {
    // 只对 JS 源自定量身：重装后回到本页要重新探测（缓存里可能还是旧的坏声明）。
    final jsKey = jsKeyOfSourceKey(widget.source.key);
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const SourceRepositoryPage()),
    );
    if (!mounted) return;
    if (jsKey != null) {
      ComicSource.forgetJsAccountCapabilityCache(jsKey);
      // 用户刚在装源页可能装了新版本：重算一次能力，页面的说明才会跟着更新。
      await _retryCapability();
    } else if (mounted) {
      setState(() {});
    }
  }

  Future<void> _openRegister() async {
    final url = buildLoginFormPlan(_capability).registerWebsite;
    final route = ModalRoute.of(context);
    if (url == null) return;
    var opened = false;
    try {
      opened = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      opened = false;
    }
    if (!mounted || opened || route?.isCurrent != true) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('无法打开注册页面：@url'.tlParams({'url': url}))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final plan = buildLoginFormPlan(_capability);
    return ListenableBuilder(
      listenable: _operations,
      builder: (context, child) {
        final busy = _loading || _operations.isBusy(widget.source.key);
        return Scaffold(
          // 与 venera 一致：标题栏不写字，标题由正文里那个 24 号的「登录」承担。
          // 这样页面只有一处标题，不会出现「登录」与「登录 xxx」两行字抢注意力。
          appBar: AppBar(title: const Text('')),
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: ConstrainedBox(
                // venera 的 `maxWidth: 400`：平板 / 横屏下输入框不会被拉成一整行宽。
                constraints: const BoxConstraints(maxWidth: 400),
                child: AutofillGroup(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: _buildForm(plan, busy),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// 正文：标题 + 本次计划里的区块。排版顺序与 venera `_LoginPage` 一致。
  List<Widget> _buildForm(LoginFormPlan plan, bool busy) {
    final colorScheme = Theme.of(context).colorScheme;
    if (plan.capability == null) {
      // 还没解析出来：只画标题 + 加载圈，不画空表单（空表单会让用户以为源不能登录）。
      return const [
        _LoginTitle(),
        SizedBox(height: 32),
        Center(child: CircularProgressIndicator()),
      ];
    }
    // 源**明确没有登录方式**：这一页没有任何可填 / 可做的事，只说明 + 返回。
    // 注册页仍然保留（如果源声明了）——那是它唯一还能给出的一条出路。
    if (plan.noLoginMethod && plan.registerWebsite == null) {
      return [
        const _LoginTitle(),
        const SizedBox(height: 32),
        const _LoginNotice(message: kNoLoginMethodNotice),
        const SizedBox(height: 24),
        Center(child: _buildBackButton()),
      ];
    }
    return [
      const _LoginTitle(),
      const SizedBox(height: 32),
      if (plan.password) ...[
        TextField(
          controller: _accountController,
          enabled: !busy,
          // 通用文本输入：JM 是用户名，Picacg 允许邮箱，不强制按邮箱键盘限制。
          keyboardType: TextInputType.text,
          textInputAction: TextInputAction.next,
          autofillHints: const [AutofillHints.username],
          decoration: InputDecoration(
            labelText: '用户名'.tl,
            prefixIcon: const Icon(Icons.alternate_email),
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _passwordController,
          enabled: !busy,
          obscureText: true,
          autofillHints: const [AutofillHints.password],
          onSubmitted: (_) => busy ? null : _submit(plan),
          decoration: InputDecoration(
            labelText: '密码'.tl,
            prefixIcon: const Icon(Icons.lock_outline),
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 16),
      ],
      // Cookie 字段：顺序即源 `validate(values)` 的入参顺序，不能重排。
      for (final field in plan.cookieFields) ...[
        TextField(
          controller: _cookieController(field),
          // 与 venera 同口径：源没有 `validate` 时字段禁用（提交了也确认不了成败）。
          enabled: !busy && plan.cookieEditable,
          // 这几个值是登录凭据（token / hash），不是可见的业务数据：与 venera 一样隐藏。
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: field,
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 16),
      ],
      if (plan.hasForm) ...[
        if (_error != null) ...[
          Text(_error!, style: TextStyle(color: colorScheme.error)),
          const SizedBox(height: 12),
        ],
        // 「继续」提交表单；右侧「网页登录」是宿主兜底入口（见
        // [LoginFormPlan.showGenericWebviewLogin]）。用 [Wrap] 而不是 Row：320dp +
        // 2 倍字号时两个按钮在窄屏上放不下一行，Wrap 会换行而不是溢出报错条纹；
        // 放得下时第二个按钮仍然就在「继续」右边。
        Center(
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 8,
            children: [
              FilledButton(
                onPressed: busy ? null : () => _submit(plan),
                child: busy
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text('继续'.tl),
              ),
              if (shouldShowGenericWebviewLogin(plan, widget.source.key))
                OutlinedButton(
                  onPressed: busy ? null : _openGenericWebviewLogin,
                  child: Text(kGenericWebviewLoginLabel.tl),
                ),
            ],
          ),
        ),
      ] else if (plan.notice != null) ...[
        _LoginNotice(
          message: plan.notice == LoginFormNotice.noneDeclared
              ? kNoLoginMethodNotice.tl
              // 具体病因优先（来自归因层），为空时才是那句兜底的「暂时读不到」。
              : (plan.noticeMessage ?? kUnknownLoginCapabilityNotice).tl,
        ),
        // 没有任何可做的事（没有表单、没有网页登录、也没有注册入口）时，给一条
        // 「返回」：不是所有入口都从账号页点进来，用户可能误触到这里。
        // ⚠️ 不自动 pop——直接弹回去会让人以为"点了没反应"。
        if (plan.notice == LoginFormNotice.noneDeclared &&
            plan.registerWebsite == null) ...[
          const SizedBox(height: 24),
          Center(child: _buildBackButton()),
        ],
      ],
      // 探测失败并已归因：给一个**立刻能做**的动作，而不是让用户自己猜"重试还是重装"。
      //
      // 两种病因对应两条完全不同的路（见 `canRetry`）：
      // - 暂态（引擎忙 / 初始化超时 / 启动装载没跑完）→「重试」：再探一次就可能好；
      // - 确定性缺失（没装 / 源文件丢了 / 设置声明不一致 / 语法超引擎）→「重试」是
      //   骗人的，给「重新安装此源」：那才是唯一可能修好的动作。
      // 语法超引擎这一支重装也修不好，但病因文案自己会说「请更新应用或换源」，
      // 这里不再多造一个按钮（App 内没有"更新应用"这个可点的东西）。
      if (plan.capabilityFailure) ...[
        const SizedBox(height: 16),
        Center(
          child: plan.capability!.canRetry
              ? OutlinedButton.icon(
                  onPressed: busy || _resolving ? null : _retryCapability,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(kRetryLoginCapabilityLabel.tl),
                )
              : FilledButton.tonalIcon(
                  onPressed: busy || _resolving ? null : _openReinstallEntry,
                  icon: const Icon(Icons.download_for_offline_outlined, size: 18),
                  label: Text(kReinstallSourceLabel.tl),
                ),
        ),
      ],
      if (plan.webviewUrl != null) ...[
        const SizedBox(height: 24),
        Center(
          child: TextButton(
            onPressed: busy ? null : () => _openWebviewLogin(plan),
            child: Text('通过网页登录'.tl),
          ),
        ),
      ],
      if (plan.registerWebsite != null) ...[
        const SizedBox(height: 8),
        Center(
          child: TextButton.icon(
            onPressed: busy ? null : _openRegister,
            icon: const Icon(Icons.app_registration, size: 18),
            label: Text('注册'.tl),
          ),
        ),
      ],
      if (plan.legacyAccounts) ...[
        const SizedBox(height: 16),
        Center(
          child: TextButton(
            onPressed: busy ? null : _openAccountsPage,
            child: Text('前往账号管理'.tl),
          ),
        ),
      ],
      // Cookie 面的已知限制：源没声明 validate 时提交了也确认不了成败，先说清楚。
      if (plan.cookieFields.isNotEmpty && !plan.cookieEditable) ...[
        const SizedBox(height: 12),
        const _LoginNotice(message: '该源没有声明校验函数，无法确认 Cookie 是否有效'),
      ],
      // 通用「粘贴 Cookie」兜底：只在源**没有声明 Cookie 字段**时给。
      //
      // 有些站点的登录流程带滑动验证码（绅士漫畫 `/users-check_login.html`），
      // 源的 `account.login` 永远拿不到「登錄成功」；源又没声明 `loginWithCookies`
      // 或 `loginWithWebview`，用户在本 App 里就没有任何可用的登录方式（venera
      // 同样）。而登录态最终就是一串 Cookie——用户可以在浏览器正常登录后复制过来，
      // 宿主直接写进该源的 jar。这条入口不依赖源声明，所以**始终**给。
      if (_shouldShowFreeCookieSection(plan)) ...[
        const SizedBox(height: 24),
        _buildFreeCookieSection(busy),
      ],
    ];
  }

  /// 这一页要不要给「粘贴 Cookie」兜底入口。
  ///
  /// - 只有 JS 源有「宿主代写 CookieJar」这条通道（内置源走自己的登录页）；
  /// - 源声明了 Cookie 字段时**不给**：那时用源的正确字段表单，自由粘贴会让用户
  ///   把格式不对的 Cookie 写进去，而源自己的 `validate` 又没机会纠错；
  /// - **源明确没有登录方式**时不给（[LoginFormPlan.noLoginMethod]）：给一个没有
  ///   登录概念的源写 Cookie + 标 `token`，只会凭空造出一个假的「已登录」状态；
  /// - 能力还没解析出来时不给（页面本来就是加载态）。
  bool _shouldShowFreeCookieSection(LoginFormPlan plan) {
    if (plan.capability == null) return false;
    if (plan.noLoginMethod) return false;
    if (plan.cookieFields.isNotEmpty) return false;
    return jsKeyOfSourceKey(widget.source.key) != null;
  }

  /// 通用「粘贴 Cookie」区块（折叠态，点开才显示输入框）。
  ///
  /// 折叠的原因：这是**兜底**入口，不是主路径。默认展开会让一个正常的账密源
  /// 下方多出两张输入框，用户会以为「这里也要填」。
  Widget _buildFreeCookieSection(bool busy) {
    final colorScheme = Theme.of(context).colorScheme;
    final enabled = !busy && !_freeCookieBusy;
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      child: ExpansionTile(
        // 与 venera 页面一致的朴素形态：不要默认展开、不要花哨分隔线。
        shape: const Border(),
        collapsedShape: const Border(),
        tilePadding: const EdgeInsets.symmetric(horizontal: 12),
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        title: Text('粘贴 Cookie 登录'.tl, style: const TextStyle(fontSize: 16)),
        subtitle: Text(
          '源没有声明 Cookie 字段时，可从浏览器复制 Cookie 手动写入（保存前会请求一次站点验证）'
              .tl,
          style: TextStyle(fontSize: 12, color: colorScheme.outline),
        ),
        children: [
          TextField(
            controller: _freeCookieDomainController,
            enabled: enabled,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: '站点域名',
              hintText: '例如 example.com',
              helperText: 'Cookie 只对填写的域名生效；站点用 www 子域时请填实际访问的域名',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _freeCookieController,
            enabled: enabled,
            autocorrect: false,
            enableSuggestions: false,
            minLines: 3,
            maxLines: 6,
            decoration: const InputDecoration(
              labelText: 'Cookie',
              hintText: 'name=value; name2=value2',
              helperText: '从浏览器开发者工具复制整段 Cookie；也接受「Cookie: ...」整行',
              border: OutlineInputBorder(),
            ),
          ),
          if (_freeCookieError != null) ...[
            const SizedBox(height: 8),
            Text(
              _freeCookieError!,
              style: TextStyle(color: colorScheme.error, fontSize: 13),
            ),
          ],
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.tonal(
              onPressed: enabled ? _submitFreeCookies : null,
              child: _freeCookieBusy
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text('验证并保存 Cookie'.tl),
            ),
          ),
        ],
      ),
    );
  }
}

/// 正文里的 24 号「登录」——venera `_LoginPage` 里那一行文本，居中。
class _LoginTitle extends StatelessWidget {
  const _LoginTitle();

  @override
  Widget build(BuildContext context) => Center(
        child: Text('登录'.tl, style: const TextStyle(fontSize: 24)),
      );
}

/// 一句说明（错误图标 + 文字，居中）。
///
/// 用 `Row(mainAxisSize: min)` 而不是整行铺满：venera 同一位置也是这个形态，读起来
/// 像「一条说明」而不是「一个错误横幅」。
class _LoginNotice extends StatelessWidget {
  const _LoginNotice({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.error_outline, size: 18, color: colorScheme.error),
        const SizedBox(width: 8),
        Flexible(
          child: Text(message, style: TextStyle(color: colorScheme.error)),
        ),
      ],
    );
  }
}
