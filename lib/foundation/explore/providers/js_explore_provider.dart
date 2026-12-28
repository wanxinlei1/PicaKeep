/// JS 自定义源的探索适配器。
///
/// ## 契约映射（venera JS 侧 → 本仓探索契约）
///
/// | venera `type` | `load` 返回 | 本仓处理 |
/// |---|---|---|
/// | `multiPartPage` | `[{title, comics, viewMore?}]` | 概览：每个 part 一个 [ExploreSection] |
/// | `singlePageWithMultiPart` | `{title: comics[]}` | 概览：每个键一个分区 |
/// | `multiPageComicList` | `{comics, maxPage?}` / `{comics, next?}` | 列表 + 续页 |
/// | `mixed` | `{data: [...], maxPage?}` | 首页概览；「查看更多」用**同一入口**继续翻页 |
///
/// 分类目录（venera `category` / `categoryComics`）映射：
///
/// | venera 声明 | 本仓 |
/// |---|---|
/// | `category.parts[]`（`itemType: "category"`） | 分类页签 + 一个目录分组；点条目走 `categoryComics.load` |
/// | `category.parts[]`（`itemType: "search"`） | 同上，但点条目走 `search.load`（`isSearch` 如实标记） |
/// | `category.enableRankingPage` + `categoryComics.ranking` | 榜单页签，走 `categoryComics.ranking.load(option, page)` |
/// | `categoryComics.optionList` | 分类结果页的筛选选项（单值契约只暴露第一组，其余用源默认值） |
///
/// ## 设计约束（与 6 个内置 Provider 一致）
///
/// - [descriptor] 纯声明、**同步、不建引擎**：注册发生在启动路径上，为几十个源
///   各建一个 JS 引擎会直接把启动拖垮。结构来自安装期写进索引的
///   `JsExplorePageRecord` / `JsCategoryDeclaration`，没有结构（老索引）时给一个
///   占位入口。
/// - 只有 `load*` 才碰 JS 运行时；运行时初始化失败/源抛错一律包成
///   [ExploreResult]，页面不需要 try/catch。
/// - 续页句柄由 Registry 编解码，本类只负责给出「源自己的游标」
///   （页码字符串，或 `loadNext` 模式下的站点 next 令牌）。
/// - 分类结构里**函数一律不读**：安装期/运行期补探只取静态字段；`load` /
///   `loader` / `optionLoader` 都在真正加载时按路径现调。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
// 分类探针脚本与选项编码从 `sources.dart` 的转出口拿：本文件已经在用
// `sources.dart` 的运行时入口，重复 import `category_declaration.dart` 只会
// 让「同一模块有两处来源」更容易漂移。
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/base_comic.dart';

/// 调用一个 explore 页时使用的方法。
///
/// venera 的 `multiPageComicList` 有两种真实形态：
/// - 多数源声明 `load(page)`（页码 1-based）；
/// - `ehentai.js` 只声明 `loadNext(next)`（站点 next 链接令牌，首页传 `null`）。
enum JsExploreLoadMethod { load, loadNext }

/// 探测第 [pageIndex] 个 explore 页有 `load` 还是 `loadNext`；都没有返回 `null`。
typedef JsExploreMethodProbe = Future<JsExploreLoadMethod?> Function(
    int pageIndex);

/// 调用第 [pageIndex] 个 explore 页。
///
/// [argument]：`load` 模式是页码（首个请求 1，续页为解析出的页码）；
/// `loadNext` 模式是站点令牌（首页 `null`）。
typedef JsExplorePageInvoker = Future<Object?> Function(
    int pageIndex, JsExploreLoadMethod method, Object? argument);

/// 运行期补探探索页结构（老索引没有 `explorePages` 时的兜底）。
typedef JsExploreStructureProbe = Future<List<JsExplorePageRecord>?> Function();

/// 运行期补探分类结构（老索引没有 `category`、或结构里含动态分组时的兜底）。
///
/// 与安装期探针的区别：允许调用 `type: "dynamic"` 分组的 `loader`（需要真实
/// 引擎与用户数据）；安装期只读静态结构，永不调用 loader。
typedef JsCategoryStructureProbe = Future<JsCategoryDeclaration?> Function();

/// 调用 `categoryComics.load(category, param, options, page)`。
///
/// 测试注入这个接缝后，分类映射/参数编码/续页都可以在 `flutter test` 下覆盖，
/// 不必起 `flutter_qjs`。
typedef JsCategoryComicsInvoker = Future<Object?> Function(
  String category,
  String? param,
  List<Object?> options,
  int page,
);

/// 调用 `categoryComics.ranking.load(option, page)`。
typedef JsCategoryRankingInvoker = Future<Object?> Function(
    String option, int page);

/// 探测 `search` 能力是 `load(keyword, options, page)` 还是
/// `loadNext(keyword, options, next)`；都没有返回 `null`。
typedef JsCategorySearchMethodProbe = Future<JsExploreLoadMethod?> Function();

/// 调用 `search.load` / `search.loadNext`。
typedef JsCategorySearchInvoker = Future<Object?> Function(
  JsExploreLoadMethod method,
  String keyword,
  List<Object?> options,
  Object? argument,
);

/// 运行期读取 `search.optionList`（分类点进搜索页时要按组对齐传 options）。
typedef JsCategorySearchOptionsProbe = Future<List<JsCategoryOptionGroup>>
    Function();

/// 单个 JS 源的探索能力。
class JsExploreProvider implements ExploreProvider {
  JsExploreProvider({
    required this.jsKey,
    required this.sourceKey,
    required this.sourceName,
    required List<JsExplorePageRecord> pages,
    required this.isLoggedInGetter,
    required this.contextFingerprintGetter,
    bool exploreStructureUnknown = true,
    JsCategoryDeclaration? category,
    JsExploreStructureProbe? structureProbe,
    JsExploreMethodProbe? methodProbe,
    JsExplorePageInvoker? pageInvoker,
    JsCategoryStructureProbe? categoryStructureProbe,
    JsCategoryComicsInvoker? categoryComicsInvoker,
    JsCategoryRankingInvoker? categoryRankingInvoker,
    JsCategorySearchMethodProbe? categorySearchMethodProbe,
    JsCategorySearchInvoker? categorySearchInvoker,
    JsCategorySearchOptionsProbe? categorySearchOptionsProbe,
    math.Random? random,
  })  : _declaredPages = List<JsExplorePageRecord>.unmodifiable(pages),
        _exploreStructureUnknown = exploreStructureUnknown,
        _declaredCategory = category,
        _injectedStructureProbe = structureProbe,
        _injectedMethodProbe = methodProbe,
        _injectedInvoker = pageInvoker,
        _injectedCategoryProbe = categoryStructureProbe,
        _injectedCategoryComicsInvoker = categoryComicsInvoker,
        _injectedCategoryRankingInvoker = categoryRankingInvoker,
        _injectedCategorySearchMethodProbe = categorySearchMethodProbe,
        _injectedCategorySearchInvoker = categorySearchInvoker,
        _injectedCategorySearchOptionsProbe = categorySearchOptionsProbe,
        _random = random ?? math.Random() {
    _pages = _declaredPages;
    _category = _declaredCategory;
    _categoryFingerprint = contextFingerprintGetter();
    _descriptorCache = _buildDescriptor();
    _descriptorCacheRevision = _descriptorRevision;
  }

  /// 源内部 key（如 `jm`，不含 `custom_js_` 前缀）。
  final String jsKey;

  /// 注册进探索页的 sourceKey（`custom_js_<key>`）。
  final String sourceKey;

  /// 展示名（与来源列表一致，JS 源带「自定-」前缀）。
  final String sourceName;

  final bool Function() isLoggedInGetter;
  final String Function() contextFingerprintGetter;

  final List<JsExplorePageRecord> _declaredPages;

  /// 安装索引里有没有探索页结构（false 表示 `explorePages == []`：明确没有）。
  /// 老索引（字段缺失）为 true，注册层才会给占位入口并运行期补探。
  final bool _exploreStructureUnknown;

  /// 安装索引里的分类声明；null 表示该源不参与分类目录（不出现分类页签）。
  final JsCategoryDeclaration? _declaredCategory;

  /// 当前可见的页列表：构造时等于安装索引里的快照；老索引用运行期补探结果替换。
  late List<JsExplorePageRecord> _pages;

  /// 当前分类声明（运行期补探会替换它）。
  late JsCategoryDeclaration? _category;

  /// 正在进行的分类补探（并发目录/列表请求共用同一次探测）。
  Future<JsCategoryDeclaration?>? _categoryProbeInFlight;

  /// 最近一次观察到的上下文指纹：它变了说明站点/账号变了，动态分类要重算。
  late String _categoryFingerprint;

  /// 动态 loader 分区最近一次解析出的原始条目（`directory` 的稳定来源）。
  final Map<String, List<JsCategoryItem>> _dynamicPartItems =
      <String, List<JsCategoryItem>>{};

  /// 描述符缓存。**不是 final**：运行期补探可能补齐分类/探索页结构，补探后
  /// 入口集合会变（例如静态解析没看懂的分类在补探后才有分组）。缓存按
  /// [_descriptorRevision] 失效，避免每次 `validate` 都重建一遍。
  ExploreSourceDescriptor? _descriptorCache;
  int _descriptorCacheRevision = -1;

  /// 结构代次：`_pages` / `_category` 变化时自增，让描述符缓存失效。
  int _descriptorRevision = 0;

  /// 每个 explore 页的方法形态缓存（同一引擎生命周期内不会变）。
  final Map<int, JsExploreLoadMethod> _methods = <int, JsExploreLoadMethod>{};

  /// `search` 能力的方法形态缓存（load / loadNext 二选一）。
  JsExploreLoadMethod? _categorySearchMethod;
  bool _categorySearchMethodProbed = false;

  /// 运行期探到的 `search.optionList`（索引里没有声明时的兜底）。
  List<JsCategoryOptionGroup>? _categorySearchOptionGroups;

  final JsExploreStructureProbe? _injectedStructureProbe;
  final JsExploreMethodProbe? _injectedMethodProbe;
  final JsExplorePageInvoker? _injectedInvoker;
  final JsCategoryStructureProbe? _injectedCategoryProbe;
  final JsCategoryComicsInvoker? _injectedCategoryComicsInvoker;
  final JsCategoryRankingInvoker? _injectedCategoryRankingInvoker;
  final JsCategorySearchMethodProbe? _injectedCategorySearchMethodProbe;
  final JsCategorySearchInvoker? _injectedCategorySearchInvoker;
  final JsCategorySearchOptionsProbe? _injectedCategorySearchOptionsProbe;
  final math.Random _random;

  @override
  ExploreSourceDescriptor get descriptor {
    final cached = _descriptorCache;
    if (cached != null && _descriptorCacheRevision == _descriptorRevision) {
      return cached;
    }
    final built = _buildDescriptor();
    _descriptorCache = built;
    _descriptorCacheRevision = _descriptorRevision;
    return built;
  }

  /// 注册形态签名：绑定层用它判断「要不要换掉注册表里这个 Provider」。
  ///
  /// 只由**声明部分**决定（源名 + 页列表），不含运行期状态（登录态、指纹）：
  /// 那些由 getter 实时读取，签名变化等于描述符真的变了。
  ///
  /// 为什么需要它：绑定层每次 `refreshContext()` 都可能做增量同步，若不加判断
  /// 就把 Provider 换掉，`ExploreRegistry._loadForContext` 的 `identical` 校验
  /// 会让**所有进行中的请求**被判成「账号或站点已变化」（哪怕什么都没变）。
  String get registrationSignature {
    final buffer = StringBuffer()
      ..write(sourceName)
      ..write('|');
    for (final page in _declaredPages) {
      buffer
        ..write(page.type)
        ..write(':')
        ..write(page.title)
        ..write(';');
    }
    buffer
      ..write('|')
      ..write(_declaredCategory?.signature ?? '');
    return buffer.toString();
  }

  @override
  bool get isLoggedIn => isLoggedInGetter();

  @override
  String get contextFingerprint => contextFingerprintGetter();

  /// 入口 ID 前缀。[ExploreEntry.id] 用 **index** 而不是标题：
  /// 标题可能重复、含特殊字符，且源作者可以随时改标题；index 在同一安装内稳定。
  static const String _entryIdPrefix = 'explore_';

  static String _entryIdOf(int index) => '$_entryIdPrefix$index';

  /// 分类入口 ID（面板里 `entryId == null` 时按 kind 汇总所有分类入口）。
  static const String categoryEntryId = 'js_category';
  static const String categorySearchEntryId = 'js_category_search';
  static const String categoryRankingEntryId = 'js_category_ranking';

  /// 分类入口使用的目标种类（写进 [ExploreCategoryTarget.kind]）。
  ///
  /// 这些串是本仓内部协议，不是站点参数：`value` 才是发给源的值。
  /// 与内置源的 `native` / `galleryType` / `week` 等属于同一层含义。
  static const String targetKindCategory = 'category';
  static const String targetKindSearch = 'search';

  ExploreSourceDescriptor _buildDescriptor() {
    final entries = <ExploreEntry>[];
    for (var i = 0; i < _declaredPages.length; i++) {
      final page = _declaredPages[i];
      if (!page.isKnownType) {
        // 未知 type 无法分派，宁可不显示该页也不在运行期抛错。
        Log.warning('探索', 'JS 源 $jsKey 的探索页 $i 类型未知（${page.type}），已跳过');
        continue;
      }
      entries.add(ExploreEntry(
        id: _entryIdOf(i),
        // 标题为空（源没写或静态解析拿不到）时用源名兜底，避免出现空页签。
        label: page.title.isEmpty ? sourceName : page.title,
        kind: ExploreSectionKind.recommend,
      ));
    }
    if (entries.isEmpty && _declaredPages.isEmpty && _exploreStructureUnknown) {
      // 老索引里没有 `explorePages`：源声明了 explore 能力但我们还不知道结构。
      // 先给一个占位入口（源名），首次打开时在 [_resolvePage] 里用引擎补探；
      // 探到的结构会写回索引，下次冷启动就是真实分页。
      //
      // 为什么不在注册时补探：注册在启动路径上且同步，不能为每个老源建引擎
      // （每个源一个 JS 运行时，几十个源足以把启动拖垮）。
      entries.add(ExploreEntry(
        id: _entryIdOf(0),
        label: sourceName,
        kind: ExploreSectionKind.recommend,
      ));
    }
    entries.addAll(_buildCategoryEntries());
    return ExploreSourceDescriptor(
      sourceKey: sourceKey,
      name: sourceName,
      entries: entries,
      // JS 源多数不登录也能浏览；是否登录由源自己判断（抛错时按错误上报）。
      // 置 true 会让未登录的源永久停在「未登录」且用户没有入口可解
      // （77 号计划 §8 的同一条取舍）。
      requiresLogin: false,
    );
  }

  /// 分类相关的入口（页签数据源）。
  ///
  /// 「分类」页签是**页面按 `kind == category` 汇总**出来的：面板会一次性读取本
  /// 源所有 category 入口的目录并分组展示，所以这里可以安全地把「原生分类」
  /// 与「标签搜索」拆成两个入口（`itemType: "search"` 的条目点开是搜索页，
  /// 混进同一个入口会让结果页挂一排对搜索无意义的分类筛选）。
  ///
  /// 榜单是独立的 `kind: ranking` 入口，与内置源一致。
  List<ExploreEntry> _buildCategoryEntries() {
    final declaration = _category;
    if (declaration == null) return const <ExploreEntry>[];
    final entries = <ExploreEntry>[];
    if (declaration.parts.any((part) => !part.isSearchType)) {
      entries.add(ExploreEntry(
        id: categoryEntryId,
        label: '分类',
        kind: ExploreSectionKind.category,
        options: _categoryEntryOptions(declaration),
        defaultOptionId: _categoryEntryDefaultOptionId(declaration),
        description: declaration.title.isEmpty ? '站点分类' : declaration.title,
      ));
    } else if (declaration.parts.isEmpty && declaration.needsProbe) {
      // 结构未知（老索引）或静态解析没看懂：先把「分类」页签占出来，
      // 首次打开时在 [_resolveCategoryForUse] 里用引擎补探并写回索引。
      // 探明后如果确实没有分类，下次冷启动该页签自然消失。
      entries.add(const ExploreEntry(
        id: categoryEntryId,
        label: '分类',
        kind: ExploreSectionKind.category,
      ));
    }
    if (declaration.parts.any((part) => part.isSearchType)) {
      entries.add(const ExploreEntry(
        id: categorySearchEntryId,
        label: '标签搜索',
        kind: ExploreSectionKind.category,
        description: '点分类词进入该源的搜索页',
      ));
    }
    if (declaration.hasRanking) {
      entries.add(ExploreEntry(
        id: categoryRankingEntryId,
        label: '榜单',
        kind: ExploreSectionKind.ranking,
        options: <ExploreOption>[
          for (final option in declaration.rankingOptions)
            ExploreOption(id: option.value, label: option.label),
        ],
        defaultOptionId: declaration.rankingOptions.first.value,
        description: '站点原生排行榜',
      ));
    }
    return entries;
  }

  /// 分类结果页的筛选选项：只暴露 `categoryComics.optionList` 的**第一组**。
  ///
  /// 本仓结果页的选项条是单值契约（一次只能选一个），而 venera 的分类选项
  /// 可以有多组（地区 + 状态 + 排序）。多组同时给出无法表达，所以：
  /// - 第一组可换（它最常是排序/地区这类影响最大的维度）；
  /// - 其余组用源声明的默认值随请求一起发（见 [encodeCategoryLoadOptions]）。
  ///
  /// 多选组（`multi-select`）不暴露：单值 UI 表达不了「多选」，硬塞一个值会让
  /// 源收到它没期望的形态；此时全部组都用默认值。
  List<ExploreOption> _categoryEntryOptions(JsCategoryDeclaration declaration) {
    if (declaration.optionGroups.isEmpty) return const <ExploreOption>[];
    final first = declaration.optionGroups.first;
    if (first.isMultiSelect || first.options.length < 2) {
      return const <ExploreOption>[];
    }
    return <ExploreOption>[
      for (final option in first.options)
        ExploreOption(id: option.value, label: option.label),
    ];
  }

  String? _categoryEntryDefaultOptionId(JsCategoryDeclaration declaration) {
    if (declaration.optionGroups.isEmpty) return null;
    final first = declaration.optionGroups.first;
    if (first.isMultiSelect) return null;
    return first.defaultOptionId;
  }

  // ── 入口 / 页面解析 ───────────────────────────────────────────────────────

  int? _indexOfEntry(String entryId) {
    if (!entryId.startsWith(_entryIdPrefix)) return null;
    final index = int.tryParse(entryId.substring(_entryIdPrefix.length));
    return index == null || index < 0 ? null : index;
  }

  /// 取第 [index] 个 explore 页；老索引占位入口在这一步补探结构。
  Future<JsExplorePageRecord?> _resolvePage(int index) async {
    if (index < _pages.length) return _pages[index];
    // 只有「占位入口（结构未知）」才补探：已有结构却越界说明入口 ID 过期
    // （例如源被重装成页数更少的版本），直接判不存在，不拿 index 去猜。
    if (_pages.isNotEmpty) return null;
    final discovered = await _probeStructure();
    if (discovered == null || discovered.isEmpty) return null;
    _pages = List<JsExplorePageRecord>.unmodifiable(discovered);
    // 入口集合变了：让描述符缓存失效（页面下一次 build 会拿到真实页签）。
    _descriptorRevision++;
    // 写回索引供下次冷启动；本次会话描述符保持不变（见 [_buildDescriptor]
    // 的说明：补探发生在页面已经拿到占位描述符之后，改描述符需要页面重建）。
    unawaited(_persistDiscoveredPages(discovered));
    return index < _pages.length ? _pages[index] : null;
  }

  Future<List<JsExplorePageRecord>?> _probeStructure() async {
    final injected = _injectedStructureProbe;
    if (injected != null) return injected();
    try {
      final runtime = await _runtimeOrThrow();
      runtime.beginOperation();
      final raw = await Future<Object?>.sync(
          () => runtime.host.eval(buildExploreProbeScript(),
              name: exploreProbeEvalName));
      final pages = JsExplorePageRecord.parseProbe(raw);
      return pages.isEmpty ? null : pages;
    } catch (error) {
      // 运行时起不来按「不可用」上抛（由 _guard 转成**带真实原因**的错误）；
      // 其余异常只是结构读不到，返回 null 由调用方给出「结构未知」的说明。
      if (error is _JsSourceUnavailable) rethrow;
      Log.warning('探索', 'JS 源 $jsKey 补探探索页结构失败：$error');
      return null;
    }
  }

  /// 取本源的引擎；取不到时抛 [_JsSourceUnavailable]，里面带着**用户可见的原因**。
  ///
  /// 为什么不再各处写 `runtimeFor(...) == null → throw _JsSourceUnavailable()`：
  /// 那样一个 null 会被 [JsRuntimeUnavailable] 的三种结局抹平，`_guard` 只能说
  /// 「初始化失败，请重试」——对一个没装、或写法超出引擎能力的源，那句话是**错的**，
  /// 而且它给出的唯一出路（重试）永远无效。
  Future<JsSourceRuntime> _runtimeOrThrow() async {
    final outcome = await acquireJsRuntime(jsKey);
    switch (outcome) {
      case JsRuntimeReady(runtime: final runtime):
        return runtime;
      case JsRuntimeUnavailable(:final reason, :final remedy):
        // 暂时性原因（启动还没跑完 / 存储暂不可用）才留「重试」；没装是确定性
        // 缺失，重试对它是无效动作。
        throw _JsSourceUnavailable(reason,
            remedy: remedy, canRetry: outcome.canRetry);
      case JsRuntimeBuildFailed():
        throw _JsSourceUnavailable(
          'JS 源引擎没能初始化',
          remedy: buildFailureRemedy(outcome),
          // 引擎语法不支持是确定性缺失：「重试」对它无效。
          canRetry: !outcome.isIncompatible,
        );
    }
  }

  Future<void> _persistDiscoveredPages(List<JsExplorePageRecord> pages) async {
    try {
      await JsSources.recordExplorePages(jsKey, pages);
    } catch (error) {
      // 写回索引失败只影响下次冷启动（会再补探一次），不影响本次浏览。
      Log.warning('探索', 'JS 源 $jsKey 的探索页结构写回索引失败：$error');
    }
  }

  // ── 分类结构解析（运行期补探） ─────────────────────────────────────────────

  /// 当前分类声明是否**终态**：静态部分已足够，不需要再建引擎补探。
  ///
  /// 三个条件缺一不可：
  /// - 不是 `needsProbe`（老索引/静态解析有缺口）；
  /// - 没有 `incomplete` 的分组（静态解析遇到表达式）；
  /// - 动态分组已经有条目（否则 loader 还没跑过，分类页会空着）。
  bool _isCategoryTerminal(JsCategoryDeclaration declaration) {
    if (declaration.needsProbe) return false;
    for (final part in declaration.parts) {
      if (part.incomplete) return false;
      if (part.isDynamic && part.items.isEmpty) return false;
    }
    return true;
  }

  /// 取「可以拿来建目录/加载漫画」的分类声明；必要时运行期补探一次。
  ///
  /// ## 为什么在打开分类页时才补探
  ///
  /// 注册描述符在启动路径上同步执行，为几十个源各建引擎会拖垮启动。分类页签
  /// 只要按索引里的静态结构就能画出来；真正缺的部分（`Object.values(...)`、
  /// 动态 loader）等用户点开「分类」页签时再补一次，并写回索引。
  ///
  /// ## 并发与缓存
  ///
  /// 目录面板会同时发起「原生分类」与「标签搜索」两个目录请求，两处都会走到
  /// 这里；用 [_categoryProbeInFlight] 让它们共用一次补探。补探成功后替换
  /// [_category]，同一会话内的后续加载都是纯内存。
  ///
  /// 上下文指纹（站点域名 / 账号）变化时重置一次：动态 loader 的条目可能
  /// 依赖当前站点设置（例如 kavita/komga 的分类来自用户服务器）。
  Future<JsCategoryDeclaration?> _resolveCategoryForUse() {
    final fingerprint = contextFingerprintGetter();
    if (fingerprint != _categoryFingerprint) {
      _categoryFingerprint = fingerprint;
      _category = _declaredCategory;
      _descriptorRevision++;
      _dynamicPartItems.clear();
      _categorySearchOptionGroups = null;
      _categorySearchMethodProbed = false;
      _categorySearchMethod = null;
    }
    final current = _category;
    if (current == null) return Future<JsCategoryDeclaration?>.value(null);
    if (_isCategoryTerminal(current)) {
      return Future<JsCategoryDeclaration?>.value(current);
    }
    final inFlight = _categoryProbeInFlight;
    if (inFlight != null) return inFlight;
    final future = _probeCategoryStructure().then((probed) async {
      if (probed == null) return current;
      // 防御：已有静态结构却被探成「没有」（源把 category 写成按设置条件返回）
      // 时保留静态结构，避免一次异常探测把用户已有的分类页签清掉。
      if (!probed.producesEntries &&
          (current.parts.isNotEmpty || current.hasRanking)) {
        return current;
      }
      _category = probed;
      _descriptorRevision++;
      _cacheDynamicPartItems(probed);
      unawaited(_persistCategory(probed));
      return probed;
    }).whenComplete(() {
      _categoryProbeInFlight = null;
    });
    _categoryProbeInFlight = future;
    return future;
  }

  /// 把动态分组的条目存进会话缓存：持久化会清空它们，本次会话仍要能用。
  void _cacheDynamicPartItems(JsCategoryDeclaration declaration) {
    for (final part in declaration.parts) {
      if (part.isDynamic && part.items.isNotEmpty) {
        _dynamicPartItems[_partKey(part)] = part.items;
      }
    }
  }

  Future<JsCategoryDeclaration?> _probeCategoryStructure() async {
    final injected = _injectedCategoryProbe;
    if (injected != null) return injected();
    try {
      final runtime = await _runtimeOrThrow();
      runtime.beginOperation();
      final raw = await Future<Object?>.sync(() => runtime.host.eval(
          buildCategoryRuntimeProbeScript(),
          name: categoryRuntimeProbeEvalName));
      final declaration = JsCategoryDeclaration.fromProbe(raw);
      if (declaration == null) {
        // 源没有 category 对象（老索引的能力位可能是过时的）：记 `none`，
        // 这样索引里就有了确定结论，下次冷启动不必再为它建引擎。
        return JsCategoryDeclaration.none;
      }
      return declaration;
    } catch (error) {
      // 运行时起不来按「不可用」上抛（可重试）；其余异常只是结构读不到，
      // 保持当前声明，下次打开再试。
      if (error is _JsSourceUnavailable) rethrow;
      Log.warning('探索', 'JS 源 $jsKey 补探分类结构失败：$error');
      return null;
    }
  }

  Future<void> _persistCategory(JsCategoryDeclaration declaration) async {
    try {
      await JsSources.recordCategoryDeclaration(jsKey, declaration);
    } catch (error) {
      // 写回失败只影响下次冷启动（会再补探一次），不影响本次浏览。
      Log.warning('探索', 'JS 源 $jsKey 的分类结构写回索引失败：$error');
    }
  }

  static String _partKey(JsCategoryPart part) =>
      '${part.name}|${part.type}|${part.itemType}';

  /// 取某个分组的条目（动态分组用会话缓存；首次没有就返回空）。
  List<JsCategoryItem> _itemsOfPart(JsCategoryPart part) {
    if (!part.isDynamic) return part.items;
    return _dynamicPartItems[_partKey(part)] ?? part.items;
  }

  Future<JsExploreLoadMethod?> _methodOf(int index) async {
    final cached = _methods[index];
    if (cached != null) return cached;
    final injected = _injectedMethodProbe;
    JsExploreLoadMethod? method;
    if (injected != null) {
      method = await injected(index);
    } else {
      final runtime = await _runtimeOrThrow();
      runtime.beginOperation();
      final raw = await Future<Object?>.sync(() => runtime.host.eval(
          buildJsExploreMethodProbeScript(index),
          name: '<probe explore method>'));
      method = switch (raw) {
        'load' => JsExploreLoadMethod.load,
        'loadNext' => JsExploreLoadMethod.loadNext,
        _ => null,
      };
    }
    if (method != null) _methods[index] = method;
    return method;
  }

  Future<Object?> _invoke(
    int index,
    JsExploreLoadMethod method,
    Object? argument,
  ) async {
    final injected = _injectedInvoker;
    if (injected != null) return injected(index, method, argument);
    final runtime = await _runtimeOrThrow();
    // 预算器按「一次用户操作」重置；不重置的话引擎建好 60 秒后首次宿主调用
    // 就会误报超预算（见 `JsSourceRuntimeOps.beginOperation`）。
    runtime.beginOperation();
    final script = buildJsExplorePageCallScript(
      index: index,
      method: method,
      argument: argument,
    );
    return Future<Object?>.sync(
        () => runtime.host.eval(script, name: '<call explore load>'));
  }

  // ── ExploreProvider ───────────────────────────────────────────────────────

  /// 分类目录：venera `category.parts` + `categoryComics.optionList`。
  ///
  /// 两个 category 入口分工见 [_buildCategoryEntries]：原生分类与标签搜索各一个
  /// 目录；页面把它们按 kind 汇总渲染，所以用户看到的是同一个「分类」页签。
  ///
  /// 纯内存 + 可能的运行期补探（引擎），**不发网络请求**。
  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
    ExploreRequest request,
  ) {
    return _guard(() async {
      if (request.entryId != categoryEntryId &&
          request.entryId != categorySearchEntryId) {
        // 探索页入口没有分类目录：这是「该入口不支持」而不是「参数非法」，
        // 与内置 Provider 对非分类入口的返回保持一致。
        return _failure(
            ExploreErrorCode.unsupported, '该入口没有分类目录：${request.entryId}');
      }
      final declaration = await _resolveCategoryForUse();
      if (declaration == null) {
        return _failure(ExploreErrorCode.unsupported, '该 JS 源暂不支持分类目录');
      }
      final search = request.entryId == categorySearchEntryId;
      final groups = _buildDirectoryGroups(declaration, search: search);
      if (groups.isEmpty) {
        return _failure(
          ExploreErrorCode.unsupported,
          search ? '该源没有标签搜索分组' : '该源没有可用的分类分组',
        );
      }
      return ExploreSuccess(ExploreDirectory(
        sourceKey: sourceKey,
        groups: groups,
      ));
    });
  }

  /// 把一个分类声明转成目录分组。
  ///
  /// `random` 分组在**每次调用时**重新抽取（venera 的语义是每次进分类页换一批；
  /// 本仓目录面板按会话缓存，所以一次目录加载 = 一次抽取，用户重新进页签会换）。
  List<ExploreCategoryGroup> _buildDirectoryGroups(
    JsCategoryDeclaration declaration, {
    required bool search,
  }) {
    final groups = <ExploreCategoryGroup>[];
    for (var index = 0; index < declaration.parts.length; index++) {
      final part = declaration.parts[index];
      if (part.isSearchType != search) continue;
      final allItems = _itemsOfPart(part);
      if (allItems.isEmpty) continue;
      final items = part.isRandom
          ? _pickRandomItems(allItems, part.randomNumber ?? defaultRandomNumber)
          : allItems;
      if (items.isEmpty) continue;
      final groupId = 'part_$index';
      groups.add(ExploreCategoryGroup(
        id: groupId,
        title: part.displayName,
        // 与 item.isSearch 同步：页面据此显示「这里是搜索」的提示条。
        isSearch: search,
        items: <ExploreCategoryItem>[
          for (final item in items)
            ExploreCategoryItem(
              // 条目 ID 只需在本目录内稳定唯一；请求值放 route，不参与请求拼接。
              id: '$groupId:${item.category}',
              label: item.label,
              groupId: groupId,
              isSearch: search,
              // 加载真实分类漫画 / 进入搜索页的都由 provider 解释；
              // 条目不是只展示：route 一定给，避免页面出现「假可点」。
              route: ExploreCategoryTarget(
                kind: search ? targetKindSearch : targetKindCategory,
                value: item.category,
                // param 借 optionId 随目标一起走：ExploreCategoryTarget 只有
                // 这一个可透传的字符串槽，而 categoryComics.load 需要它。
                optionId: item.param,
              ),
            ),
        ],
      ));
    }
    return groups;
  }

  /// venera 默认的随机展示数量。
  ///
  /// `type: "random"` 却没写 `randomNumber` 时，venera 的文档要求必填；这里用一个
  /// 保守默认值（5）而不是把整份列表全展示 —— 随机分组的用途就是「分类太多，
  /// 只显示一部分」。
  static const int defaultRandomNumber = 5;

  /// 从 [items] 里随机抽 [count] 个，保持**抽取后的随机顺序**。
  ///
  /// 用 Fisher-Yates 抽前 count 个（`List.shuffle` + `take` 等价，但这里显式
  /// 控制随机源以便测试）。`count <= 0` 视为默认值；`count >= items.length`
  /// 返回全部（打乱）——随机分组不该因为源写了个很大的数就把列表变成空。
  List<JsCategoryItem> _pickRandomItems(
      List<JsCategoryItem> items, int count) {
    if (items.isEmpty) return const <JsCategoryItem>[];
    final target = count <= 0
        ? defaultRandomNumber
        : (count > items.length ? items.length : count);
    final pool = List<JsCategoryItem>.of(items);
    for (var i = pool.length - 1; i > 0; i--) {
      final j = _random.nextInt(i + 1);
      final temp = pool[i];
      pool[i] = pool[j];
      pool[j] = temp;
    }
    return List<JsCategoryItem>.unmodifiable(pool.take(target));
  }

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
    ExploreRequest request,
  ) {
    return _guard(() async {
      final index = _indexOfEntry(request.entryId);
      if (index == null) {
        return _failure(
            ExploreErrorCode.invalidArgument, '未知的探索入口：${request.entryId}');
      }
      final page = await _resolvePage(index);
      if (page == null) {
        // 已有结构却越界 = 入口 ID 过期（源重装成页数更少的版本）；
        // 结构本来就没探到 = 该源暂不可用。两种都要区分，页面文案不同。
        return _pages.isNotEmpty
            ? _failure(
                ExploreErrorCode.invalidArgument, '未知的探索入口：${request.entryId}')
            : _failure(ExploreErrorCode.unsupported, '该 JS 源暂无可用的探索页结构');
      }
      // 接口与类型不匹配的判断放在**方法探测之前**：探测要摸引擎，而
      // `multiPageComicList` 的概览请求必然 unsupported —— 不该为一次注定
      // 失败的调用建引擎 / 多打一次宿主往返。
      switch (page.type) {
        case JsExplorePageRecord.typeMultiPartPage:
        case JsExplorePageRecord.typeSinglePageWithMultiPart:
        case JsExplorePageRecord.typeMixed:
          break;
        default:
          // `multiPageComicList` 没有概览：调用方（探索主栏）会改走列表接口。
          return _failure(
              ExploreErrorCode.unsupported, '该入口是分页列表，请使用列表接口');
      }
      final method = await _methodOf(index);
      if (method == null) {
        return _failure(
            ExploreErrorCode.unsupported, '该探索页没有 load/loadNext 方法');
      }
      // 概览类型统一传 `null`（venera 契约：非分页类型的 page 参数恒为 null）。
      // `mixed` 的首页同理（page 1 的分区由首页返回）。
      final raw = await _invoke(index, method, null);
      return ExploreSuccess<ExploreOverview>(ExploreOverview(
        sourceKey: sourceKey,
        entryId: request.entryId,
        sections: page.type == JsExplorePageRecord.typeMixed
            ? _sectionsFromMixed(raw, request.entryId)
            : _sectionsFromParts(raw, request.entryId),
      ));
    });
  }

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
    ExploreRequest request,
  ) {
    return _guard(() async {
      switch (request.entryId) {
        case categoryEntryId:
        case categorySearchEntryId:
          return _loadCategoryTarget(request);
        case categoryRankingEntryId:
          return _loadCategoryRanking(request);
      }
      final index = _indexOfEntry(request.entryId);
      if (index == null) {
        return _failure(
            ExploreErrorCode.invalidArgument, '未知的探索入口：${request.entryId}');
      }
      final page = await _resolvePage(index);
      if (page == null) {
        return _pages.isNotEmpty
            ? _failure(
                ExploreErrorCode.invalidArgument, '未知的探索入口：${request.entryId}')
            : _failure(ExploreErrorCode.unsupported, '该 JS 源暂无可用的探索页结构');
      }
      if (page.type != JsExplorePageRecord.typeMultiPageComicList &&
          page.type != JsExplorePageRecord.typeMixed) {
        // 概览类型没有可分页的列表：如实拒绝，不拿分区里的当前页假装列表。
        return _failure(
            ExploreErrorCode.unsupported, '该入口是概览，请使用概览接口');
      }
      final method = await _methodOf(index);
      if (method == null) {
        return _failure(
            ExploreErrorCode.unsupported, '该探索页没有 load/loadNext 方法');
      }
      return page.type == JsExplorePageRecord.typeMixed
          ? _loadMixedList(index, method, request)
          : _loadPagedList(index, method, request);
    });
  }

  // ── 列表加载 ──────────────────────────────────────────────────────────────

  /// `multiPageComicList`：`load(page)` 或 `loadNext(next)` + 续页游标。
  Future<ExploreResult<ExploreComicPage>> _loadPagedList(
    int index,
    JsExploreLoadMethod method,
    ExploreRequest request,
  ) async {
    final cursor = request.continuation;
    final int pageNumber;
    final Object? argument;
    if (method == JsExploreLoadMethod.loadNext) {
      // `loadNext` 的游标是站点 next 令牌（URL 串），首页传 null。
      argument = (cursor == null || cursor.isEmpty) ? null : cursor;
      pageNumber = 0;
    } else {
      final requested = _pageOf(cursor, firstPage: 1);
      if (requested == null) {
        return _failure(
            ExploreErrorCode.invalidArgument, '分页游标无效，请刷新后重试');
      }
      pageNumber = requested;
      argument = pageNumber;
    }
    final raw = await _invoke(index, method, argument);
    final map = _asMap(raw);
    if (map == null) {
      return _failure(ExploreErrorCode.parse, '分页列表返回结构不是对象');
    }
    final items = _comicsOf(map['comics']);
    final maxPage = _asPositiveInt(map['maxPage']);
    final nextToken = method == JsExploreLoadMethod.loadNext
        ? _nonEmptyString(map['next'])
        // `load(page)` 且没给 maxPage 的源（如再漫画）只能按「本页非空即可继续」
        // 推断；空页即终止，避免无限翻页。
        : (maxPage != null
            ? (pageNumber < maxPage ? '${pageNumber + 1}' : null)
            : (items.isNotEmpty ? '${pageNumber + 1}' : null));
    return ExploreSuccess<ExploreComicPage>(ExploreComicPage(
      sourceKey: sourceKey,
      entryId: request.entryId,
      items: items,
      optionId: request.options.first,
      categoryId: request.categoryId,
      nextToken: nextToken,
      totalPages: method == JsExploreLoadMethod.loadNext ? null : maxPage,
    ));
  }

  /// `mixed` 的续页：首页（page 1）是分区概览，从这里开始是纯列表。
  ///
  /// 首页概览里的「查看更多」指向**同一个入口**（`moreEntryId = entryId`），
  /// 所以不会再额外声明一个只用于翻页的入口：入口 ID 少一个，注册/描述符
  /// 就不用为了 mixed 特判。
  Future<ExploreResult<ExploreComicPage>> _loadMixedList(
    int index,
    JsExploreLoadMethod method,
    ExploreRequest request,
  ) async {
    final cursor = request.continuation;
    final int pageNumber;
    final Object? argument;
    if (method == JsExploreLoadMethod.loadNext) {
      argument = (cursor == null || cursor.isEmpty) ? null : cursor;
      pageNumber = 0;
    } else {
      // 首屏已经在概览里看过 page 1 的分区，续页从 2 开始。
      final requested = _pageOf(cursor, firstPage: 2);
      if (requested == null) {
        return _failure(
            ExploreErrorCode.invalidArgument, '分页游标无效，请刷新后重试');
      }
      pageNumber = requested;
      argument = pageNumber;
    }
    final raw = await _invoke(index, method, argument);
    final map = _asMap(raw);
    if (map == null) {
      return _failure(ExploreErrorCode.parse, '分页列表返回结构不是对象');
    }
    final data = map['data'];
    final items = <BaseComic>[];
    if (data is List) {
      for (final item in data) {
        if (item is List) {
          items.addAll(_comicsOf(item));
        } else if (item is Map) {
          items.addAll(_comicsOf(item['comics']));
        }
      }
    }
    final maxPage = _asPositiveInt(map['maxPage']);
    final nextToken = method == JsExploreLoadMethod.loadNext
        ? _nonEmptyString(map['next'])
        : (maxPage != null
            ? (pageNumber < maxPage ? '${pageNumber + 1}' : null)
            : (items.isNotEmpty ? '${pageNumber + 1}' : null));
    return ExploreSuccess<ExploreComicPage>(ExploreComicPage(
      sourceKey: sourceKey,
      entryId: request.entryId,
      items: items,
      optionId: request.options.first,
      categoryId: request.categoryId,
      nextToken: nextToken,
      totalPages: method == JsExploreLoadMethod.loadNext ? null : maxPage,
    ));
  }

  // ── 分类漫画加载（categoryComics / search / ranking） ─────────────────────

  /// 分类目录条目点开后的加载：按 [ExploreCategoryTarget.kind] 分派。
  ///
  /// 只有两种合法目标：
  /// - `category` → `categoryComics.load(category, param, options[], page)`；
  /// - `search` → `search.load(keyword, options[], page)`（或 `loadNext`）。
  ///
  /// 其它 kind 一律如实拒绝：页面只透传 provider 造的目标，出现未知 kind
  /// 说明索引/快照来自旧版本，猜一个入口去加载比报错更危险。
  Future<ExploreResult<ExploreComicPage>> _loadCategoryTarget(
    ExploreRequest request,
  ) async {
    final target = request.category;
    if (target == null) {
      return _failure(
          ExploreErrorCode.invalidArgument, '缺少分类目标，无法加载漫画');
    }
    switch (target.kind) {
      case targetKindCategory:
        return _loadCategoryComics(request, target);
      case targetKindSearch:
        return _loadCategorySearch(request, target);
      default:
        return _failure(
            ExploreErrorCode.unsupported, '不支持的分类目标：${target.kind}');
    }
  }

  /// `categoryComics.load(category, param, options, page)`。
  ///
  /// 实参来源：
  /// - `category` = 目录条目的请求值（[JsCategoryItem.category]，存在 target.value）；
  /// - `param` = 目录条目的 param（`categoryParams[i]` / `groupParam` /
  ///   新式 `target.attributes.param`，存在 target.optionId）；没有就是 `undefined`；
  /// - `options` = 按 `categoryComics.optionList` 组顺序对齐的数组，第一组用
  ///   用户在结果页选的值、其余组用源默认值（编码详见 [encodeCategoryLoadOptions]）；
  /// - `page` = 1-based 页码，从续页游标解析，首页 1。
  Future<ExploreResult<ExploreComicPage>> _loadCategoryComics(
    ExploreRequest request,
    ExploreCategoryTarget target,
  ) async {
    final declaration = await _resolveCategoryForUse();
    if (declaration == null) {
      return _failure(ExploreErrorCode.unsupported, '该 JS 源暂不支持分类目录');
    }
    final category = target.value.trim();
    if (category.isEmpty) {
      return _failure(ExploreErrorCode.invalidArgument, '缺少分类标识');
    }
    final page = _pageOf(request.continuation, firstPage: 1);
    if (page == null) {
      return _failure(
          ExploreErrorCode.invalidArgument, '分页游标无效，请刷新后重试');
    }
    final options = encodeCategoryLoadOptions(
      declaration.optionGroups,
      request.options.first,
    );
    final raw = await _invokeCategoryComics(
      category: category,
      // 空串 param 是合法值（`categoryParams: [""]`）；只有 null 才是「没有」。
      param: target.optionId,
      options: options,
      page: page,
    );
    return _pageFromComicsPayload(
      request: request,
      raw: raw,
      page: page,
      method: JsExploreLoadMethod.load,
    );
  }

  /// `search.load(keyword, options, page)` / `search.loadNext(keyword, options, next)`。
  ///
  /// `itemType: "search"` 的条目就是「把分类词当搜索词」；本仓搜索能力已具备
  /// （`JsSourceRuntimeOps.search` 同一入口），因此这是真可点，不是假装。
  Future<ExploreResult<ExploreComicPage>> _loadCategorySearch(
    ExploreRequest request,
    ExploreCategoryTarget target,
  ) async {
    final keyword = target.value.trim();
    if (keyword.isEmpty) {
      return _failure(ExploreErrorCode.invalidArgument, '缺少搜索关键词');
    }
    final method = await _categorySearchMethodOf();
    if (method == null) {
      return _failure(
          ExploreErrorCode.unsupported, '该源没有可用于分类跳转的搜索能力');
    }
    final options = encodeCategoryLoadOptions(
      await _categorySearchOptionGroupsForUse(),
      null,
    );
    final int pageNumber;
    final Object? argument;
    if (method == JsExploreLoadMethod.loadNext) {
      // `loadNext` 的游标是站点 next 令牌；首页传 null。
      final cursor = request.continuation;
      argument = (cursor == null || cursor.isEmpty) ? null : cursor;
      pageNumber = 1;
    } else {
      final page = _pageOf(request.continuation, firstPage: 1);
      if (page == null) {
        return _failure(
            ExploreErrorCode.invalidArgument, '分页游标无效，请刷新后重试');
      }
      pageNumber = page;
      argument = page;
    }
    final raw = await _invokeCategorySearch(
      method: method,
      keyword: keyword,
      options: options,
      argument: argument,
    );
    return _pageFromComicsPayload(
      request: request,
      raw: raw,
      page: pageNumber,
      method: method,
    );
  }

  /// `categoryComics.ranking.load(option, page)`。
  ///
  /// [request.category] 为空（榜单页签直接打开结果页），榜期来自入口选项；
  /// 校验失败回落第一个榜期（与内置源一致：源改过榜期后旧选择不生效）。
  Future<ExploreResult<ExploreComicPage>> _loadCategoryRanking(
    ExploreRequest request,
  ) async {
    final declaration = await _resolveCategoryForUse();
    if (declaration == null || !declaration.hasRanking) {
      return _failure(ExploreErrorCode.unsupported, '该源没有可用的榜单页');
    }
    final requested = request.options.first;
    final option = declaration.rankingOptions.any((o) => o.value == requested)
        ? requested!
        : declaration.rankingOptions.first.value;
    final page = _pageOf(request.continuation, firstPage: 1);
    if (page == null) {
      return _failure(
          ExploreErrorCode.invalidArgument, '分页游标无效，请刷新后重试');
    }
    final raw = await _invokeCategoryRanking(option: option, page: page);
    return _pageFromComicsPayload(
      request: request,
      raw: raw,
      page: page,
      method: JsExploreLoadMethod.load,
    );
  }

  /// 分类/搜索/榜单加载结果的统一解包。
  ///
  /// 真实源的返回形态（33 个声明了 category 的源逐个核对过）**统一是对象**：
  /// `{comics: Comic[], maxPage: number|null}`；`loadNext` 模式把 `maxPage`
  /// 换成 `next` 令牌。只有 `{}` 这种缺失字段的形态要按空页处理，
  /// 不猜成「数组形态」——猜错会把 maxPage 当漫画列表。
  ExploreResult<ExploreComicPage> _pageFromComicsPayload({
    required ExploreRequest request,
    required Object? raw,
    required int page,
    required JsExploreLoadMethod method,
  }) {
    final map = _asMap(raw);
    if (map == null) {
      return _failure(ExploreErrorCode.parse, '分类列表返回结构不是对象');
    }
    final items = _comicsOf(map['comics']);
    final maxPage = _asPositiveInt(map['maxPage']);
    final String? nextToken;
    if (method == JsExploreLoadMethod.loadNext) {
      nextToken = _nonEmptyString(map['next']);
    } else if (maxPage != null) {
      // `maxPage` 是站点自己给的总页数；到底了就停。
      nextToken = page < maxPage ? '${page + 1}' : null;
    } else {
      // 没给总页数的源（如再漫画的排行）只能按「本页非空即可继续」推断；
      // 空页终止，避免无限翻页。
      nextToken = items.isNotEmpty ? '${page + 1}' : null;
    }
    return ExploreSuccess<ExploreComicPage>(ExploreComicPage(
      sourceKey: sourceKey,
      entryId: request.entryId,
      items: items,
      categoryId: request.categoryId,
      nextToken: nextToken,
      totalPages: method == JsExploreLoadMethod.loadNext ? null : maxPage,
    ));
  }

  Future<Object?> _invokeCategoryComics({
    required String category,
    required String? param,
    required List<Object?> options,
    required int page,
  }) async {
    final injected = _injectedCategoryComicsInvoker;
    if (injected != null) return injected(category, param, options, page);
    final runtime = await _runtimeOrThrow();
    runtime.beginOperation();
    final script = buildJsCategoryComicsCallScript(
      category: category,
      param: param,
      options: options,
      page: page,
    );
    return Future<Object?>.sync(
        () => runtime.host.eval(script, name: '<call categoryComics load>'));
  }

  Future<Object?> _invokeCategoryRanking({
    required String option,
    required int page,
  }) async {
    final injected = _injectedCategoryRankingInvoker;
    if (injected != null) return injected(option, page);
    final runtime = await _runtimeOrThrow();
    runtime.beginOperation();
    final script = buildJsCategoryRankingCallScript(option: option, page: page);
    return Future<Object?>.sync(
        () => runtime.host.eval(script, name: '<call categoryComics ranking>'));
  }

  Future<Object?> _invokeCategorySearch({
    required JsExploreLoadMethod method,
    required String keyword,
    required List<Object?> options,
    required Object? argument,
  }) async {
    final injected = _injectedCategorySearchInvoker;
    if (injected != null) return injected(method, keyword, options, argument);
    final runtime = await _runtimeOrThrow();
    runtime.beginOperation();
    final script = buildJsCategorySearchCallScript(
      method: method,
      keyword: keyword,
      options: options,
      argument: argument,
    );
    return Future<Object?>.sync(
        () => runtime.host.eval(script, name: '<call category search>'));
  }

  /// 探测搜索能力的方法形态（load / loadNext），结果按会话缓存。
  Future<JsExploreLoadMethod?> _categorySearchMethodOf() async {
    if (_categorySearchMethodProbed) return _categorySearchMethod;
    final injected = _injectedCategorySearchMethodProbe;
    JsExploreLoadMethod? method;
    if (injected != null) {
      method = await injected();
    } else {
      final runtime = await _runtimeOrThrow();
      runtime.beginOperation();
      final raw = await Future<Object?>.sync(() => runtime.host.eval(
          buildJsCategorySearchMethodProbeScript(),
          name: '<probe category search method>'));
      method = switch (raw) {
        'load' => JsExploreLoadMethod.load,
        'loadNext' => JsExploreLoadMethod.loadNext,
        _ => null,
      };
    }
    _categorySearchMethod = method;
    _categorySearchMethodProbed = true;
    return method;
  }

  /// 分类跳搜索时按组对齐的默认选项：索引声明优先，其次运行期读
  /// `search.optionList`。
  Future<List<JsCategoryOptionGroup>> _categorySearchOptionGroupsForUse() async {
    final declared = JsSources.index[jsKey]?.declaredSearchOptions;
    if (declared != null && declared.isNotEmpty) {
      return <JsCategoryOptionGroup>[
        for (final group in declared)
          JsCategoryOptionGroup(
            label: group.label,
            type: group.type,
            options: <JsCategoryOptionValue>[
              for (final entry in group.options.entries)
                JsCategoryOptionValue(value: entry.key, label: entry.value),
            ],
            defaultValue: group.defaultValue,
          ),
      ];
    }
    final cached = _categorySearchOptionGroups;
    if (cached != null) return cached;
    final injected = _injectedCategorySearchOptionsProbe;
    List<JsCategoryOptionGroup> groups;
    if (injected != null) {
      groups = await injected();
    } else {
      try {
        final runtime = await _runtimeOrThrow();
        // ⚠️ 只读 `search.optionList` 这一个值：整包读 `search` 会把 `load`
        // 函数读回来（`_JSFunction` 无法序列化），源也可能把 search 写成 getter。
        final raw =
            runtime.host.readPath('__jsSource', 'search.optionList');
        groups = categoryOptionGroupsFromRaw(raw);
      } catch (error) {
        if (error is _JsSourceUnavailable) rethrow;
        // 读不到选项不影响搜索本身：按「没有选项」发（源侧普遍对 undefined 容错）。
        Log.warning('探索', 'JS 源 $jsKey 读取搜索选项声明失败：$error');
        groups = const <JsCategoryOptionGroup>[];
      }
    }
    _categorySearchOptionGroups = groups;
    return groups;
  }

  // ── 返回值解析 ────────────────────────────────────────────────────────────

  /// `multiPartPage`（数组）与 `singlePageWithMultiPart`（字典）统一成分区。
  ///
  /// 两种形态都做容错：JSON 化之后只看「List 还是 Map」，不按 type 死分支——
  /// 真实源里就有源把 `singlePageWithMultiPart` 写成返回数组的（少数），
  /// 按返回形态解析比按声明解析更抗源作者笔误。
  List<ExploreSection> _sectionsFromParts(Object? raw, String entryId) {
    final sections = <ExploreSection>[];
    void addPart(Object? title, Object? comics) {
      final items = _comicsOf(comics);
      if (items.isEmpty) return; // 空分区不画（没有内容的分区只会是噪音）
      sections.add(ExploreSection(
        id: '$entryId:part_${sections.length}',
        title: _asString(title).trim().isEmpty ? '内容' : _asString(title).trim(),
        entryId: entryId,
        items: items,
      ));
    }

    if (raw is List) {
      for (final item in raw) {
        if (item is Map && item['comics'] is List) {
          addPart(item['title'], item['comics']);
        }
      }
    } else if (raw is Map) {
      if (raw['comics'] is List) {
        // 单个 part 对象（个别源会直接返回一个分区）。
        addPart(raw['title'], raw['comics']);
      } else {
        // `{title: comics[]}` 字典形态（singlePageWithMultiPart 的标准形态）。
        for (final entry in raw.entries) {
          if (entry.value is List) addPart(entry.key, entry.value);
        }
      }
    }
    return sections;
  }

  /// `mixed` 首页：`{data: [...], maxPage?}`。
  ///
  /// `data` 里两类元素：
  /// - `{title, comics}`：普通分区，没有「更多」；
  /// - 裸 `Comic[]`：列表分区，挂「查看更多」→ 同一入口的列表续页（page 2 起）。
  List<ExploreSection> _sectionsFromMixed(Object? raw, String entryId) {
    final map = _asMap(raw);
    final data = map?['data'];
    if (data is! List) return const <ExploreSection>[];
    final maxPage = _asPositiveInt(map?['maxPage']);
    // maxPage 缺失（源没给）时也给出「更多」：列表续页在空页处自然终止。
    final canLoadMore = maxPage == null || maxPage > 1;
    final sections = <ExploreSection>[];
    var listIndex = 0;
    for (final item in data) {
      if (item is Map) {
        // `{title, comics}` 分区。
        final comics = _comicsOf(item['comics']);
        if (comics.isEmpty) continue;
        final title = _asString(item['title']).trim();
        sections.add(ExploreSection(
          id: '$entryId:mixed_part_${sections.length}',
          title: title.isEmpty ? '内容' : title,
          entryId: entryId,
          items: comics,
        ));
      } else if (item is List) {
        // 裸列表：首页这部分内容 + 「查看更多」进入该入口自身的续页。
        final comics = _comicsOf(item);
        if (comics.isEmpty) continue;
        final sectionId = '$entryId:mixed_list_${listIndex++}';
        sections.add(ExploreSection(
          id: sectionId,
          title: '内容',
          entryId: entryId,
          items: comics,
          moreEntryId: canLoadMore ? entryId : null,
          moreTarget: canLoadMore
              ? ExploreCategoryTarget(kind: 'section', value: sectionId)
              : null,
        ));
      }
    }
    return sections;
  }

  // ── 工具 ──────────────────────────────────────────────────────────────────

  /// 解析续页游标为页码；非法游标返回 null（由调用方报 invalidArgument）。
  ///
  /// [firstPage] 是「首个请求（没有续页句柄）从第几页开始」：普通列表是 1，
  /// mixed 的列表续页是 2（page 1 已在概览里展示过）。
  int? _pageOf(String? cursor, {required int firstPage}) {
    if (cursor == null || cursor.isEmpty) return firstPage;
    final parsed = int.tryParse(cursor);
    return parsed == null || parsed < 1 ? null : parsed;
  }

  List<BaseComic> _comicsOf(Object? raw) {
    if (raw is! List) return const <BaseComic>[];
    final comics = <BaseComic>[];
    for (final item in raw) {
      final map = _asMap(item);
      if (map == null) continue;
      try {
        comics.add(jsComicToBaseComic(map, sourceKey));
      } catch (error) {
        // 单条坏数据只跳过这一条，不让整页失败（与搜索解析的策略一致）。
        Log.warning('探索', 'JS 源 $jsKey 跳过一条无法映射的漫画：$error');
      }
    }
    return comics;
  }

  Future<ExploreResult<T>> _guard<T>(
    Future<ExploreResult<T>> Function() body,
  ) async {
    try {
      return await body();
    } on _JsSourceUnavailable catch (error) {
      // 这条路径**不再**统一说「初始化失败，请重试」：
      // - 「这个源没装 / 引擎跑不了它」是确定性事实，配「重试」是骗人的；
      // - 原文案对用户没有任何病因信息，同一个坏源在搜索/下载/详情里还有别的说法。
      // 现在由 [_runtimeOrThrow] 带出原因与出路，这里只负责原样呈现；错误码区分
      // 暂态（network，可重试）与确定性缺失（unsupported，重试无效）。
      return _failure(
        error.canRetry ? ExploreErrorCode.network : ExploreErrorCode.unsupported,
        error.userMessage,
      );
    } catch (error, stack) {
      Log.warning('探索', 'JS 源 $jsKey 加载探索页失败：$error\n$stack');
      return ExploreFailure<T>(_errorOf(error));
    }
  }

  ExploreResult<T> _failure<T>(ExploreErrorCode code, String message) =>
      ExploreFailure<T>(ExploreError(code, message));

  /// 源抛出的错误（JS 字符串 / Error 对象经桥接后都是 Dart 异常）→ 结构化错误。
  ///
  /// 源里的错误文本没有标准格式，这里按关键词做**保守**归类；归不了的一律
  /// [ExploreErrorCode.network]（可重试），绝不把任意 403 猜成登录失败。
  ///
  /// ## 「引擎不认识这个源」必须排在 network 之前
  ///
  /// 源文件用了 QuickJS 不支持的特性（`class` 字面量、可选链之外的提案语法等）时，
  /// 引擎抛的是 `SyntaxError: unexpected token ...`。它过去被归成 [network] +
  /// 「网络连接失败」，用户照着提示换网络、点重试，永远不会有结果——这是一条
  /// 确定性缺失，被伪装成了暂时故障。这里把它单独归成 [unsupported]，文案直接
  /// 说「更新应用 / 换源」。
  ExploreError _errorOf(Object error) {
    final raw = error.toString().replaceFirst('JsSourceError: ', '').trim();
    final message = raw.isEmpty ? '请求失败' : _truncate(raw, 200);
    if (looksLikeEngineIncompatibility(error)) {
      return ExploreError(
        ExploreErrorCode.unsupported,
        '这个源用到了当前版本 JS 引擎不支持的语法，请更新应用，或换用其它源（$message）',
      );
    }
    final lower = raw.toLowerCase();
    if (lower.contains('not logged') ||
        lower.contains('login') ||
        lower.contains('401')) {
      return ExploreError(
        ExploreErrorCode.loginRequired,
        '需要登录后才能浏览：$message',
      );
    }
    if (lower.contains('403') ||
        lower.contains('forbidden') ||
        lower.contains('banned') ||
        lower.contains('permission')) {
      return ExploreError(
        ExploreErrorCode.accessDenied,
        '没有访问权限：$message',
      );
    }
    if (lower.contains('syntaxerror') ||
        lower.contains('typeerror') ||
        lower.contains('parse')) {
      return ExploreError(ExploreErrorCode.parse, '解析失败：$message');
    }
    return ExploreError(ExploreErrorCode.network, message);
  }

  static String _truncate(String value, int max) =>
      value.length <= max ? value : '${value.substring(0, max)}…';

  static Map<dynamic, dynamic>? _asMap(Object? value) =>
      value is Map ? value : null;

  static String _asString(Object? value) => value == null ? '' : '$value';

  static String? _nonEmptyString(Object? value) {
    final text = _asString(value).trim();
    return text.isEmpty ? null : text;
  }

  static int? _asPositiveInt(Object? value) {
    final number = value is int
        ? value
        : value is num
            ? value.toInt()
            : int.tryParse(_asString(value).trim());
    return number == null || number <= 0 ? null : number;
  }
}

/// 运行期不可用（引擎取不到）：与「源返回错误」分开，用于给出**可执行**的说明。
///
/// ## 为什么必须带原因与出路，而不是一句「初始化失败」
///
/// 引擎取不到有三种互不相同的真相：源没装、这个版本的 QuickJS 跑不了这个源、
/// 这次没建起来。把它们压成同一句话的代价是：用户照着「重试」点了八次，而其中
/// 两种情况重试一万次也不会变。这里把 [reason]（哪里不对）与 [remedy]（该做什么）
/// 一起带出去，[canRetry] 说明「重试」这条路到底有没有意义。
class _JsSourceUnavailable implements Exception {
  const _JsSourceUnavailable(
    this.reason, {
    required this.remedy,
    required this.canRetry,
  });

  /// 病因（中文短句），如「该 JS 源未安装」。
  final String reason;

  /// 出路（中文短句），如「请在设置 → 漫画源重新安装该源」。
  final String remedy;

  /// 「重试」是否有意义。false 表示确定性缺失（没装 / 引擎不支持该语法）。
  final bool canRetry;

  /// UI 直接展示的一句话：病因 + 出路。两个都短，拼起来仍然可读。
  String get userMessage => '$reason。$remedy';

  @override
  String toString() => 'JsSourceUnavailable($reason)';
}

/// 生成「探测第 [index] 个 explore 页有 load 还是 loadNext」的 JS 表达式。
///
/// 真实源的分布：绝大多数是 `load(page)`，`ehentai.js` 只有 `loadNext(next)`。
/// 两种方法的**实参语义完全不同**（页码 vs 站点令牌），必须分开调用。
String buildJsExploreMethodProbeScript(int index) => '(() => {'
    ' const page = globalThis.__jsSource && globalThis.__jsSource.explore[$index];'
    ' if (!page) return "";'
    ' if (typeof page.load === "function") return "load";'
    ' if (typeof page.loadNext === "function") return "loadNext";'
    ' return "";'
    ' })()';

/// 生成「调用第 [index] 个 explore 页」的 JS 表达式。
///
/// ## 为什么不能复用 `callPath`
///
/// `JsEngineHost.callPath` 只拼点号路径（`...explore.load`），而 `explore` 是数组：
/// 下标 `explore[0].load` 用点号拼不出来（会拼成 `explore.0.load`，语法错误）。
/// 这里直接生成带下标的表达式，**不改 engine.dart 的公共拼接规则** —— 那条规则
/// 刚因空路径事故被抽成纯函数并被测试锁住，不适合为单个调用点放宽。
///
/// ## 为什么是 `.call(globalThis.__jsSource, arg)`
///
/// 真实源的 `load` 都写成箭头函数（`this` 已经绑定源实例），但契约上它是
/// explore 条目的方法。显式把 `this` 绑到源实例对两种写法都成立：箭头函数忽略
/// 它；万一有源写成普通方法，`this.baseUrl` 这类访问也仍然可用。
String buildJsExplorePageCallScript({
  required int index,
  required JsExploreLoadMethod method,
  required Object? argument,
}) {
  final target =
      method == JsExploreLoadMethod.loadNext ? 'loadNext' : 'load';
  return 'globalThis.__jsSource.explore[$index].$target'
      '.call(globalThis.__jsSource, ${_encodeJsArgument(argument)})';
}

/// 实参编码：目前只可能是 null（首页/概览）、int（页码）或站点令牌字符串。
///
/// 字符串用 `jsonEncode` 而不是手拼引号：令牌里可能含引号/反斜杠/换行，
/// 手拼会拼坏表达式（设置项探测曾因手拼路径踩过同类坑）。
String _encodeJsArgument(Object? argument) {
  if (argument == null) return 'null';
  if (argument is bool) return '$argument';
  if (argument is num) return '$argument';
  return jsonEncode(argument);
}

/// 把一组实参编码成 JS 数组字面量。
///
/// 每一项都走 [_encodeJsArgument]，保证字符串（分类名可能含引号/换行）安全；
/// 空列表输出 `[]`（源侧普遍用 `options[0]`/`options[i]`，空数组与 undefined
/// 的行为不同，必须真的传数组）。
String _encodeJsArgumentList(List<Object?> arguments) =>
    '[${arguments.map(_encodeJsArgument).join(', ')}]';

/// 生成「调用 `categoryComics.load(category, param, options, page)`」的 JS 表达式。
///
/// ## 为什么用 `.call(globalThis.__jsSource, ...)`
///
/// 与 explore 页同理：真实源的 `categoryComics.load` 都是箭头函数（`this` 已绑定
/// 源实例，箭头函数会忽略 `.call` 的 this），但契约上它是源对象的方法；显式绑
/// `this` 让万一写成普通方法的源也能访问 `this.baseUrl`。**不改** `engine.dart`
/// 的公共拼接规则（`callPath` 只拼点号路径，这里需要「带多参 + 显式 this」）。
///
/// `param` 为 null 时编成 `null`（venera 的契约是 `string?`；源侧普遍写
/// `param ??= category`，传 `undefined` 与 `null` 在 `??=` 下等价，但显式 null
/// 更贴近「没有这个值」的语义）。
String buildJsCategoryComicsCallScript({
  required String category,
  required String? param,
  required List<Object?> options,
  required int page,
}) =>
    'globalThis.__jsSource.categoryComics.load'
    '.call(globalThis.__jsSource, '
    '${_encodeJsArgument(category)}, '
    '${_encodeJsArgument(param)}, '
    '${_encodeJsArgumentList(options)}, '
    '${_encodeJsArgument(page)})';

/// 生成「调用 `categoryComics.ranking.load(option, page)`」的 JS 表达式。
String buildJsCategoryRankingCallScript({
  required String option,
  required int page,
}) =>
    'globalThis.__jsSource.categoryComics.ranking.load'
    '.call(globalThis.__jsSource, '
    '${_encodeJsArgument(option)}, ${_encodeJsArgument(page)})';

/// 生成「探测 `search` 能力是 `load` 还是 `loadNext`」的 JS 表达式。
///
/// 分类里 `itemType: "search"` 的条目走搜索能力；真实源多数是 `load(keyword,
/// options, page)`，但 venera 契约也允许 `loadNext(keyword, options, next)`
/// （站点令牌形态，`ehentai.js` 的搜索就是）。在 JS 侧用 `typeof` 判形态，
/// **不把函数值带回 Dart**（`_JSFunction` 无法序列化）。
String buildJsCategorySearchMethodProbeScript() => '(() => {'
    ' const search = globalThis.__jsSource && globalThis.__jsSource.search;'
    ' if (!search || typeof search !== "object") return "";'
    ' if (typeof search.load === "function") return "load";'
    ' if (typeof search.loadNext === "function") return "loadNext";'
    ' return "";'
    ' })()';

/// 生成「调用 `search.load` / `search.loadNext`」的 JS 表达式。
String buildJsCategorySearchCallScript({
  required JsExploreLoadMethod method,
  required String keyword,
  required List<Object?> options,
  required Object? argument,
}) {
  final target =
      method == JsExploreLoadMethod.loadNext ? 'loadNext' : 'load';
  return 'globalThis.__jsSource.search.$target'
      '.call(globalThis.__jsSource, '
      '${_encodeJsArgument(keyword)}, '
      '${_encodeJsArgumentList(options)}, '
      '${_encodeJsArgument(argument)})';
}
