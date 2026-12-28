/// 探索注册表：描述与加载的唯一入口。
///
/// 纯 Dart：不导入 Flutter、`ComicSource`、`Res`；不持有全局网络实例。
/// 页面与未来的 AI 工具都只通过这里拿能力与数据，因此：
/// - 能力声明只有一份（Provider 的 [ExploreProvider.descriptor]）；
/// - 会话与续页句柄的 TTL / LRU / 上限只有一份实现；
/// - 未知源、未知选项、过期 token 都在这里统一归类为结构化错误。
library;

import 'dart:collection';
import 'dart:convert';

import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';

/// 默认可注入时钟，便于测试 TTL 行为。
typedef ExploreClock = DateTime Function();

/// 单个消费者会话。
class _ExploreSession {
  _ExploreSession(this.id, DateTime createdAt) : lastUsedAt = createdAt;

  final String id;
  DateTime lastUsedAt;

  /// 该会话已发放的续页句柄（LRU，超过上限淘汰最久未使用者）。
  final LinkedHashMap<String, ExploreContinuationToken> handles =
      LinkedHashMap<String, ExploreContinuationToken>();
}

/// 会话保留策略。
class ExploreSessionPolicy {
  const ExploreSessionPolicy({
    this.idleTtl = const Duration(minutes: 20),
    this.maxSessions = 32,
    this.maxHandlesPerSession = 128,
  });

  /// 空闲多久后会话连同其续页句柄一起失效。
  final Duration idleTtl;

  /// 最多同时保留多少个会话；超出按最久未使用者淘汰。
  final int maxSessions;

  /// 每个会话最多保留多少个续页句柄；超出按最久未使用者淘汰。
  final int maxHandlesPerSession;
}

/// 探索注册表。
///
/// 使用流程（页面 / AI 工具一致）：
/// 1. `createSession()` 拿 sessionId；
/// 2. `load(ExploreRequest(sessionId: ..., sourceKey: ..., entryId: ...))`；
/// 3. 首屏响应里的 `nextToken` 原样回填到下次请求的 `continuation`；
/// 4. 页面销毁时 `releaseSession(sessionId)`（幂等）。
class ExploreRegistry {
  ExploreRegistry({
    ExploreSessionPolicy policy = const ExploreSessionPolicy(),
    ExploreClock? clock,
    ExploreContinuationCodec? codec,
    this.sourceEnabled,
    this.transformDescriptor,
    this.orderSources,
  })  : _policy = policy,
        _clock = clock ?? DateTime.now,
        _codec = codec ?? const _Base64ContinuationCodec();

  bool Function(String key)? sourceEnabled;

  /// 描述符投影钩子（排序/可见性等 UI 口径）。
  ///
  /// ⚠️ 契约：返回的描述符**必须保留原有 `sourceKey`**。注册表用
  /// `_normalizeKey(descriptor.sourceKey)` 找回 Provider 并决定登录态展示，
  /// 改了 key 会让页面拿到一个「注册表里查不到」的描述符。
  ExploreSourceDescriptor Function(ExploreSourceDescriptor descriptor)?
      transformDescriptor;
  List<ExploreSourceDescriptor> Function(List<ExploreSourceDescriptor>)?
      orderSources;

  /// 源是否启用/可见。
  ///
  /// ⚠️ [key] 必须是**原始 sourceKey**（`provider.descriptor.sourceKey`），不能传
  /// [_normalizeKey] 之后的小写：绑定层的 `sourceEnabled` 回调内部走
  /// `ComicSource.find`，那是**精确匹配**。传小写会让含大写字母的源
  /// （如 `custom_js_Komiic`）被误判成「不存在」——轻则整源从探索页消失，
  /// 重则 `validate` 返回 `accessDenied`，页面「能建但源全被过滤」。
  bool _enabled(String key) => sourceEnabled?.call(key) ?? true;

  /// 注册表内部索引键的唯一归一化：**大小写不敏感**。
  ///
  /// 为什么内部要归一化：`ComicSource` 的 key 由源作者决定，实测真实源里就有
  /// `Komiic` / `ManHuaGui` 这种含大写的（venera 原样保留，注册进 `ComicSource`
  /// 后是 `custom_js_Komiic` / `custom_js_ManHuaGui`）。而探索页、请求与续页令牌
  /// 拿到的 key 可能来自快照、URL、续页句柄，大小写不保证。存储与查找都走这一个
  /// 函数，才能保证 `providerOf('custom_js_Komiic')` 与
  /// `providerOf('custom_js_komiic')` 命中同一项。
  ///
  /// 为什么之前会崩：`register` 存**原始** key、`providerOf` 查**归一化** key，
  /// 含大写字母的源永远查不到 → 探索页 `registry.providerOf(key)!` 抛
  /// `Null check operator used on a null value` → release 下整页灰屏。
  ///
  /// ⚠️ 只用于 `_providers` 的索引键、[providerKeys] 的键，以及续页令牌 / 上下文
  /// 指纹的**比较**。对外一律保留原始大小写：
  /// - [sourceEnabled] / `ComicSource.find` 是精确匹配，传小写 = 源不存在；
  /// - 描述符 / 页面状态 / 快照 ID / `installations.json` 都按原始 key 落盘与展示，
  ///   改口径会让已装源失联。
  static String _normalizeKey(String sourceKey) =>
      sourceKey.trim().toLowerCase();

  ExploreSourceDescriptor _descriptor(ExploreProvider provider) =>
      transformDescriptor?.call(provider.descriptor) ?? provider.descriptor;

  final ExploreSessionPolicy _policy;
  final ExploreClock _clock;
  final ExploreContinuationCodec _codec;

  final Map<String, ExploreProvider> _providers = <String, ExploreProvider>{};
  final Map<String, _ExploreSession> _sessions = <String, _ExploreSession>{};

  /// 注册（或替换）一个源。返回 `this` 便于链式组装。
  ///
  /// 索引键走 [_normalizeKey]：同一个源无论用哪种大小写注册/查找都指向同一项；
  /// 只有大小写不同的两个 key 视为**同一个源**（后注册者覆盖）。描述符里的
  /// `sourceKey` 保持原样 —— 页面、`ComicSource.find`、快照 ID 都用原始 key。
  ExploreRegistry register(ExploreProvider provider) {
    _providers[_normalizeKey(provider.descriptor.sourceKey)] = provider;
    return this;
  }

  void unregister(String sourceKey) {
    invalidateSource(sourceKey);
    _providers.remove(_normalizeKey(sourceKey));
  }

  bool hasSource(String sourceKey) =>
      _providers.containsKey(_normalizeKey(sourceKey));

  /// 全部源的描述，按注册顺序。
  List<ExploreSourceDescriptor> listSources() {
    final sources = _providers.values
        .where((p) => _enabled(p.descriptor.sourceKey))
        .map(_descriptor)
        .where((d) => d.entries.isNotEmpty)
        .toList();
    return orderSources?.call(sources) ?? sources;
  }

  /// 全部源及其实时可用状态。
  List<ExploreSourceState> listSourceStates() => listSources()
      .map((descriptor) => ExploreSourceState(
          descriptor: descriptor,
          // 索引键与 [register] 同走 [_normalizeKey]，因此这里必然命中。
          // 曾经这里用原始 key 直接查（存储也是原始），看起来一致；真正崩的是
          // 页面随后调用的 [providerOf]（存储原始 / 查找归一化），见本类
          // [_normalizeKey] 的说明。
          loggedIn: _providers[_normalizeKey(descriptor.sourceKey)]!.isLoggedIn))
      .toList(growable: false);

  /// 单个源的描述；未知源返回 `null`。
  ///
  /// [sourceKey] 大小写不敏感；是否启用的判断一律用 Provider 描述符里的**原始**
  /// sourceKey（见 [_enabled]），不能用入参 —— 入参可能是小写快照值。
  ExploreSourceDescriptor? describe(String sourceKey) {
    final provider = _providers[_normalizeKey(sourceKey)];
    return provider == null || !_enabled(provider.descriptor.sourceKey)
        ? null
        : _descriptor(provider);
  }

  /// 按 sourceKey 取 Provider；大小写不敏感，未知源返回 `null`。
  ///
  /// 页面拿到的 key 来自 `descriptor.sourceKey`（原始大小写），这里归一化后查找
  /// 才能命中 `custom_js_Komiic` 这类含大写的源。
  ExploreProvider? providerOf(String sourceKey) =>
      _providers[_normalizeKey(sourceKey)];

  /// 已注册源的 key 快照（**不**经过启用/可见性过滤）。
  ///
  /// key 是 [_normalizeKey] 之后的**内部索引键**（大小写不敏感）。绑定层的增量
  /// 同步（`ExploreBindings.syncJsSources`）必须用同一口径构造待同步集合，
  /// 否则 `providerKeys` 里的 `custom_js_komiic` 与 `desired` 里的
  /// `custom_js_Komiic` 永远对不上：每次同步都会把 JS Provider 先摘掉再注册，
  /// 进行中的请求会被 `_loadForContext` 的 `identical` 判成「账号或站点已变化」。
  ///
  /// 与 [listSources] 的区别：那个是「UI 可见的源」，这个是「注册表里有什么」。
  /// 绑定层用它做增量同步（新装的 JS 源要补注册、卸载的要摘掉），
  /// 不能拿可见列表来算差集 —— 被用户隐藏的源仍然注册着，不该被误删。
  ///
  /// ⚠️ 不能拿这里的 key 去 `ComicSource.find`：那是精确匹配，需要 Provider
  /// 描述符里的原始 sourceKey。
  List<String> get providerKeys =>
      List<String>.unmodifiable(_providers.keys.toList(growable: false));

  /// 当前上下文指纹（`sourceKey -> fingerprint`）。
  ///
  /// 绑定层用它比较"身份/站点是否变了"，变了就 release 对应源上的会话。
  ///
  /// key 是**原始 sourceKey**（`provider.descriptor.sourceKey`），不是归一化索引：
  /// 本方法的比对结果会经 `ExploreBindings.refreshContext()` 的返回值交给页面，
  /// 而页面（如 `ExploreResultPage._verifyContext`）拿它和 `widget.sourceKey`
  /// （描述符原始 key）比较。返回小写会让含大写字母的 JS 源
  /// （`custom_js_Komiic`）在账号/站点变化后永远命中不了 —— 结果页不重载，
  /// 继续显示上一个账号的内容。绑定层只做整表比较，两种口径都能用。
  Map<String, String> contextFingerprints() => <String, String>{
        for (final provider in _providers.values)
          provider.descriptor.sourceKey: provider.contextFingerprint,
      };

  // ── 会话 ──────────────────────────────────────────────────────────────────

  /// 新建一个消费者会话。
  ///
  /// 只管理本地句柄状态，**不发任何网络请求**。
  String createSession() {
    _pruneSessions();
    final id = _nextSessionId();
    final now = _clock();
    _sessions[id] = _ExploreSession(id, now);
    _enforceSessionLimit();
    return id;
  }

  /// 释放会话（幂等）。只清自己的续页句柄，不影响其它消费者。
  void releaseSession(String sessionId) {
    _sessions.remove(sessionId);
  }

  /// 会话是否仍存活。
  bool isSessionAlive(String sessionId) {
    _pruneSessions();
    return _sessions.containsKey(sessionId);
  }

  /// 手动使某源上的全部会话失效（账号/站点变化时调用）。
  ///
  /// 返回被清掉的会话数量。
  int invalidateSource(String sourceKey) {
    final key = _normalizeKey(sourceKey);
    final victims = <String>[];
    for (final entry in _sessions.entries) {
      // 令牌里的 key 大小写可能来自旧版本/旧快照，按归一化口径比较。
      final hasSourceHandle = entry.value.handles.values
          .any((token) => _normalizeKey(token.sourceKey) == key);
      if (hasSourceHandle) {
        victims.add(entry.key);
      }
    }
    for (final id in victims) {
      _sessions.remove(id);
    }
    return victims.length;
  }

  /// 清空全部会话（测试与"账号实质变化"时使用）。
  void invalidateAll() => _sessions.clear();

  int get sessionCount {
    _pruneSessions();
    return _sessions.length;
  }

  int handleCountOf(String sessionId) =>
      _sessions[sessionId]?.handles.length ?? 0;

  int _sessionCounter = 0;

  String _nextSessionId() => 'explore-session-${++_sessionCounter}';

  void _pruneSessions() {
    final now = _clock();
    final stale = <String>[];
    for (final entry in _sessions.entries) {
      if (now.difference(entry.value.lastUsedAt) >= _policy.idleTtl) {
        stale.add(entry.key);
      }
    }
    for (final id in stale) {
      _sessions.remove(id);
    }
  }

  void _enforceSessionLimit() {
    while (_sessions.length > _policy.maxSessions) {
      String? oldestId;
      DateTime? oldestAt;
      for (final entry in _sessions.entries) {
        if (oldestAt == null || entry.value.lastUsedAt.isBefore(oldestAt)) {
          oldestAt = entry.value.lastUsedAt;
          oldestId = entry.key;
        }
      }
      if (oldestId == null) return;
      _sessions.remove(oldestId);
    }
  }

  // ── 校验 ──────────────────────────────────────────────────────────────────

  /// 校验请求的源 / 入口 / 选项 / 分类 / 续页句柄。
  ///
  /// 校验通过返回规范化后的真实请求（选项已回落到描述符默认值、续页游标已解出）；
  /// 失败返回结构化错误。
  ///
  /// key 口径：**查找用 [_normalizeKey]、对外用原始 key**。`sourceKey` 入参可能
  /// 来自快照/URL（大小写不保证），但续页令牌会跨进程落盘、快照恢复侧拿的是
  /// 描述符里的原始 key，所以解析结果的 `sourceKey` 一律回填 Provider 描述符里的
  /// 原始值，两侧才同口径。
  ExploreResult<ExploreResolvedRequest> validate(ExploreRequest request) {
    final key = _normalizeKey(request.sourceKey);
    final provider = _providers[key];
    if (provider == null) {
      return ExploreFailure(
        ExploreError(
            ExploreErrorCode.unsupported, '未知的探索源：${request.sourceKey}'),
      );
    }
    // ⚠️ 启用回调必须收到**原始** key：`ComicSource.find` 是精确匹配，传归一化
    // 小写会让 `custom_js_Komiic` 这类源被判成不存在（accessDenied）。
    final canonicalKey = provider.descriptor.sourceKey;
    if (!_enabled(canonicalKey)) {
      return const ExploreFailure(
          ExploreError(ExploreErrorCode.accessDenied, '漫画源已停用'));
    }
    final descriptor = _descriptor(provider);
    final entry = descriptor.entryById(request.entryId);
    if (entry == null) {
      return ExploreFailure(
        ExploreError(
          ExploreErrorCode.unsupported,
          '该源没有入口：${request.entryId}',
        ),
      );
    }
    if (descriptor.requiresLogin && !provider.isLoggedIn) {
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.loginRequired, '该源需要登录后才能浏览'),
      );
    }

    final rawSessionId = request.sessionId.trim();
    if (rawSessionId.isEmpty) {
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.invalidArgument, '缺少会话 ID'),
      );
    }

    // 选项规范化：显式未知 → invalidArgument；未给 → 描述符默认值。
    String? optionId;
    if (entry.options.isNotEmpty) {
      final requested = request.options.first;
      if (requested == null || requested.isEmpty) {
        optionId = entry.defaultOptionIdOrFirst;
      } else if (entry.optionById(requested) == null) {
        return ExploreFailure(
          ExploreError(
            ExploreErrorCode.invalidArgument,
            '未知的选项：$requested',
          ),
        );
      } else {
        optionId = requested;
      }
    } else if (!request.options.isEmpty) {
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.invalidArgument, '该入口不接受选项'),
      );
    }

    final categoryKey = _categoryKeyOf(request.category);

    // 单页入口不接受续页：这是参数组合错误，必须在 token 校验之前判定，
    // 否则任意续页值都会先撞上 expiredContinuation，把责任推给"过期"。
    if (request.continuation != null && entry.singlePage) {
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.invalidArgument, '该入口只有单页'),
      );
    }

    var cursor = '';
    if (request.continuation != null) {
      final decoded = resolveContinuation(
        raw: request.continuation!,
        sessionId: rawSessionId,
        sourceKey: canonicalKey,
        entryId: entry.id,
        optionId: optionId,
        categoryKey: categoryKey,
      );
      if (decoded.errorOrNull != null) {
        return ExploreFailure(decoded.errorOrNull!);
      }
      cursor = decoded.dataOrNull!.cursor;
    }

    return ExploreSuccess(ExploreResolvedRequest(
      request: ExploreRequest(
        sessionId: rawSessionId,
        sourceKey: canonicalKey,
        entryId: entry.id,
        options: optionId == null
            ? ExploreOptions.none
            : ExploreOptions.single(optionId),
        category: request.category,
        continuation: request.continuation,
        categoryId: request.categoryId,
      ),
      provider: provider,
      entry: entry,
      optionId: optionId,
      cursor: cursor,
      isFirstPage: request.continuation == null,
    ));
  }

  /// 校验续页句柄并返回其游标。
  ///
  /// 句柄里的 sourceKey 大小写不敏感比较：旧版本令牌（例如修复前写进快照的
  /// 小写 `k` 段）与描述符里的原始 key 必须被视为同一上下文，否则快照恢复
  /// （`mintContinuationFromRaw`）会静默判成「续页已失效」。
  ExploreResult<ExploreContinuationToken> resolveContinuation({
    required String raw,
    required String sessionId,
    required String sourceKey,
    required String entryId,
    required String? optionId,
    required String categoryKey,
  }) {
    _pruneSessions();
    final token = _codec.decode(raw);
    if (token == null) {
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.expiredContinuation, '续页句柄无效'),
      );
    }
    final session = _sessions[sessionId];
    if (session == null) {
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.expiredContinuation, '会话已过期'),
      );
    }
    final normalizedOption = optionId ?? '';
    if (token.sessionId != sessionId ||
        // 源 key 大小写不敏感：令牌里的 key 可能来自旧版本（小写）或含大写字母
        // 的真实源（`custom_js_Komiic`），两者指同一个源。
        _normalizeKey(token.sourceKey) != _normalizeKey(sourceKey) ||
        token.entryId != entryId ||
        token.optionKey != normalizedOption ||
        token.categoryKey != categoryKey) {
      return const ExploreFailure(
        ExploreError(
          ExploreErrorCode.expiredContinuation,
          '续页句柄与当前选择不匹配',
        ),
      );
    }
    // 句柄必须仍登记在这个会话名下：被 LRU 淘汰或被 release 后重放要明确失败。
    if (!session.handles.containsKey(raw)) {
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.expiredContinuation, '续页句柄已过期'),
      );
    }
    session.handles.remove(raw);
    session.handles[raw] = token;
    session.lastUsedAt = _clock();
    return ExploreSuccess(token);
  }

  /// 为 [page] 生成下一句柄；没有下一页返回 `null`。
  String? mintContinuation({
    required String sessionId,
    required String sourceKey,
    required String entryId,
    required String? optionId,
    required ExploreCategoryTarget? category,
    required String? cursor,
  }) {
    if (cursor == null || cursor.isEmpty) return null;
    final session = _sessions[sessionId];
    if (session == null) return null;
    final token = ExploreContinuationToken(
      sessionId: sessionId,
      sourceKey: sourceKey,
      entryId: entryId,
      optionKey: optionId ?? '',
      categoryKey: _categoryKeyOf(category),
      cursor: cursor,
    );
    final raw = _codec.encode(token);
    session.handles.remove(raw);
    session.handles[raw] = token;
    while (session.handles.length > _policy.maxHandlesPerSession) {
      final oldest = session.handles.keys.first;
      session.handles.remove(oldest);
    }
    session.lastUsedAt = _clock();
    return raw;
  }

  /// 由**上个子进程**的快照里保存的 raw handle 重铸续页句柄。
  ///
  /// 与 [mintContinuation] 的区别只有两处：
  /// 1. cursor 来自 raw handle 的 `u` 段（`_codec.decode` 取出），不是本次响应；
  /// 2. 用**新的** sessionId 重新登记（旧 sessionId 在 decode 时被读入但不参与校验
  ///    —— 见 `_Base64ContinuationCodec.decode`，重铸即换新 id）。
  ///
  /// 上下文必须与本入口一致，否则返回 null：校验口径对齐 [resolveContinuation]，
  /// categoryKey 口径对齐 [_categoryKeyOf]。
  /// 校验不通过（含 decode 失败 / cursor 为空 / 会话不存在）一律返回 null，
  /// 调用方**必须**走"从头刷新"出口，不允许静默早退。
  ///
  /// 为什么存 raw 而不是裸 cursor：raw 里同时带着 `k/e/o/c` 四个上下文段，
  /// 重铸时可以就地校验；只存 `u` 的话，一份被改坏或来自别的入口的快照会让
  /// 续页请求**静默打到错误入口**。两者在快照里一样长，存 raw 严格更安全。
  ///
  /// sourceKey 大小写不敏感比较：快照读取方（结果页/列表控制器）传的是描述符里
  /// 的原始 key，而修复前的令牌 `k` 段曾被写成小写；两者必须视为同一源，否则
  /// `custom_js_Komiic` 的快照会被静默判成「续页已失效」。
  String? mintContinuationFromRaw({
    required String raw,
    required String sessionId,
    required String sourceKey,
    required String entryId,
    required String? optionId,
    required ExploreCategoryTarget? category,
  }) {
    final decoded = _codec.decode(raw);
    if (decoded == null) return null;
    if (_normalizeKey(decoded.sourceKey) != _normalizeKey(sourceKey) ||
        decoded.entryId != entryId ||
        decoded.optionKey != (optionId ?? '') ||
        decoded.categoryKey != _categoryKeyOf(category)) {
      return null;
    }
    // 复用而非复制登记/LRU 逻辑：`mintContinuation` 的第一动作就是空 cursor 判 null。
    return mintContinuation(
      sessionId: sessionId,
      sourceKey: sourceKey,
      entryId: entryId,
      optionId: optionId,
      category: category,
      cursor: decoded.cursor,
    );
  }

  static String _categoryKeyOf(ExploreCategoryTarget? target) {
    if (target == null) return '';
    return '${target.kind}|${target.value}|${target.optionId ?? ''}';
  }

  // ── 加载 ──────────────────────────────────────────────────────────────────

  /// 概览。校验失败不发网络请求。
  Future<ExploreResult<ExploreOverview>> loadOverview(
    ExploreRequest request,
  ) async {
    final resolved = validate(request);
    final error = resolved.errorOrNull;
    if (error != null) return ExploreFailure(error);
    final r = resolved.dataOrNull!;
    final result = await _loadForContext(
      r,
      () => r.provider.loadOverview(_withResolvedOptions(request, r)),
    );
    return _attachOverviewTokens(result, r);
  }

  /// 漫画页（普通列表 / 榜单 / 分类结果 / 分区更多）。
  Future<ExploreResult<ExploreComicPage>> loadComics(
    ExploreRequest request,
  ) async {
    final resolved = validate(request);
    final error = resolved.errorOrNull;
    if (error != null) return ExploreFailure(error);
    final r = resolved.dataOrNull!;

    final result = await _loadForContext(
      r,
      () => r.provider.loadComics(_withResolvedOptions(request, r)),
    );
    return _attachTokens(result, r);
  }

  /// 分类目录。
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
    ExploreRequest request,
  ) async {
    final resolved = validate(request);
    final error = resolved.errorOrNull;
    if (error != null) return ExploreFailure(error);
    final r = resolved.dataOrNull!;
    return _loadForContext(
      r,
      () => r.provider.loadDirectory(_withResolvedOptions(request, r)),
    );
  }

  /// 身份/站点在请求途中变化时，旧响应不得进入新上下文，也不得发放续页句柄。
  Future<ExploreResult<T>> _loadForContext<T>(
    ExploreResolvedRequest resolved,
    Future<ExploreResult<T>> Function() load,
  ) async {
    final provider = resolved.provider;
    final loggedIn = provider.isLoggedIn;
    if (provider.descriptor.requiresLogin && !loggedIn) {
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.loginRequired, '该源需要登录后才能浏览'),
      );
    }
    final fingerprint = provider.contextFingerprint;
    final result = await load();
    // 这里用的是 `resolved.request.sourceKey`（validate 回填的**原始** key）。
    // providerOf/provider 查找本身大小写不敏感，两种口径都能命中；但启用回调
    // 走 `ComicSource.find` 精确匹配，所以下面必须传原始 key。
    final current = providerOf(resolved.request.sourceKey);
    final currentLoggedIn = current?.isLoggedIn ?? false;
    if (current != null &&
        current.descriptor.requiresLogin &&
        !currentLoggedIn) {
      releaseSession(resolved.request.sessionId);
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.loginRequired, '登录状态已变化，请重新登录'),
      );
    }
    if (!_enabled(provider.descriptor.sourceKey) ||
        !identical(current, provider) ||
        currentLoggedIn != loggedIn ||
        current?.contextFingerprint != fingerprint) {
      releaseSession(resolved.request.sessionId);
      return const ExploreFailure(
        ExploreError(ExploreErrorCode.expiredContinuation, '账号或站点已变化，请重新加载'),
      );
    }
    return result;
  }

  /// 统一 `load`：按入口能力和目标自动分派。
  ///
  /// 无目标的分类/期号入口先展示目录，选中目标后加载漫画；普通推荐首屏
  /// 优先读取概览，仅在明确不支持概览时回落到列表。续页与单页随机直接读列表。
  Future<ExploreResult<Object>> load(ExploreRequest request) async {
    final resolved = validate(request);
    final error = resolved.errorOrNull;
    if (error != null) return ExploreFailure(error);
    final entry = resolved.dataOrNull!.entry;
    final hasTarget = request.category != null || request.categoryId != null;
    if (!hasTarget && request.continuation == null) {
      if (entry.kind == ExploreSectionKind.category || entry.directoryAsTab) {
        return _remap(await loadDirectory(request));
      }
      if (entry.kind == ExploreSectionKind.recommend && !entry.singlePage) {
        final overview = await loadOverview(request);
        if (overview.errorOrNull?.code != ExploreErrorCode.unsupported) {
          return _remap(overview);
        }
      }
    }
    return _remap(await loadComics(request));
  }

  static ExploreResult<Object> _remap<T>(ExploreResult<T> source) {
    final error = source.errorOrNull;
    if (error != null) return ExploreFailure(error);
    return ExploreSuccess<Object>(source.dataOrNull as Object);
  }

  ExploreRequest _withResolvedOptions(
    ExploreRequest request,
    ExploreResolvedRequest resolved,
  ) {
    return request.copyWith(
      entryId: resolved.entry.id,
      options: resolved.optionId == null
          ? ExploreOptions.none
          : ExploreOptions.single(resolved.optionId!),
      // 适配器只认源自己的游标（页码 / next 链接）：Registry 负责把 UI 传回来的
      // opaque 句柄解成游标。这样源适配器完全不需要知道会话与句柄编码的存在。
      continuation: resolved.isFirstPage ? null : resolved.cursor,
      clearContinuation: resolved.isFirstPage,
    );
  }

  /// 把适配器返回的"游标型"续页信息换成对上句柄。
  ///
  /// 适配器只负责说"还有下一页，游标是 X"；句柄绑定 sessionId/源/入口/选项/分类
  /// 由 Registry 统一完成，源适配器不需要（也不应该）知道会话的存在。
  ExploreResult<ExploreComicPage> _attachTokens(
    ExploreResult<ExploreComicPage> result,
    ExploreResolvedRequest resolved,
  ) {
    final page = result.dataOrNull;
    if (page == null) return result;
    if (page.isSinglePage || resolved.entry.singlePage) {
      return ExploreSuccess(ExploreComicPage(
        sourceKey: resolved.request.sourceKey,
        entryId: resolved.entry.id,
        items: page.items,
        optionId: resolved.optionId,
        categoryId: resolved.request.categoryId,
        nextToken: null,
        totalPages: resolved.entry.singlePage ? null : page.totalPages,
      ));
    }
    final rawCursor = page.nextToken;
    final token = mintContinuation(
      sessionId: resolved.request.sessionId,
      sourceKey: resolved.request.sourceKey,
      entryId: resolved.entry.id,
      optionId: resolved.optionId,
      category: resolved.request.category,
      cursor: rawCursor,
    );
    return ExploreSuccess(ExploreComicPage(
      sourceKey: resolved.request.sourceKey,
      entryId: resolved.entry.id,
      items: page.items,
      optionId: resolved.optionId,
      categoryId: resolved.request.categoryId,
      nextToken: token,
      totalPages: page.totalPages,
    ));
  }

  /// 概览分区里的 `moreEntryId` 不携带游标（首屏永远是首页），因此这里只做
  /// 分区错误与身份的整理；分区自身的续页在进入结果页后由 `loadComics` 发放。
  ExploreResult<ExploreOverview> _attachOverviewTokens(
    ExploreResult<ExploreOverview> result,
    ExploreResolvedRequest resolved,
  ) {
    final overview = result.dataOrNull;
    if (overview == null) return result;
    return ExploreSuccess(ExploreOverview(
      sourceKey: resolved.request.sourceKey,
      entryId: resolved.entry.id,
      sections: overview.sections,
    ));
  }
}

/// 校验通过后的解析结果。
class ExploreResolvedRequest {
  const ExploreResolvedRequest({
    required this.request,
    required this.provider,
    required this.entry,
    required this.optionId,
    required this.cursor,
    required this.isFirstPage,
  });

  final ExploreRequest request;
  final ExploreProvider provider;
  final ExploreEntry entry;
  final String? optionId;
  final String cursor;
  final bool isFirstPage;
}

/// 默认句柄编码：JSON + base64Url（不含凭据，可序列化）。
class _Base64ContinuationCodec implements ExploreContinuationCodec {
  const _Base64ContinuationCodec();

  @override
  String encode(ExploreContinuationToken token) {
    final payload = jsonEncode(<String, Object?>{
      's': token.sessionId,
      'k': token.sourceKey,
      'e': token.entryId,
      'o': token.optionKey,
      'c': token.categoryKey,
      'u': token.cursor,
    });
    return base64Url.encode(utf8.encode(payload));
  }

  @override
  ExploreContinuationToken? decode(String raw) {
    try {
      final decoded = utf8.decode(base64Url.decode(raw));
      final json = jsonDecode(decoded);
      if (json is! Map) return null;
      final cursor = json['u']?.toString() ?? '';
      if (cursor.isEmpty) return null;
      return ExploreContinuationToken(
        sessionId: json['s']?.toString() ?? '',
        sourceKey: json['k']?.toString() ?? '',
        entryId: json['e']?.toString() ?? '',
        optionKey: json['o']?.toString() ?? '',
        categoryKey: json['c']?.toString() ?? '',
        cursor: cursor,
      );
    } catch (_) {
      return null;
    }
  }
}
