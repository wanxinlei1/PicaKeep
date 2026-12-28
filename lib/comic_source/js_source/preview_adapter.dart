// venera 的 `thumbnails`（纯 URL 数组）→ 本仓的 `ComicPreviewDocument`。
//
// ## 为什么要这一层
//
// 两边的预览模型不是一回事：
//
// | | venera | 本仓 |
// |---|---|---|
// | 数据形态 | `List<String>`，下标即页码 | `ComicPreviewEntry`（`pageNumber` / `target` / `thumbnail` / `crop` / `sharedSheet`） |
// | 分页 | `comic.loadThumbnails(id, next)` → `{thumbnails, next}` | `ComicPreviewDocument.next` 游标 |
// | 裁切 | 无（URL 里可能带 `@x=..&y=..` 片段） | `PreviewCrop`，解析 HTML 时算出来 |
//
// JS 源给的是前者，`BoundedComicPreview` 吃的是后者。这层只做**忠实的结构转换**，
// 不猜任何几何：venera 的 thumbnails 本来就没有裁切信息，所以 `crop` 恒为 null
// （= 整张图就是这一页），`sharedSheet` 恒为 false。
//
// ## 页码口径
//
// **下标 + 1 = 页码**。venera 侧就是这个约定（`thumbnails[index]` 对应第
// `index + 1` 页），详情页的「点缩略图跳到第 N 页」也依赖它。
//
// ⚠️ 分页续取时页码必须**接着已取的条数**往下数，不能每批都从 1 开始：
// `toPreviewDocument(page, startIndex: 已取条数)`。
//
// ## 游标里为什么要编码偏移（[jsPreviewCursor]）
//
// 「已取条数」是跨批累计值。它与取数回调的**调用方**是两回事：
//
// - `BoundedComicPreview` 的 `loadDocumentWithAbort` 是无状态回调，父级每次
//   重建都会重新构造组件（详情页基类 `_buildContent` 在 notify 后会重跑），
//   把累计值放在回调闭包的局部变量里会**每批归零**；
// - 组件把 `ComicPreviewDocument.next` 当作 opaque 游标原样回传，所以把
//   「源给的游标 + 已取条数」一起编码进 `next`，「累计偏移」就由组件负责携带，
//   JS 详情页每次只做纯解码——抗父级重建。
//
// 编码形态是 `js-preview://cursor?next=<源游标原样>&offset=<已取条数>`：
// 不碰原站 URL、不是 http(s)（组件只把它当字符串传回回调，不会去访问它）。

import 'package:picakeep/foundation/comic_preview.dart';

/// 把一批 venera 风格的缩略图 URL 转成 [ComicPreviewDocument]。
///
/// [page] 是源给的一批（`loadInfo` 自带的 `thumbnails`，或 `loadThumbnails` 的一页）。
/// [startIndex] 是这批第一张在**整个列表**里的下标，用于算页码——续取时必须传
/// 已取条数，否则每批都会重新从第 1 页编号。
/// [next] 是下一页游标（源给的原始字符串），null 表示没有更多。
///
/// 不可用的 URL（非 http(s)、空串、解析失败）直接丢弃。**页码仍按它在原数组里的
/// 位置算**（`startIndex + i + 1`），而不是按「可用项的序号」重排：源的页序由它
/// 自己决定，丢掉一个坏 URL 不该让后面所有页的编号前移——那样点第 3 张会打开
/// 源的第 3 页，而源那边其实把它当第 4 页。
ComicPreviewDocument jsThumbnailsToPreviewDocument(
  List<String> page, {
  int startIndex = 0,
  String? next,
}) {
  final entries = <ComicPreviewEntry>[];
  for (var i = 0; i < page.length; i++) {
    final uri = Uri.tryParse(page[i].trim());
    if (uri == null) continue;
    if (uri.scheme != 'http' && uri.scheme != 'https') continue;
    entries.add(ComicPreviewEntry(
      pageNumber: startIndex + i + 1,
      // `target` 在 JS 源场景里不用于跳页（跳页是 `onRead(pageNumber)` 直接给页码），
      // 但它是非空必填字段，这里用缩略图自身兜底。
      target: uri,
      thumbnail: uri,
    ));
  }
  return ComicPreviewDocument(
    entries,
    next: (next == null || next.trim().isEmpty) ? null : Uri.parse(next.trim()),
  );
}

/// [ComicPreviewDocument.next] 里编码的 JS 预览游标。
///
/// - [next]：源 `loadThumbnails` 给的原始游标字符串（首批传 null）；
/// - [offset]：**已取条数**（页码基数），下一批的页码从这里接着数。
///
/// 用 [encode] / [decode] 往返：组件只把它当 opaque 游标传回，不会解析它。
class JsPreviewCursor {
  const JsPreviewCursor({this.next, this.offset = 0});

  /// 源给的原始游标（`loadThumbnails(id, next)` 的 `next` 参数）。
  final String? next;

  /// 已从源取到的缩略图条数（含不可用 URL），下一批的 `startIndex`。
  final int offset;

  /// 游标编码使用的 URI scheme（组件不解析它，只原样回传）。
  static const scheme = 'js-preview';

  /// 源游标为 null = 真正到底，不再编码（`next` 保持 null 即终止分页）。
  ///
  /// 但「首批为空、只实现了 loadThumbnails」的源需要**偏移 0** 的起始游标，
  /// 否则组件 `_next == null` 就永远不会预取。所以 [allowEmptyNext] 为 true 时
  /// 即使源游标为 null 也返回一个 `next` 为空串的游标（源侧把它当「从头取」）。
  Uri? encode({bool allowEmptyNext = false}) {
    final raw = next;
    if ((raw == null || raw.trim().isEmpty) && !allowEmptyNext) return null;
    return Uri(
      scheme: scheme,
      host: 'cursor',
      queryParameters: {'next': raw ?? '', 'offset': '$offset'},
    );
  }

  /// 解码组件回传的游标；不是本编码形态时按「纯原始游标、偏移 0」处理。
  ///
  /// 宽松解析是有意的：调用点可能直接传一个裸游标字符串，那种情形下不应该
  /// 抛错，退化成「从头数」至少能继续走。
  static JsPreviewCursor decode(Uri cursor) {
    if (cursor.scheme != scheme) {
      final raw = cursor.toString();
      return JsPreviewCursor(next: raw.isEmpty ? null : raw);
    }
    final offset = int.tryParse(cursor.queryParameters['offset'] ?? '') ?? 0;
    final raw = cursor.queryParameters['next'];
    return JsPreviewCursor(
        next: raw == null || raw.isEmpty ? null : raw,
        offset: offset < 0 ? 0 : offset);
  }
}
