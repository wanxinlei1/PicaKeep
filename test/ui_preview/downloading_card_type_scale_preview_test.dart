/// 「下载管理器卡片 · 进度文案字号」6 档对比 PNG 预览生成器。
///
/// ## 生成
///
/// ```text
/// flutter test test/ui_preview/downloading_card_type_scale_preview_test.dart \
///   --dart-define=DOWNLOADING_CARD_TYPE_SCALE_PREVIEW=true \
///   --plain-name 'renders downloading card type scale preview'
/// ```
///
/// 输出：`build/downloading-card-type-scale-preview.png`
/// （逻辑画布 390 × 1160，`pixelRatio: 2` → 780 × 2320 像素）。
///
/// 不带 `DOWNLOADING_CARD_TYPE_SCALE_PREVIEW` 时该测试直接返回，不产生图片，
/// 也不影响普通 `flutter test`。
///
/// ## 这张图是什么
///
/// 6 张**真实组件**的管理器卡片纵向排列，只有「进度文案字号」这一项在变：
/// `8.2`（现状）／`9`／`10`／`11`／`12`／`13`。其余全部照抄生产结构 ——
/// `ComicSelectionFrame(selected: true, radius: 16, margin 2/4)` 包
/// `ClipRRect(16)` → `SizedBox(height: 160)` → `Row(stretch)` →
/// `Expanded(DownloadedComicTile(详细档))` + 50 宽操作区；
/// `footer` 是本预览自建的进度区（来源标 10pt → 4dp → 进度文案 → 4dp →
/// `PkProgressBar(value: 0.4)`）。
///
/// 卡片里的标题/作者/tag/type/size 走管理器真实值：作者空、tag 空、
/// `type: null`、`size` 空 —— A. 这样卡片就是管理器现状的样子，不会用
/// 假字段把布局撑成收藏夹卡片。
///
/// ## 封面
///
/// 用 `dart:ui` 现场画一张 2×3 的渐变 PNG 交给 `Image.memory` 拉伸，
/// **不联网**、不读磁盘图片。
///
/// ## 中文字体
///
/// 默认读取本机 `C:/Windows/Fonts/msyh.ttc`；换机器时用
/// `--dart-define=DOWNLOADING_CARD_TYPE_SCALE_PREVIEW_FONT=<中文 .ttf/.ttc>`。
/// 字体缺失会直接失败，不会悄悄输出一张缺字图。
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/progress_bar.dart';

/// 未传开关时测试只返回，避免普通 `flutter test` 产生副作用。
const bool _previewEnabled = bool.fromEnvironment(
  'DOWNLOADING_CARD_TYPE_SCALE_PREVIEW',
);

/// 中文字体：默认 Windows 微软雅黑。
const String _cjkFontPath = String.fromEnvironment(
  'DOWNLOADING_CARD_TYPE_SCALE_PREVIEW_FONT',
  defaultValue: 'C:/Windows/Fonts/msyh.ttc',
);

const double _canvasWidth = 390;
const double _pixelRatio = 2;
const String _previewFileName =
    'build/downloading-card-type-scale-preview.png';

// ── 6 档字号 ────────────────────────────────────────────────────────────

/// 待比较的档位：现状 8.2 与 9…13。
const List<double> _typeScaleSteps = <double>[8.2, 9, 10, 11, 12, 13];

/// 档位数字本身的文案：`8.2`／`9`／`10`…
///
/// 不能用 `'$size'`：`double` 的 `toString()` 会把 9 写成 `9.0`，而图上要的
/// 是 `9`／`10`…；只有 8.2 这种真小数才保留小数位。
String _stepText(double size) =>
    size == size.roundToDouble() ? size.toStringAsFixed(0) : size.toString();

/// 档位标注文案（第一档额外标「现状」）。
String _stepLabel(double size) => size == _typeScaleSteps.first
    ? '${_stepText(size)}（现状）'
    : _stepText(size);

/// 进度文案内容：与 `_DownloadingTile._progressText()` 的输出同构。
const String _progressText = '已下载 18/198 · 0 B/s';

/// 来源标文案（`downloadTypeDisplayName(DownloadType.ehentai)`）。
const String _sourceText = 'E-Hentai';

/// 每张卡高 160 + 卡间 20；顶部再留 80 给档位标注与说明。
const double _cardHeight = 160;
const double _cardStride = _cardHeight + 20;

/// 档位标注行的高度（占在 20 的卡间距里，不额外加高）。
const double _labelHeight = 16;

const double _canvasHeight = 6 * _cardStride + 80;

/// 卡片左右各 4 的选中框外 margin（与 `kComicSelectionFrameMargin` 一致）。
const double _frameMarginHorizontal = 4;

/// 详细档卡片内边距（`comic_tile.dart` 的 `16, 8, 24, 8`）。
const double _tilePaddingRight = 24;

/// 右侧操作区宽度（`downloading_page.dart` 的 `SizedBox(width: 50)`）。
const double _actionAreaWidth = 50;

// ── 字体 ────────────────────────────────────────────────────────────────

/// 加载中文字体；缺失时明确失败，绝不输出缺字预览。
Future<void> _loadCjkFont() async {
  final file = File(_cjkFontPath);
  if (!file.existsSync()) {
    throw StateError(
      '预览中文字体不存在：$_cjkFontPath。'
      '请用 --dart-define=DOWNLOADING_CARD_TYPE_SCALE_PREVIEW_FONT='
      '<本机存在的中文 .ttf/.ttc> 指定字体后重跑。',
    );
  }
  final bytes = await file.readAsBytes();
  final loader = FontLoader('PreviewCjk')
    ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
  await loader.load();
}

/// Material 图标字体必须显式加载，否则操作区图标会变成空心方框。
Future<void> _loadMaterialIconsFont() async {
  final data = await rootBundle.load('fonts/MaterialIcons-Regular.otf');
  final loader = FontLoader('MaterialIcons')
    ..addFont(Future<ByteData>.value(data));
  await loader.load();
}

Future<void> _loadPreviewFonts() async {
  await _loadCjkFont();
  await _loadMaterialIconsFont();
}

// ── 本地封面（不联网）──────────────────────────────────────────────────

/// 现场画一张小尺寸渐变 PNG；由 `Image.memory` 拉伸成封面槽位。
///
/// 只有 2×3 像素：卡片封面槽位是 `BoxFit.cover`，放大后就是一块干净的
/// 紫→蓝渐变，足以看出"这是封面、不是破图方框"，又不带任何业务图片。
Future<Uint8List> _placeholderCoverPng() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const rect = Rect.fromLTWH(0, 0, 2, 3);
  canvas.drawRect(
    rect,
    Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF6750A4), Color(0xFF4A6FA5)],
      ).createShader(rect),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(2, 3);
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  if (byteData == null) {
    throw StateError('占位封面 PNG 编码失败：toByteData 返回 null');
  }
  return byteData.buffer.asUint8List();
}

// ── 进度区（本预览自建，字号参数化）──────────────────────────────────────

/// 与 `downloading_page.dart` 的 `_buildProgressArea` 同构，只把字号变成参数。
///
/// 生产里这段字号写死 `8.2`；预览改的是**同一个位置**的字号，因此这里必须是
/// 独立 widget 而不是给生产代码加参数（本任务明确不改 `lib/`）。
class _ProgressArea extends StatelessWidget {
  const _ProgressArea({required this.fontSize});

  /// 进度文案字号 —— 6 档里本卡的那一档。
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        // 来源标：右对齐（`Row(mainAxisAlignment: end)`），视觉与生产
        // `_SourceBadge` 一致 —— 10pt / 5,1,5,2 / tertiaryContainer / 圆角 8。
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(5, 1, 5, 2),
              decoration: BoxDecoration(
                color: colorScheme.tertiaryContainer,
                borderRadius: const BorderRadius.all(Radius.circular(8)),
              ),
              child: Text(
                _sourceText,
                style: TextStyle(
                  fontSize: 10,
                  color: colorScheme.onTertiaryContainer,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          _progressText,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: fontSize,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 4),
        const PkProgressBar(value: 0.4),
      ],
    );
  }
}

// ── 单张卡（真实组件组合）──────────────────────────────────────────────────

/// 管理器卡片的真实骨架：选中框 → 圆角裁切 → 定高 Row → 详细档卡片 + 操作区。
class _ManagerCard extends StatelessWidget {
  const _ManagerCard({
    required this.fontSize,
    required this.coverBytes,
    required this.cardKey,
    required this.coverKey,
  });

  final double fontSize;
  final Uint8List coverBytes;
  final Key cardKey;
  final Key coverKey;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ComicSelectionFrame(
      selected: true,
      radius: kComicSelectionFrameRadius,
      // 框外 margin 竖 2 / 横 4，与生产一致。
      margin: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
      child: ClipRRect(
        key: cardKey,
        borderRadius:
            const BorderRadius.all(Radius.circular(kComicSelectionFrameRadius)),
        child: SizedBox(
          height: _cardHeight,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: DownloadedComicTile(
                  // 管理器真实数据：只有标题/章节，作者/tag/来源角标都不存在。
                  name: '深海图书馆的午后借阅记录与那些未曾归还的书页',
                  author: '',
                  tag: const <String>[],
                  type: null,
                  size: '',
                  imagePath: File(''),
                  imageProvider: MemoryImage(coverBytes),
                  coverKey: coverKey,
                  // `settings[44]` 若选简略档也不能丢标题/进度区。
                  forceDetailedMode: true,
                  maxTagRows: 2,
                  // 每卡查询成本：跳过收藏流与阅读历史查询。
                  isFavoriteOverride: false,
                  readingHistoryOverride: null,
                  onTap: () {},
                  onLongTap: () {},
                  onSecondaryTap: (_) {},
                  footer: _ProgressArea(fontSize: fontSize),
                ),
              ),
              // 操作区：暂停/置顶（非多选态），50 宽与生产一致。
              SizedBox(
                width: 50,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        Icons.pause_circle_outline,
                        size: 22,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      onPressed: () {},
                    ),
                    IconButton(
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        Icons.vertical_align_top,
                        size: 22,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      onPressed: () {},
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一档 = 左侧档位标注 + 卡片。
class _StepRow extends StatelessWidget {
  const _StepRow({
    required this.index,
    required this.fontSize,
    required this.coverBytes,
    required this.isCurrent,
  });

  final int index;
  final double fontSize;
  final Uint8List coverBytes;
  final bool isCurrent;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: _cardStride,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 标注行**定高**：不定高会把下面的 `Expanded` 挤掉几 dp，卡片就不是
          // 160 了（`Expanded` 给的是紧约束，多 1dp 就少 1dp 卡高）。
          SizedBox(
            height: _labelHeight,
            child: Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: isCurrent
                          ? colorScheme.primary
                          : colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _stepLabel(fontSize),
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: isCurrent
                            ? colorScheme.onPrimary
                            : colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '进度文案 ${_stepText(fontSize)}pt',
                    style: TextStyle(
                      fontSize: 9.5,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          // 剩下的 164 = 卡 160 + 选中框外 margin 竖 2+2。
          Expanded(
            child: _ManagerCard(
              fontSize: fontSize,
              coverBytes: coverBytes,
              cardKey: ValueKey('preview-card-$index'),
              coverKey: ValueKey('preview-cover-$index'),
            ),
          ),
        ],
      ),
    );
  }
}

/// 画布顶部说明条：不是业务页面的一部分，只标注这是 synthetic 预览。
class _PreviewHeader extends StatelessWidget {
  const _PreviewHeader();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      color: const Color(0xFFF3EDF7),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '下载管理器 · 进度文案字号 6 档对比',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: Color(0xFF1D1B20),
            ),
          ),
          SizedBox(height: 2),
          Text(
            '真实组件：ComicSelectionFrame(选中) + DownloadedComicTile(详细档) + '
            'PkProgressBar；仅「已下载 18/198 · 0 B/s」字号在变',
            style: TextStyle(
              fontSize: 10,
              height: 1.3,
              color: Color(0xFF49454F),
            ),
          ),
        ],
      ),
    );
  }
}

void main() {
  testWidgets('renders downloading card type scale preview', (tester) async {
    if (!_previewEnabled) {
      return;
    }

    tester.view.physicalSize =
        const Size(_canvasWidth * _pixelRatio, _canvasHeight * _pixelRatio);
    tester.view.devicePixelRatio = _pixelRatio;
    addTearDown(tester.view.reset);

    // 文件读取、字体加载、图片编码都是真实异步，必须在 runAsync 内完成。
    late Uint8List coverBytes;
    await tester.runAsync(() async {
      await _loadPreviewFonts();
      coverBytes = await _placeholderCoverPng();
    });

    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          useMaterial3: true,
          colorSchemeSeed: const Color(0xFF6750A4),
          fontFamily: 'PreviewCjk',
        ),
        home: MediaQuery.withClampedTextScaling(
          minScaleFactor: 1,
          maxScaleFactor: 1,
          child: RepaintBoundary(
            key: boundaryKey,
            // 必须是 Material 而不是裸 ColoredBox：卡片里 `DownloadedComicTile`
            // 自带 `InkWell`、操作区是 `IconButton`，两者都要找最近的 Material
            // 祖先（否则 "No Material widget found"）。顺带也让 Text 拿到
            // 主题的 DefaultTextStyle 而不是测试用的红字下划线 fallback。
            child: Material(
              color: const Color(0xFFFEF7FF),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const _PreviewHeader(),
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        children: [
                          for (var i = 0; i < _typeScaleSteps.length; i++)
                            _StepRow(
                              index: i,
                              fontSize: _typeScaleSteps[i],
                              coverBytes: coverBytes,
                              isCurrent: i == 0,
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 封面是 MemoryImage：解码是真异步，先在 runAsync 里预热。
    await tester.runAsync(() async {
      for (final element in find.byType(Image).evaluate()) {
        final image = element.widget as Image;
        await precacheImage(image.image, element);
      }
    });
    await tester.pumpAndSettle();

    // 出图前的守卫：6 张卡都在、封面没退化成破图、进度文案全部渲染成功。
    expect(find.byType(DownloadedComicTile), findsNWidgets(6));
    expect(find.byType(ComicSelectionFrame), findsNWidgets(6));
    expect(find.byType(PkProgressBar), findsNWidgets(6));
    expect(find.text(_progressText), findsNWidgets(6));
    expect(find.text(_sourceText), findsNWidgets(6));
    expect(
      find.byIcon(Icons.image_not_supported),
      findsNothing,
      reason: '占位封面没被解码，预览会只剩破图图标',
    );
    expect(tester.takeException(), isNull);

    // 几何守卫：卡必须真的是 160 高、间距 20，且来源标贴着描述区右缘。
    const cardWidth = _canvasWidth - _frameMarginHorizontal * 2;
    Rect? previousCard;
    for (var i = 0; i < _typeScaleSteps.length; i++) {
      final card = tester.getRect(find.byKey(ValueKey('preview-card-$i')));
      expect(card.height, moreOrLessEquals(_cardHeight, epsilon: 0.01),
          reason: '第 $i 张卡不是 160 高（标注行挤掉了卡片高度）');
      expect(card.width, moreOrLessEquals(cardWidth, epsilon: 0.01),
          reason: '第 $i 张卡宽度不对（选中框外 margin 应为左右各 4）');
      if (previousCard != null) {
        expect(card.top - previousCard.bottom,
            moreOrLessEquals(20, epsilon: 0.01),
            reason: '相邻两张卡之间的间距不是 20');
      }
      previousCard = card;

      // 来源标右对齐：文字右缘 = 卡右缘 − 操作区 50 − 卡片右内边距 24 −
      // 来源标自身右 padding 5。
      final badge = tester.getRect(find.text(_sourceText).at(i));
      expect(
        badge.right,
        moreOrLessEquals(
          card.right - _actionAreaWidth - _tilePaddingRight - 5,
          epsilon: 0.6,
        ),
        reason: '第 $i 张卡的来源标没有右对齐（应贴描述区右缘）',
      );
    }

    // 6 档必须真的落到 Text 上，而且视觉上逐档变大 —— 否则这张图就只是在
    // 画 6 张一模一样的卡。
    final progressTexts = find.text(_progressText);
    final renderedSizes = tester
        .widgetList<Text>(progressTexts)
        .map((text) => text.style?.fontSize)
        .toList(growable: false);
    expect(renderedSizes, _typeScaleSteps,
        reason: '进度文案字号必须按档位递增，且顺序与图上标注一致');

    var previousHeight = 0.0;
    var firstHeight = 0.0;
    var lastHeight = 0.0;
    for (var i = 0; i < _typeScaleSteps.length; i++) {
      final height = tester.getRect(progressTexts.at(i)).height;
      if (i == 0) firstHeight = height;
      expect(height, greaterThan(previousHeight),
          reason: '第 ${_stepText(_typeScaleSteps[i])}pt 档的行高没有比上一档更大');
      previousHeight = height;
      lastHeight = height;
    }
    expect(lastHeight - firstHeight, greaterThan(4),
        reason: '13pt 与 8.2pt 的行高差太小，6 档在图上会看不出差别');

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
      await output.writeAsBytes(byteData.buffer.asUint8List());
      // ignore: avoid_print
      print(
        '[preview] 已写出 ${output.absolute.path}'
        '（逻辑 ${_canvasWidth.toInt()}×${_canvasHeight.toInt()}，'
        'pixelRatio $_pixelRatio，实际 $pixelWidth×$pixelHeight 像素）',
      );
    });
  });
}
