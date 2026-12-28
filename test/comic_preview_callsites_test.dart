// 三个生产调用点的预览区**形态回归**：构建期不能抛 RenderSliver 断言。
//
// 背景：预览区曾改成 `SliverGrid` 连续滚动 + box/sliver 双形态，但详情页基类
// `BaseOnlineComicPage` 把 `afterDescription` 当 **box 插槽**（`Column` 的子节点），
// 于是三个调用点形态全部错位：
//
// | 调用点 | 旧形态 | 错位表现 |
// |---|---|---|
// | `eh_comic_page_v2.dart` | `SliverToBoxAdapter(child: BoundedComicPreview(...))` | box 里放 RenderSliver |
// | `js_comic_page.dart` | `BoundedComicPreview.sliver(...)` 直接返回 | box 里放 RenderSliver |
// | `declarative_comic_page.dart` | `CustomScrollView(slivers: [BoundedComicPreview(...)])` | slivers 里放 box |
//
// 改为横向 `PageView` 翻页后预览区只有一种 box 形态，三个调用点都直接返回它。
// 本文件对 EH / JS 各写一条轻量用例：把 `buildSectionAfterDescription` 的返回值
// 放进**详情页真实的位置**（外层 `CustomScrollView` + `SliverList` 里的 `Column`
// 即 box 插槽），断言：
//
// 1. `tester.takeException()` 为 null（关键回归点）；
// 2. 预览区确实渲染成了 box 形态（`PageView` 在、没有 `SliverToBoxAdapter` 包装）。
//
// 声明式源需要构造 `DeclarativeRuntime`（依赖已安装源与 JS 引擎），轻量 widget
// 用例里拿不到真实实例；它的形态由代码 + `dart analyze` 确认：
// `_DeclarativePreviewState.build` 返回 `Column[Dropdown, FutureBuilder →
// BoundedComicPreview]`，不再有 `CustomScrollView(slivers:)`。
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/js_comic_page.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationCachePath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 把「区块返回值」放进详情页基类的真实插槽：外层 `CustomScrollView`
/// （基类 `build` 就是这么滚的）+ `SliverList` 里的 `Column`（box 插槽）。
Widget _detailHost(Widget? section) => MaterialApp(
    home: Scaffold(
        body: CustomScrollView(slivers: [
      SliverList(
          delegate: SliverChildListDelegate([
        Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [if (section != null) section])),
      ])),
    ])));

ComicPreviewDocument _document(int count) => ComicPreviewDocument([
      for (var page = 1; page <= count; page++)
        ComicPreviewEntry(
            pageNumber: page,
            target: Uri.parse('https://preview.invalid/s/a/42-$page'))
    ]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final paths = PathProviderPlatform.instance;
  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
    root = await Directory.systemTemp.createTemp('pk_preview_callsites_');
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: '${root.path}/app');
  });
  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    // Windows 上 SQLite 句柄可能还没完全释放，删不掉不算用例失败（临时目录）。
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // ignored
    }
  });

  testWidgets('EH 调用点：box 插槽里构建预览区不抛 RenderSliver 断言',
      (tester) async {
    // 手机竖屏宽度（详情页左右各 16 padding 后可用 358）：一页 = 3 列 × 3 行 = 9 个，
    // 18 条 = 2 页。用手机宽度而不是 1200 宽桌面窗口，是因为「一页多少个」现在由
    // 布局决定，桌面宽度下一屏能放 30 个，18 条只剩 1 页、翻页形态就测不到了。
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const link = 'https://e-hentai.org/g/424242/neutral/';
    final gallery = Gallery('Neutral', 'manga', '', '', 0, null, '', {}, [], {},
        false, link, '18', 20, [], 'jpg', 100, null)
      ..previews = _document(18);
    // 缩略图不下载（`preview.invalid` 会失败进「重试预览」态），不影响布局断言。
    late BuildContext captured;
    await tester.pumpWidget(Builder(builder: (context) {
      captured = context;
      return _detailHost(const EhentaiComicPageV2(link)
          .buildSectionAfterDescription(context, gallery));
    }));
    await tester.pump();

    // 关键回归点：旧形态（`SliverToBoxAdapter` 里放 box）在布局期就抛
    // 「A RenderSliver expected a RenderSliver child」。
    expect(tester.takeException(), isNull);
    expect(captured.mounted, isTrue);
    // 形态：横向 PageView 在，且没有任何 SliverToBoxAdapter 包装。
    expect(find.byType(BoundedComicPreview), findsOneWidget);
    expect(find.byType(PageView), findsOneWidget);
    expect(find.byType(SliverToBoxAdapter), findsNothing);
    expect(find.text('预览'), findsOneWidget);
    expect(find.text('第 1 / 2 页'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('JS 调用点：box 插槽里构建预览区不抛 RenderSliver 断言',
      (tester) async {
    // 同上：手机宽度下一页 9 个，18 条 = 2 页。
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // 故意不 init 引擎：模拟「页面构建时引擎未就绪 / 已释放」。分页能力探测
    // （`hasPath`）在 try 里，引擎不可用时按「没有分页能力」降级，不抛进 build。
    final runtime = JsSourceRuntime(
      record: JsSourceRecord(
        key: 'neutral_js',
        name: 'Neutral JS',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      ),
      host: JsEngineHost(sourceKey: 'neutral_js'),
      store: JsSourceStore(Directory(p.join(root.path, 'store'))),
    );
    final data = JsComicDetail(
      id: '424242',
      title: 'Neutral JS',
      thumbnails: [
        for (var page = 1; page <= 18; page++)
          'https://preview.invalid/s/js/42-$page.jpg'
      ],
    );
    late BuildContext captured;
    await tester.pumpWidget(Builder(builder: (context) {
      captured = context;
      return _detailHost(JsComicPage(runtime, '424242')
          .buildSectionAfterDescription(context, data));
    }));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(captured.mounted, isTrue);
    expect(find.byType(BoundedComicPreview), findsOneWidget);
    expect(find.byType(PageView), findsOneWidget);
    expect(find.byType(SliverToBoxAdapter), findsNothing);
    expect(find.text('预览'), findsOneWidget);
    // 首批 18 条 = 2 页。
    expect(find.text('第 1 / 2 页'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('JS 无首批且引擎不可用：预览区不渲染、不抛异常', (tester) async {
    final runtime = JsSourceRuntime(
      record: JsSourceRecord(
        key: 'neutral_js',
        name: 'Neutral JS',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      ),
      host: JsEngineHost(sourceKey: 'neutral_js'),
      store: JsSourceStore(Directory(p.join(root.path, 'store'))),
    );
    Widget host = const SizedBox();
    await tester.pumpWidget(Builder(builder: (context) {
      host = _detailHost(JsComicPage(runtime, '424242')
          .buildSectionAfterDescription(
              context, const JsComicDetail(id: '424242', title: 'Neutral JS')));
      return host;
    }));
    await tester.pump();
    // `thumbnails == null` 且分页能力探测失败 → 不画空标题，也不抛异常。
    expect(tester.takeException(), isNull);
    expect(find.byType(BoundedComicPreview), findsNothing);
    expect(find.text('预览'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
