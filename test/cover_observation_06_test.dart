// 06 S0b：观察器自身契约。frameBuilder 只证明可画帧，上屏由链路测试另采。
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';

final _green = img.Image(width: 24, height: 32)
  ..clear(img.ColorRgba8(47, 191, 113, 255));
final Uint8List _png = img.encodePng(_green);
final Uint8List _jpeg = img.encodeJpg(_green, quality: 100);
final Uint8List _gif = (img.GifEncoder(repeat: 0)
      ..addFrame(_green, duration: 8)
      ..addFrame(
          img.Image(width: 24, height: 32)
            ..clear(img.ColorRgba8(191, 47, 113, 255)),
          duration: 8))
    .finish()!;

class _GatedKeyProvider extends StreamImageProvider {
  _GatedKeyProvider(this.trace, this.zones)
      : super(() async {
          trace.add('load');
          return Stream<List<int>>.value(_png);
        }, 'custom-key-probe');
  final List<String> trace;
  final List<Zone> zones;
  final gate = Completer<StreamImageProvider>();
  @override
  Future<StreamImageProvider> obtainKey(ImageConfiguration configuration) {
    trace.add('key');
    zones.add(Zone.current);
    return gate.future;
  }
}

class _GatedAssetBundle extends AssetBundle {
  final trace = <String>[];
  final zones = <Zone>[];
  final manifest = Completer<ByteData>();
  @override
  Future<ByteData> load(String key) {
    zones.add(Zone.current);
    if (key == 'AssetManifest.bin') {
      trace.add('manifest');
      return manifest.future;
    }
    trace.add('image');
    return Future.value(ByteData.sublistView(_png));
  }
}

void main() {
  final savedSettings = List<String>.of(appdata.settings);

  setUp(() {
    appdata.settings[44] = '1';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    CoverObservation.setEnabled(false);
    CoverObservation.clear();
  });
  tearDown(() {
    CoverObservation.setEnabled(false);
    CoverObservation.clear();
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    BaseImageProvider.clearCache();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  Future<void> mount(WidgetTester tester, ImageProvider<Object> provider,
          {bool optimize = true,
          String? id,
          ValueChanged<ImageProvider<Object>>? onReady}) =>
      tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SizedBox(
        width: 120,
        height: 180,
        child: DownloadedComicTile(
          name: 'fixture',
          author: '',
          imagePath: File(''),
          imageProvider: provider,
          optimizeCoverDecode: optimize,
          coverObservationId: id,
          onCoverReady: onReady,
          type: null,
          tag: const [],
          size: '',
          onTap: () {},
          onLongTap: () {},
          onSecondaryTap: (_) {},
        ),
      ))));

  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(done(), isTrue, reason: '真实图像未达到预期状态');
  }

  bool hasPixels(WidgetTester tester) {
    final raw = find.byType(RawImage);
    return raw.evaluate().isNotEmpty &&
        tester.renderObject<RenderImage>(raw.first).image != null;
  }

  Future<List<int>> pixel(WidgetTester tester) async {
    final image =
        tester.renderObject<RenderImage>(find.byType(RawImage).first).image!;
    final bytes = (await tester
        .runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    return bytes.buffer.asUint8List().take(4).toList();
  }

  Future<Object> sdkKey(WidgetTester tester) async {
    final finder = find.byType(Image).first;
    return (await tester.runAsync(() => tester
        .widget<Image>(finder)
        .image
        .obtainKey(createLocalImageConfiguration(tester.element(finder)))))!;
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  }

  testWidgets('local Image 原位 off→on→off→on，关闭态无摘要与观察状态写入', (tester) async {
    final provider = StreamImageProvider(
        () async => Stream<List<int>>.value(_png),
        'local_cover::/abs/root::id::/abs/path::f::1::0::0::0');
    await mount(tester, provider);
    await waitFor(tester, () => hasPixels(tester));
    final state = tester.state(find.byType(Image).first);
    for (var session = 0; session < 2; session++) {
      expect(CoverObservation.events, isEmpty);
      expect(CoverObservation.digestCount, 0);
      expect(CoverObservation.frameStateWrites, 0);
      CoverObservation.setEnabled(true);
      await mount(tester, provider);
      await waitFor(
          tester, () => CoverObservation.events.any((e) => e.phase == 'frame'));
      expect(tester.state(find.byType(Image).first), same(state));
      expect(
          CoverObservation.events.where((e) => e.phase == 'frame').single.count,
          0);
      await mount(tester, provider);
      expect(CoverObservation.events.where((e) => e.phase == 'frame'),
          hasLength(1));
      expect(CoverObservation.frameStateWrites, 1);
      CoverObservation.setEnabled(false);
      await mount(tester, provider);
    }
    await unmount(tester);
  });

  for (final format in {'PNG': _png, 'JPEG': _jpeg, 'GIF': _gif}.entries) {
    testWidgets('${format.key} 冷/热首帧0均记录，每个 Image 会话只记一次', (tester) async {
      var loads = 0;
      var ready = 0;
      final provider = StreamImageProvider(() async {
        loads++;
        return Stream<List<int>>.value(format.value);
      }, 'codec::${format.key}');
      CoverObservation.setEnabled(true);
      await mount(tester, provider, onReady: (_) => ready++);
      await waitFor(tester, () => hasPixels(tester));
      final cold =
          CoverObservation.events.where((e) => e.phase == 'frame').toList();
      expect(cold, hasLength(1));
      expect(cold.single.count, 0);
      if (format.key == 'GIF') {
        final before = ready;
        await waitFor(tester, () => ready > before + 1);
        expect(CoverObservation.events.where((e) => e.phase == 'frame'),
            hasLength(1),
            reason: '动画继续出帧不能反复记录观察首帧');
      }
      await unmount(tester);
      CoverObservation.clear();
      await mount(tester, provider, onReady: (_) => ready++);
      await waitFor(tester, () => hasPixels(tester));
      expect(loads, 1, reason: '热图来自同一真实 SDK 缓存，不另 resolve 预热');
      expect(
          CoverObservation.events.where((e) => e.phase == 'frame').single.count,
          0);
      expect(ready, greaterThan(1));
      await unmount(tester);
    });
  }

  testWidgets('观察开关不改变完整 wrapper、SDK key、像素、加载及业务 ready 次数', (tester) async {
    Future<(ImageProvider<Object>, Object, List<int>, int, int)> run(
        bool on) async {
      CoverObservation.setEnabled(on);
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      BaseImageProvider.clearCache();
      var loads = 0;
      var ready = 0;
      final source = StreamImageProvider(() async {
        loads++;
        return Stream<List<int>>.value(_png);
      }, 'network::equivalent');
      await mount(tester, source, onReady: (_) => ready++);
      await waitFor(tester, () => hasPixels(tester));
      await mount(tester, source, onReady: (_) => ready++);
      final display = tester.widget<Image>(find.byType(Image).first).image;
      expect(display, isA<CoverDecodeTarget>());
      final result =
          (display, await sdkKey(tester), await pixel(tester), loads, ready);
      await unmount(tester);
      return result;
    }

    final off = await run(false);
    final on = await run(true);
    expect(on.$1, off.$1);
    expect(on.$2, off.$2);
    expect(on.$3, off.$3);
    expect(on.$3, [47, 191, 113, 255]);
    expect(on.$4, off.$4);
    expect(on.$4, 1);
    expect(on.$5, off.$5, reason: '观察去重不能改变业务 ready 回调条件或次数');
    expect(on.$5, greaterThan(0));
  });

  testWidgets('Pixiv 自定义列表关闭态不算摘要，原位开启后列表与tile同subject', (tester) async {
    final provider = MemoryImage(_png);
    final source = ComicSource.named(
        key: 'pixiv', name: 'fixture', imageProviderBuilder: (_) => provider);
    const comic = CustomComic('fixture', '', 'https://private.invalid/a',
        '1234', [], '', 'pixiv');
    Future<void> build() => tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: OnlineComicListItem(
                source: source, comic: comic, onTap: () {}))));
    await build();
    await waitFor(tester, () => hasPixels(tester));
    expect(CoverObservation.digestCount, 0);
    expect(CoverObservation.frameStateWrites, 0);
    final state = tester.state(find.byType(Image).first);
    CoverObservation.setEnabled(true);
    await build();
    expect(tester.state(find.byType(Image).first), same(state));
    final list =
        CoverObservation.events.firstWhere((e) => e.action == 'online-list');
    final tile = CoverObservation.events
        .firstWhere((e) => e.action == 'tile' && e.phase == 'frame');
    expect(list.subject, tile.subject);
    expect(list.detail, 'custom-builder');
    await unmount(tester);
  });

  testWidgets('同版本异卡及不同解码尺寸：真实key不同，source/display/版本各自准确', (tester) async {
    final a = StreamImageProvider(() async => Stream<List<int>>.value(_png),
        'local_cover::/root::Alpha::/a::fp::7::3::0::1');
    final b = StreamImageProvider(() async => Stream<List<int>>.value(_png),
        'local_cover::/root::Beta::/b::fp::7::3::0::1');
    final small = CoverDecodeTarget(a,
        frameWidth: 12, frameHeight: 16, fit: BoxFit.cover);
    final large = CoverDecodeTarget(a,
        frameWidth: 24, frameHeight: 32, fit: BoxFit.cover);
    final other = CoverDecodeTarget(b,
        frameWidth: 12, frameHeight: 16, fit: BoxFit.cover);
    const config = ImageConfiguration();
    expect(await small.obtainKey(config), isNot(await other.obtainKey(config)));
    expect(await small.obtainKey(config), isNot(await large.obtainKey(config)));
    expect(CoverObservation.sourceDigest(small),
        isNot(CoverObservation.sourceDigest(other)));
    expect(CoverObservation.sourceDigest(small),
        CoverObservation.sourceDigest(large));
    expect(CoverObservation.displayDigest(small),
        isNot(CoverObservation.displayDigest(large)));
    expect(CoverObservation.sourceKeyOf(small), a.key);
    expect(
        CoverObservation.managedVersions(CoverObservation.sourceKeyOf(other)),
        [7, 3, 0, 1]);
    expect(CoverObservation.sdkKeyDigest(await small.obtainKey(config)),
        isNot(CoverObservation.sdkKeyDigest(await large.obtainKey(config))));
    final resizeA = ResizeImage(a, width: 12);
    final resizeB = ResizeImage(b, width: 12);
    expect(await resizeA.obtainKey(config),
        isNot(await resizeB.obtainKey(config)));
    expect(CoverObservation.displayDigest(resizeA),
        isNot(CoverObservation.displayDigest(resizeB)));
    expect(CoverObservation.sdkKeyDigest(await resizeA.obtainKey(config)),
        startsWith('opaque:'));
    expect(CoverObservation.managedVersions('not-managed'), isNull);
    expect(CoverObservation.summarizeKey(null), 'unknown');
    const unknownA = AssetImage('unknown-a');
    const unknownB = AssetImage('unknown-b');
    expect(unknownA, isNot(unknownB));
    expect(CoverObservation.sourceDigest(unknownA), 'unknown');
    expect(
        CoverObservation.displayDigest(const CoverDecodeTarget(unknownB,
            frameWidth: 12, frameHeight: 16, fit: BoxFit.cover)),
        'unknown');
    expect(CoverObservation.providerVersions(unknownA), isNull);
    CoverObservation.setEnabled(true);
    await mount(tester, resizeA, optimize: false);
    await waitFor(tester, () => hasPixels(tester));
    final actualKey = await sdkKey(tester);
    final status = PaintingBinding.instance.imageCache.statusForKey(actualKey);
    final observation = CoverObservation.events
        .lastWhere((e) => e.phase == 'sdk-key' && e.detail == 'frame');
    expect(observation.sdkKey, CoverObservation.sdkKeyDigest(actualKey));
    expect(
        observation.count,
        (status.pending ? 1 : 0) |
            (status.keepAlive ? 2 : 0) |
            (status.live ? 4 : 0));
    await unmount(tester);
  });

  testWidgets('脱敏、单调时间、显式动作归属与2048环', (tester) async {
    const secret =
        'local_cover::C:/Users/private::id::/storage/secret::fp::7::3::0::1';
    CoverObservation.setEnabled(true);
    CoverObservation.record('unit', 'unattributed');
    expect(CoverObservation.events.single.actionInstance, isNull);
    CoverObservation.beginAction('fixture-action');
    await mount(tester,
        StreamImageProvider(() async => Stream<List<int>>.value(_png), secret));
    await waitFor(
        tester, () => CoverObservation.events.any((e) => e.phase == 'sdk-key'));
    final events = CoverObservation.events;
    expect(events.skip(1).map((e) => e.actionInstance).toSet(), {1});
    for (var i = 1; i < events.length; i++) {
      expect(events[i].micros, greaterThanOrEqualTo(events[i - 1].micros!));
    }
    final text = events.join('\n').toLowerCase();
    for (final raw in [
      'c:/users',
      '/storage/secret',
      'local_cover::',
      'http',
      'cookie',
      'authorization',
      'bearer'
    ]) {
      expect(text, isNot(contains(raw)));
    }
    await unmount(tester);
    CoverObservation.clear();
    const void Function(String, String) record = CoverObservation.record;
    for (var i = 0; i < CoverObservation.capacity + 50; i++) {
      CoverObservation.record('unit', 'phase', count: i);
    }
    expect(CoverObservation.events, hasLength(2048));
    expect(CoverObservation.droppedCount, 50);
    expect(CoverObservation.events.first.count, 50);
    record('unit', 'void-contract');
    expect(CoverObservation.events.last.phase, 'void-contract');
  });

  for (final wrapper in ['direct', 'resize', 'decode']) {
    testWidgets('custom $wrapper：on/off取键次数顺序Zone一致，pending重建不新增诊断任务',
        (tester) async {
      Future<List<String>> run(bool enabled) async {
        CoverObservation.setEnabled(enabled);
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        BaseImageProvider.clearCache();
        final trace = <String>[];
        final zones = <Zone>[];
        final buildZones = <Zone>[];
        final provider = _GatedKeyProvider(trace, zones);
        final ImageProvider<Object> display;
        if (wrapper == 'resize') {
          display = ResizeImage(provider, width: 12);
        } else if (wrapper == 'decode') {
          display = CoverDecodeTarget(provider,
              frameWidth: 12, frameHeight: 16, fit: BoxFit.cover);
        } else {
          display = provider;
        }
        final source = ComicSource.named(
            key: 'custom-key-fixture',
            name: 'fixture',
            imageProviderBuilder: (_) {
              trace.add('builder');
              buildZones.add(Zone.current);
              return display;
            });
        const comic = CustomComic(
            'fixture', '', 'fixture-cover', 'fixture', [], '', 'fixture');
        Future<void> build() => tester.pumpWidget(MaterialApp(
            home: Scaffold(
                body: OnlineComicListItem(
                    source: source, comic: comic, onTap: () {}))));
        CoverObservation.beginAction('pending-first');
        await build();
        expect(trace, ['builder', 'key'], reason: 'builder挂Image后才允许业务取键');
        expect(zones.single, same(buildZones.first),
            reason: '业务取键继续在原build Zone');
        for (var i = 0; i < 16; i++) {
          await build();
        }
        expect(trace.where((v) => v == 'key'), hasLength(1));
        expect(trace, isNot(contains('load')), reason: '真实key gate仍挂起');
        if (enabled) {
          final keys =
              CoverObservation.events.where((e) => e.phase == 'sdk-key');
          expect(keys, isNotEmpty);
          expect(keys.every((e) => e.sdkKey == 'unknown' && e.count == null),
              isTrue,
              reason: '未知key/缓存状态不能伪装成miss或已知摘要');
        }
        CoverObservation.beginAction('pending-second');
        final boundary = CoverObservation.events.isEmpty
            ? -1
            : CoverObservation.events.last.sequence;
        provider.gate.complete(provider);
        await waitFor(tester, () => hasPixels(tester));
        expect(trace.where((v) => v == 'key'), hasLength(1));
        expect(trace.where((v) => v == 'load'), hasLength(1));
        if (enabled) {
          expect(
              CoverObservation.events
                  .where((e) => e.sequence > boundary)
                  .every((e) => e.actionInstance == 2),
              isTrue,
              reason: '没有动作1遗留的异步诊断回写');
        }
        CoverObservation.setEnabled(false);
        await unmount(tester);
        return trace;
      }

      final off = await run(false);
      final on = await run(true);
      expect(on, off, reason: '观察不增加/提前业务key获取或改变调用顺序');
    });
  }

  testWidgets('AssetImage真实manifest gate：on/off只由业务读取一次，关会话无迟到诊断',
      (tester) async {
    Future<List<String>> run(bool enabled) async {
      CoverObservation.setEnabled(enabled);
      final bundle = _GatedAssetBundle();
      final buildZones = <Zone>[];
      final asset = AssetImage('fixture.png', bundle: bundle);
      final source = ComicSource.named(
          key: 'asset-key-fixture',
          name: 'fixture',
          imageProviderBuilder: (_) {
            buildZones.add(Zone.current);
            return asset;
          });
      const comic = CustomComic(
          'fixture', '', 'fixture-cover', 'fixture', [], '', 'fixture');
      Future<void> build() => tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OnlineComicListItem(
                  source: source, comic: comic, onTap: () {}))));
      await build();
      expect(bundle.trace, ['manifest']);
      expect(bundle.zones.single, same(buildZones.first));
      for (var i = 0; i < 16; i++) {
        await build();
      }
      expect(bundle.trace, ['manifest'], reason: '采证不能提前或重复读取AssetManifest');
      CoverObservation.setEnabled(false);
      if (enabled) {
        CoverObservation.setEnabled(true);
        CoverObservation.beginAction('new-session');
      }
      bundle.manifest.complete(const StandardMessageCodec()
          .encodeMessage(const <String, Object?>{})!);
      await waitFor(tester, () => hasPixels(tester));
      expect(bundle.trace, ['manifest', 'image']);
      if (enabled) {
        expect(
            CoverObservation.events.every((e) => e.actionInstance == 1), isTrue,
            reason: '旧会话无异步诊断进入新会话');
        expect(
            CoverObservation.events
                .where((e) => e.phase == 'sdk-key')
                .every((e) => e.sdkKey == 'unknown' && e.count == null),
            isTrue);
      } else {
        expect(CoverObservation.events, isEmpty);
      }
      CoverObservation.setEnabled(false);
      await unmount(tester);
      return bundle.trace;
    }

    expect(await run(true), await run(false));
  });

  testWidgets('真实失败保留业务占位并记录error', (tester) async {
    CoverObservation.setEnabled(true);
    await mount(
        tester,
        StreamImageProvider(() async => Stream<List<int>>.value(const []),
            'local_cover::broken'));
    await waitFor(
        tester, () => CoverObservation.events.any((e) => e.phase == 'error'));
    expect(find.byIcon(Icons.image_not_supported), findsOneWidget);
    await unmount(tester);
  });
}
