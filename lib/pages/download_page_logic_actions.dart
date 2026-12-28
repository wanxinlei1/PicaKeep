part of 'download_page.dart';

extension DownloadPageLogicActions on DownloadPageLogic {
  /// "正在删除"浮层的可见性。
  ///
  /// 判据是"删除中**且**还有进度区间"，不是单纯的 `_isDeletingItems`：
  /// `finally` 里在 `await reload()` **之前**先把进度区间清零，浮层因此立刻
  /// 收起；而 `_isDeletingItems` 一直保持到 reload 结束，继续承担入口禁用与
  /// "别另起一轮刷新"（见 [isDeleteBusy]）。
  ///
  /// 为什么用进度区间而不是提前清 `_isDeletingItems`：后者同时是 `refresh()`、
  /// `_refreshFromNotifier()`、`forceRemoteRefresh()` 的闸门，在重扫期间
  /// （列表快照未稳定）放开会让两份 reload 互相覆盖结果。
  bool get isDeleteOperationRunning =>
      _isDeletingItems && _deleteProgressTotal > 0;

  /// 是否禁止发起新一轮删除：删除中**或**删除后的重扫中。
  ///
  /// 与 [isDeleteOperationRunning] 的差别正是"重扫中"这段：浮层已收起，但
  /// 列表快照未稳定，再删会让两轮 `reload` 互相覆盖，所以仍然拒绝。
  ///
  /// `_isDeletingItems` 的生命周期本来就覆盖到 reload 结束，因此它自身就是
  /// 那个"或"关系的结果，不必再引入独立标志。
  bool get isDeleteBusy => _isDeletingItems;

  int get deleteProgressCurrent => _deleteProgressCurrent;

  int get deleteProgressTotal => _deleteProgressTotal;

  String get deleteProgressActionLabel {
    if (_deleteProgressActionLabel.isNotEmpty) {
      return _deleteProgressActionLabel;
    }
    return TrashManager.instance.useTrashByDefault ? '正在放进回收站' : '正在删除';
  }

  String get deleteProgressHint => '请不要退出，强制退出可能导致操作异常';

  bool canDeleteItem(DownloadedItem item) {
    if (item is RemoteLibraryRootItem) {
      return false;
    }
    if (item is RemoteLibraryComicItem) {
      return true;
    }
    if (item is LocalLibraryComicItem) {
      return (item.fileSystemPath?.trim().isNotEmpty ?? false);
    }
    return item.canDelete && !_usesManagedDownloadSources;
  }

  String _deleteErrorText(String error) {
    return deleteFailureMessage(error).tl;
  }

  String _deleteErrorTextFromException(Object error) {
    final message = error.toString();
    if (message.contains(deleteFailurePermissionDenied) ||
        message.toLowerCase().contains('permission denied')) {
      return _deleteErrorText(deleteFailurePermissionDenied);
    }
    return message;
  }

  Future<String?> deleteItems(Iterable<DownloadedItem> items) async {
    if (_isDeletingItems) {
      return null;
    }
    final targets = items.where(canDeleteItem).toList(growable: false);
    if (targets.isEmpty) {
      return null;
    }
    _isDeletingItems = true;
    _deleteProgressCurrent = 0;
    _deleteProgressTotal = targets.length;
    _deleteProgressActionLabel =
        TrashManager.instance.useTrashByDefault ? '正在放进回收站' : '正在删除';
    App.beginNavigationLock();
    App.temporaryDisablePopGesture = true;
    update();
    String? errorText;
    try {
      for (int i = 0; i < targets.length; i++) {
        _deleteProgressCurrent = i + 1;
        update();
        final item = targets[i];
        final result = await TrashManager.instance.deleteItem(item);
        if (!result.ok) {
          errorText = _deleteErrorText(result.error ?? 'delete_failed');
          break;
        }
      }
    } catch (e) {
      errorText = _deleteErrorTextFromException(e);
    } finally {
      // 顺序是语义的一部分，不能调换：
      // 1. 先清进度区间 ⇒ `isDeleteOperationRunning` 立刻变 false，"正在删除"
      //    浮层在重扫**开始前**收起；
      // 2. `_isDeletingItems` **保持 true** 直到 reload 结束 ⇒ 入口仍禁用
      //    （`isDeleteBusy`），`refresh()`/`_refreshFromNotifier()` 也不会
      //    另起一轮刷新；
      // 3. 最后才 `await reload()`。
      //
      // 旧写法把清标志放在 reload 之后，浮层一直盖到全量重载跑完，用户看到
      // 进度停在最后一格不动（07 §2.12）。
      _deleteProgressCurrent = 0;
      _deleteProgressTotal = 0;
      _deleteProgressActionLabel = '';
      update();
      try {
        await reload();
      } catch (e) {
        print('[PicaKeep] DownloadPage reload after delete failed: $e');
      }
      _isDeletingItems = false;
      App.temporaryDisablePopGesture = false;
      App.endNavigationLock();
      // 删除结束（成功 / 部分失败 / 全部失败）**直接退出多选**（2026-11-29 用户
      // 实机反馈：「比起删除操作后仍在多选状态，更想直接退出多选界面」）。
      //
      // 为什么放在 reload 之后而不是之前：`reload()` 会重建列表，选中下标按位置
      // 存（`selected` 是 `List<bool>`），先退多选再 reload 会让重建期间的
      // `selectedNum` 与列表长度短暂不一致；放在最后等于「列表已是新数据，再收
      // 起多选」，一步到位。
      //
      // 失败时也退：多选残留指向的条目可能已经被部分删除，留在多选态只会显示
      // 「已选 N 项」而点进去是空/错位的条目，比退出更难理解。错误文案由调用方
      // 通过返回值提示，不依赖列表仍处于多选态。
      //
      // `exitSelection()` 内部已 `update()`，这里不再重复。
      exitSelection();
    }
    return errorText;
  }

  Future<int> rescanDisk() async {
    if (_view == _DownloadedLibraryView.remote) {
      await reload();
      return 0;
    }
    // 43 号：与 `_loadLocalComics` 同口径 —— 列表恒走新本地库，
    // 那"重新扫描"也必须走同一条；否则扫描与列表会用两套数据源，
    // 出现"扫出来的和看到的不一致"。
    final localLibraryManager = LocalLibraryManager();
    final count = await (() async {
      if (await localLibraryManager
          .shouldUsePrivilegedManagedDownloadHandling()) {
        await localLibraryManager.refresh();
        return (await localLibraryManager.getManagedDownloads()).length;
      }
      return localLibraryManager.rescan();
    })();
    await reload();
    return count;
  }

  void resetSelected(int length) {
    selected = List.generate(length, (index) => false);
    selectedNum = 0;
  }
}
