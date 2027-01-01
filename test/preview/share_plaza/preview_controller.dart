/// 预览辅助状态（不属于产品业务数据）。
///
/// 只有长按广场标题打开的「预览控制」面板能修改这里的值；页面其余部分只读。
/// 关闭 R18 后，[requestedShelves] 只剩全年龄，广场页也不会构建任何 R18
/// 子页面 / 请求任何 R18 数据，用来演示「R18 关闭时无 R18 档」的状态。
library;

import 'package:flutter/material.dart';

import 'moderation_store.dart';
import 'like_store.dart';
import 'local_library_store.dart';
import 'models.dart';
import 'notification_store.dart';

/// 预览可切换的页面状态：有内容 / 加载中 / 空 / 离线缓存 / 错误。
enum PlazaFeedStatus {
  content('有内容'),
  loading('加载中'),
  empty('空'),
  offline('离线缓存'),
  error('错误');

  const PlazaFeedStatus(this.label);

  final String label;
}

class PreviewController extends ChangeNotifier {
  bool _r18Enabled = true;
  ShareShelf _shelf = ShareShelf.allAges;
  PlazaFeedStatus _feedStatus = PlazaFeedStatus.content;
  bool _dark = false;
  int _resetEpoch = 0;
  int _workTagRows = 2;

  bool get r18Enabled => _r18Enabled;
  ShareShelf get shelf => _shelf;
  PlazaFeedStatus get feedStatus => _feedStatus;
  bool get dark => _dark;

  /// 作品标签区显示行数（广场设置「卡片显示」；默认 2，可选 2 / 3 / 0=不限）。
  int get workTagRows => _workTagRows;
  ThemeMode get themeMode => _dark ? ThemeMode.dark : ThemeMode.light;

  /// 每次「重置演示数据」自增；广场页监听它来清空展开/收藏/滚动。
  int get resetEpoch => _resetEpoch;

  /// 当前真正会被请求 / 构建的档位：R18 关闭时只有全年龄。
  List<ShareShelf> get requestedShelves => _r18Enabled
      ? const <ShareShelf>[ShareShelf.allAges, ShareShelf.r18]
      : const <ShareShelf>[ShareShelf.allAges];

  void setShelf(ShareShelf shelf) {
    if (shelf == _shelf) return;
    if (shelf == ShareShelf.r18 && !_r18Enabled) return;
    _shelf = shelf;
    notifyListeners();
  }

  /// 关闭时立即退出 R18 档（同一帧切回全年龄，不会闪一帧 R18 内容）。
  void setR18Enabled(bool enabled) {
    if (enabled == _r18Enabled) return;
    _r18Enabled = enabled;
    if (!enabled) _shelf = ShareShelf.allAges;
    notifyListeners();
  }

  void setFeedStatus(PlazaFeedStatus status) {
    if (status == _feedStatus) return;
    _feedStatus = status;
    notifyListeners();
  }

  void setDark(bool dark) {
    if (dark == _dark) return;
    _dark = dark;
    notifyListeners();
  }

  /// 设置作品标签行数；只接受 2 / 3 / 0（0 = 不限），其它值忽略。
  void setWorkTagRows(int rows) {
    if (rows != 2 && rows != 3 && rows != 0) return;
    if (rows == _workTagRows) return;
    _workTagRows = rows;
    notifyListeners();
  }

  /// 重置演示数据：回到全年龄 + 有内容，清空展开 / 收藏 / 滚动位置。
  ///
  /// R18 开关与主题属于预览设置，保持原样。
  void resetDemoData() {
    ModerationStore.instance.reset();
    PlazaNotificationStore.instance.reset();
    PlazaLikeStore.instance.reset();
    PlazaLocalLibraryStore.instance.reset();
    _feedStatus = PlazaFeedStatus.content;
    _shelf = ShareShelf.allAges;
    _resetEpoch++;
    notifyListeners();
  }
}

/// 把 [PreviewController] 提供给路由树里的所有页面。
///
/// 挂在 `MaterialApp.builder`（Navigator 之外），因此 push 出来的详情页、底部
/// 浮层都能通过 `PreviewScope.of(context)` 读到；依赖者会随 [notifyListeners]
/// 自动重建。
class PreviewScope extends InheritedNotifier<PreviewController> {
  const PreviewScope({
    super.key,
    required PreviewController controller,
    required super.child,
  }) : super(notifier: controller);

  static PreviewController of(BuildContext context) {
    final PreviewScope? scope =
        context.dependOnInheritedWidgetOfExactType<PreviewScope>();
    assert(scope != null, 'PreviewScope 必须挂在 MaterialApp.builder 中');
    return scope!.notifier!;
  }

  static PreviewController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PreviewScope>()?.notifier;
}
