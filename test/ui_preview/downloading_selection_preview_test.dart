/// 065「下载管理器 · 详细档卡片 + 多选整卡选中框」真实组件 PNG 预览生成器。
///
/// ## 生成
///
/// ```text
/// flutter test test/ui_preview/downloading_selection_preview_test.dart \
///   --dart-define=DOWNLOADING_SELECTION_PREVIEW=true \
///   --plain-name 'renders downloading selection preview'
/// ```
///
/// 输出：`build/downloading-selection-preview.png`（逻辑画布 390 × 700，
/// `pixelRatio: 2` → 780 × 1400 像素）。
///
/// 不带 `DOWNLOADING_SELECTION_PREVIEW` 时该测试直接返回，不产生图片。
///
/// 中文字体默认读取本机 `C:/Windows/Fonts/msyh.ttc`；换机器时可用
/// `--dart-define=DOWNLOADING_SELECTION_PREVIEW_FONT=<已有中文 .ttf/.ttc>`。
/// 字体缺失会直接失败，不会悄悄输出一张缺字图。
///
/// 预览里复用真实的 `DownloadingPage` / `_DownloadingTile`，只注入两个
/// synthetic `OnlineDownloadTask`（一个下载中、一个出错）与假的封面 HTTP
/// 响应；不连接真实下载队列、不发起网络请求、不写生产数据。
///
/// 065 起卡片是 `DownloadedComicTile` **详细档**（标题 / 章节行 / 进度区），
/// 选中框换成收藏夹同款 `ComicSelectionFrame`（框贴卡边、1.2@75%、
/// fill .14、无渐变无阴影）。070 起来源标不再在底部行，而是单独一行排在
/// 进度文案**上方**。注意真实 `OnlineDownloadTask` 没有 author/tags，
/// 所以卡片不会画出预览里那种"字段齐全"的作者/标签行 —— 这是预期（R21）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as raster;
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/pages/downloading/downloading_page.dart';

/// 未传开关时测试只返回，避免普通 `flutter test` 产生副作用。
const bool _previewEnabled = bool.fromEnvironment(
  'DOWNLOADING_SELECTION_PREVIEW',
);

/// 中文字体：默认 Windows 微软雅黑。
const String _cjkFontPath = String.fromEnvironment(
  'DOWNLOADING_SELECTION_PREVIEW_FONT',
  defaultValue: 'C:/Windows/Fonts/msyh.ttc',
);

const double _canvasWidth = 390;
const double _canvasHeight = 700;
const double _pixelRatio = 2;

const String _previewFileName = 'build/downloading-selection-preview.png';

/// 与 `test/downloading_page_test.dart` 相同的 fake 队列：
/// 只提供固定任务列表，并把多选菜单会调用的操作记在内存里。
class _PreviewQueue extends OnlineDownloadManager {
  _PreviewQueue(this.items) : super.forTesting(downloadRoot: '');

  final List<OnlineDownloadTask> items;
  final pausedIds = <String>[];
  final resumedIds = <String>[];
  final cancelledIds = <String>[];
  final removedIds = <String>[];

  @override
  List<OnlineDownloadTask> get tasks => List.of(items);

  @override
  void pauseOne(String id) {
    pausedIds.add(id);
    items.firstWhere((task) => task.id == id).paused = true;
    version.value++;
  }

  @override
  void resumeOne(String id) {
    resumedIds.add(id);
    items.firstWhere((task) => task.id == id).paused = false;
    version.value++;
  }

  @override
  void cancelAll(List<String> ids) {
    cancelledIds.addAll(ids);
    for (final task in items.where((task) => ids.contains(task.id))) {
      task.cancelled = true;
    }
    version.value++;
  }

  @override
  void removeAll(List<String> ids) {
    removedIds.addAll(ids);
    items.removeWhere((task) => ids.contains(task.id));
    version.value++;
  }
}

/// 与 `test/downloading_page_test.dart` 的 `_task()` 同构，只把封面换成
/// 由本地 fixture HTTP 客户端提供的 PNG，标题换成更适合中文预览的样例。
OnlineDownloadTask _task({
  required String id,
  required String title,
  required String coverPath,
  int currentEp = 2,
  int currentPage = 3,
  int currentSpeed = 0,
  List<int> completedChapters = const <int>[],
}) {
  final task = OnlineDownloadTask.picacg(
    comic: PicacgComicItem.fromApi(
      json: {
        '_id': id,
        'title': title,
        'thumb': {
          'fileServer': 'https://preview.local',
          'path': coverPath,
        },
      },
      eps: List.generate(44, (index) => '${index + 1}'),
      recommendation: const [],
    ),
  )
    ..totalEps = 44
    ..chapterIndexes = List.generate(12, (index) => index)
    ..currentEp = currentEp
    ..currentEpName = currentEp.toString().padLeft(2, '0')
    ..totalPages = 10
    ..currentPage = currentPage
    ..currentSpeed = currentSpeed;
  task.completedChapters.addAll(completedChapters);
  return task;
}

/// 判断 [inner] 是否完整落在 [outer] 内（右/下边界按 eps 膨胀，避免贴边假红）。
bool _containsRect(Rect outer, Rect inner) {
  final inflated = outer.inflate(0.01);
  return inflated.contains(inner.topLeft) &&
      inflated.contains(inner.bottomRight);
}

/// 生成两张辨识度足够的 fixture 封面，供真实 `Image.network` 解码。
///
/// 这些像素不是业务数据；只是让 84×114 的封面槽位在预览里显示为图片，
/// 而不是 `broken_image` 方框图标。
Uint8List _coverPng({
  required int topR,
  required int topG,
  required int topB,
  required int bottomR,
  required int bottomG,
  required int bottomB,
}) {
  const width = 168;
  const height = 228;
  final image = raster.Image(width: width, height: height);
  for (var y = 0; y < height; y++) {
    final t = y / (height - 1);
    final r = (topR + (bottomR - topR) * t).round();
    final g = (topG + (bottomG - topG) * t).round();
    final b = (topB + (bottomB - topB) * t).round();
    for (var x = 0; x < width; x++) {
      // 一条柔和的斜向高光，避免整块纯色看起来像占位图。
      final band = ((x + y) % 96 < 10) ? 18 : 0;
      image.setPixelRgba(
        x,
        y,
        (r + band).clamp(0, 255),
        (g + band).clamp(0, 255),
        (b + band).clamp(0, 255),
        255,
      );
    }
  }
  return Uint8List.fromList(raster.encodePng(image));
}

// ── 仅本预览使用的 HTTP fixture（模仿 test/ui_preview 现有写法）──────────

class _FixtureHttpOverrides extends HttpOverrides {
  _FixtureHttpOverrides(this.bytesByPath);

  final Map<String, Uint8List> bytesByPath;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FixtureClient(bytesByPath);
}

class _FixtureClient implements HttpClient {
  _FixtureClient(this.bytesByPath);

  final Map<String, Uint8List> bytesByPath;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final bytes = bytesByPath[url.path];
    if (bytes == null) {
      throw StateError('预览没有为 ${url.path} 准备封面 fixture');
    }
    return _FixtureRequest(bytes);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClient.${invocation.memberName}');
}

class _FixtureRequest implements HttpClientRequest {
  _FixtureRequest(this.bytes);

  final Uint8List bytes;

  @override
  final HttpHeaders headers = _FixtureHeaders();

  @override
  Future<HttpClientResponse> close() async => _FixtureResponse(bytes);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClientRequest.${invocation.memberName}');
}

class _FixtureHeaders implements HttpHeaders {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FixtureResponse implements HttpClientResponse {
  _FixtureResponse(this.bytes);

  final Uint8List bytes;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => bytes.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.value(bytes).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClientResponse.${invocation.memberName}');
}

// ── 字体 ────────────────────────────────────────────────────────────────

/// 加载中文字体；缺失时明确失败，绝不输出缺字预览。
Future<void> _loadCjkFont() async {
  final file = File(_cjkFontPath);
  if (!file.existsSync()) {
    throw StateError(
      '预览中文字体不存在：$_cjkFontPath。'
      '请用 --dart-define=DOWNLOADING_SELECTION_PREVIEW_FONT='
      '<本机存在的中文 .ttf/.ttc> 指定字体后重跑。',
    );
  }
  final bytes = await file.readAsBytes();
  final loader = FontLoader('PreviewCjk')
    ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
  await loader.load();
}

/// Material 图标字体必须显式加载，否则 AppBar / 卡片图标会变成空心方框。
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

// ── 预览容器 ────────────────────────────────────────────────────────────

/// 画布顶部说明条：它不是业务页面的一部分，只负责标注这是 synthetic 预览。
class _PreviewHeader extends StatelessWidget {
  const _PreviewHeader();

  static const TextStyle _titleStyle = TextStyle(
    fontFamily: 'PreviewCjk',
    fontSize: 14,
    fontWeight: FontWeight.w600,
    color: Color(0xFF1D1B20),
  );

  static const TextStyle _noteStyle = TextStyle(
    fontFamily: 'PreviewCjk',
    fontSize: 10.5,
    height: 1.35,
    color: Color(0xFF49454F),
  );

  @override
  Widget build(BuildContext context) {
    // 必须包在 Material 里：MaterialApp 对「不在 Material 下」的 Text 会套用
    // 红色等宽 + 黄色双下划线的 fallback 样式，那是测试/调试标记，不是真实 UI。
    return Material(
      color: const Color(0xFFF3EDF7),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        decoration: const BoxDecoration(
          border: Border(
            bottom: BorderSide(color: Color(0x1F000000)),
          ),
        ),
        child: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('065 · 下载管理器 · 详细档卡片 + 整卡选中框', style: _titleStyle),
            SizedBox(height: 2),
            Text(
              'synthetic 预览：下载中 + 出错任务各 1 个，均已选中；'
              '详细档卡片 160 高（与已下载同高）、框贴卡边 / 圆角 16 / 1.2@75%',
              style: _noteStyle,
            ),
          ],
        ),
      ),
    );
  }
}

void main() {
  testWidgets('renders downloading selection preview', (tester) async {
    if (!_previewEnabled) {
      return;
    }

    tester.view.physicalSize =
        const Size(_canvasWidth * _pixelRatio, _canvasHeight * _pixelRatio);
    tester.view.devicePixelRatio = _pixelRatio;
    addTearDown(tester.view.reset);

    final covers = <String, Uint8List>{
      '/static/preview-live.png': _coverPng(
        topR: 46,
        topG: 30,
        topB: 86,
        bottomR: 126,
        bottomG: 82,
        bottomB: 172,
      ),
      '/static/preview-error.png': _coverPng(
        topR: 104,
        topG: 40,
        topB: 44,
        bottomR: 190,
        bottomG: 92,
        bottomB: 62,
      ),
    };
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = _FixtureHttpOverrides(covers);
    addTearDown(() {
      HttpOverrides.global = previousHttp;
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    });

    // 文件读取、字体加载必须在 runAsync 内完成；fakeAsync 里真实 IO 会挂住。
    await tester.runAsync(_loadPreviewFonts);

    final manager = _PreviewQueue([
      _task(
        id: 'preview-live',
        title: '深海图书馆的午后借阅记录与那些未曾归还的书页',
        coverPath: 'preview-live.png',
        currentEp: 11,
        currentPage: 9,
        currentSpeed: 800 * 1024,
        completedChapters: const [0, 1, 2, 3, 4, 5, 6, 7, 8, 9],
      ),
      _task(
        id: 'preview-error',
        title: '雨夜车站的最后一班列车',
        coverPath: 'preview-error.png',
      )..error = 'JM 图片重组超出安全内存预算，暂时无法处理',
    ]);
    addTearDown(manager.version.dispose);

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
            child: ColoredBox(
              color: const Color(0xFFFEF7FF),
              child: Column(
                children: [
                  const _PreviewHeader(),
                  Expanded(
                    child: DownloadingPage(manager: manager),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 真实 `Image.network` 的 HTTP 与解码都是真异步；在 runAsync 里预热。
    await tester.runAsync(() async {
      for (final element in find.byType(Image).evaluate()) {
        final image = element.widget as Image;
        await precacheImage(image.image, element);
      }
    });
    await tester.pumpAndSettle();

    expect(
      find.byIcon(Icons.broken_image_outlined),
      findsNothing,
      reason: '封面 fixture 没被解码成图片，预览会只剩破图方框',
    );

    // 进入多选并选中另一条任务：与现有 055 测试相同的用户路径。
    await tester.longPress(find.text('深海图书馆的午后借阅记录与那些未曾归还的书页'));
    await tester.pumpAndSettle();
    expect(find.text('已选择 1 个项目'), findsOneWidget);
    await tester.tap(find.text('雨夜车站的最后一班列车'));
    await tester.pumpAndSettle();
    expect(find.text('已选择 2 个项目'), findsOneWidget);

    // 出图前做与 065 验收一致的几何检查：两张卡都必须整卡覆盖。
    // 065：`download-selection-*`（`ComicSelectionFrame` 的 `DecoratedBox`）是
    // `download-card-*` 的**祖先**（框在卡片外面、贴卡边），不是后来的
    // `Positioned.fill`。所以包含方向要从"框在卡内"改成"卡在框内"。
    for (final id in const ['preview-live', 'preview-error']) {
      final card = find.byKey(ValueKey('download-card-$id'));
      final frame = find.byKey(ValueKey('download-selection-$id'));
      expect(card, findsOneWidget);
      expect(frame, findsOneWidget);
      expect(
        find.descendant(of: frame, matching: card),
        findsOneWidget,
        reason: '$id 的选中框必须是卡片的祖先（框贴卡边、在卡片外面）',
      );
      final frameRect = tester.getRect(frame);
      expect(
        frameRect,
        tester.getRect(card),
        reason: '$id 的选中框 Rect 必须与卡片完全相等（0 内缝、无 3px 白环）',
      );
      expect(
        _containsRect(
          frameRect,
          tester.getRect(find.byKey(ValueKey('download-cover-$id'))),
        ),
        isTrue,
        reason: '$id 的封面露出了选中框',
      );
      expect(
        _containsRect(
          frameRect,
          tester.getRect(find.byKey(ValueKey('download-progress-$id'))),
        ),
        isTrue,
        reason: '$id 的进度条露出了选中框',
      );
    }
    expect(
      _containsRect(
        tester.getRect(
          find.byKey(const ValueKey('download-selection-preview-error')),
        ),
        tester.getRect(find.textContaining('出错：')),
      ),
      isTrue,
      reason: '出错文案露出了选中框',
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
      await output.writeAsBytes(byteData.buffer.asUint8List());
      // ignore: avoid_print
      print(
        '[preview] 已写出 ${output.absolute.path}'
        '（逻辑 ${_canvasWidth.toInt()}×${_canvasHeight.toInt()}，'
        'pixelRatio $_pixelRatio，实际 $pixelWidth×$pixelHeight 像素）',
      );
    });

    expect(tester.takeException(), isNull);
  });
}
