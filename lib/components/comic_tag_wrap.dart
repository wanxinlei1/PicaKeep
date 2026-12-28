import 'dart:math' as math;
import 'package:flutter/material.dart';

const _tagChipHorizontalPadding = 3.0;
const _tagChipTopPadding = 1.0;
const _tagChipBottomPadding = 3.0;
const comicTagTrailingGap = 4.0;
const _tagChipRunGap = 3.0;

/// 标签 chip 的默认字号。
const _tagChipBaseFontSize = 12.0;

/// 缩小后的字号下限。
///
/// 再小就难读了；到了下限还放不下就**接受截断**，不做无限制缩放
/// （用户要的是"显示不全时缩一点"，不是"缩到看不清也要塞完"）。
const _tagChipMinFontSize = 9.5;

/// 自适应时每次缩小的步长。
const _tagChipFontStep = 1.5;

/// 「标签显示行数」为 3 行或不限时的基准字号：比默认小一档，给内容让位。
const _tagChipCompactFontSize = 10.5;

/// 该显示几行时用哪个基准字号。
///
/// - 2 行（默认）：12pt，与改动前完全一致；
/// - 3 行 / 不限：10.5pt —— 这两档本就是"想多看点标签"，小一档换更多内容。
double tagChipBaseFontSizeFor(int? maxTagRows) {
  if (maxTagRows == null || maxTagRows >= 3) {
    return _tagChipCompactFontSize;
  }
  return _tagChipBaseFontSize;
}

class ComicTagWrap extends StatelessWidget {
  const ComicTagWrap({
    super.key,
    required this.tags,
    required this.maxRows,
    this.fontSize = _tagChipBaseFontSize,
    this.reserveRows = false,
  }) : _fitFontSize = false;

  /// 按实际宽高试算字号，直接使用所选字号下可见的标签前缀。
  const ComicTagWrap.fitted({
    super.key,
    required this.tags,
    required int this.maxRows,
    required double baseFontSize,
  })  : fontSize = baseFontSize,
        reserveRows = false,
        _fitFontSize = true;

  final List<String> tags;

  /// null 显示全部标签，按卡片宽度自然换行。
  final int? maxRows;

  /// chip 字号；由调用方按"显示几行 / 是否还能放下"决定。
  final double fontSize;

  /// 瀑布流使用固定行预算；空标签也保留空间，不改变旧定高卡片布局。
  final bool reserveRows;
  final bool _fitFontSize;

  @override
  Widget build(BuildContext context) {
    final inheritedStyle =
        DefaultTextStyle.of(context).style.merge(TextStyle(fontSize: fontSize));
    final textStyle = reserveRows && MediaQuery.boldTextOf(context)
        ? inheritedStyle.copyWith(fontWeight: FontWeight.bold)
        : inheritedStyle;
    final strut = reserveRows
        ? StrutStyle.fromTextStyle(textStyle, forceStrutHeight: true)
        : null;
    Widget wrap() => _buildWrap(context, textStyle, strut);
    if (!reserveRows || maxRows == null) return wrap();
    final painter = TextPainter(
      text: TextSpan(text: '\u200b', style: textStyle),
      strutStyle: strut,
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: Directionality.of(context),
      locale: Localizations.maybeLocaleOf(context),
      maxLines: 1,
    )..layout();
    final rowHeight = painter.height +
        _tagChipTopPadding +
        _tagChipBottomPadding +
        _tagChipRunGap;
    painter.dispose();
    return SizedBox(height: math.max(0, maxRows!) * rowHeight, child: wrap());
  }

  Widget _buildWrap(
      BuildContext context, TextStyle textStyle, StrutStyle? strut) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxChipWidth =
            math.max(0.0, constraints.maxWidth - comicTagTrailingGap);
        var visibleTags = tags;
        var chipFontSize = fontSize;
        final rows = maxRows;
        if (rows != null) {
          final textScaler = MediaQuery.textScalerOf(context);
          final textDirection = Directionality.of(context);
          final locale = Localizations.maybeLocaleOf(context);
          List<String> measure(double size) => _visibleTagPrefix(
                tags: tags,
                maxRows: rows,
                maxWidth: constraints.maxWidth,
                maxHeight: constraints.maxHeight,
                textStyle: size == fontSize
                    ? textStyle
                    : textStyle.copyWith(fontSize: size),
                textScaler: textScaler,
                textDirection: textDirection,
                locale: locale,
                strutStyle: strut,
              );

          visibleTags = measure(fontSize);
          if (_fitFontSize && visibleTags.length < tags.length) {
            // 只接受可见数不减少的字号，保留此次试算的前缀供绘制。
            for (var size = fontSize - _tagChipFontStep;
                size >= _tagChipMinFontSize - 0.001;
                size -= _tagChipFontStep) {
              final candidateTags = measure(size);
              if (candidateTags.length < visibleTags.length) {
                break;
              }
              chipFontSize = size;
              visibleTags = candidateTags;
            }
          }
        }
        if (visibleTags.isEmpty) {
          return const SizedBox.shrink();
        }

        return Wrap(
          runAlignment: WrapAlignment.start,
          crossAxisAlignment: WrapCrossAlignment.end,
          children: [
            for (final tag in visibleTags)
              ComicTagChip(
                tag: tag,
                maxWidth: maxChipWidth,
                fontSize: chipFontSize,
                strutStyle: strut,
              ),
          ],
        );
      },
    );
  }
}

class ComicTagChip extends StatelessWidget {
  const ComicTagChip({
    super.key,
    required this.tag,
    required this.maxWidth,
    this.fontSize = _tagChipBaseFontSize,
    this.strutStyle,
  });

  final String tag;
  final double maxWidth;
  final double fontSize;
  final StrutStyle? strutStyle;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding:
          const EdgeInsets.fromLTRB(0, 0, comicTagTrailingGap, _tagChipRunGap),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Container(
          padding: const EdgeInsets.fromLTRB(
            _tagChipHorizontalPadding,
            _tagChipTopPadding,
            _tagChipHorizontalPadding,
            _tagChipBottomPadding,
          ),
          decoration: BoxDecoration(
            color: tag == "Unavailable"
                ? Theme.of(context).colorScheme.errorContainer
                : Theme.of(context).colorScheme.secondaryContainer,
            borderRadius: const BorderRadius.all(Radius.circular(8)),
          ),
          child: Text(
            tag,
            style: TextStyle(fontSize: fontSize),
            strutStyle: strutStyle,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}

List<String> _visibleTagPrefix({
  required List<String> tags,
  required int maxRows,
  required double maxWidth,
  required double maxHeight,
  required TextStyle textStyle,
  required TextScaler textScaler,
  required TextDirection textDirection,
  required Locale? locale,
  StrutStyle? strutStyle,
}) {
  if (maxRows <= 0 ||
      !maxWidth.isFinite ||
      maxWidth <= comicTagTrailingGap ||
      maxHeight <= 0) {
    return const <String>[];
  }

  final maxChipWidth = maxWidth - comicTagTrailingGap;
  final maxTextWidth = math.max(
    0.0,
    maxChipWidth - _tagChipHorizontalPadding * 2,
  );
  final visibleTags = <String>[];
  var completedRowsHeight = 0.0;
  var currentRowWidth = 0.0;
  var currentRowHeight = 0.0;
  var row = 0;

  for (final tag in tags) {
    final metrics = _measureTagChip(
      tag,
      textStyle: textStyle,
      textScaler: textScaler,
      textDirection: textDirection,
      locale: locale,
      maxChipWidth: maxChipWidth,
      maxTextWidth: maxTextWidth,
      strutStyle: strutStyle,
    );
    final startsNewRow =
        currentRowWidth > 0 && currentRowWidth + metrics.width > maxWidth;
    if (startsNewRow) {
      completedRowsHeight += currentRowHeight;
      currentRowWidth = 0;
      currentRowHeight = 0;
      row++;
    }
    if (row >= maxRows) {
      break;
    }

    final candidateRowHeight = math.max(currentRowHeight, metrics.height);
    if (maxHeight.isFinite &&
        completedRowsHeight + candidateRowHeight > maxHeight) {
      break;
    }

    visibleTags.add(tag);
    currentRowWidth += metrics.width;
    currentRowHeight = candidateRowHeight;
  }
  return visibleTags;
}

_TagChipMetrics _measureTagChip(
  String tag, {
  required TextStyle textStyle,
  required TextScaler textScaler,
  required TextDirection textDirection,
  required Locale? locale,
  required double maxChipWidth,
  required double maxTextWidth,
  StrutStyle? strutStyle,
}) {
  final textPainter = TextPainter(
    text: TextSpan(text: tag, style: textStyle),
    textDirection: textDirection,
    textScaler: textScaler,
    locale: locale,
    maxLines: 1,
    ellipsis: '...',
    strutStyle: strutStyle,
  )..layout(maxWidth: maxTextWidth);
  final metrics = _TagChipMetrics(
    width: math.min(
          maxChipWidth,
          textPainter.width + _tagChipHorizontalPadding * 2,
        ) +
        comicTagTrailingGap,
    height: textPainter.height +
        _tagChipTopPadding +
        _tagChipBottomPadding +
        _tagChipRunGap,
  );
  textPainter.dispose();
  return metrics;
}

class _TagChipMetrics {
  const _TagChipMetrics({
    required this.width,
    required this.height,
  });

  final double width;
  final double height;
}
