import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/pages/local_library_illust_card.dart'
    show illustCardGap;
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';

const _url = 'https://fixture.invalid/waterfall.png';
const _headers = {'Cookie': 'first'};

ImageProvider<Object> _provider(double width,
        {String url = _url,
        Map<String, String> headers = _headers,
        CoverIdentity? identity}) =>
    ResizeImage.resizeIfNeeded(
        ((width - illustCardGap * 2) * 1.35).round(),
        null,
        onlineCoverProvider(url: url, headers: headers, identity: identity));

Widget _page(double width,
        {String url = _url,
        Map<String, String> headers = _headers,
        CoverIdentity? identity,
        Map<String, String>? renditions,
        ValueChanged<ImageProvider<Object>>? onReady}) =>
    MaterialApp(
      home: Scaffold(
        body: MediaQuery(
          data: const MediaQueryData(devicePixelRatio: 1),
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: OnlineWaterfallCard(
                title: '作品',
                cover: url,
                coverIdentity: identity,
                coverRenditions: renditions,
                imageHeaders: headers,
                width: 20,
                height: 40,
                onCoverReady: onReady,
                onTap: () {},
              ),
            ),
          ),
        ),
      ),
    );

Future<ImageInfo> _pixels(int width) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.green, BlendMode.src);
  final picture = recorder.endRecording();
  try {
    return ImageInfo(image: await picture.toImage(width, width + 1));
  } finally {
    picture.dispose();
  }
}

Future<void> _seed(
    ImageProvider<Object> provider, Future<ImageInfo> image) async {
  final key = await provider.obtainKey(ImageConfiguration.empty);
  PaintingBinding.instance.imageCache
      .putIfAbsent(key, () => OneFrameImageStreamCompleter(image));
}

int? _pixelWidth(WidgetTester tester) {
  final raw = find.byType(RawImage);
  return raw.evaluate().isEmpty
      ? null
      : tester.widget<RawImage>(raw.first).image?.width;
}

void _expectVisible(WidgetTester tester, int width) {
  expect(find.byIcon(Icons.image_outlined), findsNothing);
  expect(_pixelWidth(tester), width);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    clearOnlineCoverProviderCache();
    clearOnlineWaterfallCoverRenditions();
  });

  testWidgets('同卡片换解码尺寸等待新帧时保留旧像素，不提前上报新图', (tester) async {
    final ready = <ImageProvider<Object>>[];
    final first = _provider(160);
    final initial = Completer<ImageInfo>();
    await _seed(first, initial.future);
    await tester.pumpWidget(_page(160, onReady: ready.add));
    await tester.pump();
    expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    expect(_pixelWidth(tester), isNull);
    initial.complete((await tester.runAsync(() => _pixels(2)))!);
    await tester.pump();
    await tester.pump();
    _expectVisible(tester, 2);
    final pending = Completer<ImageInfo>();
    final next = _provider(200);
    await _seed(next, pending.future);

    await tester.pumpWidget(_page(200, onReady: ready.add));
    for (var frame = 0; frame < 5; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      _expectVisible(tester, 2);
      expect(ready, isNot(contains(next)), reason: '保留的旧像素不是新地址的就绪结果');
    }

    pending.complete((await tester.runAsync(() => _pixels(6)))!);
    await tester.pump();
    await tester.pump();
    _expectVisible(tester, 6);
    expect(ready, contains(next));
    final failed = Completer<ImageInfo>();
    await _seed(_provider(220), failed.future);
    await tester.pumpWidget(_page(220, onReady: ready.add));
    await tester.pump();
    _expectVisible(tester, 6);
    failed.completeError(StateError('真实解码失败'));
    await tester.pump();
    await tester.pump();
    expect(find.byIcon(Icons.image_not_supported_outlined), findsOneWidget);
    expect(_pixelWidth(tester), isNull, reason: '真实失败仍按原错误约定显示失败占位');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  for (final boundary in ['作品身份', '作品地址', '账号头', '清理', '列表会话']) {
    testWidgets('$boundary变化等待时不显示上一范围的像素', (tester) async {
      final oldRecords = boundary == '列表会话' ? <String, String>{} : null;
      await _seed(_provider(160),
          SynchronousFuture((await tester.runAsync(() => _pixels(2)))!));
      await tester.pumpWidget(_page(160, renditions: oldRecords));
      await tester.pump();
      _expectVisible(tester, 2);
      final nextUrl = boundary == '作品地址' ? '$_url?work=other' : _url;
      final nextHeaders = boundary == '账号头' ? {'Cookie': 'second'} : _headers;
      final nextIdentity = boundary == '作品身份'
          ? CoverIdentity.fromSource('pixiv', '123456')!
          : null;
      if (boundary == '作品身份') expect(nextIdentity, isNotNull);
      if (boundary == '清理') CoverCache.instance.invalidateViewIdentity();
      final pending = Completer<ImageInfo>();
      if (boundary == '列表会话') {
        // URL和鉴权头相同可以合法共享像素键；只撤销缓存条目，旧Image仍持图。
        // 随后注入同键pending，专门验证列表换代会卸载旧显示范围。
        PaintingBinding.instance.imageCache
            .evict(await _provider(160).obtainKey(ImageConfiguration.empty));
        _expectVisible(tester, 2);
      }
      await _seed(
          _provider(160,
              url: nextUrl, headers: nextHeaders, identity: nextIdentity),
          pending.future);

      await tester.pumpWidget(_page(160,
          url: nextUrl,
          headers: nextHeaders,
          identity: nextIdentity,
          renditions: boundary == '列表会话' ? <String, String>{} : null));
      for (var frame = 0; frame < 3; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(find.byIcon(Icons.image_outlined), findsOneWidget);
        expect(_pixelWidth(tester), isNull);
      }
      pending.complete((await tester.runAsync(() => _pixels(6)))!);
      await tester.pump();
      await tester.pump();
      _expectVisible(tester, 6);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  }

  test('128项实例表淘汰不改变相同封面与尺寸的ImageCache键', () async {
    final first = _provider(160);
    final firstKey = await first.obtainKey(ImageConfiguration.empty);
    for (var index = 0; index < 129; index++) {
      onlineCoverProvider(url: '$_url?other=$index', headers: _headers);
    }
    final recreated = _provider(160);
    expect((recreated as ResizeImage).imageProvider,
        isNot(same((first as ResizeImage).imageProvider)));
    expect(await recreated.obtainKey(ImageConfiguration.empty), firstKey);
  });
}
