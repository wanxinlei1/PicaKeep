import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/comic_source/js_source/search_option_list.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/storage_handlers.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/custom_source_order.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/js_comic_page.dart';
import 'package:picakeep/pages/online_comic/js_source_webview_login.dart';
import 'declarative/bindings.dart';
import 'search_query.dart';
export 'search_query.dart';


import 'built_in/picacg.dart';
import 'built_in/jm.dart';
import 'built_in/ehentai.dart';
import 'built_in/nhentai.dart';
// 第十八轮新增在线源。
import 'built_in/pixiv.dart';
import 'built_in/komiic.dart';

typedef SearchQuerySession = Future<Res<List<BaseComic>>> Function(int page, {bool refresh});

typedef LoginHandler = Future<Res<bool>> Function(
  String username,
  String password,
);

typedef LogoutHandler = FutureOr<void> Function();

typedef ReloginHandler = Future<Res<bool>> Function();

typedef AccountInfoLoader = Future<Res<List<AccountInfoItem>>> Function();

typedef OnlineSearchLoader = Future<Res<List<BaseComic>>> Function(
  String keyword,
  int page,
  String option,
);

typedef OnlineComicPageBuilder = Widget Function(BaseComic comic);

/// 源级别的封面/图片请求头钩子。返回 `null` 表示该源不需要自定义请求头,
/// 消费端应回退到裸 `NetworkImage`。picacg / jm 不实现它(保持 `null`),
/// ehentai 等需要 Cookie/Referer/User-Agent 鉴权的源在源注册时填上。
typedef ImageHeadersBuilder = Map<String, String>? Function(BaseComic comic);

/// 源级别的「作者页」构造钩子：由 ID 直跳区的输入构造**App 内的作者页**。
///
/// 与 [OnlineComicPageBuilder] **同形**（都吃一个轻量 BaseComic、都返回 Widget），
/// 因为这两个入口消费的是同一份输入：搜索页 ID 直跳区里那个 `cleanId`。
/// 差别只在语义——`comicPageBuilder` 是"这个 id 是作品 id"，
/// `authorPageBuilder` 是"这个 id 是作者 uid"。
///
/// 为什么需要"并排两个入口"：纯数字输入**无法区分**作品 id 与作者 uid
/// （Pixiv 两者都是数字），任何启发式猜测都必然误判，所以两个入口同时给出、
/// 由用户自己选 —— 与既有"四个源并排、用户自己选"的形态一致。
///
/// 为什么钩子返回 Widget 而不是 URL：本轮的产品决策是 **App 内打开**
/// （用户明确要求），页面由源自己提供；UI 只负责"点一下把页面 push 上去"，
/// 不知道也不需要知道页面长什么样（写死 `if (source == pixiv)` 会让"加一个源"
/// 变成"改搜索页"）。
typedef OnlineAuthorPageBuilder = Widget Function(BaseComic comic);

class ComicSource {
  ComicSource.named({
    required this.key,
    required this.name,
    this.account,
    this.favoriteData,
    this.searchPageData,
    this.comicPageBuilder,
    this.authorPageBuilder,
    this.imageHeadersBuilder,
    this.imageProviderBuilder,
    this.requiresLogin = true,
    this.sourceDataPath,
    this.onDataLoaded,
    this.idMatcher,
    Map<String, dynamic>? data,
  }) : data = data ?? <String, dynamic>{};

  /// Installed definitions remain available for accounts and offline records.
  static final List<ComicSource> sources = <ComicSource>[];
  static final ValueNotifier<int> availabilityChanges = ValueNotifier<int>(0);

  /// 只表示「已启用」；UI 是否显示还要看 [isListed]，来源列表请用 [listedSources]。
  static List<ComicSource> get availableSources =>
      sources.where((source) => source.isEnabled).toList(growable: false);
  bool get isEnabled =>
      ComicSourceSettings.fromSettings(appdata.settings).isEnabled(key);

  /// 仅表示「是否应在来源列表中显示」，不影响网络/下载的 [isEnabled] 语义。
  bool get isListed =>
      ComicSourceSettings.fromSettings(appdata.settings).isSourceListed(key);

  /// UI 列表用的来源集合：已启用且应显示。
  static List<ComicSource> get listedSources => availableSources
      .where((source) => source.isListed)
      .toList(growable: false);
  int get onlineGeneration => _onlineGeneration;
  int _onlineGeneration = 0;

  /// Called only after the authoritative preferences have persisted.
  static void notifyAvailabilityChanged([String? sourceKey, bool invalidateOnline = true]) {
    for (final source in sources) {
      if (invalidateOnline && (sourceKey == null || source.key == sourceKey)) {
        source._onlineGeneration++;
      }
    }
    availabilityChanges.value++;
  }

  static ComicSource requireOnline(String key) {
    final source = require(key);
    if (!source.isEnabled) throw StateError('漫画源已停用：${source.name}');
    return source;
  }

  static List<ComicSource> get builtIn =>
      <ComicSource>[picacg, jm, ehentai, nhentai, pixiv, komiic];

  static Future<void> init() async {
    sources
      ..clear()
      ..addAll(builtIn);
    await _loadCustomSources();
    for (final source in sources) {
      await source.loadData();
    }
  }

  static Future<void> _loadCustomSources() async {
    await DeclarativeSources.load();
    // JS 自定义源（与声明式源并存）。装载只读索引与 .data，不建引擎。
    try {
      await JsSources.load(
        dataPath: Directory(App.dataPath),
        initJs: await rootBundle.loadString('assets/js_source/init.js'),
      );
    } catch (error, stack) {
      // JS 源装载失败不能拖垮整个源列表（老用户必须照常启动）。
      Log.error('JS源', '装载失败：$error\n$stack');
    }
    // 把「JS 源索引变化」通知接到上面的刷新上：导入链路只认识 JsSources，
    // 装完 / 卸完发一次通知，来源列表就能立刻同步，不必等用户重启应用。
    // ⚠️ 必须在 refreshJsSourceRegistrations() 之前挂好，否则本次启动之后的
    // 首次导入仍然空转（这正是真机「导完源不重启不生效」的根因）。
    bindJsSourceIndexCallback();
    // 注册已安装的 JS 源（详情页由 JsComicPage 承接）。
    refreshJsSourceRegistrations();
  }

  /// JS 源详情页入口：`comicPageBuilder` 同步而首次建引擎要 await，故用 FutureBuilder
  /// 承接；引擎已建时直接渲染，初始化失败给**带原因**的错误页而不是白屏。
  ///
  /// 公开：历史重开等**不走 ComicSource 注册表**的入口也要按 jsKey 直接构造详情页。
  ///
  /// ## 为什么错误页不再只写「JS 源初始化失败」
  ///
  /// 引擎取不到有三种真相：源没装、这个引擎跑不了这个源、这次没建起来。一句
  /// 「初始化失败」既说不出病因，也给不出出路——用户只能反复重进同一页。
  /// 现在由 `acquireJsRuntime` 归因，错误页展示原因 + 可执行出路。
  static OnlineComicPageBuilder jsComicPageBuilderFor(String jsKey) => (comic) =>
      FutureBuilder<JsRuntimeOutcome>(
        future: acquireJsRuntime(jsKey),
        builder: (context, snapshot) {
          final runtime =
              snapshot.data?.runtimeOrNull ?? JsSources.runtimes[jsKey];
          if (runtime == null) {
            return Scaffold(
              appBar: AppBar(),
              body: snapshot.connectionState == ConnectionState.waiting
                  ? const Center(child: CircularProgressIndicator())
                  : Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          jsRuntimeFailureMessage(snapshot.data),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),
            );
          }
          return JsComicPage(runtime, comic.id);
        },
      );

  /// JS 源的账号配置：把账号页的登录/登出转接到源自己的 `account.*` 能力。
  ///
  /// 挂上 [AccountConfig] 后该源会自动出现在账号页（`accounts_page` 按
  /// `source.account != null` 列源），不需要改账号页本身。
  ///
  /// 登录成功必须镜像 `data['token']`：`isLoggedIn` 只读这个键
  /// （见 [ComicSource.isLoggedIn]），而 JS 源自己的登录态存在
  /// `js_sources/<key>.data` 的 `account` 键里，两套存储不互通。
  ///
  /// ## 三种登录方式的分工
  ///
  /// venera 的 `account` 对象可能声明其中任意组合：
  /// - `login(user, pwd)`：账密登录 → [AccountConfig.login]；
  /// - `loginWithWebview`：网页登录 → [AccountConfig.onLogin]（打开 WebView，
  ///   每次页面标题变化回调源的 `checkStatus(url, title)`，命中即调
  ///   `onLoginSuccess()` 收尾）。这也是绕过 Cloudflare 的唯一可靠路径；
  /// - `loginWithCookies`：粘贴 cookie，**本轮不实现**（元信息已留存）。
  ///
  /// [AccountConfig.supportsPasswordLogin] 必须如实反映 `login` 是否存在：
  /// nhentai 这类源只有网页登录，若登录页照旧渲染账密表单，用户必然撞上
  /// 「不支持账密登录」——那是入口错了，不是登录失败。
  static AccountConfig _jsAccountConfig(String jsKey) {
    final prefixedKey = jsSourceKeyOf(jsKey);

    /// 调源自己的 account 方法；源没实现该方法时返回 null。
    ///
    /// ## 为什么必须把「引擎取不到」与「源没这个方法」分开
    ///
    /// 两条路过去都返回 null，于是调用方（`login` 的兜底分支）只能猜：它先问
    /// `account.login` 在不在，再问 `loginWithWebview` 在不在——而这两个探测
    /// 同样会因引擎取不到而返回 false，最终落进最后一句「该源不支持账号密码
    /// 登录」。**对一个只是引擎没起来的源，这是彻底错误的结论**：用户明明知道
    /// 自己有一阵能登（紳士漫畫就是账密源），现在却被告诉"这个源不支持密码登录"，
    /// 自然会去猜"是不是没登录的问题"。
    ///
    /// 所以这里把「引擎取不到」抛成带原因的异常，由 `login` 分支如实呈现。
    Future<Object?> callAccount(String method,
        [List<Object?> args = const []]) async {
      final runtime = await requireJsRuntime(jsKey);
      final path = 'account.$method';
      if (!runtime.host.hasPath('__jsSource', path)) return null;
      runtime.beginOperation();
      // callPath 静态返回 Object?，但源的 async 方法给的是 Promise，
      // 用 Future.sync 解包（与 runtime_ops.dart 的做法一致）。
      return Future<Object?>.sync(
          () => runtime.host.callPath('__jsSource', path, args));
    }

    /// 登录成功后把本地登录态写进源数据（账密与网页登录共用）。
    ///
    /// 只写 `token` / `name`：`account` 键留给源自己（它可能是 [user, pwd]，
    /// 也可能根本没有——网页登录的凭据在 CookieJar 里）。网页登录若写进假密码，
    /// 源下次读 `loadData('account')` 会拿到一个不存在的账密。
    Future<void> mirrorLoggedIn({required String name}) async {
      final source = ComicSource.find(prefixedKey);
      if (source == null) return;
      source.data.remove('unverifiedCookies');
      source.data['name'] = name;
      source.data['token'] = 'logged_in';
      await source.saveData();
    }

    // 安装期登记的账号能力。这是**纯内存索引读取**（不建引擎），所以放在启动路径
    // 上也安全；但它对老版本装的源是 null（索引里没这个字段）。
    //
    // 这里不现探：本方法由 `refreshJsSourceRegistrations` 在启动路径上对每个已装源
    // 调用一次，为 30 个源逐个建引擎不可接受。老源的真实声明由
    // [accountCapabilityFor] 在用户打开它的登录入口时补上（只建那一个源的引擎）。
    final declared = JsSources.index[jsKey]?.account;

    // ⚠️ `AccountConfig` 里的回调必须读 `ComicSource.sources` 上**当前那一条**
    // [ComicSource] 的 `account`，不能闭包捕获构造时的那一份：
    // `refreshJsSourceRegistrations` 会 remove 后重新 add 同名源（装/卸源、搜索选项
    // 变化都会触发），旧实例上的配置就成了孤儿。登录页拿着新实例去提交，走的却是
    // 旧闭包，界面上什么都没发生——这类「点了没反应」最难查。
    // `late final` 让它在**第一次真正调用时**才绑定，那时注册表已经稳定。
    late final AccountConfig config;
    config = AccountConfig(
      login: (username, password) async {
        // 只有在源真的声明了 `account.login` 时才会有登录页把账密交过来（判据在
        // `buildLoginFormPlan`）。万一别的入口绕过它推了一份账密，这里如实说明是
        // 「入口不对」，而不是把它当成一次登录失败——这正是「误报不能账号密码
        // 登录」那句话的出处，现在它只在真正走错入口时才会出现。
        final registeredLogin = ComicSource.find(prefixedKey)?.account?.login;
        if (registeredLogin != null && !identical(registeredLogin, config.login)) {
          return const Res.error('该源不支持账号密码登录');
        }
        final Object? result;
        try {
          result = await callAccount('login', [username, password]);
        } on JsRuntimeUnavailableException catch (error) {
          // 引擎都取不到时，绝不能落到下面「该源不支持账号密码登录」的结论去：
          // 那是**入口判断**的答案，不是**故障**的答案。用户会以为自己的源不支持
          // 密码登录，其实只是引擎没起来（最常见的是源版本与安装记录不一致，
          // 重装即可恢复）。这里原样把病因与出路交给登录页。
          return Res.error(error.userMessage);
        } catch (error) {
          // 源的 login 抛异常时统一转成 Res.error，与其它失败路径契约一致。
          return Res.error('登录失败：$error');
        }
        if (result == null) {
          // 到这里说明源**没有** `account.login` 方法（调用被 hasPath 挡掉），
          // 或者源的 login 明确返回了 null。两种情况要分开说：前者是入口不对，
          // 后者才真是登录失败。
          if (!await _jsSourceHasAccountMethod(jsKey, 'login')) {
            if (await _jsSourceHasAccountMethod(
                jsKey, 'loginWithWebview')) {
              return const Res.error('该源不支持账号密码登录，请改用网页登录');
            }
            return const Res.error('该源不支持账号密码登录');
          }
          return const Res.error('登录失败：源没有返回结果，请检查账号密码或网络');
        }
        final source = ComicSource.find(prefixedKey);
        if (source != null) {
          source.data['account'] = <String>[username, password];
        }
        // 显示名一律用输入的账号名：源的 login 成功返回值不可靠
        // （jm.js 固定返回 "ok"），比「账号: ok」有意义。
        await mirrorLoggedIn(name: username);
        return const Res(true);
      },
      logout: () async {
        try {
          // wnacg 1.0.6 的 logout 仅异步删除 Cookie，宿主会等整份 jar 清空。
          // 为此冷启动引擎反而会在 init 中联网刷新域名。其它版本保留源回调。
          final localOnly = jsKey == 'wnacg' &&
              JsSources.index[jsKey]?.version == '1.0.6';
          if (!localOnly) await callAccount('logout');
        } catch (error) {
          // 源的 logout 失败不能让本地登录态卡死：断网时必须仍能退出。
          LogManager.addLog(
            LogLevel.warning,
            'JS源',
            '$jsKey 的 logout 调用失败，仍清空本地登录态：$error',
          );
        } finally {
          // 无论源侧成功与否，本地登录态一律清空——否则用户没有入口可解。
          final source = ComicSource.find(prefixedKey);
          if (source != null) {
            source.data.remove('token');
            source.data.remove('name');
            source.data.remove('account');
            source.data.remove('unverifiedCookies');
            await source.saveData();
          }
        }
      },
      infoItems: () async {
        final source = ComicSource.find(prefixedKey);
        final name = source?.data['name']?.toString() ?? '';
        return Res(<AccountInfoItem>[
          if (name.isNotEmpty) AccountInfoItem(title: '账号', value: name),
        ]);
      },
      // 静态字段：安装期登记过的元信息（纯内存索引读取，不建引擎，可放在启动
      // 路径上）。新装源与已重装源走这条快路径，登录页第一帧就显示正确表单。
      // 老源这里是 null —— 它只是「还不知道」，不代表「没有」，所以真正判断登录
      // 方式必须走下面的解析器，不能只看这两个字段。
      supportsPasswordLogin: declared?.hasLogin ?? true,
      webviewLoginUrl: (declared?.webviewUrl ?? '').isEmpty
          ? null
          : declared!.webviewUrl,
      // 下面两项是「用什么方式登录」的**权威**判断依据，在用户点登录时临场解析：
      //   - 新装的源：索引里有安装期登记的元信息，同步拿到，不建引擎；
      //   - 老源：索引里没有，由 [accountCapabilityFor] 建一次引擎现探（并缓存）。
      // 为什么不在构造时就定死：构造发生在启动路径上，那时不能建引擎（30 个源
      // 逐个建引擎 = 启动卡死），老源的能力此刻根本无从得知，只能猜。过去就是猜
      // 「有账密登录」，导致只声明网页登录的源（如 ehentai.js 只有
      // `loginWithWebview`）在老安装上只弹出账密表单，网页登录入口直接消失。
      resolveAccountCapability: () => accountCapabilityFor(jsKey),
      // 网页登录的实际打开动作。这里拿得到「本次解析出的 URL」，因此不挂
      // `onLogin`——两个入口（账号页、详情页「去登录」）都已改为「先解析能力、
      // 再调这里」，同时挂两套等价入口只会让语义分裂。
      openWebviewLogin: (context, capability) => _openJsWebviewLogin(
        context,
        jsKey: jsKey,
        url: capability.webviewUrl ?? '',
        sourceName: JsSources.index[jsKey]?.name ?? jsKey,
        onLoggedIn: () => mirrorLoggedIn(
            name: JsSources.index[jsKey]?.name ?? jsKey),
      ),
    );
    return config;
  }

  /// 该 JS 源是否声明 `comic.enableTagsTranslate`（详情页标签区据此决定翻不翻）。
  ///
  /// 纯内存读索引、不建引擎：调用点在详情页的 build 路径上，不能为一次布尔判断
  /// 建引擎。索引里没有这一位（老版本装的源 / 源没声明）→ false，即显示原文，
  /// 与 venera 的缺省值一致；用户重装该源后自动变准。
  ///
  /// [prefixedKey] 是注册进 `ComicSource` 的 `custom_js_<key>` 形态
  /// （页面拿到的 `sourceKey` 就是它）；也接受裸 jsKey，方便运行期直接查。
  static bool jsTagsTranslateEnabledFor(String prefixedKey) {
    final jsKey = prefixedKey.startsWith('custom_js_')
        ? prefixedKey.substring('custom_js_'.length)
        : prefixedKey;
    return JsSources.index[jsKey]?.enableTagsTranslate ?? false;
  }

  /// 源**实际声明**的账号能力；索引里有安装期元信息时直接返回，没有才现探。
  ///
  /// ## 为什么可以在这里建引擎
  ///
  /// 调用方只有两类，都不在启动路径上：
  /// 1. 用户点某个源账号行的「登录」（`accounts_page._openLogin`）——只为**这一个**
  ///    源建引擎，量级与真正发起一次登录/搜索相同，不会拖慢启动；
  /// 2. `AccountConfig` 里那几个登录方式解析器（`resolveAccountCapability` 等），
  ///    也只在用户操作时才被调到。
  ///
  /// 「老源真实声明」之所以要走这条路，是因为安装期登记的能力只对**装源之后**的
  /// 安装生效；用户设备上那些旧版本装的源，索引里根本没有 `account` 字段。
  ///
  /// 探测失败时**不返回 null**，而是返回 [JsAccountCapability.maybe] 的保守估计
  /// （`observed == false`）：调用方据此既能继续给出可点的登录入口，也能知道
  /// 「这不是源的声明，是猜的」。
  static Future<JsAccountCapability> accountCapabilityFor(String jsKey) {
    final record = JsSources.index[jsKey];
    final declared = record?.account;
    final installedAtMs = record?.installedAt.millisecondsSinceEpoch ?? 0;
    final cached = _jsCapabilityProbes[jsKey];
    // 同一次安装才复用缓存：重装（installedAt 变）后源的能力声明可能完全变了，
    // 沿用旧结果会让用户装了新版本仍看到上一版的登录入口。
    //
    // ⚠️ 快路径判定必须在查缓存**之前**，而且要和缓存走同一个口径：
    //   1. 缓存先看——否则「老源现探成功」的结果会被下一次调用丢掉，又建一次引擎；
    //   2. 再看索引里登记的能力——**即使缓存里已经有同一次安装的失败探测结果**。
    //      失败探测常发生在源还没装载完成时（启动初期、引擎初始化超时），它的结论
    //      是「读不到」；而索引里那份是安装期读源真实声明得到的，是权威事实。
    //      过去这里先查缓存，导致一次瞬时失败把「已知的能力」按整次进程盖住：
    //      登录页此后一律显示「暂时读不到该源的登录方式」。这不报错、不崩，只是
    //      静态地给出错误结论——最难查的那一类。
    if (cached != null && cached.installedAtMs == installedAtMs) {
      return cached.future;
    }
    // 权威事实（安装期登记，纯内存索引读取，不建引擎）：新装源与已重装源的常态。
    if (declared != null) return Future<JsAccountCapability>.value(declared);
    final probe = _probeJsAccountCapability(jsKey);
    final entry = _JsCapabilityProbe(installedAtMs, probe);
    _jsCapabilityProbes[jsKey] = entry;
    // 只有「真的读到源声明」（observed）才留在缓存里：同一源第二次进登录页不再
    // 建引擎。猜测结果必须丢掉，否则一次临时失败（引擎正忙 / 初始化超时）会让
    // 这个源在此后整个进程里都停在猜测上，再也没有机会探到真实能力。
    // 两个回调都要传：只传 onValue 会把探测错误变成「未处理异常」。
    unawaited(probe.then<void>((capability) {
      if (!capability.observed && identical(_jsCapabilityProbes[jsKey], entry)) {
        _jsCapabilityProbes.remove(jsKey);
      }
    }, onError: (Object _, StackTrace __) {
      if (identical(_jsCapabilityProbes[jsKey], entry)) {
        _jsCapabilityProbes.remove(jsKey);
      }
    }));
    return probe;
  }

  /// jsKey → 运行期探测结果（连同探测时的安装标识）。只有 `observed == true`
  /// 的结果会留下条目（见 [accountCapabilityFor]）。
  ///
  /// 为什么是内存缓存而不是写回 installations.json：写回要重写整份索引，而探测
  /// 发生在启动之后、用户操作时，属于「顺手省下一次引擎重建」的优化，不是持久
  /// 化契约；索引里那份仍由「重新安装该源」负责变准。进程重启丢掉无损——引擎
  /// 首次使用时本来也要重建。
  static final Map<String, _JsCapabilityProbe> _jsCapabilityProbes =
      <String, _JsCapabilityProbe>{};

  /// 重新安装 / 重试之前必须丢掉的能力探测缓存。
  ///
  /// ## 为什么需要它（登录页两个按钮都要用）
  ///
  /// [accountCapabilityFor] 的缓存命中优先于**重新探测**，而对「安装期登记了
  /// `account`，但那份声明是坏的」的源（典型：`Setting not found` 的 jm / wnacg，
  /// 用户第一次装到的是坏版本），缓存里存的正是那份坏声明。用户重装之后若不丢缓存，
  /// 登录页下次仍会拿旧结果——重装按钮看起来「没起作用」，用户会以为重装也修不好。
  ///
  /// ⚠️ 只影响内存缓存：索引里那份权威声明由「重新安装」负责改写（`installedAt`
  /// 变了缓存本来也会失效，这里兜住 `installedAt` 恰好相同的边界）。
  static void forgetJsAccountCapabilityCache(String jsKey) {
    _jsCapabilityProbes.remove(jsKey);
  }

  /// 探测源的账号能力全貌（**只读结构，不读函数本体**）。
  ///
  /// 与安装期的 `JsSources.install` → `_readAccountCapability` 同一套读法：
  /// 用 `hasPath` 判断「某个成员是不是函数」，用 `readPath` 只取值类型字段
  /// （url / fields / registerWebsite）。**不能整包 `readPath('account')`**：
  /// `checkStatus` / `onLoginSuccess` 是 JS 函数，flutter_qjs 会转成无法序列化的
  /// `_JSFunction`。
  ///
  /// 全程吞异常：源写错 `account`（模板里的 `account = null`）只该得到「这个源
  /// 没有登录能力」，不该把整个登录入口搞崩。
  ///
  /// 会建一次引擎（`JsSources.runtimeFor` 首次调用才建），因此**只能**由
  /// [accountCapabilityFor] 在用户操作路径上调。
  ///
  /// ## 为什么取引擎走 `acquireJsRuntime` 而不是直接调 `runtimeFor`
  ///
  /// 探测失败时登录页要回答的**不是一个布尔值，而是「为什么」**：源没装、源文件
  /// 被清理、设置声明与安装记录不一致、语法超出引擎、还是这次引擎没建起来。
  /// `runtimeFor` 把这一切压成 `null`，于是过去登录页只能说「暂时读不到该源的
  /// 登录方式」——用户不知道该重试还是该重装，也不知道看着的是故障还是源真没声明。
  /// 归因层（`load_outcome.dart`）是这套判断的唯一出口，这里只把它的结论**原样**
  /// 装进 [JsAccountCapability.maybe]：文案与「能否重试」都不在这里再加工，否则
  /// 同一个坏源在登录页与详情页会是两种说法。
  static Future<JsAccountCapability> _probeJsAccountCapability(
      String jsKey) async {
    // 索引里登记过 `account` 能力吗？探测失败时用它缩小猜测范围：没登记过就
    // 说明该源本就没有账号对象，不该凭空造一个网页登录入口。
    final declaresAccount =
        JsSources.index[jsKey]?.declaredCapabilities.contains('account') ??
            false;
    final outcome = await acquireJsRuntime(jsKey);
    if (outcome is! JsRuntimeReady) {
      LogManager.addLog(
        LogLevel.warning,
        'JS源',
        '$jsKey 的引擎取不到，无法探测登录能力：${jsRuntimeFailureMessage(outcome)}',
      );
      // 两句话都来自归因层：病因+出路整句给用户看，「能否重试」决定登录页给
      // 「重试」还是「重新安装此源」，两处口径必然一致。
      return JsAccountCapability.maybe(
        declaresAccount: declaresAccount,
        unavailableReason: jsRuntimeFailureMessage(outcome),
        canRetry: jsRuntimeOutcomeCanRetry(outcome),
      );
    }
    final runtime = outcome.runtime;
    // 探测是一轮「用户操作」：不重置宿主预算会沿用上一次操作累计的调用数与计时，
    // 源初始化较慢时第一次探测就可能被误判「超预算」。
    runtime.beginOperation();
    final host = runtime.host;
    bool has(String path) =>
        host.hasPath('__jsSource', 'account.$path') == true;
    // ⚠️ `read('')` 读的是 `account` 本身，必须走不带点的分支：`readPath` 是直接
    // 拼 `globalThis.<global>.<path>`，传 `''` 会拼出 `globalThis.__jsSource.account.`
    // （末尾多一个点），JS 报 `SyntaxError: expecting field name`。曾经这里抛错被
    // 下面的 catch 吞成「探测失败」，于是回退成 `JsAccountCapability.maybe()`
    // （hasLogin=true、无 webviewUrl），只声明网页登录的源永远弹账密表单。
    Object? read(String path) => host.readPath('__jsSource',
        path.isEmpty ? 'account' : 'account.$path');

    try {
      final rawAccount = read('');
      // `account` 可能是 null（源明确写了不支持登录），此时整份能力为「没有」。
      // 注意这里读的是原始值而不是 hasPath：`hasPath` 只认函数，而 `account`
      // 是对象。
      if (rawAccount == null) return const JsAccountCapability();
      String? text(Object? value) {
        final s = value == null ? '' : '$value'.trim();
        return s.isEmpty ? null : s;
      }

      final rawFields = read('loginWithCookies.fields');
      final fields = rawFields is List
          ? [
              for (final f in rawFields)
                if (f is String && f.trim().isNotEmpty) f.trim(),
            ]
          : const <String>[];

      final capability = JsAccountCapability(
        hasLogin: has('login'),
        webviewUrl: text(read('loginWithWebview.url')),
        hasWebviewCheckStatus: has('loginWithWebview.checkStatus'),
        hasWebviewOnLoginSuccess: has('loginWithWebview.onLoginSuccess'),
        cookieFields: fields,
        hasCookieValidate: has('loginWithCookies.validate'),
        registerWebsite: text(read('registerWebsite')),
        // 这是读源真实声明得到的，不是猜的。
        observed: true,
      );
      LogManager.addLog(
        LogLevel.info,
        'JS源',
        '$jsKey 的登录能力探测完成：'
            'login=${capability.hasLogin}、'
            'webview=${capability.webviewUrl != null}、'
            'cookies=${capability.hasCookies}',
      );
      return capability;
    } catch (error) {
      // 引擎建起来了但读路径失败（源实例被源自己改坏 / 执行超时）。
      //
      // 这类失败**不在归因层里**：引擎已经就绪，坏的是"读 account 这一下"，可能
      // 是源的 account 写成了会抛错的 getter，也可能是一次执行超时。重试确实可能
      // 好，所以 canRetry 保持缺省的 true；但病因要说清楚，不能笼统说「读不到」。
      LogManager.addLog(
          LogLevel.warning, 'JS源', '$jsKey 探测登录能力失败：$error');
      return JsAccountCapability.maybe(
        declaresAccount: declaresAccount,
        unavailableReason: 'JS 源引擎已就绪，但读取它的登录声明时出错（该源可能写坏了自己的 account）',
        canRetry: true,
      );
    }
  }

  /// 运行期探测：源实例上有没有某个 `account.<method>`。
  ///
  /// **只在用户点登录时**调用（会建一次引擎，不能放进渲染/注册路径）。
  static Future<bool> _jsSourceHasAccountMethod(
      String jsKey, String method) async {
    try {
      final runtime = await JsSources.runtimeFor(jsKey);
      return runtime?.host.hasPath('__jsSource', 'account.$method') ?? false;
    } catch (error) {
      LogManager.addLog(
          LogLevel.warning, 'JS源', '$jsKey 探测 account.$method 失败：$error');
      return false;
    }
  }

  /// JS 源的网页登录：打开源的登录页，由源自己的 `checkStatus` 判定登录成功。
  ///
  /// ## 为什么用 `AppWebview` + 轮询，而不是内置源的 `collectAndSubmit`
  ///
  /// `collectAndSubmit` 强绑 [AccountLoginSite] 枚举（只有 ehentai / nhentai 两个
  /// 分支：按固定域名抓固定 cookie 名、按固定标题判断），JS 源是任意站点，
  /// 硬塞一个假枚举只会让判定逻辑错乱。而 JS 源**自带**判定规则：
  ///   `checkStatus(url, title) -> boolean`（如 nhentai 是 `url === base`），
  /// 所以这里只做通用的事：把 webview 的 URL/标题喂给源，源说成了就成了。
  ///
  /// ## 轮询与收尾
  ///
  /// `AppWebview` 只在**标题变化**时回调，登录成功的判定条件往往是 URL 而非标题
  /// （nhentai 是跳回首页），标题可能不变 —— 所以额外每 400ms 主动读一次当前
  /// URL+标题再喂给 `checkStatus`。判定成功 → 调 `onLoginSuccess()`（源的登录后
  /// 处理，如 EH 把论坛 cookie 复制到 exhentai）→ 写本地登录态 → 关闭窗口。
  static Future<void> _openJsWebviewLogin(
    BuildContext context, {
    required String jsKey,
    required String url,
    required String sourceName,
    required Future<void> Function() onLoggedIn,
  }) async {
    if (!context.mounted) return;
    // 先建引擎：checkStatus / onLoginSuccess 都要在源自己的实例上执行。
    final outcome = await acquireJsRuntime(jsKey);
    if (!context.mounted) return;
    if (outcome is! JsRuntimeReady) {
      // 原文案固定「JS 源初始化失败」，对"源没装 / 引擎不支持语法"这类确定性
      // 缺失是误导（用户会一直重试）。这里按 [jsRuntimeFailureMessage] 如实说。
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${jsRuntimeFailureMessage(outcome)}，无法网页登录')),
      );
      return;
    }
    final runtime = outcome.runtime;
    await Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute(
        builder: (_) => JsSourceWebviewLoginPage(
          runtime: runtime,
          url: url,
          sourceName: sourceName,
          onLoggedIn: onLoggedIn,
        ),
      ),
    );
  }

  static void _restoreWnacgAccount(ComicSource source) {
    final data = source.data;
    if (data['token'] == 'logged_in' &&
        data['account'] == null &&
        (data['name']?.toString() ?? '').isEmpty &&
        JsSources.dataOf('wnacg')['account'] == null) {
      data.remove('token');
      data['unverifiedCookies'] = true;
    }
  }

  /// 把「JS 源索引变化」通知接到本类的注册表刷新上。
  ///
  /// ## 为什么必须有这根接线
  ///
  /// `JsSources.install()` / `JsSources.remove()` 在索引提交之后会调用
  /// [JsSources.onIndexChanged]，但那个 static 回调过去**从来没有人赋值**，
  /// 永远是 null → 导入链路（`foundation` 层的 `VeneraImportService`）装上的 JS 源
  /// 要等用户重启应用才出现在来源列表里。真机表现为「刚导完一批源，匹配全部提示
  /// 来源未启用 / 不可用」，而重启一次（走 [init] → [_loadCustomSources]）就正常——
  /// 差别只在于重启这次会把回调挂上、并在装载末尾同步刷新一次。
  ///
  /// 导入链路只认识 `JsSources`，不认识本类（反向 import 会成环），所以只能由
  /// 本类在装载时把 [refreshJsSourceRegistrations] 挂过去。
  ///
  /// ## 幂等与生命周期
  ///
  /// 只是把一个 static 函数指针指向本类的静态方法：重复赋值无副作用，[init]
  /// 被多次调用也安全。回调同步执行且只读内存索引，不会建引擎。
  static void bindJsSourceIndexCallback() {
    JsSources.onIndexChanged = refreshJsSourceRegistrations;
  }

  /// 重新注册全部 JS 源（装/卸源后调用，免重启）；已存在 key 跳过、不重建运行时。
  static void refreshJsSourceRegistrations() {
    // 已占用的显示名：内置源 + 先注册的自定源。逐个注册时累加，保证
    // 「后注册的同名源」能拿到后缀。
    final takenNames = <String>{
      for (final source in builtIn) source.name,
    };
    for (final jsKey in JsSources.index.keys) {
      final prefixedKey = 'custom_js_$jsKey';
      if (sources.any((s) => s.key == prefixedKey)) {
        // 已注册过：名字已定，把它计入占用，免得后面同名的新源抢不到后缀。
        final existing = sources.firstWhere((s) => s.key == prefixedKey);
        takenNames.add(existing.name);
        continue;
      }
      final displayName = resolveCustomSourceDisplayName(
        JsSources.index[jsKey]!.name,
        takenNames: takenNames,
      );
      takenNames.add(displayName);
      sources.add(ComicSource.named(
        key: prefixedKey,
        name: displayName,
        // JS 源的登录态存在 JsSources 自己的存储里（`account` 键），
        // 而 [isLoggedIn] 只看 `data['token']`，两者当前不互通：置 true 会让该源
        // 永久停在「未登录」，用户没有入口可解。声明的 `account` 能力只表示
        // 「支持登录」、不等于「必须登录」，故与声明式源一致——没有显式声明
        // 就按不需要登录处理，登录与否交给 JS 源自身（isLogged/account 数据）判断。
        requiresLogin: false,
        account: _jsAccountConfig(jsKey),
        // 旧版 wnacg 的自由粘贴/网页登录只检查首页可达，匿名标记没有身份依据。
        // 只在读入时降级，不删 jar，不影响有账号记录的账密登录和其它源。
        onDataLoaded: jsKey == 'wnacg' ? _restoreWnacgAccount : null,
        // 网络收藏：源声明了 `favorites` 就挂 [FavoriteData]，网络收藏页的
        // `favoriteData != null` 筛选会自动把它列出来（页面一行不用改）。
        favoriteData: jsFavoriteDataFor(jsKey, displayName),
        comicPageBuilder: jsComicPageBuilderFor(jsKey),
        searchPageData: SearchPageData(
          loadPage: (keyword, page, option) async {
            // 取不到引擎时抛带原因/出路的异常：搜索结果页原样展示它的
            // `userMessage`，而不是过去那句只有「初始化失败」四个字的 StateError。
            final runtime = await requireJsRuntime(jsKey);
            // 无游标的兼容入口只知道单个 option 值：按「单值兜底实参」发，
            // 与改动之前完全一致（`'mr'` → `['mr']`；空选项 → 空数组）。
            final result = await runtime.search(
                keyword,
                jsOptions: option.isEmpty ? const <Object?>[] : <Object?>[option],
                page: page);
            if (result == null) throw StateError('JS 源 $jsKey 搜索失败');
            return Res<List<BaseComic>>(result.comics,
                subData: result.maxPage);
          },
          // 源在 `search.optionList` 里声明的选项组（排序 / 分类 / 语言…）。
          //
          // 取数优先级见 [jsOptionGroupsOf]：索引声明 → 运行期探测缓存 → 空。
          optionGroups: jsOptionGroupsOf(jsKey),
          // 单值兼容层：`searchOptions` + `defaultOption` 是**内置源**的契约
          // （picacg/jm 那种「一排排序按钮 + 一个默认值」），JS 源的多组走
          // `optionGroups`。这里从第一组派生一份，让仍只认单值的老入口
          // （历史记录回放、收藏的搜索词）也能拿到可用的选项。
          //
          // 多条声明时**不给默认值**：多组的默认值无法压成一个字符串，
          // 硬塞第一条会让源收到一个它没期望的组合。
          searchOptions: jsSingleOptionViewOf(jsKey).options,
          defaultOption: jsSingleOptionViewOf(jsKey).defaultOption,
          // 多组路径的实参构造点。`buildJsSearchArguments` 按组顺序拼出
          // venera 要的 `string[]`；源没有声明任何组时返回 null，改走单值兜底。
          createSession: (query) {
            final arguments =
                buildJsSearchArguments(jsOptionGroupsOf(jsKey), query.jsOptions);
            return (page, {bool refresh = false}) async {
              final runtime = await requireJsRuntime(jsKey);
              final List<Object?> wire;
              if (arguments != null) {
                wire = arguments;
              } else if (query.option.isEmpty) {
                wire = const <Object?>[];
              } else {
                wire = <Object?>[query.option];
              }
              final result = await runtime.search(query.effectiveKeyword,
                  jsOptions: wire, page: page);
              if (result == null) throw StateError('JS 源 $jsKey 搜索失败');
              return Res<List<BaseComic>>(result.comics,
                  subData: result.maxPage);
            };
          },
        ),
      ));
    }
    // 移除已卸载的源；其运行时已由 JsSources.remove 释放。
    final alive = {
      for (final jsKey in JsSources.index.keys) 'custom_js_$jsKey',
    };
    sources.removeWhere(
        (s) => s.key.startsWith('custom_js_') && !alive.contains(s.key));

    // 按用户保存的顺序重排已注册的 JS 自定源（108 计划）。
    //
    // ## 为什么在注册表这一层排，而不是只排两个页面
    //
    // `sources` 是**全局**注册表，搜索源列表 / 探索页 tab / 收藏源选择 / 账号页
    // 都从它取顺序。用户点「排序自定源」时理解的是「自定源的显示顺序」，若只在
    // 漫画源页 / 账号页生效，他去搜索页会发现还是安装顺序——同一份设置在不同
    // 页面表现不同，比不提供排序更困惑。所以在注册表层直接排好，页面只消费结果。
    //
    // 页面里仍会再过一遍 [CustomSourceOrder.apply]：那是防御，挡
    // `refreshJsSourceRegistrations` 之外的注册路径（声明式源热注册、测试宿主
    // 直接往 `sources` 塞源），保证即使没走本函数，两页也按同一份顺序显示。
    //
    // ## 只动 JS 自定源
    //
    // `keyOf` 对内置源与声明式源返回 null，[CustomSourceOrder.apply] 会把这些
    // 条目**原样留在原位**：内置源的顺序是产品硬约束，声明式源是另一条链路，
    // 都不该被这个排序按钮影响。
    applyCustomSourceOrderToRegistrations();
  }

  /// 按用户保存的顺序**原地重排**已注册的 JS 自定源。
  ///
  /// * 内置源 / 声明式源位置不动，只重排 `custom_js_*` 子集；
  /// * **原地写回**（逐位 `sources[i] = ...`）而不是换一个新 List：`sources` 被
  ///   多处持有引用（`listedSources`、页面、后台任务都直接读它），换实例会让
  ///   那些引用继续看到旧顺序；
  /// * 只改元素次序，不增删条目、不碰任何源对象的状态，所以正在进行的下载 /
  ///   收藏 / 阅读不受影响（它们持有源对象本身，不是下标）。
  ///
  /// 公开给「排序自定源」页：用户拖动松手后调它让全局注册表立刻生效；
  /// 启动与装/卸源路径由 [refreshJsSourceRegistrations] 末尾调用，天然覆盖。
  static void applyCustomSourceOrderToRegistrations() {
    final ordered = CustomSourceOrder.apply(
      sources,
      (source) => jsKeyOfSourceKey(source.key),
    );
    assert(ordered.length == sources.length,
        '自定源排序只能重排、不能增删条目（${ordered.length} != ${sources.length}）');
    for (var i = 0; i < ordered.length && i < sources.length; i++) {
      sources[i] = ordered[i];
    }
  }

  static ComicSource? find(String key) {
    for (final source in sources) {
      if (source.key == key) {
        return source;
      }
    }
    return null;
  }

  // ── JS 源搜索选项组：运行期探测 + 缓存 ────────────────────────────────────
  //
  // ## 为什么是「探测 + 缓存」而不是「装源时写进索引」
  //
  // 搜索页要在**首帧**就画出选项组，不能等引擎（30 个源逐个建引擎会卡死启动），
  // 所以理想形态是装源时把 `search.optionList` 的元信息落进索引。那需要给
  // `JsSourceRecord` 增字段并迁移索引，超出「多组选项渲染」这次改动的范围，
  // 所以这里用等价做法：**第一次取某个源时探一次、结果按源缓存**（同一进程内
  // 只建那一次引擎），探到后 [ComicSource.availabilityChanges] 自增让搜索页重建。
  //
  // 与「每次渲染都读」的关键区别：搜索页 rebuild 很频繁，不缓存的实现会每帧
  // 都去问一次。缓存键带上 `installedAt`，重装同名源（改动过 optionList）时
  // 自动失效。
  static final Map<String, _JsOptionGroupProbe> _jsOptionGroupProbes = {};
  static final Map<String, List<SearchOptionGroup>> _jsOptionGroups = {};

  /// 取某 JS 源的选项组（同步）。注册与渲染路径都调它。
  ///
  /// ## 取数优先级：索引声明 → 运行期探测缓存 → 空
  ///
  /// 1. **索引里的 `declaredSearchOptions`**：装源时采集、老源由
  ///    [upgradeLegacyJsSearchOptions] 补写。这是权威来源，**首帧直接可读**，
  ///    冷启动零成本——搜索页每次进入都调，绝不能在这一步建引擎。
  /// 2. 运行期探测缓存：索引里没有（老源还没升级完）时的过渡结果，让用户在
  ///    本次会话就能看到选项，不必等下次启动。
  /// 3. 都没有 → 空列表，UI 降级成「没有自定义选项」（不崩、不阻塞搜索）。
  static List<SearchOptionGroup> jsOptionGroupsOf(String jsKey) {
    final declared = JsSources.index[jsKey]?.declaredSearchOptions;
    if (declared != null && declared.isNotEmpty) {
      return _translateOptionGroups(
          jsKey, SearchOptionDeclaration.toOptionGroups(declared));
    }
    return _translateOptionGroups(
        jsKey, _jsOptionGroups[jsKey] ?? const <SearchOptionGroup>[]);
  }

  /// 把选项组里的**源声明文案**（组标题 + 每个选项的显示文本）过一遍该源的
  /// `translation` 表，与 venera `search_page.dart:531/539` 的 `.ts(sourceKey)` 同口径。
  ///
  /// 只翻译展示层：`SearchOption.value`（真正传给源的参数）原样保留——翻译表
  /// 的键是英文**显示文本**，值可能是 `&sort=...` 这类查询串，绝不能动。
  /// 没有翻译表时直接返回原列表，不为每个源构造一份新对象。
  static List<SearchOptionGroup> _translateOptionGroups(
      String jsKey, List<SearchOptionGroup> groups) {
    if (groups.isEmpty || JsSources.index[jsKey]?.translations == null) {
      return groups;
    }
    return [
      for (final group in groups)
        SearchOptionGroup(
          label: JsSources.translateSourceText(jsKey, group.label),
          type: group.type,
          options: <String, String>{
            for (final entry in group.options.entries)
              entry.key: JsSources.translateSourceText(jsKey, entry.value),
          },
          defaultValue: group.defaultValue,
        ),
    ];
  }

  /// 某 JS 源**能不能登录**（索引级判据，纯内存，不建引擎）。
  ///
  /// 网络收藏入口用它做前置：收藏是账号维度的数据，不能登录的源即便声明了
  /// `favorites`，挂上 [FavoriteData] 也只会得到一个点进去就报「未登录」的空标签页
  /// （venera 那边同样不给登录入口的源，也没有网络收藏可看）。
  ///
  /// ## 为什么分三态
  ///
  /// 索引里「知道多少」决定了能不能下结论（与 `JsSourceRecord.account` 的注释一致）：
  ///
  /// 1. `record.account` 是**观测到**的（`observed == true`）→ 用精确声明
  ///    [JsAccountCapability.canLoginAnything]（账密 / 网页 / Cookie 三者并集）；
  /// 2. 索引里没有账号元信息（老版本装的源）→ 退回能力位：安装期的 `account` 能力位
  ///    与账号元信息是**同一次探测**写下的（见 `JsSources.install` 的
  ///    `capabilityNames`），所以「能力位里有 `account`」是「那次安装时源确实有
  ///    account 对象」的明确证据，按**乐观**处理（能登录）。误杀一个真能登录的源
  ///    比多显示一个入口更糟：前者用户连入口都进不去，完全没出路；
  /// 3. `JsAccountCapability.unknown()`（探测还没跑过 / 彻底失败）→ 它的 `observed`
  ///    恒为 false，**天然走第 2 条**的能力位兜底，不会被当成「确定不能登录」——
  ///    区分「不知道」与「明确没有」正是这个判据的要点。
  ///
  /// 索引里查不到这条记录时返回 false：本函数只服务「索引里的源」，而
  /// [jsFavoriteDataFor] 的调用方（[refreshJsSourceRegistrations]）本就按
  /// `JsSources.index` 遍历，这种输入不会出现；没有源自然也没有网络收藏入口。
  ///
  /// ## 与登录入口判据的关系
  ///
  /// 账号页 / 漫画源页的 `sourceHasLoginEntry`（`lib/pages/accounts/`）读的是同一份
  /// 索引证据，唯一分歧在「未知」的默认值：那边一律给入口（怕用户没有出路），这里
  /// 按能力位判。两处语义要一起看，不要各写第三套判据。
  ///
  /// ⚠️ 本函数在**启动路径**（[refreshJsSourceRegistrations]）上被调用，必须纯内存：
  /// 不能调 [accountCapabilityFor]（那会为几十个源各建一个 JS 引擎，拖垮启动）。
  static bool jsSourceCanLogin(String jsKey) {
    final record = JsSources.index[jsKey];
    if (record == null) return false;
    final capability = record.account;
    // `observed == true` 才是「源实际声明过」的结论；`unknown()` / `maybe()`
    // 都是未观测，交给能力位兜底。
    if (capability != null && capability.observed) {
      return capability.canLoginAnything;
    }
    return record.declaredCapabilities.contains('account');
  }

  /// 某 JS 源的网络收藏数据；源没有可用的 `favorites` 能力时返回 null。
  ///
  /// ## 判定顺序（四步，与 `JsSourceRecord.favorites` 的注释一致）
  ///
  /// 0. **不能登录**（[jsSourceCanLogin] 为 false）→ 返回 null：收藏是账号维度的
  ///    数据，没有登录入口的源不该有网络收藏入口。这一步放在最前面，与登录入口
  ///    判据同源（都读安装索引里的能力位），保证「没有登录入口」与「没有网络收藏
  ///    入口」不会各说各话；
  /// 1. 索引里**有**结构且 `canList == true` → 直接按它组装（正常路径）；
  /// 2. 索引里**有**结构但 `canList == false` → 明确没有可用收藏方法，返回 null；
  /// 3. 索引里**没有**结构（老版本装的源）→ 按能力位给**乐观声明**：能力位声明了
  ///    `favorites` 就把 `loadComics` / `loadNext` 都当存在，先挂上入口。真正调用
  ///    时若源没实现，`JsFavoritesRuntime` 会返回「未实现」，用户看到的是明确原因
  ///    而不是「这个源根本没有网络收藏这个入口」——后者对老源是不可恢复的
  ///    （用户不会想到要重装）。
  ///
  /// ## 为什么这里不建引擎
  ///
  /// 本方法在 [refreshJsSourceRegistrations] 里被调用，那是启动路径上的同步代码；
  /// 为几十个源各建一个 JS 引擎会把启动拖垮。函数本体在第一次打开收藏页时才
  /// 按固定路径现调（见 `js_source/favorite_data.dart` 的 `buildJsFavoriteData`）。
  static FavoriteData? jsFavoriteDataFor(String jsKey, String title) {
    if (!jsSourceCanLogin(jsKey)) return null;
    final record = JsSources.index[jsKey];
    final declaredCapabilities = record?.declaredCapabilities;
    final declaresFavorites =
        declaredCapabilities != null && declaredCapabilities.contains('favorites');
    final declaration = record?.favorites ??
        (declaresFavorites
            ? const JsFavoritesDeclaration(
                hasLoadComics: true,
                hasLoadNext: true,
                hasLoadFolders: true,
                hasAddOrDelFavorite: true,
              )
            : const JsFavoritesDeclaration());
    if (!declaration.canList) return null;
    final prefixedKey = jsSourceKeyOf(jsKey);
    return buildJsFavoriteData(JsFavoriteDataSpec(
      jsKey: jsKey,
      title: title,
      declaration: declaration,
      // 停用的源不应该真的发请求：网络收藏页虽然自己会拦 `isEnabled`，但停用
      // 状态的判断属于「源能力」的一部分，放这里后它也覆盖批量下载等旁路。
      enabled: () => ComicSource.find(prefixedKey)?.isEnabled ?? true,
      onAllFolderIdResolved: (id) {
        // 记下源自己声明的「全部收藏」folder id（ehentai `-1` / jm `0`）。
        // 只用来写日志：真正的值由 favorite_data.dart 内部的记忆表维护，
        // FavoriteData.allFavoritesId 是 final，装不下运行期才发现的值。
        Log.info('JS源', '$jsKey 的「全部收藏」folder id 是 $id');
      },
    ));
  }

  /// 探测某 JS 源的选项组；结果进缓存并通知页面重建。失败返回空列表（不抛）。
  ///
  /// [onlyIfMissing] 为 true 时，已经探过的源直接复用缓存（搜索页每次进入都会
  /// 调一次，不必重复建引擎）。
  ///
  /// 探到结果会**顺手写回索引**（`JsSources.recordSearchOptions`），这样下次
  /// 冷启动 `jsOptionGroupsOf` 直读索引、首帧就有，不必再建引擎。这也是
  /// [upgradeLegacyJsSearchOptions] 之外的**增量补数据**路径：用户第一次点开
  /// 某个源时就把它补上，而不必等全量升级跑完。
  static Future<List<SearchOptionGroup>> probeJsOptionGroups(String jsKey,
      {bool onlyIfMissing = true}) {
    final installedAt =
        JsSources.index[jsKey]?.installedAt.millisecondsSinceEpoch ?? 0;
    final cached = _jsOptionGroupProbes[jsKey];
    if (cached != null && cached.installedAtMs == installedAt) {
      return cached.future;
    }
    final probe = _readJsOptionGroups(jsKey).then((groups) async {
      if (groups.isEmpty) return groups;
      _jsOptionGroups[jsKey] = groups;
      // 写回索引：失败只记日志（内存结果仍然可用），下次冷启动再补。
      await JsSources.recordSearchOptions(
          jsKey, SearchOptionDeclaration.fromGroups(groups));
      // 注册表里的 `optionGroups` 是注册时快照的，索引变了要让它重建一次。
      sources.removeWhere((source) => source.key == 'custom_js_$jsKey');
      refreshJsSourceRegistrations();
      availabilityChanges.value++;
      return groups;
    });
    _jsOptionGroupProbes[jsKey] =
        _JsOptionGroupProbe(installedAt, probe);
    return probe;
  }

  static Future<List<SearchOptionGroup>> _readJsOptionGroups(
      String jsKey) async {
    final JsSourceRuntime? runtime;
    try {
      runtime = await JsSources.runtimeFor(jsKey);
    } catch (error) {
      Log.warning('JS源', '$jsKey 建引擎时抛错，搜索选项按空处理：$error');
      return const [];
    }
    if (runtime == null) return const [];
    try {
      // ⚠️ 只读 `search.optionList` 这一个值：整包读 `search` 会把 `load` 函数
      // 读回来（_JSFunction，无法序列化），而且源可能把 search 写成 getter，
      // 必须只访问一次。
      final raw = runtime.host.readPath('__jsSource', 'search.optionList');
      return SearchOptionDeclaration.toOptionGroups(
          SearchOptionDeclaration.fromJs(raw));
    } catch (error) {
      Log.warning('JS源', '$jsKey 读取搜索选项声明失败：$error');
      return const [];
    }
  }

  /// 仅测试用：清空选项组探测缓存（内存里的组与在途探测）。
  @visibleForTesting
  static void resetJsOptionGroupCacheForTesting() {
    _jsOptionGroupProbes.clear();
    _jsOptionGroups.clear();
    JsSources.onSearchOptionCachesReset = _clearJsOptionGroupCaches;
  }

  /// 清空本类的两处选项组缓存（供 `JsSources` 的测试接缝回调）。
  static void _clearJsOptionGroupCaches() {
    _jsOptionGroupProbes.clear();
    _jsOptionGroups.clear();
  }

  /// 把上层缓存清理接到 `JsSources` 的测试接缝上。
  ///
  /// `JsSources.resetSearchOptionProbesForTesting` 要清两处缓存：它自己的
  /// 「探过没有」记录，和这里的选项组。前者无法反向 import 后者所在的文件
  /// （会成环），所以走回调注入。
  ///
  /// ⚠️ Dart 静态字段**懒初始化**：这个字段只有在第一次被读到时才执行初始化，
  /// 所以不能指望 `init()` 顺序——测试里每次 `resetSearchOptionProbesForTesting`
  /// 都会重新把回调指过来（见 [resetJsOptionGroupCacheForTesting]）。
  static final bool _searchOptionCacheWired = () {
    JsSources.onSearchOptionCachesReset = _clearJsOptionGroupCaches;
    return true;
  }();

  /// 仅用于让 [_searchOptionCacheWired] 的副作用被读一次（避免未使用告警）。
  static bool get searchOptionCacheWired => _searchOptionCacheWired;

  /// 把 JS 源的多组选项降级成**单值契约**（`searchOptions` + `defaultOption`）。
  ///
  /// ## 为什么需要这份降级
  ///
  /// `SearchPageData.searchOptions` 是内置源的老契约：一排互斥选项 + 一个默认值
  /// （picacg 的「最新/最热」、jm 的排序）。JS 源真正要用的是 [SearchPageData.optionGroups]
  /// （多组、每组独立），但**仍有老入口只认单值**（历史回放、收藏的搜索词），
  /// 它们不知道 `optionGroups` 的存在。
  ///
  /// 所以这里从**第一组**派生一份单值视图：
  /// - 只有一组声明 → 选项全部转过去，默认值取该组的 `effectiveDefault`；
  /// - 多组声明 → 选项转第一组的，**默认值留空**：多组的默认值压不成一个
  ///   字符串，硬塞第一条会让源收到它没期望的组合（venera 的 `search.load`
  ///   按位置消费，错位就查错分类）。
  ///
  /// 组为空时返回空 `searchOptions`，UI 不渲染选项块（降级，不崩）。
  static ({List<SearchOption> options, String defaultOption})
      jsSingleOptionViewOf(String jsKey) {
    final groups = jsOptionGroupsOf(jsKey);
    if (groups.isEmpty) {
      return (options: const <SearchOption>[], defaultOption: '');
    }
    final first = groups.first;
    final options = <SearchOption>[
      for (final entry in first.options.entries)
        SearchOption(label: entry.value, value: entry.key),
    ];
    // 只有一组时才能给出可靠的默认值（多组的默认值无法合并成一个字符串）。
    final defaultOption = groups.length == 1 && options.isNotEmpty
        ? (first.defaultValue is String
            ? first.defaultValue as String
            : options.first.value)
        : '';
    return (options: options, defaultOption: defaultOption);
  }

  /// 全量补数据：给索引里**没有** `searchOptions` 的 JS 源逐个现探并写回索引。
  ///
  /// ## 与「按需探测」的关系
  ///
  /// 日常路径是**按需**的：用户在搜索页选中某个 JS 源时，
  /// [probeJsOptionGroups] 只探那一个源、顺手写回索引（见其文档）。用户装了
  /// 30 个源但常用 3 个，就没必要为另外 27 个各建一次引擎。
  ///
  /// 本方法是**可选的全量预热**：一次性把所有老源补齐，适合用户主动触发
  /// （例如「刷新源信息」）。**不要放在 app 启动路径上自动跑**：
  /// `flutter_qjs` 的引擎建在 UI isolate，25+ 个源连续初始化会把首帧后的界面
  /// 卡住数秒。
  ///
  /// ## 幂等与容错
  ///
  /// 已有声明的源直接跳过（重装会换 `installedAt` 并重写声明，不需要重探）；
  /// 单个源探测失败只跳过它，不影响其它源，也不写空结果——下次还能再试。
  static Future<void> upgradeLegacyJsSearchOptions() async {
    final pending = <String>[
      for (final entry in JsSources.index.entries)
        // 已有声明 → 不重复探测。
        if (entry.value.declaredSearchOptions.isEmpty) entry.key,
    ];
    // ⚠️ 这里**不能**用 `declaredCapabilities.contains('search')` 过滤：
    // 那是安装期能力探测的结果，老版本装的源可能根本没有这个字段（能力探测本身
    // 就是后来才加的），用它把关等于把最需要升级的老源全排除掉。探不到
    // `optionList` 的源会在 `groups.isEmpty` 时被跳过，代价只是一次引擎初始化。
    for (final jsKey in pending) {
      // 探测成功时 `probeJsOptionGroups` 自己会写回索引，这里不重复写。
      await probeJsOptionGroups(jsKey, onlyIfMissing: false);
    }
    if (pending.isNotEmpty) refreshJsSourceRegistrations();
  }

  /// 把探测到的选项组落到索引（内存 + 磁盘），并让注册表按新索引重建。
  static Future<void> recordSearchOptionsForTesting(String jsKey,
          List<SearchOptionGroup> groups) =>
      JsSources.recordSearchOptions(
          jsKey, SearchOptionDeclaration.fromGroups(groups));

  static ComicSource require(String key) {
    final source = find(key);
    if (source == null) {
      throw StateError('ComicSource not found: $key');
    }
    return source;
  }

  final String key;
  final String name;
  final AccountConfig? account;
  final FavoriteData? favoriteData;
  final SearchPageData? searchPageData;
  final OnlineComicPageBuilder? comicPageBuilder;

  /// 可选:「作者页」构造钩子。默认 `null`，此时搜索页不为该源渲染
  /// 「打开作者页」入口（其它源保持既有行为，不受本钩子影响）。
  /// 目前只有 pixiv 声明它。
  final OnlineAuthorPageBuilder? authorPageBuilder;

  /// 可选:源级别封面/图片请求头钩子。默认 `null`,消费端回退裸 `NetworkImage`。
  final ImageHeadersBuilder? imageHeadersBuilder;
  final ImageProvider Function(String url)? imageProviderBuilder;
  final bool requiresLogin;
  final String? sourceDataPath;
  final FutureOr<void> Function(ComicSource source)? onDataLoaded;

  /// 可选:ID 直跳正则。搜索页检测到输入文本匹配时，建议列表出现「打开漫画」条目。
  /// 匹配后搜索页将文本传给 [comicPageBuilder]（前缀剥离由源自行处理）。
  final RegExp? idMatcher;


  final Map<String, dynamic> data;

  /// 同一实例正在进行的保存任务；null 表示空闲。
  Future<void>? _saveTask;

  /// 本轮保存期间是否又发生了新修改（需要再写一轮）。
  bool _saveAgain = false;

  String get filePath => sourceDataPath ?? '${App.dataPath}${Platform.pathSeparator}comic_source'
      '${Platform.pathSeparator}$key.data';

  /// 文件写入接缝：默认写 [filePath]，测试可替换为受控实现。
  @visibleForTesting
  Future<void> Function(String path, String contents) writeDataFile =
      _writeDataFile;

  static Future<void> _writeDataFile(String path, String contents) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsString(contents, flush: true);
  }

  bool get isLoggedIn {
    final token = data['token']?.toString() ?? '';
    return token.isNotEmpty;
  }

  Future<void> loadData() async {
    final file = File(filePath);
    if (!await file.exists()) {
      await onDataLoaded?.call(this);
      return;
    }
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) {
        data
          ..clear()
          ..addAll(
              decoded.map((key, value) => MapEntry(key.toString(), value)));
      }
    } catch (error, stackTrace) {
      LogManager.addLog(
        LogLevel.error,
        'ComicSource',
        key.startsWith('custom_')
            ? 'Custom source account data could not be loaded'
            : 'Failed to load $key data: $error\n$stackTrace',
      );
    }
    await onDataLoaded?.call(this);
  }

  /// 保存源数据，并在返回时保证"调用者此前的修改已经落盘"。
  ///
  /// 同一实例的并发调用共享同一个保存任务：保存期间发生的调用**不会提前返回**，
  /// 而是等待包含自己这次修改的最后一轮写入结束；任一轮写入失败都会把错误传播给
  /// 本轮所有等待者，并释放任务状态以便重试。数据格式与文件位置保持不变。
  Future<void> saveData() {
    final pending = _saveTask;
    if (pending != null) {
      // 保存进行中：登记"还有新修改"，等待当前任务把这一轮补写完。
      _saveAgain = true;
      return pending;
    }
    // 占位必须早于序列化/调用 writer，避免同步异常清理后又挂回失败任务。
    final completer = Completer<void>();
    _saveTask = completer.future;
    unawaited(_runSaveLoop().then<void>(
      (_) => completer.complete(),
      onError: completer.completeError,
    ));
    return completer.future;
  }

  Future<void> _runSaveLoop() async {
    try {
      do {
        _saveAgain = false;
        // jsonEncode 在 await 之前同步取快照，保证写出的正是本轮的数据。
        await writeDataFile(filePath, jsonEncode(data));
      } while (_saveAgain);
    } finally {
      // 失败或完成后都释放任务状态，使后续保存可以重新开始（可重试）。
      _saveTask = null;
      _saveAgain = false;
    }
  }

  Future<Res<bool>> reLogin() async {
    final handler = account?.reLogin;
    if (handler == null) {
      return const Res.error('No relogin handler');
    }
    return handler();
  }
}

/// 一条账号能力探测缓存：探测时的安装标识 + 探测结果。
///
/// 带 [installedAtMs] 是为了让缓存跟着「这一次安装」失效：重装同一 key 的源之后
/// 能力声明可能完全变了，沿用旧结果会让用户装上修好的新版本仍看到上一版的登录
/// 入口。用安装时间而不是版本号，是因为版本号可以不改（手工装同一份文件）。
class _JsCapabilityProbe {
  const _JsCapabilityProbe(this.installedAtMs, this.future);

  /// `JsSourceRecord.installedAt` 的毫秒时间戳；源不在索引里时为 0。
  final int installedAtMs;

  final Future<JsAccountCapability> future;
}

class AccountConfig {
  const AccountConfig({
    required this.login,
    this.logout,
    this.reLogin,
    this.infoItems,
    this.onLogin,
    this.registerWebsite,
    this.allowReLogin = true,
    this.supportsPasswordLogin = true,
    this.webviewLoginUrl,
    this.resolveAccountCapability,
    this.openWebviewLogin,
  });

  final LoginHandler login;
  final LogoutHandler? logout;
  final ReloginHandler? reLogin;
  final AccountInfoLoader? infoItems;

  /// 可选:自定义登录入口(纯增量)。源若提供该回调,账号页应调用它跳转到源自有的
  /// 登录页面,而非走默认的账密 [login] 表单。picacg / jm 不设置(保持 null,
  /// 走默认账密登录);ehentai 等 cookie 登录源在此挂自己的登录页。
  /// 返回 Future,账号页 await 它(登录页关闭)后再刷新账号信息区。
  final Future<void> Function(BuildContext context)? onLogin;

  /// 可选:注册入口 URL。仅当非 null 时,通用登录页显示注册入口并外部打开。
  /// 目前只有 jm 声明(取自原项目 `built_in/jm.dart`);picacg 无注册接口。
  final String? registerWebsite;

  /// 是否允许账号页显示"重新登录"。默认 true。
  /// ehentai / nhentai 无账号页重登能力,显式置 false;
  /// UI 需同时要求 [reLogin] 非 null,两者同时满足才显示。
  final bool allowReLogin;

  /// 该源是否真的支持「账号 + 密码」表单登录。默认 true（内置源都是）。
  ///
  /// 为什么需要它：venera 的 JS 源里，有些只声明了网页登录（`loginWithWebview`，
  /// 如 nhentai）或 cookie 登录，根本没有 `login(username, password)`。
  /// 若登录页仍按默认渲染账密表单，用户填完必然收到「不支持账密登录」——
  /// 这是**错误的入口**，不是登录失败。登录页据此收掉表单、只留可用的方式。
  ///
  /// ⚠️ 这个值只在**用户当场决定登录方式**时用（[resolveLoginCapability]），
  /// 内置源仍直接用它；不要把「这个值」当静态事实到处查。
  final bool supportsPasswordLogin;

  /// 该源网页登录的起始 URL（`loginWithWebview.url`）；null 表示不支持网页登录。
  ///
  /// 只给登录页做「用什么方式登录」的分支判断用；真正驱动网页登录的仍是
  /// [onLogin] / [openWebviewLogin]（它们负责打开 WebView、轮询登录状态、收尾）。
  final String? webviewLoginUrl;

  /// 登录方式的**异步解析器**（只有 JS 源用，可选）。
  ///
  /// 为什么不能像内置源那样把 [supportsPasswordLogin] / [webviewLoginUrl] 在构造时
  /// 定死：这两个值来自「源声明的账号能力」，而老版本装的 JS 源索引里没有这份
  /// 元信息，构造 [AccountConfig] 时（`refreshJsSourceRegistrations`，在启动路径上）
  /// 既不能为每个源建引擎去读，也无从得知。于是老源只能被猜成「有账密登录」，
  /// 只声明网页登录的源（如 `ehentai.js`）就只剩账密表单、网页入口消失。
  ///
  /// 给了解析器时，UI 在用户点开登录入口的那一刻调它（只建那一个源的引擎，
  /// 结果缓存），拿到真实能力后再决定渲染哪张表单。为 null（内置源与没声明账号
  /// 元信息的场景）时直接用 [supportsPasswordLogin] / [webviewLoginUrl]。
  ///
  /// 返回值可以带 `observed == false`（探测失败的保守估计），调用方不必再判空；
  /// 类型仍可空是为了让将来可能出现的「完全不知道」有表达方式。
  final Future<JsAccountCapability?> Function()? resolveAccountCapability;

  /// 网页登录的实际打开动作（只有 JS 源用，和 [resolveAccountCapability] 配套）。
  ///
  /// 为什么不让 [onLogin] 自己再解析一次：网页登录 URL 来自解析结果，而构造
  /// [AccountConfig] 时还不知道它。把「打开」抽象成吃 capability 的动作，UI 与
  /// [resolveAccountCapability] 就只需各调一次，也不会出现「解析出一套、打开用另
  /// 一套」的不一致。
  final Future<void> Function(
    BuildContext context,
    JsAccountCapability capability,
  )? openWebviewLogin;

  /// 同步版解析：只在内置源（没有 [resolveAccountCapability]）时可用，返回 null
  /// 表示必须走异步 [resolveLoginCapability]。
  ///
  /// 为什么单独给一个同步入口：内置源的能力是静态字段，登录页应当**第一帧就渲染
  /// 出正确表单**，不该先闪一个加载圈；只有 JS 源（能力要现探）才需要等。
  AccountLoginCapability? resolveLoginCapabilitySync() {
    if (resolveAccountCapability != null) return null;
    return AccountLoginCapability(
      supportsPasswordLogin: supportsPasswordLogin,
      webviewLoginUrl:
          (webviewLoginUrl ?? '').isEmpty ? null : webviewLoginUrl,
      registerWebsite: registerWebsite,
    );
  }

  /// 解析「这次该显示哪种登录入口」。
  ///
  /// - 没有 [resolveAccountCapability]（内置源 / 已登记元信息的 JS 源）：直接返回
  ///   静态字段 [supportsPasswordLogin] + [webviewLoginUrl]，不涉及异步。
  /// - 有解析器但解析失败（探测不到）：回退到 [JsAccountCapability.maybe] 的保守
  ///   估计——保留账密表单，不弹错误、不打断用户。
  Future<AccountLoginCapability> resolveLoginCapability() async {
    final staticResult = resolveLoginCapabilitySync();
    if (staticResult != null) return staticResult;
    final resolver = resolveAccountCapability;
    if (resolver == null) {
      // 理论上到不了这里（staticResult 非 null 时已返回），兜底给账密表单。
      return const AccountLoginCapability(supportsPasswordLogin: true);
    }
    JsAccountCapability? probed;
    try {
      probed = await resolver();
    } catch (error) {
      // 解析器已经吞过一次异常；这里再兜一层，保证 UI 永远拿得到结果。
      LogManager.addLog(LogLevel.warning, 'ComicSource', '解析登录能力失败：$error');
      probed = null;
    }
    if (probed != null) return AccountLoginCapability.fromJs(probed);
    // 解析器没能给出结果（返回 null 或抛错）：这是**我们**这一层看不到病因的情况
    // （探测层自己的失败已经带着归因文案回来了，不会走到这里）。登录页据此回退到
    // 通用兜底文案，并保留重试——「不知道」不该被说成确定的事实。
    return AccountLoginCapability.fromJs(
      JsAccountCapability.maybe(declaresAccount: true),
    );
  }

  /// 网页登录的打开动作：优先 [openWebviewLogin]（JS 源，吃解析出的能力），
  /// 其次 [onLogin]（内置源自带登录页）。都没有则返回 null，账号页应改开账密表单。
  ///
  /// [capability] 由调用方传入本次 [resolveLoginCapability] 的结果。JS 源靠它拿
  /// 网页登录 URL；内置源不用解析结果，其 [onLogin] 与 capability 无关。
  Future<void> Function(BuildContext context)? webviewLoginActionFor(
    AccountLoginCapability? capability,
  ) {
    final open = openWebviewLogin;
    if (open != null) {
      final url = capability?.webviewLoginUrl;
      // 解析结果里没有网页登录 URL 时不挂入口：拿空地址开网页只会白屏。
      if (url == null || url.isEmpty) return null;
      return (context) => open(
            context,
            JsAccountCapability(
              hasLogin: capability?.supportsPasswordLogin ?? false,
              webviewUrl: url,
              hasWebviewCheckStatus: capability?.webviewCheckStatus ?? false,
              hasWebviewOnLoginSuccess:
                  capability?.webviewOnLoginSuccess ?? false,
              registerWebsite: capability?.registerWebsite,
              cookieFields: capability?.cookieFields ?? const <String>[],
              hasCookieValidate: capability?.hasCookieValidate ?? false,
            ),
          );
    }
    return onLogin;
  }

  /// 有没有任何可用的登录方式（只看静态字段，同步）。
  ///
  /// JS 源的真实情况要看 [resolveLoginCapability]；这里对 JS 源恒为 true（挂了解析器
  /// 与 `openWebviewLogin`），只用于「内置源该不该给登录按钮」这类同步判断。
  bool get supportsAnyLogin =>
      supportsPasswordLogin || onLogin != null || openWebviewLogin != null;
}

/// 一次「该显示哪种登录入口」的判断结果（[AccountConfig.resolveLoginCapability]）。
///
/// 独立于 [AccountConfig]：内置源按静态字段构造，JS 源按运行期探测结果构造，
/// 登录页只需要这一个纯数据对象来决定渲染哪张表单。
class AccountLoginCapability {
  const AccountLoginCapability({
    required this.supportsPasswordLogin,
    this.webviewLoginUrl,
    this.webviewCheckStatus = false,
    this.webviewOnLoginSuccess = false,
    this.registerWebsite,
    this.cookieFields = const <String>[],
    this.hasCookieValidate = false,
    this.observed = true,
    this.unavailableReason,
    this.canRetry = true,
  });

  /// 由 JS 源实际声明的能力映射。
  factory AccountLoginCapability.fromJs(JsAccountCapability capability) =>
      AccountLoginCapability(
        supportsPasswordLogin: capability.hasLogin,
        webviewLoginUrl: (capability.webviewUrl ?? '').isEmpty
            ? null
            : capability.webviewUrl,
        webviewCheckStatus: capability.hasWebviewCheckStatus,
        webviewOnLoginSuccess: capability.hasWebviewOnLoginSuccess,
        registerWebsite: capability.registerWebsite,
        cookieFields: capability.cookieFields,
        hasCookieValidate: capability.hasCookieValidate,
        // 这份能力是读源真实声明得到的，还是探测失败时的保守估计。
        observed: capability.observed,
        // 探测失败时的病因与能否重试，来自探测层（万亿级源头是归因层的统一文案）。
        unavailableReason: capability.unavailableReason,
        canRetry: capability.canRetry,
      );

  /// 账密表单该不该显示。
  final bool supportsPasswordLogin;

  /// 网页登录入口的地址；null 表示该源没有网页登录。
  final String? webviewLoginUrl;
  /// 源是否声明了 `loginWithWebview.checkStatus`（判定网页登录是否完成）。
  final bool webviewCheckStatus;

  /// 源是否声明了 `loginWithWebview.onLoginSuccess`（登录后的收尾处理）。
  final bool webviewOnLoginSuccess;

  /// 注册页 URL。
  final String? registerWebsite;

  /// 源声明的 cookie 字段名（顺序即源 `loginWithCookies.validate(values)` 的入参顺序）。
  final List<String> cookieFields;

  /// 源是否声明了 `loginWithCookies.validate`。没有它就无法确认 Cookie 是否有效，
  /// 登录页据此禁用字段并说明（与 venera `enabled: validateCookies != null` 同义）。
  final bool hasCookieValidate;

  /// 这份能力是**读源真实声明**得到的（true），还是探测失败时的保守估计（false）。
  ///
  /// ## 为什么登录页必须看它
  ///
  /// `JsAccountCapability.maybe()` 的保守估计会把账密登录置真（`hasLogin: true`），
  /// 目的是「别把老源的入口整个藏掉」。但登录页若照着它画账密框，用户填完点提交
  /// 才会撞上「该源不支持账号密码登录，请改用网页登录」——那正是**错误的入口**。
  /// 所以登录页只在 `observed == true` 时才画表单，`observed == false` 时如实说
  /// 「暂时读不到该源的登录方式」并给一条去账号管理页的入口（见 `LoginFormPlan`）。
  ///
  /// 内置源（没有解析器）恒为 true：它们的能力是随应用发版的静态事实。
  final bool observed;

  /// 探测失败时的**病因**（用户可见中文句子）；`observed == true` 时恒为 null。
  ///
  /// ## 为什么要携带整句话，而不是在登录页按病因再拼一次
  ///
  /// 「引擎取不到」在探索 / 搜索 / 详情 / 登录四处都会出现。若让登录页自己按
  /// 错误码拼文案，同一件事在不同页面会得到不同说法（用户会以为是两个毛病）。
  /// 所以这里的值**只可能**来自 `load_outcome.dart` 的 `jsRuntimeFailureMessage`
  /// （原因 + 出路一整句）：探测层装进来，登录页原样显示，谁都不改写那一句。
  ///
  /// 为 null 的两种情形：① 探到了真实声明（`observed == true`）；② 探测层自己
  /// 也没能归因（老调用路径 / 测试夹具）。后者登录页回退到
  /// `kUnknownLoginCapabilityNotice`，保证界面永远有话说。
  final String? unavailableReason;

  /// [unavailableReason] 这条出路**能不能靠重试走通**。
  ///
  /// false = 确定性缺失（源没装 / 源文件缺失 / 语法超出引擎 / 设置声明不一致）：
  /// 重试一万次也一样，登录页必须给「重新安装此源」这类真正有效的动作。
  /// true = 暂态（引擎忙 / 初始化超时 / 启动装载未完成）：给「重试」。
  ///
  /// 默认 true：`observed == true` 时本字段不参与渲染，「暂态」是更安全的缺省
  /// （多给一次重试不会把用户引向死路，少给一次则会让人无路可走）。
  final bool canRetry;

  /// 是否有网页登录入口。
  bool get hasWebview => (webviewLoginUrl ?? '').isNotEmpty;

  /// 是否有 Cookie 登录入口（源声明了字段；没有字段就没有可填的东西）。
  ///
  /// 判据只看 `cookieFields` 而不是 `hasCookieValidate`：没有 `validate` 的源仍然
  /// 能提交（只是确认不了成败），登录页会把字段禁用并说明，而不是把入口整个藏掉。
  bool get hasCookies => cookieFields.isNotEmpty;

  /// 是否一种**可填的**登录方式都没有（此时登录页只能给出说明或网页登录链接）。
  ///
  /// 与 [JsAccountCapability.isEmpty] 的差异是有意的：那个是「源声明里有没有任何
  /// 账号相关的东西」（含注册页），这里是「这一页有没有表单可画」。混用会把
  /// 「只有注册页」的源误判成「有登录表单」。
  bool get isEmpty =>
      !supportsPasswordLogin && !hasWebview && !hasCookies;
}

class AccountInfoItem {
  const AccountInfoItem({
    required this.title,
    this.value = '',
    this.builder,
  });

  final String title;
  final String value;

  /// 可选:自定义渲染(例如 EH 的 cookies 折叠管理区)。
  /// 非 null 时账号页优先使用它,忽略 [value]。
  final WidgetBuilder? builder;
}

class SearchPageData {
  const SearchPageData({
    required this.loadPage,
    this.searchOptions = const <SearchOption>[],
    this.defaultOption = '',
    this.optionGroups = const <SearchOptionGroup>[],
    this.enableTagsSuggestions = false,
    this.supportsEmptyKeyword = false,
    this.supportsLanguage = false,
    this.supportsEhFilters = false,
    this.createSession,
    this.supportsRandomAccess = true,
    this.stopsOnEmptyPage = true,
  });

  final OnlineSearchLoader loadPage;

  /// **单值**搜索选项（扁平列表）：内置源（picacg / jm / nhentai / pixiv /
  /// komiic / ehentai）与声明式自定源用。值是 `query.option`，原样交给源的
  /// `loadPage` / `createSession`。
  ///
  /// 与 [optionGroups] 是**两套互斥的契约**：JS 源的多组选项走
  /// [optionGroups]，此时本字段与 [defaultOption] 都为空（见 JS 源注册处）。
  final List<SearchOption> searchOptions;

  /// [searchOptions] 的默认值；[optionGroups] 非空时**不使用**。
  final String defaultOption;

  /// **多组**搜索选项：JS 源 `search.optionList` 声明的每一组（如 ehentai.js 的
  /// 「Category(多选) + Min Stars(下拉) + Language(下拉)」）。
  ///
  /// ## 为什么必须独立，而不是塞进 [searchOptions]
  ///
  /// venera 里每组各取一个值、按**声明顺序**对齐成 `string[]` 交给
  /// `search.load`。摊平成同一个扁平列表会出现两个真实问题：
  ///   - 不同组可能声明**同一个值**（ehentai.js 的两个 `dropdown` 都有空值
  ///     `"-<none>"`），选中一个会连带点亮另一组；
  ///   - 只有一个 `option` 槽位，选完分类再选评分会把分类覆盖掉 —— 这正是本次
  ///     要修的 bug（「只有第一个选项组被渲染出来」）。
  ///
  /// 多组的值单独放在 `SearchQuery.jsOptions`（键 = 本列表的下标），再按顺序
  /// 拼成实参，与 venera 的 `options[i]` 一一对应；**不按组标题索引**，因为源
  /// 可以写出同标题的组（manga_dex.js 三组都没有 label，全是空串）。
  final List<SearchOptionGroup> optionGroups;

  /// 是否在搜索框输入时显示标签建议列表。
  /// eh/nh 源设为 true；picacg/jm 保持默认 false。
  final bool enableTagsSuggestions;
  final bool supportsEmptyKeyword, supportsLanguage, supportsEhFilters;
  final bool supportsRandomAccess, stopsOnEmptyPage;
  final SearchQuerySession Function(SearchQuery query)? createSession;
  SearchQuerySession openSession(SearchQuery query) => createSession?.call(query)
    ?? ((page, {bool refresh = false}) => loadPage(query.effectiveKeyword, page, query.option));
}

/// venera JS 源 `search.optionList` 里的一「组」选项；字段与其 `SearchOptions`
/// 类一一对应：`options`（值 → 显示文本的有序映射）、`label`（组标题）、
/// `type`（`select` / `multi-select` / `dropdown`）、`defaultValue`。
///
/// **venera 没有组 id 字段**：组只靠在列表里的下标区分，本类同样不造 id ——
/// 实参是按下标对齐的，标题可能重复甚至为空。
class SearchOptionGroup {
  const SearchOptionGroup({
    required this.label,
    required this.type,
    required this.options,
    this.defaultValue,
  });

  /// 单选：点一颗 chip 换一个值，源收到裸字符串。
  static const String selectType = 'select';

  /// 多选：每颗 chip 独立开关，源收到 JSON 数组字符串（`'["0","1"]'`）。
  static const String multiSelectType = 'multi-select';

  /// 下拉：最多一个值，没选时源收到 `null`（源普遍用 `if (x)` 判断「不限」）。
  static const String dropdownType = 'dropdown';

  /// 组标题；源没写时为空串（表单回落成「选项」，**不再**臆造成「排序」）。
  final String label;

  /// 归一化后的类型：未知值一律按 [selectType]（与 venera parser 的
  /// `element['type'] ?? 'select'` 同口径）。
  final String type;

  /// 「值 → 显示文本」的有序映射（保持源里 `options` 数组的顺序）。
  final Map<String, String> options;

  /// 源声明的默认值，**原样保留 JSON 值**（`String` / `List<String>` / `null`）。
  final Object? defaultValue;

  bool get isMultiSelect => type == multiSelectType;
  bool get isDropdown => type == dropdownType;
  bool get isEmpty => options.isEmpty;

  /// 默认值里的全部键：多选保留数组的每一项，其余取第一个；无法解读时为空。
  List<String> get defaultKeys {
    final raw = defaultValue;
    if (raw is String) return raw.isEmpty ? const [] : [raw];
    if (raw is List) {
      return [
        for (final item in raw)
          if (item is String && item.isNotEmpty) item,
      ];
    }
    return const [];
  }

  /// [defaultKeys] 里**真正存在于 [options]** 的那些。
  ///
  /// 必须过滤：源里 `options[i]` 收到一个它不认识的键时行为差异很大（有的回落
  /// 到全量，有的直接报错）。
  List<String> get validDefaultKeys =>
      [for (final key in defaultKeys) if (options.containsKey(key)) key];

  /// 用户没有其它来源时的默认选中值（单选 / 下拉）。
  ///
  /// 顺序：`default` 的第一个合法值 → `options` 的第一个值 → 空串。
  String get effectiveDefault {
    final valid = validDefaultKeys;
    if (valid.isNotEmpty) return valid.first;
    return options.isEmpty ? '' : options.keys.first;
  }
}

class SearchOption {
  const SearchOption({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;
}

/// 一次 JS 源选项组探测（连同探测时的安装标识，见 [ComicSource.probeJsOptionGroups]）。
class _JsOptionGroupProbe {
  const _JsOptionGroupProbe(this.installedAtMs, this.future);

  final int installedAtMs;
  final Future<List<SearchOptionGroup>> future;
}

/// 算出某个自定源的**显示名**：源声明的名字，撞名时追加 `(JS)` 后缀。
///
/// ## 为什么不再加「自定-」前缀
///
/// 那是早期的区分手段，代价是**名字被污染**：用户在 venera 里看到的是
/// 「包子漫画」，在本仓看到「自定-包子漫画」，同一个源两个名字。用户明确
/// 要求去掉——venera 与我们的搜索页并排对比时，「自定-包子漫画」明显不是
/// venera 的形态。
///
/// ## 撞名怎么办
///
/// venera 备份里有大量与内置源同名的自定源（`jm.js` 的 `name` 就是「禁漫天堂」，
/// 与内置 jm 完全一致；`nhentai` / `picacg` / `ehentai` 同理）。不加前缀就会在
/// 来源列表和搜索目标里出现两个一模一样的名字，用户分不出谁是谁。
///
/// 所以**只在真的撞名时**加后缀：名字与 [takenNames] 里某一项完全相同
/// （**区分大小写**——源名是给人看的，`Picacg` 与 `picacg` 视觉上能区分，
/// 不该因为它们相等而硬加后缀）时，追加 `(JS)` 标明这是脚本源。
///
/// 若 `名字(JS)` 也被占用，继续追加数字，保证一定能区分（用户可能装了同一个源的
/// 两个版本，两个都叫 `nhentai`）。
String resolveCustomSourceDisplayName(
  String rawName, {
  required Set<String> takenNames,
}) {
  final name = rawName.trim();
  // 空名字原样返回：造一个只有 `(JS)` 的显示名比空更糟——用户完全看不出这是
  // 哪个源，而且多个空名源会各自拿到 `(JS)` / `(JS2)`，看起来像有内容的名字。
  if (name.isEmpty) return '';
  if (!takenNames.contains(name)) return name;
  var candidate = '$name(JS)';
  var counter = 2;
  while (takenNames.contains(candidate)) {
    candidate = '$name(JS$counter)';
    counter++;
  }
  return candidate;
}
