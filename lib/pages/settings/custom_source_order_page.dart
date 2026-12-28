// 「排序自定源」页（108 计划，2026-12-11）。
//
// ## 为什么单独成页
//
// 两处入口（设置 → 漫画源页的「自定源（N）」标题右侧、账号管理页同一位置）都要
// 能排同一份顺序。把排序 UI 做成独立页，两页只负责打开它，就不会出现「漫画源页
// 拖了、账号页还是旧顺序」这种双实现漂移；顺序本身存在 settings 232 槽
// （`foundation/custom_source_order.dart`），**全仓只有一份**，不是两页各存一份。
//
// ## 交互与稳健性
//
// * 拖动**立即保存**（松手就写盘）：不需要额外的「保存」按钮，也不会出现用户拖完
//   直接返回、顺序却没落盘的情况；写盘失败时列表回滚到磁盘里的顺序并提示；
// * 保存成功立刻调 `ComicSource.applyCustomSourceOrderToRegistrations()` 让全局
//   注册表（搜索源列表 / 探索 tab / 收藏源选择）同步，再自增
//   `ComicSource.availabilityChanges` 让其它正监听源集合的页面重建；
// * 只列 **JS 自定源**（`custom_js_*`）：内置源顺序是产品硬约束、声明式源是另一条
//   链路，都不归这个入口管；
// * 拖动把手用 `ReorderableDragStartListener`（按在把手上立刻拖，不必长按）：
//   移动端整行长按会与列表滚动打架，把拖动**限定在把手**上最稳。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/custom_source_order.dart';

/// 自定源排序页。
///
/// 没有构造参数：数据源是全局注册表 + settings 槽位，两处入口打开的是同一个页面、
/// 同一份顺序。
class CustomSourceOrderPage extends StatefulWidget {
  const CustomSourceOrderPage({super.key});

  @override
  State<CustomSourceOrderPage> createState() => _CustomSourceOrderPageState();
}

class _CustomSourceOrderPageState extends State<CustomSourceOrderPage> {
  /// 当前展示顺序（已按保存的顺序排好）。
  late List<ComicSource> _sources;

  /// 正在写盘：期间禁用拖动把手，避免两次拖动对应的写盘交错。
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _sources = _effectiveSources();
  }

  /// 取「当前应显示的顺序」：已注册的 JS 自定源过一遍 [CustomSourceOrder.apply]。
  ///
  /// 即使全局注册表还没重排（例如刚装完源、或本页被直接打开），这里也保证显示
  /// 的是用户保存的顺序——本页与两个来源页看的是同一份数据。
  List<ComicSource> _effectiveSources() {
    final custom = ComicSource.sources
        .where((source) => jsKeyOfSourceKey(source.key) != null)
        .toList(growable: false);
    return CustomSourceOrder.apply(
      custom,
      (source) => jsKeyOfSourceKey(source.key),
    );
  }

  /// 当前展示顺序对应的 jsKey 列表（保存时写这份）。
  List<String> get _jsKeys => <String>[
        for (final source in _sources) jsKeyOfSourceKey(source.key)!,
      ];

  /// 拖动松手：先更新界面，紧接着写盘。
  ///
  /// `oldIndex` / `newIndex` 是 `ReorderableListView` 的原始下标语义（向下拖时
  /// `newIndex` 比最终位置大 1），必须先做 `newIndex > oldIndex` 的减一修正。
  Future<void> _handleReorder(int oldIndex, int newIndex) async {
    if (_saving) return;
    if (!orderIsSafe(oldIndex, newIndex, _sources.length)) return;
    if (newIndex > oldIndex) newIndex--;
    final next = List<ComicSource>.of(_sources);
    final moving = next.removeAt(oldIndex);
    next.insert(newIndex, moving);
    setState(() => _sources = next);
    await _saveCurrentOrder();
  }

  /// 把当前展示顺序写进 settings 槽位，并让全局注册表同步。
  Future<void> _saveCurrentOrder() async {
    final keys = _jsKeys;
    setState(() {
      _saving = true;
    });
    try {
      await CustomSourceOrder.save(keys);
      // 全局注册表按新顺序原地重排：搜索源列表 / 探索 tab / 收藏源选择一起变。
      ComicSource.applyCustomSourceOrderToRegistrations();
      // 通知「正在监听源集合」的页面重建（顺序变化也是集合内容变化的一种）。
      ComicSource.availabilityChanges.value++;
    } catch (error) {
      // 写盘失败：把列表回滚到磁盘里的顺序，别让用户以为已经生效。
      if (!mounted) return;
      setState(() {
        _sources = _effectiveSources();
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('保存排序失败：$error')));
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final sources = _sources;
    return Scaffold(
      appBar: AppBar(title: const Text('排序自定源')),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_saving) const LinearProgressIndicator(minHeight: 2),
          if (sources.isEmpty)
            const Expanded(
              child: Center(child: Text('还没有自定源，先安装一个再来排序')),
            )
          else
            Expanded(
              child: ReorderableListView.builder(
                buildDefaultDragHandles: false,
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: sources.length,
                onReorder: (oldIndex, newIndex) {
                  // 回调是同步签名：写盘在后台进行，页面自身以 `_saving` 拦截
                  // 并发拖动。失败由 `_saveCurrentOrder` 内部回滚 + 提示。
                  unawaited(_handleReorder(oldIndex, newIndex));
                },
                proxyDecorator: (child, index, animation) => Material(
                  elevation: 6,
                  color: colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(8),
                  child: child,
                ),
                itemBuilder: (context, index) {
                  final source = sources[index];
                  final jsKey = jsKeyOfSourceKey(source.key)!;
                  final record = JsSources.index[jsKey];
                  return ListTile(
                    key: ValueKey<String>('custom-source-order-$jsKey'),
                    // 拖动把手放行首（与用户配图的 ☰ 形态一致）：只有按在把手上
                    // 才进入拖动，列表其它区域仍可正常滚动。
                    leading: ReorderableDragStartListener(
                      index: index,
                      enabled: !_saving,
                      child: Icon(
                        Icons.drag_handle,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                    title: Text(
                      source.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    // 版本徽章与源入口行同源（安装索引里的源版本）；索引尚未
                    // 装载时不给徽章，不显示 `0.0.0` 这类假版本。
                    trailing: record == null
                        ? null
                        : Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: colorScheme.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              record.version,
                              style: TextStyle(
                                fontSize: 11,
                                color: colorScheme.onSurface,
                              ),
                            ),
                          ),
                  );
                },
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Text(
              '拖动左侧把手调整顺序；漫画源页与账号管理页共用这一份顺序。',
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 拖动下标是否落在合法范围内（防御 `ReorderableListView` 的异常回调）。
///
/// 抽成公开纯函数是为了能在单测里直接钉住边界：`newIndex` 允许等于长度
/// （向下拖到最后一位时框架就是这么传的），`oldIndex` 必须 < 长度。
bool orderIsSafe(int oldIndex, int newIndex, int length) {
  if (length < 0) return false;
  if (oldIndex < 0 || oldIndex >= length) return false;
  return newIndex >= 0 && newIndex <= length;
}
