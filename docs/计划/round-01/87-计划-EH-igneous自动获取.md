# 87 · EH igneous 自动获取（里站通行 cookie）

状态: 部分完成
类型: 计划

**性质：计划（较大新增，用户需求 2）**。按 `AGENTS.md`「编号 = 主题，不是批次」：同主题后续修复/小补充追加章节，不开新编号。
**主代理兜底说明**：本计划由主代理（lead）在两名计划子代理连续失败后依据 85 号调研与独立验证结论撰写；计划审查由独立子代理执行。

涵盖: E-Hentai 的 `igneous` cookie（ExHentai 里站通行凭证）主动获取与刷新：网络层 `fetchIgneous`；登录成功后自动 best-effort 获取；登录提交时保留已有可用 igneous；账号页 cookies 区两域合并显示、`mystery` 显示「受限」、新增「刷新 igneous」按钮；配套测试与文档。
**不含**: Webview 登录时导航到 exhentai.org（方案 B 已否决）；伪造 `CF-Connecting-IP` 或换 IP；后台定时刷新；CookieJar 层全局 `mystery` 过滤；`SingleInstanceCookieJar` 改造；登录页站点切换 UI（见 86 号）。

创建时间: 2026-12-07
最后修改时间: 2026-12-07（阶段2 + 审查修复轮回写；两阶段代码与自动化均完成，真机未验 → 状态「部分完成」）
来源/作者: 主代理兜底（依据 3 份独立调研 + 3 份独立验证，见 85 号）
编号说明: 79-84 号已被并行会话的磁力下载计划占用，本主题顺延取 86/87
关联计划: `85-调研-EH表里站体验现状与方案候选.md`（事实基线）；`86-计划-EH表里站切换UI.md`（**必须先合入**：本计划再次修改 `eh_login_page.dart`，与 86 同文件，必须串行）
并行计划: 79-84（磁力下载，写域含 `lib/network/eh_network/eh_main_network.dart`——80 号；以及 `lib/comic_source/comic_source.dart`——JS 源会话 12-07 仍在改）。**本计划不改 `comic_source.dart`**；改 `eh_main_network.dart` 前必须确认 79-84 是否已合入

## 0. 结论摘要

1. **能力可行**：`igneous` 由 **exhentai.org 的响应 `Set-Cookie` 下发**；带有效 `ipb_member_id` + `ipb_pass_hash`（同一 UA）请求一次 `https://exhentai.org/` 即可取得。PicaKeep 已有 Set-Cookie 落库能力，缺的是「主动请求 + 正确判定 + 双域写入 + 失败提示」。
2. **新增网络层方法** `EhNetwork.fetchIgneous({bool force = false})`：请求 exhentai 首页 → 校验 → 双域落库 → `getCookies(true)`；`force=false` 且已有可用值时不发请求。
3. **5 条实施级硬约束**（独立验证产出，必须遵守）：不能复用 `requestWithUri`（会先落库 `mystery`）；双域写入不能直接两次 `saveFromResponseCookieHeader`（domain 属性会覆盖）；请求必须剔除旧 igneous；成功判据不能用 `statusCode==200`；「候选无 igneous 保留旧值」只在 EH 侧合并，不改共享 `persistAccountCookies`。
4. **触发点**：登录成功后自动 best-effort 一次（失败不影响登录结果）；账号页 EH cookies 区提供手动「刷新 igneous」按钮。
5. **显示口径**：账号页 cookies 区当前只读当前选定站点，表站下会把里站 igneous 显示成「未设置」——本次改为两域合并读取；**值为 `mystery` 或字符串 `'null'` → 显示「受限」；空字符串 / 无值 → 显示「未设置」**。
6. **写冲突约束**：项目当前有并行会话在开发磁力下载；执行前必须核对目标文件 clean 与行号一致，发现被改先停下报告。

## 1. 任务目标

- 用户已登录 E-Hentai（有里站权限）后：登录流程自动尝试取得 `igneous`；成功则表/里站都能直接用，无需手填。
- 账号管理页 E-Hentai 的 cookies 区：`igneous` 显示真实状态（有值 / 受限 / 未设置），并提供「刷新 igneous」按钮；刷新成功/失败都有明确中文提示。
- 登录时若用户未填 `igneous`，不覆盖已有可用的 `igneous`。
- 获取失败时不写坏 cookie、不阻塞登录、不自动无限重试，文案能区分「账号/IP 无里站权限（mystery）」「网络/站点错误」。

## 2. 当前理解的用户意图

用户原话（见 85 §1）：「图一的那个 igneous 不是进入里站后就有吗，可以自动获取吗（这样就可以自由切换表里站了吧），而进过里站的账号就有权限了。」
即：用户认为有里站权限的账号应当能自动拿到 igneous，从而自由切换表/里站；现状需要手填，且账号页显示「未设置」。

## 3. 事实基线（2026-12-07 实测，详见 85 §2.5-§2.6、§3.2）

| 事实 | 位置 |
| --- | --- |
| EH 使用独立 `CookieJarSql`（`<dataPath>/comic_source/eh_cookies.db`），禁用 `SingleInstanceCookieJar` | `eh_main_network.dart:76-80` |
| `EhNetwork` 单例；`dioFactoryOverride` 供测试注入；`ehUA` getter | `eh_main_network.dart:38-48`、`:42-43`、`:71-74` |
| `requestWithUri`：注入 cookie → 请求 → **先** `saveFromResponseCookieHeader` → **再**判空正文抛错 → `getCookies(true)` | `eh_main_network.dart:272-305`（:290-293 先落库，:294-299 判空） |
| `isLogin` 只看 `ipb_member_id`；`validateCookies` 只有 `home.php` + `statusCode==200`；`getCookies` 按 `ehBaseUrl` 重建 id/hash/igneous 快照 | `eh_main_network.dart:119-126`、`:508-528`、`:131-166` |
| `sourceEnabled` 门禁写法（方法开头） | `eh_main_network.dart:252`（另有 :396、:435） |
| 登录提交：候选 cookie 同写两域、identity 含 igneous；`persistAccountCookies` 先删同名再写（候选无 igneous 会删两域旧值） | `eh_login_page.dart:114-145`（:120-129）；`account_webview_login.dart:451`、`:472-477`、`:490-513` |
| `collectAndSubmit`（登录基类共用，NH 也用）；它**只** `await submit(candidate)` 后 `return true`，`pop(true)` 与「登录成功」SnackBar 都在调用它的 `runLogin` 里 | `account_webview_login.dart:382-411`（pop 在 `:367-371`） |
| EH `AccountConfig.onLogin` **只做导航**：`onLogin: (context) => context.to(() => const EhLoginPage())`，不调用 `collectAndSubmit`，`EhLoginPage` 也不接受任何 fetcher 参数 ⇒ 从 `AccountConfig` 注入 fetcher 是死字段（公共契约无谓变更） | `ehentai.dart:126`；`eh_login_page.dart:32-44` |
| Webview 登录只到 forums，不访问 exhentai | `eh_login_page.dart:107-112`；`account_webview_login.dart:299-314` |
| 账号页 cookies 区：`_values` 是 late 字段、只按当前站点读；仅 igneous 可编辑 | `eh_cookie_management_view.dart:124`、`:128-138`、`:158-188` |
| `applyEhIgneousValue` 双域先删后存 + 失败回滚（页面层既有做法） | `eh_cookie_management_view.dart:68-119` |
| `AccountOperationScope` / `_ehOperationKey='ehentai'` 门禁 | `eh_cookie_management_view.dart:46`、`:158-160` |
| EH `AccountConfig`：`allowReLogin=false`、`onLogin`、`logout`、`infoItems` | `ehentai.dart:122`、`:126`、`:127-142`、`:150-164` |
| `EhNetwork.getCookies(true)` 后 `igneous` getter 反映当前站点快照 | `eh_main_network.dart:131-166`；`ehentai.dart:137`（logout 里 `net.igneous = ''`） |
| 收藏提交身份校验含 igneous（刷新后可能被判「账号或来源已改变」） | `eh_main_network.dart:99-112`；`eh_comic_page_v2.dart:283-291` |
| 重试适配器：`RetryHttpClientAdapter` 非 4xx 共 2 次尝试（1 次重试）、429 共 3 次尝试（2 次重试）、403 不重试 | `app_dio.dart:177-219` |
| 外部机制：igneous 由 exhentai 响应下发；`mystery`=出口受限（12h 重判）；无权限 = 200 + 空正文；站点会重签，不可锁死；刷新需剔除旧 igneous | PicaComic #224；EhViewer #2760；EhViewer commit fc883f6c / 55e734e9；85 §2.6 |
| 测试按需注入 dio 的既有范式 | `test/eh_list_page_guard_test.dart:164-230` |
| 登录页/Webview 登录测试范式 | `test/account_webview_login_page_test.dart`；`test/account_cookie_login_persistence_test.dart` |

## 4. 执行范围（P0/P1/P2）

### P0 —— 网络层能力
- 新文件 `lib/network/eh_network/eh_igneous.dart`：纯函数 + 常量（见 §6.1）。
- `eh_main_network.dart`：新增 `Future<Res<bool>> fetchIgneous({bool force = false})`（见 §6.2）。

### P0 —— 登录链路
- `account_webview_login.dart`：`collectAndSubmit` 增加可选参数 `Future<Res<bool>> Function()? igneousFetcher`（默认 null，NH 行为不变），`submit` 成功后 best-effort 调用。
- `eh_login_page.dart`：`EhLoginPage` 增加可选构造参数 `igneousFetcher`（`@visibleForTesting` 用途，默认 null）；State 内 fallback 到 `() => EhNetwork().fetchIgneous()`。`_loginWithWebview` 把它传给 `collectAndSubmit`；手填 `_submit` 在 `persistAccountCookies` 成功后 best-effort 调一次。`_submit` 合并旧 igneous（见 §6.3）。
- **不改 `AccountConfig`（`comic_source.dart`）、不改 `ehentai.dart`**：`ehentai.dart:126` 的 `onLogin` 只做导航，`EhLoginPage` 也不接受该参数，从 `AccountConfig` 注入是死字段；注入入口收敛到 `EhLoginPage` 的构造参数。

### P0 —— 账号页
- `eh_cookie_management_view.dart`：两域合并显示 igneous；值为 `mystery` 或字符串 `'null'` 显示「受限」、空字符串/无值显示「未设置」；新增「刷新 igneous」按钮（门禁 + 提示 + 刷新 `_values`）。

### P1 —— 测试与翻译
- 新增 `test/eh_igneous_fetch_test.dart`、`test/eh_igneous_login_flow_test.dart`；扩展 `test/eh_cookie_management_test.dart`。
- 翻译键：「刷新 igneous」「受限」「igneous 已更新」「里站权限或网络出口受限」等新增文案按 `.tl` 惯例补 `zh_TW` / `en_US`（`assets/translation.json` 顶层只有这两段，**没有** `en` 段）。

### P2 —— 架构文档
- 若 `docs/架构/` 无独立 EH 页（已核实：无），则在 `docs/架构/01-设计意图手册.md` 的 EH/账号相关段落补一条当前行为；无合适位置时不新建页，在回写区说明。

## 5. 不执行的内容

- 不做 Webview 登录后导航 `https://exhentai.org/`（方案 B）：时序复杂、桌面导航能力不足、失败不可控。
- 不伪造 `CF-Connecting-IP`、不自动换 IP、不做无限重试。
- 不做后台定时刷新 igneous；不做「忽略身份校验」的收藏提交绕过。
- 不在 `CookieJarSql` 层全局过滤 `mystery`（属更大范围，另立计划）。
- 不改 `SingleInstanceCookieJar` / CF 拦截器接线。
- 不改 `persistAccountCookies` 的共享默认语义（nhentai 也用它）。
- **不改 `AccountConfig`（`comic_source.dart`）、不改 `ehentai.dart`**：注入入口用 `EhLoginPage` 的构造参数，不扩公共账号契约。
- 不改 86 号已交付的站点切换 UI（只在其基础上修 `_submit` 与 cookies 区）。

## 6. 具体执行步骤

### 6.1 新文件 `lib/network/eh_network/eh_igneous.dart`

```dart
import 'package:picakeep/network/cookie_jar.dart';

/// igneous cookie 名。网络层不能 import pages/，故此处独立定义；
/// 值必须与 `eh_cookie_management_view.dart` 的 kEhIgneousCookieName 一致（由测试锁定）。
const String ehIgneousName = 'igneous';

/// 是否为可用值：非空、且不是站点受限标记 mystery/null（大小写不敏感）。
bool isUsableEhIgneous(String? value) { ... }

/// 从 Set-Cookie 响应头里取 igneous 的原始值（手工解析 name=value 段，
/// 不依赖 Cookie.fromSetCookieValue 的属性解析）。
String? igneousValueFromSetCookieHeaders(List<String> setCookieHeaders) { ... }

/// 读取两域 jar 中任意同名 cookie 的原始值：preferredHost 优先，缺则另一域。
String? readStoredEhCookie(CookieJarSql jar, String name, {String? preferredHost}) { ... }

/// 读取两域 jar 中的 igneous 原始值：委托 [readStoredEhCookie]。
String? readStoredEhIgneous(CookieJarSql jar, {String? preferredHost}) =>
    readStoredEhCookie(jar, ehIgneousName, preferredHost: preferredHost);

/// 候选 cookie 缺 igneous 且旧值可用时合并旧值；返回新 map，不修改入参。
Map<String, String> mergeEhIgneousCandidate({
  required Map<String, String> candidate,
  required String? stored,
}) { ... }
```
要求：
- `isUsableEhIgneous`：`value != null && value.trim().isNotEmpty && lower != 'mystery' && lower != 'null'`。
- `igneousValueFromSetCookieHeaders`：逐行 `split(';')` 取第一段，按第一个 `=` 切 name/value，name trim 后等于 `igneous` 且 value 非空则返回 value（不校验属性；不因 `expires` 解析失败丢弃）。
- `readStoredEhCookie`（通用读取，`fetchIgneous` 的 `ipb_member_id` / `ipb_pass_hash` 与 igneous 共用同一实现，不要各写一份）：候选 host 顺序 = `[preferredHost, 'e-hentai.org', 'exhentai.org']` 去重；对每个 host `jar.loadForRequest(Uri.parse('https://$host/'))`，取**最后一个**同名 cookie（与 `getCookies` 的「后者覆盖」语义一致），值 trim 后非空即返回。
- `readStoredEhIgneous` 只是 `readStoredEhCookie(jar, ehIgneousName, ...)` 的薄包装，保留名字让调用点自解释。
- `mergeEhIgneousCandidate`：候选已有非空 igneous 原样返回；旧值不可用原样返回；否则返回 `{...candidate, 'igneous': stored!.trim()}`。
- 文件内不 import Flutter、pages、components；只依赖 `network/cookie_jar.dart`。

### 6.2 `eh_main_network.dart` 新增 `fetchIgneous`

```dart
/// 主动向 exhentai.org 请求并获取可用的 igneous cookie。
///
/// - [force] = false 且 jar 里已有可用 igneous 时直接返回成功，不发请求。
/// - 请求只带 nw=1 + ipb_member_id + ipb_pass_hash（剔除旧 igneous），
///   否则站点不会重签。
/// - 成功判据：Set-Cookie 含 igneous 且非 mystery/null，且响应正文非空。
/// - 成功后才落库：两域分别写入（host 形式 domain），随后 getCookies(true)。
/// - 失败只返回错误，不写坏 cookie；调用方决定是否提示。
Future<Res<bool>> fetchIgneous({bool force = false}) async { ... }
```
实现约束（逐条）：
1. **门禁与已有值短路**（顺序固定）：
   ① `if (!sourceEnabled) return const Res.error('漫画源已停用');`；
   ② `final preferredHost = Uri.parse(ehBaseUrl).host;`，用 `readStoredEhIgneous(cookieJar, preferredHost: preferredHost)` 判断是否已有可用值——**`force == false` 且已有可用值时就地短路 `return const Res(true)`**，不创建 dio、不发请求。
2. **force=false 的判据与取舍**：以「jar 里已有可用值」为准（`isUsableEhIgneous` 只看非空且非 `mystery`/`'null'`，不看站点是否认可）。**取舍：用户手填了站点不认可、但格式合法的 igneous 时会被视为可用而跳过自动获取**——这是刻意的，避免每次登录都覆盖用户手填值；需要强制重取时走账号页「刷新 igneous」按钮（`force: true`）。
3. **凭据检查**：用同一 `preferredHost` 顺序读 `ipb_member_id`、`ipb_pass_hash`（在 `eh_igneous.dart` 新增通用读取函数 `readStoredEhCookie(CookieJarSql jar, String name, {String? preferredHost})`，与 `readStoredEhIgneous` 共用同一套「候选 host 顺序 + 取最后一个同名 cookie」实现），任一为空返回 `Res.error('请先登录 E-Hentai 后再刷新 igneous')`。
4. **请求**：`final dio = dioFactoryOverride?.call(baseOptions) ?? logDio(baseOptions)`；`GET https://exhentai.org/`。**`connectTimeout` 不在 per-request `Options` 上（dio 5.x 只能在 `BaseOptions` 配），必须写成** `final baseOptions = BaseOptions(connectTimeout: Duration(seconds: 8));`（不显式给则接受默认无连接超时，不建议）；`sendTimeout` / `receiveTimeout` 放 `Options` 可行：`Options(headers: {'user-agent': ehUA, 'cookie': 'nw=1; ipb_member_id=...; ipb_pass_hash=...'}, followRedirects: true, responseType: ResponseType.plain, validateStatus: (_) => true, sendTimeout: Duration(seconds: 8), receiveTimeout: Duration(seconds: 12))`。**cookie 头不得包含 igneous**。
5. **解析**：`final value = igneousValueFromSetCookieHeaders(res.headers['set-cookie'] ?? const []);`；`final bodyOk = (res.data ?? '').trim().isNotEmpty;`
6. **判定顺序**：
   - `value != null && isUsableEhIgneous(value) && bodyOk && res.statusCode == 200` → 成功；
   - `!isUsableEhIgneous(value) && value != null`（即 mystery/null）→ `Res.error('里站权限或网络出口受限（mystery），请更换网络后重试', errorCode: ResErrorCode.accessDenied)`；
   - `value == null` 且正文为空 → `Res.error('未获得里站权限（账号无里站访问权限或站点未签发）', errorCode: ResErrorCode.accessDenied)`；
   - 其它（无可用值但有正文、或 403/5xx、或异常）→ `Res.error('获取 igneous 失败（网络或站点异常）')`。
7. **落库（仅成功）**：
   ```dart
   for (final host in const ['e-hentai.org', 'exhentai.org']) {
     final uri = Uri.parse('https://$host/');
     cookieJar.delete(uri, ehIgneousName);
     cookieJar.saveFromResponse(uri, [Cookie(ehIgneousName, value)..path = '/'..domain = host]);
   }
   await getCookies(true);
   return const Res(true);
   ```
   说明：必须显式构造 `Cookie` 的 `domain/path`，不能两次 `saveFromResponseCookieHeader`（Set-Cookie 的 `domain=.exhentai.org` 会让 e-hentai 域写不进去）。
8. **异常**：整个请求/落库包 try/catch，返回 `Res.error('获取 igneous 失败：<简短原因>')`；不得抛出到登录链路。
9. **不重试**：不写重试循环（`logDio` 自带的有界重试保留，mystery 是 200 不会触发）。

### 6.3 登录链路

**设计前提（已核实，决定注入点）**：`ehentai.dart:126` 的 `AccountConfig.onLogin` 只做 `context.to(() => const EhLoginPage())`，**不调用 `collectAndSubmit`**；因此「给 `AccountConfig` 加 `igneousFetcher` 再让 `onLogin` 注入」是**死字段**，且要改公共契约（`comic_source.dart`）——已否决。注入入口统一收敛到 `EhLoginPage` 的构造参数。

1) `account_webview_login.dart`：
```dart
import 'package:picakeep/network/res.dart'; // Res 必须显式 import（eh_main_network.dart 不 export res.dart）

typedef IgneousFetcher = Future<Res<bool>> Function();
```
- `collectAndSubmit(...)` 增加**可选命名参数** `Future<Res<bool>> Function()? igneousFetcher`（默认 null，NH 行为不变）。
- 在 `await submit(candidate);` 成功之后、`return true;` 之前调用：
  ```dart
  if (igneousFetcher != null) {
    try { await igneousFetcher(); } catch (_) { /* best-effort，失败不影响登录 */ }
  }
  ```
- 位置说明：`collectAndSubmit` 内部**没有** `pop(true)`——`pop(true)` 与「登录成功」SnackBar 在调用方 `runLogin`（`account_webview_login.dart:367-371`）。fetcher 必须在 `collectAndSubmit` 返回 `true` 之前 await 完，否则页面已 pop、State 已 dispose，抓取结果无人消费也无人提示；不得因 fetcher 失败改变登录结果。

2) `eh_login_page.dart`：
- `EhLoginPage` 增加**可选构造参数**（与既有 `webviewFactory` / `submitCredentials` 同样式）：
  ```dart
  /// 测试注入用：替代默认的 `EhNetwork().fetchIgneous()`，
  /// 避免用例走真实网络。生产代码传 null。
  @visibleForTesting
  final Future<Res<bool>> Function()? igneousFetcher;
  ```
  `@visibleForTesting` 标注用途；`const EhLoginPage()` 等既有调用点不受影响（默认 null）。
- State 内提供统一的 fallback（两处调用点都用它，不要各写一份）。**注意闭包字面量不能直接跟在 `??` 右侧**（`a ?? () => x` 会被解析成 `(a ?? ()) => x`，编译错误），必须用显式写法：
  ```dart
  Future<Res<bool>> _fetchIgneous() {
    final fetcher = widget.igneousFetcher;
    return fetcher != null ? fetcher() : EhNetwork().fetchIgneous();
  }
  ```
- `_loginWithWebview` 把 fetcher 传给 `collectAndSubmit`：
  ```dart
  Future<void> _loginWithWebview() => runLogin(() => collectAndSubmit(
        site: AccountLoginSite.ehentai,
        url: 'https://forums.e-hentai.org/index.php?act=Login&CODE=00',
        factory: widget.webviewFactory,
        submit: widget.submitCredentials ?? _submit,
        igneousFetcher: _fetchIgneous,
      ));
  ```
- 手填路径（`_submit`）：**先合并旧 igneous**，在构造 `persistAccountCookies` 的 `replacements` 前：
  ```dart
  final network = EhNetwork();
  final stored = readStoredEhIgneous(
    network.cookieJar,
    preferredHost: Uri.parse(network.ehBaseUrl).host,
  );
  final cookies = mergeEhIgneousCandidate(
    candidate: candidate.cookies,
    stored: stored,
  );
  ```
  随后用 `cookies` 替换原 `candidate.cookies` 传入 `persistAccountCookies`（`replacements` 两域都传 `cookies`）。**只改 EH 侧，不改 `persistAccountCookies` 本身。**
- 手填路径的自动获取：`persistAccountCookies` **成功后**（即 `try` 块末尾、`finally { await network.getCookies(true); }` 之前）best-effort 调一次 `_fetchIgneous()`，**同样不阻塞登录结果**：
  ```dart
  try {
    await _fetchIgneous(); // best-effort：失败只记日志，不影响本次登录成功
  } catch (_) {}
  ```
  不要把它放进 `finally`（会盖住登录异常），也不要 `await` 到抛错外泄。
- import 新增：`package:picakeep/network/eh_network/eh_igneous.dart`（`readStoredEhIgneous` / `mergeEhIgneousCandidate`）与 `package:picakeep/network/res.dart`（`Res`）。**注意**：`eh_main_network.dart` 不 export `res.dart`，Dart 的 import 不传递，`eh_login_page.dart` 与 `account_webview_login.dart` 都必须显式 import，否则编译报 `Undefined name 'Res'`。

3) **不改 `ehentai.dart`、不改 `comic_source.dart` 的 `AccountConfig`**：`onLogin` 只做导航，加字段即死代码；本计划的注入入口是 `EhLoginPage.igneousFetcher`。

### 6.4 账号页 cookies 区（`eh_cookie_management_view.dart`）

**新增 import**（该文件当前只有 `network/cookie_jar.dart`、`eh_main_network.dart`、`translations.dart`、`dart:io`、`services.dart`、`account_operation_scope.dart`）：
```dart
import 'package:picakeep/network/eh_network/eh_igneous.dart';
import 'package:picakeep/network/res.dart'; // Res 只在此声明，eh_main_network.dart 不透出
```
（`eh_main_network.dart` 不 `export` `res.dart`，`Res` / `ResErrorCode` 必须直接 import。）

1) 两域合并显示：`_readValues` 中 igneous 改为
```dart
final host = Uri.parse(EhNetwork().ehBaseUrl).host;
values['igneous'] = readStoredEhIgneous(_jar, preferredHost: host) ?? '';
```
2) 显示「受限」：在渲染 igneous 值处（`_buildCookieRow` 的 `subtitle`，当前 `hasValue ? value : '未设置'.tl`）判定。**统一口径：值为 `mystery` 或字符串 `'null'` → 显示「受限」；空字符串 / 无值 → 显示「未设置」**：
```dart
final restricted = name == kEhIgneousCookieName && value.isNotEmpty && !isUsableEhIgneous(value);
final shown = restricted
    ? '受限'.tl
    : (value.isEmpty ? '未设置'.tl : value);
```
（`isUsableEhIgneous` 已把 `mystery` / `'null'`（大小写不敏感）判为不可用；`value.isNotEmpty` 保证空串仍走「未设置」。`hasValue` 只用于决定颜色/可复制，不要用它替代 `restricted` 的判定。）
3) 「刷新 igneous」按钮：
- 位置：igneous 行的 trailing 增加刷新图标按钮（与编辑按钮同一 `Row(mainAxisSize: MainAxisSize.min)`）；若 320dp + 2.0 缩放出现溢出，改为展开区底部 `TextButton.icon('刷新 igneous')` 整行（执行时以实际几何为准，回写记录选择）。
- 新 State 字段 `bool _refreshing = false;`；**busy 判定并入该 State 既有的编辑中状态** `_dialogOpen`（与 `_editIgneous` 的 `busy = _dialogOpen || operations.isBusy(...)` 同口径），即刷新与编辑互斥、刷新时编辑按钮也禁用。点击逻辑：
```dart
Future<void> _refreshIgneous() async {
  final operations = AccountOperationScope.maybeOf(context);
  if (_refreshing || _dialogOpen || (operations?.isBusy(_ehOperationKey) ?? false)) {
    return;
  }
  setState(() => _refreshing = true);
  try {
    final injected = widget.igneousFetcher;
    final fetcher = injected != null
        ? injected
        : () => EhNetwork().fetchIgneous(force: true);
    final res = operations == null
        ? await fetcher()
        : await operations.execute<Res<bool>>(_ehOperationKey, fetcher, operation: 'refreshIgneous');
    if (!mounted) return;
    if (res.error) {
      _showMessage(res.errorMessageWithoutNull);
      return;
    }
    // 与 _editIgneous 的守卫一致：注入 jar（测试）时不碰全局 EhNetwork 单例。
    if (widget.cookieJar == null) await EhNetwork().getCookies(true);
    if (!mounted) return;
    setState(() => _values = _readValues());
    _showMessage('igneous 已更新'.tl);
  } catch (e) {
    // 兜底：fetch / 落库 / 读 jar 任一环节抛错都必须给出提示，不能静默。
    if (mounted) _showMessage('刷新 igneous 失败：@error'.tlParams({'error': '$e'}));
  } finally {
    if (mounted) setState(() => _refreshing = false);
  }
}
```
- `getCookies` 守卫说明：`_editIgneous` 的 `onSave` 里写的是 `if (widget.cookieJar == null) await EhNetwork().getCookies(true);`（`eh_cookie_management_view.dart:171-174`），刷新路径必须保持一致，否则用例注入 `_FailingJar` 时会把真实单例的 jar 也刷一遍。
- 组件新增可选参数：`final Future<Res<bool>> Function()? igneousFetcher;`（默认 null，`const EhCookieManagementView(...)` 调用点不失效）。
- 忙碌判定与编辑按钮共用：`busy = _refreshing || _dialogOpen || (operations?.isBusy(_ehOperationKey) ?? false)`（`_buildCookieRow` 现有的 `busy` 表达式把 `_refreshing` 并进去即可）。
4) 编辑 igneous 的保存逻辑保持现状（仍允许手填）；编辑后仍刷新 `_values`。

### 6.5 翻译

`assets/translation.json`：按 86 的写法在 `zh_TW` / `en_US` 段补键（顶层**没有** `en` 段，不要新建）：
- `"刷新 igneous"`：zh_TW `"重新取得 igneous"`，en_US `"Refresh igneous"`
- `"受限"`：zh_TW `"受限"`，en_US `"Restricted"`
- `"igneous 已更新"`：zh_TW `"igneous 已更新"`，en_US `"igneous updated"`
- `"里站权限或网络出口受限（mystery），请更换网络后重试"`：en_US `"Restricted site access or network exit blocked (mystery). Try another network."`
- `"刷新 igneous 失败：@error"`：en_US `"Failed to refresh igneous: @error"`
文案键值以现有 `translation.json` 结构为准；键不在两段中时简中回退源字符串（`lib/tools/translations.dart:30-46`）。

### 6.6 测试

**A. 新增 `test/eh_igneous_fetch_test.dart`**
harness **参考** `test/eh_list_page_guard_test.dart`（该文件共 223 行；`setUpAll` 在 `:141-154`，含 PathProvider 替身 + `open.overrideFor(OperatingSystem.windows, ... windows/sqlite3.dll)` + `App.init(dataPathOverride: ...)`，`tearDownAll` 在 `:156-162` 里 `EhNetwork().cookieJar.dispose()`）。
**但不要照抄它的 `_FixedWire`（`:42-65`）**：`_FixedWire` 只支持固定 `body` / `statusCode`，**不能自定义响应头、也不记录请求**，而本组用例要断言 `set-cookie` 与请求头/请求次数。要求自建 `_ReplayAdapter implements HttpClientAdapter`（以 `_FixedWire` 为底改造成：`List<String> setCookieHeaders`、`int statusCode`、`String body`、`List<RequestOptions> requests`、可选 `Object? throwError`），`fetch` 里把 `request` 记进 `requests` 后按配置返回或抛出。
**前置**：`sourceEnabled` 门禁用例（第 12 条）需要 `ComicSource.require('ehentai')` 存在 ⇒ `setUpAll` 里在 `App.init(...)` 之后追加 `await ComicSource.init();`（`App.init` 不注册内置源，照 `test/comic_source_preferences_request_test.dart:66-78`）。
纯函数组（不依赖 App）：
1. `isUsableEhIgneous`：`null`/`''`/`' '`/`'mystery'`/`'Mystery'`/`'null'` → false；`'abc123'` → true。
2. `igneousValueFromSetCookieHeaders`：`['igneous=mystery; Max-Age=43200; domain=.exhentai.org']` → `mystery`；多行只有一行含 igneous → 正确；无 igneous → null；`igneous=` 空值 → null。
3. `mergeEhIgneousCandidate`：候选有值不覆盖；候选无值 + 旧值可用 → 合并；旧值 mystery → 不合并；旧值 null → 不合并。
4. **常量一致性**：`expect(ehIgneousName, kEhIgneousCookieName)`（import pages 侧的常量，锁死两份字面量）。
5. `readStoredEhCookie` 通用读取：`preferredHost` 优先；`preferredHost` 域无值 → 回落 `e-hentai.org` → `exhentai.org`；两域都有同名 cookie → 取「最后一个」（与 `getCookies` 的后者覆盖语义一致）。
fetch 组（注入 `EhNetwork().dioFactoryOverride`）：
6. 成功：replay 返回 200 + HTML 正文 + `set-cookie: igneous=abc123; ...` → `res.error == false`；两域 jar 均能读到 `abc123`；`EhNetwork().igneous == 'abc123'`。
7. mystery：replay 返回 200 + 空正文 + `igneous=mystery` → `res.error == true`；两域 jar 均**没有** igneous 值；错误文案包含 `mystery` 或「受限」。
8. 空正文无 igneous：200 + 空正文 + 无 set-cookie → error；jar 不变。
9. 网络异常：adapter 抛异常 → error；jar 不变。
10. `force=false` 且 jar 已有可用值：`requests.length == 0`，直接成功。
11. 请求头断言：`requests.single.headers['cookie']` 含 `nw=1`、`ipb_member_id`、`ipb_pass_hash`，**不含** `igneous`；`user-agent == EhNetwork.ehUA`。
12. `sourceEnabled=false`：`ComicSourcePreferences.setEnabled(ComicSource.require('ehentai'), false)` → error 且 `requests.length == 0`；`addTearDown` 里恢复 true（须在 `ComicSource.init()` 之后调用，否则 `require` 抛 `StateError`）。

**B. 新增 `test/eh_igneous_login_flow_test.dart`**
**B 组不跑页面层默认 `_submit` 的 `validateCookies` 网络路径**（`_submit` 的 `authenticate` 会真实打 `home.php`，用例必须自己伪造一整条 dio 链才能过，脆弱且与测试目的无关）。改为「纯函数 + `persistAccountCookies` 直测」+「注入 fetcher 计数」：
1. 候选无 igneous 保留旧值（纯函数 + 直测落库）：`jar` 两域 seed `igneous=old`；构造 `candidate.cookies = {'ipb_member_id': 'id', 'ipb_pass_hash': 'hash'}`；`readStoredEhIgneous(jar, preferredHost: 'e-hentai.org')` 取到 `old`；`mergeEhIgneousCandidate(...)` 得到 `igneous: 'old'`；把它传给 `persistAccountCookies(..., authenticate: () async => {'token': 'ok'})`（**照 `test/account_cookie_login_persistence_test.dart:99-134` 的 `authenticate` 替身写法：直接返回假 token，不走网络**）；断言两域 jar 仍为 `old`、`EhNetwork().igneous == 'old'`。
2. 登录成功后自动触发一次（**注入 `igneousFetcher` 计数**）：pump `EhLoginPage(igneousFetcher: () async { calls++; return const Res(true); })`；走 Webview 入口（注入 fake webview session，照 `test/account_webview_login_page_test.dart` 的 fake factory 写法；若其私有实现不可复用，在该文件内复制最小 fake）→ 断言 `calls == 1`。
3. fetcher 失败不影响登录：fetcher 返回 `Res.error('里站权限…')` 或直接 `throw` → 登录仍成功（`pop(true)` / 页面退出）、`tester.takeException()` 为 null。
4. 手填 igneous 优先：候选带 `igneous=new` → `mergeEhIgneousCandidate` 原样返回 → 落库为 `new`（旧值不被合并覆盖）。

**C. 扩展 `test/eh_cookie_management_test.dart`**
1. 两域合并显示：e-hentai seed `aaa`、exhentai seed `bbb`；`settings[20]='0'` → 展开 → 显示 `aaa`；`'1'` → 显示 `bbb`。
2. 缺则另一域：仅 exhentai 有 `bbb`、setting='0' → 显示 `bbb`（不再是「未设置」）。
3. mystery → 显示「受限」；值为字符串 `'null'` 同样显示「受限」；空字符串仍显示「未设置」。
4. 刷新按钮：注入 `igneousFetcher`（内部模拟落库 `ccc` 并返回 `Res(true)`）→ 点击 → 显示 `ccc` + SnackBar「igneous 已更新」。
5. 失败提示：fetcher 返回 `Res.error('里站权限…')` → SnackBar 显示该文案，显示值不变。
6. 忙碌门禁：`AccountOperationScope` 忙碌时按钮禁用。**busy 注入照这两份既有写法**——`test/eh_cookie_management_test.dart:487-511`（`final operations = AccountOperationController(); addTearDown(operations.dispose); final gate = Completer<void>(); final running = operations.execute<void>('ehentai', () => gate.future, operation: 'loadInfo');` 全程 `await tester.pump()` 断言，末尾 `gate.complete(); await running;`）与 `test/accounts_page_test.dart:409-440`（`Completer<Res<bool>>` 卡住提交后连点断言只执行一次）。用 `Completer` 保证 busy 跨 `pump()` 存在，不要用定时器硬等。
7. 320dp + textScaler 2.0：cookies 区展开后无 overflow（`takeException()` 为 null）。

**D. 回归**
`flutter test test/eh_cookie_management_test.dart test/accounts_page_test.dart test/account_webview_login_page_test.dart test/account_cookie_login_persistence_test.dart test/eh_site_entry_test.dart test/eh_site_test.dart`

## 7. 验收标准（可观测、可复跑）

1. **静态**：`dart analyze lib` 与 `dart analyze test` 两条命令（`dart analyze` 只接受**一个**目录/文件参数，不接受多文件路径）。验收口径：**对比改动前基线——触碰文件不新增 issue**；回写区记录两次 analyze 输出中出现在被触碰文件（`lib/network/eh_network/eh_igneous.dart`（新增）、`lib/network/eh_network/eh_main_network.dart`、`lib/pages/online_comic/eh_login_page.dart`、`lib/pages/online_comic/account_webview_login.dart`、`lib/pages/accounts/eh_cookie_management_view.dart`）上的行，没有则写「0 行」。
2. **定向测试全绿**：§6.6 列出的全部测试文件；记录真实通过数（A 组 12 项、B 组 4 项、C 组 7 项，允许执行时因实现细节合并同类项，但每个行为至少一条断言）。
3. **成功路径**：replay 成功响应后 `fetchIgneous` 返回成功，两域 jar 均含新值，`EhNetwork().igneous == 新值`，且后续里站请求（`ehBaseUrl` 为 exhentai 时）cookie 头包含新 igneous。
4. **mystery 不落库**：mystery 响应后两域 jar 均无 igneous（若原无值）或仍为旧值（若原有值），且错误文案含「受限」或 `mystery`。
5. **请求头正确**：`fetchIgneous` 的请求 cookie 头不含 `igneous`，含 `nw=1` 与两项 ipb；UA 为 `ehUA`。
6. **登录保留旧值**：手填候选无 igneous 时，登录后 jar 中旧 igneous 未被删除（86 之前会删除，本计划修复）。
7. **账号页显示**：表站下能看到里站域 igneous（不再是「未设置」）；值为 `mystery` 或字符串 `'null'` 显示「受限」，空值显示「未设置」；刷新按钮成功/失败提示明确。
8. **best-effort**：自动获取失败时登录仍成功、页面正常退出，无未捕获异常。
9. **无回归**：§6.6 D 组全绿；账号页/JM/NH 未受影响。
10. **真机未验**：真机直连 exhentai 换取 igneous（是否遇 CF 挑战、mystery 表现）未验证，回写状态按「部分完成」处理并写入待办。

## 8. 风险或注意事项

1. **必须先合入 86**：本计划改 `eh_login_page.dart` 的 `_submit` 与 `_loginWithWebview`；86 改同文件的站点控件。若 86 未合入，先停下等待，不要合并两套改动到未验证状态。
2. **不能复用 `requestWithUri`**：它先落库再判错，会把 `mystery` 写进库；`fetchIgneous` 必须独立请求路径、解析后先判定再落库。
3. **双域写入方式**：显式 `Cookie(domain/path)` 逐域保存；不要两次 `saveFromResponseCookieHeader`（`domain=.exhentai.org` 会导致 e-hentai 域写不进去）。
4. **请求剔除旧 igneous**：否则站点不重签；只带 `nw=1` + 两项 ipb。
5. **成功判据**：不能只判 `statusCode==200`（错误 igneous 时站点返回 200 + 空正文）；必须同时满足 set-cookie 中 igneous 可用且正文非空。
6. **mystery 是敏感分支**：不得把 mystery 当成功保存，也不得自动无限重试；提示要能引导用户换网络。
7. **分层**：`eh_igneous.dart` 只依赖 `network/`；页面层可 import 它；网络层不得 import `pages/`。`ehIgneousName` 与页面层 `kEhIgneousCookieName` 两份字面量由测试锁定一致（这是网络层不能依赖 pages 的代价，回写区记录该约束）。
8. **收藏身份快照**：刷新 igneous 会改变 `galleryIdentitySnapshot` 的 hash，收藏面板可能判「账号或来源已改变」——手动/登录时触发可接受，**不要**做后台定时刷新。
9. **CF 风险**：EH 网络层没有 CF 识别能力；exhentai 返回 403/挑战页时只能给出「网络或站点异常」提示，不承诺一定成功。
10. **并行会话写冲突（实际撞车点已核实）**：79-84 号磁力计划写域包含 `lib/network/eh_network/eh_main_network.dart`（80 号）与 `lib/comic_source/comic_source.dart`（JS 源会话 12-07 仍在改）。**本计划要改 `eh_main_network.dart`（新增 `fetchIgneous`），是真实撞车点**；`comic_source.dart` 本计划不改。执行第一步必须 `git status --porcelain -- <目标文件>` 并核对行号；若发现这些文件已被 79-84 改过，**应等 79-84 合入后 rebase 并重定位行号，而不是直接覆盖**；无法判断时停下报告。`ehentai.dart` 本计划**不改**（见 §5），若执行中想改它，先确认该决定再动。
11. **不新增依赖**；不 release 构建；不 adb 安装；测试用 replay adapter，不真实联网（除手动真机验证外）。
12. **测试不要依赖真实网络**：所有 fetch 用例必须走 `dioFactoryOverride`；否则 CI/本地会因联网失败而假红或挂起。

## 9. 诊断思路与关键结论

详见 85 号调研 §2.5-§2.6、§3.2、§4.3（含三份独立验证的 5 条 must-fix 与外部来源核实）。本计划的决策与理由：
- **选择方案 A（HTTP 主动请求）而非 Webview 导航**：方案 A 不依赖 Webview 时序、移动/桌面一致、一次请求即可判定；方案 B 需要扩展登录 Webview 的导航能力（桌面 evaluateJavascript/重建窗口）与等待状态机，失败不可控。
- **选择「独立请求路径」而非给 `requestWithUri` 加开关**：后者会改变既有浏览路径的落库语义，影响面大；独立路径只影响新能力，回滚面小。
- **选择显式双域写 Cookie 而非复用 `applyEhIgneousValue`**：后者在 `pages/` 层，网络层不能反向依赖；把同一语义下沉到网络层并保持页面层手填路径不变。
- **选择「候选无 igneous 时合并旧值」而非改共享 `persistAccountCookies`**：后者同时服务 nhentai，改默认语义会造成跨源回归。
- **账号页按钮手动强制 + 登录后自动 best-effort**：自动只覆盖首次/失效，手动用于用户主动重试；不做后台轮询，避免频控与身份快照抖动。

## 10. 执行约束

执行 AI 必须遵守：

- 只执行本计划明确列出的范围；如遇到影响结果的不确定点、计划与项目冲突，或涉及破坏性/高风险操作，必须先向用户确认。
- 执行前先将顶部状态改为「执行中」，并更新「最后修改时间」。
- 执行前确认目标文件与计划基线一致（先 `git status --porcelain -- <文件>` 与行号核对）；发现并行会话改动或行号漂移时先停下报告，不覆盖他人改动。
- 执行前提炼本计划的核心目标与产品语义；涉及多模式、多角色、多数据源或多状态分支时，必须明确读取来源、操作目标、保存位置和失败处理。
- 执行时按用户可见的完整工作流验收，不能只改或只测单个接口、组件、按钮。
- 执行完成前按验收标准逐条自查；只完成部分能力时，不得标记为已完成。
- 不得删除、覆盖或重写本计划原文；执行结果只能按「执行者 + 时间」追加到文档末尾的「执行结果回写」区。
- 回写时必须同步更新顶部状态与「最后修改时间」：全部完成为「已完成」，仅部分完成或执行失败为「部分完成」，用户取消或明确不再执行为「已废弃」。
- 回写分事实层与经验层。事实层每次必填：验收/测试流程、实际完成内容、本轮执行边界（覆盖了什么 + 明确未覆盖什么及原因）、过程概述、是否遇到问题、未完成事项、相关文件/结果位置。
- 经验层按触发条件填，本轮真涉及即必填，未涉及标「本轮无」，不得整体省略：架构决策与理由（含被否决方案）、接口/行为契约、根因推理链（遇到问题时）、踩坑与「不要再走的路」、技术约束/铁律（标来源强度）、模块职责演变、残余风险/未验证假设。原因：本计划很可能在版本库之外、随会话易失，这些执行当下才掌握、事后从代码反推不出来的信息若不当场记下，后续更新长期文档时将永久丢失。
- 失败或部分完成后的修复应另开新计划，不修改本计划原文。
- 项目硬约束：本仓库只允许 debug/profile 构建；本地 AI 禁止 release 构建；装机只用 K30 系列且保留用户数据；不得 adb uninstall；settings 是位置寻址数组，新增设置只能追加尾部且受 `kSettingsSlotCount` 布局指纹约束（本次不新增设置槽）；不得在计划/提交信息里写轮次与计划编号。

## 11. 执行结果回写

执行 AI 在完成本计划后，必须在此处写回执行结果，且不得删除或覆盖原计划内容。
若计划被多次执行或多轮反馈，每条结果需带「执行者 + 时间」分隔，依次追加，不覆盖既有记录。

【事实层 · 每次必填】
- 验收/测试流程：本次如何验证该计划已达成（执行 AI 给出可观察、可复跑的步骤与结果）
- 实际完成了什么
- 本轮执行边界：明确写出「本轮覆盖了什么」与「本轮明确未覆盖什么及原因」，不允许留空；无边界限制则写「全量覆盖，无刻意排除」
- 大概执行过程
- 是否遇到问题（有/无 + 简述）
- 是否有未完成事项（含暂缓原因）
- 相关文件或结果位置

【经验层 · 按触发条件填，触发即必填，未触发标「本轮无」】
- 架构决策与理由：本轮涉及新增基类/模块拆分/引入新机制/否决某方案时填。每条用「选择 X 而非 Y，原因是 Z」；被否决方案与否决理由一并记录。
- 接口/行为契约：本轮涉及跨组件协议时填。格式「契约描述 | 约束方向（谁必须遵守）| 破坏后的静默失效表现」。
- 根因推理链：上面「是否遇到问题」为「有」时填。
- 踩坑与「不要再走的路」：本轮有试过但失败/放弃的路径，或发现隐性约束时填。
- 技术约束/铁律：本轮归纳出「必须做/禁止做」的强制结论时填。每条标注【来源：踩坑归纳 / 推测待验】。
- 模块职责演变：本轮有文件新增/拆分/合并或函数语义变化时填。
- 残余风险/未验证假设：本轮有「改了但未真机验证」或「依赖某服务端/平台行为的假设」时填。每条「前提P → 若不成立的后果 → 验证方式」。

---

- 跨轮诊断模式（可选）：若本计划跨多轮执行/返工，在回写区顶部先写一段「当前诊断结论 + 已排除的方向」，后续每轮只追加增量，避免重复读全文。
- 后续若有反馈修改，继续在此区按「执行者 + 时间」追加，不新开文件（除非属于新意图或修复计划）。

### 阶段1（网络层）执行回写 · executor-87a · 2026-12-07

【事实层】
- 验收/测试流程：`flutter test test/eh_igneous_fetch_test.dart --reporter expanded` → 13 个用例全部通过（覆盖计划 §6.6 A 组全部行为；`readStoredEhCookie` 的通用读取用例实际经 `readStoredEhIgneous` 委托，属**间接覆盖**）；`flutter test test/eh_list_page_guard_test.dart test/eh_site_entry_test.dart` → 8 个用例全部通过（EH 网络层/站点回归）；`dart analyze lib` → No issues found（改动前基线同为 0）；`dart analyze lib/network/eh_network/eh_igneous.dart`、`dart analyze lib/network/eh_network/eh_main_network.dart` → No issues found；`dart analyze test` → 12 条既有 issue（均在其它测试文件），`test/eh_igneous_fetch_test.dart` 为 0。
- 实际完成了什么：新建 `lib/network/eh_network/eh_igneous.dart`（`ehIgneousName`、`isUsableEhIgneous`、`igneousValueFromSetCookieHeaders`、`readStoredEhCookie`、`readStoredEhIgneous`、`mergeEhIgneousCandidate`，仅依赖 `network/cookie_jar.dart`）；`eh_main_network.dart` 在 `validateCookies` 后追加 `Future<Res<bool>> fetchIgneous({bool force = false})`（sourceEnabled 门禁 → 已有可用值短路 → ipb 凭据读取 → 仅带 `nw=1` + 两项 ipb 请求 exhentai.org → Set-Cookie/正文/状态判定 → 成功双域落库并 `getCookies(true)` → 异常收敛为 network 错误）；新建 `test/eh_igneous_fetch_test.dart`（自建 `_ReplayAdapter`，不联网）。
- 本轮执行边界：**本轮覆盖**阶段1网络层实现与测试 A；**本轮明确未覆盖**登录链路（`eh_login_page.dart`/`account_webview_login.dart`）、账号页 cookies 区与「刷新 igneous」按钮、翻译、B/C 组测试——按任务书留给阶段2。
- 大概执行过程：先 `git status`/`git diff` 核对 `eh_main_network.dart` 既有未提交改动仅为 post 的 `dioFactoryOverride` 两行并原样保留，再追加 import 与 `fetchIgneous`；实现后新增测试并跑通；首轮 `sourceEnabled=false` 用例因 flutter_test 未 mock SharedPreferences 抛 `SettingsCommitException`，补 `SharedPreferences.setMockInitialValues({})` 后全绿。
- 是否遇到问题：有（测试环境缺 SharedPreferences mock，1 次失败已修复；生产代码无缺陷）。
- 是否有未完成事项：阶段2全部；真机直连 exhentai 换取 igneous（CF/mystery 表现）未验证，沿用计划 §7 第 10 条「部分完成」口径。
- 相关文件或结果位置：`lib/network/eh_network/eh_igneous.dart`、`lib/network/eh_network/eh_main_network.dart:532-639`、`test/eh_igneous_fetch_test.dart`。

【经验层】
- 架构决策与理由：选择「网络层纯函数 + EhNetwork 独立请求路径」，而非复用 `requestWithUri`（后者先落库 Set-Cookie 再判空正文，会把 `mystery` 写进库）；选择显式构造 `Cookie(domain/path)` 逐域写入，而非两次 `saveFromResponseCookieHeader`（后者的 `domain=.exhentai.org` 会让 e-hentai 域写不进去）。
- 接口/行为契约：`ehIgneousName` 必须与页面层 `kEhIgneousCookieName` 一致 | 网络层与页面层共同遵守（网络层不能 import pages，由测试锁定） | 破坏后两处各认一个 cookie 名，静默不同步；`fetchIgneous` 仅成功才落库、失败不写 cookie | 调用方（登录链路/账号页）依赖此语义做提示与身份快照 | 破坏后失败也会写坏 cookie。
- 根因推理链：无（生产代码未出缺陷；测试首败原因为测试进程未提供 SharedPreferences 平台实现）。
- 踩坑与「不要再走的路」：测试调用 `ComicSourcePreferences.setEnabled` 前必须 `SharedPreferences.setMockInitialValues({})`，否则 `SettingsCommitCoordinator` 抛 MissingPluginException 并回滚失败；`eh_list_page_guard_test.dart` 的 `_FixedWire` 不能自定义响应头/记录请求，igneous 用例必须用自建 ReplayAdapter。
- 技术约束/铁律：请求头不得带旧 igneous（否则站点不重签）；成功判据必须同时满足 Set-Cookie 可用值 + 正文非空 + 200；mystery 不落库。【来源：计划 + 本轮实测】
- 模块职责演变：新增网络层纯工具文件 `eh_igneous.dart`；`EhNetwork` 增加主动获取/刷新 igneous 的能力。
- 残余风险/未验证假设：前提「带有效 ipb_member_id + ipb_pass_hash 请求 exhentai.org 即下发可用 igneous」若在真机被 CF 挑战或出口受限，用户仍会得到网络异常/mystery 提示；验证方式：真机登录后手动触发刷新并检查 jar。

### 阶段2（登录链路 + 账号页 + 测试 B/C）执行回写 · executor-87b · 2026-12-07

【事实层】
- 验收/测试流程（可复跑）：
  - `flutter test test/eh_igneous_fetch_test.dart test/eh_igneous_login_flow_test.dart test/eh_cookie_management_test.dart` → **46 项全过**（13 + 8 + 25；`--reporter compact` 显示 `+46: All tests passed!`）。分组：A 组 13（阶段1，未改）、B 组 8、C 组 9（新增）+ 原 A11–A13 16（未改）。
  - 回归 `flutter test test/eh_site_entry_test.dart test/accounts_page_test.dart test/account_webview_login_page_test.dart test/account_cookie_login_persistence_test.dart test/accounts_page_eh_site_switch_test.dart test/eh_igneous_fetch_test.dart` → **62 项全过**。
  - `dart analyze lib` → **No issues found!**
  - `dart analyze test` → 12 条既有 issue（**执行时点**；并行会话后续新增文件使当前为 16 条），**全部在他人测试文件**（`eh_magnet_import_test`、`eh_magnet_queue_test`、`eh_torrent_network_test`×3、`magnet_engine_android_test`、`settings_operation_queue_notification_page_test`×5），本次触碰的 `test/eh_cookie_management_test.dart`、`test/eh_igneous_login_flow_test.dart` 与 `test/eh_igneous_fetch_test.dart` 为 **0 行**。
  - `dart format` 只对本次新建/大改的测试文件与 `eh_cookie_management_view.dart` 执行；其余触碰文件中 `account_webview_login.dart`、`res.dart` 与三个测试文件已 format-clean，`eh_main_network.dart`、`eh_login_page.dart` 是**文件级旧风格**（整文件 format 会连带几十行无关 reformat），**未整文件 format**。
- 实际完成了什么：
  - `account_webview_login.dart`：`collectAndSubmit` 增加可选 `IgneousFetcher? igneousFetcher`（签名 `Future<Res<bool>> Function()`，定义在 `lib/network/res.dart` 末尾），在 `await submit(candidate)` 成功后、`return true` 前 try/catch 调用（失败只吞掉，不改登录结果）；加注释说明「必须在 pop 之前 await 完」的原因。
  - `eh_login_page.dart`：构造新增 `@visibleForTesting IgneousFetcher? igneousFetcher`（默认 null）；State 内 `_fetchIgneous()` 显式判空（不用 `a ?? () => x`）；`_loginWithWebview` 传 `igneousFetcher: _fetchIgneous`；`_submit` 先 `readStoredEhIgneous(..., preferredHost: Uri.parse(network.ehBaseUrl).host)` → `mergeEhIgneousCandidate` 合并 → 合并后 map 作为两域 `replacements` → `persistAccountCookies` 成功后（`finally` 之前）try/catch 调一次 `_fetchIgneous()`。
  - `eh_cookie_management_view.dart`：`_readValues` 的 igneous 改为两域合并读取（`readStoredEhIgneous(_jar, preferredHost: 当前站点 host) ?? ''`）；新增 `_igneousLabel`（空 →「未设置」、`!isUsableEhIgneous` →「受限」、其它原样）；构造新增 `@visibleForTesting IgneousFetcher? igneousFetcher`；igneous 行 trailing 改 `Row(mainAxisSize: min)`（刷新 + 编辑两个 IconButton），busy = `_refreshing || _dialogOpen || isBusy`；新增 `_refreshIgneous()`（门禁 → fetcher/默认 `EhNetwork().fetchIgneous(force: true)` → 有 Scope 时走 `operations.execute(..., operation: 'refreshIgneous')` → 成功时 `if (widget.cookieJar == null) await EhNetwork().getCookies(true)` 并刷新 `_values` + 提示「igneous 已更新」，失败用 `res.errorMessageWithoutNull.tl` 显示，整体 try/catch 兜底提示）。
  - `assets/translation.json`：`zh_TW` / `en_US` 各补 10 条（`刷新 igneous`、`受限`、`igneous 已更新`、`刷新 igneous 失败：@error`、`请先登录 E-Hentai 后再刷新 igneous`、`里站权限或网络出口受限（mystery），请更换网络后重试`、`未获得里站权限（…）`、`获取 igneous 失败（网络或站点异常）`、`获取 igneous 失败：@error`、`漫画源已停用`）。核对了两个语言段的键集差异只剩仓库既有的 4/6 条，本次新增键两段齐全。
  - `test/eh_igneous_login_flow_test.dart`（新）：B1 保留旧值（两域 + 只在另一域）、B4 手填优先、B2 登录成功只触发一次、B3 返回 error / 抛异常都不影响登录且 `takeException()` 为 null、提交失败不触发、手填路径注入替身时整段替换（语义锁定）。
  - `test/eh_cookie_management_test.dart`：新增 `setUp` 固定 `settings[20]='0'`（`_readValues` 依赖当前站点），补 `openCookies` harness、`setIgneous`、`igneousSubtitle` 工具与 C 组 9 项。
- `docs/架构/01-设计意图手册.md` §1.10（账户与头像）：在 EH 行段落补当前行为——表里站切换控件、cookies 区 igneous 两域合并显示/「受限」口径/刷新按钮、登录后自动 best-effort 获取、合并旧值再落库，并写清「有值 / 可用是两个口径、mystery 不落库、fetcher 必须在 pop 前 await 完」三条防回归与代码锚点。
- 本轮执行边界：**本轮覆盖**登录链路（Webview + 手填）的 igneous 保留与 best-effort 获取、账号页两域显示/受限口径/刷新按钮/门禁/窄屏大字、翻译、B/C 组测试与文档回写（含架构手册 §1.10 现状一条）。**本轮明确未覆盖**：① 真机直连 exhentai 换取 igneous（是否有 CF 挑战、mystery 在真实网络下的表现）；② 桌面 Webview2 登录后的自动获取；③ 「刷新 igneous 改动身份快照导致收藏面板判『账号或来源已改变』」的真实表现；④ **真实 `_submit` 手填路径的 best-effort fetcher 触发无自动化覆盖**——`_loginManually` 走 `submitCredentials ?? _submit`，注入替身即整段替换提交，而跑真实 `_submit` 需伪造整条 `validateCookies`（真实 `home.php`）网络链，B 组刻意避开；⑤ `dart analyze` 全仓既有测试 issue 归他人，未处理（数量随并行会话变动，见验收段）。
- 大概执行过程：先核对 `git status`（`eh_main_network.dart`/`eh_login_page.dart` 已是 86 与阶段1 的未提交状态，属预期）→ 改 3 个 lib 文件 → `dart analyze` 定向首轮 2 条（`IgneousFetcher` 未导入、`prefer_if_null_operators`），修完 0 issue → 补翻译并校验 JSON 可解析 → 写 B 组测试并跑通 → 扩 C 组测试（首轮 3 个编译错：缺 `base.dart` 的 `appdata`、`dart:ffi` 与 `dart:ui` 的 `Size` 冲突、`IgneousFetcher` 类型名）修完 25 项全过 → 跑定向 46 项与回归 62 项 → `dart analyze lib` 0、`dart analyze test` 12 条既有（顺手消掉自己引入的 1 条 unused_import）。
- 是否遇到问题：有。均为测试/静态检查侧的编排放错（导入顺序、`Size` 名字冲突、类型可见性），生产代码无缺陷；另外测试文件注释里第一版把「手填路径注入替身不触发 fetcher」写成成功用例，已改名为语义锁定用例并加注释说明真实 `_submit` 由 B1/B4 直测覆盖。
- 是否有未完成事项：有 —— 见下「残余风险」第 1 条（真机），以及待办里登记的 K30 真机验收项。
- 相关文件或结果位置：`lib/pages/online_comic/account_webview_login.dart`（typedef + `collectAndSubmit`）、`lib/pages/online_comic/eh_login_page.dart`（构造 + `_fetchIgneous` + `_submit`）、`lib/pages/accounts/eh_cookie_management_view.dart`（`_readValues`/`_igneousLabel`/`_refreshIgneous`/行 trailing）、`assets/translation.json`、`test/eh_igneous_login_flow_test.dart`、`test/eh_cookie_management_test.dart`。

【经验层】
- 架构决策与理由：
  - 选择「fetcher 注入点收敛到 `EhLoginPage` / `EhCookieManagementView` 的构造参数」，而非给 `AccountConfig`（`comic_source.dart`）加字段：`ehentai.dart:126` 的 `onLogin` 只做导航、不调用 `collectAndSubmit`，从 `AccountConfig` 注入是死字段，还要扩公共契约。
  - 选择「候选无 igneous 时在 EH 侧合并旧值」，而非改 `persistAccountCookies` 默认语义：后者同时服务 nhentai，改默认会造成跨源回归。
  - 选择「`Row(min)` 里并排放刷新 + 编辑两个 IconButton」，而非计划备选的「展开区底部整行 TextButton」：320dp + textScaler 2.0 实测无 overflow（用例锁定），且不额外占一行高度。
  - 选择「有 `AccountOperationScope` 时把刷新包进 `operations.execute(key, ..., operation: 'refreshIgneous')`」，而非只靠本地 `_refreshing`：与账号页其它 EH 操作共用同一门禁，避免刷新与资料加载/重登并发。
- 接口/行为契约：
  - `collectAndSubmit(igneousFetcher:)` 的 fetcher 必须在 `return true` **之前** await 完 | 调用方（`EhLoginPage._loginWithWebview`）负责传对 | 破坏后页面先 `pop(true)`、State 已 dispose，抓取结果无人消费也无人提示（**静默失效**）。
  - `persistAccountCookies` 仍会先删同名再写 | 所有 EH 侧调用方（`_submit`）必须自行合并已有 igneous | 破坏后两域已有可用 igneous 被删除，里站立刻失效，且无报错。
  - `EhCookieManagementView` 的 `_values['igneous']` 是**原始值**（可能为 `mystery`），展示口径由 `_igneousLabel` 决定 | 任何新增展示/复制点必须走同一判定 | 破坏后 `mystery` 原样露出，用户误以为已可用。
  - 刷新路径「注入 `cookieJar` 时不调 `EhNetwork().getCookies(true)`」 | 与 `_editIgneous` 的既有守卫一致 | 破坏后测试用例注入的临时 jar 会顺带刷新全局单例，污染其它用例。
- 根因推理链：无（生产代码未出缺陷）。
- 踩坑与「不要再走的路」：
  - `IgneousFetcher` 这个 typedef **放在 `lib/network/res.dart` 末尾**（不是某个页面文件）：登录页、账号页与 Webview 登录基类都要用同一签名，放页面层会让 `pages/accounts/` 反向依赖 `pages/online_comic/`。`pages/` 内确实存在跨目录 import 的先例（`lib/pages/ai/ai_item_list_page.dart:20-26` import `../online_comic/*_comic_page_v2.dart`），但**不要拿它当理由继续堆跨目录依赖**——纯签名放 `network/` 零成本。
  - `test/eh_cookie_management_test.dart` 原本 `import 'dart:ffi';`（为 `DynamicLibrary`），**加 `Size` 就会与 `dart:ui` 冲突**，必须 `import 'dart:ffi' hide Size;`。
  - 该测试文件原本不 import `base.dart`，用 `appdata.settings[20]` 前必须补 `import 'package:picakeep/base.dart';`。
  - 仓库整体不是 dart format clean（`eh_login_page.dart`、`eh_main_network.dart` 跑 `dart format` 会连带几十行无关 reformat）——**不要对本次只做局部编辑的既有文件整文件 format**，只 format 全新建的文件。
  - B 组不能走真实 `_submit`：它的 `authenticate` 会真实打 `home.php`。真实 `_submit` 的合并语义改用「同序列的纯函数 + `persistAccountCookies` 直测」覆盖（`authenticate` 返回假 token）。
  - 刷新失败提示走 `res.errorMessageWithoutNull.tl`（精确匹配翻译表）：网络层那 4 条是**固定整句**，可随繁中/英文切换；`@error` 插值串（含具体异常文本）**仍不生效**——`tl` 不做参数替换，翻译表也不收每次不同的错误内容。想让它也翻译必须改用 `tlParams`，代价是翻译键里带 `@error` 前缀匹配。
- 技术约束/铁律：
  - 登录成功后必须**先落库凭据、再**获取 igneous，且获取失败不得改变登录结果；`_fetchIgneous()` 不能放进 `finally`（会盖住登录异常）。【来源：计划 + 本轮实现】
  - 账号页 `igneous` 的「有值 / 可用」是两个口径：`hasValue` 管能否复制、`isUsableEhIgneous` 管展示文案，不能互相替代。【来源：本轮实测（`mystery` 有值但不可用）】
  - 刷新成功后必须按「注入 jar 与否」决定是否 `EhNetwork().getCookies(true)`，与编辑路径同守卫。【来源：既有 `_editIgneous` + 本轮实现】
- 模块职责演变：`AccountCookieLoginState.collectAndSubmit` 多了一项「登录成功后的附带凭据获取」职责（best-effort、可选）；`EhLoginPage` 承担「登录时保留已有 igneous」的 EH 专属语义；`EhCookieManagementView` 从「只读展示 + 编辑」变成「展示 + 编辑 + 主动刷新」。
- 残余风险/未验证假设：
  - 前提 P：「有里站权限的账号带 ipb 凭据请求 exhentai.org 一定能拿到可用 igneous」。若不成立（CF 挑战页 / 出口被判定 mystery）→ 用户看到「网络或站点异常」或「mystery 请更换网络」，功能表现为「有按钮但拿不到值」；验证方式：K30 真机登录后点账号页「刷新 igneous」，看 jar 里两域是否出现新值、`mystery` 时是否提示受限。
  - **Webview 路径 fetcher 双触发**：`_loginWithWebview` 传给 `collectAndSubmit` 的 `submit` 就是 `widget.submitCredentials ?? _submit`，默认情况下 `_submit` 内部也会 best-effort 调一次 `_fetchIgneous()`，于是登录**成功**后实际调用两次。`force=false` 时第二次短路（jar 已有可用值）不发请求，代价可忽略；但若**首次失败**（mystery / 网络异常），第二次会照旧发一次请求，登录页多等一轮 8–12s（连接 8s / 接收 12s）。验证方式：真机上用无权限账号走 Webview 登录，计时看是否出现明显停顿；若要收口，可让 `_submit` 只在「非 Webview 入口」触发（需要给 `_submit` 加来源标记）。
  - 前提 P：登录后自动获取在桌面 Webview2 上同样生效。若桌面 Webview 登录路径的 `submit` 时序不同 → 可能只在移动端生效；验证方式：Windows 桌面 Webview 登录后看账号页 igneous 是否自动出现。
  - 前提 P：刷新 igneous 会改变 `galleryIdentitySnapshot`，收藏面板可能提示「账号或来源已改变」。若用户频繁刷新 → 收藏面板误判；当前只在登录时与手动刷新时触发（无后台定时），风险可接受；验证方式：收藏操作后点刷新，再试收藏/取消。
  - `dart analyze test` 的既有 issue 属他人文件，本次未修（如实记录；数量随并行会话新增文件变动）。

### 审查修复轮 · executor-87b · 2026-12-07

独立审查结论「需修复（生产代码无缺陷，1 条验收断言缺失 + 回写/覆盖补强）」，全部 8 项已处理。

【事实层】
- 验收/测试流程（可复跑，本轮实测结果）：
  - `flutter test test/eh_igneous_fetch_test.dart test/eh_igneous_login_flow_test.dart test/eh_cookie_management_test.dart` → **46 项全过**（13 + 8 + 25）。
  - 回归 `flutter test test/eh_site_entry_test.dart test/accounts_page_test.dart test/account_webview_login_page_test.dart test/account_cookie_login_persistence_test.dart test/accounts_page_eh_site_switch_test.dart` → **49 项全过**。
  - `dart analyze lib` → **No issues found!**
  - `dart analyze test` → **16 条**，全部在他人测试文件（`eh_download_options_test`×3、`eh_magnet_import_test`、`eh_magnet_seed_sheet_test`、`eh_magnet_queue_test`、`eh_torrent_network_test`×3、`magnet_engine_android_test`、`settings_operation_queue_notification_page_test`×6）；本次触碰的三个测试文件 0 行。
  - `dart format --set-exit-if-changed` 对 `res.dart` / `eh_cookie_management_view.dart` / `account_webview_login.dart` / 三个测试文件 → **0 changed（已 format-clean）**。
- 实际完成了什么（逐项对应审查意见）：
  1. **must-fix｜§7-3 第 4 个断言**：`test/eh_igneous_fetch_test.dart` 成功用例追加「切到里站后后续请求带新 igneous」——`settings[20]='1'` → `await net().getCookies(true)` → 断言 `net().cookiesStr` 与 `net().galleryHeaders('https://exhentai.org/g/1/abc/')['Cookie']` 均含 `igneous=abc123`。两条都断言，不只查一个字段。
  2. **should-fix 1｜B 组手填用例注释**：改为「合并语义由 B1/B4 覆盖；真实 `_submit` 手填路径的 best-effort fetcher 触发受 `submitCredentials ?? _submit` 整段替换限制，**无自动化覆盖**」，并在 §11「本轮明确未覆盖」第 ④ 条同步记录。
  3. **should-fix 2｜双触发风险**：§11 残余风险新增一条，写明 Webview 路径 fetcher 会调两次、`force=false` 时第二次短路不发请求、**首次失败会重复一轮 8–12s 请求**、以及收口方案（给 `_submit` 加来源标记）。**未改代码**（属性能取舍，不是缺陷，需真机计时后再定）。
  4. **should-fix 3｜刷新失败提示走翻译**：`_showMessage(res.errorMessageWithoutNull.tl)`——网络层那 4 条固定整句可随繁中/英文切换；`@error` 插值串仍不生效，已在 §11 踩坑段标注原因。
  5. **should-fix 4｜`IgneousFetcher` 挪到 `lib/network/res.dart` 末尾**：`account_webview_login.dart` 删定义、`eh_cookie_management_view.dart` 去掉 `../online_comic/account_webview_login.dart` 的跨目录 import，两个页面改用 `network/res.dart` 的版本；§11 里错误的先例引用已改为真实先例 `lib/pages/ai/ai_item_list_page.dart:20-26`，并写明「不要拿先例当理由继续堆跨目录依赖」。
  6. **should-fix 5｜架构手册**：`docs/架构/01-设计意图手册.md` §1.10（账户与头像）补 EH 行当前行为（表里站切换、cookies 区 igneous 两域合并显示/「受限」/刷新按钮、登录后自动获取、合并旧值再落库）+ 三条防回归 + 代码锚点。§11「未覆盖」清单已移除该项（P2 已完成）。
  7. **should-fix 6｜§11 措辞三处**：①format 说法改为「`account_webview_login.dart`、`eh_cookie_management_view.dart`、`res.dart` 与三个测试文件已 format-clean；`eh_main_network.dart`、`eh_login_page.dart` 属文件级旧风格，未整文件 format」（已用 `dart format --set-exit-if-changed` 实测确认，只有后两个文件会变）；②`readStoredEhCookie` 覆盖改为「A5 经 `readStoredEhIgneous` 委托的**间接覆盖**」；③`dart analyze test` 标注「12 条为执行时点；并行会话后续新增文件使当前为 **16 条**」。
  8. **should-fix 7｜重跑**：见上「验收/测试流程」全部实测数字。
- 本轮执行边界：**本轮覆盖**审查提出的 1 条 must-fix 与 7 项 should-fix（含 1 处 typedef 迁移、1 处提示走翻译、1 处架构文档补写）；**本轮明确未覆盖**：双触发的**代码**收口（保留为真机计时前的已知取舍）、以及阶段2原有未覆盖项（真机 / 桌面 Webview2 / 身份快照 / `_submit` fetcher 无自动化）。
- 是否遇到问题：无（所有改动一次通过；`dart analyze lib` 执行中一度出现 `lib/jm_speed_main.dart` 的 2 条 info——那是并行会话 17:15 新建的未跟踪文件，与本轮无关，其再次 analyze 时已消失）。
- 相关文件或结果位置：`lib/network/res.dart`（typedef 新位置）、`lib/pages/online_comic/account_webview_login.dart`、`lib/pages/accounts/eh_cookie_management_view.dart`、`test/eh_igneous_fetch_test.dart`、`test/eh_igneous_login_flow_test.dart`、`docs/架构/01-设计意图手册.md` §1.10。

【经验层】
- 架构决策与理由：选择「把 `IgneousFetcher` 放到 `network/res.dart`」而非留在 `account_webview_login.dart`：签名只依赖 `Res`，放网络层零成本，能消掉 `pages/accounts/` → `pages/online_comic/` 的反向依赖；页面层跨目录 import 的先例（`ai_item_list_page.dart`）存在但不应被当作扩张理由。
- 接口/行为契约：`IgneousFetcher` 的唯一定义点是 `network/res.dart` | 网络层与页面层共同遵守 | 破坏后多处各写一份签名，任一处改动（如改成带 `force` 参数）会静默不同步。
- 根因推理链：无（本轮无缺陷，只有覆盖与表述问题）。
- 踩坑与「不要再走的路」：判定「某文件是否 format-clean」不能靠印象，用 `dart format --output=none --set-exit-if-changed <files>` 一次给出准确名单（本轮据此纠正了上一轮把 `account_webview_login.dart` 误列为「旧风格」的说法）。
- 技术约束/铁律：验收断言必须落到**用户可见链路**上——只断言 jar 与 `net().igneous` 快照不足以证明「后续请求真带上了这个值」，必须再断言请求头（`cookiesStr` / `galleryHeaders`）。【来源：本轮审查踩坑归纳】
- 模块职责演变：`network/res.dart` 除 `Res`/`ResErrorCode` 外，兼作跨层共享**函数签名**（`IgneousFetcher`）的落点。
- 残余风险/未验证假设：同阶段2（真机 / 桌面 / 身份快照 / 双触发耗时）；新增一条：`@error` 插值类失败提示仍不随语言切换。
