// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
// JS 源的注册表与生命周期。仿 DeclarativeSources：load() 只读索引与 .data，不建引擎；
// 引擎在源首次被使用时才建（36 个源各建一个引擎会爆内存）。

import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/source_setting_declaration.dart';

import 'dispatch.dart';
import 'engine.dart';
import 'category_declaration.dart';
import 'explore_declaration.dart';
// 网络收藏能力的纯解析（探针脚本 / 索引解析）：
//   * 探针脚本与 Dart 解析在本文件安装期用；
//   * 运行期调用（loadComics / loadNext / addOrDelFavorite）在注册层的闭包里用。
import 'favorite_data.dart';
import 'host/host_cookie.dart';
import 'models.dart';
import 'search_option_list.dart';
import 'source_translation.dart';
import 'storage_handlers.dart';
import 'store.dart';

// 探索声明的纯解析（探针脚本 / 源文本静态解析 / eval name）在同目录的
// `explore_declaration.dart`：它不依赖本文件的生命周期与引擎，重新导出是为了
// 让既有调用方（安装期、运行期补探、测试）继续从本文件拿到同一套 API。
export 'explore_declaration.dart';

// 分类目录的纯解析同理：安装期探针 + 老索引静态解析 + 运行期补探脚本。
export 'category_declaration.dart';

// 网络收藏（favorites）的声明模型与调用扩展：注册层只 import `sources.dart`，
// 重新导出让「JS 源」这一层对外只有一个入口（与上面两条同因）。
export 'favorite_data.dart';

const _storageMethods = <String>{'load_setting', 'load_data', 'save_data', 'delete_data', 'isLogged'};

/// 安装期探测「设置项有没有对应 JS 函数」时用的 eval name。
///
/// 公开常量：测试用假引擎按 name 分派（`test/source_setting_callback_test.dart`），
/// 改名会让「这次 eval 走的是探测还是调用」的断言立刻失败。运行期执行走
/// `settingCallbackCallEvalName`（`settings_bridge.dart`），两者不能混用。
const String settingCallbackProbeEvalName = '<probe setting callback>';


/// 安装期（`new Class()` 期间）允许直接交给真实宿主实现处理的顶层 method。
///
/// 安装期必须执行 `new Class()`——JS 的**类字段初始化器与静态字段初始化器都在此时
/// 运行**，源作者完全可能写 `deviceId = Utils.randomInt(...)` 这类纯计算调用
/// （实测 `shonen_jump_plus.js` 的 `generateDeviceId()`）。一刀切拒绝会让整个源装不上。
///
/// 判据只有一条：**该 method 有没有副作用、会不会在安装期半可信的上下文里出错**。
/// - 有副作用却对「已装入的源」执行（存储、cookie）→ 拒绝：安装期没有可信的
///   jsKey（实例上的 `key` 本身就是安装期要读出来的值），此时读写的不是目标源，
///   落盘还会留下孤儿数据。
/// - 依赖安装期还没具备的宿主上下文（UI 没有可弹的页面、图片操作只服务阅读期
///   图片管线、compute 需要引擎上下文）→ 拒绝：执行了也没有意义。
/// - 纯计算 / 纯内存解析 → 放行：返回值就是源要的，放行比返回 null 更贴近真机语义。
///
/// ⚠️ 白名单登记的是**顶层路由键**（dispatch.dart 的 `method`）；`convert` / `html`
/// 的子操作（`func` / `op`）整体放行，因为这两个通道在 host 层就是纯计算与纯内存：
/// - `convert`：encodeUtf8 / decodeUtf8 / encodeBase64 / decodeBase64 / hexEncode /
///   md5 / sha1 / sha256 / sha512 / hmac / hmacString / decryptAesEcb·Cbc·Cfb·Ofb /
///   decryptRsa。全部同步、无 I/O、不落盘。
/// - `html`：parse / querySelector / querySelectorAll / getElementById / dispose /
///   nodeType / text / attributes / children / nodes / parent / innerHtml /
///   classNames / id / localName / previousSibling / nextSibling。只读写宿主内存里的
///   句柄表（host_html 的 `_nodes`），不触网、不落盘。
///
/// 逐个 review 过的排除项（不在此集合里，故一律返回 null + warning）：
/// 存储类 `load_data` / `save_data` / `delete_data` / `load_setting` / `isLogged`
/// （见 [_storageMethods]；安装期 key 尚不可信，且 `load_setting` 的回退值依赖
/// 已登记的 declaredSettings，此时还是空的）；
/// `http`（网络副作用：安装期会让半可信的源打开任意网络行为）；
/// `cookie`（CookieJar 落盘副作用，且同样按 jsKey 归属）；
/// `UI`（安装期没有可弹的宿主页面，showMessage / showDialog / launchUrl 等全部无意义）；
/// `image`（只服务阅读期 modifyImage 管线，安装期产出的句柄活不过这次安装）；
/// `compute`（依赖本源引擎的 evaluate，安装期尚未注入，dispatch 会明确抛错）；
/// `setClipboard` / `getClipboard`（系统副作用 / 需要真实平台通道，安装期不必要）。
///
/// 注意 `getImageSize` 不是宿主方法——图片尺寸由阅读期管线提供，这里没有可放行的同名通道。
const _installPhaseAllowedMethods = <String>{
  // 随机：纯计算，`randomInt` / `randomDouble` 都收敛到这一个 method。
  'random',
  // 哈希 / 编解码 / 加解密：纯计算，无副作用（host_convert 全同步）。
  'convert',
  // HTML 解析：只操作宿主内存里的 DOM 句柄表，不碰网络与磁盘。
  'html',
  // 纯计算工具：uuid / 平台 / 区域名同样只读宿主自身信息。
  'uuid',
  'getLocale',
  'getPlatform',
  // 日志：安装期的日志对排查「源装不上」有直接价值，放行。
  'log',
  // 延时：底层是 Timer，无副作用；安装期的 `async init()` 可能 await delay。
  'delay',
};

/// JS 源运行时（引擎 + 存储绑定）；search / explore 等方法由 75 号计划在 runtime.dart 提供。
class JsSourceRuntime {
  JsSourceRuntime({
    required this.record,
    required this.host,
    required this.store,
  });

  final JsSourceRecord record;
  final JsEngineHost host;
  final JsSourceStore store;

  String get jsKey => record.key;

  /// 注册进 ComicSource 用的 key（`custom_js_<key>`）。
  String get prefixedSourceKey => jsSourceKeyOf(record.key);

  void dispose() {
    host.dispose();
    disposeBudget(record.key);
  }
}

/// 持有每个源的运行时（建引擎 / 释放）与源数据缓存，只对外暴露源列表与安装管理。
///
/// `compute` 需要在本源自己的引擎里求值函数源码，而 dispatch 层拿不到引擎实例；
/// 这里在分发时把 `host.eval` 作为 evaluate 注入，既保持 dispatch 与 engine 解耦，
/// 也保证「哪个源的 compute 用哪个引擎」。
class JsSources {
  /// 源内部 key → 运行时（只含已建引擎的源）。
  static final Map<String, JsSourceRuntime> runtimes = {};

  /// 源内部 key → 安装记录（load() 后全量可用，不依赖引擎）。
  static Map<String, JsSourceRecord> index = {};

  /// 索引变化（装成功 / 卸成功）后的回调。
  ///
  /// 为什么需要它：`foundation` 层的导入链路会装源，但那一层不认识上层的来源
  /// 注册表（`ComicSource.sources`）。由 `ComicSource` 在装载 JS 源时把
  /// `refreshJsSourceRegistrations` 挂过来，导入装上的源就能立刻出现在来源列表
  /// 里，不用等用户重启应用；卸载也走同一个口子，否则会留下找不到源的空壳项。
  ///
  /// 回调里不要抛错：它运行在装/卸已经成功之后，抛错会让调用方误判失败。
  static void Function()? onIndexChanged;

  static JsSourceStore? _store;
  static final Map<String, JsSourceData> _dataCache = {};
  static String? _initJs;

  /// 存储根目录；load() 之前为 null。
  static Directory? get rootDir => _store?.rootDir;

  /// 源数据的存储层（`load()` 之后可用）；设置面板保存用户设置时用它落盘。
  ///
  /// 只读暴露：调用方不得绕过 [JsSourceStore] 的串行队列自行写文件。
  static JsSourceStore? get store => _store;

  /// 某个源的 `.data` 内存缓存（唯一真源，落盘由本类负责）。
  ///
  /// ## 为什么要暴露它
  ///
  /// 有两处外部读取是**必须有**的、且都不该另建一份缓存：
  /// - 设置面板读 `settings` 键显示"当前值"；
  /// - 账号页判 JS 源登录态（源的登录态在 `account` 键里，与 `ComicSource.data`
  ///   的 `token` 是两套存储，见 `accounts_page.dart` 的 `_accountLoggedIn`）。
  ///
  /// ## 语义：懒创建
  ///
  /// 与内部的 `_dispatch` 一致（`putIfAbsent`）：拿到的永远是缓存里那一份，
  /// 写入必须经本类的落盘路径（`save_data` 或 [JsSourceStore.writeDataValue]），
  /// 否则只改了内存。未 `load()` 时调用只会建一份空表，不会碰磁盘。
  static JsSourceData dataOf(String jsKey) =>
      _dataCache.putIfAbsent(jsKey, () => <String, dynamic>{});

  /// 仅测试用：接入一个存储层（不读盘、不动索引）。
  ///
  /// 为什么不直接调 [load]：`load()` 会覆盖 `index` 与全部 `.data` 缓存，
  /// 测试里通常已经有夹具数据；这里只补"存储"这一半，让设置落盘路径可测。
  @visibleForTesting
  static void installStoreForTesting(JsSourceStore store) {
    _store = store;
  }

  /// 仅测试用：卸掉接入的存储层，恢复"未初始化"状态。
  ///
  /// ⚠️ 必须连 [isLoaded] 一起复位：只把 `_store` 置空而留着 `_loaded == true`，
  /// 会让「未初始化」的判定（[unusableReason]）把状态说成"存储不可用"而不是
  /// "还没装载"——测试夹具与生产语义在这里必须一致，否则用例测的是假状态。
  @visibleForTesting
  static void resetStoreForTesting() {
    _store = null;
    _initJs = null;
    _loaded = false;
    _dataCache.clear();
    _lastInitFailures.clear();
    _sourceTextCache.clear();
    // 上层（`ComicSource`）挂过来的「索引变化」回调也是进程级 static 状态：
    // 用例之间不清理，上一个用例挂的 `refreshJsSourceRegistrations` 会在本用例的
    // install / remove 里被误触发，污染对来源注册表的断言。
    onIndexChanged = null;
  }

  /// 仅测试用：把源文本塞进自愈缓存，模拟「装载时预读过了 `.js`」。
  ///
  /// 为什么要这个接缝：自愈必须**同步**（`load_setting` 是同步宿主方法），
  /// 而它读源文件只能走装载期预热的那份缓存。测试不建引擎也读不了盘，
  /// 只能这样把缓存准备好——否则测到的是「缓存没预热」而不是自愈本身。
  @visibleForTesting
  static void primeSourceTextForTesting(String jsKey, String text) {
    _sourceTextCache[jsKey] = text;
  }

  /// 仅测试用：清空「搜索选项探测」的去重记录。
  ///
  /// 探测结果会按 `jsKey` 记住「是否已探过」，避免同一进程内反复建引擎。
  /// 用例之间要重置，否则上一个用例探过的源在下一个用例里会被当成「已探过」。
  ///
  /// ⚠️ 选项组缓存本体在 `ComicSource`（上层持有 UI 形态的组），本层清不到，
  /// 只能通过 [onSearchOptionCachesReset] 回调转告。**测试里调完本方法后，
  /// 还要调 `ComicSource.resetJsOptionGroupCacheForTesting()`**——两者分属不同
  /// 的类，一个静态方法清不了另一边的私有字段。
  @visibleForTesting
  static void resetSearchOptionProbesForTesting() {
    _searchOptionProbes.clear();
    onSearchOptionCachesReset?.call();
  }

  /// 「已探过搜索选项」的源集合（按 `installedAt` 判定，重装自动失效）。
  ///
  /// 放在这一层是因为探测本身在这里发起（`runtimeFor` 归本类管）；
  /// UI 形态的组仍在 `ComicSource` 缓存。两者用同一把「是否探过」的尺子。
  static final Map<String, int> _searchOptionProbes = <String, int>{};

  /// 清空上层（`ComicSource`）选项组缓存的回调，由上层在静态初始化时接上。
  ///
  /// 为什么用回调而不是直接 import：`ComicSource` 在 `comic_source.dart`
  /// （上层），本文件在 `js_source/` 内层，反向依赖会成环。
  static void Function()? onSearchOptionCachesReset;

  /// 该源在本次安装下是否已经探过搜索选项。
  static bool hasProbedSearchOptions(String jsKey) {
    final installedAt =
        index[jsKey]?.installedAt.millisecondsSinceEpoch ?? 0;
    return _searchOptionProbes[jsKey] == installedAt;
  }

  /// 该源的 `.js` 源文件此刻是否可读（**只读盘，不建引擎**）。
  ///
  /// 用途：`runtimeFor` 返回 null 时区分「源文件丢了」与「引擎建不起来」。
  /// 前者是**装坏了**（磁盘清理、安装中断、外部删文件），重装即可恢复；后者
  /// 可能是暂时故障。两种都只说「初始化失败」就等于把用户引向"重试"这条死路。
  ///
  /// 返回 false 也可能是存储未初始化；调用方应先确认 [unusableReason] 为空。
  static Future<bool> hasSourceFile(String jsKey) async {
    final store = _store;
    if (store == null) return false;
    try {
      return await store.readSource(jsKey) != null;
    } catch (error) {
      Log.warning('JS源', '$jsKey 检查源文件失败：$error');
      return false;
    }
  }

  /// 标记某源已探过（`installedAt` 变化后自动失效）。
  static void markSearchOptionsProbed(String jsKey) {
    final installedAt =
        index[jsKey]?.installedAt.millisecondsSinceEpoch ?? 0;
    _searchOptionProbes[jsKey] = installedAt;
  }

  /// 忘掉某源「加载失败」的记录，让下一次 [runtimeFor] 真正重建引擎。
  ///
  /// ## 为什么需要它（登录页的「重试」按钮）
  ///
  /// 登录页给「重试」时，用户期待的是**真的再试一次**。但建造失败并不留下可复用的
  /// 状态——`runtimeFor` 每次都会重走读文件 + 建引擎，所以「重试」在引擎这一层
  /// 本来就是有效动作，不需要额外清缓存。
  ///
  /// 这条方法只为**诊断与日志**服务：`lastInitFailureOf` 记的是"最近一次失败"，
  /// 用户主动重试时先丢掉它，才能让本次重试的结论（失败原因）不被上一次的旧错误
  /// 误导成"还是同一个病"。不要把它当控制流判据——能否重试只看失败发生在哪个
  /// 阶段（见 `load_outcome.dart`）。
  static void forgetInitFailure(String jsKey) => _lastInitFailures.remove(jsKey);

  /// `load()` 是否**成功**执行过。
  ///
  /// 为什么 `foundation` 层需要它：收藏来源名要在同步 getter 里把 type 反查回
  /// `custom_<源key>`，而 `load()` 之前 [index] 是空的。调用方据此决定「能不能
  /// 先查内存索引、要不要自己兜底」。注意它与 [rootDir] 不等价：`rootDir` 在
  /// `load()` 一进来就被赋值，索引读盘失败时它非空而这里是 false。
  static bool get isLoaded => _loaded;

  /// 索引里记录的「源内部 key → 源声明名」，供同步调用方按 key 取显示名。
  ///
  /// 不直接遍历 [index] 是因为 `foundation` 层的来源名 getter 会在列表滚动时每帧
  /// 被调用几百次，每个 key 现取一次 `record.name` 比查一张扁平 Map 更费；
  /// 本表随 [index] 一起替换，`get` 是 O(1)。
  static Map<String, String> get installedSourceNames => _installedSourceNames;

  /// 用某源自带的 `translation` 表翻译一段**源声明文案**（设置标题 / 选项文本 /
  /// 搜索选项组标签 / 源抛出的错误消息）。
  ///
  /// [jsKey] 是源内部 key（`wnacg`，**不带** `custom_js_` 前缀）。纯内存查索引，
  /// 不建引擎、不读盘：调用点在 `build` 与设置面板的每帧路径上。
  ///
  /// 查不到翻译表、当前语言没有对应表、或表里没有这一条 → 原样返回 [text]。
  /// 老索引（字段为 null）与「确实没有翻译表」在这里表现一致，都不影响其它功能。
  static String translateSourceText(String jsKey, String text) =>
      translateSourceTextInTable(index[jsKey]?.translations, text);

  /// 翻译**源抛出的错误消息**（`throw 'Custom domain is not set'` 这类）。
  ///
  /// 错误消息常被宿主包一层（`执行源函数失败：...`），精确匹配命中不了，所以
  /// 这里用 [translateSourceMessageInTable] 做「整串优先 + 长键子串替换」。
  /// 只用于**展示**：归因、日志、重试判断仍看原始错误文本。
  static String translateSourceMessage(String jsKey, String message) =>
      translateSourceMessageInTable(index[jsKey]?.translations, message);

  // ── 「源为什么用不了」的唯一判据 ────────────────────────────────────────────
  //
  // 同一件事（引擎建不起来 / 源不在索引里）在仓里散着五六种说法：引擎层的中文
  // 诊断串、探索层的「JS 源初始化失败，请重试」、搜索层的 StateError、下载层的
  // 「JS 源未安装或引擎初始化失败」……用户看到的其实是"到底哪里坏了"的猜谜。
  //
  // 这里只回答 **准备阶段**的问题：源在不在、存储能不能用、装载跑没跑完。
  // "建引擎有没有成功"刻意**不**在这里判 —— 那要真的去建一次（异步、有副作用），
  // 放在这里会让每个调用方都能顺手把几十个源全建起来。建造阶段的结果由
  // `load_outcome.dart` 的 `acquireJsRuntime` 统一归因。

  /// 该源用不了时返回**中文原因**；能用（或至少没被准备阶段挡住）时返回 null。
  ///
  /// 同步、不发网络、**不建引擎**，可以放在页面 `build` 路径上。
  static String? unusableReason(String jsKey) {
    if (!_loaded) {
      return 'JS 源还没有装载（应用启动未完成，或本次 JS 源装载失败）';
    }
    if (_store == null || _initJs == null) {
      return 'JS 源存储不可用（初始化失败）';
    }
    if (!index.containsKey(jsKey)) {
      return '该 JS 源未安装（可能已被删除，或来源列表还没刷新）';
    }
    return null;
  }

  /// 该源此刻是否可能可用（同步、不建引擎）。
  ///
  /// ⚠️ 返回 true **不代表**引擎一定建得起来：只说明「该干的都干了，可以试着用」。
  /// 需要确定的答案请 `await acquireJsRuntime(jsKey)`（见 `load_outcome.dart`）。
  static bool canOpen(String jsKey) => unusableReason(jsKey) == null;

  /// 原因是不是**暂时性故障**（等一等 / 重试可能恢复），而不是确定性缺失。
  ///
  /// 为什么界面要区分：给「未安装」配「重试」按钮是骗人的（永远好不了）；给
  /// 「初始化失败」只留「卸载」又抹掉了正常的恢复路径。
  static bool isTransientUnusableReason(String reason) =>
      reason.contains('还没有装载') || reason.contains('存储不可用');

  static bool _loaded = false;

  /// [index] 的扁平视图，由 [_commitIndex] 统一维护（与 [index] 同时替换）。
  static Map<String, String> _installedSourceNames = const {};

  /// 用新表替换 [index]，并同步刷新派生的只读视图。
  ///
  /// 统一入口：`load()` / `install()` / `remove()` 三处都必须走这里，否则名称视图
  /// 会与索引不一致（新增源显示旧名 / 卸载后仍能查到名字）。
  static void _commitIndex(Map<String, JsSourceRecord> next) {
    index = next;
    _installedSourceNames = Map<String, String>.unmodifiable(
        <String, String>{for (final e in next.entries) e.key: e.value.name});
  }

  /// 初始化（不建引擎）：读索引与全部 .data 到内存。
  /// [dataPath] 应用数据目录（实际根 `<dataPath>/js_sources`）；[initJs] 由调用方传入。
  static Future<void> load({
    required Directory dataPath,
    required String initJs,
  }) async {
    _initJs = initJs;
    final store = JsSourceStore(
        Directory('${dataPath.path}${Platform.pathSeparator}js_sources'));
    _store = store;
    // cookie 落盘目录跟着数据目录走：`<dataPath>/js_sources/cookies/<key>/`。
    // 必须在任何源建引擎之前设好，否则首个 jar 会退化（或落到旧路径）。
    configureCookieStorage(store.rootDir);
    _commitIndex(await store.loadIndex());
    _dataCache.clear();
    for (final key in index.keys) {
      _dataCache[key] = await store.readData(key);
    }
    // 老索引没有 `explorePages` / `category` 字段：从磁盘上的 `.js` 文本里静态
    // 补出结构。必须在这里（而不是 `ExploreBindings.install()`）做：install 是
    // 同步启动路径，不能为几十个源各建一个引擎；而本方法本来就是异步装载、
    // 且已经在读盘。
    await _upgradeLegacyDeclarations(store);
    // 预热源文本缓存：设置声明自愈（[recoverDeclaredSettings]）必须同步可用，
    // 而这里本来就要为老索引升级读一遍 `.js`，顺带留下文本不增加 I/O 次数。
    // 只缓存设置声明残缺的源：别的源自愈时也不需要它，没必要为几十个源常驻内存。
    _sourceTextCache.clear();
    for (final entry in index.entries) {
      if (!isDeclaredSettingsIncomplete(entry.value.declaredSettings)) continue;
      try {
        final text = await store.readSource(entry.key);
        if (text != null) _sourceTextCache[entry.key] = text;
      } catch (error) {
        Log.warning('JS源', '${entry.key} 的源文件预读失败（自愈时按缺失处理）：$error');
      }
    }
    _loaded = true;
    Log.info('JS源', '已装载 ${index.length} 个源（惰性，未建引擎）');
  }

  /// 源文本缓存（只给设置声明自愈用）。
  ///
  /// 为什么只缓存声明残缺的源：正常情况下这份缓存永远用不到，为 30+ 个源常驻
  /// 几百 KB 文本没有价值。装载时已经读盘，命中即用；未命中的源走引擎那条路。
  static final Map<String, String> _sourceTextCache = <String, String>{};

  /// 为老版本安装的源补齐探索页 / 分类目录 / 网络收藏结构（**不建引擎**，只读
  /// `.js` 文本）。
  ///
  /// ## 为什么必须补
  ///
  /// `explorePages` / `category` / `favorites` 都是后加的索引字段，用户已有的源在
  /// `installations.json` 里没有。不补的话这些源在探索页永远没有分类页签
  /// （除非重装），而「重装全部源」不该是升级的唯一出路。
  ///
  /// ## 为什么可以静态解析
  ///
  /// 只需要字面量结构：探索页是 `{title, type}`、分类是分组名/分类名/选项，
  /// 真实源里这些基本都是字面量。静态解析只覆盖字面量部分，表达式/动态 loader
  /// 一律标成「需要运行期补探」，由 `JsExploreProvider` 在首次打开该页时用引擎
  /// 补齐并写回。**不建引擎**是硬要求：31 个源各建一个会把启动拖垮。
  ///
  /// 解析失败/不确定时**保持 `null`（未知）**，不写空结果：注册层会按「未知」
  /// 给源占位入口（能力位声明了对应能力时），运行期首次打开时再补探。把
  /// 「解析不了」写成空数组会把一个源永久判成「没有」。
  static Future<void> _upgradeLegacyDeclarations(JsSourceStore store) async {
    final pending = <String>[
      for (final entry in index.entries)
        if (entry.value.explorePages == null ||
            entry.value.category == null ||
            entry.value.translations == null ||
            (entry.value.favorites == null &&
                entry.value.declaredCapabilities.contains('favorites')))
          entry.key,
    ];
    if (pending.isEmpty) return;
    final next = Map<String, JsSourceRecord>.from(index);
    var changed = false;
    for (final jsKey in pending) {
      final record = next[jsKey];
      if (record == null) continue;
      final String? text;
      try {
        text = await store.readSource(jsKey);
      } catch (error) {
        Log.warning('JS源', '$jsKey 读取源文件失败，探索页/分类结构保持未知：$error');
        continue;
      }
      if (text == null) continue;
      // 一次读盘同时补两个字段：两个字段都是后加的，老索引大概率都缺。
      var updated = record;
      var recordChanged = false;
      if (record.explorePages == null) {
        final parsed =
            parseExplorePagesFromSource(text, fallbackTitle: record.name);
        if (parsed == null) {
          // 找到了 `explore` 但一条都没解析出来 → 结构未知，留给运行期补探。
          Log.warning('JS源', '$jsKey 的 explore 声明无法静态解析，探索页结构待运行期补齐');
        } else {
          updated = updated.copyWith(explorePages: parsed);
          recordChanged = true;
        }
      }
      if (record.category == null) {
        final parsed = parseCategoryDeclarationFromSource(text);
        if (parsed == null) {
          Log.warning('JS源', '$jsKey 的 category 声明无法静态解析，分类结构待运行期补齐');
        } else {
          updated = updated.copyWith(category: parsed);
          recordChanged = true;
        }
      }
      if (record.favorites == null &&
          record.declaredCapabilities.contains('favorites')) {
        // 网络收藏：能力位说「有」，索引里没结构（老版本装的源）。
        // 静态解析能认出方法名就写确定结构；认不出（源里根本没有 `favorites =`）
        // 就写「空声明」——它比 null（未知）更弱，注册层不会给乐观入口，避免
        // 一个其实没有收藏能力的源凭空多一个点进去报错的标签。
        final parsed = parseFavoritesDeclarationFromSource(text);
        if (parsed == null) {
          Log.warning('JS源', '$jsKey 声明了 favorites 能力但源码里找不到 favorites 对象');
          updated = updated.copyWith(favorites: const JsFavoritesDeclaration());
        } else {
          updated = updated.copyWith(favorites: parsed);
        }
        recordChanged = true;
      }
      if (record.translations == null) {
        // 翻译表（venera `translation`）：后加的索引字段，老安装没有。静态解析只认
        // 字面量——真实源的翻译表全是字符串字面量，够用；解析不出（源里没这段）
        // 就写**空表**：null 会让本函数每次冷启动都重读一遍 `.js`，几十个源白白
        // 多几十次磁盘读取，而「没有翻译表」和「不知道」在展示层是同一个行为。
        final parsed = parseSourceTranslationsFromSource(text);
        updated = updated.copyWith(
            translations: parsed ?? const <String, Map<String, String>>{});
        recordChanged = true;
      }
      if (recordChanged) {
        next[jsKey] = updated;
        changed = true;
      }
    }
    if (!changed) return;
    _commitIndex(next);
    try {
      await store.saveIndex(index);
    } catch (error) {
      // 索引写失败只影响下次冷启动（会再解析一次），不该让启动失败。
      Log.warning('JS源', '探索页/分类结构写回索引失败（下次冷启动会重试）：$error');
    }
  }

  /// 取运行时；首次调用才建引擎并初始化，返回 null 表示未安装或初始化失败。
  static Future<JsSourceRuntime?> runtimeFor(String jsKey) async {
    final existing = runtimes[jsKey];
    if (existing != null) return existing;
    final store = _store, initJs = _initJs, record = index[jsKey];
    if (store == null || initJs == null || record == null) return null;
    final sourceText = await store.readSource(jsKey);
    if (sourceText == null) {
      Log.warning('JS源', '$jsKey 的源文件缺失');
      return null;
    }
    final host = JsEngineHost(sourceKey: jsKey);
    try {
      await host.init(
        initJs: initJs,
        dispatchMessage: (message) => _dispatch(message, jsKey),
      );
      host.eval(sourceText, name: '<$jsKey>');
      final className = _classNameOf(sourceText);
      if (className == null) {
        throw JsSourceError('$jsKey 里找不到 extends ComicSource 的类');
      }
      host.installInstance(className);
      // 源可有可无的 init()：venera 在实例化后调用它做静态数据准备
      // （如 jm 的 apiDomains）。不调用会导致源内部状态未初始化，
      // 表现为 "cannot read property of undefined"。
      if (host.hasPath('__jsSource', 'init')) {
        // callPath 的返回类型是 Object?（静态不是 Future），但 JS 的 async init
        // 会返回 Promise → 用 Future.sync 解包，语义等价于 await。
        await Future<Object?>.sync(() => host.callPath('__jsSource', 'init'));
      }
      budgetFor(jsKey).reset();
      final runtime = JsSourceRuntime(record: record, host: host, store: store);
      runtimes[jsKey] = runtime;
      _lastInitFailures.remove(jsKey);
      return runtime;
    } catch (error, stack) {
      Log.error('JS源', '$jsKey 初始化失败：$error\n$stack');
      // 记住原始错误：`runtimeFor` 的契约一直是「吞错返回 null」，但只返回 null
      // 就让上层既说不出原因、也分不清「这个引擎根本跑不了这个源」和「这次没建
      // 起来」。`load_outcome.dart` 据此给出诚实的出路（重装 / 更新应用 / 重试）。
      _lastInitFailures[jsKey] = error;
      host.dispose();
      return null;
    }
  }

  /// 每个源最近一次「建引擎失败」的原始错误；成功一次即清除。
  ///
  /// 只给 [JsInitFailureAnalysis] 用（见 `load_outcome.dart`），不参与控制流：
  /// 是否允许重试只看「失败发生在哪个阶段」，不看这个对象存不存在。
  static final Map<String, Object> _lastInitFailures = <String, Object>{};

  /// 该源最近一次建引擎失败的原始错误；没失败过（或已成功）返回 null。
  ///
  /// 仅供诊断与文案归因；**不要**用它决定"要不要重试"——那是阶段问题，见
  /// `load_outcome.dart` 的说明。
  static Object? lastInitFailureOf(String jsKey) => _lastInitFailures[jsKey];

  /// 仅测试用：清掉失败记录，避免用例之间串味。
  @visibleForTesting
  static void resetInitFailuresForTesting() => _lastInitFailures.clear();

  static Future<void> remove(String jsKey) async {
    runtimes.remove(jsKey)?.dispose();
    _dataCache.remove(jsKey);
    // 该源的网络收藏游标一并作废：重装后是新的源，旧游标里的站点链接很可能已失效。
    resetJsFavoriteState(jsKey);
    // 先提交内存新索引，再落盘：`saveIndex` 读的是同一个 [index]。
    final nextIndex = Map<String, JsSourceRecord>.from(index)..remove(jsKey);
    _commitIndex(nextIndex);
    await _store?.removeSourceFiles(jsKey);
    await _store?.saveIndex(index);
    // 索引已经变了：让上层注册表同步移掉这一项，否则来源列表会留下点进去报错的空壳。
    onIndexChanged?.call();
  }

  /// 把探测到的搜索选项声明写回某个源的索引记录（内存 + 磁盘）。
  ///
  /// ## 为什么要有这个「补写」入口
  ///
  /// `searchOptions` 是后加的持久化字段，老版本装的源索引里没有。运行期探测能
  /// 探到，但**不写回索引**的话每次冷启动都要重新建引擎探测（30 个源逐个探 =
  /// 每次进搜索页卡顿）。补写一次后 [JsSourceRecord.declaredSearchOptions]
  /// 就是权威来源，搜索页首帧直读。
  ///
  /// ## 入参为什么是声明而不是 UI 形态的 `SearchOptionGroup`
  ///
  /// `SearchOptionGroup` 定义在 `comic_source.dart`（上层），本文件在
  /// `js_source/` 内层；反向 import 会成环。调用方（`ComicSource`）负责把
  /// UI 形态转成声明再传进来。
  ///
  /// 写失败（磁盘满 / 权限）只记 warning：补写是优化，不该让调用方失败——
  /// 内存里的声明仍然可用，下次冷启动再补一次即可。
  static Future<void> recordSearchOptions(
      String jsKey, List<SearchOptionDeclaration> declarations) async {    final record = index[jsKey];
    if (record == null) return;
    if (declarations.isEmpty) return;
    final updated = record.copyWith(searchOptions: declarations);
    final nextIndex = Map<String, JsSourceRecord>.from(index)..[jsKey] = updated;
    _commitIndex(nextIndex);
    try {
      await _store?.saveIndex(index);
    } catch (error) {
      Log.warning('JS源', '$jsKey 的搜索选项声明写回索引失败（下次冷启动再试）：$error');
    }
    onIndexChanged?.call();
  }

  /// 把运行期补探到的探索页结构写回某个源的索引记录（内存 + 磁盘）。
  ///
  /// ## 为什么需要「补写」入口
  ///
  /// `explorePages` 是后加的持久化字段，老索引里没有；`JsSources.load()` 会先尝试
  /// 静态解析（见 [_upgradeLegacyDeclarations]），但个别源可能写得让静态
  /// 解析无法确定（例如 type 由表达式拼出）。这种源在探索页首次被打开时由
  /// `JsExploreProvider` 用引擎补探一次，结果经本方法落盘 —— 下次冷启动就是
  /// 纯内存读取，不必再探。
  ///
  /// 与 `recordSearchOptions` 的区别：这里**允许写空数组**。空数组的语义是
  /// 「明确探过，没有可用 explore 页」，与「字段缺失（未知）」不是一回事。
  ///
  /// 写失败（磁盘满 / 权限）只记 warning：补写是优化，不该让调用方失败。
  ///
  /// ⚠️ **刻意不调 `onIndexChanged`**：那个回调的用途是「让上层来源列表重建」，
  /// 而探索页结构不参与 `ComicSource` 的注册与搜索选项注册，调了只会白白触发
  /// 一次全量重建 —— 若此刻正好有探索请求在途，Provider 实例被换掉会被
  /// `ExploreRegistry` 判成「上下文已变化」，把一次本可成功的加载变成报错。
  /// 新结构在页面下一次 `refreshContext()` 时自然生效。
  static Future<void> recordExplorePages(
      String jsKey, List<JsExplorePageRecord> pages) async {
    final record = index[jsKey];
    if (record == null) return;
    final updated = record.copyWith(explorePages: pages);
    final nextIndex = Map<String, JsSourceRecord>.from(index)..[jsKey] = updated;
    _commitIndex(nextIndex);
    try {
      await _store?.saveIndex(index);
    } catch (error) {
      Log.warning('JS源', '$jsKey 的探索页结构写回索引失败（下次冷启动再试）：$error');
    }
  }

  /// 把运行期补探到的分类结构写回某个源的索引记录（内存 + 磁盘）。
  ///
  /// 与 [recordExplorePages] 同因：`category` 是后加的持久化字段，老索引没有；
  /// 静态解析覆盖不到的部分（表达式分类、动态 loader）由
  /// `JsExploreProvider` 在用户首次打开分类页时补探一次，结果经本方法落盘。
  ///
  /// 写入前先做 [JsCategoryDeclaration.persistedForm]：动态分组的条目会随
  /// 运行环境变化，**不能**落盘成静态真相；保留动态标记，下次冷启动再运行期现算。
  ///
  /// 同样**刻意不调 `onIndexChanged`**，理由见 [recordExplorePages] 的说明：
  /// 分类结构不参与来源列表注册，重建 Provider 只会让在途请求被判上下文变化。
  static Future<void> recordCategoryDeclaration(
      String jsKey, JsCategoryDeclaration declaration) async {
    final record = index[jsKey];
    if (record == null) return;
    final updated = record.copyWith(category: declaration.persistedForm());
    final nextIndex = Map<String, JsSourceRecord>.from(index)..[jsKey] = updated;
    _commitIndex(nextIndex);
    try {
      await _store?.saveIndex(index);
    } catch (error) {
      Log.warning('JS源', '$jsKey 的分类结构写回索引失败（下次冷启动再试）：$error');
    }
  }

  /// 把运行期补探到的网络收藏能力结构写回某个源的索引记录（内存 + 磁盘）。
  ///
  /// ## 为什么需要「补写」
  ///
  /// `favorites` 是后加的索引字段。老版本装的源没有它 → 注册层只能按能力位给
  /// **乐观声明**（把 `loadComics` / `loadNext` 都当存在）。一旦真的调用发现方法
  /// 不存在，就必须把「确认过的真实结构」落盘，否则每次冷启动都会重新乐观一次，
  /// 让用户反复撞同一个错误。
  ///
  /// 与 `recordExplorePages` 一样**刻意不调 `onIndexChanged`**：那个回调会让
  /// 注册表重建 `FavoriteData`，把正在进行的翻页游标／页面状态一起换掉。
  /// 新结构在下一次注册时自然生效（失败的那次调用已经给了用户明确原因）。
  static Future<void> recordFavoritesDeclaration(
      String jsKey, JsFavoritesDeclaration declaration) async {
    final record = index[jsKey];
    if (record == null) return;
    if (record.favorites == declaration) return;
    final nextIndex = Map<String, JsSourceRecord>.from(index)
      ..[jsKey] = record.copyWith(favorites: declaration);
    _commitIndex(nextIndex);
    try {
      await _store?.saveIndex(index);
    } catch (error) {
      Log.warning('JS源', '$jsKey 的网络收藏能力写回索引失败（下次冷启动再试）：$error');
    }
  }

  static Future<void> disposeAll() async {
    for (final runtime in runtimes.values) {
      runtime.dispose();
    }
    runtimes.clear();
    // 网络收藏的翻页游标与「全部」id 只属于「这些引擎还活着」的这段时间：
    // 引擎全释放后游标一定过期（ehentai 的 next 是带一次性参数的站点链接）。
    resetJsFavoriteState();
  }

  /// 安装一个源：静态解析类名 → 用临时引擎读出元信息 → 写盘 → 登记索引。
  /// 失败时不留半成品（全部解析成功才写文件与索引）；返回 null 表示失败（已记日志）。
  ///
  /// [refuseExistingKey] 为 true 时，key 已存在就**不覆盖**，改抛 [JsSourceKeyConflict]。
  ///
  /// 为什么需要这个开关：本方法默认对同 key 是**静默覆盖**，这与手工安装的语义
  /// 一致（同名重装＝升级，venera 的「重新加载」也是这个语义），但备份导入绝不能
  /// 这样——`nhentai` 的六个文件共用同一 key，静默覆盖会把用户已装好的源换掉，
  /// 还让用户以为都导入成功了（88 号计划 §9.3）。导入链路传 true，手工安装传
  /// false（默认）。
  ///
  /// [onFailure] 在安装失败（不含 [JsSourceKeyConflict]）时把原始错误交给调用方。
  /// 为什么需要：本方法的既有契约是「吞错只返回 null + 记日志」，不让单个源拖垮
  /// 调用方；但导入要逐条给出失败原因，只拿到 null 就只剩「安装失败」四个字。
  /// 回调里**不要抛错**，它运行在安装的 catch 分支上。
  static Future<String?> install(
    String jsText, {
    String? sourceUrl,
    Map<String, dynamic>? initialData,
    bool refuseExistingKey = false,
    void Function(Object error, StackTrace stack)? onFailure,
  }) async {
    final store = _store, initJs = _initJs;
    if (store == null || initJs == null) {
      Log.error('JS源', '存储未初始化，无法安装');
      return null;
    }

    final className = _classNameOf(jsText);
    if (className == null) {
      Log.error('JS源', '源文件里找不到 extends ComicSource 的类');
      return null;
    }

    final host = JsEngineHost(sourceKey: '__install__');
    // 已写盘的源文件 key，失败时用它回滚，避免留下索引里没有的孤儿文件。
    String? writtenKey;
    try {
      await host.init(
        initJs: initJs,
        // 安装期要执行 `new Class()`，类字段初始化器会调用宿主方法，不能一刀切拒绝。
        dispatchMessage: (message) =>
            _installPhaseDispatch(message, sourceKey: '__install__'),
      );
      host.eval(jsText, name: '<install>');
      // ⚠️ 全仓唯一的 `new <源类>()` 入口（engine.dart:79 只在这一处被调用）。
      host.installInstance(className);

      final key = _asString(host.readPath('__jsSource', 'key'));
      if (key == null || key.isEmpty) {
        Log.error('JS源', '源未声明 key');
        return null;
      }
      // 同 key 覆盖检查必须放在**任何写盘之前**：本方法默认覆盖，而备份导入要求
      // 「保留原有源」。在这里（读完 key、还没读元信息与写文件）拦掉，既不产生
      // 任何磁盘副作用，也不让冲突源白跑一遍字段解析。
      if (refuseExistingKey && index.containsKey(key)) {
        throw JsSourceKeyConflict(key);
      }
      final name = _asString(host.readPath('__jsSource', 'name')) ?? key;
      final version = _asString(host.readPath('__jsSource', 'version')) ?? '0.0.0';
      final minAppVersion = _asString(host.readPath('__jsSource', 'minAppVersion')) ?? '0.0.0';
      final url = _asString(host.readPath('__jsSource', 'url')) ?? '';

      // settings 里可能含 callback 函数（_JSFunction），必须净化后才能落盘。
      //
      // ⚠️ 这一步失败必须**中止安装**，不能把空表写进索引：索引里那份声明是
      // `load_setting` 的唯一回退依据（`storage_handlers.dart`）。写成空表就等于
      // 告诉运行期「这个源没有任何设置项」，源的 `init()` 一旦 `loadSetting(...)`
      // 就抛 `Setting not found`、引擎永远建不起来；而界面据此提示「重新安装」，
      // 重装又走到同一条路径——用户会陷入重装也修不好的死循环。
      // 旧代码在这里 `if (rawSettings is Map)` 静默跳过非 Map 情况，正是该死循环。
      final declaredSettings = await collectDeclaredSettings(host);
      if (declaredSettings == null) {
        throw JsSourceError(
            '该源的设置声明读不出来（安装期多次重读仍不完整），'
            '已中止安装以免写出只能用一半的安装记录');
      }

      // 能力探测：源把能力对象挂在实例上，null 表示不支持。
      const capabilityNames = ['search', 'explore', 'comic', 'account', 'favorites', 'category'];
      final declaredCapabilities = [
        for (final cap in capabilityNames)
          if (host.readPath('__jsSource', cap) != null) cap,
      ];

      // 账号能力元信息：只读「有没有 + 结构性数据」，**不读函数本体**
      // （函数无法序列化，读出来会让 saveIndex 抛错）。装源时存一次，
      // 之后账号页 / 登录页不必为了知道「这个源能不能网页登录」而先建引擎。
      final account = _readAccountCapability(host);

      // 探索页结构：同样**只读静态字段**。装源时登记一次，探索页首帧就能直接
      // 建描述符；否则 30 多个源各建一次引擎会把探索页拖垮。
      //
      // 探测失败（引擎还在但 eval 抛错）返回 null = 结构未知，不影响安装：
      // 老索引升级路径（`JsSources.load` 的静态解析）与运行期补探都能接上。
      final explorePages = _readExplorePages(host);

      // 分类目录结构：与探索页同理，**只读静态字段**（分组名/分类名/选项/
      // 榜单标记），绝不把 loader 或 load 函数读回来。`category` 对象不存在
      // （能力位没声明）时写 `none`（明确没有）；能力位声明了却探不到结构时
      // 写 null（未知），让注册层先占位、运行期补探——这两种语义不能合并。
      final category = declaredCapabilities.contains('category')
          ? (_readCategoryDeclaration(host) ?? JsCategoryDeclaration.unknown)
          : JsCategoryDeclaration.none;

      // 标签翻译声明（venera `comic.enableTagsTranslate`）：装源时读一次布尔，
      // 读不到按 false（与 venera 的 `?? false` 同口径）。只读布尔、不读
      // `comic` 整包 —— 里面全是 loadInfo / loadEp 这类函数，整包读回会带
      // `_JSFunction`，审计能力元信息时记录过的那个坑会让源直接装不上。
      final enableTagsTranslate = _readEnableTagsTranslate(host);

      // 源自带的翻译表（venera `translation`，索引里存 `translations`）：装源时
      // 读一次就够。值全是字符串字面量，但不信任源——规范化会过滤非字符串项，
      // 免得 `jsonEncode` 在写索引时崩掉。
      final translations = _readTranslations(host);

      // 网络收藏能力（venera `favorites`）：只读「有没有这些方法 + multiFolder」，
      // 函数本体一律不读（同上：`_JSFunction` 无法序列化，读了让源装不上）。
      //
      // 能力位没声明 `favorites` → 写一个空的声明（`canList == false`），语义是
      // 「明确没有网络收藏」，注册层据此不挂 `FavoriteData`。
      // 声明了但探不到结构（eval 抛错）→ `_readFavoritesDeclaration` 返回
      // **null**（未知），注册层据此按能力位给乐观声明。⚠️ 这里**不能**退回空声明：
      // 空声明非 null，`jsFavoriteDataFor` 的 `record?.favorites ?? 乐观` 就走不到
      // 乐观分支，会被当成「明确没有」而不给入口——真机上出现过「源声明了 favorites、
      // 网页也有收藏，App 里却没有网络收藏入口」。
      final favorites = declaredCapabilities.contains('favorites')
          ? _readFavoritesDeclaration(host)
          : const JsFavoritesDeclaration();

      final record = JsSourceRecord(
        key: key,
        name: name,
        version: version,
        minAppVersion: minAppVersion,
        url: url,
        installedAt: DateTime.now(),
        sourceUrl: sourceUrl,
        declaredSettings: declaredSettings,
        declaredCapabilities: declaredCapabilities,
        account: account,
        explorePages: explorePages,
        category: category,
        enableTagsTranslate: enableTagsTranslate,
        favorites: favorites,
        translations: translations,
      );

      // 全部解析成功后才写盘。顺序：.js → .data → 索引 → 最后才提交内存。
      // 索引写成功前不改内存，避免失败时留下「内存有、磁盘无」的半成品。
      await store.writeSource(key, jsText);
      writtenKey = key;
      if (initialData != null && initialData.isNotEmpty) {
        for (final entry in initialData.entries) {
          await store.writeDataValue(key, entry.key, entry.value);
        }
      }
      final nextIndex = Map<String, JsSourceRecord>.from(index)..[key] = record;
      await store.saveIndex(nextIndex);
      // 到这里磁盘全部成功，才提交内存。
      _commitIndex(nextIndex);
      _dataCache[key] = initialData == null
          ? <String, dynamic>{}
          : Map<String, dynamic>.from(initialData);
      // 「N 项」是排查「重装后设置声明仍然缺失」的第一手证据：源真正声明了几项
      // 一眼可见，不必再去翻 installations.json。空声明走不到这里（上面已中止）。
      Log.info('JS源', '已安装 $key（$name）v$version，'
          '设置声明 ${declaredSettings.length} 项（${declaredSettings.keys.join(",")}）');
      // 索引已经提交：通知上层注册表把新源加进来源列表（导入后无需重启）。
      onIndexChanged?.call();
      return key;
    } on JsSourceKeyConflict {
      // 冲突不是「安装过程出错」：此时还什么都没写，无需回滚；也不能被下面的兜底
      // catch 吞成 null —— 调用方要据此把「key 被占用、原有源保留」和「源本身
      // 装不上」分开报给用户。
      rethrow;
    } catch (error, stack) {
      // 一、把失败原因写清楚再交给调用方（导入会逐条展示给用户）。这条路径
      //     最需要「说人话」：用户已经照旧提示重装过、还是不行，再给一句
      //     「安装失败」等于什么都没说。
      final reason = error is JsSourceError ? error.message : '$error';
      Log.error('JS源', '安装失败：$reason\n$stack');
      // 二、先回调真实原因，再做回滚（回调里不要抛错）。
      onFailure?.call(error, stack);
      // 回滚：失败时删掉可能已写的源文件，避免留下孤儿（索引里没有它）。
      if (writtenKey != null) {
        try {
          await store.removeSourceFiles(writtenKey);
        } catch (_) {
          // 回滚失败不影响返回，只记日志。
          Log.warning('JS源', '安装失败后清理残留文件时出错');
        }
      }
      return null;
    } finally {
      // 本轮安装的预算窗口收尾：不清理会让 __install__ 的预算器常驻预算表，
      // 且下一次安装会撞在上一次累计的计数上。
      _installPhaseBudgetOpen = false;
      disposeBudget('__install__');
      host.dispose();
    }
  }

  /// 把 JS 侧读回来的值转成字符串；非字符串返回 null。
  static String? _asString(Object? value) => value == null ? null : '$value';

  /// 把 JS 侧读回来的值转成可 JSON 序列化的 Dart 值；不可序列化的值整项丢弃。
  ///
  /// 只给 [probeSettingCallback] 与账号元信息这类**非 settings 链路**用。settings
  /// 的声明必须走 [collectDeclaredSettings]：那里会解析同一份声明、逐键比较类型，
  /// 这里返回的「净化后值」看不出源到底声明了什么，掩盖了「类字段被覆盖成 null」
  /// 一类的结构问题（见 [collectDeclaredSettings] 的说明）。
  static Object? _sanitizeValue(Object? value) =>
      _sanitizeValueInner(value, _dropValue);

  /// 不可序列化的值的占位标记（内部用，不出现在结果里）。
  ///
  /// ⚠️ 必须是 `static final` 而不是 `static const`：Dart 对 `const Object()` 会做
  /// 规范化，`const Object() == const Object()` 且 `identical` 为 true，而 Dart 能
  /// 通过 `identical` 判等的最短路径直接返回 true，不比较对象身份。若这里是
  /// const，源声明里任何一个字面量 `const Object()` 都会被诱饵判定为「不可序列化」
  /// 而整项被丢掉。改成 final 后每次运行取同一个**非 const**实例，只有本函数自己
  /// 返回的哨兵才会与它 identical。
  static final Object _dropValue = Object();

  /// 递归净化；[sentinel] 是「无法序列化」的唯一标记值。
  ///
  /// 显式传参而不是读静态字段：两个函数共用同一份实现时必须拿到**同一个**实例，
  /// 否则 `identical` 判断会跨函数失效。纯函数形态也让回归测试能直接注入自己的
  /// 哨兵，断言「字面量 Object() 不会被误判」。
  static Object? _sanitizeValueInner(Object? value, Object sentinel) {
    if (value == null || value is String || value is num || value is bool) {
      return value;
    }
    if (value is List) {
      final out = <Object?>[];
      for (final item in value) {
        final sanitized = _sanitizeValueInner(item, sentinel);
        if (!identical(sanitized, sentinel)) out.add(sanitized);
      }
      return out;
    }
    if (value is Map) {
      final out = <String, dynamic>{};
      for (final entry in value.entries) {
        final sanitized = _sanitizeValueInner(entry.value, sentinel);
        if (!identical(sanitized, sentinel)) out['${entry.key}'] = sanitized;
      }
      return out;
    }
    return sentinel;
  }

  /// 安装期探测：源实例的 `settings[settingKey].callback` 是不是函数。
  ///
  /// 返回 `true` / `false`；**探测本身抛错时返回 null**（「不知道」），不冒充
  /// 「没有」——例如 `wnacg.js` 的 `settings` 是 getter，可能在安装期上下文里
  /// 抛错，把它当 false 会永久跳过本来能用的按钮。
  ///
  /// ## 为什么用字符串下标，而不是 `hasPath` 或点号路径
  ///
  /// 设置键来自不可信的外部源文件，可能含 `.`（如 `a.b`）或引号。`hasPath`
  /// 按 `.` 拆路径：`settings.a.b` 会被当成两级属性，指向根本不存在的对象；
  /// 带引号的键更会直接拼出 `SyntaxError`。这里用 [jsStringKeyLiteral] 编码成
  /// JS **双引号字符串字面量**再作下标，键内容不会改变表达式结构。
  ///
  /// ## 只取布尔，不读函数本体
  ///
  /// 表达式只返回 `typeof item.callback === "function"` 的布尔结果。把函数读到
  /// Dart 侧会得到 `_JSFunction`，既无法序列化（落盘会抛），也没有调用价值。
  ///
  /// 成本：每个 callback 项（+ 冻结声明的保底一次）一次 eval。真实源里 callback
  /// 项通常 0–2 个（`jm` 两个），而安装本身就要建引擎并执行整个源文件，这点开销
  /// 可以忽略。
  static bool? probeSettingCallback(JsEngineHost host, String settingKey) {
    try {
      final result = host.eval(
        '(() => {'
        ' const settings = globalThis.__jsSource && globalThis.__jsSource.settings;'
        ' if (!settings || typeof settings !== "object") return false;'
        ' const item = settings[${jsStringKeyLiteral(settingKey)}];'
        ' return !!item && typeof item.callback === "function";'
        ' })()',
        name: settingCallbackProbeEvalName,
      );
      // 引擎把 JS 布尔转成 Dart bool；其它形态说明表达式没按预期求值（引擎
      // 版本差异 / 被源改写了全局），按「不知道」处理，不硬猜成 true/false。
      return result is bool ? result : null;
    } catch (error) {
      Log.warning('JS源', '探测设置项「$settingKey」的 callback 失败（按未知处理）：$error');
      return null;
    }
  }

  /// 安装期真正「读设置声明」的唯一实现：读一遍 → 逐键解析 → 核对类型。
  ///
  /// ## 为什么不能只 `readPath('__jsSource', 'settings')` 再整包净化
  ///
  /// 那份「读回来的对象」可能**不是源作者写的那份声明**：
  ///
  /// - `settings` 是类字段时，会被基类的 `settings = null` 先行初始化，随后才被
  ///   子类字段覆盖；源若有 `init()` 或任意运行期代码重新赋值 `this.settings`，
  ///   读的时机不同结果就不同；
  /// - `settings` 是 getter 时（`wnacg.js` 就是），每次访问都**现取现建**，读到的
  ///   是那一刻 `this` 与静态字段共同算出的对象。
  ///
  /// 一旦某一刻把 `this.settings` 读成 `null` / 空对象，旧的安装流程照样会「成功」
  /// 并把空表写进索引：索引里此后**没有任何一份声明**，而源 `init()` 里的
  /// `loadSetting('refreshDomainsOnStart')` 立刻抛 `Setting not found`，引擎永远
  /// 建不起来。用户按界面提示「删除 → 重装」，只会重复这条路径（安装窗口从不给
  /// 源自己的异步代码执行机会），于是**重装也照样坏**。
  ///
  /// 所以这里不信任「一次读到的形态」，只信**解析结果**：
  ///
  /// 1. 读一次 `settings`，[normalizeDeclaredSettings] 逐键解析成索引形态；
  /// 2. 空、或某项解析不出 `type`、或某些项不是对象 → 视为「本次没读全」；
  /// 3. 冻结当前读到的对象（避免后续读取又触发 getter 现算），让出事件循环让源
  ///    自己排队的微任务 / 已到期定时器跑完，再读一次；
  /// 4. 任何一次读到完整声明就立刻返回；否则每隔一会儿重试，三轮为限；
  /// 5. 全都不完整 → 返回 null，**不写进索引**。宁可让安装失败并给出原因，也不能
  ///    在索引里留一份「声明为空」，那会变成「每次启动都报未登记设置项」的死循环。
  ///
  /// ## 返回值
  ///
  /// 返回索引形态 `{键: {title, type, ...}}`；`null` 表示「这次读到的设置声明
  /// 结构不可用」。调用方（[install]）必须把它当失败处理。
  /// 源声明的 `settings` 处于什么状态。
  ///
  /// ## 为什么不能只看「属性存不存在」
  ///
  /// `assets/js_source/init.js:701` 里 `ComicSource` **基类**有占位：
  /// ```js
  /// settings = null;
  /// ```
  /// 于是 `"settings" in instance` 对**每一个**源都成立——用它判断「源有没有声明
  /// 设置项」会被基类占位骗过去：`ccc.js` 这种压根不写 `settings` 的源仍判成
  /// 「有声明但读不出来」，继续中止安装。真机实测就是这样：改完 `in` 判据重装，
  /// 日志里连新加的「源没有声明 settings」都没出现，仍是老的三次重读后中止。
  ///
  /// 所以判据必须是**值**：基类占位是 `null`，子类没覆盖就一直是 `null`。
  ///
  /// ## 三种状态
  ///
  /// * `absent`：值是 `null` / `undefined` —— 源没有设置项（基类占位未被覆盖）。
  ///   **必须正常安装**，空表就是正确记录。
  /// * `present`：有实际值 —— 去读它（可能是 getter，`wnacg.js` 即如此）。
  /// * `broken`：读值时抛错 —— 声明坏了，走重试；仍失败则中止安装。
  static String _settingsDeclarationState(JsEngineHost host) {
    try {
      final result = host.eval(
        '(() => {'
        ' const s = globalThis.__jsSource;'
        ' if (!s) return "absent";'
        ' try {'
        '   const v = s.settings;'
        // 基类占位 `settings = null`：子类没覆盖 = 源没有设置项。
        '   if (v === null || v === undefined) return "absent";'
        '   return "present";'
        ' } catch (e) { return "broken"; }'
        ' })()',
        name: '<probe settings>',
      );
      return result is String ? result : 'broken';
    } catch (error) {
      Log.warning('JS源', '探测源 settings 状态失败（按坏处理）：$error');
      return 'broken';
    }
  }

  static Future<Map<String, Map<String, dynamic>>?> collectDeclaredSettings(
    JsEngineHost host,
  ) async {
    // ① 源没有设置项（基类 `settings = null` 占位，子类没覆盖）→ 空表是
    // **正确记录**，直接返回，不进重试。
    //
    // 真机实测：`CCC追漫台` / `H-Comic` / `hitomi.la` 等 9 个源本来就不写 `settings`，
    // 旧代码把「读到 0 项」一律当成「读坏了」→ 冻结重读 3 次 → 中止安装，
    // 用户看到的是「这部分源全部安装失败」。这是把「没有」误判成「读不到」。
    if (_settingsDeclarationState(host) == 'absent') {
      Log.info('JS源', '源没有设置项（基类 settings 为 null）—— 按空声明安装');
      return const <String, Map<String, dynamic>>{};
    }

    // ② 源声明了 `settings`（`present`）或读值时抛错（`broken`），两种都要读值。
    // 它可能是普通对象，也可能是 getter（`wnacg.js`），
    // 而 getter 可能首帧返回空对象、等内部 `loadSetting` / 异步加载完成后才有项。
    // 所以「读到空对象」不能立刻采信，必须走完冻结重读；但**重读后仍是空对象**
    // 就该按合法空表接受——那是「声明了但里面没有项」，不是读失败。
    //
    // 与之相对，「读到 null / 非 Map」（getter 抛错、值还没就绪）才是真读失败，
    // 走完重试仍失败就该中止，避免写出只能用一半的索引。
    var sawEmptyObject = false;

    Object? raw = _readSettingsValue(host);
    if (raw is Map && raw.isEmpty) sawEmptyObject = true;
    var snapshot = normalizeDeclaredSettings(raw, host: host);
    if (snapshot != null && _isTrustworthyDeclaredSettings(snapshot)) {
      return snapshot;
    }
    Log.warning('JS源',
        '安装期的设置声明读不完整（第一次读到 ${snapshot?.length ?? 0} 项），'
        '尝试冻结并重读');
    _freezeCurrentSettings(host);
    // 让位：源自己排队但还没跑的微任务（Promise.then / queueMicrotask）与已到期
    // 的定时器都在这一刻跑完。不让位就重读，等于再读一遍同一个坏值；这也正是
    // 「界面提示重装、重装后照样坏」的成因之一——安装窗口从来没给这些回调机会。
    await Future<void>.delayed(const Duration(milliseconds: 1));
    for (var attempt = 0; attempt < _settingsRecoveryRounds; attempt++) {
      final nextRaw = _readSettingsValue(host);
      // 每一轮都可能从「空对象」变成「有项」，所以标志必须**逐轮重算**，
      // 不能用 OR 累积：首帧空、第二轮就有项的源不该被当成空声明。
      sawEmptyObject = nextRaw is Map && nextRaw.isEmpty;
      final next = normalizeDeclaredSettings(nextRaw, host: host);
      if (next != null && _isTrustworthyDeclaredSettings(next)) {
        if (attempt > 0) {
          Log.info('JS源', '第 ${attempt + 1} 次读取拿到了完整设置声明：'
              '${next.length} 项（${next.keys.join(",")}）');
        }
        return next;
      }
      snapshot = next;
      if (attempt + 1 < _settingsRecoveryRounds) {
        _freezeCurrentSettings(host);
        await Future<void>.delayed(
            Duration(milliseconds: 1 + attempt * 3));
      }
    }
    // ③ 重试到底仍然「稳定地读到空对象」→ 源确实声明了 settings 但里面没有项，
    // 按合法空表安装（不是读失败）。
    if (sawEmptyObject) {
      Log.info('JS源', '源声明了 settings 但里面没有设置项 —— 按空声明安装');
      return const <String, Map<String, dynamic>>{};
    }
    Log.error('JS源',
        '设置声明在 $_settingsRecoveryRounds 次尝试后仍不可用'
        '（最后一次读到 ${snapshot?.length ?? 0} 项）');
    return null;
  }

  /// 声明「算不算读全了」：能把每一项解析出 `type` 才算。
  ///
  /// 只判断「有没有 key」不够——源的声明可能整体错位（如把数组当对象），
  /// 那种形态解析器会整项跳过，索引里留下一条永远用不上的声明。
  static bool _isTrustworthyDeclaredSettings(
      Map<String, Map<String, dynamic>> candidate) {
    if (candidate.isEmpty) return false;
    final parsed = parseSourceSettings(candidate, sourceLabel: '安装期');
    if (parsed.isEmpty) return false;
    // 声明的键与解析出的键必须一致：解析器每题都要一个非空 type，缺了就跳过。
    return parsed.length == candidate.length;
  }

  /// 带保护地读一次 `settings`；引擎抛错时按「读不到」处理（返回 null）。
  ///
  /// 不在这里吞成空表：空表与「没有设置项」在索引里不可区分，正是坏索引的来源。
  static Object? _readSettingsValue(JsEngineHost host) {
    try {
      return host.readPath('__jsSource', 'settings');
    } catch (error) {
      Log.warning('JS源', '读取源设置声明失败（会重试）：$error');
      return null;
    }
  }

  /// 把源当前的 `settings` 冻结成快照，让后续的重复读取不再运行 getter。
  ///
  /// 为什么必须冻结：`wnacg.js` 的 `settings` 是 getter，每次访问都会用
  /// `Wnacg.domains` 重新拼一遍选项。若存在**运行期**代码改 `Wnacg.domains`，
  /// 两次读到的对象就不同——这里用 defineProperty 把读到的**这一份**钉住，
  /// 后续读取返回同一个对象，才能区分「源真的改了声明」与「getter 每次现算」。
  static void _freezeCurrentSettings(JsEngineHost host) {
    try {
      // 揭示顺序只能是「defineProperty → delete 自有属性 → 重读原型访问器」：
      // - 直接 delete 会让 getter 被**重新调用**，钉住的是一份新对象；
      // - 先 defineProperty 把当前值按数据属性写进实例遮蔽原型，再把实例上的
      //   自有属性删掉，删除操作只会碰到刚写的那份数据，不触发原型上的 getter。
      // 之后 `this.settings` 在实例链上先命中原型访问器，返回的仍是同一个对象。
      host.eval(
        '(() => {'
        ' const src = globalThis.__jsSource;'
        ' if (!src) return;'
        ' const current = src.settings;'
        ' Object.defineProperty(src, "settings", {'
        '   value: current, writable: true, enumerable: true, configurable: true });'
        ' delete src.settings;'
        ' return true;'
        ' })()',
        name: '<freeze settings>',
      );
    } catch (error) {
      // 冻结失败不影响主流程：后续读取仍然拿得到值，只是可能每次不同。
      Log.warning('JS源', '冻结设置声明快照失败（继续常规读取）：$error');
    }
  }

  /// 一次「读声明 + 让位」的往返次数上限。
  ///
  /// 取值偏小：安装本身是在 UI isolate 上同步跑的，每次让位都要等一个事件循环
  /// 周期。真实源里这个窗口只需要跑完微任务；源若是在长定时器里破坏声明，
  /// 再多等几轮也追不上（那种源重装必然失败，会给用户明确原因而不是写坏索引）。
  static const int _settingsRecoveryRounds = 3;

  /// 把 JS 侧读回来的原始 `settings` 值整理成索引里存的那一形态。
  ///
  /// 这一步只做**结构判断**，不做「猜默认值」：猜默认值是运行期
  /// `resolveSourceSettingValue` 的职责，这里多猜一层只会让索引与源再次不同步。
  ///
  /// - 不是 Map（`null` / `undefined` / 数组 / 字符串）→ null：调用方据此走重读；
  /// - 某一项不是对象 → **整份**判为 null：这是「读到一半」的典型形态（如把数组
  ///   当对象读），局部接受会得到一份缺项的声明，正是 `Setting not found` 的来源；
  /// - 一项都解析不出 `type` → 整份判为 null（空对象同理），理由见
  ///   [collectDeclaredSettings] 的说明。
  ///
  /// ## 为什么要和 [SourceSettingDeclaration] 用同一个解析器判定
  ///
  /// 索引里存的东西只有一个消费者：`loadSetting`。所以判据必须是「`loadSetting`
  /// 能不能用这一项」，而不是「看起来像不像一项声明」。解析器跳过的项，在
  /// `loadSetting` 里就是 `Setting not found`，必须在写盘前拦住。
  static Map<String, Map<String, dynamic>>? normalizeDeclaredSettings(
    Object? raw, {
    JsEngineHost? host,
  }) {
    if (raw is! Map) return null;
    // 空对象在这里仍返回 null：本函数是**底层归一化**，它不知道调用方是安装期
    // 还是运行期恢复。空表在这里意味着「什么都没有」，交给调用方判断那是
    // 「源没有设置项」（安装期由 [_settingsDeclarationState] 分流）还是「读坏了」。
    if (raw.isEmpty) return null;
    final out = <String, Map<String, dynamic>>{};
    for (final entry in raw.entries) {
      final settingKey = '${entry.key}';
      if (settingKey.isEmpty) return null;
      final setting = _sanitizeDeclaredSetting(entry.value);
      if (setting == null) {
        Log.warning('JS源', '设置项「$settingKey」不是可用的声明对象，整份声明作废');
        return null;
      }
      // callback 项的函数本体在净化时被丢掉（无法序列化进索引），但「源里到底
      // 有没有这个函数」要留一位给面板：只有这一位能让面板区分「点了会报错」和
      // 「老源可能还能用」。探测失败（抛错 / 没有引擎）不写 false，见
      // [probeSettingCallback] 的三态说明。
      if (setting['type'] == 'callback' && host != null) {
        final hasCallback = probeSettingCallback(host, settingKey);
        if (hasCallback != null) setting['hasCallback'] = hasCallback;
      }
      out[settingKey] = setting;
    }
    return out;
  }

  /// 单独一项的净化：必须是对象，且至少能解析出 `type`。
  ///
  /// 用同一个 [parseSourceSettings] 判定而不是自己读 `type` 字段：解析器还有
  /// 「宽松取值」（数字 / 布尔转文本）与「空键跳过」等规则，两处各写一份必然
  /// 漂移，漂移的结果就是索引与 `loadSetting` 的判断不一致。
  static Map<String, dynamic>? _sanitizeDeclaredSetting(Object? value) {
    if (value is! Map) return null;
    final sanitized = _sanitizeValue(value);
    if (sanitized is! Map<String, dynamic>) return null;
    // 用一个临时键走解析器，只为复用它的类型判定口径。
    const probeKey = '__picakeep_probe_setting__';
    final parsed = parseSourceSettings({probeKey: sanitized});
    return parsed.isEmpty ? null : sanitized;
  }

  /// 读取源的账号能力元信息（安装期，临时引擎仍在）。
  ///
  /// ## 为什么是「逐项 typeof 探测」而不是整包读回来再筛
  ///
  /// `account.loginWithWebview.checkStatus` 这类值是 JS 函数，`readPath` 整包读回
  /// 会带上 `_JSFunction`（无法序列化）；而且 `account` 可能是 `null` 或只写了
  /// 一部分字段。这里逐个路径用 `hasPath` 探测，再用 `readPath` 只取值类型的
  /// 字段（url / fields / registerWebsite），最后用 `_sanitizeValue` 兜一层。
  ///
  /// 全程吞异常：源写错 `account`（比如模板里的 `account = null`）只该导致
  /// 「这个源没有登录能力」，不该让整个源装不上。
  static JsAccountCapability? _readAccountCapability(JsEngineHost host) {
    bool has(String path) {
      try {
        return host.hasPath('__jsSource', 'account.$path');
      } catch (_) {
        return false;
      }
    }

    Object? read(String path) {
      try {
        // ⚠️ 空 path 必须单独处理：`readPath` 是直接拼 `globalThis.<global>.<path>`，
        // 传 `''` 会拼出 `globalThis.__jsSource.account.`（末尾多一个点），
        // JS 引擎报 `SyntaxError: expecting field name`，整段探测被吞成 null。
        // 这个坑曾让**所有** JS 源的账号元信息读不到（安装期吞异常后落成
        // `account = null`，运行期探测失败后回退成「有账密登录」），表现为
        // 只声明 `loginWithWebview` 的源（如 ehentai）永远不显示网页登录入口。
        return host.readPath('__jsSource',
            path.isEmpty ? 'account' : 'account.$path');
      } catch (_) {
        return null;
      }
    }

    try {
      if (read('') == null) return null;
      final rawUrl = read('loginWithWebview.url');
      final url = rawUrl is String && rawUrl.trim().isNotEmpty
          ? rawUrl.trim()
          : null;
      final rawFields = read('loginWithCookies.fields');
      final fields = rawFields is List
          ? [
              for (final f in rawFields)
                if (f is String && f.trim().isNotEmpty) f.trim(),
            ]
          : const <String>[];
      final rawRegister = read('registerWebsite');
      final registerWebsite =
          rawRegister is String && rawRegister.trim().isNotEmpty
              ? rawRegister.trim()
              : null;
      final capability = JsAccountCapability(
        hasLogin: has('login'),
        webviewUrl: url,
        hasWebviewCheckStatus: has('loginWithWebview.checkStatus'),
        hasWebviewOnLoginSuccess: has('loginWithWebview.onLoginSuccess'),
        cookieFields: fields,
        hasCookieValidate: has('loginWithCookies.validate'),
        registerWebsite: registerWebsite,
      );
      return capability.isEmpty ? null : capability;
    } catch (error) {
      Log.warning('JS源', '读取账号能力声明失败：$error');
      return null;
    }
  }

  /// 读取 `comic.enableTagsTranslate`（安装期，临时引擎仍在）。
  ///
  /// ## 为什么用一段 eval 而不是 `readPath('__jsSource', 'comic.enableTagsTranslate')`
  ///
  /// 两条原因：
  /// 1. `readPath` 会把这个值**原样**转成 Dart 值；源写成 `"true"`（字符串）时
  ///    拿回的是 `'true'`，直接落进索引就是一个永远为假的字段。这里在 JS 侧
  ///    显式 `=== true` 归一成布尔，与 venera 的 `?? false` 取值口径一致；
  /// 2. `comic` 可能是 getter 或 `null`（源没写 comic 对象），走 eval 能整段
  ///    try 住，不会因为一次属性访问抛错而让整个源装不上。
  ///
  /// 任何失败都返回 false：翻译是纯粹的展示增强，取不到声明就不翻（显示原文），
  /// 这是 venera 缺省值的本意，也不影响安装。
  static bool _readEnableTagsTranslate(JsEngineHost host) {
    try {
      final result = host.eval(buildTagsTranslateProbeScript(),
          name: tagsTranslateProbeEvalName);
      return result == true;
    } catch (error) {
      Log.warning('JS源', '读取 comic.enableTagsTranslate 失败（按 false 处理）：$error');
      return false;
    }
  }

  /// 读取源自带的翻译表（安装期，临时引擎仍在）。
  ///
  /// `translation` 是纯数据对象（locale → 原文 → 译文），没有函数，直接
  /// `readPath` 整包读回即可；但仍走 [normalizeSourceTranslations] 过滤，
  /// 因为源文件是不可信输入，写坏的值不该让索引序列化失败。
  ///
  /// 返回 null 表示读不到（源没声明 / 读取抛错）：安装继续，展示时回退原文；
  /// 返回空表表示读到了对象但没有可用译文。两者的区别只影响「装载期要不要
  /// 再静态补一次」，见 [JsSourceRecord.translations]。
  static Map<String, Map<String, String>>? _readTranslations(
      JsEngineHost host) {
    try {
      return normalizeSourceTranslations(
          host.readPath('__jsSource', 'translation'));
    } catch (error) {
      Log.warning('JS源', '读取 translation 失败（按无翻译表处理）：$error');
      return null;
    }
  }

  /// 读取源声明的 `favorites`（网络收藏）能力结构（安装期，临时引擎仍在）。
  ///
  /// 与探索页 / 分类目录的探针同因：`load` / `loadNext` / `addOrDelFavorite` 都是
  /// JS 函数，只能读「有没有」，不能整包读回来。
  ///
  /// ## 返回值三态（必须区分，否则会误杀有收藏的源）
  ///
  /// * **有值且 `canList == true`** —— 源确实能列收藏，正常挂入口；
  /// * **空声明**（`canList == false`）—— 探测脚本**正常返回**了「源没有 `favorites`
  ///   对象」，这是**明确没有**；
  /// * **`null`** —— 探测本身**抛错**（引擎上下文异常等），是**未知**。
  ///
  /// ⚠️ 为什么「探测抛错」不能退回空声明：`jsFavoriteDataFor` 里
  /// `record?.favorites ?? (能力位声明 ? 乐观 : 空)` —— 只要 `favorites` 非 null
  /// 就走不到乐观分支，空声明会被当成「明确没有」直接**不给网络收藏入口**。
  /// 真机上就出现过「源明明声明了 favorites、网页也有收藏，App 里却没有入口」。
  /// 返回 null 才能让能力位兜住：挂上入口，用户点进去若源真没实现，会看到明确
  /// 原因，而不是连入口都找不到（后者对用户是不可恢复的）。
  static JsFavoritesDeclaration? _readFavoritesDeclaration(JsEngineHost host) {
    try {
      final raw = host.eval(buildJsFavoritesProbeScript(),
          name: jsFavoritesProbeEvalName);
      // 脚本正常返回 null = 源没有 `favorites` 对象 → 明确没有（空声明）。
      return jsFavoritesDeclarationFromProbe(raw) ??
          const JsFavoritesDeclaration();
    } catch (error) {
      Log.warning('JS源', '读取 favorites 声明失败（按未知交给能力位处理）：$error');
      return null;
    }
  }

  /// 读取源声明的探索页结构（安装期，临时引擎仍在）。
  ///
  /// ## 为什么用一段 eval 只取 `{title, type}`，而不是 `readPath('explore')`
  ///
  /// `explore` 数组里每个条目都带 `load` / `loadNext` 函数。整包 `readPath` 会把
  /// 这些函数转成 `_JSFunction` 读回 Dart 侧 —— 既没有调用价值（运行期按 index
  /// 现取），又会污染索引：`jsonEncode` 遇到 `_JSFunction` 直接抛，`saveIndex`
  /// 失败会让**整个源装不上**。账号能力元信息已经踩过同一个坑。
  ///
  /// 返回 `null` 表示「结构未知」（源没有 explore、或探测本身抛错）——与空列表的
  /// 区别见 [JsSourceRecord.explorePages]。源没有 explore 时脚本返回 `null`，
  /// 这里也统一返回 `null`；`declaredCapabilities` 里有 `explore` 时，注册层会把
  /// 「null + 有 explore 能力」当作未知处理。
  static List<JsExplorePageRecord>? _readExplorePages(JsEngineHost host) {
    // ⚠️ 不能用 `hasPath('__jsSource', 'explore')` 判存在：它要求末节点是
    // `typeof === "function"`，而 `explore` 是数组。脚本自己用 `Array.isArray`
    // 判存在并返回 null，这个判断必须在 JS 侧做（读回数组就会带上 load 函数）。
    try {
      final raw =
          host.eval(buildExploreProbeScript(), name: exploreProbeEvalName);
      final pages = JsExplorePageRecord.parseProbe(raw);
      // 探到结构但一条合法页都没有（type 全不认识）→ 结构未知，不写空数组，
      // 免得把「解析不了」永久记成「没有探索页」。
      return pages.isEmpty ? null : pages;
    } catch (error) {
      Log.warning('JS源', '读取探索页声明失败（按未知处理）：$error');
      return null;
    }
  }

  /// 读取源声明的分类目录静态结构（安装期，临时引擎仍在）。
  ///
  /// 解析用 [buildCategoryProbeScript]：只取静态字段，**绝不调用动态 loader、
  /// 绝不把 load 函数读回来**（函数无法序列化，读回来会让 `saveIndex` 抛错、
  /// 整个源装不上）。
  ///
  /// 返回 `null` 表示读不到（源没有 category 或探测抛错）——调用方结合
  /// `declaredCapabilities.contains('category')` 决定写「未知」还是「明确没有」。
  static JsCategoryDeclaration? _readCategoryDeclaration(JsEngineHost host) {
    try {
      final raw = host.eval(buildCategoryProbeScript(),
          name: categoryProbeEvalName);
      final declaration = JsCategoryDeclaration.fromProbe(raw);
      if (declaration == null || !declaration.producesEntries) return null;
      return declaration;
    } catch (error) {
      Log.warning('JS源', '读取分类声明失败（按未知处理）：$error');
      return null;
    }
  }

  /// 安装期分发器：安装流程里那个临时引擎的 `dispatchMessage`。
  ///
  /// 为什么不能沿用运行期的 [_dispatch]：运行期的存储分支要求 jsKey 指向**已装好的
  /// 源**（`_dataCache` / `index`），安装期这条链路两者都还没有（`__install__` 也不在
  /// 索引里）。预算器仍复用 dispatch 的 `budgetFor`，但由 install() 的 finally 负责
  /// `disposeBudget('__install__')`，不会在预算表里留下常驻条目。
  ///
  /// 分流规则（白名单见 [_installPhaseAllowedMethods]）：
  /// - 纯计算 / 纯内存解析 / 日志 → 交给真实宿主实现，返回值与真机一致；
  /// - 存储、网络、Cookie、UI、图片、compute、未知 method → 返回 null + 记 warning。
  ///
  /// 为什么返回 null 而不是抛异常：安装期的目标是拿到 `key` 与 `declaredSettings`，
  /// 被忽略的调用最多让某个字段是 undefined（如 `deviceId` 为空，不影响元信息解析）；
  /// 抛异常则整个源装不上。宿主实现**自身**的异常（参数非法等）照常上抛，不在这里
  /// 吞掉——那是源写错了，应该在安装日志里看得见。
  static Object? _installPhaseDispatch(
    Map<dynamic, dynamic> message, {
    required String sourceKey,
  }) {
    final method = message['method'];
    if (method is! String) {
      throw ArgumentError('sendMessage 缺少 method 字段');
    }
    // 先把预算窗口打开：HostBudget 从首次 tick 起计时、不清零就跨安装累计。
    // 只在这里 reset 一次（不能每条消息都 reset，否则 20000 次上限永远撞不到）。
    if (!_installPhaseBudgetOpen) {
      _installPhaseBudgetOpen = true;
      budgetFor(sourceKey).reset();
    }

    // 白名单外一律拒绝：存储、网络、Cookie、UI、图片、compute 与任何未登记的新方法。
    // 用「不命中白名单就拒绝」而不是「不命中黑名单才拒绝」——默认放行会让将来某个
    // 带副作用的通道悄悄在安装期生效。
    if (!_installPhaseAllowedMethods.contains(method)) {
      Log.warning('JS源', '$sourceKey 安装期调用了 $method，已忽略并返回 null');
      return null;
    }
    return dispatchMessage(message, sourceKey: sourceKey);
  }

  /// 本轮安装是否已经打开过预算窗口；install() 结束（含失败）时必须复位。
  static bool _installPhaseBudgetOpen = false;

  static Object? _dispatch(Map<dynamic, dynamic> message, String jsKey) {
    if (_storageMethods.contains(message['method'])) {
      return handleStorageMessage(
        message,
        dataOf: (key) => _dataCache.putIfAbsent(key, () => <String, dynamic>{}),
        declaredSettingsOf: (key) => index[key]?.declaredSettings ?? const {},
        persist: (key, data) => persistSafely(() => _persistData(key, data)),
        recoverDeclaredSettings: recoverDeclaredSettings,
      );
    }
    final runtime = runtimes[jsKey];
    if (runtime == null) {
      // 正常流程不会走到这里（dispatch 只在已建引擎的源里触发，安装期那条链路走
      // _installPhaseDispatch），兜底注入一个明确报错的 evaluate，而不是让 dispatch 自己猜。
      return dispatchMessage(message, sourceKey: jsKey);
    }
    return dispatchMessage(message, sourceKey: jsKey, evaluate: runtime.host.eval);
  }

  /// 从磁盘上的源文件重新读出设置声明（`load_setting` 发现索引残缺时的自愈）。
  ///
  /// ## 为什么这是**同步**函数
  ///
  /// `load_setting` 是同步宿主方法（源拿它当普通值用，见 storage_handlers.dart
  /// 文件头）。这条路径不能 await，也不该为了修一份坏索引把用户的一次加载变成
  /// 异步。代价是这里只能做「读一次」：
  ///
  /// 1. 优先用**当前正在跑的引擎**读（它刚执行完源文件，声明就在手边）；
  /// 2. 引擎不在 / 读不到时，用静态解析器从 `.js` 文本里解析（`wnacg.js` 这类
  ///    getter 形态会被剥离成等价的对象字面量）；
  /// 3. 仍然不完整就返回 null，让调用方抛带真相的错误。
  ///
  /// ## 为什么值得做
  ///
  /// 早期版本的安装流程会把**空的设置声明**写进索引（详见 [collectDeclaredSettings]
  /// 的说明）。这类索引不会自己好：源的 `init()` 每次都在同一个位置抛
  /// `Setting not found`，界面只会提示「重新安装该源」。用户照做了也未必好，
  /// 于是陷入死循环。源文件本身是好的，把声明读回来就能直接修好，用户无感。
  ///
  /// 写回失败（磁盘只读等）不影响本次返回：内存索引已经改好，本次运行可用，
  /// 下次冷启动会再试一次。
  static JsDeclaredSettings? recoverDeclaredSettings(String jsKey) {
    final record = index[jsKey];
    if (record == null) return null;
    if (!isDeclaredSettingsIncomplete(record.declaredSettings)) {
      return record.declaredSettings;
    }
    final recovered = _readDeclaredSettingsForRepair(jsKey);
    if (recovered == null || recovered.isEmpty) {
      Log.warning('JS源', '$jsKey 的设置声明残缺，且无法从源文件恢复（需要重新安装该源）');
      return null;
    }
    final nextIndex = Map<String, JsSourceRecord>.from(index)
      ..[jsKey] = record.copyWith(declaredSettings: recovered);
    _commitIndex(nextIndex);
    Log.info('JS源', '$jsKey 的设置声明已从源文件恢复（${recovered.length} 项：'
        '${recovered.keys.join(",")}）');
    final store = _store;
    if (store != null) {
      persistSafely(() async {
        await store.saveIndex(index);
        Log.info('JS源', '$jsKey 恢复后的设置声明已写回索引');
      });
    }
    // 设置面板缓存的是「声明列表」，换了一份必须让它重读。
    onIndexChanged?.call();
    return recovered;
  }

  /// 真正去读一份可信声明：先问活着的引擎，再从 `_sourceTextCache` 静态解析。
  ///
  /// 不用 `store.readSource` 是因为那是异步的，而 `load_setting` 必须同步返回。
  /// 缓存由 [load] 预热（启动时本来就要读一遍 `.js` 做老索引升级），引擎在跑的
  /// 情况下更是直接命中第一条路径，所以第二条只兜「引擎刚建、声明仍残缺」。
  static JsDeclaredSettings? _readDeclaredSettingsForRepair(String jsKey) {
    final runtime = runtimes[jsKey];
    if (runtime != null) {
      try {
        final raw = runtime.host.readPath('__jsSource', 'settings');
        final parsed = normalizeDeclaredSettings(raw, host: runtime.host);
        if (parsed != null && !isDeclaredSettingsIncomplete(parsed)) {
          return parsed;
        }
        Log.warning('JS源', '$jsKey 运行中的实例也给不出完整声明，改用静态解析');
      } catch (error) {
        Log.warning('JS源', '$jsKey 从运行中的实例读设置声明失败，改用静态解析：$error');
      }
    }
    final text = _sourceTextCache[jsKey];
    if (text == null) return null;
    final parsed = parseDeclaredSettingsFromSource(text);
    if (parsed == null) return null;
    return normalizeDeclaredSettings(parsed);
  }

  /// .data 当不透明 JSON：先删磁盘上已不存在的键，再逐键写回，保留自定义键。
  static Future<void> _persistData(String jsKey, JsSourceData data) async {
    final store = _store;
    if (store == null) return;
    for (final key in (await store.readData(jsKey)).keys) {
      if (!data.containsKey(key)) await store.deleteDataValue(jsKey, key);
    }
    for (final entry in data.entries) {
      await store.writeDataValue(jsKey, entry.key, entry.value);
    }
  }
}

/// 安装时 key 已被占用（仅在 [JsSources.install] 传 `refuseExistingKey: true` 时抛）。
///
/// 为什么要有独立类型：本方法默认对同 key 是**静默覆盖**（手工安装＝升级语义），
/// 但备份导入必须「保留原有源」。调用方要能把「key 被占用、原有源保留」和
/// 「源本身装不上」分开报给用户，所以冲突不能混在 `null` 返回值里——那两者
/// 在调用方看来就都是「安装失败」了（88 号计划 §9.3）。
class JsSourceKeyConflict implements Exception {
  const JsSourceKeyConflict(this.key);

  /// 已经被占用的 source key。
  final String key;

  @override
  String toString() => 'JsSourceKeyConflict($key)';
}

/// 从源文本里静态解析 `settings` 声明，返回**索引形态**的 Map；解析不了返回 null。
///
/// ## 这段解析器为什么存在
///
/// 设置声明自愈（`JsSources.recoverDeclaredSettings`）必须同步完成，而 `load_setting`
/// 处在一个同步宿主调用里，没法 await 一次「起临时引擎 / 异步读盘」。这里提供
/// 一条同步、不建引擎的读法：直接把源文件里 `settings` 那一段结构摘出来。
///
/// 能认出三种真实形态（都来自 venera 配置仓）：
///
/// 1. 类字段：`settings = { ... }`（jm.js / picacg.js 等绝大多数源）；
/// 2. getter：`get settings() { ... return { ... } ... }`（wnacg.js）。返回体里
///    允许有局部变量与 `options: domainOptions` 这种引用——见 [_JsLiteralReader]；
/// 3. 带注释的声明（真实源几乎每一行都有注释）。
///
/// ## 为什么不用 eval 去跑这段文本
///
/// 解析器只做**取值**，绝不执行源代码：自愈发生在用户使用时，再跑一遍源文件等于
/// 把不可信代码执行两遍（副作用、网络、定时器都会翻倍）。代价是只认字面量——
/// 算不出来的字段（如 `options: someFunction()`）会按「缺省」处理，而缺省不会让
/// 声明残缺（`switch` / `input` 本来就有类型兜底），所以不影响自愈的价值。
///
/// ## 返回值的边界
///
/// 找不到 `settings` 段、括号不配对、或解析出一份空对象时返回 null：调用方据此
/// 判定「这次修不了」，而不是拿到一份假声明去覆盖索引。
Map<String, dynamic>? parseDeclaredSettingsFromSource(String jsText) {
  final start = _findSettingsDeclarationStart(jsText);
  if (start == null) return null;
  final reader = _JsLiteralReader(jsText, start);
  // getter 形态的声明常把选项指向函数体内的局部变量（`wnacg.js` 的
  // `options: domainOptions`）。先把 getter 体里形如 `let name = <字面量>`
  // 的绑定登记进 [locals]，再解析声明本体，否则 select 会丢掉选项。
  reader.locals.addAll(_collectLocalLiterals(jsText, start));
  final parsed = reader.readObject();
  if (parsed == null || parsed.isEmpty) return null;
  return parsed;
}

/// 从源文本里静态解析 `translation` 声明（venera JS API 的翻译表）。
///
/// ## 为什么需要它
///
/// `translations` 是后加的索引字段，老版本安装的源在 `installations.json` 里没有。
/// 不补的话，用户不重装就永远看英文设置项——而重装全部源不该是修一个显示问题的
/// 唯一出路。解析只认**字面量**（真实源的翻译表全是 `'zh_CN': {'英文': '中文'}`
/// 这种形态），不执行源文件：装载期（`JsSources.load`）本来就要为其它老源读一次
/// `.js`，顺带解析不增加 I/O 次数。
///
/// 返回 `null` 表示源里没有 `translation` 字段（或结构损坏）；返回空表表示有字段
/// 但没有任何可用译文（`manga_dex.js` 写的是三个空对象）。调用方对两者都按
/// 「展示原文」处理，但只有 null 才值得下次再试。
SourceTranslations? parseSourceTranslationsFromSource(String jsText) {
  final start = _findDeclarationValueStart(jsText, 'translation');
  if (start == null) return null;
  final parsed = _JsLiteralReader(jsText, start).readObject();
  if (parsed == null) return null;
  return normalizeSourceTranslations(parsed);
}

/// 从声明起点**之前**的 getter 体里收集 `let/const/var 名 = <字面量>`。
///
/// 只认字面量初值（对象 / 数组 / 字符串 / 数字 / 布尔）。带函数调用或运算的
/// 初值（`String(i + 1)` / `a + b`）解析不出来，就**不登记**——让它留空，比
/// 记住一个错的值安全：`select` 的选项列表少了就退回「第一个选项」口径，
/// 而一个错的值会被当真写进设置。
Map<String, Object?> _collectLocalLiterals(String jsText, int settingsStart) {
  final out = <String, Object?>{};
  // getter 体从 `get settings()` 开始，到声明起点为止。用最近的一次出现来定位。
  final getterIndex = jsText.lastIndexOf('get settings()', settingsStart);
  if (getterIndex < 0) return out;
  final brace = jsText.indexOf('{', getterIndex);
  if (brace < 0 || brace > settingsStart) return out;
  final body = jsText.substring(brace + 1, settingsStart);
  final pattern = RegExp(
      r'(?:let|const|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?=[\[{])',
  );
  for (final match in pattern.allMatches(body)) {
    final name = match.group(1)!;
    final valueStart = brace + 1 + match.end;
    final reader = _JsLiteralReader(jsText, valueStart);
    final Object? value;
    reader._skipTrivia();
    if (reader.index < jsText.length && jsText[reader.index] == '[') {
      value = reader._readArray();
    } else if (reader.index < jsText.length && jsText[reader.index] == '{') {
      value = reader.readObject();
    } else {
      value = null;
    }
    if (value != null) out[name] = value;
  }
  // 简单标量初值（`let title = "..."`）单独走一遍，正则里没包含它们是因为
  // 标量后面紧跟的分隔符不好判，这里用宽松匹配兜住真实源的常见写法。
  final scalar = RegExp(
      r'''(?:let|const|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(["'])([^"'\\]*)\2''',
  );
  for (final match in scalar.allMatches(body)) {
    final name = match.group(1)!;
    out.putIfAbsent(name, () => match.group(3)!);
  }
  return out;
}

/// 找到 `settings` 声明的「值起点」下标（指向 `{` 或 getter 返回体前的 `{`）。
///
/// 只认 `settings` 出现在类体里的两种写法：`settings = <值>`、`get settings() {`。
/// 其它出现位置（如 `this.settings = null`）一律跳过——那是**破坏**声明的写法，
/// 不是声明本身。
int? _findSettingsDeclarationStart(String jsText) =>
    _findDeclarationValueStart(jsText, 'settings');

/// 找某个类字段声明（`<field> = { ... }` 或 `get <field>() { ... return { ... } }`）
/// 的「值起点」下标；找不到返回 null。
///
/// 抽成通用形态是为了让 `settings`（设置声明）与 `translation`（翻译表）共用同一
/// 套边界规则：都必须排除 `this.xxx =` 这类**重新赋值**，都不能把注释里的
/// `xxx = {` 当成声明。两个字段的写法在真实源里完全一致（类字段），只有
/// `wnacg.js` 的 `settings` 用了 getter 形态。
int? _findDeclarationValueStart(String jsText, String field) {
  final escaped = RegExp.escape(field);
  // 类字段：`<field> = {`（允许中间有换行，禁掉 `==` 与 `=>` 误判）。
  final pattern = RegExp('(?:^|[;{}\\s])$escaped\\s*=\\s*\\{');
  for (final match in pattern.allMatches(jsText)) {
    // 排除 `this.<field> =` / `xxx.<field> =`：那是重新赋值，不是声明。
    final before = jsText.substring(0, match.start).trimRight();
    if (before.endsWith('.')) continue;
    final brace = match.end - 1;
    if (brace >= 0 && jsText[brace] == '{') return brace;
  }
  // getter 形态：`get <field>() {` 之后可能出现注释与局部变量，返回体里最后一个
  // `return {` 才是声明本体；先定位 getter 体范围，再在其中找 `return {`。
  final getter =
      RegExp('get\\s+$escaped\\s*\\(\\s*\\)\\s*\\{').firstMatch(jsText);
  if (getter == null) return null;
  final bodyStart = getter.end - 1;
  final bodyEnd = _matchBrace(jsText, bodyStart);
  if (bodyEnd == null) return null;
  final body = jsText.substring(bodyStart, bodyEnd);
  final returnBrace = RegExp(r'\breturn\s*\{').firstMatch(body);
  if (returnBrace == null) return null;
  return bodyStart + returnBrace.end - 1;
}

/// 从 `{` 的下标找到配对的 `}` 下标（跳过字符串与注释）；不配对返回 null。
int? _matchBrace(String text, int openIndex) {
  var depth = 0;
  var i = openIndex;
  final length = text.length;
  while (i < length) {
    final ch = text[i];
    if (ch == '/' && i + 1 < length) {
      final next = text[i + 1];
      if (next == '/') {
        final lineEnd = text.indexOf('\n', i);
        i = lineEnd < 0 ? length : lineEnd + 1;
        continue;
      }
      if (next == '*') {
        final end = text.indexOf('*/', i + 2);
        i = end < 0 ? length : end + 2;
        continue;
      }
    }
    if (ch == '"' || ch == "'" || ch == '`') {
      final end = _skipString(text, i);
      if (end == null) return null;
      i = end;
      continue;
    }
    if (ch == '{') {
      depth++;
    } else if (ch == '}') {
      depth--;
      if (depth == 0) return i;
    }
    i++;
  }
  return null;
}

/// 从 `(` 的下标找到配对的 `)` 下标（跳过字符串与注释）；不配对返回 null。
int? _matchParen(String text, int openIndex) {
  var depth = 0;
  var i = openIndex;
  final length = text.length;
  while (i < length) {
    final ch = text[i];
    if (ch == '/' && i + 1 < length) {
      final next = text[i + 1];
      if (next == '/') {
        final lineEnd = text.indexOf('\n', i);
        i = lineEnd < 0 ? length : lineEnd + 1;
        continue;
      }
      if (next == '*') {
        final end = text.indexOf('*/', i + 2);
        i = end < 0 ? length : end + 2;
        continue;
      }
    }
    if (ch == '"' || ch == "'" || ch == '`') {
      final end = _skipString(text, i);
      if (end == null) return null;
      i = end;
      continue;
    }
    if (ch == '(') {
      depth++;
    } else if (ch == ')') {
      depth--;
      if (depth == 0) return i;
    }
    i++;
  }
  return null;
}

/// 跳过一个 JS 字符串 / 模板字面量，返回其后的下标；未闭合返回 null。
int? _skipString(String text, int start) {
  final quote = text[start];
  var i = start + 1;
  while (i < text.length) {
    final ch = text[i];
    if (ch == r'\') {
      i += 2;
      continue;
    }
    if (ch == quote) return i + 1;
    // 模板字面量里的 `${...}` 只做括号配平，不求值。
    if (quote == '`' && ch == r'$' && i + 1 < text.length && text[i + 1] == '{') {
      final close = _matchBrace(text, i + 1);
      if (close == null) return null;
      i = close + 1;
      continue;
    }
    i++;
  }
  return null;
}

/// 极简 JS 对象字面量读取器：只认字面量与「局部变量引用」。
///
/// ## 为什么不直接 jsonDecode
///
/// 源里的声明不是 JSON：
/// - 键是裸标识符（`refreshDomainsOnStart:`）；
/// - 值里常有尾逗号、单引号字符串、`String.raw\`...\`` 正则字面量；
/// - getter 形态会把 `options` 指向函数里算出来的局部变量（`wnacg.js` 的
///   `domainOptions`）。
///
/// 所以这里自己扫：认对象 / 数组 / 字符串 / 数字 / 布尔 / null，遇到标识符就查
/// [locals]（调用方先登记好局部变量）。认不出的值回退为 null——**不抛错**，因为
/// 声明里少一个字段不影响其余部分可用。
class _JsLiteralReader {
  _JsLiteralReader(this.text, this.index);

  final String text;
  int index;

  /// 已知的局部变量：`{变量名: 已解析的值}`，给 getter 形态里的 `options: domainOptions` 用。
  final Map<String, Object?> locals = <String, Object?>{};

  void _skipTrivia() {
    while (index < text.length) {
      final ch = text[index];
      if (ch == ' ' || ch == '\n' || ch == '\r' || ch == '\t') {
        index++;
        continue;
      }
      if (ch == '/' && index + 1 < text.length) {
        if (text[index + 1] == '/') {
          final lineEnd = text.indexOf('\n', index);
          index = lineEnd < 0 ? text.length : lineEnd + 1;
          continue;
        }
        if (text[index + 1] == '*') {
          final end = text.indexOf('*/', index + 2);
          index = end < 0 ? text.length : end + 2;
          continue;
        }
      }
      break;
    }
  }

  /// 读一个对象字面量；`index` 必须指向 `{`。读不动返回 null。
  Map<String, Object?>? readObject() {
    _skipTrivia();
    if (index >= text.length || text[index] != '{') return null;
    index++;
    final out = <String, Object?>{};
    while (true) {
      _skipTrivia();
      if (index >= text.length) return null;
      if (text[index] == '}') {
        index++;
        return out;
      }
      final String key;
      if (text[index] == '"' || text[index] == "'") {
        final value = _readString();
        if (value == null) return null;
        key = value;
      } else {
        final name = _readIdentifier();
        if (name == null) return null;
        key = name;
      }
      _skipTrivia();
      if (index >= text.length || text[index] != ':') return null;
      index++;
      final value = _readValue();
      out[key] = value.value;
      _skipTrivia();
      if (index < text.length && text[index] == ',') {
        index++;
        continue;
      }
      if (index < text.length && text[index] == '}') {
        index++;
        return out;
      }
      return null;
    }
  }

  _Box _readValue() {
    _skipTrivia();
    if (index >= text.length) return const _Box(null);
    final ch = text[index];
    if (ch == '{') {
      final obj = readObject();
      return _Box(obj);
    }
    if (ch == '[') return _Box(_readArray());
    if (ch == '"' || ch == "'" || ch == '`') {
      return _Box(_readString());
    }
    if (ch == '-' || _isDigit(ch)) return _Box(_readNumber());
    // 函数（`callback: () => this.xxx()` / `function () {...}`）：整段跳过、
    // 值记 null。**必须跳过而不是报错**——callback 项是真实源里最常见的一项，
    // 它的函数体里还常带 `{`，不跳就会把后面的键全吞进函数体。
    final skipped = _skipFunctionLiteral();
    if (skipped) return const _Box(null);
    final word = _readIdentifier();
    if (word == null) return const _Box(null);
    switch (word) {
      case 'true':
        return const _Box(true);
      case 'false':
        return const _Box(false);
      case 'null':
      case 'undefined':
        return const _Box(null);
      case 'function':
        return _Box(_skipFunctionBody());
    }
    // 标识符：可能是标签模板字面量的标签（`String.raw`...``），也可能只是普通
    // 字符串值（`type: callback`）。先把标签与紧随的反引号整串吃掉，标签模板只是
    // validator 这类「提示用」字段，值丢了不影响声明可用性。
    {
      final save = index;
      _skipTrivia();
      if (index < text.length && text[index] == '`') {
        final end = _skipString(text, index);
        index = end ?? text.length;
        return const _Box(null);
      }
      index = save;
    }
    // 标识符：先查局部变量，再当成裸字符串值（`type: callback` 这种写法在真实
    // 源里不存在，但宽松处理比整项丢失安全）。
    if (locals.containsKey(word)) return _Box(locals[word]);
    return _Box(word);
  }

  /// 跳过 `() => expr` / `(a, b) => expr` / `async (...) => expr` 形态的函数值。
  ///
  /// 返回 true 表示「确实吃掉了」一个函数表达式，调用方直接把值当 null。
  ///
  /// 边界：只处理箭头函数与 `function` 关键字开头的两种。真实源的 callback 全是
  /// 这两种；认不出的形态在 [_readValue] 里会落到标识符分支，最坏结果是这一项
  /// 的值不准确（callback 本来就不需要值），不会破坏后续键的解析。
  bool _skipFunctionLiteral() {
    final save = index;
    _skipTrivia();
    // `async` 前缀
    final head = _peekIdentifier();
    if (head == 'async') {
      index += 'async'.length;
      _skipTrivia();
    }
    if (index < text.length && text[index] == '(') {
      final close = _matchParen(text, index);
      if (close == null) {
        index = save;
        return false;
      }
      var cursor = close + 1;
      _skipTriviaAt(cursor);
      cursor = _skippedIndex;
      if (cursor < text.length && text[cursor] == '=' &&
          cursor + 1 < text.length && text[cursor + 1] == '>') {
        index = cursor + 2;
        _skipArrowBody();
        return true;
      }
    }
    index = save;
    return false;
  }

  /// 跳过箭头函数的体：`{ ... }` 或「到本行/本元素结束为止的表达式」。
  void _skipArrowBody() {
    _skipTrivia();
    if (index < text.length && text[index] == '{') {
      final close = _matchBrace(text, index);
      index = close == null ? text.length : close + 1;
      return;
    }
    // 表达式体：扫到深度 0 的 `,` / `}` / `]` 为止（字符串与括号内部不算）。
    var depth = 0;
    while (index < text.length) {
      final ch = text[index];
      if (ch == '"' || ch == "'" || ch == '`') {
        final end = _skipString(text, index);
        if (end == null) return;
        index = end;
        continue;
      }
      if (ch == '(' || ch == '[' || ch == '{') {
        depth++;
      } else if (ch == ')' || ch == ']' || ch == '}') {
        if (depth == 0) return;
        depth--;
      } else if (ch == ',' && depth == 0) {
        return;
      }
      index++;
    }
  }

  /// `function (...) {...}`：跳过参数表与函数体，返回 null 值。
  Object? _skipFunctionBody() {
    _skipTrivia();
    final open = text.indexOf('(', index);
    if (open < 0) {
      index = text.length;
      return null;
    }
    final close = _matchParen(text, open);
    if (close == null) {
      index = text.length;
      return null;
    }
    var cursor = close + 1;
    while (cursor < text.length && text[cursor] != '{') {
      cursor++;
    }
    final bodyClose = _matchBrace(text, cursor);
    index = bodyClose == null ? text.length : bodyClose + 1;
    return null;
  }

  String? _peekIdentifier() {
    final start = index;
    final word = _readIdentifier();
    index = start;
    return word;
  }

  /// 跳过空白与注释后的位置（供 [_skipFunctionLiteral] 复用而不改 index）。
  int _skippedIndex = 0;
  void _skipTriviaAt(int from) {
    final save = index;
    index = from;
    _skipTrivia();
    _skippedIndex = index;
    index = save;
  }

  List<Object?>? _readArray() {
    index++; // [
    final out = <Object?>[];
    while (true) {
      _skipTrivia();
      if (index >= text.length) return null;
      if (text[index] == ']') {
        index++;
        return out;
      }
      final value = _readValue();
      out.add(value.value);
      _skipTrivia();
      if (index < text.length && text[index] == ',') {
        index++;
        continue;
      }
      if (index < text.length && text[index] == ']') {
        index++;
        return out;
      }
      return null;
    }
  }

  String? _readString() {
    final start = index;
    final end = _skipString(text, start);
    if (end == null) return null;
    index = end;
    final raw = text.substring(start + 1, end - 1);
    return _unescape(raw, text[start]).replaceAll(
        RegExp(r'\$\{[^}]*\}'), r'');
  }

  num? _readNumber() {
    final start = index;
    if (index < text.length && (text[index] == '-' || text[index] == '+')) index++;
    while (index < text.length &&
        (_isDigit(text[index]) || text[index] == '.')) {
      index++;
    }
    return num.tryParse(text.substring(start, index));
  }

  String? _readIdentifier() {
    final start = index;
    while (index < text.length) {
      final ch = text[index];
      final isIdent = ch.codeUnitAt(0) >
              (0x7f) || // 非 ASCII 一律当标识符字符（中文键名）
          (_isLetter(ch) || _isDigit(ch) || ch == '_' || ch == r'$' || ch == '.');
      if (!isIdent) break;
      index++;
    }
    if (index == start) return null;
    return text.substring(start, index);
  }

  static bool _isDigit(String ch) => ch.codeUnitAt(0) >= 0x30 && ch.codeUnitAt(0) <= 0x39;
  static bool _isLetter(String ch) {
    final c = ch.codeUnitAt(0);
    return (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a);
  }

  /// 处理字符串里的转义（只处理声明里真实出现的几种，其余原样保留）。
  static String _unescape(String raw, String quote) {
    if (!raw.contains(r'\')) return raw;
    final buffer = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      final ch = raw[i];
      if (ch != r'\' || i + 1 >= raw.length) {
        buffer.write(ch);
        continue;
      }
      final next = raw[++i];
      switch (next) {
        case 'n':
          buffer.write('\n');
        case 'r':
          buffer.write('\r');
        case 't':
          buffer.write('\t');
        default:
          buffer.write(next);
      }
    }
    return buffer.toString();
  }
}

/// 「可能没有值」的包装：`null` 本身是合法值，不能用返回值判「读失败」。
class _Box {
  const _Box(this.value);

  final Object? value;
}

/// 把设置键编码成 JS **双引号**字符串字面量（用于 `settings["..."]` 下标）。
///
/// 为什么不用点号路径 / `jsonEncode` 凑合：
/// - 点号路径会被引擎按 `.` 拆成多级属性，键里的点号与引号都会拼坏表达式；
/// - 键来自外部源文件，直接拼进 eval 源码等于允许源注入代码，必须完整转义。
///
/// 转义顺序不能反：先处理反斜杠，再处理引号；`U+2028` / `U+2029` 在旧版 JS
/// 里会被当成换行，一并转义。返回的字符串两侧带双引号，可直接拼进下标。
String jsStringKeyLiteral(String value) {
  final buffer = StringBuffer('"');
  for (final unit in value.codeUnits) {
    switch (unit) {
      case 0x5C: // \
        buffer.write(r'\\');
      case 0x22: // "
        buffer.write(r'\"');
      case 0x0A: // 换行
        buffer.write(r'\n');
      case 0x0D: // 回车
        buffer.write(r'\r');
      case 0x09: // 制表符
        buffer.write(r'\t');
      case 0x2028: // JS 里的行分隔符
        buffer.write(r'\u2028');
      case 0x2029:
        buffer.write(r'\u2029');
      default:
        buffer.writeCharCode(unit);
    }
  }
  buffer.write('"');
  return buffer.toString();
}

/// 正则静态提取类名：venera 的源不导出任何东西，运行时没法反射。
String? _classNameOf(String jsText) {
  final match =
      RegExp(r'class\s+(\w+)\s+extends\s+ComicSource').firstMatch(jsText);
  return match?.group(1);
}
