import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/template_field_order.dart'
    show reorderTemplateFieldOrder;

import 'online_search_logic.dart' show comicSourceSearchSection;

/// 「目标」行齿轮打开的搜索源管理页：勾选**哪些源出现在在线搜索页的目标列表里**，
/// 并拖动排定它们的先后。
///
/// 对应 venera 搜索页 `manageSearchSources` 的 `_MultiPagesFilter`（勾选 + 删除 +
/// 添加）在「搜索源」分区上的那一份。
///
/// ## 为什么不复用「关联页面管理」
///
/// `ComicSourcePagesSettingsPage` 只管 explore / category / favorites 三个**关联
/// 页面**分区，它的取数依赖 `ExploreBindings` 注册表（搜索源完全不需要）；硬塞
/// 进去会让它的下拉多一项、而那一项的分支与另外三个完全不同。这里单独一页
/// 比给那个页面加一套分支更小也更好读。
///
/// ## 存储：顺序与勾选**分开存**
///
/// | 语义 | 存储 | 缺省 |
/// |---|---|---|
/// | 源的先后 | `pageOrder['search']`（全部候选源的 key，**与勾不勾选无关**） | 注册顺序 |
/// | 是否显示 | `pageVisibility['search/<key>']`（`false` = 不勾选） | `true`（全部显示） |
///
/// ### 为什么必须拆开
///
/// 早期实现把 `pageOrder['search']` 当**白名单**用（在列表里 = 勾选）。那样
/// 「取消勾选」只能靠删 key 表达，**一取消就丢掉了它在列表里的位置**——用户
/// 看到的是「取消勾选后这一项跳到下半区去了」。用户的心智是「只是不显示，
/// 位置还在那儿，重新勾上应该回到原位」，所以勾选必须独立成 bool。
///
/// 这与「关联页面管理」三个分区**同一套结构**（`pageOrder` + `isPageVisible` +
/// `ComicSourcePreferences.saveConfig`），搜索分区此前偏离了它。
class SearchSourcesSettingsPage extends StatefulWidget {
  const SearchSourcesSettingsPage({super.key});

  @override
  State<SearchSourcesSettingsPage> createState() =>
      _SearchSourcesSettingsPageState();
}

class _SearchSourcesSettingsPageState extends State<SearchSourcesSettingsPage> {
  bool _saving = false;

  /// 刚拖动出来的顺序暂存。
  ///
  /// ## 为什么不能只依赖 `config.pageOrder`
  ///
  /// 拖动结束要先让列表**立刻**变成新顺序，再异步落盘。如果只读 config，
  /// 落盘期间那次 rebuild 读到的是旧配置，列表会先弹回旧顺序、保存完再跳回
  /// 新顺序（肉眼看到一次闪烁）。这里先本地生效，保存结束后清空、
  /// 顺序自然回到 config（两者此时一致）。
  ///
  /// 保存失败时也清空——顺序本就该退回旧值。
  List<String>? _draggedOrder;

  ComicSourceSettings get _config =>
      ComicSourceSettings.fromSettings(appdata.settings);

  /// 本页可以勾选的源：**所有**声明了搜索能力的源，包括当前被 R18 开关隐藏的。
  ///
  /// 为什么包含隐藏源：隐藏只影响「能不能出现在 UI 列表」，用户在这里看到它并
  /// 取消勾选是一次正常操作；把它从本页去掉的话，用户可以在这里「勾选」一个
  /// 自己在列表里根本看不到的源、却没有任何提示。隐藏源在本页用副标题标明。
  List<ComicSource> get _candidates => ComicSource.sources
      .where((source) => source.searchPageData != null)
      .toList(growable: false);

  /// 当前显示顺序下的全部候选 key。
  ///
  /// 取值优先级：刚拖动出来的 [_draggedOrder] → `pageOrder['search']` → 注册顺序。
  /// 末尾补漏是必要的：`pageOrder` 里没有的（新装源 / 从未拖过）要按注册顺序
  /// 追加，否则它们会从列表里消失。
  ///
  /// [config] 由调用方传入：`ComicSourceSettings.fromSettings` 每次都 `jsonDecode`
  /// 一次，`build` 里按行调用会变成每帧几十次解析。
  List<String> _orderedKeysOf(ComicSourceSettings config) {
    final dragged = _draggedOrder;
    if (dragged != null) return dragged;
    final configured = config.pageOrder[comicSourceSearchSection] ?? const [];
    final byKey = {for (final source in _candidates) source.key: source};
    final result = <String>[
      for (final key in configured)
        if (byKey.containsKey(key)) key,
    ];
    for (final source in _candidates) {
      if (!result.contains(source.key)) result.add(source.key);
    }
    return result;
  }

  /// 某个源是否勾选（= 是否显示在搜索目标里）。
  bool _isVisibleIn(ComicSourceSettings config, ComicSource source) =>
      config.isPageVisible(comicSourceSearchSection, source.key);

  /// 统一的配置改动 + 落盘入口。
  ///
  /// [mutate] 在**最新**配置上改一处，然后整体写回。抽成一个入口是为了让
  /// 「勾选 / 排序 / 全部显示」三条路径共用同一套 `_saving` 状态与失败提示，
  /// 不在三处各写一遍 try/finally。
  Future<void> _save(void Function(ComicSourceSettings config) mutate) async {
    setState(() => _saving = true);
    try {
      final config = _config;
      mutate(config);
      await ComicSourcePreferences.saveConfig(config);
      // 保存成功后 `App.notifyDisplaySettingsChanged()` 已由
      // ComicSourcePreferences 发出，搜索页监听它就会重建。
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存失败：$error')));
      }
    } finally {
      // 改动已经进 config（成功）或本就该退回旧值（失败），暂存都要清掉。
      _draggedOrder = null;
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 拖动结束后调整顺序并落盘。
  ///
  /// [newIndex] 是 `ReorderableListView` 给的「**移除该项之前**的目标位置」，
  /// 减一 / 夹紧的语义全交给 [reorderTemplateFieldOrder]（那个坑只在一处守）。
  Future<void> _reorder(int oldIndex, int newIndex) async {
    if (_saving) return;
    final current = _orderedKeysOf(_config);
    final next = reorderTemplateFieldOrder(current, oldIndex, newIndex);
    if (listEquals(next, current)) return;
    setState(() => _draggedOrder = next);
    await _save((config) =>
        config.pageOrder[comicSourceSearchSection] = List<String>.of(next));
  }

  /// 勾选 / 取消一个源。
  ///
  /// **只翻可见性，不动顺序**——这正是用户要的「取消后只是不显示，位置还在」。
  Future<void> _toggle(ComicSource source, bool visible) async {
    if (_saving) return;
    if (!visible) {
      // 不允许把最后一个源也取消掉：搜索页会变成「暂无可搜索的在线源」，
      // 而用户在这个页面里并不能看出「全取消」和「全卸载」的区别。
      final config = _config;
      final visibleCount =
          _candidates.where((s) => _isVisibleIn(config, s)).length;
      if (visibleCount <= 1) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('至少保留一个搜索源')));
        return;
      }
    }
    await _save((config) =>
        config.pageVisibility['$comicSourceSearchSection/${source.key}'] =
            visible);
  }

  /// 「全部显示」：清掉本分区的可见性覆盖，回到「全部勾选」（顺序保留）。
  ///
  /// 不清 `pageOrder`：用户点这个按钮是想把所有源都显示出来，不是想把排好的
  /// 顺序重置掉。
  Future<void> _reset() async {
    if (_saving) return;
    await _save((config) => config.pageVisibility
        .removeWhere((key, _) => key.startsWith('$comicSourceSearchSection/')));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // 本帧只解析一次配置：`fromSettings` 内含 jsonDecode，放在按行的循环里会
    // 变成每帧几十次解析。
    final config = _config;
    final byKey = {for (final source in _candidates) source.key: source};
    final ordered = <ComicSource>[
      for (final key in _orderedKeysOf(config))
        if (byKey[key] case final source?) source,
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('搜索源管理'),
        actions: [
          TextButton(
            onPressed: _saving ? null : _reset,
            child: const Text('全部显示'),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_saving) const LinearProgressIndicator(),
          const ListTile(
            title: Text('显示在搜索目标里的源'),
            subtitle: Text('取消勾选只是不再出现在在线搜索页的「目标」列表里，'
                '位置与顺序都不变；源本身、账号与收藏也不受影响。\n'
                '长按任意条目可拖动调整顺序。'),
          ),
          Expanded(
            child: ReorderableListView.builder(
              // 手柄图标只作视觉提示，不单独接手势：起拖热区是**整个条目**
              // （`ReorderableDelayedDragStartListener` 包整行，长按才起拖）。
              buildDefaultDragHandles: false,
              itemCount: ordered.length,
              onReorder: _reorder,
              // 拖动中的浮层默认会被套一层带阴影的直角 Material，与列表里的
              // 行不同色；这里换成跟随主题的 surface，避免拖起来像换了张卡片。
              proxyDecorator: (child, index, animation) => AnimatedBuilder(
                animation: animation,
                builder: (context, _) => Material(
                  color: scheme.surface,
                  elevation: 2 * animation.value,
                  child: child,
                ),
              ),
              itemBuilder: (context, index) {
                final source = ordered[index];
                final visible = _isVisibleIn(config, source);
                return ReorderableDelayedDragStartListener(
                  // key 放在最外层（`ReorderableListView` 要求 item 有 key）。
                  key: ValueKey('search-source-${source.key}'),
                  index: index,
                  // ⚠️ 用 `enabled` 而不是「有条件地包一层」：保存中会 rebuild，
                  // 如果外层 widget 类型或其 key 在两种形态间切换，列表会认为
                  // item 被换掉、丢掉拖动身份。这里始终是同一个 listener +
                  // 同一个 key，只翻转 enabled。
                  //
                  // 未勾选的源**也能拖**：顺序与勾选是两件独立的事，用户可能想
                  // 先把位置排好再决定勾不勾。
                  enabled: !_saving,
                  child: ListTile(
                    onTap: _saving ? null : () => _toggle(source, !visible),
                    title: Text(source.name),
                    subtitle: source.isListed
                        ? null
                        : const Text('当前被 R18 可见性开关隐藏'),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // 手柄放在勾选框左边（用户指定位置），只是视觉提示：
                        // 起拖热区是整个条目，不单独包手势。
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Icon(
                            Icons.drag_handle,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        Checkbox(
                          value: visible,
                          onChanged: _saving
                              ? null
                              : (value) => _toggle(source, value == true),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 供罗列时复用的名字（测试与将来可能的汇总入口）。
///
/// 现在只用在一个地方 —— 把「本页名」暴露给导航调用点，避免调用点写死字符串。
const String searchSourcesSettingsPageTitle = '搜索源管理';
