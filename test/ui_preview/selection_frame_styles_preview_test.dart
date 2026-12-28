/// 「已下载 / 下载管理器」多选选中框的**统一方案预览**生成器。
///
/// ## 生成
///
/// ```text
/// flutter test test/ui_preview/selection_frame_styles_preview_test.dart \
///   --dart-define=SELECTION_FRAME_PREVIEW=true \
///   --plain-name "renders selection frame styles preview"
/// ```
///
/// 输出：`build/selection-frame-styles-preview.png`
/// （逻辑画布 390 × 内容高度，`pixelRatio: 2`）。
///
/// 不带 `SELECTION_FRAME_PREVIEW` 时测试直接返回，不产生图片。
///
/// ## 这张图是什么、不是什么
///
/// - **是**：Flutter 真实布局 + 真实文字/图标字体光栅化出的对照图；
///   每一条选中层参数（留白、圆角、描边、填充、渐变、阴影）都逐项抄自
///   `local_favorites.dart`、`download_page.dart`、
///   `downloading/downloading_page.dart` 的现行代码。
/// - **不是**：完整页面截图。卡片内容（封面、标题、标签、进度）是按真实卡片
///   布局参数重建的**样式示意**，避免预览测试去连接本地库 / 收藏数据库。
///   图上已明确标注「样式示意，常量来自真实代码」。
///
/// ## 图的结构（3 组，不是候选菜单）
///
/// 1. 收藏夹基准（现状即目标）；
/// 2. 已下载：现状 → 拟改；
/// 3. 下载管理器：现状 → 拟改。
///
/// 每个变体都画**两张上下相邻的选中卡**（网格 stride 相接），右侧标尺是两框
/// 外沿的实际间距，用来判断「框会不会相接 / 间距是否与收藏夹一致」：
/// 收藏夹 4、已下载现状 10、已下载拟改 4、管理器现状 16、管理器拟改 4。
///
/// 拟改只有一套：外边距 2/4（框外）、框**贴卡片外沿**（radius 16，与卡片同心）、
/// 细边 1.2 @75%、浅填充 primary .14、无阴影、无渐变。
/// 收藏夹与已下载的内容卡片本来就是同一个 `DownloadedComicTile` 详细档；
/// 拟改把已下载的 3px 内缩去掉，管理器直接复用同一个详细档、只多一条进度条。
///
/// 注意：图上的作者/标签/id/日期是**字段齐全**的排版示意。管理器真实数据只有
/// 标题、章节、进度；`DownloadedComicTile` 的 `author`/`tag`/`descriptionLeading`
/// 都是可空参数，落地时取不到就不渲染，卡片骨架不变。
///
/// ## 进度条设计（待落地）
///
/// - 4dp 高、两端全圆角（胶囊），primary 填充 / `#E7E0EC` 底；
/// - 文案在上：「已下载 x/y · 速度」；
/// - **视觉进度采用指数平滑追赶真实值**（ease-out 风格），不把实际字节比例
///   直接线性映射到条长：`p_display += α · (p_real − p_display)`，`α ≈ 0.12–0.18`；
///   收尾强制到 100%，避免 99% 卡顿；总大小未知时用循环扫动，不显示假进度。
///   详见 `docs/UI设计规范-选中框与进度条.md` 3.2。
///
/// ## 中文字体
///
/// 默认读取本机 `C:/Windows/Fonts/msyh.ttc`；换机器时用
/// `--dart-define=SELECTION_FRAME_PREVIEW_FONT=<已有中文 .ttf/.ttc>`。
/// 字体缺失会直接失败，不会悄悄输出缺字图。
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 未传开关时测试只返回，避免普通 `flutter test` 产生副作用。
const bool _previewEnabled = bool.fromEnvironment('SELECTION_FRAME_PREVIEW');

/// 中文字体：默认 Windows 微软雅黑。
const String _cjkFontPath = String.fromEnvironment(
  'SELECTION_FRAME_PREVIEW_FONT',
  defaultValue: 'C:/Windows/Fonts/msyh.ttc',
);

const double _canvasWidth = 390;
const double _pixelRatio = 2;
const String _previewFileName = 'build/selection-frame-styles-preview.png';

// ── 真实主题色（M3 基线紫，与 055 预览一致）─────────────────────────────
const Color _primary = Color(0xFF6750A4);
const Color _canvasColor = Color(0xFFEFE7F5);
const Color _panelColor = Color(0xFFFFFFFF);
const Color _stageColor = Color(0xFFF7F2FA);
const Color _ink = Color(0xFF1D1B20);
const Color _ink2 = Color(0xFF49454F);
const Color _ink3 = Color(0xFF79747E);
const Color _line = Color(0xFFE9DFF2);

TextStyle _t(
  double size, {
  FontWeight? weight,
  Color? color,
  double? height,
}) =>
    TextStyle(
      fontFamily: 'PreviewCjk',
      fontSize: size,
      fontWeight: weight,
      color: color ?? _ink,
      height: height,
    );

// ── 字体 ────────────────────────────────────────────────────────────────

/// 加载中文字体；缺失时明确失败，绝不输出缺字预览。
Future<void> _loadCjkFont() async {
  final file = File(_cjkFontPath);
  if (!file.existsSync()) {
    throw StateError(
      '预览中文字体不存在：$_cjkFontPath。'
      '请用 --dart-define=SELECTION_FRAME_PREVIEW_FONT='
      '<本机存在的中文 .ttf/.ttc> 指定字体后重跑。',
    );
  }
  final bytes = await file.readAsBytes();
  final loader = FontLoader('PreviewCjk')
    ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
  await loader.load();
}

/// Material 图标字体必须显式加载，否则卡片图标会变成空心方框。
Future<void> _loadMaterialIconsFont() async {
  ByteData? data;
  for (final key in const <String>[
    'fonts/MaterialIcons-Regular.otf',
    'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
    'build/flutter_assets/fonts/MaterialIcons-Regular.otf',
  ]) {
    try {
      data = await rootBundle.load(key);
      break;
    } catch (_) {
      // 仅尝试下一个候选路径；全部失败时在下面统一报错。
    }
  }
  if (data == null) {
    throw StateError('预览 Material 图标字体加载失败，拒绝输出方框图标。');
  }
  await (FontLoader('MaterialIcons')..addFont(Future<ByteData>.value(data)))
      .load();
}

Future<void> _loadPreviewFonts() async {
  await _loadCjkFont();
  await _loadMaterialIconsFont();
}

// ── 封面示意（真实 Canvas 绘制，不依赖图片文件）─────────────────────────

class _CoverPainter extends CustomPainter {
  const _CoverPainter({required this.colors, required this.radius});

  final List<Color> colors;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    canvas.save();
    canvas.clipRRect(rrect);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
        ).createShader(rect),
    );

    // 两条柔和的斜向高光，避免整块纯色看起来像占位图。
    final band = Paint()..color = Colors.white.withValues(alpha: 0.10);
    canvas.save();
    canvas.translate(size.width * 0.62, 0);
    canvas.rotate(-0.32);
    canvas.drawRect(Rect.fromLTWH(-8, -30, 12, size.height + 60), band);
    canvas.drawRect(Rect.fromLTWH(10, -30, 4, size.height + 60), band);
    canvas.restore();

    // 底部压暗，模拟真实封面的标题压层。
    final bottomRect = Rect.fromLTWH(
      0,
      size.height * 0.55,
      size.width,
      size.height * 0.45,
    );
    canvas.drawRect(
      bottomRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.transparent,
            Colors.black.withValues(alpha: 0.24),
          ],
        ).createShader(bottomRect),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _CoverPainter oldDelegate) =>
      oldDelegate.colors != colors || oldDelegate.radius != radius;
}

class _CoverArt extends StatelessWidget {
  const _CoverArt({
    required this.colors,
    required this.icon,
    this.radius = 8,
    this.iconSize = 20,
  });

  final List<Color> colors;
  final IconData icon;
  final double radius;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        CustomPaint(
          painter: _CoverPainter(colors: colors, radius: radius),
        ),
        Center(
          child: Icon(
            icon,
            size: iconSize,
            color: Colors.white.withValues(alpha: 0.72),
          ),
        ),
      ],
    );
  }
}

// ── 小标签 / 角标 / 状态胶囊 ────────────────────────────────────────────

class _TagChip extends StatelessWidget {
  const _TagChip(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: const Color(0xFFEDE7F6),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        maxLines: 1,
        style: _t(7.8, color: _ink2, height: 1.2),
      ),
    );
  }
}

class _DownloadedBadge extends StatelessWidget {
  const _DownloadedBadge();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: const Color(0xFFEADDFF),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        '已下载',
        maxLines: 1,
        style: _t(7.8, weight: FontWeight.w500, color: const Color(0xFF21005D)),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.text,
    required this.background,
    required this.foreground,
  });

  final String text;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        maxLines: 1,
        style: _t(
          8.2,
          weight: FontWeight.w600,
          color: foreground,
          height: 1.15,
        ),
      ),
    );
  }
}

// ── 内容示意：收藏夹 / 已下载共用的「详细档」整行 ─────────────────────

const String _comicTitleA = '深海图书馆的午后借阅记录与那些未归还的书页';
const String _comicTitleB = '旧书店二楼的光与影，以及借阅卡上的名字';
const String _comicAuthor = '林晚舟 · 短篇合集';
const List<String> _comicTags = <String>['剧情', '日常', '黑白'];

const String _managerTitleA = '雨夜车站的最后一班列车与站台上的旧报纸';
const String _managerTitleB = '清晨港口的最后一班渡轮与候船室里的旧车票';

const List<Color> _coverWarm = <Color>[
  Color(0xFF3B2A5B),
  Color(0xFF7E5AA8),
  Color(0xFFC9A6E8),
];
const List<Color> _coverCool = <Color>[
  Color(0xFF1F3B52),
  Color(0xFF4C7C9E),
  Color(0xFFA9CDE4),
];

/// 收藏夹 / 已下载共用：`DownloadedComicTile` 详细档整行
/// （封面 + 标题 + 作者 + 标签 + 来源 id + 日期 + 已下载角标）。
///
/// 透明底：真机上这两个页面都没有白色卡片面，选中底色由外框的 `.14` 填充提供。
/// 下载管理器拟改也复用这一行，只在底部多一段「进度文案 + 4dp 全圆角进度条」
/// （`_RoundedProgress.height = 4`；这里原写 6dp 属笔误，065 R22 一并订正）。
/// 真实实现用生产 `PkProgressBar`（066），本预览仍用私有 `_RoundedProgress` 示意，
/// 改接留 P1。
class _ComicRow extends StatelessWidget {
  const _ComicRow({
    required this.title,
    required this.coverColors,
    required this.id,
    required this.date,
    this.progress,
    this.progressText,
  });

  final String title;
  final List<Color> coverColors;
  final String id;
  final String date;
  final double? progress;
  final String? progressText;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final coverWidth = math.max(44.0, (constraints.maxHeight - 16) * 0.68);
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 24, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: coverWidth,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: _CoverArt(
                    colors: coverColors,
                    icon: Icons.auto_stories,
                    iconSize: 20,
                  ),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: _t(11.5, weight: FontWeight.w600, height: 1.2),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _comicAuthor,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _t(8.4, color: _ink2),
                    ),
                    const SizedBox(height: 3),
                    Wrap(
                      spacing: 4,
                      runSpacing: 2,
                      children: [
                        for (final tag in _comicTags) _TagChip(tag),
                      ],
                    ),
                    const Spacer(),
                    Text(
                      id,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _t(10, weight: FontWeight.w600),
                    ),
                    const SizedBox(height: 1),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            date,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _t(7.8, color: _ink3),
                          ),
                        ),
                        const SizedBox(width: 4),
                        const _DownloadedBadge(),
                      ],
                    ),
                    if (progressText != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        progressText!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _t(8.2, color: _ink2),
                      ),
                    ],
                    if (progress != null) ...[
                      const SizedBox(height: 3),
                      _RoundedProgress(value: progress!),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 进度条设计：4dp 高、两端全圆角的胶囊条。
///
/// 不用 `LinearProgressIndicator`：它的填充是矩形，末端会露直角；这里用两条
/// 全圆角矩形叠出来，填充的右端同样是圆角。
class _RoundedProgress extends StatelessWidget {
  const _RoundedProgress({required this.value});

  final double value;

  static const double height = 4;

  @override
  Widget build(BuildContext context) {
    final v = value < 0 ? 0.0 : (value > 1 ? 1.0 : value);
    return LayoutBuilder(
      builder: (context, constraints) {
        return SizedBox(
          height: height,
          child: Stack(
            children: [
              Container(
                decoration: BoxDecoration(
                  color: const Color(0xFFE7E0EC),
                  borderRadius: BorderRadius.circular(height / 2),
                ),
              ),
              Container(
                width: constraints.maxWidth * v,
                decoration: BoxDecoration(
                  color: _primary,
                  borderRadius: BorderRadius.circular(height / 2),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 下载管理器**现状**整行：封面贴左/上/下，标题 + 章节 + 进度文案 + 贴底进度条。
///
/// 拟改不再用这一行：它复用 [ComicRow] 同源的详细档，只多一条进度条。
class _ManagerRow extends StatelessWidget {
  const _ManagerRow({required this.title, required this.chapter});

  final String title;
  final String chapter;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(
          width: 74,
          child: _CoverArt(
            colors: [Color(0xFF5B2340), Color(0xFFB05A57), Color(0xFFE6A06F)],
            icon: Icons.menu_book,
            radius: 0,
            iconSize: 22,
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: _t(11.5, weight: FontWeight.w500, height: 1.25),
                ),
                const SizedBox(height: 2),
                Text(
                  chapter,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _t(8.6, color: _primary),
                ),
                const Spacer(),
                Text(
                  '已下载 9/10 · 800.00 KB/s',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _t(8.2, color: _ink2),
                ),
                const SizedBox(height: 3),
                const LinearProgressIndicator(
                  value: 0.68,
                  minHeight: 3,
                  backgroundColor: Color(0xFFE7E0EC),
                  color: _primary,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// ── 双卡舞台：每组两张相邻选中卡 + 框间距标尺 ───────────────────────────

/// 预览画布里的「一屏」：宽 350，模拟 390 手机去掉面板内边距后的可用宽度。
const double _stageWidth = 350;

/// 单元格宽 330：真机 390 宽、单列、左右各 4 的网格留白折算后的近似值。
const double _cellWidth = 330;

const double _comicCellHeight = 112;
const double _managerCellHeight = 128;
const double _managerProposedCellHeight = 144;
const double _comicStageHeight = _comicCellHeight * 2 + 8;
const double _managerStageHeight = _managerCellHeight * 2 + 8;
const double _managerProposedStageHeight = _managerProposedCellHeight * 2 + 8;

/// 两张卡上下相接（网格 stride），可见间距完全由「内边距 + 框内缩/外扩」决定。
class _PairStage extends StatelessWidget {
  const _PairStage({
    required this.height,
    required this.cellHeight,
    required this.frameInsetH,
    required this.frameInsetV,
    required this.gapLabel,
    required this.first,
    required this.second,
  });

  final double height;
  final double cellHeight;
  final double frameInsetH;
  final double frameInsetV;
  final String gapLabel;
  final Widget first;
  final Widget second;

  @override
  Widget build(BuildContext context) {
    const left = 10.0;
    final frameRight = left + _cellWidth - frameInsetH;
    final gapTop = 4 + cellHeight - frameInsetV;
    final gapBottom = 4 + cellHeight + frameInsetV;
    return SizedBox(
      width: _stageWidth,
      height: height,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: left,
            top: 4,
            width: _cellWidth,
            height: cellHeight,
            child: first,
          ),
          Positioned(
            left: left,
            top: 4 + cellHeight,
            width: _cellWidth,
            height: cellHeight,
            child: second,
          ),
          // 框间距标尺：一条竖线正好跨过两框外沿之间的空隙，数字写在右侧。
          Positioned(
            left: frameRight + 4,
            top: gapTop,
            width: 2,
            height: gapBottom - gapTop,
            child: const CustomPaint(
              painter: _GapBracketPainter(color: _ink3),
            ),
          ),
          Positioned(
            left: frameRight + 7,
            top: (gapTop + gapBottom) / 2 - 3.5,
            child: Text(gapLabel, style: _t(7, color: _ink2, height: 1)),
          ),
        ],
      ),
    );
  }
}

class _GapBracketPainter extends CustomPainter {
  const _GapBracketPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 0.8
      ..style = PaintingStyle.stroke;
    // 只画一条竖线：两端与两张卡的框外沿对齐，数字写在右侧。
    canvas.drawLine(Offset.zero, Offset(0, size.height), paint);
  }

  @override
  bool shouldRepaint(covariant _GapBracketPainter oldDelegate) =>
      oldDelegate.color != color;
}

// ── 五个变体的单元格 ───────────────────────────────────────────────────

Widget _comicContent({required bool second}) {
  return _ComicRow(
    title: second ? _comicTitleB : _comicTitleA,
    coverColors: second ? _coverCool : _coverWarm,
    id: second ? 'jm213946' : 'jm1020570',
    date: second
        ? '2026-04-04 11:19:59 | 禁漫'
        : '2026-03-15 21:59:46 | 禁漫',
  );
}

/// 收藏夹基准：框在 4/2 margin 盒上（radius 12），内容直接铺满框内。
Widget _favoriteCell({required bool second}) {
  return Stack(
    children: [
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _primary.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: _comicContent(second: second),
      ),
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(
              color: _primary.withValues(alpha: 0.75),
              width: 1.2,
            ),
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
    ],
  );
}

/// 已下载现状：2 列表内边距 + 3 内缩、13 圆角、1.6 全色边、.22 填充、未裁剪渐变。
Widget _downloadedCurrentCell({required bool second}) {
  return Stack(
    children: [
      Positioned(
        left: 2,
        top: 2,
        right: 2,
        bottom: 2,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: Stack(
            fit: StackFit.expand,
            children: [
              _comicContent(second: second),
              Positioned(
                left: 3,
                top: 3,
                right: 3,
                bottom: 3,
                child: IgnorePointer(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: _primary.withValues(alpha: 0.22),
                          borderRadius: BorderRadius.circular(13),
                        ),
                      ),
                      // 与真实代码同构：渐变子层没有 borderRadius、也不 clip。
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              _primary.withValues(alpha: 0.14),
                              _primary.withValues(alpha: 0.28),
                            ],
                          ),
                        ),
                      ),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          border: Border.all(color: _primary, width: 1.6),
                          borderRadius: BorderRadius.circular(13),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ],
  );
}

/// 已下载拟改：框**直接贴卡片外沿**（4/2 margin 盒、radius 16，与卡片同心），
/// 填充 .14 铺满整卡、无渐变、无投影；2/4 是框外的外边距，不是框与卡片的内缝。
Widget _downloadedProposedCell({required bool second}) {
  return Stack(
    children: [
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _primary.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(16),
          ),
        ),
      ),
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: _comicContent(second: second),
      ),
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(
              color: _primary.withValues(alpha: 0.75),
              width: 1.2,
            ),
            borderRadius: BorderRadius.circular(16),
          ),
        ),
      ),
    ],
  );
}

/// 下载管理器现状：整卡 0 内缩、16 圆角、1.6 全色边、.22 填充、渐变。
Widget _managerCurrentCell({required bool second}) {
  return Stack(
    children: [
      Positioned(
        left: 12,
        top: 8,
        right: 12,
        bottom: 8,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: Stack(
            fit: StackFit.expand,
            children: [
              _ManagerRow(
                title: second ? _managerTitleB : _managerTitleA,
                chapter: second ? '第 3/18 章：03' : '第 11/44 章：11',
              ),
              IgnorePointer(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: _primary.withValues(alpha: 0.22),
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            _primary.withValues(alpha: 0.14),
                            _primary.withValues(alpha: 0.28),
                          ],
                        ),
                      ),
                    ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border.all(color: _primary, width: 1.6),
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ],
  );
}

/// 下载管理器拟改：直接复用收藏夹 / 已下载同源的 `DownloadedComicTile` 详细档
/// （[_ComicRow]），只为管理器多一条下载进度条；外边距 2/4，框贴卡片外沿（radius 16），
/// 填充 .14、无渐变、无投影。
Widget _managerProposedCell({required bool second}) {
  return Stack(
    children: [
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _primary.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(16),
          ),
        ),
      ),
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: _ComicRow(
            title: second ? _managerTitleB : _managerTitleA,
            coverColors: second ? _coverCool : _coverWarm,
            id: second ? 'jm213946' : 'jm1020570',
            date: second
                ? '2026-04-04 11:19:59 | 禁漫'
                : '2026-03-15 21:59:46 | 禁漫',
            progress: second ? 0.32 : 0.6,
            progressText: second
                ? '已下载 2/10 · 320 KB/s'
                : '已下载 6/10 · 640 KB/s',
          ),
        ),      ),
      Positioned(
        left: 4,
        top: 2,
        right: 4,
        bottom: 2,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(
              color: _primary.withValues(alpha: 0.75),
              width: 1.2,
            ),
            borderRadius: BorderRadius.circular(16),
          ),
        ),
      ),
    ],
  );
}

// ── 五个变体的双卡舞台 ─────────────────────────────────────────────────

class _FavoritesPair extends StatelessWidget {
  const _FavoritesPair();

  @override
  Widget build(BuildContext context) {
    return _PairStage(
      height: _comicStageHeight,
      cellHeight: _comicCellHeight,
      frameInsetH: 4,
      frameInsetV: 2,
      gapLabel: '4',
      first: _favoriteCell(second: false),
      second: _favoriteCell(second: true),
    );
  }
}

class _DownloadedCurrentPair extends StatelessWidget {
  const _DownloadedCurrentPair();

  @override
  Widget build(BuildContext context) {
    return _PairStage(
      height: _comicStageHeight,
      cellHeight: _comicCellHeight,
      frameInsetH: 5,
      frameInsetV: 5,
      gapLabel: '10',
      first: _downloadedCurrentCell(second: false),
      second: _downloadedCurrentCell(second: true),
    );
  }
}

class _DownloadedProposedPair extends StatelessWidget {
  const _DownloadedProposedPair();

  @override
  Widget build(BuildContext context) {
    return _PairStage(
      height: _comicStageHeight,
      cellHeight: _comicCellHeight,
      frameInsetH: 4,
      frameInsetV: 2,
      gapLabel: '4',
      first: _downloadedProposedCell(second: false),
      second: _downloadedProposedCell(second: true),
    );
  }
}

class _ManagerCurrentPair extends StatelessWidget {
  const _ManagerCurrentPair();

  @override
  Widget build(BuildContext context) {
    return _PairStage(
      height: _managerStageHeight,
      cellHeight: _managerCellHeight,
      frameInsetH: 12,
      frameInsetV: 8,
      gapLabel: '16',
      first: _managerCurrentCell(second: false),
      second: _managerCurrentCell(second: true),
    );
  }
}

class _ManagerProposedPair extends StatelessWidget {
  const _ManagerProposedPair();

  @override
  Widget build(BuildContext context) {
    return _PairStage(
      height: _managerProposedStageHeight,
      cellHeight: _managerProposedCellHeight,
      frameInsetH: 4,
      frameInsetV: 2,
      gapLabel: '4',
      first: _managerProposedCell(second: false),
      second: _managerProposedCell(second: true),
    );
  }
}

// ── 组 / 行 / 页眉 / 页脚 ──────────────────────────────────────────────

class _CompareRow extends StatelessWidget {
  const _CompareRow({
    required this.status,
    required this.statusBackground,
    required this.statusForeground,
    required this.params,
    required this.stage,
    required this.stageHeight,
    this.note,
  });

  final String status;
  final Color statusBackground;
  final Color statusForeground;
  final List<String> params;
  final Widget stage;
  final double stageHeight;
  final String? note;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _StatusPill(
              text: status,
              background: statusBackground,
              foreground: statusForeground,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final line in params)
                    Text(
                      line,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _t(9, color: _ink2, height: 1.35),
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        Container(
          height: stageHeight,
          width: double.infinity,
          decoration: BoxDecoration(
            color: _stageColor,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Center(child: stage),
        ),
        if (note != null) ...[
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(Icons.info_outline, size: 11, color: _ink3),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  note!,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: _t(8.2, color: _ink3, height: 1.4),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _Group extends StatelessWidget {
  const _Group({
    required this.index,
    required this.title,
    required this.tag,
    required this.children,
  });

  final int index;
  final String title;
  final String tag;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 5, 8, 5),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: _panelColor,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _line, width: 1),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 20,
                height: 20,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: _primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '$index',
                  maxLines: 1,
                  style: _t(10.5, weight: FontWeight.w700, color: _primary),
                ),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _t(13.5, weight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: 6),
              _StatusPill(
                text: tag,
                background: const Color(0xFFEADDFF),
                foreground: const Color(0xFF21005D),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: _panelColor,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: _primary,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Icon(
                  Icons.crop_square,
                  size: 15,
                  color: Colors.white,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  'PicaKeep · 选中框统一方案预览',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _t(15.5, weight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '基准＝收藏夹；已下载与下载管理器各一组「现状 → 拟改」，每组两张相邻选中卡，'
            '右侧标尺＝两框外沿间距。',
            maxLines: 2,
            style: _t(10, color: _ink2, height: 1.35),
          ),
          const SizedBox(height: 4),
          Text(
            '样式示意：卡片按真实布局常量重建，非整页截图；选中层参数逐项取自真实代码，间距按页面真实内边距折算。',
            maxLines: 2,
            style: _t(9, color: _ink3, height: 1.35),
          ),
        ],
      ),
    );
  }
}

class _Footer extends StatelessWidget {
  const _Footer();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '生成器：test/ui_preview/selection_frame_styles_preview_test.dart',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _t(8.2, color: _ink3),
          ),
          const SizedBox(height: 2),
          Text(
            '390 逻辑宽 · pixelRatio 2 · 进度条：4dp 两端全圆角；显示进度=指数平滑追赶 + ease-out 收尾。',
            maxLines: 2,
            style: _t(8.2, color: _ink3, height: 1.35),
          ),
          const SizedBox(height: 2),
          Text(
            '仅用于视觉定档；未改生产代码 / 055 测试 / 计划，未提交 git。',
            maxLines: 2,
            style: _t(8.2, color: _ink3, height: 1.35),
          ),
        ],
      ),
    );
  }
}

// ── 组图 ────────────────────────────────────────────────────────────────

Widget _buildPreview() {
  const currentBg = Color(0xFFE8DEF8);
  const currentFg = Color(0xFF1D192B);
  const baselineBg = Color(0xFFE8DEF8);
  const baselineFg = Color(0xFF1D192B);
  const proposedBg = _primary;
  const proposedFg = Colors.white;

  return const Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _Header(),
      _Group(
        index: 1,
        title: '收藏夹 · 基准（现状即目标）',
        tag: '基准',
        children: [
          _CompareRow(
            status: '基准',
            statusBackground: baselineBg,
            statusForeground: baselineFg,
            params: [
              'margin 2/4（框外） · radius 12 · border 1.2 @75%',
              'fill primary .14 · 框间距 4 · 无渐变/投影',
            ],
            stage: _FavoritesPair(),
            stageHeight: _comicStageHeight,
            note: '两张相邻选中卡：框间距 4dp（margin 2+2），与真机收藏夹一致；'
                '收藏夹与已下载同源（DownloadedComicTile 详细档），都没有白卡面，'
                '选中底色就是框内的 .14 填充。',
          ),
        ],
      ),
      _Group(
        index: 2,
        title: '已下载 · 现状 → 拟改',
        tag: '同一套参数',
        children: [
          _CompareRow(
            status: '现状',
            statusBackground: currentBg,
            statusForeground: currentFg,
            params: [
              'gap 3（内缩） · radius 13 · border 1.6 · fill .22',
              '框间距 10（3+2+2+3） · gradient .14→.28',
            ],
            stage: _DownloadedCurrentPair(),
            stageHeight: _comicStageHeight,
            note: '3px 内缩 + 2px 列表内边距：两框相距 10dp，框外还留 3dp 未着色边；'
                '1.6 全色描边 + .22 填充 + 未裁剪渐变在 13 圆角外溢出方角，四角发脏——'
                '这就是“多出来的阴影”。',
          ),
          SizedBox(height: 12),
          _CompareRow(
            status: '拟改',
            statusBackground: proposedBg,
            statusForeground: proposedFg,
            params: [
              '外边距 2/4 · 框贴卡边 · radius 16 · border 1.2 @75%',
              '框间距 4 · 卡间距 4 · fill .14 · 无阴影/渐变',
            ],
            stage: _DownloadedProposedPair(),
            stageHeight: _comicStageHeight,
            note: '框直接贴卡片外沿，与收藏夹一致（不再留 2/4 内缝）；2/4 是框外的外边距，'
                '所以两框相距 4、两卡也相距 4，卡片不再被框线切到。',
          ),
        ],
      ),
      _Group(
        index: 3,
        title: '下载管理器 · 现状 → 拟改',
        tag: '同一套参数',
        children: [
          _CompareRow(
            status: '现状',
            statusBackground: currentBg,
            statusForeground: currentFg,
            params: [
              'gap 0（整卡） · radius 16 · border 1.6 · fill .22',
              '框间距 16（列表边距 8+8） · gradient .14→.28',
            ],
            stage: _ManagerCurrentPair(),
            stageHeight: _managerStageHeight,
            note: '0 内缩：框线与卡片外轮廓逐像素重合，封面左/上/下与底部进度条都被 1.6px '
                '框线压住、框内零留白；渐变方角被外层 16 圆角裁掉，填充一直铺到圆角切口。',
          ),
          SizedBox(height: 12),
          _CompareRow(
            status: '拟改',
            statusBackground: proposedBg,
            statusForeground: proposedFg,
            params: [
              '外边距 2/4 · 框贴卡边 · radius 16 · border 1.2 @75%',
              '框间距 4 · fill .14 · 复用 DownloadedComicTile',
            ],
            stage: _ManagerProposedPair(),
            stageHeight: _managerProposedStageHeight,
            note: '框贴卡边、外边距 2/4，框间距 16 → 4，与收藏夹一致；卡片复用同源详细档，'
                '底部进度条为「文案 + 4dp 两端全圆角」，显示进度按指数平滑追赶真实值、ease-out 收尾。',
          ),
        ],
      ),
      _Footer(),
    ],
  );
}

void main() {
  testWidgets('renders selection frame styles preview', (tester) async {
    if (!_previewEnabled) {
      return;
    }

    tester.view.physicalSize = const Size(
      _canvasWidth * _pixelRatio,
      2400 * _pixelRatio,
    );
    tester.view.devicePixelRatio = _pixelRatio;
    addTearDown(tester.view.reset);

    // 字体读取与加载必须在 runAsync 内完成；fakeAsync 里真实 IO 会挂住。
    await tester.runAsync(_loadPreviewFonts);

    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          useMaterial3: true,
          colorScheme: ColorScheme.fromSeed(seedColor: _primary),
          fontFamily: 'PreviewCjk',
          scaffoldBackgroundColor: _canvasColor,
        ),
        home: MediaQuery.withClampedTextScaling(
          minScaleFactor: 1,
          maxScaleFactor: 1,
          child: Material(
            color: _canvasColor,
            child: Align(
              alignment: Alignment.topCenter,
              child: RepaintBoundary(
                key: boundaryKey,
                child: SizedBox(
                  width: _canvasWidth,
                  child: ColoredBox(
                    color: _canvasColor,
                    child: _buildPreview(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '准备工作出现异常（字体/布局/溢出）',
    );

    await tester.runAsync(() async {
      final boundary = boundaryKey.currentContext!.findRenderObject()!
          as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: _pixelRatio);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      final pixelWidth = image.width;
      final pixelHeight = image.height;
      image.dispose();
      if (byteData == null) {
        throw StateError('PNG 导出失败：toByteData 返回 null');
      }
      final output = File(_previewFileName);
      await output.parent.create(recursive: true);
      await output.writeAsBytes(
        byteData.buffer.asUint8List(
          byteData.offsetInBytes,
          byteData.lengthInBytes,
        ),
      );
      // ignore: avoid_print
      print(
        '[preview] 已写出 ${output.absolute.path}'
        '（逻辑 $_canvasWidth × ${(pixelHeight / _pixelRatio).round()}，'
        'pixelRatio $_pixelRatio，实际 $pixelWidth×$pixelHeight 像素）',
      );
    });

    expect(tester.takeException(), isNull);
  });
}
