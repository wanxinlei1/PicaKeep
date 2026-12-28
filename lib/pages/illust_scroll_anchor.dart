import 'package:flutter/widgets.dart';

/// Keeps the same visible artwork at the same screen Y after idle size updates.
/// Uses actual rendered bounds, never a fixed-height approximation of masonry.
///
/// ## 控制器归属（067）
///
/// 原来本类**自建并独占** `ScrollController`，只有 `local_library_page` 使用。
/// 搜索页改成瀑布流后也要用真实边界锚，但它已经有一个 `_scrollController`
/// （滚动监听、触底续页、`_handleFabVisibility` 全都挂在上面）。再自建一个
/// 不会滚动的 controller 等于锚点永远失效。
///
/// 所以这里加**可选注入**：不传时行为与改动前完全一致（自建并负责释放）；
/// 传了就只借用，`dispose()` 不释放别人的 controller。
class IllustScrollAnchor {
  IllustScrollAnchor({ScrollController? controller})
      : _ownsController = controller == null,
        controller = controller ?? ScrollController();

  final bool _ownsController;
  final ScrollController controller;
  final _keys = <String, GlobalKey>{};
  GlobalKey keyFor(String id) => _keys.putIfAbsent(id, GlobalKey.new);

  ({String id, double y, double offset})? capture(
      Iterable<String> ids, double viewportTop, double viewportBottom) {
    if (!controller.hasClients || controller.offset <= 0) return null;
    for (final id in ids) {
      final render = _keys[id]?.currentContext?.findRenderObject();
      if (render is! RenderBox || !render.attached || !render.hasSize) continue;
      final y = render.localToGlobal(Offset.zero).dy;
      if (y + render.size.height > viewportTop && y < viewportBottom) {
        return (id: id, y: y, offset: controller.offset);
      }
    }
    return null;
  }

  void restore(({String id, double y, double offset})? anchor,
      {required bool Function() isCurrent}) {
    if (anchor == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!isCurrent() ||
          !controller.hasClients ||
          (controller.offset - anchor.offset).abs() > 0.5) {
        return;
      }
      final render = _keys[anchor.id]?.currentContext?.findRenderObject();
      if (render is! RenderBox || !render.attached || !render.hasSize) return;
      final delta = render.localToGlobal(Offset.zero).dy - anchor.y;
      if (delta.abs() < 0.5) return;
      final position = controller.position;
      controller.jumpTo((controller.offset + delta)
          .clamp(position.minScrollExtent, position.maxScrollExtent));
    });
  }

  /// 只保留仍存在的 id。
  ///
  /// `_keys` 是 `putIfAbsent`，只增不删；连续模式翻十来页后头部会攒下上百个
  /// `GlobalKey`。单次搜索会话内这个量级可接受，但条目集合每变一次顺手清一次
  /// 是零成本的，避免长会话无界增长。
  void retain(Iterable<String> ids) {
    final keep = ids.toSet();
    _keys.removeWhere((id, _) => !keep.contains(id));
  }

  void dispose() {
    if (_ownsController) controller.dispose();
    _keys.clear();
  }
}
