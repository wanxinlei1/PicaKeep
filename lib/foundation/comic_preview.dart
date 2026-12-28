import 'package:html/dom.dart';
import 'package:html/parser.dart';

/// Runtime thumbnails only. Never serialized into downloads or original images.
class ComicPreviewEntry {
  const ComicPreviewEntry(
      {required this.pageNumber,
      required this.target,
      this.thumbnail,
      this.crop,
      this.sharedSheet = false});
  final int pageNumber;
  final Uri target;
  final Uri? thumbnail;
  final PreviewCrop? crop;

  /// True when this document proves the URL is shared by several pages, or
  /// strongly implies a shared sheet (a lone background thumbnail after page
  /// one). The drawing layer must never paint a shared sheet as one page.
  final bool sharedSheet;
  String get identity => '$pageNumber:$target';
}

class PreviewCrop {
  const PreviewCrop(this.x, this.y, this.width, this.height,
      {this.backgroundWidth, this.backgroundHeight, this.inferred = false});
  final double x, y, width, height;
  final double? backgroundWidth, backgroundHeight;

  /// True only when the column was derived from the absolute page number
  /// instead of a per-page CSS offset. Consumed by the preview diagnostics.
  final bool inferred;
}

class ComicPreviewDocument {
  const ComicPreviewDocument(this.entries, {this.next, this.error});
  final List<ComicPreviewEntry> entries;

  /// A thumbnail document URL, never a comic reading page number.
  final Uri? next;
  final String? error;
}

Uri? _uri(String? raw, Uri base) {
  if (raw == null || raw.trim().isEmpty) return null;
  final resolved = base.resolve(raw.trim());
  return ['http', 'https'].contains(resolved.scheme) ? resolved : null;
}

double? _px(String style, String property) => double.tryParse(
    RegExp('(?:^|;)\\s*$property\\s*:\\s*([\\d.]+)px', caseSensitive: false)
            .firstMatch(style)
            ?.group(1) ??
        '');

String? _image(Element anchor) {
  final img = anchor.querySelector('img');
  for (final key in ['data-src', 'data-lazy-src', 'src']) {
    final value = img?.attributes[key];
    if (value != null && value.isNotEmpty && !value.startsWith('data:')) {
      return value;
    }
  }
  return null;
}

final _backgroundUrlPattern =
    RegExp(r'''url\(\s*(['"]?)([^)]*?)\1\s*\)''', caseSensitive: false);

/// Uses the first non-placeholder URL. A `data:` declaration is common on the
/// outer node and must not stop the search for a real inner sprite URL.
String? _backgroundUrl(String style) {
  for (final match in _backgroundUrlPattern.allMatches(style)) {
    final raw = (match.group(2) ?? '').trim();
    if (raw.isEmpty || raw.toLowerCase().startsWith('data:')) continue;
    return raw;
  }
  return null;
}

ComicPreviewDocument parseNhentaiPreviews(String html, Uri base) {
  final entries = <ComicPreviewEntry>[];
  for (final anchor in parse(html).querySelectorAll('a.gallerythumb')) {
    final target = _uri(anchor.attributes['href'], base);
    final number = int.tryParse(
        RegExp(r'/g/[^/]+/(\d+)/?$').firstMatch(target?.path ?? '')?.group(1) ??
            '');
    // Missing images retain their real page position; an unknown target is not guessed.
    if (target == null || number == null || number < 1) continue;
    entries.add(ComicPreviewEntry(
        pageNumber: number,
        target: target,
        thumbnail: _uri(_image(anchor), base)));
  }
  return ComicPreviewDocument(entries,
      error:
          entries.isEmpty && parse(html).querySelector('a.gallerythumb') != null
              ? '预览结构无法识别'
              : null);
}

enum _EhPreviewSource { none, image, background }

class _EhPreviewCandidate {
  _EhPreviewCandidate(
      {required this.pageNumber,
      required this.target,
      required this.source,
      this.url,
      this.thumbnail,
      this.crop,
      this.positionX,
      this.positionY});
  final int pageNumber;
  final Uri target;
  final _EhPreviewSource source;
  final String? url;
  Uri? thumbnail;
  PreviewCrop? crop;
  final double? positionX;
  final double? positionY;
}

/// Parses one EH thumbnail document. Geometry is only trusted when the page's
/// own inline CSS proves it; a shared sheet without a proven crop is rejected
/// instead of being painted whole. Absolute page-number inference is not
/// enabled here because the real site markup has not been captured.
ComicPreviewDocument parseEhPreviews(String html, Uri base) {
  final document = parse(html);
  final candidates = <_EhPreviewCandidate>[];
  for (final anchor in document.querySelectorAll('#gdt a')) {
    final target = _uri(anchor.attributes['href'], base);
    final number = int.tryParse(RegExp(r'/s/[^/]+/\d+-(\d+)/?$')
            .firstMatch(target?.path ?? '')
            ?.group(1) ??
        '');
    if (target == null || number == null || number < 1) continue;

    var thumbnail = _uri(_image(anchor), base);
    var source =
        thumbnail == null ? _EhPreviewSource.none : _EhPreviewSource.image;
    String? url = thumbnail?.toString();
    PreviewCrop? crop;
    double? positionX;
    double? positionY;
    if (thumbnail == null) {
      for (final node in anchor.querySelectorAll('[style]')) {
        final style = node.attributes['style'] ?? '';
        final rawUrl = _backgroundUrl(style);
        if (rawUrl == null) continue;
        final resolved = _uri(rawUrl, base);
        if (resolved == null) continue;
        thumbnail = resolved;
        url = resolved.toString();
        source = _EhPreviewSource.background;
        // 真实 EH 雪碧图写法是 `background:transparent url(...) -200px 0 no-repeat`：
        // 纵向 0 不带单位。旧正则强制 x/y 都带 `px`，会把所有共享雪碧图判成
        // 「无裁切几何」→ 每格都显示「预览裁切不可用」。
        final position = RegExp(
                r'(?:background-position\s*:\s*|\)\s*)'
                r'(-?(?:\d+(?:\.\d+)?))(?:px)?\s+'
                r'(-?(?:\d+(?:\.\d+)?))(?:px)?(?=\s|;|$)')
            .firstMatch(style);
        final parentStyle = node.parent?.attributes['style'] ?? '';
        final width = _px(style, 'width') ?? _px(parentStyle, 'width');
        final height = _px(style, 'height') ?? _px(parentStyle, 'height');
        final size = RegExp(r'background-size\s*:\s*([\d.]+)px\s+([\d.]+)px')
            .firstMatch(style);
        if (position != null) {
          positionX = double.parse(position.group(1)!);
          positionY = double.parse(position.group(2)!);
          if (width == null || height == null || width <= 0 || height <= 0) {
            thumbnail =
                null; // Unproven geometry cannot draw a neighbouring page.
          } else {
            crop = PreviewCrop(-positionX, -positionY, width, height,
                backgroundWidth: double.tryParse(size?.group(1) ?? ''),
                backgroundHeight: double.tryParse(size?.group(2) ?? ''));
          }
        }
        break;
      }
    }
    candidates.add(_EhPreviewCandidate(
        pageNumber: number,
        target: target,
        source: source,
        url: url,
        thumbnail: thumbnail,
        crop: crop,
        positionX: positionX,
        positionY: positionY));
  }

  final imageUrls = <String, int>{};
  final backgroundUrls = <String, int>{};
  for (final candidate in candidates) {
    final url = candidate.url;
    if (url == null) continue;
    final counts = candidate.source == _EhPreviewSource.image
        ? imageUrls
        : candidate.source == _EhPreviewSource.background
            ? backgroundUrls
            : null;
    if (counts == null) continue;
    counts[url] = (counts[url] ?? 0) + 1;
  }

  // On a shared sheet, identical offsets are not per-page geometry. Every page
  // would otherwise be painted as page one. Treat them as no position at all.
  for (final group in backgroundUrls.entries) {
    if (group.value < 2) continue;
    final positioned = candidates
        .where((candidate) =>
            candidate.source == _EhPreviewSource.background &&
            candidate.url == group.key &&
            candidate.positionX != null)
        .toList();
    if (positioned.length < 2) continue;
    final first = positioned.first;
    if (positioned.every((candidate) =>
        candidate.positionX == first.positionX &&
        candidate.positionY == first.positionY)) {
      for (final candidate in positioned) {
        candidate.crop = null;
        candidate.thumbnail = null;
      }
    }
  }

  final usableCount = candidates.where((c) => c.url != null).length;
  final entries = <ComicPreviewEntry>[];
  for (final candidate in candidates) {
    var thumbnail = candidate.thumbnail;
    final crop = candidate.crop;
    final url = candidate.url;
    var sharedSheet = false;
    if (url != null) {
      final count = candidate.source == _EhPreviewSource.image
          ? imageUrls[url] ?? 0
          : backgroundUrls[url] ?? 0;
      sharedSheet = count >= 2;
    }
    // A lone background thumbnail after page one is the last batch of a shared
    // sheet or a legacy per-document thumbnail. Neither proves its column.
    if (!sharedSheet &&
        usableCount == 1 &&
        candidate.source == _EhPreviewSource.background &&
        candidate.pageNumber > 1) {
      sharedSheet = true;
    }
    final cropEvidence = candidate.positionX != null &&
        (candidate.positionX != 0 || (candidate.positionY ?? 0) != 0);
    if (sharedSheet && crop == null) {
      thumbnail = null;
    } else if (cropEvidence &&
        crop == null &&
        candidate.source == _EhPreviewSource.background) {
      thumbnail = null;
    }
    entries.add(ComicPreviewEntry(
        pageNumber: candidate.pageNumber,
        target: candidate.target,
        thumbnail: thumbnail,
        crop: crop,
        sharedSheet: sharedSheet));
  }

  final current = int.tryParse(base.queryParameters['p'] ?? '') ?? 0;
  Uri? next;
  for (final anchor in document.querySelectorAll('table.ptt a')) {
    final candidate = _uri(anchor.attributes['href'], base);
    final page = int.tryParse(candidate?.queryParameters['p'] ?? '');
    if (candidate != null &&
        page != null &&
        page > current &&
        (next == null || page < int.parse(next.queryParameters['p']!))) {
      // Keep actual site and all existing gallery query parameters.
      next = base.replace(queryParameters: {
        ...base.queryParameters,
        ...candidate.queryParameters,
        'p': '$page',
      });
    }
  }
  return ComicPreviewDocument(entries,
      next: next,
      error: entries.isEmpty &&
              (document.querySelector('#gdt') == null ||
                  document.querySelector('#gdt a') != null)
          ? '预览结构无法识别'
          : null);
}
