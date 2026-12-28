part of 'download_return_cover_continuity_06_test.dart';

Rect? _firstUncoveredSampleBlock11(
    Rect safe, Rect painted, Rect screen, List<Rect> occluders) {
  var regions = <Rect>[safe.intersect(painted).intersect(screen)];
  for (final occluder in occluders) {
    regions = [
      for (final region in regions) ..._subtract(region, occluder),
    ];
  }
  final candidates = regions
      .where((region) => region.width >= 3 && region.height >= 3)
      .toList()
    ..sort((a, b) {
      final top = a.top.compareTo(b.top);
      return top != 0 ? top : a.left.compareTo(b.left);
    });
  if (candidates.isEmpty) return null;
  return Rect.fromLTWH(candidates.first.left, candidates.first.top, 3, 3);
}

class _PopupFrameSample {
  const _PopupFrameSample({
    required this.tick,
    required this.eligible,
    required this.reason,
    required this.hasImage,
    required this.compositePixel,
    required this.compositeUniform,
    required this.imagePixel,
    required this.source,
    required this.display,
    required this.sdk,
    required this.versions,
    required this.cache,
    required this.geometry,
    required this.sheetState,
    required this.imageState,
    required this.routeCurrent,
  });

  final int tick;
  final bool eligible, hasImage, compositeUniform, routeCurrent;
  final String reason, source, display, sdk, versions, cache;
  final List<int>? compositePixel, imagePixel;
  final Rect? geometry;
  final int? sheetState, imageState;

  @override
  String toString() => 'tick=$tick eligible=$eligible reason=$reason '
      'composite=$compositePixel uniform=$compositeUniform '
      'RawImage=$hasImage imagePixel=$imagePixel '
      'source=$source display=$display sdk=$sdk versions=$versions cache=$cache '
      'geometry=$geometry sheetState=$sheetState imageState=$imageState '
      'routeCurrent=$routeCurrent';
}

/// 只采弹窗封面，不把下方被遮挡的列表卡当成弹窗画面。
class _PopupCoverProbe {
  _PopupCoverProbe(this.tester, this.boundary);

  final WidgetTester tester;
  final GlobalKey boundary;
  final List<_PopupFrameSample> samples = [];
  int _tick = 0;

  Future<_PopupFrameSample> capture() async {
    final screen =
        Offset.zero & (tester.view.physicalSize / tester.view.devicePixelRatio);
    final sheetFinder =
        find.byType(DownloadedComicInfoView, skipOffstage: false);
    final sheetElements = sheetFinder.evaluate().toList();
    if (sheetElements.isEmpty) {
      return _missing('弹窗数量=${sheetElements.length}');
    }
    expect(sheetElements, hasLength(1), reason: '弹窗应唯一');
    final sheetElement = sheetElements.single;
    final imageFinder = find.descendant(
      of: sheetFinder,
      matching: find.byType(Image, skipOffstage: false),
      skipOffstage: false,
    );
    final imageElements = imageFinder.evaluate().toList();
    expect(imageElements, isNotEmpty, reason: '弹窗封面 Image 不存在');
    final imageElement = imageElements.first;
    final imageWidget = imageElement.widget as Image;
    final provider = imageWidget.image;
    final rawElements = find
        .descendant(
          of: imageFinder,
          matching: find.byType(RawImage, skipOffstage: false),
          skipOffstage: false,
        )
        .evaluate()
        .toList();
    final raw = rawElements.isEmpty
        ? null
        : rawElements.first.renderObject as RenderImage;
    final render = raw ?? imageElement.renderObject;
    final rawImage = raw?.image;
    final sheetState = identityHashCode(tester.state(sheetFinder));
    final imageState = imageElement is StatefulElement
        ? identityHashCode(imageElement.state)
        : null;
    final routeCurrent = ModalRoute.of(sheetElement)?.isCurrent ?? false;

    final key = await tester.runAsync(
        () => provider.obtainKey(createLocalImageConfiguration(imageElement)));
    final cacheStatus = key == null
        ? null
        : PaintingBinding.instance.imageCache.statusForKey(key);
    final source = CoverObservation.sourceDigest(provider);
    final display = CoverObservation.displayDigest(provider);
    final sdk = key == null ? 'unknown' : CoverObservation.sdkKeyDigest(key);
    final versions =
        CoverObservation.managedVersions(CoverObservation.sourceKeyOf(provider))
                ?.join(',') ??
            'unknown';
    final cache = cacheStatus == null
        ? 'unknown'
        : 'pending=${cacheStatus.pending},'
            'keepAlive=${cacheStatus.keepAlive},'
            'live=${cacheStatus.live}';
    List<int>? imagePixel;
    if (rawImage != null) {
      final data = await tester.runAsync(
          () => rawImage.toByteData(format: ui.ImageByteFormat.rawRgba));
      if (data != null) {
        final offset =
            ((rawImage.height ~/ 2) * rawImage.width + rawImage.width ~/ 2) * 4;
        imagePixel = [
          data.getUint8(offset),
          data.getUint8(offset + 1),
          data.getUint8(offset + 2),
          data.getUint8(offset + 3),
        ];
      }
    }

    if (render is! RenderBox ||
        !render.attached ||
        !render.hasSize ||
        render.size.width <= 24 ||
        render.size.height <= 24) {
      return _missing(
        '封面几何不可采: render=$render size=${render is RenderBox ? render.size : null}',
        hasImage: rawImage != null,
        imagePixel: imagePixel,
        source: source,
        display: display,
        sdk: sdk,
        cache: cache,
        sheetState: sheetState,
        imageState: imageState,
        routeCurrent: routeCurrent,
      );
    }

    final safeLocal =
        Rect.fromLTRB(12, 12, render.size.width - 12, render.size.height - 12);
    final safeGlobal =
        MatrixUtils.transformRect(render.getTransformTo(null), safeLocal);
    final painted = _paintRect(render, screen);
    final blockers = <String>[];
    final occluders = <Rect>[];
    for (final type in [ComicReadingPage, LocalComicDetailPage]) {
      for (final element in find.byType(type, skipOffstage: false).evaluate()) {
        final rect = _paintRect(element.renderObject, screen);
        if (!rect.isEmpty) {
          occluders.add(rect);
          blockers.add('$type:$rect');
        }
      }
    }
    final geometry = MatrixUtils.transformRect(
        render.getTransformTo(null), Offset.zero & render.size);
    final sampleBlock =
        _firstUncoveredSampleBlock11(safeGlobal, painted, screen, occluders);
    if (sampleBlock == null) {
      return _missing(
        'safe-interior 尚无完整无遮挡 3×3: safe=$safeGlobal '
        'painted=$painted blockers=$blockers',
        hasImage: rawImage != null,
        imagePixel: imagePixel,
        source: source,
        display: display,
        sdk: sdk,
        cache: cache,
        geometry: geometry,
        sheetState: sheetState,
        imageState: imageState,
        routeCurrent: routeCurrent,
      );
    }

    final center = sampleBlock.center;
    final root =
        tester.renderObject<RenderRepaintBoundary>(find.byKey(boundary));
    final rootOrigin = root.localToGlobal(Offset.zero);
    final dpr = tester.view.devicePixelRatio;
    final x = ((center.dx - rootOrigin.dx) * dpr).floor();
    final y = ((center.dy - rootOrigin.dy) * dpr).floor();
    final shot = await tester.runAsync(() async {
      final image = await root.toImage(pixelRatio: 1);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (data == null ||
            x < 1 ||
            y < 1 ||
            x >= image.width - 1 ||
            y >= image.height - 1) {
          return null;
        }
        final bytes = data.buffer.asUint8List();
        final block = <List<int>>[];
        for (var dy = -1; dy <= 1; dy++) {
          for (var dx = -1; dx <= 1; dx++) {
            final offset = ((y + dy) * image.width + x + dx) * 4;
            block.add(bytes.sublist(offset, offset + 4));
          }
        }
        final first = block.first;
        final uniform = block.every((pixel) => _near(pixel, first));
        return (pixel: block[4], uniform: uniform);
      } finally {
        image.dispose();
      }
    });
    if (shot == null) {
      fail('合格封面几何已出现，但该帧合成截图 3×3 不可读');
    }
    return _PopupFrameSample(
      tick: _tick++,
      eligible: true,
      reason: 'safe-interior 3×3 可读且无遮挡',
      hasImage: rawImage != null,
      compositePixel: shot.pixel,
      compositeUniform: shot.uniform,
      imagePixel: imagePixel,
      source: source,
      display: display,
      sdk: sdk,
      versions: versions,
      cache: cache,
      geometry: geometry,
      sheetState: sheetState,
      imageState: imageState,
      routeCurrent: routeCurrent,
    );
  }

  Future<_PopupFrameSample?> firstEligible({int maxFrames = 80}) async {
    for (var i = 0; i < maxFrames; i++) {
      await tester.pump(_step11);
      final sample = await capture();
      samples.add(sample);
      if (sample.eligible) return sample;
      await _io11(tester);
    }
    return null;
  }

  _PopupFrameSample _missing(
    String reason, {
    bool hasImage = false,
    List<int>? imagePixel,
    String source = 'unknown',
    String display = 'unknown',
    String sdk = 'unknown',
    String versions = 'unknown',
    String cache = 'unknown',
    Rect? geometry,
    int? sheetState,
    int? imageState,
    bool routeCurrent = false,
  }) =>
      _PopupFrameSample(
        tick: _tick++,
        eligible: false,
        reason: reason,
        hasImage: hasImage,
        compositePixel: null,
        compositeUniform: false,
        imagePixel: imagePixel,
        source: source,
        display: display,
        sdk: sdk,
        versions: versions,
        cache: cache,
        geometry: geometry,
        sheetState: sheetState,
        imageState: imageState,
        routeCurrent: routeCurrent,
      );
}

void _registerPreviewContinuity11Tests({
  required void Function(String description, WidgetTesterCallback body)
      testDownloadFixture,
  required Future<_Probe> Function(WidgetTester, GlobalKey, {Size? viewport})
      open,
  required Future<void> Function(_Probe) openSheet,
  required bool Function(Type) present,
}) {
  Future<void> enterPopupReader(_Probe probe, {required bool chapter}) async {
    final tester = probe.tester;
    final entry = find.text(chapter ? 'First' : '阅读');
    expect(entry, findsOneWidget);
    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    expect(entry.hitTestable(), findsOneWidget);
    await tester.tap(entry.hitTestable());
    await probe.until(() => present(ComicReadingPage));
    final reader = find.byType(ComicReadingPage, skipOffstage: false);
    await probe.until(() => find
        .descendant(
            of: reader,
            matching: find.byType(RawImage, skipOffstage: false),
            skipOffstage: false)
        .evaluate()
        .any((element) => (element.renderObject as RenderImage).image != null));
    final page = tester.widget<ComicReadingPage>(reader);
    expect(page.readingData.title, 'Alpha');
    final raw = find
        .descendant(
            of: reader,
            matching: find.byType(RawImage, skipOffstage: false),
            skipOffstage: false)
        .evaluate()
        .firstWhere(
            (element) => (element.renderObject as RenderImage).image != null)
        .renderObject as RenderImage;
    final data = await tester.runAsync(
        () => raw.image!.toByteData(format: ui.ImageByteFormat.rawRgba));
    expect(data, isNotNull);
    expect(data!.buffer.asUint8List().take(4).toList(), _colors['Alpha']);
  }

  Future<List<_PopupFrameSample>> popupWindowFrom11(
      _PopupCoverProbe popupProbe, _PopupFrameSample first,
      {required String label}) async {
    final samples = <_PopupFrameSample>[first];
    for (var i = 0; i < 12; i++) {
      await popupProbe.tester.pump(_step11);
      final sample = await popupProbe.capture();
      popupProbe.samples.add(sample);
      samples.add(sample);
    }
    // ignore: avoid_print
    print('[11-popup-$label-window] $samples');
    return samples;
  }

  Future<List<_PopupFrameSample>> popupReturnWindow(
      _PopupCoverProbe popupProbe) async {
    final first = await popupProbe.firstEligible();
    expect(first, isNotNull, reason: 'reader 返回后未取得弹窗首个合格合成帧');
    return popupWindowFrom11(popupProbe, first!, label: 'reader');
  }

  void expectPopupContinuityWindow(
      List<_PopupFrameSample> samples, List<int> expected) {
    expect(samples, hasLength(13));
    for (final sample in samples) {
      expect(sample.eligible, isTrue, reason: '返回帧采样覆盖不足：$sample');
      expect(sample.hasImage, isTrue, reason: '返回帧 RawImage 为空：$sample');
      expect(sample.compositeUniform, isTrue, reason: '返回帧合成 3×3 不连续：$sample');
      expect(_near(sample.compositePixel, expected, 8), isTrue,
          reason: '返回帧不是目标作品：$sample');
    }
  }

  testDownloadFixture('11 弹窗首展：同源列表卡已上屏后点击，检查首个合格合成帧', (tester) async {
    final boundary = GlobalKey();
    final listProbe = await open(tester, boundary);
    final logic = StateController.find<DownloadPageLogic>();
    final item = logic.baseComics.singleWhere((comic) => comic.name == 'Alpha');
    expect(item, isA<LocalLibraryComicItem>());
    final popupProvider = LocalLibraryManager()
        .coverImageProviderForItem(item as LocalLibraryComicItem)!;
    final pageElement = find.byType(DownloadPage).evaluate().single;
    final popupKey = await tester.runAsync(() =>
        popupProvider.obtainKey(createLocalImageConfiguration(pageElement)));
    expect(popupKey, isNotNull);
    final popupSdk = CoverObservation.sdkKeyDigest(popupKey!);
    final popupDisplay = CoverObservation.displayDigest(popupProvider);
    final popupSource = CoverObservation.sourceDigest(popupProvider);
    final popupVersions = CoverObservation.managedVersions(
                CoverObservation.sourceKeyOf(popupProvider))
            ?.join(',') ??
        'unknown';
    final subject = CoverObservation.digest(item.id);
    final listSample = listProbe.samples.lastWhere((sample) =>
        sample.subject == subject && sample.visible && sample.hasImage);
    expect(listProbe.screenVerified, contains(subject),
        reason: '首开前必须证明同源列表卡的合成屏幕像素已上屏');
    expect(popupVersions, listSample.versions,
        reason: '同一目录作品的代际与四段数据/服务版本应一致');
    final coldStatus =
        PaintingBinding.instance.imageCache.statusForKey(popupKey);
    final popupKeyCold =
        !coldStatus.pending && !coldStatus.keepAlive && !coldStatus.live;
    // ignore: avoid_print
    print('[11-popup-first] source=${listSample.source} '
        'listDisplay=${listSample.display} popupDisplay=$popupDisplay '
        'listSdk=${listSample.sdk} popupSdk=$popupSdk '
        'popupCold=$popupKeyCold status=$coldStatus');
    expect(popupKeyCold, isTrue, reason: '受控条件不足：精确弹窗显示键在真实点击前已热，不能把它当冷首展');
    // ignore: avoid_print
    print(
        '[11-popup-first] popupSource=$popupSource popupSdk=$popupSdk versions=$popupVersions');

    CoverObservation.beginAction('popup-first-open');
    await tester.tap(listProbe.card(item.id).hitTestable());
    final popupProbe = _PopupCoverProbe(tester, boundary);
    final first = await popupProbe.firstEligible();
    // ignore: avoid_print
    print('[11-popup-first] firstEligible=$first '
        'priorFrames=${popupProbe.samples.where((sample) => !sample.eligible).length}');
    expect(first, isNotNull,
        reason:
            '80 帧内没有合格 safe-interior 样本：${popupProbe.samples.skip(popupProbe.samples.length > 8 ? popupProbe.samples.length - 8 : 0).join(' | ')}');
    final firstFrame = first!;
    expect(firstFrame.hasImage, isTrue,
        reason: '首个合格帧仍是占位：$firstFrame；后续恢复不冲销');
    expect(firstFrame.compositeUniform, isTrue,
        reason: '首个合格 3×3 合成块不均匀：$firstFrame');
    expect(_near(firstFrame.compositePixel, _colors['Alpha']!, 8), isTrue,
        reason: '首个合格合成帧不是 Alpha：$first');
    expect(firstFrame.versions, popupVersions,
        reason: '弹窗代际/版本与同目录列表项不一致：$firstFrame');
    expect(firstFrame.sdk, listSample.sdk,
        reason: '修后弹窗应复用已上屏列表卡的真实 SDK 显示 key：$firstFrame');
    final firstWindow =
        await popupWindowFrom11(popupProbe, firstFrame, label: 'first-open');
    expectPopupContinuityWindow(firstWindow, _colors['Alpha']!);
    expect(tester.takeException(), isNull);
  });

  testDownloadFixture('11 弹窗 reader 返回：阅读按钮首帧连续性与换作品', (tester) async {
    final boundary = GlobalKey();
    final listProbe = await open(tester, boundary);
    await openSheet(listProbe);
    await tester.pumpAndSettle();
    final popupProbe = _PopupCoverProbe(tester, boundary);
    final before = await popupProbe.capture();
    expect(before.eligible && before.hasImage, isTrue,
        reason: '阅读动作前弹窗封面尚未实际稳定出图：$before');
    expect(_near(before.compositePixel, _colors['Alpha']!, 8), isTrue,
        reason: '阅读动作前弹窗未显示 Alpha：$before');
    final sheetState = tester.state(find.byType(DownloadedComicInfoView));

    CoverObservation.beginAction('popup-reader-button-open');
    await enterPopupReader(listProbe, chapter: false);
    CoverObservation.beginAction('popup-reader-button-return');
    await tester.binding.handlePopRoute();
    final returned = await popupReturnWindow(popupProbe);
    expectPopupContinuityWindow(returned, _colors['Alpha']!);
    expect(
        tester.state(find.byType(DownloadedComicInfoView)), same(sheetState));
    expect(
        ModalRoute.of(find
                .byType(DownloadedComicInfoView, skipOffstage: false)
                .evaluate()
                .single)
            ?.isCurrent,
        isTrue);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(DownloadedComicInfoView, skipOffstage: false),
        findsNothing);
    final beta = StateController.find<DownloadPageLogic>()
        .baseComics
        .singleWhere((comic) => comic.name == 'Beta');
    CoverObservation.beginAction('popup-switch-beta');
    await tester.tap(listProbe.card(beta.id).hitTestable());
    final betaProbe = _PopupCoverProbe(tester, boundary);
    final firstBeta = await betaProbe.firstEligible();
    expect(firstBeta, isNotNull, reason: '切换 Beta 后没有合格合成帧');
    expect(_near(firstBeta!.compositePixel, _colors['Alpha']!, 8), isFalse,
        reason: '切换作品首个合格帧残留 Alpha：$firstBeta');
    await tester.pumpAndSettle();
    var betaStable = await betaProbe.capture();
    for (var i = 0;
        i < 80 &&
            (!betaStable.eligible ||
                !betaStable.hasImage ||
                !_near(betaStable.compositePixel, _colors['Beta']!, 8));
        i++) {
      await _io11(tester);
      await tester.pump(_step11);
      betaStable = await betaProbe.capture();
    }
    // ignore: avoid_print
    print('[11-popup-switch] first=$firstBeta stable=$betaStable');
    expect(betaStable.hasImage, isTrue, reason: 'Beta 弹窗封面未解码：$betaStable');
    expect(_near(betaStable.compositePixel, _colors['Beta']!, 8), isTrue,
        reason: '切换后的弹窗未显示 Beta：$betaStable');
    expect(tester.takeException(), isNull);
  });

  testDownloadFixture('11 弹窗 reader 返回：章节项首帧连续性', (tester) async {
    final boundary = GlobalKey();
    final listProbe = await open(tester, boundary);
    await openSheet(listProbe);
    await tester.pumpAndSettle();
    final popupProbe = _PopupCoverProbe(tester, boundary);
    final before = await popupProbe.capture();
    expect(before.eligible && before.hasImage, isTrue,
        reason: '章节动作前弹窗封面尚未实际稳定出图：$before');
    expect(_near(before.compositePixel, _colors['Alpha']!, 8), isTrue,
        reason: '章节动作前弹窗未显示 Alpha：$before');
    final sheetState = tester.state(find.byType(DownloadedComicInfoView));

    CoverObservation.beginAction('popup-chapter-open');
    await enterPopupReader(listProbe, chapter: true);
    CoverObservation.beginAction('popup-chapter-return');
    await tester.binding.handlePopRoute();
    final returned = await popupReturnWindow(popupProbe);
    expectPopupContinuityWindow(returned, _colors['Alpha']!);
    expect(
        tester.state(find.byType(DownloadedComicInfoView)), same(sheetState));
    expect(tester.takeException(), isNull);
  });

  testDownloadFixture('11 弹窗共用侧栏宽屏：滑入完成后同源出图与 reader 返回', (tester) async {
    final boundary = GlobalKey();
    final listProbe =
        await open(tester, boundary, viewport: const Size(1000, 800));
    final alpha = StateController.find<DownloadPageLogic>()
        .baseComics
        .singleWhere((comic) => comic.name == 'Alpha');
    final subject = CoverObservation.digest(alpha.id);
    final listSample = listProbe.samples.lastWhere((sample) =>
        sample.subject == subject && sample.visible && sample.hasImage);
    await tester.tap(listProbe.card(alpha.id).hitTestable());
    final popupProbe = _PopupCoverProbe(tester, boundary);
    // 仅验侧栏滑入完成后的画面；最早滑入边缘帧不在本用例结论内。
    await tester.pumpAndSettle();
    final settled = await popupProbe.capture();
    expect(settled.eligible, isTrue, reason: '宽屏侧栏滑入完成后没有可采封面区域：$settled');
    expect(settled.hasImage, isTrue, reason: '宽屏侧栏滑入完成后封面没有图像：$settled');
    expect(_near(settled.compositePixel, _colors['Alpha']!, 8), isTrue,
        reason: '宽屏侧栏滑入完成后合成图不是 Alpha：$settled');
    expect(settled.sdk, listSample.sdk,
        reason: '宽屏侧栏滑入完成后应沿用动作前列表图的 SDK key：$settled');
    final sheetFinder =
        find.byType(DownloadedComicInfoView, skipOffstage: false);
    expect(sheetFinder, findsOneWidget);
    expect(tester.widget<DownloadedComicInfoView>(sheetFinder).sheetController,
        isNull);
    final sheetState = tester.state(sheetFinder);
    await enterPopupReader(listProbe, chapter: false);
    await tester.binding.handlePopRoute();
    final returned = await popupReturnWindow(popupProbe);
    expectPopupContinuityWindow(returned, _colors['Alpha']!);
    expect(tester.state(sheetFinder), same(sheetState));
    expect(tester.takeException(), isNull);
  });

  testDownloadFixture('11 弹窗 reader 返回缓存压力：只驱逐弹窗显示键 keepAlive', (tester) async {
    final boundary = GlobalKey();
    final listProbe = await open(tester, boundary);
    await openSheet(listProbe);
    await tester.pumpAndSettle();
    final popupProbe = _PopupCoverProbe(tester, boundary);
    final before = await popupProbe.capture();
    expect(before.eligible && before.hasImage, isTrue,
        reason: '压力动作前弹窗封面未稳定上屏：$before');
    expect(_near(before.compositePixel, _colors['Alpha']!, 8), isTrue,
        reason: '压力动作前弹窗不是 Alpha：$before');

    CoverObservation.beginAction('popup-reader-single-key-pressure-open');
    await enterPopupReader(listProbe, chapter: false);
    final imageFinder = find.descendant(
      of: find.byType(DownloadedComicInfoView, skipOffstage: false),
      matching: find.byType(Image, skipOffstage: false),
      skipOffstage: false,
    );
    expect(imageFinder, findsOneWidget);
    final imageElement = imageFinder.evaluate().single;
    final provider = (imageElement.widget as Image).image;
    final source = CoverObservation.sourceDigest(provider);
    final key = await tester.runAsync(
        () => provider.obtainKey(createLocalImageConfiguration(imageElement)));
    expect(key, isNotNull);
    expect(CoverObservation.sdkKeyDigest(key!), before.sdk,
        reason: '压力操作必须命中原弹窗实际显示键');
    expect(source, before.source, reason: '受控压力不得切换业务来源');

    final cache = PaintingBinding.instance.imageCache;
    final statusBefore = cache.statusForKey(key);
    expect(statusBefore.live, isTrue,
        reason: 'reader 活跃时弹窗显示键不再 live，无法验证单键 live 保留：$statusBefore');
    expect(statusBefore.keepAlive, isTrue,
        reason: 'reader 活跃时该弹窗键已无可驱逐 keepAlive 条目：$statusBefore');
    final evicted = cache.evict(key, includeLive: false);
    final statusAfter = cache.statusForKey(key);
    // ignore: avoid_print
    print('[11-popup-single-key-pressure] source=$source sdk=${before.sdk} '
        'evicted=$evicted before=$statusBefore after=$statusAfter');
    expect(evicted, isTrue, reason: '未能仅驱逐弹窗键的 keepAlive 条目');
    expect(statusAfter.keepAlive, isFalse,
        reason: '弹窗键 keepAlive 条目仍在：$statusAfter');
    expect(statusAfter.live, isTrue,
        reason: '单键压力不应清除仍有监听者的 live 图：$statusAfter');

    CoverObservation.beginAction('popup-reader-single-key-pressure-return');
    await tester.binding.handlePopRoute();
    final returned = await popupReturnWindow(popupProbe);
    expectPopupContinuityWindow(returned, _colors['Alpha']!);
    expect(returned.first.imageState, before.imageState,
        reason: '受控压力后原弹窗 Image State 未保留：${returned.first}');
    expect(tester.takeException(), isNull);
  });

  testDownloadFixture('11 弹窗 reader 返回强制单键失效：观察缓存状态与旧帧', (tester) async {
    final boundary = GlobalKey();
    final listProbe = await open(tester, boundary);
    await openSheet(listProbe);
    await tester.pumpAndSettle();
    final popupProbe = _PopupCoverProbe(tester, boundary);
    final before = await popupProbe.capture();
    expect(before.eligible && before.hasImage, isTrue,
        reason: '强制失效动作前弹窗封面未稳定上屏：$before');
    expect(_near(before.compositePixel, _colors['Alpha']!, 8), isTrue,
        reason: '强制失效动作前弹窗不是 Alpha：$before');

    await enterPopupReader(listProbe, chapter: false);
    final imageFinder = find.descendant(
      of: find.byType(DownloadedComicInfoView, skipOffstage: false),
      matching: find.byType(Image, skipOffstage: false),
      skipOffstage: false,
    );
    expect(imageFinder, findsOneWidget);
    final imageElement = imageFinder.evaluate().single;
    final provider = (imageElement.widget as Image).image;
    final source = CoverObservation.sourceDigest(provider);
    final key = await tester.runAsync(
        () => provider.obtainKey(createLocalImageConfiguration(imageElement)));
    expect(key, isNotNull);
    expect(CoverObservation.sdkKeyDigest(key!), before.sdk,
        reason: '强制失效必须只命中原弹窗显示键');
    expect(source, before.source, reason: '强制失效不得切换业务来源');

    final cache = PaintingBinding.instance.imageCache;
    final statusBefore = cache.statusForKey(key);
    expect(statusBefore.live, isTrue,
        reason: '强制失效前弹窗 key 不 live：$statusBefore');
    expect(statusBefore.keepAlive, isTrue,
        reason: '强制失效前弹窗 key 没有 keepAlive 条目：$statusBefore');
    final evicted = cache.evict(key, includeLive: true);
    final statusAfter = cache.statusForKey(key);
    // ignore: avoid_print
    print('[11-popup-forced-single-key] source=$source sdk=${before.sdk} '
        'evicted=$evicted before=$statusBefore after=$statusAfter');
    expect(evicted, isTrue, reason: '单键强制失效没有移除 cache/live 条目');
    expect(statusAfter.live, isFalse,
        reason: '强制失效后 live tracker 仍在：$statusAfter');
    expect(statusAfter.keepAlive, isFalse,
        reason: '强制失效后 keepAlive 条目仍在：$statusAfter');

    CoverObservation.beginAction('popup-reader-forced-single-key-return');
    await tester.binding.handlePopRoute();
    final returned = await popupReturnWindow(popupProbe);
    expectPopupContinuityWindow(returned, _colors['Alpha']!);
    final first = returned.first;
    expect(first.imageState, before.imageState,
        reason: '强制失效后原弹窗 Image State 未保留：$first');
    // ignore: avoid_print
    print('[11-popup-forced-single-key-first] pendingAtFirst='
        '${first.cache.contains('pending=true')} oldRawImage=${first.hasImage} '
        'oldPixel=${first.imagePixel} composite=${first.compositePixel} '
        'cache=${first.cache} state=${first.imageState}');
    expect(first.imagePixel, isNotNull,
        reason: '强制失效首返回帧没有旧 RawImage 像素：$first');
    expect(_near(first.imagePixel, _colors['Alpha']!, 8), isTrue,
        reason: '强制失效首返回帧旧图不再是 Alpha：$first');
    expect(tester.takeException(), isNull);
  });
}
