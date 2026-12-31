// 06 S0b：真实 DownloadPage / DB / 文件 / 路由的逐卡动态采证。
// A 详情返回；B 阅读返回再开/收弹层；C 阅读返回不再动作；
// D 点击异色推荐作品再阅读返回；E 插入 DB + 生产通知（受控模拟下载完成）。
// 不清缓存造自然 miss，不另 resolve/下载，不把可画帧当作上屏证明。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/cover_thumbnail_cache.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/pages/download_page.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:picakeep/pages/me_page.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

part 'download_return_cover_continuity_11.dart';
part 'download_preview_cover_continuity_11.dart';
part 'download_return_me_host_11_cases.dart';

const _colors = <String, List<int>>{
  'Alpha': [211, 47, 47, 255],
  'Beta': [25, 118, 210, 255],
  'Gamma': [56, 142, 60, 255],
};

/// 真实 `PathProviderPlatform`：本测试只用 workspace 下三个私有目录。
///
/// 生产链路里 `LocalLibrary._localCacheRoot`、`download.dart` 等直接走
/// `getApplicationSupportDirectory`，并不读 `App.init` 的 override；fixture 若只
/// 传 `dataPathOverride`，reload 会以 MissingPluginException 失败、列表为空，
/// 那是测试环境缺失，不是产品行为。support 必须等于 `App.dataPath`（workspace/app）。
class _WorkspacePathProvider extends PathProviderPlatform {
  _WorkspacePathProvider(this.workspace) {
    // 提前建立三个私有目录，路径请求本身不再做文件 IO。
    for (final name in const ['app', 'cache', 'tmp']) {
      _dir(name);
    }
  }

  final Directory workspace;

  Directory _dir(String name) {
    final dir = Directory(p.join(workspace.path, name));
    // 任何越出 workspace 的解析都属于 fixture 失误，必须当场失败而不是写用户目录。
    if (!p.isWithin(workspace.absolute.path, dir.absolute.path)) {
      throw StateError('PathProvider fixture 越出 workspace: ${dir.path}');
    }
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  @override
  Future<String?> getApplicationSupportPath() async => _dir('app').path;

  @override
  Future<String?> getApplicationCachePath() async => _dir('cache').path;

  @override
  Future<String?> getTemporaryPath() async => _dir('tmp').path;
}

class _FrameSample {
  const _FrameSample(
      {required this.subject,
      required this.tick,
      required this.visible,
      required this.hasImage,
      required this.pixel,
      required this.screenPixel,
      required this.expectedScreen,
      required this.source,
      required this.display,
      required this.sdk,
      required this.versions,
      required this.pending,
      required this.keepAlive,
      required this.live,
      required this.revision});
  final String subject;
  final int tick;
  final bool visible, hasImage, pending, keepAlive, live;
  final List<int>? pixel, screenPixel, expectedScreen;
  final String source, display, sdk, versions;
  final int revision;
  @override
  String toString() =>
      'card=$subject tick=$tick visible=$visible image=$hasImage '
      'source=$source display=$display sdk=$sdk versions=$versions revision=$revision '
      'cache[$pending,$keepAlive,$live] pixel=$pixel screen=$screenPixel expected=$expectedScreen';
}

bool _near(List<int>? actual, List<int> expected, [int tolerance = 0]) =>
    actual != null &&
    actual.length == expected.length &&
    List.generate(expected.length,
        (i) => (actual[i] - expected[i]).abs() <= tolerance).every((v) => v);

String? _continuityFailure(_FrameSample sample, List<int> expected) {
  if (!sample.visible) return null;
  if (!sample.hasImage) return 'warm 作品在可见首帧退占位';
  if (!_near(sample.pixel, expected)) return 'warm 作品显示了别的作品像素';
  // expectedScreen == null 表示该帧仍在转场里，合成结果无法静态推算，屏幕像素
  // 这一条不成立也不推翻。真正"屏幕画出目标作品"由 finish() 的静止帧强制核对。
  if (sample.expectedScreen != null &&
      !_near(sample.screenPixel, sample.expectedScreen!, 8)) {
    return '实际屏幕未画出目标作品';
  }
  return null;
}

/// 先求真实 paint 矩形，再逐层交屏幕/viewport/clip；有 size 的离屏卡不算可见。
Rect _paintRect(RenderObject? render, Rect screen) {
  if (render is! RenderBox ||
      !render.attached ||
      !render.hasSize ||
      render.size.isEmpty) {
    return Rect.zero;
  }
  var rect = MatrixUtils.transformRect(
          render.getTransformTo(null), Offset.zero & render.size)
      .intersect(screen);
  RenderObject child = render;
  for (RenderObject? parent = child.parent;
      parent != null;
      child = parent, parent = parent.parent) {
    if (parent is RenderOffstage && parent.offstage) return Rect.zero;
    if (parent is RenderOpacity && parent.opacity == 0) return Rect.zero;
    final clip = parent.describeApproximatePaintClip(child);
    if (clip != null) {
      rect = rect.intersect(
          MatrixUtils.transformRect(parent.getTransformTo(null), clip));
    }
  }
  return rect.isEmpty ? Rect.zero : rect;
}

// 退出测试前仍需推进 fake 帧并给真实文件 I/O 留机会，不能把该测试的 Future
// 留给下一条用例。先卸载 UI；不在受测动作窗口里介入缓存或后台队列。
Future<void> _unmountDownloadFixture(WidgetTester tester) async {
  final images = PaintingBinding.instance.imageCache;
  // 先让已提交的可见解码在所属用例内完成，再释放组件订阅。
  for (var i = 0; i < 180 && images.pendingImageCount != 0; i++) {
    await _io11(tester);
    await tester.pump(_step11);
  }
  await tester.pumpWidget(const SizedBox.shrink());
  for (var pass = 0; pass < 2; pass++) {
    var drained = false;
    final pending = () async {
      await CoverThumbnailCache.waitForProviderPersistenceForTesting();
      await CoverThumbnailCache.waitForMaintenanceForTesting();
      await flushWorkCoverPreparation();
      await flushLocalCoverOwnerPublications();
      await coverOwnerBindingsSettledForTesting();
      await CoverCache.instance.flush();
      await ImageDiskQuota.shared.drain();
    }()
        .whenComplete(() => drained = true);
    bool idle() =>
        drained &&
        !ImageWorkScheduler.shared.hasWork &&
        images.pendingImageCount == 0 &&
        ImageDiskQuota.shared.pendingOperations == 0;
    for (var i = 0; i < 350 && !idle(); i++) {
      await _io11(tester);
      await tester.pump(_step11);
    }
    expect(idle(), isTrue,
        reason: '夹具后台队列未排空：drained=$drained '
            'images=${images.pendingImageCount} '
            'work=${ImageWorkScheduler.shared.pendingCount} '
            'quota=${ImageDiskQuota.shared.pendingOperations}');
    await pending;
  }
  images.clear();
  images.clearLiveImages();
  BaseImageProvider.clearCache();
}

void _testDownloadFixture(String description, WidgetTesterCallback body) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      await _unmountDownloadFixture(tester);
    }
  });
}

List<Rect> _subtract(Rect rect, Rect cover) {
  final overlap = rect.intersect(cover);
  if (overlap.isEmpty) return [rect];
  return [
    Rect.fromLTRB(rect.left, rect.top, rect.right, overlap.top),
    Rect.fromLTRB(rect.left, overlap.bottom, rect.right, rect.bottom),
    Rect.fromLTRB(rect.left, overlap.top, overlap.left, overlap.bottom),
    Rect.fromLTRB(overlap.right, overlap.top, rect.right, overlap.bottom)
  ].where((r) => !r.isEmpty).toList();
}

class _Probe {
  _Probe(this.tester, this.boundary, this.expected);
  final WidgetTester tester;
  final GlobalKey boundary;
  // 作品 id 与颜色在动作前锁定；此集合永不因返回或新卡插入而重置。
  final Map<String, List<int>> expected;
  final Map<String, Rect> _lastRects = {};
  // 已通过"静止帧屏幕像素"核对的卡（存 subject 摘要）；finish() 要求覆盖全部。
  final Set<String> screenVerified = {};
  // 每张卡第一次被观测到的身份（source/versions）。warm 资格是否被重置，
  // 关键就看动作后这两项有没有变 —— 失败时直接diff 出来，不用再猜。
  final Map<String, String> _baseline = {};
  final List<_FrameSample> samples = [];
  int tick = 0;
  Finder card(String id) =>
      find.byKey(ValueKey('download-card-$id'), skipOffstage: false);

  Future<List<_FrameSample>> capture({bool enforce = true}) async {
    final screen =
        Offset.zero & (tester.view.physicalSize / tester.view.devicePixelRatio);
    final root =
        tester.renderObject<RenderRepaintBoundary>(find.byKey(boundary));
    final shot = (await tester.runAsync(() => root.toImage(pixelRatio: 1)))!;
    final screenBytes = (await tester
        .runAsync(() => shot.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    final shotWidth = shot.width;
    final shotHeight = shot.height;
    shot.dispose();
    final occluders = <Rect>[];
    // 与遮挡矩形同步收集相关路由的动画：转场期间屏幕像素是封面与转场的混合色，
    // 只有全部动画都进入终态（completed / dismissed）时，静态色叠加才算得准。
    final routeAnimations = <Animation<double>?>[];
    void collectRoute(Element? element) {
      final route = element == null ? null : ModalRoute.of(element);
      routeAnimations
        ..add(route?.animation)
        ..add(route?.secondaryAnimation);
    }

    // opaque 页面转场只遮挡实际覆盖的区域，不能等 pop 完毕才开始采样。
    for (final type in [LocalComicDetailPage, ComicReadingPage, BottomSheet]) {
      for (final element in find.byType(type, skipOffstage: false).evaluate()) {
        if (ModalRoute.of(element)?.offstage ?? false) continue;
        final rect = _paintRect(element.renderObject, screen);
        if (!rect.isEmpty) occluders.add(rect);
        collectRoute(element);
      }
    }
    final pageElements =
        find.byType(DownloadPage, skipOffstage: false).evaluate();
    for (final element in pageElements) {
      collectRoute(element);
    }
    bool terminal(Animation<double>? animation) =>
        animation == null ||
        animation.status == AnimationStatus.completed ||
        animation.status == AnimationStatus.dismissed;
    final settled = routeAnimations.every(terminal);
    final barriers = <Color>[];
    for (final element
        in find.byType(ModalBarrier, skipOffstage: false).evaluate()) {
      final color = (element.widget as ModalBarrier).color;
      if (color != null && !_paintRect(element.renderObject, screen).isEmpty) {
        barriers.add(color);
      }
    }
    final batch = <_FrameSample>[];
    for (final entry in expected.entries) {
      final finder = card(entry.key);
      final elements = finder.evaluate().toList();
      final element = elements.isEmpty ? null : elements.single;
      final images = element == null
          ? <Element>[]
          : find
              .descendant(
                  of: finder, matching: find.byType(Image, skipOffstage: false))
              .evaluate()
              .toList();
      final imageElement = images.isEmpty ? null : images.first;
      final provider = (imageElement?.widget as Image?)?.image;
      final raws = element == null
          ? <Element>[]
          : find
              .descendant(
                  of: finder,
                  matching: find.byType(RawImage, skipOffstage: false))
              .evaluate()
              .toList();
      final raw = raws.isEmpty ? null : raws.first.renderObject as RenderImage;
      var rect = _paintRect(raw ?? element?.renderObject, screen);
      if (element != null && !rect.isEmpty) _lastRects[entry.key] = rect;
      if (element == null) rect = _lastRects[entry.key] ?? Rect.zero;
      final page = find.byType(DownloadPage, skipOffstage: false).evaluate();
      final route = element == null
          ? (page.isEmpty ? null : ModalRoute.of(page.single))
          : ModalRoute.of(element);
      if (route?.offstage ?? false) rect = Rect.zero;
      var regions = [rect];
      for (final cover in occluders) {
        regions = [for (final r in regions) ..._subtract(r, cover)];
      }
      regions = regions.where((r) => r.width >= 12 && r.height >= 12).toList()
        ..sort((a, b) => (b.width * b.height).compareTo(a.width * a.height));
      final visible = regions.isNotEmpty;
      List<int>? screenPixel;
      List<int>? expectedScreen;
      if (visible) {
        // 每次按当前可见片段重算采样点：新增/重排卡片后旧坐标可能已不属于本卡。
        final area = regions.first.deflate(4);
        // 避开简略卡底部标题渐变和圆角，取可见片段上半部的内部像素。
        final point = root
            .globalToLocal(Offset(area.center.dx, area.top + area.height * .3));
        final x = point.dx.floor().clamp(0, shotWidth - 1);
        final y = point.dy.floor().clamp(0, shotHeight - 1);
        final sampled = screenBytes.buffer
            .asUint8List()
            .sublist((y * shotWidth + x) * 4, (y * shotWidth + x) * 4 + 4);
        screenPixel = sampled;
        // 单点采样可能落在卡片边缘/圆角的覆盖率过渡上，此时该像素既不是本作品
        // 的纯色、也无法用"作品色 × 遮罩"静态推算。128 轮的实测就是这种情况：
        //   期望 [97,22,22]（= 纯红 [211,47,47] 叠 black54，逐通道吻合，公式可信）
        //   实测 [95,49,49] —— R 变暗 (−2)、G/B 变亮 (+27)
        // 方向自相矛盾：R 要求"更暗"，G/B 要求"更亮"，**不存在任何单一遮罩/单一
        // 混合比例能同时满足三个通道**（按弹层底色 [232,222,248] 反解，R 得 t<0、
        // G≈0.34、B≈0.30）。因此本像素不可静态推算；至于它具体由什么合成
        // （抗锯齿覆盖率、局部裁剪、还是别的合成层）**未验证，不作结论**。
        // 唯一站得住的判断：这一像素不可信，不是产品画错。
        // 因此只在采样点周围 3×3 全等（确属纯色内部）时才认这份像素，
        // 否则该帧不核对屏幕（expectedScreen 留空）。
        // 另：clamp 下界若写成 `clamp(1, w-2)`，在图宽 < 3 时上界小于下界会抛
        // ArgumentError。本文件的截图固定 400×800 不会触发，此处属**防御性预防**
        // （并非本轮实测到的缺陷）：先按 0..w-1 取点，再判断能否做 3×3。
        var uniform =
            x >= 1 && y >= 1 && x <= shotWidth - 2 && y <= shotHeight - 2;
        if (uniform) {
          final bytes = screenBytes.buffer.asUint8List();
          for (var dy = -1; dy <= 1 && uniform; dy++) {
            for (var dx = -1; dx <= 1 && uniform; dx++) {
              final o = ((y + dy) * shotWidth + (x + dx)) * 4;
              for (var c = 0; c < 4; c++) {
                if (bytes[o + c] != sampled[c]) {
                  uniform = false;
                  break;
                }
              }
            }
          }
        }
        // 期望值只在"合成结果可静态推算"的帧上给出：转场进行中整页会被缩放/
        // 淡入，屏幕像素是封面与转场的混合色，用遮罩色叠加算不出真值。留空表示
        // "这一帧不核对屏幕"，由 finish() 强制要求每张卡都在静止帧上核对过一次。
        if (settled && uniform) {
          var color = Color.fromARGB(
              entry.value[3], entry.value[0], entry.value[1], entry.value[2]);
          for (final barrier in barriers) {
            color = Color.alphaBlend(barrier, color);
          }
          final argb = color.toARGB32();
          expectedScreen = [
            (argb >> 16) & 255,
            (argb >> 8) & 255,
            argb & 255,
            (argb >> 24) & 255
          ];
        }
      }
      List<int>? pixel;
      if (raw?.image != null) {
        final data = (await tester.runAsync(
            () => raw!.image!.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
        pixel = data.buffer.asUint8List().take(4).toList();
      }
      Object? key;
      if (provider != null) {
        key = await tester.runAsync(() =>
            provider.obtainKey(createLocalImageConfiguration(imageElement!)));
      }
      final status = key == null
          ? null
          : PaintingBinding.instance.imageCache.statusForKey(key);
      final image = imageElement?.widget as Image?;
      final sample = _FrameSample(
          subject: CoverObservation.digest(entry.key),
          tick: tick,
          visible: visible,
          hasImage: raw?.image != null,
          pixel: pixel,
          screenPixel: screenPixel,
          expectedScreen: expectedScreen,
          source: provider == null
              ? 'unknown'
              : CoverObservation.sourceDigest(provider),
          display: provider == null
              ? 'unknown'
              : CoverObservation.displayDigest(provider),
          sdk: key == null ? 'unknown' : CoverObservation.sdkKeyDigest(key),
          versions: provider == null
              ? 'unknown'
              : CoverObservation.managedVersions(
                          CoverObservation.sourceKeyOf(provider))
                      ?.join(',') ??
                  'unknown',
          pending: status?.pending ?? false,
          keepAlive: status?.keepAlive ?? false,
          live: status?.live ?? false,
          revision: image?.key is ValueKey<int>
              ? (image!.key as ValueKey<int>).value
              : -1);
      batch.add(sample);
      // 首帧身份基线：动作返回后 provider 若换了 source/versions，warm 资格
      // 就被重置了。这里只记录，供失败原因对比，不参与判定。
      _baseline.putIfAbsent(sample.subject,
          () => 'source=${sample.source} versions=${sample.versions}');
      if (enforce) {
        expect(_continuityFailure(sample, entry.value), isNull,
            reason: '$sample\n'
                '身份基线=${_baseline[sample.subject]} '
                '当前 identityChanged='
                '${_baseline[sample.subject] != 'source=${sample.source} versions=${sample.versions}'}\n'
                '此前全部帧：\n${samples.join('\n')}');
      }
      // 只有"可见 + 有帧 + 像素属于本作品 + 屏幕静止且已逐像素核对"才算这张卡
      // 的封面上屏证据成立。转场帧不计入，但也不会被当成通过。
      if (sample.visible &&
          sample.hasImage &&
          _near(sample.pixel, entry.value) &&
          sample.expectedScreen != null &&
          _near(sample.screenPixel, sample.expectedScreen!, 8)) {
        screenVerified.add(sample.subject);
      }
    }
    tick++;
    samples.addAll(batch);
    return batch;
  }

  Future<void> frames(int count, {bool enforce = true}) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      await capture(enforce: enforce);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 3)));
    }
  }

  Future<void> until(bool Function() done, {int limit = 300}) async {
    for (var i = 0; i < limit; i++) {
      await frames(1);
      if (done()) return;
    }
    expect(done(), isTrue, reason: '真实路由/数据状态未达成');
  }

  Future<void> action(String label, Future<void> Function() act,
      {int frames = 24}) async {
    CoverObservation.beginAction(label);
    await act();
    // act 不得先 pump；首个提交帧即由这里采集，warm 资格贯穿后续窗口。
    await this.frames(frames);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedSettings = List<String>.of(appdata.settings);
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedMode = managedDataSourceMode;
  final savedPaths = PathProviderPlatform.instance;
  late Directory workspace;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('cover_continuity_06_');
    // 必须在 App.init 之前安装：init 的 override 只决定 App.dataPath，
    // 页面的 reload 仍按 PathProvider 读 support/cache。
    PathProviderPlatform.instance = _WorkspacePathProvider(workspace);
    await App.init(
        dataPathOverride: p.join(workspace.path, 'app'),
        cachePathOverride: p.join(workspace.path, 'cache'));
    // support 必须就是 App.dataPath 指向的 workspace/app，二者不得各指一处。
    expect(p.equals(App.dataPath, p.join(workspace.path, 'app')), isTrue,
        reason: 'App.dataPath 与 PathProvider support 必须指向同一处');
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    setManagedDataRootOverride(workspace.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[downloadedLibraryViewSettingIndex] = 'local';
    appdata.settings[22] = p.join(workspace.path, 'downloads');
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    appdata.settings[localDetailRecommendationSettingIndex] = '4'; // 相同标签。
    await HistoryManager().init();
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoritesManager().init(dataRoots: [workspace.path]);
    await Directory(appdata.settings[22]).create(recursive: true);
    for (final entry in <String, (int, int, int, int, int)>{
      'Alpha': (211, 47, 47, 64, 96),
      'Beta': (25, 118, 210, 80, 120),
    }.entries) {
      final (r, g, b, w, h) = entry.value;
      final dir = await Directory(p.join(appdata.settings[22], entry.key))
          .create(recursive: true);
      final bytes = img.encodePng(
          img.Image(width: w, height: h)..clear(img.ColorRgba8(r, g, b, 255)));
      await File(p.join(dir.path, 'cover.png')).writeAsBytes(bytes);
      await File(p.join(dir.path, '1.png')).writeAsBytes(bytes);
    }
    final db = sqlite3.open(p.join(appdata.settings[22], 'download.db'));
    try {
      db.execute(
          'CREATE TABLE download(id TEXT PRIMARY KEY,title TEXT,subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
      for (final entry in {'jm1001': 'Alpha', 'jm1002': 'Beta'}.entries) {
        db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
          entry.key,
          entry.value,
          'Author',
          entry.key == 'jm1001' ? 1710000000000 : 1710000001000,
          entry.value,
          1.0,
          jsonEncode({
            'comicId': entry.key.substring(2),
            'name': entry.value,
            'author': 'Author',
            'downloadedChapters': [0],
            'tagList': ['fixture-topic'],
            'epNames': ['First']
          })
        ]);
      }
    } finally {
      db.dispose();
    }
    // 账本与保护快照属于组级资源，初始化不得落进第一条 widget 测试的短生命周期。
    await CoverCache.instance.refreshProtection();
  });
  tearDownAll(() async {
    downloadManager.dispose();
    LocalTrashStore.instance.dispose();
    HistoryManager().dispose();
    // tearDownAll 在断言失败时同样执行；先排空/关 sidecar，再关 legacy 句柄。
    await LocalFavoritesManager().settleQueue();
    await LocalFavoriteGroupService.instance.dispose();
    await LocalFavoritesManager().dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    await CoverCache.instance.flush();
    await ImageDiskQuota.overrideForTesting?.drain();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    await closeCoverLifecycleFixture();
    // 恢复全局平台实现，避免把 fixture 目录泄漏给同一 worker 的后续测试。
    PathProviderPlatform.instance = savedPaths;
    ImageDiskQuota.overrideForTesting = savedQuota;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    // Windows 下文件句柄可能晚于异步完成通知释放；只重试本组创建的临时目录。
    for (var i = 0; i < 12; i++) {
      try {
        await workspace.delete(recursive: true);
        break;
      } on FileSystemException {
        if (i == 11) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    }
  });
  setUp(() {
    CoverObservation.setEnabled(true);
    CoverObservation.clear();
    appdata.settings[44] = '1';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    // 每条用例必须拿到一个全新的配额串行链。
    //
    // `ImageDiskQuota._serial` 是实例级的串行队列，`_pendingOperations` 只在被
    // 排队的那次操作真正跑完时才回落。封面发布末尾会顺带触发一次目录清点
    // （`storeBytes` → `refresh()`），它读的是真实磁盘。用例结束前若那次真实 IO
    // 没跑完，收尾的 `complete` 就永远不会执行：`_tail` 从此不再完成，后面所有
    // `admitPublication` 都排在永不到来的前序操作之后 —— 封面字节写不出去，
    // provider 一直是 pending，再怎么 pump 也采不到帧。这正是"路径A能出帧、
    // 路径B及其后每条用例首帧就 image=false"的成因，属于跨用例的 fixture 串扰，
    // 不是产品回退。每条用例换新实例即可隔离。
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
  });
  tearDown(() {
    CoverObservation.setEnabled(false);
    CoverObservation.clear();
  });

  // 冷详情必须先于共享 LocalLibraryManager 的任何初始化。
  _registerDownloadReturnMeHost11Cases();

  Future<_Probe> open(WidgetTester tester, GlobalKey boundary,
      {Size? viewport}) async {
    await _mountDownloadFixture(tester, boundary,
        suppressTapInk: true, viewport: viewport);
    // 下载页的卡是 `_DownloadedPageComicTile`（`DownloadedComicTile` 的子类），
    // 而 `find.byType` 只匹配 `runtimeType == widgetType`。原先写
    // `find.byType(DownloadedComicTile)` 恒为空，这个"等两卡出帧"的循环一次都
    // 没命中过，只是空转 400 轮就往下走 —— warm 前置因此从未被真正建立，
    // 首帧采到的自然是 `image=false`。改成按基类判定的谓词，循环才会真正等到
    // 两卡都有帧再返回。
    final tiles = find.byWidgetPredicate((w) => w is DownloadedComicTile);
    for (var i = 0; i < 400; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
      final raws = find.descendant(
          of: tiles, matching: find.byType(RawImage, skipOffstage: false));
      if (raws.evaluate().length >= 2 &&
          raws
              .evaluate()
              .every((e) => (e.renderObject as RenderImage).image != null)) {
        break;
      }
    }
    final logic = StateController.find<DownloadPageLogic>();
    // 只读加强：先证明真实列表已含两本既有作品，失败时报告实际列表，
    // 避免后面的 singleWhere 把"reload 没成功"误报成 No element。
    expect(logic.baseComics.map((item) => item.name),
        containsAll(<String>['Alpha', 'Beta']),
        reason: '已下载列表必须先列出真实 Alpha/Beta；空或缺失即 reload 未完成，不得 skip');
    expect(
        logic.baseComics
            .where((item) => item.name == 'Alpha' || item.name == 'Beta')
            .map((item) => item.id)
            .toSet(),
        hasLength(2),
        reason: 'Alpha/Beta 必须各自对应独立作品 id');
    final expected = <String, List<int>>{};
    for (final name in ['Alpha', 'Beta']) {
      final item = logic.baseComics.singleWhere((item) => item.name == name);
      expected[item.id] = _colors[name]!;
    }
    final probe = _Probe(tester, boundary, expected);
    // 只在开始操作前等入场与首帧淡入结束，返回过程仍逐帧采样。
    await tester.pumpAndSettle(_step11);
    final warm = await probe.capture();
    expect(warm, hasLength(2));
    expect(
        warm.every((s) =>
            s.visible &&
            s.hasImage &&
            s.sdk != 'unknown' &&
            s.versions != 'unknown'),
        isTrue,
        reason: '动作前必须逐卡验证上屏及真实 wrapper/key/版本：$warm');
    return probe;
  }

  NavigatorState navigator(WidgetTester tester) =>
      tester.state<NavigatorState>(find.byType(Navigator).first);
  bool present(Type type) => find.byType(type).evaluate().isNotEmpty;
  Future<void> openSheet(_Probe probe) async {
    final alpha = StateController.find<DownloadPageLogic>()
        .baseComics
        .singleWhere((item) => item.name == 'Alpha');
    await probe.action(
        'sheet-open', () => probe.tester.tap(probe.card(alpha.id)));
    expect(find.text('查看详情'), findsOneWidget);
  }

  Future<void> pop(_Probe probe, Type type) async {
    final leaving = probe.tester.widget(find.byType(type).last);
    await probe.action('pop-$type', () async {
      navigator(probe.tester).pop();
    });
    await probe.until(
        () => find.byWidget(leaving, skipOffstage: false).evaluate().isEmpty);
  }

  Future<void> read(_Probe probe,
      {String title = 'Alpha', Finder? entry}) async {
    final button = (entry ?? find.text('阅读')).hitTestable();
    expect(button, findsOneWidget);
    await probe.action('reader-open', () => probe.tester.tap(button));
    await probe.until(() => present(ComicReadingPage));
    expect(
        probe.tester
            .widget<ComicReadingPage>(find.byType(ComicReadingPage))
            .readingData
            .title,
        title);
    await probe.until(() => find
        .descendant(
            of: find.byType(ComicReadingPage), matching: find.byType(RawImage))
        .evaluate()
        .any((e) => (e.renderObject as RenderImage).image != null));
    final raw = find
        .descendant(
            of: find.byType(ComicReadingPage), matching: find.byType(RawImage))
        .evaluate()
        .firstWhere((e) => (e.renderObject as RenderImage).image != null)
        .renderObject as RenderImage;
    final data = (await probe.tester.runAsync(
        () => raw.image!.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    expect(data.buffer.asUint8List().take(4).toList(), _colors[title]);
    await pop(probe, ComicReadingPage);
  }

  Future<void> finish(_Probe probe) async {
    await probe.frames(12);
    // 转场帧不核对屏幕像素，因此这里强制补上：每张卡必须至少有一帧在"无在飞
    // 动画"的静止状态下被逐像素核对过，否则等于全程没证明过封面上屏。
    await probe.until(() => probe.screenVerified.containsAll(
        probe.expected.keys.map((id) => CoverObservation.digest(id))));
    for (final id in probe.expected.keys) {
      expect(
          probe.samples.where(
              (s) => s.subject == CoverObservation.digest(id) && s.visible),
          isNotEmpty);
    }
    // ignore: avoid_print
    print(
        '[06] tracked=${probe.expected.length} samples=${probe.samples.length} '
        'visible=${probe.samples.where((s) => s.visible).length} '
        'screenVerified=${probe.screenVerified.length} '
        'events=${CoverObservation.events.length}（受控widget证据，非设备性能）');
    expect(probe.tester.takeException(), isNull);
    await probe.tester.pumpWidget(const SizedBox.shrink());
    await probe.tester.pumpAndSettle();
  }

  _registerPreviewContinuity11Tests(
    testDownloadFixture: _testDownloadFixture,
    open: open,
    openSheet: openSheet,
    present: present,
  );

  _testDownloadFixture('路径A：已下载→底弹层→查看详情→返回，逐卡贯穿首pump', (tester) async {
    final probe = await open(tester, GlobalKey());
    await openSheet(probe);
    await probe.action('detail-open', () => tester.tap(find.text('查看详情')));
    await probe.until(() => present(LocalComicDetailPage));
    await pop(probe, LocalComicDetailPage);
    await finish(probe);
  });
  _testDownloadFixture('路径B：阅读返回后再开/收弹层，warm资格不重置', (tester) async {
    final probe = await open(tester, GlobalKey());
    await openSheet(probe);
    await read(probe);
    if (find.text('查看详情').evaluate().isNotEmpty) {
      await probe.action('sheet-close', () async {
        navigator(tester).pop();
      });
    }
    await openSheet(probe);
    await probe.action('sheet-close-again', () async {
      navigator(tester).pop();
    });
    await finish(probe);
  });
  _testDownloadFixture('路径C：底弹层→阅读→返回后不做其他动作', (tester) async {
    final probe = await open(tester, GlobalKey());
    await openSheet(probe);
    await read(probe);
    await finish(probe);
  });
  _testDownloadFixture('路径D：Alpha详情→点Beta推荐→Beta阅读核蓝色→逐层返回', (tester) async {
    final probe = await open(tester, GlobalKey());
    await openSheet(probe);
    await probe.action('detail-open', () => tester.tap(find.text('查看详情')));
    await probe.until(() => present(LocalComicDetailPage));
    Finder beta() => find.descendant(
        of: find.byType(LocalComicDetailPage), matching: find.text('Beta'));
    for (var i = 0; i < 80 && beta().hitTestable().evaluate().isEmpty; i++) {
      final scrollable = find
          .descendant(
              of: find.byType(LocalComicDetailPage),
              matching: find.byType(Scrollable))
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      position
          .jumpTo((position.pixels + 200).clamp(0.0, position.maxScrollExtent));
      await probe.frames(1);
    }
    expect(beta(), findsOneWidget,
        reason: '真实推荐池应包含同作者异色Beta；找不到即失败，不skip或改点当前作品阅读');
    await probe.action('recommendation-Beta', () => tester.tap(beta()));
    await probe.until(() => tester
        .widgetList<LocalComicDetailPage>(find.byType(LocalComicDetailPage))
        .any((page) => page.comic.name == 'Beta'));
    expect(
        tester
            .widget<LocalComicDetailPage>(find.byType(LocalComicDetailPage))
            .comic
            .name,
        'Beta');
    await read(probe, title: 'Beta', entry: find.text('从头开始'));
    await pop(probe, LocalComicDetailPage);
    // pop Beta 后 Alpha 重新出现，不能等所有同类型页面消失。
    if (present(LocalComicDetailPage)) await pop(probe, LocalComicDetailPage);
    await finish(probe);
  });
  _register11Tests(() => appdata.settings[22]);

  // 真实资料通知单独收在最后，前面的纯导航用例不继承这次变更。
  _testDownloadFixture('路径E：新增Gamma后同页重新出图，再从详情返回', (tester) async {
    final (before, _, _) = await _openJmPair11(tester, withHost: false);
    final logic = StateController.find<DownloadPageLogic>();
    final originalIds = logic.baseComics.map((item) => item.id).toSet();
    // 同一页面先走真实详情，让变更发生前确实存在旧目录。
    await _openJmSheet11(before);
    await _returnJm11(before, await _enterJmDetail11(before), '资料变更前详情返回');
    expect(LocalLibraryManager().isLoaded, isTrue);
    expect(logic.baseComics.any((item) => item.name == 'Gamma'), isFalse);
    final version = App.localDataVersion.value;
    CoverObservation.beginAction('controlled-download-complete');
    await tester.runAsync(() async {
      final dir = await Directory(p.join(appdata.settings[22], 'Gamma'))
          .create(recursive: true);
      final bytes = img.encodePng(img.Image(width: 72, height: 104)
        ..clear(img.ColorRgba8(56, 142, 60, 255)));
      await File(p.join(dir.path, 'cover.png')).writeAsBytes(bytes);
      await File(p.join(dir.path, '1.png')).writeAsBytes(bytes);
      final db = sqlite3.open(p.join(appdata.settings[22], 'download.db'));
      try {
        db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
          'jm1003',
          'Gamma',
          'Author',
          1710000002000,
          'Gamma',
          1.0,
          jsonEncode({
            'comicId': '1003',
            'name': 'Gamma',
            'author': 'Author',
            'downloadedChapters': [0],
            'epNames': ['First']
          })
        ]);
      } finally {
        db.dispose();
      }
      App.notifyLocalDataChanged();
    });
    expect(App.localDataVersion.value, version + 1);
    await _wait11(
        tester,
        () => logic.baseComics.any((item) => item.name == 'Gamma'),
        () => '资料变更后列表没有 Gamma');
    expect(logic.baseComics.map((item) => item.id).toSet(),
        containsAll(originalIds));
    final gamma = logic.baseComics.singleWhere((item) => item.name == 'Gamma');
    final rawGamma = _in11(_card11(gamma.id), RawImage);
    await _wait11(
        tester,
        () =>
            rawGamma.evaluate().isNotEmpty &&
            tester.renderObject<RenderImage>(rawGamma.first).image != null,
        () => '变更后 Gamma 未出图');
    final bytes = (await tester.runAsync(() => tester
        .renderObject<RenderImage>(rawGamma.first)
        .image!
        .toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    expect(bytes.buffer.asUint8List().take(4).toList(), _colors['Gamma']);
    // 真实资料变更允许重新解码；下一次纯导航从新的暖图基线开始取证。
    final after = await _warmJmPair11(tester, before.boundary, '资料变更后已上屏');
    expect(after.ids, before.ids);
    expect(StateController.find<DownloadPageLogic>(), same(logic));
    await _openJmSheet11(after);
    final returned =
        await _returnJm11(after, await _enterJmDetail11(after), '资料变更后同页详情返回');
    expect(App.localDataVersion.value, version + 1, reason: '详情未触发第二次资料变更');
    expect(StateController.find<DownloadPageLogic>(), same(logic));
    final firstFrames = returned.firstVerified.values.toSet();
    final evidence = after.timeline.where((line) => firstFrames
        .any((frame) => line.startsWith('${returned.name}/$frame ')));
    // ignore: avoid_print
    print('[11 E] 重暖基线：${after.timeline.first}\n'
        '[11 E] 首露出：${evidence.join('\n')}');
  });

  testWidgets('采样器负控：warm后首白帧/错图必失败，离屏有size不算visible', (tester) async {
    final boundary = GlobalKey();
    final a = img.encodePng(img.Image(width: 24, height: 32)
      ..clear(img.ColorRgba8(211, 47, 47, 255)));
    final b = img.encodePng(img.Image(width: 24, height: 32)
      ..clear(img.ColorRgba8(25, 118, 210, 255)));
    Future<void> build(ImageProvider<Object> provider, {double x = 0}) =>
        tester.pumpWidget(RepaintBoundary(
            key: boundary,
            child: MaterialApp(
                home: Scaffold(
                    body: OverflowBox(
                        alignment: Alignment.topLeft,
                        maxWidth: 3000,
                        maxHeight: 3000,
                        child: Transform.translate(
                            offset: Offset(x, 0),
                            child: SizedBox(
                                width: 120,
                                height: 180,
                                child: Container(
                                    key: const ValueKey(
                                        'download-card-negative'),
                                    child: DownloadedComicTile(
                                        name: '',
                                        author: '',
                                        imagePath: File(''),
                                        imageProvider: provider,
                                        type: null,
                                        tag: const [],
                                        size: '',
                                        onTap: () {},
                                        onLongTap: () {},
                                        onSecondaryTap: (_) {})))))))));
    await build(MemoryImage(a));
    for (var i = 0; i < 100; i++) {
      if (find.byType(RawImage).evaluate().isNotEmpty &&
          tester.renderObject<RenderImage>(find.byType(RawImage)).image !=
              null) {
        break;
      }
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    final probe = _Probe(tester, boundary, {'negative': _colors['Alpha']!});
    expect((await probe.capture()).single.hasImage, isTrue);
    final blank = StreamImageProvider(
        () async => const Stream<List<int>>.empty(), 'negative-blank');
    await build(blank); // pumpWidget 的这一首提交帧必须立即捕获，不额外pump。
    final first = (await probe.capture(enforce: false)).single;
    expect(_continuityFailure(first, _colors['Alpha']!), contains('退占位'));
    await build(MemoryImage(b));
    for (var i = 0; i < 80; i++) {
      await probe.frames(1, enforce: false);
      if (probe.samples.last.pixel?[2] == 210) break;
    }
    expect(_continuityFailure(probe.samples.last, _colors['Alpha']!),
        contains('别的作品'));
    await build(MemoryImage(b), x: 2000);
    final offscreen = (await probe.capture(enforce: false)).single;
    expect(
        tester.renderObject<RenderBox>(probe.card('negative')).hasSize, isTrue);
    expect(offscreen.visible, isFalse);
    expect(_continuityFailure(offscreen, _colors['Alpha']!), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
