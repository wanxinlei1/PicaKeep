import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'package:picakeep/foundation/cjk_variant_fold.dart';
import 'package:picakeep/foundation/local_search_core.dart';
import 'package:picakeep/tools/tags_translation.dart';

import 'local_search_suggestion.dart';

/// 搜索触发模式。
///
/// - [submit]：输入只更新建议，回车/点击建议才真正搜索（本地搜索页）；
/// - [debounce]：输入 `debounceDuration` 后自动搜索（已下载页即时过滤）。
enum LocalSearchTriggerMode { submit, debounce }

/// 一次搜索请求：关键词已完成 `normalizeLocalSearchKeyword`。
@immutable
class LocalSearchQuery {
  const LocalSearchQuery({
    required this.keyword,
    required this.aliases,
    this.aliasesExplicit = false,
  });

  /// 规范化后的关键词（已 trim；引号、EH `$`、namespace 复数均已归一）。
  final String keyword;

  /// 本次实际参与匹配的别名（自动反查或调用方显式传入）。
  final List<String> aliases;

  /// 别名是否由调用方显式指定（false = 按当前标签表通用自动反查；
  /// true = 显式传入，或作者点击的「仅 artist 别名」模式）。
  final bool aliasesExplicit;

  bool get isEmpty => keyword.isEmpty;
}

/// 页面注入的真正执行器：本地搜索页走 [LocalSearchDataSource]，
/// 已下载页走内存过滤。
typedef LocalSearchExecutor = FutureOr<void> Function(LocalSearchQuery query);

/// 本地搜索共享控制器（`LocalSearchPage` 与 `download_page` 共用）。
///
/// 负责三件事，保证两处行为只有一份实现：
/// 1. 关键词规范化：转发 [normalizeLocalSearchKeyword]（引号 / `$` / namespace）；
/// 2. 别名推导：`tagAliasesForTag` + 智能匹配拆分（`expandAliasesForSmartMatch`）；
/// 3. 建议列表：chips 直配 + 中文翻译逆查 + [LocalSearchSuggestion] 三行模型。
///
/// 具体的搜索执行（数据源查询 / 内存过滤）由页面通过 [onSearch] 注入，
/// 控制器不依赖 `base.dart`，便于单测与复用。
class LocalSearchController extends ChangeNotifier {
  LocalSearchController({
    required this.triggerMode,
    this.debounceDuration = const Duration(milliseconds: 280),
    this.maxSuggestions = 50,
    this.onSearch,
    bool Function()? smartMatchEnabled,
  }) : _smartMatchEnabled = smartMatchEnabled;

  /// 触发模式；[LocalSearchField] 据此决定输入行为。
  final LocalSearchTriggerMode triggerMode;

  /// [LocalSearchTriggerMode.debounce] 下的合并窗口。
  final Duration debounceDuration;

  /// 建议列表最多展示多少条（本地搜索页历史行为为 50）。
  final int maxSuggestions;

  /// 实际搜索执行器，由页面注入。
  LocalSearchExecutor? onSearch;

  bool Function()? _smartMatchEnabled;
  final TextEditingController textController = TextEditingController();

  List<String> _chips = const <String>[];

  /// chips 的折叠匹配视图（与 [_chips] 同步构建）：每项只算一次 body / 折叠体，
  /// 避免每次键入都对本地搜索页的全量 chips 重新折叠。
  List<({String chip, String bodyLower, String foldedBody})> _chipEntries =
      const <({String chip, String bodyLower, String foldedBody})>[];
  bool _chipsReady = false;
  bool _tagTranslationsReady = false;
  List<LocalSearchSuggestion> _suggestions = const <LocalSearchSuggestion>[];
  String? _lastSubmittedKeyword;
  List<String>? _lastAliases;
  bool _lastAuthorClick = false;
  Timer? _debounceTimer;
  bool _disposed = false;

  /// 输入框当前原始文本（可能带引号）。
  String get text => textController.text;

  /// 当前输入按本地搜索语法规范化后的关键词。
  String get normalizedKeyword => normalizeLocalSearchKeyword(text).trim();

  /// [normalizedKeyword] 的短名。
  String get keyword => normalizedKeyword;

  /// 上一次搜索使用的别名（null = 自动推导）。
  List<String>? get aliases => _lastAliases;

  /// chips 是否已加载完成（未完成时不提供建议）。
  bool get chipsReady => _chipsReady;

  /// 中文标签翻译表是否就绪（未就绪时不做翻译逆查，也不自动反查别名）。
  bool get tagTranslationsReady => _tagTranslationsReady;

  /// 当前建议列表。
  List<LocalSearchSuggestion> get suggestions => _suggestions;

  /// 上一次提交搜索的关键词（null = 还没搜索过）。
  String? get lastSubmittedKeyword => _lastSubmittedKeyword;

  /// 上一次提交时的别名状态：
  /// - null = 通用自动推导（重放时按当前表重算 `tagAliasesForTag`）；
  /// - 非 null = 调用方显式入参，或**作者点击**当时的 artist 别名。
  ///
  /// 作者点击的重放不能复用本值：表晚到/替换时它可能是旧空列表；重放按
  /// [lastWasAuthorClick] 重新调用 `authorAliasesForName(keyword)`。
  List<String>? get lastAliases => _lastAliases;

  /// [lastAliases] 的语义化别名（页面按「上次提交」读取时更直观）。
  List<String>? get lastSubmittedAliases => _lastAliases;

  /// 上一次提交是否为「作者点击」（只做 artist 命名空间别名反查）。
  ///
  /// 为 true 时 [replayLastSearch] 会按最新表重算 `authorAliasesForName`，
  /// 不固化点击瞬间算出的别名；页面切换 scope 时也应据此保留作者模式。
  bool get lastWasAuthorClick => _lastAuthorClick;

  /// 是否有等待触发的防抖搜索（`debounce` 模式下用户刚输入、尚未到 280ms）。
  ///
  /// 标签表晚到重放时用：若用户正在输入，让防抖任务按就绪后的表执行即可，
  /// 不要重放旧关键词并取消新输入的搜索。
  bool get hasPendingDebouncedSearch => _debounceTimer?.isActive ?? false;

  /// 更新智能匹配开关读取器（页面启动后设置，避免组件依赖全局 `appdata`）。
  void setSmartMatchEnabledReader(bool Function()? reader) {
    _smartMatchEnabled = reader;
  }

  /// 绑定输入文本（同时把光标放到末尾）。
  void setText(String value) {
    textController.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
  }

  /// 清空输入、建议与上次提交状态（不重置 chips / 标签表就绪态）。
  void reset() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _lastSubmittedKeyword = null;
    _lastAliases = null;
    _lastAuthorClick = false;
    if (textController.text.isNotEmpty) {
      textController.clear();
    }
    _setSuggestions(const <LocalSearchSuggestion>[]);
  }

  /// 设置建议数据源（本地标签 + 作者 chips）。
  ///
  /// [recomputeSuggestions] 为 false 时只更新数据源、不立即重算建议（用于
  /// 用户已提交搜索结果、不在编辑态时，避免迟到的 chips 把结果盖住）。
  void setChips(List<String> chips, {bool recomputeSuggestions = true}) {
    _chips = List<String>.unmodifiable(chips);
    _chipEntries = _buildChipEntries(_chips);
    _chipsReady = true;
    if (recomputeSuggestions) {
      updateSuggestions();
    }
  }

  /// 建议数据源不可用：视为已就绪但为空，不阻塞搜索。
  void markChipsUnavailable({bool recomputeSuggestions = true}) {
    _chips = const <String>[];
    _chipEntries =
        const <({String chip, String bodyLower, String foldedBody})>[];
    _chipsReady = true;
    if (recomputeSuggestions) {
      updateSuggestions();
    }
  }

  /// 作用域切换时清空旧 chips 与建议，防止旧作用域的迟到数据被复用。
  void clearChips() {
    _chips = const <String>[];
    _chipEntries =
        const <({String chip, String bodyLower, String foldedBody})>[];
    _chipsReady = false;
    _setSuggestions(const <LocalSearchSuggestion>[]);
  }

  /// 预处理 chips：剥 `作者: ` 前缀、统一小写、预算折叠体（供每次键入复用）。
  static List<({String chip, String bodyLower, String foldedBody})>
      _buildChipEntries(List<String> chips) {
    final entries = <({String chip, String bodyLower, String foldedBody})>[];
    for (final chip in chips) {
      // '作者: ' 前缀只影响展示与点击解前缀，不影响匹配；
      // 作者条目始终参与直配（中文作者名/拼音可命中）；作者点击时由控制器的
      // `authorClick` 模式调 `authorAliasesForName`（不在这里自动反查）。
      final body = chip.startsWith('作者: ')
          ? chip.substring('作者: '.length).trim()
          : chip;
      final bodyLower = body.toLowerCase();
      entries.add((
        chip: chip,
        bodyLower: bodyLower,
        foldedBody: foldCjkForMatch(bodyLower),
      ));
    }
    return entries;
  }

  /// 标签表就绪/替换。表晚到时页面先同步本状态再重放上次搜索。
  void setTagTranslationsReady(
    bool ready, {
    bool recomputeSuggestions = true,
  }) {
    if (_tagTranslationsReady == ready) {
      return;
    }
    _tagTranslationsReady = ready;
    if (recomputeSuggestions) {
      updateSuggestions();
    }
  }

  /// 根据输入（不传则用输入框当前文本）重算建议。
  ///
  /// 保持原 `LocalSearchPage._updateSuggestions` 语义：
  /// - chips 未就绪前直接返回（不误清已有建议）；
  /// - 输入为空清空建议；
  /// - 直配 + 中文翻译逆查，最多 [maxSuggestions] 条。
  void updateSuggestions([String? input]) {
    if (!_chipsReady) {
      return;
    }
    final normalizedInput = normalizeLocalSearchKeyword(input ?? text).trim();
    if (normalizedInput.isEmpty) {
      _setSuggestions(const <LocalSearchSuggestion>[]);
      return;
    }
    final candidates = _candidatesForInput(normalizedInput);
    _setSuggestions(
      candidates
          .take(maxSuggestions)
          .map(_suggestionForChip)
          .toList(growable: false),
    );
  }

  /// 清空建议（关闭下拉）。
  void clearSuggestions() {
    _setSuggestions(const <LocalSearchSuggestion>[]);
  }

  /// 提交搜索。
  ///
  /// [keyword] 不传时用输入框当前文本；[aliases] 为 null 表示按标签表自动
  /// 反查，显式传值（含 `const []`）表示调用方已决定别名、不再自动推导。
  ///
  /// [authorClick] 为 true 表示这是「作者点击」：别名只做 artist 命名空间反查
  /// （`authorAliasesForName(keyword)`），且**重放时按最新表重算**，不固化点击
  /// 瞬间的别名（表未就绪时点击也不会把空别名固化）。与 [aliases] 互斥。
  ///
  /// [LocalSearchTriggerMode.debounce] 下无参调用会按 [debounceDuration] 合并；
  /// 传了 [keyword] 则立即执行（回车、点击建议、程序化重放都用这个入口）。
  Future<void> search({
    String? keyword,
    List<String>? aliases,
    bool authorClick = false,
  }) async {
    if (_disposed) return;
    if (authorClick && aliases != null) {
      throw ArgumentError('authorClick 不能与显式 aliases 同时传入');
    }
    final source = keyword ?? text;
    final normalized = normalizeLocalSearchKeyword(source).trim();
    final shouldDebounce = triggerMode == LocalSearchTriggerMode.debounce &&
        keyword == null &&
        aliases == null &&
        !authorClick;
    if (shouldDebounce) {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(debounceDuration, () {
        if (_disposed) return;
        unawaited(_executeSearch(normalized, null));
      });
      return;
    }
    _debounceTimer?.cancel();
    _debounceTimer = null;
    await _executeSearch(normalized, aliases, authorClick: authorClick);
  }

  /// 按上次提交的别名语义重放一次搜索（标签表晚到 / 数据源版本变化时用）。
  ///
  /// - 上次是作者点击：按最新表重算 `authorAliasesForName(keyword)` 再重放
  ///   （不能复用点击瞬间的旧列表，否则表晚到后仍是空别名/旧别名）；
  /// - 上次是显式别名：复用原始列表（底层显式契约）；
  /// - 上次是普通搜索：按最新表重新自动推导（`_autoAliases`）。
  Future<void> replayLastSearch() async {
    final keyword = _lastSubmittedKeyword;
    if (keyword == null || keyword.isEmpty) {
      return;
    }
    _debounceTimer?.cancel();
    _debounceTimer = null;
    if (_lastAuthorClick) {
      await _executeSearch(keyword, null, authorClick: true);
      return;
    }
    await _executeSearch(keyword, _lastAliases);
  }

  Future<void> _executeSearch(
    String normalized,
    List<String>? aliases, {
    bool authorClick = false,
  }) async {
    if (_disposed) return;
    if (normalized.isEmpty) {
      _lastSubmittedKeyword = null;
      _lastAliases = null;
      _lastAuthorClick = false;
      _setSuggestions(const <LocalSearchSuggestion>[]);
      await onSearch?.call(
        const LocalSearchQuery(
          keyword: '',
          aliases: <String>[],
          aliasesExplicit: true,
        ),
      );
      return;
    }
    final effectiveAliases = authorClick
        ? authorAliasesForName(normalized)
        : (aliases ?? _autoAliases(normalized));
    _lastSubmittedKeyword = normalized;
    _lastAuthorClick = authorClick;
    // 作者点击存的是「当时」的 artist 别名（供 lastSubmittedAliases 读取/页面
    // 切 scope 前判断），重放时仍按 lastWasAuthorClick 重新计算，不依赖本值。
    _lastAliases = authorClick || aliases != null
        ? List<String>.unmodifiable(effectiveAliases)
        : null;
    // 不要在这里清空建议：已下载页是 debounce 触发，输入 280ms 后就会执行搜索；
    // 若搜索时清空建议，面板会「闪一下就消失」（用户 2026-12-02 真机反馈）。
    // 建议面板的显隐由 `LocalSearchField` 按「有建议 + 输入框有焦点」控制：
    // 提交搜索（回车）会 unfocus 从而隐藏；点击建议由字段显式 clearSuggestions。
    await onSearch?.call(
      LocalSearchQuery(
        keyword: normalized,
        aliases: effectiveAliases,
        aliasesExplicit: authorClick || aliases != null,
      ),
    );
  }

  /// 自动别名：长度 ≥ 2 且翻译表就绪时反查（简体 + 繁体），可按设置拆分首词。
  List<String> _autoAliases(String normalizedKeyword) {
    if (!_tagTranslationsReady || normalizedKeyword.length < 2) {
      return const <String>[];
    }
    final aliases = tagAliasesForTag(normalizedKeyword);
    final smartMatch = _smartMatchEnabled?.call() ?? false;
    return expandAliasesForSmartMatch(aliases, enabled: smartMatch);
  }

  /// 为输入生成建议候选集（保持 chips 频次顺序）。
  ///
  /// 两类命中（均为**原样 OR 折叠+去空白**比较，见 `cjk_variant_fold.dart`）：
  /// 1. 直配：chips 条目（'作者: ' 前缀先剥离）包含输入关键词（不区分大小写），
  ///    覆盖英文/日文标签与作者名（含中文作者名/拼音）；`长濑` 与 `長瀬` 都能
  ///    直配 `作者: 长濑彻`。
  /// 2. 翻译层（仅当输入含中文且翻译表就绪）：先一次遍历翻译表逆查
  ///    「中文译名折叠后包含输入」或「中文分类名展开」命中的英文 key 集合，
  ///    再用该集合一次遍历 chips 匹配（先 O(1) 精确匹配，再包含匹配兜底），
  ///    避免 O(翻译表×chips) 的嵌套全遍历。`長瀬` / `长濑` 经折叠命中
  ///    `artist: nagase tooru → 長瀬 徹`，从而带出 `作者: nagase tooru`。
  ///
  /// 性能：chips 的折叠体在 [setChips] 时预构建（[_chipEntries]）；翻译表的
  /// 折叠索引在 `tags_translation.dart` 里惰性构建并随表变更失效
  /// （见 `_getFoldedTagIndex`），每次键入不重新折叠 3.4 万条。
  List<String> _candidatesForInput(String input) {
    final keyword = input.toLowerCase();
    final foldedKeyword = foldCjkForMatch(keyword);
    final candidates = <String>[];

    // 中文输入才做翻译逆查；英文/日文输入由直配覆盖
    final translatedKeys = <String>{};
    if (_tagTranslationsReady && _isChineseText(input)) {
      // 中文分类名展开：'女性/画师/标签' 等 → 对应 namespace 下全部英文 key
      for (final namespace in tagNamespacesForChineseCategory(input)) {
        tagTranslations[namespace]
            ?.forEach((englishKey, _) => translatedKeys.add(englishKey));
      }
      // 中文译名包含匹配：使用折叠缓存一次性收集命中英文 key
      translatedKeys.addAll(tagTranslationKeysForChineseInput(input));
    }

    for (final entry in _chipEntries) {
      // 直配：原样包含 OR 折叠+去空白包含
      if (entry.bodyLower.contains(keyword) ||
          entry.foldedBody.contains(foldedKeyword)) {
        candidates.add(entry.chip);
        continue;
      }
      // 翻译命中：本地标签包含任一命中英文 key（key 已统一小写）
      if (translatedKeys.isNotEmpty &&
          (translatedKeys.contains(entry.bodyLower) ||
              translatedKeys.any((k) => entry.bodyLower.contains(k)))) {
        candidates.add(entry.chip);
      }
    }
    return candidates;
  }

  /// 输入是否包含中文字符（决定是否启用翻译表逆查）。
  bool _isChineseText(String input) => RegExp(r'[一-鿿]').hasMatch(input);

  LocalSearchSuggestion _suggestionForChip(String chip) {
    if (chip.startsWith('作者: ')) {
      return LocalSearchSuggestion(
        namespace: '作者',
        value: chip,
        isAuthor: true,
      );
    }
    // 第一个 `:` 前视为 namespace（无则 tags，与 `translatePrefixedTagLabel`
    // 的拆前缀规则一致）；标题只显示值，副标题再给译文与分类。
    final separator = chip.indexOf(':');
    final namespace =
        separator > 0 ? chip.substring(0, separator).trim() : 'tags';
    final value = separator > 0 ? chip.substring(separator + 1).trim() : chip;
    return LocalSearchSuggestion(
      namespace: namespace,
      value: value,
      cn: tagTranslateWithNs(value, namespace),
    );
  }

  void _setSuggestions(List<LocalSearchSuggestion> next) {
    if (listEquals(_suggestions, next)) {
      return;
    }
    _suggestions = next;
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    textController.dispose();
    super.dispose();
  }
}
