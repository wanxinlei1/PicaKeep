part of 'download_page.dart';

/// 只把本机下载结果交给定位会话。聚合档也可能混有远程漫画或目录。
bool _isLocalDownloadTarget(DownloadedItem item) =>
    item is! RemoteLibraryRootItem &&
    item is! RemoteLibraryComicItem &&
    item.id.isNotEmpty;

extension _DownloadSearchLocation on _DownloadPageState {
  /// 按当前结果顺序收集，不能按勾选顺序或过滤前的索引生成定位请求。
  List<String> _selectedDownloadIds(DownloadPageLogic logic) {
    if (!logic.searchMode ||
        logic.keyword.trim().isEmpty ||
        !logic.selecting ||
        logic.selectedNum == 0 ||
        logic._isRemoteRootPage ||
        logic._view == _DownloadedLibraryView.remote) {
      return const [];
    }
    return [
      for (var i = 0; i < logic.comics.length && i < logic.selected.length; i++)
        if (logic.selected[i] && _isLocalDownloadTarget(logic.comics[i]))
          logic.comics[i].id,
    ];
  }

  /// 等刷新后的列表真正排版完，再消费这一次请求。封面刷新、弹窗返回等
  /// 都会重建 StateBuilder，不能因此又跳回同一个条目。
  void _scheduleLocation(DownloadPageLogic logic) {
    final session = widget.location;
    if (session == null ||
        !session.busy ||
        session.length == 0 ||
        session.serial == _handledLocationSerial ||
        logic.loading ||
        logic.searchMode ||
        logic.selecting) {
      return;
    }
    final serial = session.serial;
    final id = session.current.downloadId;
    if (id == null) return;
    _handledLocationSerial = serial;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_revealDownload(logic, session, serial, id));
    });
  }

  Future<void> _revealDownload(
    DownloadPageLogic logic,
    SearchLocationSession session,
    int serial,
    String id,
  ) async {
    bool current() =>
        mounted &&
        identical(_logic, logic) &&
        identical(widget.location, session) &&
        session.serial == serial &&
        session.busy;

    if (!current()) return;
    _locationFlashDelay.cancel();
    _locationHighlights.clear();
    if (logic.searchMode || logic.selecting) {
      session.complete(serial);
      return;
    }
    final index = logic.comics.indexWhere(
      (item) => item.id == id && _isLocalDownloadTarget(item),
    );
    if (index < 0) {
      session.complete(serial, missing: true);
      return;
    }

    // 用真实 SliverGrid 的布局。切横屏、改缩放或改简略档后，列数、行高
    // 和前置的固定顶栏高度都来自同一帧，不从屏幕宽度或筛选前下标估算。
    final grid = _locationGridKey.currentContext?.findRenderObject();
    double? offset;
    if (grid is RenderSliverGrid && grid.geometry != null) {
      final constraints = grid.constraints;
      final layout = grid.gridDelegate.getLayout(constraints);
      offset = constraints.precedingScrollExtent +
          layout.getGeometryForChildIndex(index).scrollOffset;
    }
    final route = ModalRoute.of(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final reached = await revealLazyItem(
      controller: _locationScroll,
      index: index,
      itemCount: logic.comics.length,
      targetKey: id,
      exactOffset: offset,
      duration:
          reducedMotion ? Duration.zero : const Duration(milliseconds: 220),
      isVisible: () => current() && _locationKeys.isBuilt(id),
      contextOf: () => current() ? _locationKeys.contextFor(id) : null,
    );
    if (!current()) return;
    if (logic.searchMode || logic.selecting || route?.isCurrent == false) {
      session.complete(serial);
      return;
    }
    final found = reached && _locationKeys.isBuilt(id);
    if (found && !reducedMotion) {
      final waited = await _locationFlashDelay.wait();
      if (!mounted || !current()) return;
      if (waited &&
          !logic.searchMode &&
          !logic.selecting &&
          (route?.isCurrent ?? true) &&
          !MediaQuery.disableAnimationsOf(context) &&
          _locationKeys.isBuilt(id)) {
        _locationHighlights.flash(id);
      }
    }
    // 只有条目确实不在列表中（index < 0）才视为失效移除；手势打断滚动只结束 busy。
    session.complete(serial, missing: false);
  }
}
