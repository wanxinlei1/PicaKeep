import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart'
    show CoverMotionPageHost, CoverMotionReadyOverlay;
import 'package:picakeep/foundation/cover_motion/cover_motion_spec.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart'
    show clearOnlineCoverProviderCache;
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';

import 'support/image_disk_quota_fixture.dart';

const _cardWidth = 180.0;
const _placeholder = Color(0xffd8d8d8);
const _ready = Color(0xff30d050);
final _coverBytes = img.encodePng(
    img.Image(width: 24, height: 32)..clear(img.ColorRgba8(48, 208, 80, 255)));
const _settings = CoverMotionSettings(
  waterfall: CoverMotionStyleSettings(
    entrance: CoverMotionEntranceChoice.off,
    ready: LoadTransitionVariant.r1Fade,
    durationMs: 400,
  ),
);
final _testTheme = ThemeData(
  colorScheme: const ColorScheme.light(secondaryContainer: _placeholder),
);

class _RealHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..idleTimeout = Duration.zero
        ..findProxy = (_) => 'DIRECT';
}

Widget _page(Widget child, {Object? presentationScopeKey}) => MaterialApp(
      theme: _testTheme,
      home: CoverMotionPageHost(
        settings: _settings,
        presentationScopeKey: presentationScopeKey,
        suppressInitialEntrance: false,
        child: Scaffold(body: child),
      ),
    );

void main() {
  setUp(CoverMotionPageHost.debugClearPlayedMemory);
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedHttp = HttpOverrides.current;
  final savedQuota = ImageDiskQuota.overrideForTesting;
  late Directory workspace;
  late HttpServer server;
  late String base;
  final requests = <String, int>{};
  final failedPaths = <String>{};
  final responseGates = <String, Completer<void>>{};

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('waterfall_fallback_');
    await App.init(
      dataPathOverride: '${workspace.path}/data',
      cachePathOverride: '${workspace.path}/cache',
    );
    installTaskDiskQuota(() => [App.cachePath]);
    HttpOverrides.global = _RealHttpOverrides();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final path = request.uri.path;
      requests.update(path, (count) => count + 1, ifAbsent: () => 1);
      final gate = responseGates[path];
      if (gate != null) await gate.future;
      request.response.persistentConnection = false;
      if (failedPaths.contains(path)) {
        request.response.statusCode = HttpStatus.notFound;
      } else {
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.contentLength = _coverBytes.length;
        request.response.add(_coverBytes);
      }
      await request.response.close();
    });
  });

  setUp(() {
    requests.clear();
    failedPaths.clear();
    responseGates.clear();
    clearOnlineCoverProviderCache();
    clearOnlineWaterfallCoverRenditions();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  tearDown(() {
    for (final gate in responseGates.values) {
      if (!gate.isCompleted) gate.complete();
    }
    responseGates.clear();
  });

  tearDownAll(() async {
    await server.close(force: true);
    await ImageDiskQuota.shared.drain();
    ImageDiskQuota.overrideForTesting = savedQuota;
    HttpOverrides.global = savedHttp;
    await workspace.delete(recursive: true);
  });

  testWidgets('首选失败后慢备用帧的占位、过渡和重建像素连续', (tester) async {
    const primaryPath = '/primary.png';
    const backupPath = '/backup.png';
    failedPaths.add(primaryPath);
    final responseGate = Completer<void>();
    responseGates[backupPath] = responseGate;
    addTearDown(() {
      responseGates.remove(backupPath);
      if (!responseGate.isCompleted) responseGate.complete();
    });

    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final boundaryKey = GlobalKey();
    late StateSetter rebuild;
    var revision = 0;
    await tester.runAsync(() => tester.pumpWidget(
          _page(StatefulBuilder(builder: (context, setState) {
            rebuild = setState;
            return Column(children: [
              Text('revision $revision'),
              SizedBox(
                width: _cardWidth,
                child: RepaintBoundary(
                  key: boundaryKey,
                  child: OnlineWaterfallCard(
                    title: '备用封面',
                    cover: '$base$primaryPath',
                    coverCandidatesBuilder: (_) => [
                      '$base$primaryPath',
                      '$base$backupPath',
                    ],
                    imageHeaders: const {},
                    onTap: () {},
                  ),
                ),
              ),
            ]);
          })),
        ));
    await _pumpUntil(tester, () => (requests[backupPath] ?? 0) > 0,
        debug: () => '$requests');
    expect(await _sample(tester, boundaryKey), _near(_placeholder));

    responseGates.remove(backupPath);
    responseGate.complete();
    await _pumpUntil(tester, () => _hasPixels(tester));
    final overlay = find.byType(CoverMotionReadyOverlay);
    final imageOpacity =
        find.descendant(of: overlay, matching: find.byType(Opacity));
    expect(overlay, findsOneWidget);
    await _pumpUntil(
      tester,
      () => tester.widget<Opacity>(imageOpacity.first).opacity > 0,
      debug: () =>
          'opacity=${tester.widget<Opacity>(imageOpacity.first).opacity}',
    );
    final middle = await _sample(tester, boundaryKey);
    expect(tester.widget<Opacity>(imageOpacity.first).opacity, greaterThan(0));
    expect(tester.widget<Opacity>(imageOpacity.first).opacity, lessThan(1));
    expect(middle, isNot(_near(_placeholder)));
    expect(middle, isNot(_near(_ready)));

    rebuild(() => revision++);
    await tester.pump();
    expect(find.text('revision 1'), findsOneWidget);
    expect(await _sample(tester, boundaryKey), _near(middle));
    await tester.pump(const Duration(milliseconds: 400));
    expect(await _sample(tester, boundaryKey), _near(_ready));
    expect(requests[primaryPath], 1);
    expect(requests[backupPath], 1);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('全部候选失败后显示失败态', (tester) async {
    const primaryPath = '/fail-primary.png';
    const backupPath = '/fail-backup.png';
    failedPaths.addAll([primaryPath, backupPath]);
    await tester.runAsync(() => tester.pumpWidget(_page(SizedBox(
          width: _cardWidth,
          child: OnlineWaterfallCard(
            title: '失败候选',
            cover: '$base$primaryPath',
            coverCandidatesBuilder: (_) => [
              '$base$primaryPath',
              '$base$backupPath',
            ],
            imageHeaders: const {},
            onTap: () {},
          ),
        ))));
    await _pumpUntil(
        tester,
        () =>
            find
                .byIcon(Icons.image_not_supported_outlined)
                .evaluate()
                .isNotEmpty &&
            find.byIcon(Icons.image_outlined).evaluate().isEmpty,
        debug: () => '$requests');
    expect(find.byIcon(Icons.image_outlined), findsNothing);
    expect(requests[primaryPath], 1);
    expect(requests[backupPath], 1);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('首次展示同步缓存播 R1，成功刷新周期重播 R1', (tester) async {
    const path = '/warm-cache.png';
    var presentationRevision = 0;
    final boundaryKey = GlobalKey();
    final card = RepaintBoundary(
      key: boundaryKey,
      child: SizedBox(
        width: _cardWidth,
        child: OnlineWaterfallCard(
          title: '缓存封面',
          cover: '$base$path',
          imageHeaders: const {},
          onTap: () {},
        ),
      ),
    );
    await tester.runAsync(() => tester.pumpWidget(MaterialApp(
          theme: _testTheme,
          home: Scaffold(body: card),
        )));
    await _pumpUntil(tester, () => _hasPixels(tester));
    await tester.runAsync(() => tester.pumpWidget(_page(
          card,
          presentationScopeKey: presentationRevision,
        )));
    await tester.pump();

    final overlay = find.byType(CoverMotionReadyOverlay);
    final opacity =
        find.descendant(of: overlay, matching: find.byType(Opacity));
    expect(overlay, findsOneWidget);
    // 首次展示且用户尚未滚动：同步缓存帧也播 R1（第一次进页面有封面过渡），
    // 不再直接落到终态；播完后仍是真图终态。
    expect(tester.widget<Opacity>(opacity.first).opacity, lessThan(1),
        reason: '首次展示同步缓存帧应播 R1');
    await tester.pumpAndSettle();
    expect(tester.widget<Opacity>(opacity.first).opacity, 1);
    expect(await _sample(tester, boundaryKey), _near(_ready));

    presentationRevision++;
    await tester.runAsync(() => tester.pumpWidget(_page(
          card,
          presentationScopeKey: presentationRevision,
        )));
    await tester.pump();
    // 过渡未完成时保留占位底（R1 从占位色淡入）；过渡完成后才移除占位。
    expect(
      await _sample(tester, boundaryKey),
      _near(_placeholder),
      reason: '成功刷新后的 R1 从占位层重新淡入',
    );
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.widget<Opacity>(opacity.first).opacity, greaterThan(0));
    expect(tester.widget<Opacity>(opacity.first).opacity, lessThan(1),
        reason: '同 provider 同缓存帧只在展示周期变化后重播');
    final middle = await _sample(tester, boundaryKey);
    expect(middle, isNot(_near(_placeholder)));
    expect(middle, isNot(_near(_ready)));
    await tester.pumpAndSettle();
    expect(tester.widget<Opacity>(opacity.first).opacity, 1);
    expect(await _sample(tester, boundaryKey), _near(_ready));
    expect(requests[path], 1);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}

bool _hasPixels(WidgetTester tester) => tester
    .widgetList<RawImage>(find.byType(RawImage))
    .any((raw) => raw.image != null);

Future<void> _pumpUntil(WidgetTester tester, bool Function() condition,
    {String Function()? debug}) async {
  for (var i = 0; i < 240 && !condition(); i++) {
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await tester.pump(const Duration(milliseconds: 20));
    });
  }
  expect(condition(), isTrue,
      reason: 'condition did not settle; debug=${debug?.call()}');
}

Future<Color> _sample(WidgetTester tester, GlobalKey key) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  final shot = (await tester.runAsync(() => boundary.toImage(pixelRatio: 1)))!;
  final data = (await tester
      .runAsync(() => shot.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
  final offset = (18 * shot.width + 18) * 4;
  final color = Color.fromARGB(data.getUint8(offset + 3), data.getUint8(offset),
      data.getUint8(offset + 1), data.getUint8(offset + 2));
  shot.dispose();
  return color;
}

Matcher _near(Color expected) => predicate<Color>((actual) {
      final a = actual.toARGB32();
      final e = expected.toARGB32();
      return [24, 16, 8, 0].every(
          (shift) => (((a >> shift) & 255) - ((e >> shift) & 255)).abs() <= 4);
    }, 'close to $expected');
