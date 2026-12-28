/// 探索列表的公共控制器。
///
/// 概览 / 榜单 / 分类 / 分区更多 / 随机共用同一份加载、续页、去重、屏蔽过滤与
/// 竞态处理逻辑，避免每个页面各写一遍。
library;

import 'package:flutter/foundation.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/base_comic_codec.dart';

/// 列表的一个可见条目（保留原始条目，便于屏蔽占位展示）。
class ExploreListItem {
  const ExploreListItem({
    required this.comic,
    required this.blockedBy,
  });

  final BaseComic comic;

  /// 命中的屏蔽词；为空表示未屏蔽。
  final String? blockedBy;

  bool get isBlocked => blockedBy != null;

  /// 去重身份：源 key + 原始 id。`BaseComic` 自身没有来源字段，因此由控制器
  /// 带上来源。
  String dedupeKeyOf(String sourceKey) => '$sourceKey\u0000${comic.id}';
}

/// 列表状态快照。
class ExploreListState {
  const ExploreListState({
    this.items = const <ExploreListItem>[],
    this.loading = false,
    this.loadingMore = false,
    this.error,
    this.moreError,
    this.hasMore = false,
    this.totalPages,
    this.optionId,
  });

  final List<ExploreListItem> items;
  final bool loading;

  /// 是否正在追加下一页（与首次 loading 区分，页尾显示独立指示器）。
  final bool loadingMore;

  /// 首次加载/刷新的错误。
  final ExploreError? error;

  /// 追加失败：**必须保留旧条目与 token**，页尾给手动重试。
  final ExploreError? moreError;

  final bool hasMore;
  final int? totalPages;
  final String? optionId;

  /// 原始（未过滤）条目是否为空但仍有下一页：过滤后为空时仍可继续加载。
  bool get isEmpty => items.every((item) => item.isBlocked);

  bool get hasVisibleItems => items.any((item) => !item.isBlocked);

  ExploreListState copyWith({
    List<ExploreListItem>? items,
    bool? loading,
    bool? loadingMore,
    ExploreError? error,
    bool clearError = false,
    ExploreError? moreError,
    bool clearMoreError = false,
    bool? hasMore,
    int? totalPages,
    String? optionId,
  }) {
    return ExploreListState(
      items: items ?? this.items,
      loading: loading ?? this.loading,
      loadingMore: loadingMore ?? this.loadingMore,
      error: clearError ? null : (error ?? this.error),
      moreError: clearMoreError ? null : (moreError ?? this.moreError),
      hasMore: hasMore ?? this.hasMore,
      totalPages: totalPages ?? this.totalPages,
      optionId: optionId ?? this.optionId,
    );
  }
}

/// 屏蔽判定回调：返回命中的关键词，未命中返回 null。
typedef ExploreBlockingResolver = String? Function(BaseComic comic);

class ExploreListController extends ChangeNotifier {
  ExploreListController({
    required this.registry,
    required this.sourceKey,
    required this.entryId,
    required this.sessionId,
    this.blockingResolver,
  });

  final ExploreRegistry registry;
  final String sourceKey;
  final String entryId;
  final String sessionId;

  /// 为空表示不做屏蔽过滤（保持原始列表）。
  ExploreBlockingResolver? blockingResolver;

  ExploreListState get state => _state;
  ExploreListState _state = const ExploreListState();

  /// 请求代次：切源/选项/分类/刷新都自增；异步回调只提交到匹配代次。
  int _generation = 0;

  /// 当前分类/期号等目标快照。
  ExploreCategoryTarget? _category;
  String? _categoryId;

  /// 当前选项快照。
  ///
  /// 必须**原样保存**并用于续页：无选项入口若在续页时发送
  /// `ExploreOptions.single('')`，会被 Registry 判成"该入口不接受选项"而失败。
  ExploreOptions _options = ExploreOptions.none;

  /// 当前续页句柄（opaque token）。
  String? _nextToken;

  /// 同一列表一次只加载一页。
  bool _inFlight = false;

  /// 已提交的原始页签名（检测"有 next 但连续返回同一页"的异常）。
  String? _lastPageSignature;

  bool _disposed = false;

  String? get nextToken => _nextToken;

  ExploreCategoryTarget? get category => _category;

  String? get categoryId => _categoryId;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// 首次加载 / 切换目标 / 刷新。
  ///
  /// [category] 与 [categoryId] 一起切换；[optionId] 通过 request 传入。
  Future<void> load({
    ExploreOptions options = ExploreOptions.none,
    ExploreCategoryTarget? category,
    String? categoryId,
    bool clearCategory = false,
  }) async {
    if (_disposed) return;
    _generation++;
    final generation = _generation;
    _inFlight = true;
    _category = clearCategory ? null : (category ?? _category);
    _categoryId = clearCategory ? null : (categoryId ?? _categoryId);
    _options = options;
    _nextToken = null;
    _lastPageSignature = null;
    _state = ExploreListState(
      loading: true,
      optionId: options.first,
    );
    _notify();

    final result = await registry.loadComics(ExploreRequest(
      sessionId: sessionId,
      sourceKey: sourceKey,
      entryId: entryId,
      options: options,
      category: _category,
      categoryId: _categoryId,
    ));

    if (_disposed || generation != _generation) return;
    _inFlight = false;
    final error = result.errorOrNull;
    if (error != null) {
      _state = _state.copyWith(loading: false, error: error);
      _notify();
      return;
    }
    final page = result.dataOrNull!;
    _nextToken = page.nextToken;
    _lastPageSignature = _signatureOf(page.items);
    _state = ExploreListState(
      items: _mapItems(page.items),
      hasMore: page.hasMore,
      totalPages: page.totalPages,
      optionId: options.first,
    );
    _notify();
  }

  /// 追加下一页。失败时保留旧条目与 token，并把错误放在页尾。
  ///
  /// **不变式：`_nextToken == null` ⇒ `hasMore == false`。**
  /// 凡给 `_nextToken` 赋值处一并维护 `hasMore`（`load`/`loadMore` 成功路径天然
  /// 满足 —— `ExploreComicPage.hasMore` 就是 `nextToken != null`）；[_failContinuation]
  /// 是唯一能同时置空 token 与 hasMore 的地方。
  /// 因此这里**没有**任何"以 `token == null` 为条件的静默 return"：拿不到可用句柄
  /// 时唯一的走法就是 `_failContinuation`（写 `moreError` 并通知 UI）。
  Future<void> loadMore() async {
    if (_disposed || _inFlight) return;

    // 先按 `hasMore` 分流，**不按 token 分流** —— 这样下面那个"token 为 null"
    // 的分支里只有一条路（显式出口），结构上不存在"token 为 null 就 return
    // 而不写 moreError"的路径。
    //
    // `hasMore == false` 表示本来就没有下一页可拿：不发请求，也不写 moreError。
    // 这不是缺陷 A：页尾的渲染门是 `error != null || state.hasMore`，两者都假时
    // 页尾渲染的是一个空 `SizedBox` —— **根本没有按钮可点**，不存在"能点但没反应"；
    // `_onScroll` 同样以 `state.hasMore` 为门，也不会自动续页。
    // 若在这里硬写 moreError，反倒会把一个正常的"到底了"渲染成红色的"已失效"。
    // 单页入口的既有用例走的正是这一支。
    if (!_state.hasMore) return;

    final token = _nextToken;
    if (token == null) {
      // 走到这里 hasMore 一定为真 ⇒ 能翻却没有可用的续页句柄
      // （快照缺 nextHandle / 重铸返回 null / registry 判 expiredContinuation）。
      // 唯一出口，绝不 return 了事。
      _failContinuation('上次的续页进度已失效，请从头刷新');
      return;
    }

    final generation = _generation;
    _inFlight = true;
    _state = _state.copyWith(loadingMore: true, clearMoreError: true);
    _notify();

    final result = await registry.loadComics(ExploreRequest(
      sessionId: sessionId,
      sourceKey: sourceKey,
      entryId: entryId,
      options: _options,
      category: _category,
      categoryId: _categoryId,
      continuation: token,
    ));

    if (_disposed || generation != _generation) return;
    _inFlight = false;
    final error = result.errorOrNull;
    if (error != null) {
      // token 保持原样：用户可用同一个 token 重试。
      _state = _state.copyWith(loadingMore: false, moreError: error);
      _notify();
      return;
    }
    final page = result.dataOrNull!;
    final signature = _signatureOf(page.items);

    // 有 next 但连续返回同一原始页 → 停止自动追页并给可重试异常，避免死循环。
    if (signature != null &&
        signature == _lastPageSignature &&
        page.nextToken != null) {
      _nextToken = null;
      _state = _state.copyWith(
        loadingMore: false,
        hasMore: false,
        moreError: const ExploreError(
          ExploreErrorCode.parse,
          '服务端连续返回同一页，已停止自动加载',
        ),
      );
      _notify();
      return;
    }

    final merged = List<ExploreListItem>.from(_state.items);
    final seen = <String>{
      for (final item in merged) item.dedupeKeyOf(sourceKey),
    };
    for (final item in _mapItems(page.items)) {
      final key = item.dedupeKeyOf(sourceKey);
      if (seen.add(key)) merged.add(item);
    }

    _lastPageSignature = signature;
    _nextToken = page.nextToken;
    _state = _state.copyWith(
      items: merged,
      loadingMore: false,
      hasMore: page.hasMore,
      totalPages: page.totalPages,
      clearMoreError: true,
    );
    _notify();
  }

  /// 单页入口的"换一批"：替换当前批次，不追加。
  Future<void> reloadBatch({
    ExploreOptions options = ExploreOptions.none,
  }) async {
    await load(options: options, clearCategory: true);
  }

  /// 释放会话（页面销毁时调用，幂等）。
  void releaseSession() => registry.releaseSession(sessionId);

  /// 屏蔽设置变化后重算现有条目（保留位置，不重新请求）。
  void applyBlockingResolver(ExploreBlockingResolver? resolver) {
    blockingResolver = resolver;
    if (_disposed) return;
    _state =
        _state.copyWith(items: _mapItems(_state.items.map((e) => e.comic)));
    _notify();
  }

  List<ExploreListItem> _mapItems(Iterable<BaseComic> comics) {
    final resolver = blockingResolver;
    return <ExploreListItem>[
      for (final comic in comics)
        ExploreListItem(
          comic: comic,
          blockedBy: resolver?.call(comic),
        ),
    ];
  }

  String? _signatureOf(List<BaseComic> items) {
    if (items.isEmpty) return '';
    return items.map((e) => e.id).join(',');
  }

  /// 续页能力失效的**唯一**出口：置 hasMore=false、写 moreError、通知 UI。
  ///
  /// 任何"拿不到可用 token"的成因（快照缺 nextHandle / 重铸返回 null /
  /// registry 判 expiredContinuation）都必须落到这里，不得 return 了事。
  void _failContinuation(String message) {
    _nextToken = null;
    _state = _state.copyWith(
      loadingMore: false,
      hasMore: false,
      moreError: ExploreError(ExploreErrorCode.expiredContinuation, message),
    );
    _notify();
  }

  /// 把当前已加载的列表序列化为快照数据。
  ///
  /// 返回可直接传给 [ExploreSnapshotStore.save] 的 Map；
  /// 若列表为空或尚未加载完成，返回 null（不值得存盘）。
  Map<String, dynamic>? toSnapshot() {
    final items = _state.items;
    if (items.isEmpty || _state.loading) return null;
    return {
      'items': [
        for (final item in items) item.comic.toJson(),
      ],
      'hasMore': _state.hasMore,
      'optionId': _state.optionId,
      'optionValues': _options.values,
      'categoryKind': _category?.kind,
      'categoryValue': _category?.value,
      // `optionId` 必须一并存：`_categoryKeyOf` 把它算进 categoryKey，而重建时
      // 若丢了它，带 optionId 的分类目标一往返 categoryKey 就变了、重铸必失败。
      'categoryOptionId': _category?.optionId,
      'categoryId': _categoryId,
      // 续页句柄的 raw 串原样存（不透明字符串，controller 不 decode、不碰 base64）。
      // null 是合法值，表示"没有下一页"；跨进程后它必然要经 registry 重铸
      // ——里面带的旧 sessionId 早已过期。
      'nextHandle': _nextToken,
    };
  }

  /// 从快照恢复列表，跳过首次网络请求。
  ///
  /// 必须在 [load] 之前调用；若已加载过或已 dispose 则忽略。
  void restoreFromSnapshot(Map<String, dynamic> data) {
    if (_disposed) return;
    if (!_state.loading && _state.items.isNotEmpty) return;
    try {
      final rawItems = data['items'];
      if (rawItems is! List || rawItems.isEmpty) return;
      final comics = <BaseComic>[];
      for (final raw in rawItems) {
        if (raw is! Map<String, dynamic>) continue;
        final kind = raw['kind'] as String?;
        if (kind == null) continue;
        try {
          comics.add(baseComicFromJson(kind, raw));
        } catch (_) {
          continue;
        }
      }
      if (comics.isEmpty) return;

      final optionValues = data['optionValues'];
      if (optionValues is List && optionValues.isNotEmpty) {
        _options = ExploreOptions(
          List<String>.from(optionValues.map((e) => e.toString())),
        );
      }
      final catKind = data['categoryKind'] as String?;
      final catValue = data['categoryValue'] as String?;
      if (catKind != null && catValue != null) {
        _category = ExploreCategoryTarget(
          kind: catKind,
          value: catValue,
          optionId: data['categoryOptionId'] as String?,
        );
      }
      _categoryId = data['categoryId'] as String?;

      // 防死循环判据必须一并恢复：`loadMore` 比对它检测"有 next 却连续返回同一
      // 页"。保持 null 会让那段保护恒假 —— 服务端若一直返回同一页就会无限追加。
      _lastPageSignature = _signatureOf(comics);

      _state = ExploreListState(
        items: _mapItems(comics),
        hasMore: data['hasMore'] as bool? ?? false,
        optionId: data['optionId'] as String?,
        loading: false,
      );
      _generation++;

      // ── 续页能力：恢复后**立刻**重铸一次，不做"待铸"中间态 ──────────────
      //
      // 为什么必须重铸而不是原样回填：handle 的载荷第一项就是 `s: sessionId`，
      // 跨重启后旧会话早已不存在。`_load` 每次开头都 `createSession()` 发新 id，
      // 所以哪怕把整个 raw 原样回填 `_nextToken`，`loadMore` 也必被 registry 判成
      // `expiredContinuation`。真正与进程无关、需要留存的是里面的游标。
      //
      // 此时此刻 `sessionId` 已确定（controller 构造时注入，与页面 `_session` 同源），
      // registry 侧没有任何窗口 —— 所以不需要 `_tokenNeedsRemint` 这类伴随状态，
      // 首帧渲染的页尾就是终态：要么「加载更多」真能用，要么「从头刷新」。
      final raw = data['nextHandle'] as String?;

      // (1) 快照自己就说没有下一页：保持 hasMore=false，静默返回。
      //     页尾此时渲染的是空 SizedBox，不是死按钮。
      if (!_state.hasMore) {
        _nextToken = null;
        _notify();
        return;
      }

      // (2)/(3) hasMore 为真却拿不到可用 handle：缺失 / 空串 / 重铸失败
      //         —— 全部走唯一出口，绝不静默早退（否则就是"点了没反应"）。
      final reminted = (raw == null || raw.isEmpty)
          ? null
          : registry.mintContinuationFromRaw(
              raw: raw,
              sessionId: sessionId,
              sourceKey: sourceKey,
              entryId: entryId,
              optionId: _options.first,
              category: _category,
            );
      if (reminted == null) {
        _failContinuation('上次的续页进度已失效，请从头刷新');
        return;
      }
      _nextToken = reminted;
      _notify();
    } catch (_) {}
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }
}
