/// 分享清单广场 · 自绘示意封面、封面叠片与作者头像。
///
/// 所有图形都由 Flutter 用 [ColorScheme] 派生色绘制，没有任何网络图 /
/// 真实封面 / 图片资源。风格：小开本「文库本」——纯色纸面、细线内框、
/// 语汇克制的纹样（月相、雨线、波浪、书脊、唱片…），中央放作品名首字。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';

/// 取作品名首字作为封面字。空标题给「书」兜底。
String coverGlyphFor(String title) {
  final String trimmed = title.trim();
  if (trimmed.isEmpty) return '书';
  return String.fromCharCode(trimmed.runes.first);
}

/// 封面调色：由 [ColorScheme] 的容器色 / 主色 / 强调色组合。
enum _CoverInk { night, lilac, mist, rose, paper }

@immutable
class _CoverPalette {
  const _CoverPalette({
    required this.background,
    required this.foreground,
    required this.accent,
  });

  final Color background;
  final Color foreground;
  final Color accent;

  static _CoverInk inkOf(CoverMotif motif) {
    switch (motif) {
      case CoverMotif.rain:
      case CoverMotif.star:
      case CoverMotif.traveler:
      case CoverMotif.moon:
      case CoverMotif.train:
        return _CoverInk.night;
      case CoverMotif.postman:
      case CoverMotif.sea:
      case CoverMotif.sky:
        return _CoverInk.lilac;
      case CoverMotif.soda:
      case CoverMotif.record:
        return _CoverInk.mist;
      case CoverMotif.garden:
      case CoverMotif.plant:
      case CoverMotif.lamplight:
        return _CoverInk.rose;
      case CoverMotif.cat:
      case CoverMotif.bread:
      case CoverMotif.bookshop:
      case CoverMotif.letter:
        return _CoverInk.paper;
    }
  }

  static _CoverPalette of(CoverMotif motif, ColorScheme cs) {
    final bool dark = cs.brightness == Brightness.dark;
    switch (inkOf(motif)) {
      case _CoverInk.night:
        return dark
            ? _CoverPalette(
                background: cs.primaryContainer,
                foreground: cs.onPrimaryContainer,
                accent: cs.tertiary,
              )
            : _CoverPalette(
                background: cs.primary,
                foreground: cs.onPrimary,
                accent: cs.tertiaryContainer,
              );
      case _CoverInk.lilac:
        return _CoverPalette(
          background: dark ? cs.secondaryContainer : cs.primaryContainer,
          foreground:
              dark ? cs.onSecondaryContainer : cs.onPrimaryContainer,
          accent: dark ? cs.tertiary : cs.primary,
        );
      case _CoverInk.mist:
        return _CoverPalette(
          background:
              dark ? cs.surfaceContainerHighest : cs.secondaryContainer,
          foreground: dark ? cs.onSurface : cs.onSecondaryContainer,
          accent: cs.primary,
        );
      case _CoverInk.rose:
        return _CoverPalette(
          background: cs.tertiaryContainer,
          foreground: cs.onTertiaryContainer,
          accent: dark ? cs.tertiary : cs.primary,
        );
      case _CoverInk.paper:
        return _CoverPalette(
          background:
              dark ? cs.surfaceContainerHigh : cs.surfaceContainerHighest,
          foreground: cs.onSurface,
          accent: cs.primary,
        );
    }
  }

  @override
  bool operator ==(Object other) =>
      other is _CoverPalette &&
      other.background == background &&
      other.foreground == foreground &&
      other.accent == accent;

  @override
  int get hashCode => Object.hash(background, foreground, accent);
}

/// 自绘示意封面。小到 32×40 的条目缩略图，大到详情页封面都复用同一套画法。
class CoverArt extends StatelessWidget {
  const CoverArt({
    super.key,
    required this.motif,
    required this.width,
    required this.height,
    this.glyph,
    this.borderRadius = PlazaRadius.thumbnail,
  });

  final CoverMotif motif;
  final double width;
  final double height;
  final String? glyph;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final _CoverPalette palette = _CoverPalette.of(motif, cs);
    final double shortest = math.min(width, height);
    final String? text = glyph;
    return SizedBox(
      width: width,
      height: height,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            CustomPaint(
              painter: _CoverPainter(
                motif: motif,
                palette: palette,
                dark: cs.brightness == Brightness.dark,
              ),
            ),
            if (text != null && text.isNotEmpty)
              ExcludeSemantics(
                child: Center(
                  child: Transform.translate(
                    offset: Offset(0, shortest * 0.015),
                    child: Text(
                      text,
                      maxLines: 1,
                      style: (theme.textTheme.titleLarge ?? const TextStyle())
                          .copyWith(
                        fontSize: shortest * 0.38,
                        height: 1.0,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0,
                        color: palette.foreground,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _CoverPainter extends CustomPainter {
  const _CoverPainter({
    required this.motif,
    required this.palette,
    required this.dark,
  });

  final CoverMotif motif;
  final _CoverPalette palette;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    final double s = math.min(w, h);
    final Rect bounds = Offset.zero & size;
    final Color ink = palette.foreground;
    final Color tone = palette.accent;

    // 纸面：同色系极轻的明暗变化（小封面上的微妙渐变，不是重紫大渐变）。
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            palette.background,
            Color.lerp(palette.background, palette.accent, 0.09)!,
          ],
        ).createShader(bounds),
    );

    // 书脊：左边一条半透明竖带 + 一道压线。
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w * 0.065, h),
      Paint()..color = ink.withValues(alpha: 0.10),
    );
    canvas.drawLine(
      Offset(w * 0.065, 0),
      Offset(w * 0.065, h),
      Paint()
        ..color = ink.withValues(alpha: 0.16)
        ..strokeWidth = math.max(0.6, s * 0.008),
    );

    // 内框线（小缩略图上省略，避免发糊）。
    if (s >= 30) {
      final double inset = s * 0.085;
      final RRect inner = RRect.fromRectAndRadius(
        Rect.fromLTWH(inset, inset, w - inset * 2, h - inset * 2),
        Radius.circular(s * 0.05),
      );
      canvas.drawRRect(
        inner,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.7, s * 0.010)
          ..color = ink.withValues(alpha: 0.22),
      );
    }

    final double sw = math.max(1.0, s * 0.024);
    final Paint outline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = sw
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = ink.withValues(alpha: 0.62);
    final Paint faint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = sw * 0.85
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = ink.withValues(alpha: 0.28);
    final Paint wash = Paint()..color = ink.withValues(alpha: 0.13);
    final Paint toneFill = Paint()..color = tone.withValues(alpha: 0.82);
    final Paint toneWash = Paint()..color = tone.withValues(alpha: 0.34);

    Offset p(double x, double y) => Offset(w * x, h * y);
    double r(double v) => s * v;

    void crescent(Offset center, double radius) {
      final Path outer = Path()
        ..addOval(Rect.fromCircle(center: center, radius: radius));
      final Path cut = Path()
        ..addOval(
          Rect.fromCircle(
            center: center + Offset(radius * 0.42, -radius * 0.30),
            radius: radius * 0.86,
          ),
        );
      final Path shape = Path.combine(PathOperation.difference, outer, cut);
      canvas.drawPath(shape, toneFill);
    }

    void star(Offset center, double radius, {Paint? paint}) {
      final Path path = Path()
        ..moveTo(center.dx, center.dy - radius)
        ..quadraticBezierTo(
          center.dx + radius * 0.16,
          center.dy - radius * 0.16,
          center.dx + radius,
          center.dy,
        )
        ..quadraticBezierTo(
          center.dx + radius * 0.16,
          center.dy + radius * 0.16,
          center.dx,
          center.dy + radius,
        )
        ..quadraticBezierTo(
          center.dx - radius * 0.16,
          center.dy + radius * 0.16,
          center.dx - radius,
          center.dy,
        )
        ..quadraticBezierTo(
          center.dx - radius * 0.16,
          center.dy - radius * 0.16,
          center.dx,
          center.dy - radius,
        )
        ..close();
      canvas.drawPath(path, paint ?? toneFill);
    }

    void wave(double y, {double x0 = 0.10, double x1 = 0.90, double amp = 0.035, Paint? paint}) {
      final Path path = Path()
        ..moveTo(w * x0, h * y)
        ..cubicTo(
          w * (x0 + (x1 - x0) * 0.22),
          h * (y - amp),
          w * (x0 + (x1 - x0) * 0.38),
          h * (y + amp),
          w * (x0 + (x1 - x0) * 0.50),
          h * y,
        )
        ..cubicTo(
          w * (x0 + (x1 - x0) * 0.62),
          h * (y - amp),
          w * (x0 + (x1 - x0) * 0.78),
          h * (y + amp),
          w * x1,
          h * y,
        );
      canvas.drawPath(path, paint ?? faint);
    }

    void leaf(Offset center, double width, double height, double angle, Paint paint) {
      canvas.save();
      canvas.translate(center.dx, center.dy);
      canvas.rotate(angle);
      canvas.drawOval(
        Rect.fromCenter(center: Offset.zero, width: width, height: height),
        paint,
      );
      canvas.restore();
    }

    void rainLines() {
      for (final List<double> item in <List<double>>[
        <double>[0.11, 0.20, 0.10],
        <double>[0.16, 0.26, 0.10],
        <double>[0.21, 0.32, 0.095],
        <double>[0.12, 0.43, 0.08],
      ]) {
        canvas.drawLine(
          p(item[0], item[1]),
          p(item[0] + item[2], item[1] + 0.10),
          faint,
        );
      }
    }

    switch (motif) {
      case CoverMotif.cat:
        // 右上：线描猫脸小徽记；左上：一条书签丝带；底部：压边横线。
        final Offset c = p(0.79, 0.17);
        final double face = r(0.062);
        final Path ears = Path()
          ..moveTo(c.dx - face * 0.92, c.dy - face * 0.42)
          ..lineTo(c.dx - face * 1.10, c.dy - face * 1.58)
          ..lineTo(c.dx - face * 0.16, c.dy - face * 0.98)
          ..moveTo(c.dx + face * 0.92, c.dy - face * 0.42)
          ..lineTo(c.dx + face * 1.10, c.dy - face * 1.58)
          ..lineTo(c.dx + face * 0.16, c.dy - face * 0.98);
        canvas.drawPath(ears, outline);
        canvas.drawCircle(c, face, outline);
        canvas.drawCircle(
          c + Offset(-face * 0.34, -face * 0.06),
          face * 0.14,
          Paint()..color = ink.withValues(alpha: 0.70),
        );
        canvas.drawCircle(
          c + Offset(face * 0.34, -face * 0.06),
          face * 0.14,
          Paint()..color = ink.withValues(alpha: 0.70),
        );
        for (final double dir in <double>[-1, 1]) {
          for (int i = 0; i < 2; i++) {
            canvas.drawLine(
              c + Offset(dir * face * 1.12, face * (0.18 + i * 0.26)),
              c + Offset(dir * face * 1.95, face * (0.08 + i * 0.34)),
              faint,
            );
          }
        }
        // 书签丝带。
        final Path ribbon = Path()
          ..moveTo(w * 0.11, h * 0.10)
          ..lineTo(w * 0.18, h * 0.10)
          ..lineTo(w * 0.18, h * 0.25)
          ..lineTo(w * 0.145, h * 0.215)
          ..lineTo(w * 0.11, h * 0.25)
          ..close();
        canvas.drawPath(ribbon, toneFill);
        canvas.drawLine(p(0.12, 0.88), p(0.88, 0.88), faint);

      case CoverMotif.rain:
        crescent(p(0.80, 0.17), r(0.115));
        rainLines();
        wave(0.84, x0: 0.10, x1: 0.90, amp: 0.030);
        wave(0.91, x0: 0.18, x1: 0.90, amp: 0.022, paint: faint);

      case CoverMotif.star:
        star(p(0.79, 0.18), r(0.125));
        star(p(0.15, 0.72), r(0.052), paint: Paint()..color = ink.withValues(alpha: 0.42));
        star(p(0.86, 0.80), r(0.032), paint: Paint()..color = ink.withValues(alpha: 0.34));
        canvas.drawCircle(p(0.86, 0.30), r(0.014), Paint()..color = ink.withValues(alpha: 0.45));
        canvas.drawCircle(p(0.12, 0.36), r(0.012), Paint()..color = ink.withValues(alpha: 0.35));
        wave(0.90, x0: 0.16, x1: 0.84, amp: 0.018, paint: faint);

      case CoverMotif.soda:
        canvas.drawLine(p(0.74, 0.10), p(0.86, 0.28), outline);
        canvas.drawLine(p(0.78, 0.10), p(0.90, 0.27), outline);
        canvas.drawCircle(p(0.16, 0.80), r(0.048), outline);
        canvas.drawCircle(p(0.25, 0.88), r(0.032), faint);
        canvas.drawCircle(p(0.84, 0.84), r(0.038), outline);
        canvas.drawCircle(p(0.89, 0.74), r(0.022), toneFill);
        canvas.drawCircle(p(0.10, 0.90), r(0.018), toneWash);
        wave(0.93, x0: 0.30, x1: 0.70, amp: 0.012, paint: faint);

      case CoverMotif.garden:
        // 右上：一枝叶子；左下：一朵小花；底部：花茎线。
        final Path stem = Path()
          ..moveTo(w * 0.88, h * 0.08)
          ..quadraticBezierTo(w * 0.80, h * 0.18, w * 0.72, h * 0.31);
        canvas.drawPath(stem, faint);
        leaf(p(0.80, 0.17), r(0.12), r(0.05), -0.72, toneWash);
        leaf(p(0.86, 0.25), r(0.10), r(0.042), 0.35, toneWash);
        final Offset flower = p(0.15, 0.79);
        for (int i = 0; i < 5; i++) {
          final double a = -math.pi / 2 + i * math.pi * 2 / 5;
          canvas.drawCircle(
            flower + Offset(math.cos(a), math.sin(a)) * r(0.052),
            r(0.038),
            toneWash,
          );
        }
        canvas.drawCircle(flower, r(0.030), toneFill);
        canvas.drawLine(p(0.15, 0.85), p(0.15, 0.92), faint);

      case CoverMotif.postman:
        // 左上云朵 + 右下纸飞机 / 虚线航迹。
        canvas.drawCircle(p(0.13, 0.21), r(0.070), wash);
        canvas.drawCircle(p(0.20, 0.17), r(0.092), wash);
        canvas.drawCircle(p(0.28, 0.21), r(0.066), wash);
        canvas.drawLine(p(0.10, 0.255), p(0.31, 0.255), faint);
        final Path plane = Path()
          ..moveTo(w * 0.66, h * 0.80)
          ..lineTo(w * 0.91, h * 0.70)
          ..lineTo(w * 0.80, h * 0.88)
          ..lineTo(w * 0.76, h * 0.80)
          ..close();
        canvas.drawPath(plane, toneWash);
        canvas.drawPath(plane, faint);
        canvas.drawLine(p(0.76, 0.80), p(0.91, 0.70), faint);
        for (int i = 0; i < 3; i++) {
          canvas.drawLine(
            p(0.44 + i * 0.06, 0.91 - i * 0.035),
            p(0.48 + i * 0.06, 0.885 - i * 0.035),
            faint,
          );
        }

      case CoverMotif.traveler:
        final Path peaks = Path()
          ..moveTo(w * 0.07, h * 0.88)
          ..lineTo(w * 0.29, h * 0.72)
          ..lineTo(w * 0.41, h * 0.82)
          ..lineTo(w * 0.62, h * 0.67)
          ..lineTo(w * 0.93, h * 0.88);
        final Path fillPeaks = Path.from(peaks)
          ..lineTo(w * 0.93, h * 0.90)
          ..lineTo(w * 0.07, h * 0.90)
          ..close();
        canvas.drawPath(fillPeaks, wash);
        canvas.drawPath(peaks, faint);
        star(p(0.80, 0.16), r(0.072));
        canvas.drawCircle(p(0.86, 0.34), r(0.012), Paint()..color = ink.withValues(alpha: 0.42));
        canvas.drawLine(p(0.10, 0.91), p(0.90, 0.91), faint);

      case CoverMotif.record:
        final Offset disc = p(0.22, 0.79);
        canvas.drawCircle(disc, r(0.135), wash);
        canvas.drawCircle(disc, r(0.135), faint);
        canvas.drawCircle(disc, r(0.094), faint);
        canvas.drawCircle(disc, r(0.040), toneFill);
        canvas.drawCircle(disc, r(0.014), Paint()..color = palette.background);
        final Path noteStem = Path()
          ..moveTo(w * 0.78, h * 0.14)
          ..lineTo(w * 0.78, h * 0.27);
        canvas.drawPath(noteStem, outline);
        canvas.drawCircle(p(0.735, 0.29), r(0.035), toneWash);
        canvas.drawLine(p(0.78, 0.14), p(0.88, 0.11), outline);
        canvas.drawLine(p(0.88, 0.11), p(0.88, 0.22), outline);

      case CoverMotif.plant:
        // 右上三片叶子；底部一只纸花盆的轮廓。
        leaf(p(0.82, 0.16), r(0.15), r(0.065), -0.62, toneWash);
        leaf(p(0.74, 0.25), r(0.12), r(0.055), 0.40, toneWash);
        leaf(p(0.89, 0.29), r(0.10), r(0.048), 1.15, toneWash);
        final Path pot = Path()
          ..moveTo(w * 0.10, h * 0.82)
          ..lineTo(w * 0.25, h * 0.82)
          ..lineTo(w * 0.225, h * 0.92)
          ..lineTo(w * 0.125, h * 0.92)
          ..close();
        canvas.drawPath(pot, faint);
        canvas.drawLine(p(0.095, 0.82), p(0.255, 0.82), outline);
        canvas.drawLine(p(0.175, 0.82), p(0.175, 0.73), faint);

      case CoverMotif.bread:
        canvas.drawOval(
          Rect.fromCenter(
            center: p(0.80, 0.19),
            width: r(0.23),
            height: r(0.14),
          ),
          toneWash,
        );
        canvas.drawOval(
          Rect.fromCenter(
            center: p(0.80, 0.19),
            width: r(0.23),
            height: r(0.14),
          ),
          faint,
        );
        for (int i = 0; i < 3; i++) {
          canvas.drawLine(
            p(0.735 + i * 0.045, 0.16),
            p(0.75 + i * 0.045, 0.22),
            faint,
          );
        }
        canvas.drawLine(p(0.12, 0.86), p(0.88, 0.86), faint);
        canvas.drawLine(p(0.21, 0.91), p(0.79, 0.91), faint);

      case CoverMotif.sea:
        final Offset sun = p(0.80, 0.18);
        canvas.drawCircle(sun, r(0.080), toneWash);
        canvas.drawCircle(sun, r(0.080), faint);
        wave(0.82, x0: 0.10, x1: 0.90, amp: 0.034);
        wave(0.88, x0: 0.16, x1: 0.90, amp: 0.028, paint: faint);
        canvas.drawArc(
          Rect.fromCircle(center: p(0.16, 0.27), radius: r(0.032)),
          math.pi * 1.1,
          math.pi * 0.55,
          false,
          faint,
        );
        canvas.drawArc(
          Rect.fromCircle(center: p(0.27, 0.21), radius: r(0.024)),
          math.pi * 1.1,
          math.pi * 0.55,
          false,
          faint,
        );

      case CoverMotif.moon:
        crescent(p(0.80, 0.19), r(0.135));
        star(p(0.16, 0.67), r(0.052), paint: Paint()..color = ink.withValues(alpha: 0.42));
        star(p(0.86, 0.78), r(0.032), paint: Paint()..color = ink.withValues(alpha: 0.36));
        canvas.drawCircle(p(0.13, 0.32), r(0.013), Paint()..color = ink.withValues(alpha: 0.42));
        wave(0.91, x0: 0.16, x1: 0.86, amp: 0.016, paint: faint);

      case CoverMotif.train:
        crescent(p(0.81, 0.17), r(0.100));
        for (int i = 0; i < 3; i++) {
          final double x = 0.12 + i * 0.27;
          final RRect window = RRect.fromRectAndRadius(
            Rect.fromLTWH(w * x, h * 0.77, w * 0.20, h * 0.075),
            Radius.circular(r(0.022)),
          );
          canvas.drawRRect(window, faint);
        }
        canvas.drawLine(p(0.09, 0.895), p(0.91, 0.895), outline);
        canvas.drawLine(p(0.09, 0.935), p(0.91, 0.935), faint);
        canvas.drawLine(p(0.62, 0.80), p(0.62, 0.86), faint);

      case CoverMotif.bookshop:
        // 底部一排书脊（不同高度、深浅交替），上面垂下一枚小圆灯。
        final List<double> heights = <double>[0.14, 0.18, 0.12, 0.16, 0.13, 0.17];
        double x = 0.10;
        for (int i = 0; i < heights.length; i++) {
          final double bw = w * 0.10;
          final double top = h * (0.90 - heights[i]);
          final Rect rect = Rect.fromLTWH(w * x, top, w * bw * 0.86, h * heights[i]);
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, Radius.circular(r(0.012))),
            i.isEven ? wash : toneWash,
          );
          canvas.drawLine(
            Offset(rect.left, rect.top + r(0.035)),
            Offset(rect.right, rect.top + r(0.035)),
            faint,
          );
          x += 0.135;
        }
        canvas.drawLine(p(0.08, 0.905), p(0.92, 0.905), outline);
        canvas.drawLine(p(0.79, 0.08), p(0.79, 0.16), faint);
        canvas.drawCircle(p(0.79, 0.185), r(0.042), toneWash);
        canvas.drawCircle(p(0.79, 0.185), r(0.042), faint);

      case CoverMotif.letter:
        final Rect envelope = Rect.fromLTWH(w * 0.66, h * 0.11, w * 0.24, h * 0.15);
        canvas.drawRect(envelope, wash);
        canvas.drawRect(envelope, faint);
        final Path flap = Path()
          ..moveTo(envelope.left, envelope.top)
          ..lineTo(envelope.center.dx, envelope.top + envelope.height * 0.60)
          ..lineTo(envelope.right, envelope.top);
        canvas.drawPath(flap, faint);
        canvas.drawCircle(p(0.16, 0.80), r(0.072), faint);
        canvas.drawCircle(p(0.16, 0.80), r(0.042), faint);
        canvas.drawLine(p(0.15, 0.80), p(0.17, 0.80), faint);
        canvas.drawLine(p(0.09, 0.92), p(0.44, 0.92), faint);
        canvas.drawLine(p(0.09, 0.955), p(0.32, 0.955), faint);

      case CoverMotif.lamplight:
        canvas.drawLine(p(0.80, 0.06), p(0.80, 0.17), outline);
        final Path shade = Path()
          ..moveTo(w * 0.745, h * 0.17)
          ..lineTo(w * 0.855, h * 0.17)
          ..lineTo(w * 0.90, h * 0.29)
          ..lineTo(w * 0.70, h * 0.29)
          ..close();
        canvas.drawPath(shade, toneWash);
        canvas.drawPath(shade, outline);
        canvas.drawOval(
          Rect.fromCenter(center: p(0.80, 0.36), width: r(0.30), height: r(0.075)),
          toneWash,
        );
        canvas.drawLine(p(0.11, 0.88), p(0.89, 0.88), faint);
        canvas.drawLine(p(0.20, 0.93), p(0.80, 0.93), faint);

      case CoverMotif.sky:
        canvas.drawCircle(p(0.15, 0.19), r(0.064), wash);
        canvas.drawCircle(p(0.22, 0.15), r(0.085), wash);
        canvas.drawCircle(p(0.30, 0.19), r(0.062), wash);
        final Offset sun = p(0.80, 0.18);
        canvas.drawCircle(sun, r(0.072), toneWash);
        canvas.drawCircle(sun, r(0.072), faint);
        for (int i = 0; i < 8; i++) {
          final double a = i * math.pi / 4;
          canvas.drawLine(
            sun + Offset(math.cos(a), math.sin(a)) * r(0.10),
            sun + Offset(math.cos(a), math.sin(a)) * r(0.135),
            faint,
          );
        }
        wave(0.86, x0: 0.10, x1: 0.90, amp: 0.022, paint: faint);
        canvas.drawLine(p(0.16, 0.92), p(0.84, 0.92), faint);
    }
  }

  @override
  bool shouldRepaint(covariant _CoverPainter oldDelegate) =>
      oldDelegate.motif != motif ||
      oldDelegate.palette != palette ||
      oldDelegate.dark != dark;
}

/// 封面叠片：三张小封面像一叠「藏书票 / 书页」错落成书堆。
///
/// 只接受当前档位的可见条目（调用方先经过 [ShareList.visibleItems]），
/// 因此全年龄档不会从这里露出任何 R18 封面。所有封面由 [CoverArt] 自绘。
class CoverDeck extends StatelessWidget {
  const CoverDeck({
    super.key,
    required this.items,
    this.width = 88,
    this.semanticLabel,
  });

  /// 当前档位可见的条目；至少 1 条。为空时退化为一张空白纸卡。
  final List<ShareItem> items;

  /// 书堆整体宽（高度 = 宽 × 1.227）。
  final double width;

  final String? semanticLabel;

  static double heightFor(double width) => width * 108 / 88;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final double scale = width / 88;
    final double height = heightFor(width);

    if (items.isEmpty) {
      return Semantics(
        label: semanticLabel ?? '空白封面',
        image: true,
        child: Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10 * scale),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Icon(
            Icons.menu_book_outlined,
            size: 28 * scale,
            color: cs.onSurfaceVariant,
          ),
        ),
      );
    }

    final List<ShareItem> deck = <ShareItem>[
      for (int i = 0; i < 3; i++) items[i % items.length],
    ];
    final String defaultLabel =
        '封面叠片：${deck.map((ShareItem e) => e.title).toSet().join('、')}';

    Widget tile({
      required ShareItem item,
      required double left,
      required double top,
      required double coverWidth,
      required double angle,
    }) {
      final double coverHeight = coverWidth * 1.30;
      final double frame = 2.0 * scale;
      return Positioned(
        left: left,
        top: top,
        child: Transform.rotate(
          angle: angle,
          alignment: Alignment.bottomCenter,
          child: Container(
            padding: EdgeInsets.all(frame),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLowest,
              borderRadius: BorderRadius.circular(9.5 * scale),
              border: Border.all(
                color: cs.outlineVariant.withValues(alpha: 0.9),
                width: 0.7,
              ),
            ),
            child: CoverArt(
              motif: item.motif,
              glyph: coverGlyphFor(item.title),
              width: coverWidth,
              height: coverHeight,
              borderRadius: 6.5 * scale,
            ),
          ),
        ),
      );
    }

    return Semantics(
      label: semanticLabel ?? defaultLabel,
      image: true,
      child: ExcludeSemantics(
        child: SizedBox(
          width: width,
          height: height,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              // 后片 → 中片 → 前片。
              tile(
                item: deck[2],
                left: 22 * scale,
                top: 0,
                coverWidth: 60 * scale,
                angle: 0.115,
              ),
              tile(
                item: deck[1],
                left: 10 * scale,
                top: 6 * scale,
                coverWidth: 63 * scale,
                angle: 0.052,
              ),
              tile(
                item: deck[0],
                left: 0,
                top: 15 * scale,
                coverWidth: 67 * scale,
                angle: 0,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 作者头像：圆形底 + 昵称首字。底色按 [AuthorTint] 映射到 ColorScheme 容器色。
class AuthorAvatar extends StatelessWidget {
  const AuthorAvatar({
    super.key,
    required this.author,
    this.size = 20,
  });

  final ShareAuthor author;
  final double size;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final (Color background, Color foreground) = switch (author.tint) {
      AuthorTint.plum => (cs.primaryContainer, cs.onPrimaryContainer),
      AuthorTint.lilac => (cs.secondaryContainer, cs.onSecondaryContainer),
      AuthorTint.clay => (cs.tertiaryContainer, cs.onTertiaryContainer),
      AuthorTint.ink => (cs.surfaceContainerHighest, cs.onSurfaceVariant),
    };
    final String initial = author.nickname.isEmpty
        ? '书'
        : String.fromCharCode(author.nickname.runes.first);
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: background,
          shape: BoxShape.circle,
        ),
        child: Text(
          initial,
          maxLines: 1,
          style: (theme.textTheme.labelSmall ?? const TextStyle()).copyWith(
            fontSize: size * 0.50,
            fontWeight: FontWeight.w700,
            height: 1.0,
            color: foreground,
          ),
        ),
      ),
    );
  }
}
