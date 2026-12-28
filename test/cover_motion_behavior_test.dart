import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_spec.dart';
import 'package:picakeep/foundation/cover_motion/cover_ready_transition.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';

void main() {
  setUp(CoverMotionPageHost.debugClearPlayedMemory);
  const settings = CoverMotionSettings.defaults;

  Widget host({required Widget child, Object? itemScopeKey}) {
    return MaterialApp(
      home: CoverMotionPageHost(
        settings: settings,
        itemScopeKey: itemScopeKey,
        child: child,
      ),
    );
  }

  Finder item(int index) => find.byKey(ValueKey('motion-item-$index'));

  double opacityOf(WidgetTester tester, Finder child) {
    final opacities = find.ancestor(of: child, matching: find.byType(Opacity));
    return opacities.evaluate().isEmpty
        ? 1
        : tester.widget<Opacity>(opacities.first).opacity;
  }

  testWidgets('新滚入列表视口的卡片开始入场', (tester) async {
    await tester.pumpWidget(host(
      itemScopeKey: 'items-a',
      child: Center(
        child: SizedBox(
          height: 100,
          child: ListView.builder(
            itemExtent: 50,
            cacheExtent: 250,
            itemCount: 8,
            itemBuilder: (context, index) => CoverMotionEntrance(
              itemId: 'item-$index',
              variant: CoverMotionVariant.v3ScaleFade,
              child: SizedBox(
                key: ValueKey('motion-item-$index'),
                height: 50,
                child: const ColoredBox(color: Colors.red),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    expect(opacityOf(tester, item(0)), 1);
    expect(item(2), findsNothing);

    await tester.drag(find.byType(ListView), const Offset(0, -60));
    await tester.pump();
    expect(item(2), findsOneWidget);
    expect(opacityOf(tester, item(2)), lessThan(1));
    await tester.pumpAndSettle();
    expect(opacityOf(tester, item(2)), 1);
  });

  testWidgets('disableAnimations 直接落到入场终态', (tester) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: host(
          itemScopeKey: 'reduce-motion',
          child: const Center(
            child: CoverMotionEntrance(
              itemId: 'reduced',
              variant: CoverMotionVariant.v3ScaleFade,
              child: SizedBox(
                key: ValueKey('motion-item-reduced'),
                width: 80,
                height: 50,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(opacityOf(tester, find.byKey(const ValueKey('motion-item-reduced'))),
        1);
  });

  testWidgets('itemScopeKey 变化后同一 State 允许重新入场', (tester) async {
    Widget page(Object scopeKey) => host(
          itemScopeKey: scopeKey,
          child: const Center(
            child: CoverMotionEntrance(
              itemId: 'same-item',
              variant: CoverMotionVariant.v3ScaleFade,
              child: SizedBox(
                key: ValueKey('motion-item-same'),
                width: 80,
                height: 50,
              ),
            ),
          ),
        );

    await tester.pumpWidget(page('scope-a'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      opacityOf(tester, find.byKey(const ValueKey('motion-item-same'))),
      1,
    );

    await tester.pumpWidget(page('scope-b'));
    await tester.pump();
    expect(
      opacityOf(tester, find.byKey(const ValueKey('motion-item-same'))),
      lessThan(1),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      opacityOf(tester, find.byKey(const ValueKey('motion-item-same'))),
      1,
    );
  });

  testWidgets('宿主 State 重建后同一页面实例的已显示卡不重播', (tester) async {
    Widget page({required Object owner, required int generation}) => MaterialApp(
          home: CoverMotionPageHost(
            // 每次 generation 换 key → 宿主 State 被销毁重建，模拟整页刷新。
            key: ValueKey('host-$generation'),
            settings: settings,
            suppressInitialEntrance: false,
            playedMemoryOwner: owner,
            itemScopeKey: 'stable-scope',
            child: const Center(
              child: CoverMotionEntrance(
                itemId: 'stable-item',
                variant: CoverMotionVariant.v3ScaleFade,
                child: SizedBox(
                  key: ValueKey('motion-item-stable'),
                  width: 80,
                  height: 50,
                ),
              ),
            ),
          ),
        );

    final owner = Object();
    const target = ValueKey('motion-item-stable');
    await tester.pumpWidget(page(owner: owner, generation: 0));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(opacityOf(tester, find.byKey(target)), 1);

    await tester.pumpWidget(page(owner: owner, generation: 1));
    await tester.pump();
    expect(opacityOf(tester, find.byKey(target)), 1,
        reason: '同一页面实例的宿主重建必须沿用已播记录，不得重播入场');

    // 新页面实例（退出再进）：允许重新播一次首屏入场。
    await tester.pumpWidget(page(owner: Object(), generation: 2));
    await tester.pump();
    expect(opacityOf(tester, find.byKey(target)), lessThan(1),
        reason: '新页面实例应播一次入场');
  });

  testWidgets('ready overlay 在底层图片上保持不透明占位', (tester) async {
    final provider = MemoryImage(
      // 1x1 transparent PNG; the test checks the handoff layer structure.
      Uint8List.fromList(<int>[
        0x89,
        0x50,
        0x4e,
        0x47,
        0x0d,
        0x0a,
        0x1a,
        0x0a,
        0x00,
        0x00,
        0x00,
        0x0d,
        0x49,
        0x48,
        0x44,
        0x52,
        0x00,
        0x00,
        0x00,
        0x01,
        0x00,
        0x00,
        0x00,
        0x01,
        0x08,
        0x06,
        0x00,
        0x00,
        0x00,
        0x1f,
        0x15,
        0xc4,
        0x89,
        0x00,
        0x00,
        0x00,
        0x0d,
        0x49,
        0x44,
        0x41,
        0x54,
        0x08,
        0xd7,
        0x63,
        0x60,
        0x60,
        0x60,
        0x00,
        0x00,
        0x00,
        0x04,
        0x00,
        0x01,
        0x27,
        0x34,
        0x27,
        0x9a,
        0x00,
        0x00,
        0x00,
        0x00,
        0x49,
        0x45,
        0x4e,
        0x44,
        0xae,
        0x42,
        0x60,
        0x82,
      ]),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 80,
          height: 50,
          child: Stack(
            children: [
              const ColoredBox(color: Colors.blue),
              CoverMotionReadyOverlay(
                imageProvider: provider,
                placeholder: const SizedBox.shrink(),
                variant: LoadTransitionVariant.r5RiseUp,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final overlay = find.byType(CoverMotionReadyOverlay);
    expect(
      find.descendant(of: overlay, matching: find.byType(ColoredBox)),
      findsOneWidget,
    );
  });

  for (final isEntrance in [true, false]) {
    testWidgets('${isEntrance ? 'V3' : 'R5'} 在一个变换节点内保留原动效轨迹', (tester) async {
      const boxKey = ValueKey('motion-layout');
      const childKey = ValueKey('motion-content');
      const child = ColoredBox(key: childKey, color: Colors.green);
      final motion = isEntrance
          ? const CoverMotionEntrance(
              itemId: 'transform-probe',
              variant: CoverMotionVariant.v3ScaleFade,
              child: child,
            )
          : CoverMotionReadyOverlay(
              imageProvider: MemoryImage(_solidPng(Colors.green)),
              placeholder: const ColoredBox(color: Colors.grey),
              variant: LoadTransitionVariant.r5RiseUp,
              tuning: const CoverReadyTuning(durationMs: 340),
              imageBuilderWithSyncInfo: (_, onFirstFrame) {
                onFirstFrame(false);
                return child;
              },
            );
      await tester.pumpWidget(MaterialApp(
        home: Center(
          child: SizedBox(key: boxKey, width: 160, height: 96, child: motion),
        ),
      ));
      await tester.pump();

      final content = find.byKey(childKey);
      final childElement = tester.element(content);
      final bounds = tester.getRect(find.byKey(boxKey));
      final transforms = find.descendant(
        of: find.byWidget(motion),
        matching: find.byType(Transform),
      );
      final quarter = Duration(milliseconds: isEntrance ? 65 : 85);
      await tester.pump(quarter);

      final progress = Curves.easeOutCubic.transform(0.25);
      final scaleFrom = isEntrance ? 0.9 : 0.8;
      final scale = scaleFrom + (1 - scaleFrom) * progress;
      final rect = tester.getRect(content);
      expect(transforms, findsOneWidget);
      expect(opacityOf(tester, content), closeTo(progress, 1e-7));
      expect(rect.width, closeTo(bounds.width * scale, 1e-7));
      expect(rect.height, closeTo(bounds.height * scale, 1e-7));
      expect(rect.center.dx, closeTo(bounds.center.dx, 1e-7));
      expect(
          rect.center.dy, closeTo(bounds.center.dy + 8 * (1 - progress), 1e-7));

      await tester.pump(quarter * 3);
      expect(tester.getRect(content), bounds);
      expect(opacityOf(tester, content), 1);
      expect(tester.element(content), same(childElement));
    });
  }

  testWidgets('真实 DownloadedComicTile：已出帧但等待 R5 时不提前显示终态封面', (tester) async {
    final savedSettings = List<String>.of(appdata.settings);
    addTearDown(() {
      appdata.settings
        ..clear()
        ..addAll(savedSettings);
      BaseImageProvider.clearCache();
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    });
    appdata.settings[44] = '0';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';

    final red = _solidPng(const Color(0xffff3b30));
    final blue = _solidPng(const Color(0xff3478f6));
    final firstReady = Completer<void>();
    final waitingReady = Completer<void>();
    final pending = Completer<Stream<List<int>>>();
    final first = StreamImageProvider(
      () async => Stream<List<int>>.value(red),
      'network_cover::motion-first',
    );
    final waiting = StreamImageProvider(
      () async => pending.future,
      'network_cover::motion-waiting',
    );
    const settings = CoverMotionSettings(
      list: CoverMotionStyleSettings(
        entrance: CoverMotionEntranceChoice.off,
        ready: LoadTransitionVariant.r5RiseUp,
        durationMs: 880,
        scaleFrom: 0.8,
      ),
    );

    Widget tile(ImageProvider<Object> provider, String id, Key coverKey) {
      return SizedBox(
        width: 360,
        height: 180,
        child: DownloadedComicTile(
          name: '真实卡片 $id',
          author: 'author',
          imagePath: File(''),
          imageProvider: provider,
          onCoverReady: (_) {
            if (id == 'first' && !firstReady.isCompleted) {
              firstReady.complete();
            } else if (id == 'waiting' && !waitingReady.isCompleted) {
              waitingReady.complete();
            }
          },
          coverObservationId: id,
          coverKey: coverKey,
          forceDetailedMode: true,
          optimizeCoverDecode: false,
          type: 'tag',
          tag: const <String>['tag'],
          size: 'chapter',
          onTap: () {},
          onLongTap: () {},
          onSecondaryTap: (_) {},
        ),
      );
    }

    final boundaryKey = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: const ColorScheme.light(
            secondaryContainer: Color(0xffd8d8d8),
          ),
        ),
        home: Scaffold(
          body: CoverMotionPageHost(
            settings: settings,
            suppressInitialEntrance: false,
            itemScopeKey: 'real-tile-regression',
            child: RepaintBoundary(
              key: boundaryKey,
              child: Column(
                children: [
                  tile(first, 'first', const ValueKey('cover-first')),
                  tile(waiting, 'waiting', const ValueKey('cover-waiting')),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    await _waitFor(tester, () => firstReady.isCompleted);
    expect(find.text('真实卡片 first'), findsOneWidget);
    expect(find.text('真实卡片 waiting'), findsOneWidget);
    // Let the first list entrance finish and give the ready overlay one frame
    // to enter its R5 waiting/transition state. Its underlying card image has
    // already produced a real red frame at this point.
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    final before = await _captureBoundary(tester, boundaryKey);
    final beforeFirstRect =
        tester.getRect(find.byKey(const ValueKey('cover-first')));
    final beforeWaitingRect =
        tester.getRect(find.byKey(const ValueKey('cover-waiting')));
    expect(
        _pixel(before, beforeFirstRect.center), isNot(_nearColor(0xffff3b30)));
    expect(_pixel(before, beforeFirstRect.topLeft + const Offset(10, 10)),
        isNot(_nearColor(0xffff3b30)));
    expect(_pixel(before, beforeWaitingRect.center),
        isNot(_nearColor(0xff3478f6)));
    expect(_pixel(before, beforeWaitingRect.topLeft + const Offset(10, 10)),
        isNot(_nearColor(0xff3478f6)));
    before.image.dispose();

    pending.complete(Stream<List<int>>.value(blue));
    await _waitFor(tester, () => waitingReady.isCompleted);
    await tester.pumpAndSettle(const Duration(milliseconds: 50));
    final settled = await _captureBoundary(tester, boundaryKey);
    final settledFirstRect =
        tester.getRect(find.byKey(const ValueKey('cover-first')));
    final settledWaitingRect =
        tester.getRect(find.byKey(const ValueKey('cover-waiting')));
    expect(_pixel(settled, settledFirstRect.center), _nearColor(0xffff3b30));
    expect(_pixel(settled, settledFirstRect.topLeft + const Offset(10, 10)),
        _nearColor(0xffff3b30));
    expect(_pixel(settled, settledWaitingRect.center), _nearColor(0xff3478f6));
    expect(_pixel(settled, settledWaitingRect.topLeft + const Offset(10, 10)),
        _nearColor(0xff3478f6));
    settled.image.dispose();
  });
}

Uint8List _solidPng(Color color) {
  final value = color.toARGB32();
  return Uint8List.fromList(
    img.encodePng(
      img.Image(width: 24, height: 32)
        ..clear(img.ColorRgba8(
          (value >> 16) & 0xff,
          (value >> 8) & 0xff,
          value & 0xff,
          (value >> 24) & 0xff,
        )),
    ),
  );
}

Future<void> _waitFor(WidgetTester tester, bool Function() condition) async {
  for (var i = 0; i < 100; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump();
    if (condition()) return;
  }
  expect(condition(), isTrue, reason: 'test condition did not settle');
}

Future<_CapturedFrame> _captureBoundary(
    WidgetTester tester, GlobalKey boundaryKey) async {
  final box = boundaryKey.currentContext!.findRenderObject() as RenderBox;
  final boundary = box as RenderRepaintBoundary;
  final origin = box.localToGlobal(Offset.zero);
  final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 1));
  final bytes = await tester
      .runAsync(() => image!.toByteData(format: ui.ImageByteFormat.rawRgba));
  return _CapturedFrame(image!, bytes!, origin);
}

class _CapturedFrame {
  const _CapturedFrame(this.image, this.bytes, this.origin);

  final ui.Image image;
  final ByteData bytes;
  final Offset origin;
}

Color _pixel(_CapturedFrame frame, Offset global) {
  final local = global - frame.origin;
  final x = local.dx.round().clamp(0, frame.image.width - 1);
  final y = local.dy.round().clamp(0, frame.image.height - 1);
  final offset = (y * frame.image.width + x) * 4;
  return Color.fromARGB(
    frame.bytes.getUint8(offset + 3),
    frame.bytes.getUint8(offset),
    frame.bytes.getUint8(offset + 1),
    frame.bytes.getUint8(offset + 2),
  );
}

Matcher _nearColor(int value) {
  final expected = Color(value);
  return predicate<Color>(
    (actual) {
      final actualValue = actual.toARGB32();
      final expectedValue = expected.toARGB32();
      return ((actualValue >> 16 & 0xff) -
                      (expectedValue >> 16 & 0xff))
                  .abs() <=
              8 &&
          ((actualValue >> 8 & 0xff) - (expectedValue >> 8 & 0xff)).abs() <=
              8 &&
          ((actualValue & 0xff) - (expectedValue & 0xff)).abs() <= 8;
    },
    'close to $expected',
  );
}
