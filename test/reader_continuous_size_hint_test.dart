import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/scrollable_list/src/item_positions_listener.dart';
import 'package:picakeep/components/scrollable_list/src/scrollable_positioned_list.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;

// 053: a continuous page rebuilt above the viewport used to lay out at a
// placeholder height first and shrink a frame later. The forward sliver keeps
// that page's offset, so every visible page moved up and upward drags
// snapped back. A session size hint lays it out at its real height at once.
//
// Single-track reader: the surviving ReaderOriginalPageImage owns the hint
// contract (sizeHint in, onSourceSize out) over an ordinary SDK provider. The
// preview/whole dispatcher that used to sit above it is gone, so this file
// asserts the geometry on the surviving widget itself.
//
// The placeholder ratio belongs to that surviving renderer, not to the deleted
// edit-mode page: ReaderOriginalPageImage sizes an unresolved continuous page
// at 1.45w (the ratio the preview renderer already used), where the retired
// ReaderPageImage used 1.4w. The assertions below therefore pin 1.45, and the
// point of the test — a remembered page must not start shorter than its real
// height — is unchanged.

/// A decodable PNG of exactly [width]x[height]: the SDK reports that source
/// size through onSourceSize.
Uint8List _png(int width, int height) {
  final image = img.Image(width: width, height: height)
    ..clear(img.ColorRgb8(20, 100, 180));
  return Uint8List.fromList(img.encodePng(image));
}

const _width = 300.0;

Widget _page(ImageProvider Function() load,
        {Size? hint, ValueChanged<Size>? onSize}) =>
    MaterialApp(
        home: Align(
            alignment: Alignment.topLeft,
            child: reader.ReaderOriginalPageImage(
                resourceKey: 'hint',
                continuousWidth: _width,
                sizeHint: hint,
                onSourceSize: onSize,
                loadProvider: (_) async => load())));

double _height(WidgetTester tester) => tester
    .getSize(find.byType(reader.ReaderOriginalPageImage))
    .height;

/// Drives real SDK codec work (MemoryImage) without a fake clock deadlock.
Future<void> _settleRealIo(WidgetTester tester, {int rounds = 40}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 16));
  }
}
/// Mimics a continuous reader page: unknown pages start at a placeholder height
/// and settle a frame later; with [useHints] a rebuilt page starts at its
/// remembered size. The placeholder ratio only has to match the renderer under
/// test (1.45w), since this fake never decodes anything.
class _FakePage extends StatefulWidget {
  const _FakePage(this.index, this.hints, this.useHints, {super.key});
  final int index;
  final Map<int, double> hints;
  final bool useHints;
  @override
  State<_FakePage> createState() => _FakePageState();
}

class _FakePageState extends State<_FakePage> {
  static const width = 400.0, real = 0.7 * width;
  late double height =
      (widget.useHints ? widget.hints[widget.index] : null) ?? 1.4 * width;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => height = real);
      widget.hints[widget.index] = real;
    });
  }

  @override
  Widget build(BuildContext context) =>
      SizedBox(width: width, height: height, child: Text('p${widget.index}'));
}

void main() {
  testWidgets('size hint lays a continuous page out at its real height',
      (tester) async {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    await tester.pumpWidget(_page(() => MemoryImage(_png(1, 1))));
    await tester.pump();
    expect(_height(tester), closeTo(_width * 1.45, 0.01),
        reason: 'an unknown page keeps the 1.45 placeholder');

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
        _page(() => MemoryImage(_png(1, 1)), hint: const Size(400, 300)));
    await tester.pump();
    expect(_height(tester), closeTo(_width * 300 / 400, 0.01),
        reason: 'a remembered page is laid out at its real height first');
  });

  testWidgets('resolved source size is reported for later rebuilds',
      (tester) async {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    final reported = <Size>[];
    await tester.pumpWidget(
        _page(() => MemoryImage(_png(400, 600)), onSize: reported.add));
    await _settleRealIo(tester, rounds: 8);
    expect(reported, isNotEmpty,
        reason: 'the SDK decoded frame reports its true source size');
    expect(reported.last, const Size(400, 600));
    await _settleRealIo(tester, rounds: 4);
    expect(_height(tester), closeTo(_width * 600 / 400, 0.01),
        reason: 'a reported source size lays the page out at its real height');
  });

  Future<List<double>> dragUp(WidgetTester tester, bool useHints) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final hints = <int, double>{};
    final positions = ItemPositionsListener.create();
    final controller = ScrollController();
    await tester.pumpWidget(MaterialApp(
        home: ScrollablePositionedList.builder(
            itemCount: 60,
            scrollController: controller,
            itemPositionsListener: positions,
            physics: const ClampingScrollPhysics(),
            itemBuilder: (_, i) =>
                _FakePage(i, hints, useHints, key: ValueKey(i)))));
    await tester.pump();
    // Read down far enough that the first pages leave the cache extent.
    for (var i = 0; i < 30; i++) {
      controller.jumpTo(controller.offset + 200);
      await tester.pump();
      await tester.pump();
    }
    double anchorTop(int index) =>
        tester.getTopLeft(find.text('p$index')).dy;
    final anchor = positions.itemPositions.value
        .reduce((a, b) => a.index < b.index ? a : b)
        .index + 1;
    var previous = anchorTop(anchor);
    final steps = <double>[];
    final gesture = await tester.startGesture(const Offset(200, 300));
    for (var i = 0; i < 40; i++) {
      await gesture.moveBy(const Offset(0, 20));
      await tester.pump();
      await tester.pump();
      if (find.text('p$anchor').evaluate().isEmpty) break;
      final top = anchorTop(anchor);
      steps.add(top - previous);
      previous = top;
    }
    await gesture.up();
    await tester.pumpAndSettle();
    return steps;
  }

  testWidgets('upward drag without hints is pushed back by shrinking pages',
      (tester) async {
    final steps = await dragUp(tester, false);
    expect(steps.any((d) => d < 0), isTrue,
        reason: 'baseline: the snap-back mechanism reproduces');
  });

  testWidgets('upward drag with hints moves content with the finger',
      (tester) async {
    final steps = await dragUp(tester, true);
    expect(steps, isNotEmpty);
    expect(steps.every((d) => d >= 0), isTrue,
        reason: 'no visible page moves against the finger: $steps');
  });
}
