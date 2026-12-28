import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/foundation/def.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';

/// 预览网格在「给定可用宽度」下的几何：列数、格宽/格高、一页格子数与网格高度。
///
/// 宽屏列数按 `ceil(可用宽 / maxCrossAxisExtent)` 计算；手机宽度
/// （`< changePoint(600)`）封顶 [BoundedComicPreview.phoneColumns] = 3 列，
/// 保证 411/432dp 这类贴边后超过 390dp 的屏幕仍保持 3 列。网格用
/// [SliverGridDelegateWithFixedCrossAxisCount] 直接取 [columns]，避免布局与
/// 网格各算一次导致列数不一致。现状：[BoundedComicPreview.pageRows] = 3，
/// 整块高度随行数自适应。
///
/// 纯计算、无副作用：[of] 的入参就是组件自身可用宽度（[LayoutBuilder] 的
/// `constraints.maxWidth`），因此也能被单测直接断言。
class ComicPreviewLayout {
  ComicPreviewLayout._({
    required this.columns,
    required this.cellWidth,
    required this.cellHeight,
  });

  /// 按组件可用宽度算布局；宽度非法（0 / 负 / 无界）时退化为 1 列 0 尺寸。
  ///
  /// 退化分支不是给正常界面用的：它保证 [of] 永不抛异常，也不会把 Infinity/NaN
  /// 交给 `ceil()`（那会抛 `UnsupportedError`）。调用方看到 [isEmpty] 就不渲染网格。
  factory ComicPreviewLayout.of(double availableWidth) {
    final width =
        availableWidth.isFinite && availableWidth > 0 ? availableWidth : 0.0;
    final usable =
        math.max(0.0, width - BoundedComicPreview.gridPadding.horizontal);
    var columns = math.max(
        1, (usable / BoundedComicPreview.maxCrossAxisExtent).ceil());
    // 手机宽度下固定最多 3 列：贴边后 411/432dp 的屏幕按 maxCrossAxisExtent=130
    // 会被算成 4 列，用户要的是与 venera 一致的 3 列。宽屏仍按宽度自然多列。
    if (width < changePoint) {
      columns = math.min(columns, BoundedComicPreview.phoneColumns);
    }
    final cellWidth = usable / columns;
    return ComicPreviewLayout._(
      columns: columns,
      cellWidth: cellWidth,
      cellHeight: cellWidth / BoundedComicPreview.childAspectRatio,
    );
  }

  /// 网格列数：随可用宽度变化，不写死。
  final int columns;

  /// 单元格宽（含单元格自身的内边距：手机上 4dp、宽屏 8dp）。
  final double cellWidth;

  /// 单元格高：由 [BoundedComicPreview.childAspectRatio] 决定（含图下页码行）。
  final double cellHeight;

  /// 一页（= 一屏）的单元数：列数 × [BoundedComicPreview.pageRows]。
  int get pageSize => columns * BoundedComicPreview.pageRows;

  /// 一屏网格的高度：刚好 [BoundedComicPreview.pageRows] 行。
  double get gridHeight => cellHeight * BoundedComicPreview.pageRows;

  /// 算不出可用格子（宽度还没定 / 为 0）：调用方直接不渲染，避免给网格
  /// delegate 传 0 轴范围那类无效约束。
  bool get isEmpty => cellWidth <= 0 || cellHeight <= 0;

  @override
  String toString() => 'ComicPreviewLayout(columns: $columns, '
      'cell: ${cellWidth.toStringAsFixed(1)}x${cellHeight.toStringAsFixed(1)}, '
      'pageSize: $pageSize, gridHeight: ${gridHeight.toStringAsFixed(1)})';
}

/// 详情页「预览」区：venera `thumbnails.dart` 同款网格，**手动左右翻页**。
///
/// ## 形态
///
/// 横向 [PageView]：**一页 = 一屏的网格**，左右滑动翻页，底部另有
/// 「上一页 / 下一页」按钮（滑动之外的第二条路径，也方便精确操作与读屏）。
/// 网格几何是 venera 的：手机固定在 [phoneColumns]（3）列、宽屏按
/// [maxCrossAxisExtent]（130）自然增列；比例 [childAspectRatio]（含图下页码行），
/// 圆角 8 + `colorScheme.outline` 描边；缩略图按 [previewImageFit]（contain）
/// 居中放进去、不裁切不变形，图下是**默认正文样式**的页码数字；区块标题「预览」
/// 是 venera `ListTile(title: Text("Preview".tl))` 的中文文案，左对齐。
/// 单元内边距照 venera：可用宽 < [changePoint] 时 4dp，否则 8dp。
///
/// ## 一页的格子数 = 当前布局真正放得下的格子数
///
/// [ComicPreviewLayout] 按可用宽度算列数（手机封顶 3 列、宽屏按 130 上限自然增列），
/// 行数固定 [pageRows]（3），于是 `pageSize = 列数 × 3`：手机为 3 × 3 = **9 个**；
/// 更宽屏幕自然变成更多列（不写死列数）。网格用定列数 delegate 直接取布局结果，
/// 高度恰好 3 行且 [NeverScrollableScrollPhysics]——一页刚好填满、页内不滚动。
/// 旋转/分屏改变列数时一页格子数随之变，当前页会夹紧到新的最后一页，不会停在
/// 空白页上。
///
/// 为什么是 box 形态（而不是 sliver）：`PageView` 有确定高度、自己管横向滚动，
/// 塞进详情页基类的 box 插槽（`base_online_comic_page.dart` 的
/// `afterDescription`）是合法的；反过来把 `RenderSliver` 塞进 box，或把 box 塞进
/// `CustomScrollView.slivers`，都会直接抛断言。所以本组件只有一种形态。
///
/// ## 分页与预取
///
/// - **两个「一批」不是一回事**：一页的格子数（[ComicPreviewLayout.pageSize]）由
///   布局决定、随宽度变化；每次向源取多少条由源/游标决定——[loadDocumentWithAbort]
///   返回什么就是什么，不要拿 `pageSize` 去改请求批次；
/// - 数据按批追加：[loadDocumentWithAbort] 每次返回 [ComicPreviewDocument.next]
///   为 null 即到底；
/// - **停在最后一页**时自动预取下一批（对应 venera 构建到最后一个单元时
///   `loadNext()`）；预取失败显示错误 + 重试，不无限转圈；
/// - 预取请求在组件销毁时通过 [StreamImageAbortSignal] 取消。
///
/// ## 保留的防护
///
/// - **完全没有任何预览时整块不渲染**（返回 `SizedBox.shrink()`，连标题也不画）：
///   判据是同步的——条目为空、不可能再取到数据（没有 `loadDocumentWithAbort`
///   或 `next == null`）、且没有错误。所以「首批为空但 `next != null`」照常渲染
///   以便触发预取（不闪一下再出现），有错误照常渲染错误 + 重试；
/// - [scope] 与 [currentScope] 不一致（来源/账号变了）时只显示提示，不画网格；
/// - 缩略图解码尺寸上限 [maximumDecodedPixels]；
/// - 裁切证据不足（比例离谱、背景尺寸比例不一致、矩形越界）→「预览裁切不可用」，
///   绝不把共享雪碧图整张画成一页；
/// - 每张图有兜底超时与「重试预览」。
class BoundedComicPreview extends StatefulWidget {
  const BoundedComicPreview(
      {super.key,
      required this.document,
      required this.scope,
      required this.currentScope,
      required this.onRead,
      required this.headers,
      this.loadThumbnail,
      this.loadDocumentWithAbort});

  final ComicPreviewDocument document;
  final String scope;
  final String Function() currentScope;
  final Future<void> Function(int pageNumber) onRead;
  final Map<String, String> Function(Uri thumbnail) headers;
  final Future<StreamImageLoadResult> Function(Uri, StreamImageAbortSignal)?
      loadThumbnail;

  /// 取下一批预览条目。返回 [ComicPreviewDocument.next] 为 null 即到底。
  ///
  /// 回调是**空的**（无状态）：累计偏移之类「跨批不能丢」的数据必须由回调自己
  /// 带在 `next` 里，或用别的稳定持有者保存——父级每次重建都会重新构造本组件，
  /// 局部变量不会保留。
  final Future<ComicPreviewDocument> Function(
      Uri next, StreamImageAbortSignal abort)? loadDocumentWithAbort;

  /// 宽屏列数计算用的单元最大宽（手机另有 3 列封顶，见 [phoneColumns]）。
  ///
  /// 手机竖屏详情页贴边可用宽约 390–432dp 时仍由 [phoneColumns] 固定 3 列；
  /// 达到 [changePoint] 的窗口按 `ceil(可用宽 / 130)` 自然变成更多列。
  static const maxCrossAxisExtent = 130.0;

  /// 手机宽度（`< changePoint`）下预览网格的固定列数。
  ///
  /// 贴边后曾出现 411/432dp 手机按 130 算出 4 列，与 venera 的 3 列不一致。
  static const phoneColumns = 3;

  /// 单元宽高比（含图下页码行，与 venera 一致）。
  static const childAspectRatio = 0.68;

  /// 一页固定行数：手机一屏 3 行（3 列 × 3 行 = 9 个）；更宽屏幕只增列、不增行。
  static const pageRows = 3;

  /// 缩略图在格子里的填充方式：**contain**（与 venera `thumbnails.dart` 一致）。
  ///
  /// 用户拿 venera 截图要求「就像它这样显示」；截图里看起来「铺满」是因为那些
  /// 缩略图本身的宽高比就接近格子比例（手机 3 列时图区约 116x151，常见缩略图
  /// 约 200x280），contain 几乎不留白。按源码用 contain：**不裁切、不变形**。
  static const previewImageFit = BoxFit.contain;

  /// 图（或裁切块）在格子里的绘制几何：contain 语义下的 `source` 就是原图 /
  /// 原裁切块（contain 不裁切内容），`destination` 是居中放进格子的矩形
  /// （可能比格子小，两侧或上下留白）。两个矩形比例一致 → 不变形、不裁切。
  ///
  /// 抽成静态纯函数是为了让单测直接断言几何：[_PreviewPainter] 是私有类，
  /// 测试拿不到它的实现细节。[source] 为空或 [destination] 为空时返回空矩形，
  /// 由调用方跳过绘制。
  static ({Rect source, Rect destination}) previewImageGeometry(
      Rect source, Size destination) {
    if (source.isEmpty || destination.isEmpty) {
      return (source: Rect.zero, destination: Rect.zero);
    }
    final fitted = applyBoxFit(previewImageFit, source.size, destination);
    return (
      source: Alignment.center.inscribe(fitted.source, source),
      destination: Alignment.center.inscribe(
          fitted.destination, Offset.zero & destination),
    );
  }

  /// 网格左右内边距：0，预览区由详情页基类贴满屏幕（venera 同款）；两侧只留
  /// 单元自身的内边距（手机 4dp / 宽屏 8dp，见 [_PreviewTile]）。
  static const gridPadding = EdgeInsets.zero;

  /// 翻页条进入「纯文字按钮」形态的可用宽阈值（见 [_BoundedComicPreviewState._pager]）。
  ///
  /// 「箭头图标 + 文案」两枚按钮在 320dp 屏（翻页条可用宽约 304dp）会差 0.2dp
  /// 放不下并触发 RenderFlex 溢出；这里留一点余量取 340。宽度够时仍是带图标形态。
  static const compactPagerWidth = 340.0;

  /// 缩略图解码后的像素上限：防共享雪碧图/异常大图 OOM。
  static const maximumDecodedPixels = 16 * 1024 * 1024;

  /// 底部按钮文案（翻的是**批**，不是单页网格里的单元）。
  static const previousPageLabel = '上一页';
  static const nextPageLabel = '下一页';

  @override
  State<BoundedComicPreview> createState() => _BoundedComicPreviewState();
}

class _BoundedComicPreviewState extends State<BoundedComicPreview> {
  late final List<ComicPreviewEntry> _entries = [...widget.document.entries];
  late Uri? _next = widget.document.next;
  late String? _error = widget.document.error;

  late final PageController _controller = PageController();

  /// 当前第几页（0-based）。`_controller.page` 在回弹时可能越界，统一用
  /// [_pageCountOf] 夹在 `[0, 页数)` 内使用。一页格子数由布局决定，所以页数也随
  /// 布局变化（旋转/分屏），见 [_clampPageAfterLayout]。
  int _page = 0;

  /// 分页请求在途（含失败后等待重试，避免反复重发）。
  bool _busy = false;
  StreamImageAbortSignal? _documentAbort;

  @override
  void dispose() {
    _documentAbort?.abort();
    _controller.dispose();
    super.dispose();
  }

  bool get _current => mounted && widget.scope == widget.currentScope();

  /// 总页数：至少 1 页（空文档也要有一屏放「暂无」）。
  ///
  /// 一页格子数来自 [layout]（而不是常量），所以同一批条目在不同宽度下的页数
  /// 不同——这是「一页 = 一屏」的必然结果。
  int _pageCountOf(ComicPreviewLayout layout) =>
      math.max(1, (_entries.length / layout.pageSize).ceil());

  int _entriesOf(int page, ComicPreviewLayout layout) {
    final start = page * layout.pageSize;
    final end = math.min(start + layout.pageSize, _entries.length);
    return math.max(0, end - start);
  }

  ComicPreviewEntry _entryAt(int index) =>
      _entries[math.min(index, _entries.length - 1)];

  /// 取下一批；失败保留 [_error]，由底部重试按钮再次调用。
  Future<void> _loadMore() async {
    final loader = widget.loadDocumentWithAbort;
    if (_busy || !_current || _next == null || loader == null) return;
    final requested = _next!;
    final abort = _documentAbort = StreamImageAbortSignal();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final loaded = await loader(requested, abort);
      if (!_current) return;
      if (loaded.error != null) throw StateError(loaded.error!);
      final known = _entries.map((entry) => entry.identity).toSet();
      final added =
          loaded.entries.where((entry) => known.add(entry.identity)).toList();
      // 既没有新条目、游标也没前进 = 分页卡死，按失败处理而不是显示空白页。
      if (added.isEmpty && loaded.next == requested) {
        throw StateError('预览分页没有推进');
      }
      setState(() {
        _entries.addAll(added);
        _next = loaded.next;
      });
    } catch (_) {
      if (_current) setState(() => _error = '预览加载失败，请重试');
    } finally {
      abort.abort();
      if (identical(_documentAbort, abort)) _documentAbort = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  void _retry() {
    setState(() => _error = null);
    _loadMore();
  }

  /// 预取触发点：**停在最后一页**时取下一批。
  ///
  /// 为什么不按「构建到第 N 个单元」触发：一页一屏，用户看到最后一页时就已经把
  /// 整页的单元都构建了，按「最后一页」判定更直观，也给出「翻过去就能接上」的
  /// 时机。放在帧回调里而不是 build 中直接调：注入的假 loader 可能同步返回，
  /// 不能在布局阶段发起 `setState`。
  void _requestMoreIfNeeded(int page, ComicPreviewLayout layout) {
    // 只认「当前页」是最后一页。PageView 会顺手构建相邻页（例如首批回来后
    // itemCount 从 1 变成 2），把「被构建的页 == 最后一页」当成「停在最后一页」
    // 会提前把下一批拉回来——用户还没翻过去就先多取一批。
    if (page != _page || page != _pageCountOf(layout) - 1) return;
    if (_next == null || _busy || _error != null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _loadMore();
    });
  }

  bool get _canPrefetch =>
      _next != null && widget.loadDocumentWithAbort != null;

  /// 「完全没有任何预览」→ 整块不渲染（连标题都不画）。
  ///
  /// 三个条件同时成立才算：
  /// - 一条条目都没有（[_entries] 为空）；
  /// - 不可能再加载出数据（没有分页回调，或游标已到底）；
  /// - 没有错误（有错误必须显示错误 + 重试，不能藏起来）。
  ///
  /// 同步判定，只看当前 State，**不在 build 里做异步判断**。
  ///
  /// ⚠️ 不能简化成「entries 为空就不画」：首批为空但 [_next] 非 null 的源
  /// （只实现 `loadThumbnails`、`loadInfo` 不给 thumbnails）要靠先渲染出空页来
  /// 触发预取；先隐藏、等预取回来再出现会闪一下。预取回空且到底后 `setState`
  /// 会把 [_next] 置空，这里随之变成隐藏——不需要额外触发点。
  bool get _hasNoPreview =>
      _entries.isEmpty && !_canPrefetch && _error == null;

  void _goTo(int page, ComicPreviewLayout layout) {
    final target = page.clamp(0, _pageCountOf(layout) - 1);
    if (!_controller.hasClients) {
      setState(() => _page = target);
      return;
    }
    _controller.animateToPage(target,
        duration: const Duration(milliseconds: 220), curve: Curves.easeOut);
  }

  void _onPageChanged(int page) => setState(() => _page = page);

  /// 布局变化导致一页格子数变化时，把越界的当前页夹到最后一页。
  ///
  /// `_page` 是翻页条文案与分页计算的唯一依据，必须当帧夹紧（否则会显示
  /// 「第 7 / 3 页」）。`PageController` 的位置不能在同一帧改——此时布局还没完成，
  /// 放到帧后 `jumpToPage`；不跳的话页数变少时会停在一张空白页上（旧 offset
  /// 仍指向已不存在的页）。
  void _clampPageAfterLayout(int pages) {
    _page = pages - 1;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients) return;
      final current = _controller.page;
      if (current == null || current <= pages - 1) return;
      _controller.jumpToPage(pages - 1);
    });
  }

  /// 区块标题：venera 是 `ListTile(title: Text("Preview".tl))`——`.tl` 走语言包，
  /// 简体中文下就是「预览」。本仓没有语言包机制，直接写中文；排版沿用 venera 的
  /// [ListTile]：左对齐 + ListTile 的行内边距/高度（标题档位是 `bodyLarge`）。
  Widget _header() => const ListTile(title: Text('预览'));

  /// 底部翻页条：上一页 / 第 x / y 页 / 下一页。
  ///
  /// 首/末页按钮 `onPressed: null`（禁用态），但保留可见——翻页条宽度不会随页
  /// 变化抖动。末页且还有下一批时，页码指示旁显示加载指示。
  ///
  /// 窄屏（可用宽 < [compactPagerWidth]）放不下「箭头图标 + 文案」两枚按钮：
  /// 退化成纯文字按钮（文案、禁用态、翻页行为都不变），否则 320dp 屏会
  /// RenderFlex 溢出。桌面/常见手机宽度仍是带图标的形态。
  Widget _pager(ThemeData theme, ComicPreviewLayout layout) {
    final pages = _pageCountOf(layout);
    final label = pages <= 1
        ? (widget.loadDocumentWithAbort == null ? '无更多页' : '第 1 页')
        : '第 ${_page + 1} / $pages 页';
    final loadingNext = _page == pages - 1 && _canPrefetch && _error == null;
    return Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        child: LayoutBuilder(builder: (context, constraints) {
          final compact =
              constraints.maxWidth < BoundedComicPreview.compactPagerWidth;
          Widget button({
            required IconData icon,
            required String text,
            required VoidCallback? onPressed,
            required bool iconAtEnd,
          }) {
            if (compact) {
              return TextButton(onPressed: onPressed, child: Text(text));
            }
            return TextButton.icon(
              onPressed: onPressed,
              icon: Icon(icon),
              iconAlignment:
                  iconAtEnd ? IconAlignment.end : IconAlignment.start,
              label: Text(text),
            );
          }

          return Row(children: [
            button(
              icon: Icons.chevron_left,
              text: BoundedComicPreview.previousPageLabel,
              onPressed: _page > 0 ? () => _goTo(_page - 1, layout) : null,
              iconAtEnd: false,
            ),
            Expanded(
                child:
                    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Text(label,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
              if (loadingNext) ...[
                const SizedBox(width: 8),
                const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ])),
            button(
              icon: Icons.chevron_right,
              text: BoundedComicPreview.nextPageLabel,
              onPressed:
                  _page < pages - 1 ? () => _goTo(_page + 1, layout) : null,
              iconAtEnd: true,
            ),
          ]);
        }));
  }

  /// 预取失败提示：错误 + 重试，单独一行，不跟翻页条抢宽度。
  Widget _errorRow(ThemeData theme) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(children: [
        Expanded(
            child:
                Text(_error!, style: TextStyle(color: theme.colorScheme.error))),
        TextButton(onPressed: _retry, child: const Text('重试')),
      ]));

  /// 一页：venera 网格几何，懒构建（只建可见单元）。
  ///
  /// 高度由外层 [SizedBox] 定死（恰好 [BoundedComicPreview.pageRows] 行），并且
  /// [NeverScrollableScrollPhysics]——一页就是一屏，页内不允许出现第二条滚动轴。
  /// 列数直接取 [ComicPreviewLayout.columns] 的定列数结果：手机 3 列、宽屏按宽度
  /// 自然增列，避免布局与网格各算一次导致列数错位。
  Widget _gridPage(int page, ComicPreviewLayout layout) {
    final count = _entriesOf(page, layout);
    // 末页预取触发点放在这里（而不是单元里）：空页没有任何单元可挂触发点，
    // 「首批为空但 next != null」「预取回空且到底」两条路径都从这里进。
    _requestMoreIfNeeded(page, layout);
    if (count == 0) {
      // 空页只可能出现在两种情形（「完全没有任何预览」在 `build` 就被整块隐藏了）：
      // - 首批还在预取中（`_next != null`，`_busy`、页码指示已显示加载指示）；
      // - 预取有错误（错误行 + 重试已经画在翻页条上方）。
      // 两种情况都**不画**任何「暂无」文案：高度和文案都交给翻页条/错误行，
      // 空页本身不占位（外层 SizedBox 仍保留一屏高度，避免翻页时跳动）。
      return const SizedBox.shrink();
    }
    return GridView.builder(
        padding: BoundedComicPreview.gridPadding,
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: layout.columns,
            childAspectRatio: BoundedComicPreview.childAspectRatio),
        itemCount: count,
        itemBuilder: (context, index) =>
            _tile(page * layout.pageSize + index));
  }

  Widget _tile(int index) {
    final entry = _entryAt(index);
    return _PreviewTile(
        key: ValueKey('${widget.scope}:${entry.identity}'),
        entry: entry,
        scope: widget.scope,
        headers: widget.headers,
        loadThumbnail: widget.loadThumbnail,
        onTap: () {
          if (_current) widget.onRead(entry.pageNumber);
        });
  }

  /// scope 失效时替代整块预览的提示。
  ///
  /// 标题与正常态用**同一个** `ListTile`（见 [_header]），这样来源/账号切换时
  /// 区块标题的风格与高度不跳变——这里用 `titleMedium` 会与正常态的
  /// `ListTile` 标题（`bodyLarge`、带 16dp 行内边距）不一致，切换瞬间能看出跳动。
  Widget _notice(ThemeData theme) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(),
        const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Text('来源或账号已改变，请重新打开详情')),
      ]);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (!_current) {
      // scope 失效：不画网格、不画翻页条，也不抛异常。
      return _notice(theme);
    }
    if (_hasNoPreview) {
      // 完全没有任何预览：整块不渲染（标题、PageView、翻页条、按行数算出的
      // 网格高度全部消失），不能返回 null——组件返回类型是 `Widget`，调用点
      // 直接 `return BoundedComicPreview(...)`。
      return const SizedBox.shrink();
    }
    return LayoutBuilder(builder: (context, constraints) {
      // 一页的格子数、格宽/格高与整块高度都由这里算出来：宽度变（旋转/分屏）
      // 布局就变，不写死列数、也不写死一页多少个。
      final layout = ComicPreviewLayout.of(constraints.maxWidth);
      if (layout.isEmpty) {
        // 宽度还没定 / 为 0：画不出格子，也避免给网格 delegate 传无效轴范围。
        return const SizedBox.shrink();
      }
      final pages = _pageCountOf(layout);
      // 预取回来后页数会变、布局变化（旋转/分屏）也会改变一页格子数：当前页一旦
      // 越界，翻页条会显示「第 4 / 3 页」、PageView 停在空白页，必须当帧夹紧。
      if (_page > pages - 1) _clampPageAfterLayout(pages);
      return Column(mainAxisSize: MainAxisSize.min, children: [
        _header(),
        SizedBox(
            // 高度 = 行数 × 格高：一页刚好一屏，页内不滚动（见 [_gridPage]）。
            height: layout.gridHeight,
            child: PageView.builder(
              controller: _controller,
              itemCount: pages,
              onPageChanged: _onPageChanged,
              itemBuilder: (context, page) => _gridPage(page, layout),
            )),
        if (_error != null) _errorRow(theme),
        _pager(theme, layout),
      ]);
    });
  }
}

/// 网格单元：图（圆角 8 + `outline` 描边 + contain）+ 默认样式的页码。
class _PreviewTile extends StatelessWidget {
  const _PreviewTile(
      {super.key,
      required this.entry,
      required this.scope,
      required this.headers,
      required this.onTap,
      this.loadThumbnail});
  final ComicPreviewEntry entry;
  final String scope;
  final Map<String, String> Function(Uri thumbnail) headers;
  final VoidCallback onTap;
  final Future<StreamImageLoadResult> Function(Uri, StreamImageAbortSignal)?
      loadThumbnail;
  @override
  Widget build(BuildContext context) {
    final thumbnail = entry.thumbnail;
    final theme = Theme.of(context);
    // 单元内边距照 venera：`context.width < changePoint`（600）时 4dp，否则 8dp。
    final compact = MediaQuery.sizeOf(context).width < changePoint;
    return Semantics(
        label: '第 ${entry.pageNumber} 页，点击阅读',
        button: true,
        child: Padding(
            padding: EdgeInsets.all(compact ? 4 : 8),
            child: Column(children: [
              Expanded(
                  child: SizedBox(
                      width: double.infinity,
                      child: InkWell(
                          onTap: onTap,
                          borderRadius: BorderRadius.circular(8),
                          // 前景描边压在图上：contain 留出的空白也有边界。与 venera
                          // 一致用 `colorScheme.outline` 实色 + 圆角 8。
                          //
                          // ⚠️ `Container` 的断言要求 `decoration != null ||
                          // clipBehavior == Clip.none`——只给 `foregroundDecoration`
                          // 是不够的。这里补一个透明的圆角 `decoration`（既满足断言，
                          // 又让主张角的裁剪真的生效）。漏了它每个单元都会在 build 期
                          // 抛 assertion，整个预览区一片空白（实测 24 个单元全挂）。
                          child: Container(
                            decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(8)),
                            foregroundDecoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                    color: theme.colorScheme.outline)),
                            clipBehavior: Clip.antiAlias,
                            child: thumbnail == null
                                ? Center(
                                    child: Text(
                                    entry.sharedSheet ? '预览裁切不可用' : '预览不可用',
                                    style: theme.textTheme.bodySmall,
                                  ))
                                : _PreviewImage(
                                    entry: entry,
                                    scope: scope,
                                    headers: headers(thumbnail),
                                    loadThumbnail: loadThumbnail),
                          )))),
              const SizedBox(height: 4),
              // 图下页码：与 venera `Text((index + 1).toString())` 一致——**不加
              // style**，用主题默认正文（bodyMedium）渲染，居中由外层 Column 决定。
              Text('${entry.pageNumber}'),
            ])));
  }
}

class _PreviewImage extends StatefulWidget {
  const _PreviewImage(
      {required this.entry,
      required this.scope,
      required this.headers,
      this.loadThumbnail});
  final ComicPreviewEntry entry;
  final String scope;
  final Map<String, String> headers;
  final Future<StreamImageLoadResult> Function(Uri, StreamImageAbortSignal)?
      loadThumbnail;
  @override
  State<_PreviewImage> createState() => _PreviewImageState();
}

class _PreviewImageState extends State<_PreviewImage> {
  StreamImageAbortSignal? _abort;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ui.Image? _image;
  ImageInfo? _imageInfo;
  bool _failed = false;
  bool _started = false;

  /// 兜底超时：上游永不结算（连接挂住、空流传、completer 永不完成）时也
  /// 要落到可重试态，而不是永远转圈。
  Timer? _watchdog;
  static const watchdogTimeout = Duration(seconds: 20);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      _load();
    }
  }

  void _load() {
    _releaseStream();
    final abort = _abort = StreamImageAbortSignal();
    // EH 缩略图 URL 常写成 s.exhentai.org（图片 CDN）：换成 ehgt.org 后走同一
    // 套 OnlineImageManager 下载/缓存；其他来源的 host 不受影响。
    final url = widget.entry.thumbnail!
        .toString()
        .replaceFirst('s.exhentai.org', 'ehgt.org');
    final identity = 'detail-preview:${widget.scope}:$url';
    final loadThumbnail = widget.loadThumbnail;
    final provider = _ThumbnailProvider(
        () => loadThumbnail != null
            ? loadThumbnail(Uri.parse(url), abort)
            : OnlineImageManager.instance.getImage(url,
                headers: widget.headers,
                abortSignal: abort,
                cacheIdentity: identity,
                maximumBytes: 8 * 1024 * 1024),
        identity,
        abortSignal: abort);
    final stream =
        _stream = provider.resolve(createLocalImageConfiguration(context));
    scheduleWatchdog(abort);
    _listener = ImageStreamListener((info, _) {
      _watchdog?.cancel();
      if (mounted) {
        setState(() {
          _imageInfo?.dispose();
          _imageInfo = info;
          _image = info.image;
          _failed = false;
        });
      } else {
        info.dispose();
      }
    }, onError: (Object error, StackTrace? __) {
      _watchdog?.cancel();
      if (mounted) setState(() => _failed = true);
    });
    stream.addListener(_listener!);
  }

  void scheduleWatchdog(StreamImageAbortSignal abort) {
    _watchdog?.cancel();
    _watchdog = Timer(watchdogTimeout, () {
      if (!mounted || _image != null || _failed) return;
      // 中止底层传输，让「重试预览」能重新发请求。
      abort.abort();
      setState(() => _failed = true);
    });
  }

  void _releaseStream() {
    _watchdog?.cancel();
    _watchdog = null;
    final listener = _listener;
    if (listener != null) {
      _stream?.removeListener(listener);
      _listener = null;
    }
    _stream = null;
    _abort?.abort();
    _abort = null;
  }

  @override
  void dispose() {
    _releaseStream();
    _imageInfo?.dispose();
    super.dispose();
  }

  void _retry() {
    setState(() {
      _failed = false;
      _image = null;
      _imageInfo?.dispose();
      _imageInfo = null;
    });
    _load();
  }

  /// 裁切校验：证据不足一律「预览裁切不可用」，绝不把共享雪碧图整张画成一页。
  ui.Image? _drawableImage(ui.Image image) {
    final entry = widget.entry;
    final crop = entry.crop;
    if (crop == null) {
      if (entry.sharedSheet && image.width > image.height * 4) return null;
      return image;
    }
    if (crop.width <= 0 || crop.height <= 0) return null;
    final aspect = crop.width / crop.height;
    if (aspect < .2 || aspect > 5) return null;
    final bgW = crop.backgroundWidth;
    final bgH = crop.backgroundHeight;
    if ((bgW != null && bgW <= 0) || (bgH != null && bgH <= 0)) return null;
    final sx = bgW == null ? null : image.width / bgW;
    final sy = bgH == null ? null : image.height / bgH;
    if (sx != null && sy != null && (sx / sy - 1).abs() > .02) return null;
    final scale = sx ?? sy ?? 1.0;
    final rect = Rect.fromLTWH(crop.x * scale, crop.y * scale,
        crop.width * scale, crop.height * scale);
    if (rect.left < 0 ||
        rect.top < 0 ||
        rect.right > image.width ||
        rect.bottom > image.height) {
      return null;
    }
    return image;
  }

  Rect _cropOf(ui.Image image) {
    final crop = widget.entry.crop;
    if (crop == null) {
      return Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
    }
    final sx = crop.backgroundWidth == null
        ? null
        : image.width / crop.backgroundWidth!;
    final sy = crop.backgroundHeight == null
        ? null
        : image.height / crop.backgroundHeight!;
    final scale = sx ?? sy ?? 1.0;
    return Rect.fromLTWH(
        crop.x * scale, crop.y * scale, crop.width * scale, crop.height * scale);
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return Center(
          child: TextButton(
              onPressed: _retry, child: const Text('重试预览')));
    }
    final image = _image;
    if (image == null) {
      return const Center(
          child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2)));
    }
    final drawable = _drawableImage(image);
    if (drawable == null) {
      return const Center(child: Text('预览裁切不可用'));
    }
    return CustomPaint(
        size: Size(image.width.toDouble(), image.height.toDouble()),
        painter: _PreviewPainter(image, _cropOf(image)));
  }
}

/// 缩略图 provider：先挡解码尺寸（防 OOM），再解码。
///
/// 共享雪碧图保留原生坐标——缩小整张雪碧图会让裁切错位，超限只拒绝、不缩放。
class _ThumbnailProvider extends StreamImageProvider {
  _ThumbnailProvider(super.loadWithProgress, super.imageKey,
      {super.abortSignal})
      : super.withProgress();
  @override
  bool get cacheRawBytes => false;
  @override
  ImageStreamCompleter loadImage(
      StreamImageProvider key, ImageDecoderCallback decode) {
    return super.loadImage(key, (buffer, {getTargetSize}) async {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (descriptor.width * descriptor.height >
            BoundedComicPreview.maximumDecodedPixels) {
          throw StateError('预览解码尺寸超过限制');
        }
      } finally {
        descriptor.dispose();
      }
      return decode(buffer, getTargetSize: getTargetSize);
    });
  }
}

class _PreviewPainter extends CustomPainter {
  const _PreviewPainter(this.image, this.crop);
  final ui.Image image;
  final Rect crop;
  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    // 整页图与裁切块都按 contain 居中放进同一块单元格区域：与 venera 的
    // `BoxFit.contain` 一致，不裁内容、不变形，宽高比不匹配时留白。
    final geometry = BoundedComicPreview.previewImageGeometry(crop, size);
    if (geometry.source.isEmpty) return;
    canvas.drawImageRect(image, geometry.source, geometry.destination,
        Paint()..filterQuality = FilterQuality.medium);
  }

  @override
  bool shouldRepaint(_PreviewPainter old) =>
      old.image != image || old.crop != crop;
}
