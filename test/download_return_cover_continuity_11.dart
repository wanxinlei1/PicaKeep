part of 'download_return_cover_continuity_06_test.dart';

const _screen11 = Rect.fromLTWH(0, 0, 400, 800);
const _step11 = Duration(milliseconds: 16);
const _pixelTolerance11 = 8;

Future<void> _mountDownloadFixture(WidgetTester tester, GlobalKey key,
    {bool suppressTapInk = false, bool withMeHost = false, Size? viewport}) {
  tester.view.physicalSize = viewport ?? _screen11.size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  return tester.pumpWidget(RepaintBoundary(
    key: key,
    child: MaterialApp(
      navigatorKey: App.navigatorKey,
      // 06 采样打开动画，需隔离触摸涟漪，不能将合法墨水层当作封面像素。
      theme: suppressTapInk
          ? ThemeData(
              splashFactory: NoSplash.splashFactory,
              highlightColor: Colors.transparent)
          : null,
      home: withMeHost
          ? const Scaffold(body: MePage())
          : const DownloadPage(forceLocal: true),
    ),
  ));
}

Finder _in11(Finder parent, Type type) => find.descendant(
    of: parent,
    matching: find.byType(type, skipOffstage: false),
    skipOffstage: false);

final _page11 = find.byType(DownloadPage, skipOffstage: false);
final _sheet11 = find.byType(DownloadedComicInfoView, skipOffstage: false);
Finder _card11(String id) =>
    find.byKey(ValueKey('download-card-$id'), skipOffstage: false);

class _Slot11 {
  const _Slot11(this.id, this.inner, this.rgba);
  final String id;
  final Rect inner;
  final List<int> rgba;
}

class _Occluder11 {
  const _Occluder11(this.name, this.rect, {this.edge = 0});
  final String name;
  final Rect rect;
  final double edge;

  @override
  String toString() => '$name:$rect';
}

class _Sample11 {
  const _Sample11(this.id, this.evidence, this.diagnosis, {this.problem});
  final String id, evidence, diagnosis;
  final String? problem;
  bool get verified => evidence == '露出' && problem == null;

  @override
  String toString() => '$id $evidence ${problem ?? ''} $diagnosis';
}

/// 每个动作建立独立窗口；不接收动作前帧，也不清除已记录的失败。
class _Window11 {
  _Window11(this.name, this.ids);
  final String name;
  final Set<String> ids;
  final firstVisible = <String, String>{};
  final firstVerified = <String, String>{};
  final counts = <String, int>{};
  final steps = <String>[];
  String? firstFailure;

  String? record(String step, List<_Sample11> samples) {
    steps.add(step);
    for (final sample in samples) {
      if (sample.evidence == '露出') {
        firstVisible.putIfAbsent(sample.id, () => step);
      }
      if (sample.verified) {
        firstVerified.putIfAbsent(sample.id, () => step);
        counts.update(sample.id, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final failed = samples.where((s) => s.problem != null);
    if (failed.isEmpty) return null;
    final failure = '$name/$step: ${failed.join(' | ')}';
    firstFailure ??= failure;
    return failure;
  }

  String? get failure =>
      firstFailure ??
      (firstVerified.keys.toSet().containsAll(ids)
          ? null
          : '$name 覆盖不足：应独立验证 $ids，实际 $firstVerified，步骤 $steps');
}

class _Probe11 {
  _Probe11(this.tester, this.boundary, this.anchor, this.slots,
      {required this.occluders,
      required this.barriers,
      this.listPosition,
      this.contextLabel = ''});

  final WidgetTester tester;
  final GlobalKey boundary;
  final Finder anchor;
  final List<_Slot11> slots;
  final List<_Occluder11> Function() occluders;
  final List<Color> Function() barriers;
  final double? Function()? listPosition;
  final String contextLabel;
  final timeline = <String>[];
  Set<String> get ids => slots.map((slot) => slot.id).toSet();

  static Rect safeInterior(Rect raw) => Rect.fromLTRB(
      raw.left + 12, raw.top + 12, raw.right - 12, raw.bottom - 12);

  static Rect? freezeSlot(Finder anchor, String id) {
    final card = _card11(id);
    final raw = _in11(card, RawImage).evaluate().firstOrNull?.renderObject;
    final viewport = anchor.evaluate().single.renderObject!;
    if (raw is! RenderImage || raw.image == null || !raw.hasSize) return null;
    final rect = safeInterior(MatrixUtils.transformRect(
        raw.getTransformTo(viewport), Offset.zero & raw.size));
    final onScreen =
        MatrixUtils.transformRect(viewport.getTransformTo(null), rect)
            .intersect(_screen11);
    return onScreen.width >= 20 && onScreen.height >= 20 ? rect : null;
  }

  String _diagnosis(String id) {
    final card = _card11(id);
    final element = card.evaluate().firstOrNull;
    final image = _in11(card, Image).evaluate().firstOrNull;
    final raw = _in11(card, RawImage).evaluate().firstOrNull?.renderObject;
    final provider = (image?.widget as Image?)?.image;
    final grid = _in11(_page11, SliverGrid).evaluate().firstOrNull;
    return 'grid=${identityHashCode(grid)} card=${identityHashCode(element)} '
        'imageState=${identityHashCode(image is StatefulElement ? image.state : null)} '
        'raw=${raw is RenderImage && raw.image != null} '
        'revision=${(image?.widget as Image?)?.key} '
        'source=${provider == null ? null : CoverObservation.sourceDigest(provider)} '
        'display=${provider == null ? null : CoverObservation.displayDigest(provider)} '
        'versions=${provider == null ? null : CoverObservation.managedVersions(CoverObservation.sourceKeyOf(provider))}';
  }

  /// 应露出区域只取决于冻结的槽位、列表锚点以及这一帧的真实遮挡。
  /// 本帧是否有目标卡只在算完几何之后检查，空白/错色也不参与选取采样点。
  Future<List<_Sample11>> capture(String step) async {
    final anchors = anchor.evaluate().toList();
    final render = anchors.singleOrNull?.renderObject;
    final clips = occluders();
    final masks = barriers();
    final offset = listPosition?.call();
    final root =
        tester.renderObject<RenderRepaintBoundary>(find.byKey(boundary));
    final shot = await tester.runAsync(() async {
      final image = await root.toImage(pixelRatio: 1);
      try {
        return (
          image.width,
          image.height,
          await image.toByteData(format: ui.ImageByteFormat.rawRgba)
        );
      } finally {
        image.dispose();
      }
    });
    final data = shot?.$3;
    final samples = <_Sample11>[];
    for (final slot in slots) {
      _Sample11 sample(String evidence, String detail, {String? problem}) =>
          _Sample11(slot.id, evidence, '$detail ${_diagnosis(slot.id)}',
              problem: problem);
      if (render is! RenderBox ||
          !render.attached ||
          !render.hasSize ||
          (listPosition != null && offset == null)) {
        samples.add(sample('不确定', 'anchor=$render offset=$offset',
            problem: '覆盖不足：无法独立定位列表槽位'));
        continue;
      }
      final viewport = _paintRect(render, _screen11);
      if (viewport.isEmpty) {
        final opaque =
            clips.any((clip) => clip.rect.intersect(_screen11) == _screen11);
        samples.add(sample(opaque ? '全遮挡' : '不确定', '$clips',
            problem: opaque ? null : '覆盖不足：列表不可绘制且未确认整屏遮挡'));
        continue;
      }
      final transformed = MatrixUtils.transformRect(
          render.getTransformTo(null), slot.inner.translate(0, -(offset ?? 0)));
      final visible = transformed.intersect(viewport);
      if (visible.isEmpty) {
        samples.add(sample('离屏', 'slot=$transformed viewport=$viewport'));
        continue;
      }
      var exposed = [visible];
      for (final clip in clips) {
        exposed = [for (final rect in exposed) ..._subtract(rect, clip.rect)];
      }
      if (exposed.isEmpty) {
        samples.add(sample('全遮挡', '$clips'));
        continue;
      }
      // 材质圆角、物理阴影以及抗锯齿交界不属于可独立核色的纯色内区。
      var interior = [visible];
      for (final clip in clips) {
        interior = [
          for (final rect in interior)
            ..._subtract(rect, clip.rect.inflate(clip.edge))
        ];
      }
      final points = [
        for (final rect in interior)
          if (rect.width >= 8 && rect.height >= 8)
            for (final x in const [.25, .5, .75])
              Offset(rect.left + 3 + (rect.width - 6) * x, rect.center.dy)
      ];
      if (points.isEmpty) {
        samples.add(
            sample('仅过渡边缘', 'slot=$visible exposed=$exposed occluders=$clips'));
        continue;
      }
      if (data == null || shot!.$1 != 400 || shot.$2 != 800) {
        samples.add(sample('露出', 'slot=$visible', problem: '覆盖不足：根层截图缺失或尺寸错误'));
        continue;
      }
      final rgba = slot.rgba;
      var color = Color.fromARGB(rgba[3], rgba[0], rgba[1], rgba[2]);
      for (final mask in masks) {
        color = Color.alphaBlend(mask, color);
      }
      final argb = color.toARGB32();
      final expected = [
        (argb >> 16) & 255,
        (argb >> 8) & 255,
        argb & 255,
        argb >> 24
      ];
      final actual = <List<int>>[];
      for (final point in points) {
        final local = root.globalToLocal(point);
        final offset = (local.dy.floor() * shot.$1 + local.dx.floor()) * 4;
        actual.add(List.generate(4, (i) => data.getUint8(offset + i)));
      }
      final card = _card11(slot.id);
      final exists = card.evaluate().isNotEmpty;
      final raw = _in11(card, RawImage).evaluate().firstOrNull?.renderObject;
      final problem = !exists
          ? '应露出但整卡缺失'
          : raw is! RenderImage || raw.image == null
              ? '应露出但未出图/退占位'
              : actual.any(
                      (pixel) => !_near(pixel, expected, _pixelTolerance11))
                  ? '合成像素不是目标作品'
                  : null;
      samples.add(sample(
          '露出', 'points=$points actual=$actual expected=$expected',
          problem: problem));
    }
    final logic = _page11.evaluate().isEmpty
        ? null
        : StateController.find<DownloadPageLogic>();
    timeline.add('$step offset=$offset masks=$masks clips=$clips '
        'service=${App.serviceRuntimeVersion.value} '
        'order=${logic?.comics.map((c) => c.id).join(",")} $samples');
    return samples;
  }

  Future<void> frame(_Window11 window, String step) async {
    await tester.pump(_step11);
    final tag = '${window.steps.length + 1}:$step';
    final problem = window.record(tag, await capture('${window.name}/$tag'));
    expect(problem, isNull, reason: _report());
    await _io11(tester);
  }

  void finish(_Window11 window) {
    expect(window.failure, isNull, reason: _report());
    final steps = window.steps.length <= 40
        ? window.steps
        : [window.steps.first, '…', window.steps.last];
    // ignore: avoid_print
    print('[11] $contextLabel ${window.name} frames=${window.steps.length} '
        'first=${window.firstVisible} verified=${window.counts} steps=$steps');
  }

  String _report() => [
        contextLabel,
        if (timeline.length > 8) '基线：${timeline.first}',
        ...timeline.takeLast11(8),
        'observer=${CoverObservation.events.takeLast11(12).join('\n')}',
      ].join('\n');
}

extension<T> on Iterable<T> {
  Iterable<T> takeLast11(int count) =>
      skip(length > count ? length - count : 0);
}

Future<void> _io11(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 3)));
}

final _viewport11 = _in11(_page11, Viewport);

double? _offset11() =>
    (_viewport11.evaluate().singleOrNull?.renderObject as RenderViewport?)
        ?.offset
        .pixels;

List<_Occluder11> _downloadOccluders11() {
  final result = <_Occluder11>[];
  void add(Element element, RenderObject? render, {double edge = 0}) {
    if (ModalRoute.of(element)?.offstage ?? false) return;
    final rect = _paintRect(render, _screen11);
    if (!rect.isEmpty) {
      result
          .add(_Occluder11('${element.widget.runtimeType}', rect, edge: edge));
    }
  }

  for (final type in [
    ComicReadingPage,
    LocalComicDetailPage,
    DownloadedComicInfoView
  ]) {
    for (final e in find.byType(type, skipOffstage: false).evaluate()) {
      add(e, e.renderObject, edge: type == DownloadedComicInfoView ? 8 : 16);
    }
  }
  for (final e in _in11(_page11, SliverPersistentHeader).evaluate()) {
    final render = e.renderObject;
    if (render is RenderSliverPersistentHeader) add(e, render.child, edge: 2);
  }
  for (final e in _in11(_page11, FloatingActionButton).evaluate()) {
    add(e, e.renderObject, edge: 8);
  }
  return result;
}

List<Color> _masks11() => [
      for (final e in find.byType(ModalBarrier, skipOffstage: false).evaluate())
        if (!(ModalRoute.of(e)?.offstage ?? false) &&
            !_paintRect(e.renderObject, _screen11).isEmpty &&
            (e.widget as ModalBarrier).color != null)
          (e.widget as ModalBarrier).color!,
    ];

const _extra11 = <String, List<int>>{
  'Scroll01': [189, 31, 163, 255],
  'Scroll02': [26, 174, 183, 255],
  'Scroll03': [242, 132, 19, 255],
  'Scroll04': [100, 59, 227, 255],
  'Scroll05': [15, 161, 94, 255],
  'Scroll06': [221, 66, 116, 255],
  'Scroll07': [139, 179, 33, 255],
  'Scroll08': [22, 82, 156, 255],
};

void _seedScroll11(String directory) {
  final db = sqlite3.open(p.join(directory, 'download.db'));
  try {
    var number = 1100;
    for (final (name, rgba) in _extra11.entries.map((e) => (e.key, e.value))) {
      number++;
      final dir = Directory(p.join(directory, name))..createSync();
      final png = img.encodePng(img.Image(width: 64, height: 96)
        ..clear(img.ColorRgba8(rgba[0], rgba[1], rgba[2], rgba[3])));
      File(p.join(dir.path, 'cover.png')).writeAsBytesSync(png);
      File(p.join(dir.path, '1.png')).writeAsBytesSync(png);
      db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
        'jm$number',
        name,
        'Author',
        1709999000000 + number,
        name,
        1.0,
        jsonEncode({
          'comicId': '$number',
          'name': name,
          'author': 'Author',
          'downloadedChapters': [0],
          'epNames': ['First']
        }),
      ]);
    }
  } finally {
    db.dispose();
  }
}

Future<void> _wait11(
    WidgetTester tester, bool Function() ready, String Function() why) async {
  for (var i = 0; i < 420; i++) {
    if (ready()) return;
    await _io11(tester);
    await tester.pump(_step11);
  }
  fail(why());
}

typedef _Fixture11 = ({
  _Probe11 probe,
  String itemId,
  String title,
  _Slot11 reveal,
  List<String> order,
  double offset
});

Future<_Fixture11> _open11(WidgetTester tester,
    {required bool scrolled}) async {
  appdata.settings[44] = '0,1.0';
  appdata.settings[26] = '11'; // 标题升序。
  final boundary = GlobalKey();
  await _mountDownloadFixture(tester, boundary);
  final logic = StateController.find<DownloadPageLogic>();
  await _wait11(tester, () => !logic.loading && logic.comics.length >= 10,
      () => '真实本地列表未加载完整');
  // 布局和封面入场完成后再发手势，避免加载层截获第一指。
  await tester.pumpAndSettle(_step11);
  if (scrolled) {
    final center = tester.getCenter(_viewport11);
    final gesture = await tester.startGesture(center);
    for (var i = 0; i < 6; i++) {
      await gesture.moveBy(const Offset(0, -100));
      await tester.pump(const Duration(milliseconds: 35));
    }
    await tester.pump(const Duration(milliseconds: 150));
    await gesture.up();
    await tester.pumpAndSettle(); // 只用于动作前建立静止基线。
    expect(_offset11(), greaterThan(328));
    // 手势位移不等于列表滚动量，且顶栏会改变卡片的屏幕坐标。
    // 只在采样前对齐首张目标卡，留出下一张，第三张由弹层遮挡。
    final anchor = logic.comics.firstWhere((item) => item.name == 'Scroll03');
    final centerY = tester.getCenter(_card11(anchor.id)).dy;
    final offset = tester.renderObject<RenderViewport>(_viewport11).offset;
    offset.jumpTo(offset.pixels + centerY - 150);
    await tester.pumpAndSettle(_step11);
    expect(_offset11(), greaterThan(328));
  } else {
    expect(_offset11(), 0);
  }
  final scroll = _offset11()!;
  final order = logic.comics.map((item) => item.id).toList();
  final titles = logic.comics.map((item) => item.name).toList();
  expect(titles, (List<String>.of(titles)..sort()));

  final colors = {..._colors, ..._extra11};
  final aboveSheet = <String, _Slot11>{};
  final belowSheet = <_Slot11>[];
  final geometry = <String, String>{};
  await _wait11(tester, () {
    aboveSheet.clear();
    belowSheet.clear();
    for (final item in logic.comics) {
      if (scrolled && !_extra11.containsKey(item.name)) continue;
      final local = _Probe11.freezeSlot(_viewport11, item.id);
      if (local == null) {
        geometry[item.name] = '未出帧或离屏';
        continue;
      }
      final viewport = tester.renderObject<RenderBox>(_viewport11);
      final rect =
          MatrixUtils.transformRect(viewport.getTransformTo(null), local);
      geometry[item.name] = '$rect';
      final slot =
          _Slot11(item.id, local.translate(0, scroll), colors[item.name]!);
      // 根据夹具 400×800、实际 60% 初始弹层选样；测量时改用实际当帧遮挡。
      if (rect.top >= 58 && rect.top < 296) aboveSheet[item.name] = slot;
      if (rect.top > 320 && rect.top < 530) belowSheet.add(slot);
    }
    return aboveSheet.length >= 2 && belowSheet.isNotEmpty;
  },
      () => '没有同时建立两张弹层上方目标卡及一张可随拖拽露出的已出帧卡：'
          'offset=$scroll, order=$order, geometry=$geometry');
  await tester.pumpAndSettle(_step11);
  final pair = aboveSheet.entries.take(2).toList();
  if (!scrolled) expect(pair.map((e) => e.key), ['Alpha', 'Beta']);
  final covers = [
    for (final entry in pair)
      tester.getRect(_in11(_card11(entry.value.id), RawImage).first)
  ];
  for (var i = 0; i < pair.length; i++) {
    final label = find.descendant(
        of: _card11(pair[i].value.id), matching: find.text(pair[i].key));
    final text = tester.getRect(label);
    expect(covers[i].right, lessThan(text.left));
    expect(text.center.dy, inInclusiveRange(covers[i].top, covers[i].bottom));
  }
  expect(covers[0].left, closeTo(covers[1].left, 1));
  expect(covers[0].bottom, lessThan(covers[1].top));
  final probe = _Probe11(
      tester, boundary, _viewport11, pair.map((e) => e.value).toList(),
      occluders: _downloadOccluders11,
      barriers: _masks11,
      listPosition: _offset11,
      contextLabel:
          '400×800 DPR1 单列详细 layout=0,1.0 sort=11 起始offset=$scroll order=$order');
  final reference = await probe.capture('动作前无覆盖参照');
  expect(reference.every((s) => s.verified), isTrue, reason: probe._report());
  return (
    probe: probe,
    itemId: pair.first.value.id,
    title: pair.first.key,
    reveal: belowSheet.first,
    order: order,
    offset: scroll
  );
}

Future<ModalRoute<dynamic>> _openSheet11(_Fixture11 fixture) async {
  final tester = fixture.probe.tester;
  await tester.tap(_card11(fixture.itemId).hitTestable());
  await tester.pumpAndSettle(); // 打开是准备动作；关闭/返回窗口不使用 settle。
  expect(_sheet11, findsOneWidget);
  final route = ModalRoute.of(_sheet11.evaluate().single)!;
  expect(route, isA<ModalBottomSheetRoute<dynamic>>());
  expect(route.isCurrent, isTrue);
  return route;
}

Future<void> _finishRoute11(
    _Probe11 probe, _Window11 window, Finder leaving, String phase) async {
  for (var i = 0; i < 40; i++) {
    await probe.frame(window, phase);
    if (leaving.evaluate().isEmpty) {
      await probe.frame(window, '静止对照');
      probe.finish(window);
      return;
    }
  }
  fail('${window.name} 40 帧后仍未退出\n${probe._report()}');
}

Future<void> _frameworkBack11(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
}

Future<void> _readerReturn11(_Fixture11 fixture, ModalRoute<dynamic> sheet,
    {required bool chapter}) async {
  final probe = fixture.probe;
  final tester = probe.tester;
  final entry = find.descendant(
      of: _sheet11, matching: find.text(chapter ? 'First' : '阅读'));
  await tester.ensureVisible(entry);
  await tester.pumpAndSettle();
  expect(entry.hitTestable(), findsOneWidget);
  await tester.tap(entry);
  final reader = find.byType(ComicReadingPage, skipOffstage: false);
  await _wait11(tester, () {
    final e = reader.evaluate().singleOrNull;
    return e != null &&
        ModalRoute.of(e)?.animation?.status == AnimationStatus.completed &&
        _in11(reader, RawImage)
            .evaluate()
            .any((e) => (e.renderObject as RenderImage).image != null);
  }, () => '未进入已显示本地阅读页');
  expect(
      tester.widget<ComicReadingPage>(reader).readingData.title, fixture.title);
  final window = _Window11('reader返回原弹层(框架返回)', probe.ids);
  CoverObservation.beginAction(window.name);
  await _frameworkBack11(tester);
  await _finishRoute11(probe, window, reader, '返回后');
  expect(ModalRoute.of(_sheet11.evaluate().single), same(sheet));
  expect(sheet.isCurrent, isTrue);
}

Future<void> _closeSheet11(_Fixture11 fixture, {required bool drag}) async {
  // 第三张卡在弹层内完全遮挡；加入关闭窗才能锁定首个新露出帧。
  final baseline = fixture.probe;
  final probe = _Probe11(baseline.tester, baseline.boundary, baseline.anchor,
      [...baseline.slots, fixture.reveal],
      occluders: baseline.occluders,
      barriers: baseline.barriers,
      listPosition: baseline.listPosition,
      contextLabel: baseline.contextLabel);
  final tester = probe.tester;
  final window = _Window11(drag ? '拖拽关闭' : '关闭弹层(框架返回)', probe.ids);
  final before = await probe.capture('关闭前参照');
  expect(before.singleWhere((s) => s.id == fixture.reveal.id).evidence, '全遮挡',
      reason: probe._report());
  CoverObservation.beginAction(window.name);
  if (drag) {
    final sheetRect = tester.getRect(_sheet11);
    // 底部按钮下沿的外层 BottomSheet 手势不与内层滚动竞争。
    final gesture =
        await tester.startGesture(sheetRect.bottomCenter - const Offset(0, 8));
    try {
      await probe.frame(window, '按下');
      for (final (index, dy) in [22.0, 44.0, 65.0, 79.0, 82.0].indexed) {
        await gesture.moveBy(Offset(0, dy));
        await probe.frame(window, '按住移动${index + 1}(dy=$dy)');
      }
      expect(tester.getRect(_sheet11).top, greaterThan(sheetRect.top + 120));
      expect(window.firstVerified[fixture.reveal.id], contains('按住移动'),
          reason: probe._report());
      await probe.frame(window, '松手前最后一帧');
    } finally {
      await gesture.up();
    }
  } else {
    await _frameworkBack11(tester);
  }
  await _finishRoute11(probe, window, _sheet11, drag ? '松手后' : '返回后');
  expect(ModalRoute.of(_page11.evaluate().single)!.isCurrent, isTrue);
}

void _register11Tests(String Function() fixtureDirectory) {
  group('11 单列详细封面', () {
    setUpAll(() => _seedScroll11(fixtureDirectory()));
    for (final scrolled in [false, true]) {
      for (final scenario in ['章节+拖拽', '阅读按钮+框架返回', '仅详情直接返回', '无阅读+拖拽']) {
        _testDownloadFixture('${scrolled ? '滚动后' : '初始位置'} $scenario',
            (tester) async {
          final fixture = await _open11(tester, scrolled: scrolled);
          final probe = fixture.probe;
          final sheet = await _openSheet11(fixture);
          switch (scenario) {
            case '章节+拖拽':
              await _readerReturn11(fixture, sheet, chapter: true);
              await _closeSheet11(fixture, drag: true);
            case '阅读按钮+框架返回':
              await _readerReturn11(fixture, sheet, chapter: false);
              await _closeSheet11(fixture, drag: false);
            case '仅详情直接返回':
              await tester.tap(find.text('查看详情'));
              await tester.pumpAndSettle();
              final detail =
                  find.byType(LocalComicDetailPage, skipOffstage: false);
              expect(detail, findsOneWidget);
              expect(_sheet11, findsNothing);
              expect(find.byType(ComicReadingPage), findsNothing);
              final window = _Window11('仅详情直接回列表(框架返回)', probe.ids);
              CoverObservation.beginAction(window.name);
              await _frameworkBack11(tester);
              await _finishRoute11(probe, window, detail, '返回后');
              expect(_sheet11, findsNothing);
              expect(
                  ModalRoute.of(_page11.evaluate().single)!.isCurrent, isTrue);
            case '无阅读+拖拽':
              final window = _Window11('打开弹层后不进阅读的静止参照', probe.ids);
              for (var i = 0; i < 5; i++) {
                await probe.frame(window, '无动作');
              }
              probe.finish(window);
              expect(find.byType(ComicReadingPage), findsNothing);
              await _closeSheet11(fixture, drag: true);
          }
          expect(_offset11(), closeTo(fixture.offset, .01));
          expect(
              StateController.find<DownloadPageLogic>().comics.map((c) => c.id),
              fixture.order);
          expect(tester.takeException(), isNull);
        });
      }
    }
    _register11NegativeControls();
  });
}

void _register11NegativeControls() {
  testWidgets('根层负控：首露出错色/空白、松手前空白、缺整卡不可冲销', (tester) async {
    tester.view.physicalSize = _screen11.size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final key = GlobalKey();
    final viewportKey = GlobalKey();
    const id = 'negative11';
    const art = Rect.fromLTWH(32, 100, 110, 150);
    final rgba = _colors['Alpha']!;
    final png = img.encodePng(img.Image(width: 4, height: 4)
      ..clear(img.ColorRgba8(rgba[0], rgba[1], rgba[2], rgba[3])));
    final image = (await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(png);
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    }))!;
    addTearDown(image.dispose);
    var opacity = 0.0;
    var shift = 0.0;
    var covered = false;
    final probe = _Probe11(tester, key, find.byKey(viewportKey),
        [_Slot11(id, _Probe11.safeInterior(art), rgba)],
        occluders: () => [if (covered) const _Occluder11('实体遮挡', art)],
        barriers: () => [Colors.black.withValues(alpha: opacity)],
        listPosition: () => shift);
    Future<List<_Sample11>> show(String frame,
        {Color? pixelFault,
        bool missingCard = false,
        bool missingAnchor = false}) async {
      await tester.pumpWidget(RepaintBoundary(
          key: key,
          child: Stack(
              key: missingAnchor ? null : viewportKey,
              alignment: Alignment.topLeft,
              fit: StackFit.expand,
              children: [
                const ColoredBox(color: Colors.white),
                if (!missingCard)
                  Positioned.fromRect(
                      rect: art.translate(0, -shift),
                      child: SizedBox(
                          key: const ValueKey('download-card-$id'),
                          child: RawImage(image: image, fit: BoxFit.fill))),
                if (pixelFault != null)
                  Positioned.fromRect(
                      rect: art, child: ColoredBox(color: pixelFault)),
                if (covered)
                  Positioned.fromRect(
                      rect: art, child: const ColoredBox(color: Colors.white)),
                ColoredBox(color: Colors.black.withValues(alpha: opacity)),
              ])));
      return probe.capture(frame);
    }

    // RawImage 保持正确，仅篡改最终合成。恢复后的真实截图仍不得冲销指定帧。
    for (final (step, color, missing, failure)
        in <(String, Color?, bool, String)>[
      ('1:首露出空白', Colors.white, false, '合成像素不是目标作品'),
      ('1:首露出串图', const Color.fromARGB(255, 25, 118, 210), false, '合成像素不是目标作品'),
      ('3:松手前最后一帧', Colors.white, false, '合成像素不是目标作品'),
      ('1:首露出缺卡', null, true, '应露出但整卡缺失'),
    ]) {
      final action = _Window11('注入', {id});
      expect((await show('动作前')).single.verified, isTrue);
      if (step.startsWith('3:')) {
        expect(action.record('1:按下', await show('按下')), isNull);
        expect(action.record('2:按住移动', await show('按住移动')), isNull);
      }
      final injected =
          await show(step, pixelFault: color, missingCard: missing);
      expect(injected.single.diagnosis, contains('raw=${!missing}'));
      expect(action.record(step, injected),
          allOf(contains(step), contains(failure)));
      expect(action.record('4:松手后恢复', await show('恢复')), isNull);
      expect(action.failure, allOf(contains(step), contains(failure)));
    }

    final masked = _Window11('正常遮罩变化', {id});
    for (final alpha in [.54, .27, 0.0]) {
      opacity = alpha;
      expect(masked.record('scrim=$alpha', await show('scrim')), isNull);
    }
    expect(masked.counts[id], 3);
    expect(masked.failure, isNull);

    final blocked = _Window11('只有动作前可见', {id});
    expect((await show('动作前')).single.verified, isTrue);
    covered = true;
    final hidden = await show('全遮挡');
    expect(hidden.single.evidence, '全遮挡');
    expect(blocked.record('1:全遮挡', hidden), isNull);
    expect(blocked.failure, contains('覆盖不足'));
    covered = false;
    shift = 400;
    final offscreen = await show('离屏');
    expect(offscreen.single.evidence, '离屏');
    expect(blocked.record('2:离屏', offscreen), isNull);
    shift = 0;
    expect(blocked.record('3:无法定位', await show('锚点缺失', missingAnchor: true)),
        contains('覆盖不足：无法独立定位列表槽位'));
    expect(blocked.record('4:恢复', await show('恢复')), isNull);
    expect(blocked.failure, contains('3:无法定位'));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
