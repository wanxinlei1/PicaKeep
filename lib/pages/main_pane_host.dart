/// 主 tab 的内容宿主：让**已访问过**的主 tab 在会话内不被销毁。
///
/// 背景：`MainPage` 原来在切主 tab 时走
/// `pushAndRemoveUntil(..., (route) => false)`，把整条路由栈移除。于是切到
/// 「我」再回「探索」，探索页的 State（`_visited` / `_sourcePanes` / 各 feed 的
/// `ScrollController`）会被整体销毁，回来必须重新拉取。本组件把"切 tab"从
/// **路由替换**改成**同一个宿主内换选中下标**，已挂载的页面既不销毁也不重建。
///
/// 两条与既有实现一致的设计约束（不要当成可选优化改掉）：
///
/// 1. **惰性挂载**：只有**访问过**的 tab 才进树。首次进入某个主 tab 的代价与
///    改动前完全一致；不会在启动时把五个 tab（含 AI / 服务信息）一次性建出来。
/// 2. **隐藏页不参与布局**：复用项目自研的 [ExploreKeepAliveSwitcher]（"挂而不
///    布局"）而不是 `IndexedStack`/`Offstage` —— 后者会让每个隐藏页都走
///    list/tag layout，主 tab 页较多时是实打实的额外开销。
library;

import 'package:flutter/material.dart';

import 'explore/explore_keep_alive_switcher.dart';

/// 主 tab 内容宿主。
///
/// [tabs] 里每项的 [id] 用于认槽位与记忆，[page] 是渲染内容。下标仍然是
/// [index]，但槽位 key 和已访问记录均按 id 而非下标，从而消除开关 AI / 服务信息
/// tab 时 State 漂移到错误位置的问题。
class MainPaneHost extends StatefulWidget {
  const MainPaneHost({
    super.key,
    required this.tabs,
    required this.index,
    required this.onChange,
    this.keepAlive = true,
    this.pageWrapper,
  });

  /// 当前可见的 tab 声明（长度随 AI / 服务信息开关变化）。
  final List<({Object id, Widget page})> tabs;

  /// 当前选中的下标。
  final int index;

  /// 新的选中下标（由导航栏回调驱动）。
  final ValueChanged<int> onChange;

  /// 是否保活（探索页缓存策略档位 `'1'`/`'2'`）。
  ///
  /// **`false` 时必须回到改动前的语义**（这正是三档里"关闭"的定义）：切走即销毁，
  /// 回来重建。实现方式在 [didUpdateWidget] —— 清掉访问记忆，让离开的 tab 真的
  /// 从树上摘掉，而不是只切显示。
  final bool keepAlive;

  /// 给每个 tab 页套一层包装（主会话用来挂 `ExploreRouteScope` 与导航 padding）。
  ///
  /// 之所以放在**内部**（每个 tab 自己一份）而不是整体套一层：包装用的
  /// `ExploreRouteScope` 只暴露 `Listenable`、不重建依赖者，包在里面两个用途都成立，
  /// 而且不会因为导航变化重建整个宿主。
  ///
  /// 第二个参数是**该 tab 的稳定 key**：实现方必须把它用在返回的外层 widget 上。
  /// [ExploreKeepAliveSwitcher] 按子项的 `key` 认槽位；包装层若自造 key（或干脆
  /// 不给 key），每次构建都换来一批新身份，切换时会把页面 State 整个重建 ——
  /// 恰好毁掉本组件存在的理由。
  final Widget Function(Widget page, Key key)? pageWrapper;

  @override
  State<MainPaneHost> createState() => _MainPaneHostState();
}

class _MainPaneHostState extends State<MainPaneHost> {
  /// 已访问过的 tab id（只会增长）。按 id 而非下标记忆，消除开关中间 tab 时
  /// 下标漂移导致旧 State 挂到错误页面的问题。
  final Set<Object> _visited = <Object>{};

  @override
  void initState() {
    super.initState();
    _visited.add(widget.tabs[widget.index].id);
  }

  @override
  void didUpdateWidget(covariant MainPaneHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.keepAlive) {
      // 关档（或刚从保活档切回关闭档）：只保留当前这一页，其余的**真的摘掉**。
      // 不能只是"不显示" —— 那仍然是保活，与用户明确要的"关闭 = 每次切换重新
      // 加载"矛盾。
      _visited
        ..clear()
        ..add(widget.tabs[widget.index].id);
      return;
    }
    _visited.add(widget.tabs[widget.index].id);
  }

  /// tab 声明变化（服务信息/AI 开关被关掉）时丢掉已消失 id 的记忆，否则下次
  /// 开关打开会直接复用一个从未被访问过的 id 对应的 State。
  void _prune() {
    final ids = widget.tabs.map((t) => t.id).toSet();
    _visited.removeWhere((id) => !ids.contains(id));
    _visited.add(widget.tabs[widget.index.clamp(0, widget.tabs.length - 1)].id);
  }

  @override
  Widget build(BuildContext context) {
    _prune();
    final index = widget.index.clamp(0, widget.tabs.length - 1);
    final wrap = widget.pageWrapper;
    return ExploreKeepAliveSwitcher(
      index: index,
      // 主 tab 切换不做位移/淡入动画：这与既有行为一致（原来是整条路由的
      // fade 过渡，页面内容是新建的一次性构建，没有页面内动画）。
      animate: false,
      children: [
        for (var i = 0; i < widget.tabs.length; i++)
          if (_visited.contains(widget.tabs[i].id))
            Builder(
              // ExploreKeepAliveSwitcher 按 child.key 认槽位；必须在 Builder
              // 这层就给 key，否则它用下标兜底，开关中间 tab 时下标漂移，
              // 已访问页面的 State 会被错误地绑定到另一个身份上。
              key: ValueKey('main-pane-${widget.tabs[i].id}'),
              builder: (_) {
                // key 在**包装之前**算好并同时交给包装层，保证槽位身份在多次构建
                // 之间稳定（见 [pageWrapper] 的说明）。
                final tab = widget.tabs[i];
                final paneKey = ValueKey('main-pane-${tab.id}');
                return KeyedSubtree(
                  key: paneKey,
                  child: wrap == null ? tab.page : wrap(tab.page, paneKey),
                );
              },
            )
          else
            const SizedBox.shrink(),
      ],
    );
  }
}
