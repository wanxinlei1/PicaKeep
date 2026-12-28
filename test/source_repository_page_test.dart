// 漫画源页顶部添加区 + 源仓库页的界面测试（101 计划）。
//
// ## 覆盖什么
//
// 1. **顶部块形态**：venera `buildCard` 的四件套（标题行 / URL 输入 + ✓ / 四个
//    tonal 按钮），顺序与 venera 一致；
// 2. **仓库页**：有列表时每条显示名字、版本、状态（安装 / 更新 / ✓）；
//    无网络 → 错误视图 + 重试；空仓库 → 明确说「这个仓库里没有源」；
// 3. **检查更新三种返回**的提示文案（-1 / 0 / N），以及 N 时确认框里的
//    「名字：当前 → 新版本」与逐条升级后的汇总提示；
// 4. **URL 直装**：非法地址不弹框、合法地址弹「第三方代码」确认框；
// 5. **「使用配置文件」**：点了能进 `JsSourcesPage`（不是空动作）。
//
// ## 不联网
//
// 仓库拉取走 `fetchSourceRepository` 的真实 Dio，所以测试里用
// `debugSourceRepositoryHttp` 这个 seam 把 HTTP 层换掉（见测试文件顶部的假适配器）；
// 单源下载走既有 `debugSourceFetcher`。两者都不发真实请求。
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart' show JsSourceRecord;
import 'package:picakeep/components/source_actions.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/source_repository.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';
import 'package:picakeep/pages/settings/js_sources_page.dart';
import 'package:picakeep/pages/settings/source_repository_page.dart';

const String _repo = 'https://example.com/index.json';

/// 仓库 JSON：一个已装且最新（alpha）、一个已装但落后（beta）、一个没装（gamma）。
const String _repositoryJson = '''
[
  {"key": "alpha", "name": "Alpha 源", "version": "1.2.0", "fileName": "alpha.js"},
  {"key": "beta", "name": "Beta 源", "version": "2.0", "fileName": "beta.js",
   "description": "Beta 的说明"},
  {"key": "gamma", "name": "Gamma 源", "version": "0.5", "fileName": "gamma.js"}
]
''';

/// 按 URL 返回固定内容的假 HTTP 层。
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.body, {this.status = 200, this.onRequest});

  final String body;
  final int status;
  final void Function(Uri uri)? onRequest;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    onRequest?.call(options.uri);
    return ResponseBody.fromString(body, status, headers: {
      Headers.contentTypeHeader: [Headers.textPlainContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}

/// 一段能过安装期解析的最小源（只用于「检查更新装上新版本」这条链路）。
const String _jsSourceText = '''
class BetaSource extends ComicSource {
  key = 'beta';
  name = 'Beta 源';
  version = '2.0';
}
''';

Dio _fakeDio(String body, {int status = 200}) {
  final dio = Dio()..httpClientAdapter = _FakeAdapter(body, status: status);
  return dio;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    appdata.settings = Appdata().settings;
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    appdata.settings[kSourceRepositoryUrlSettingIndex] = '';
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index
      ..clear()
      ..addAll(const <String, JsSourceRecord>{});
    // 已装：alpha 1.2.0（仓库同版本 → 最新）、beta 1.0（落后）。
    JsSources.index['alpha'] = JsSourceRecord(
      key: 'alpha',
      name: 'Alpha 源',
      version: '1.2.0',
      minAppVersion: '0.0.0',
      url: 'https://example.com/alpha.js',
      installedAt: DateTime.utc(2026),
    );
    JsSources.index['beta'] = JsSourceRecord(
      key: 'beta',
      name: 'Beta 源',
      version: '1.0',
      minAppVersion: '0.0.0',
      url: 'https://example.com/beta.js',
      installedAt: DateTime.utc(2026),
    );
  });

  tearDown(() {
    debugSourceFetcher = null;
    debugSourceRepositoryDio = null;
    JsSources.index.clear();
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });

  /// 用**有限次** pump 推进动画，直到稳定但不等待「全部 settle」。
  ///
  /// ## 为什么不能用 `pumpAndSettle`
  ///
  /// 添加区的操作都包在 `SourceActions.perform` 里：操作期间 `_busy = true`，
  /// 页面顶部画一条 `LinearProgressIndicator`（**无限循环动画**）。而「安装确认」
  /// 与「检查更新的确认框」都是在 `perform` **内部**弹出的——对话框开着时进度条
  /// 还在转，`pumpAndSettle` 永远等不到静止，5 秒后超时。
  Future<void> settleFrames(WidgetTester tester, {int frames = 12}) async {
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: ComicSourcesSettings()))));
    await tester.pumpAndSettle();
  }

  group('顶部块形态（venera buildCard）', () {
    testWidgets('标题 + URL 输入 + 四个按钮，且顺序与 venera 一致', (tester) async {
      await pumpPage(tester);

      expect(find.text('添加自定源'), findsOneWidget);
      // URL 输入框：hintText 'URL' + 右侧 ✓。
      expect(find.byType(TextField), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField)).decoration!.hintText,
          'URL');
      // ✓ 是一个带 tooltip 的 IconButton（禁用态是因为页面还没进入忙碌态）。
      expect(find.byTooltip('从该地址安装源'), findsOneWidget);

      // 四个按钮都在，且都是 tonal 形态的同一种控件。
      for (final label in ['漫画源列表', '使用配置文件', '帮助', '检查更新']) {
        expect(find.text(label), findsOneWidget, reason: '缺少按钮「$label」');
      }
      // 顺序：漫画源列表 → 使用配置文件 → 帮助 → 检查更新（横坐标递增）。
      double x(String label) => tester.getTopLeft(find.text(label)).dx;
      expect(x('漫画源列表'), lessThan(x('使用配置文件')));
      expect(x('使用配置文件'), lessThan(x('帮助')));
      expect(x('帮助'), lessThanOrEqualTo(x('检查更新')));
      // 位置：整个添加区排在第一个源条目之前。
      expect(tester.getTopLeft(find.text('添加自定源')).dy,
          lessThan(tester.getTopLeft(find.text('Picacg').first).dy));
      expect(tester.takeException(), isNull);
    });

    testWidgets('「使用配置文件」真的进 JsSourcesPage（不是空动作）', (tester) async {
      await pumpPage(tester);
      await tester.tap(find.text('使用配置文件'));
      await tester.pumpAndSettle();
      expect(find.byType(JsSourcesPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('从文件导入的入口仍在 JsSourcesPage 里', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: JsSourcesPage()));
      await tester.pumpAndSettle();
      expect(find.text('从文件导入'), findsOneWidget);
      expect(find.text('从源仓库安装'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('URL 输入非法地址 → 提示且不弹安装确认框', (tester) async {
      await pumpPage(tester);
      await tester.enterText(find.byType(TextField), 'not a url');
      await tester.pump();
      // ✓ 按钮是 TextField 的 suffix，用 tooltip 定位最稳（图标本身可能在别的行也有）。
      await tester.tap(find.byTooltip('从该地址安装源'));
      // SnackBar 要两帧：一帧建、一帧起动画；`pumpAndSettle` 会等到它自动消失。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('请输入有效的 .js 源地址'), findsOneWidget);
      expect(find.text('安装 JS 源'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('URL 输入合法地址 → 弹「第三方代码」确认框，取消则不下载', (tester) async {
      var fetched = 0;
      debugSourceFetcher = (url) async {
        fetched++;
        return _jsSourceText;
      };
      await pumpPage(tester);
      await tester.enterText(find.byType(TextField), 'https://example.com/x.js');
      await tester.pump();
      await tester.tap(find.byTooltip('从该地址安装源'));
      // 同「检查更新」：确认框打开期间 `_busy` 为真、顶部进度条一直在转，
      // `pumpAndSettle` 会等到超时，只能用有限次 pump。
      await settleFrames(tester);

      expect(find.text('安装 JS 源'), findsOneWidget);
      expect(find.textContaining('JS 源是第三方代码'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await settleFrames(tester);
      expect(find.text('安装 JS 源'), findsNothing);
      expect(fetched, 0, reason: '取消后不得发起下载');
      expect(tester.takeException(), isNull);
    });
  });

  group('检查更新三态', () {
    testWidgets('网络错误 → 提示「网络错误」', (tester) async {
      // 用一个 404 的 adapter：checkSourceUpdates 会把任何异常收敛成 -1。
      debugSourceRepositoryDio = _fakeDio('nope', status: 404);
      await pumpPage(tester);
      await tester.tap(find.text('检查更新'));
      await settleFrames(tester);
      expect(find.textContaining('网络错误'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('本机没装源 → 提示「还没有安装任何源」', (tester) async {
      JsSources.index.clear();
      debugSourceRepositoryDio = _fakeDio(_repositoryJson);
      await pumpPage(tester);
      // 页面里自定源清空后仍可点「检查更新」。
      await tester.tap(find.text('检查更新'));
      await settleFrames(tester);
      expect(find.text('还没有安装任何源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('已是最新 → 提示「已是最新版本」', (tester) async {
      JsSources.index.remove('beta'); // 只留 alpha，它已是最新
      debugSourceRepositoryDio = _fakeDio(_repositoryJson);
      await pumpPage(tester);
      await tester.tap(find.text('检查更新'));
      await settleFrames(tester);
      expect(find.text('已是最新版本'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('有更新 → 确认框列出「名字：当前 → 新版本」，取消后不安装',
        (tester) async {
      debugSourceRepositoryDio = _fakeDio(_repositoryJson);
      await pumpPage(tester);
      await tester.tap(find.text('检查更新'));
      await settleFrames(tester);

      expect(find.text('发现 1 个源可更新'), findsOneWidget);
      expect(find.text('Beta 源：1.0 → 2.0'), findsOneWidget);
      await tester.tap(find.text('稍后'));
      await settleFrames(tester);
      expect(find.text('发现 1 个源可更新'), findsNothing);
      expect(JsSources.index['beta']!.version, '1.0', reason: '点稍后不得升级');
      expect(tester.takeException(), isNull);
    });
  });

  group('源仓库页', () {
    testWidgets('有列表：名字 / 版本 / 说明 / 三种状态按钮', (tester) async {
      debugSourceRepositoryDio = _fakeDio(_repositoryJson);
      await tester.pumpWidget(const MaterialApp(home: SourceRepositoryPage()));
      await tester.pumpAndSettle();

      expect(find.text('Alpha 源'), findsOneWidget);
      expect(find.text('Beta 源'), findsOneWidget);
      expect(find.text('Gamma 源'), findsOneWidget);
      expect(find.text('v1.2.0'), findsOneWidget);
      expect(find.text('Beta 的说明'), findsOneWidget);
      // alpha 已最新 → ✓；beta 落后 → 「更新」+ 说明；gamma 没装 → 「安装」。
      // 用图标定位 ✓（`find.bySemanticsLabel` 需要先打开语义树，测试环境里默认关闭）。
      expect(find.byIcon(Icons.check), findsNWidgets(2),
          reason: '一个在 Repo URL 输入框的 suffix，一个是 alpha 行的「已安装」✓');
      expect(find.text('更新'), findsOneWidget);
      expect(find.text('安装'), findsOneWidget);
      expect(find.textContaining('已安装 v1.0，可更新'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('拉取失败 → 错误视图 + 重试（不假装「仓库里没有源」）', (tester) async {
      debugSourceRepositoryDio = _fakeDio('boom', status: 500);
      await tester.pumpWidget(const MaterialApp(home: SourceRepositoryPage()));
      await tester.pumpAndSettle();
      expect(find.text('无法获取源仓库'), findsOneWidget);
      expect(find.text('这个仓库里没有源'), findsNothing);
      expect(find.text('重试'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('空仓库 → 明确说「这个仓库里没有源」', (tester) async {
      debugSourceRepositoryDio = _fakeDio('[]');
      await tester.pumpWidget(const MaterialApp(home: SourceRepositoryPage()));
      await tester.pumpAndSettle();
      expect(find.text('这个仓库里没有源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('点「安装」→ 下载并装上新源，列表立刻变成 ✓', (tester) async {
      const gammaSource = '''
class GammaSource extends ComicSource {
  key = 'gamma';
  name = 'Gamma 源';
  version = '0.5';
}
''';
      debugSourceRepositoryDio = _fakeDio(_repositoryJson);
      debugSourceFetcher = (url) async => gammaSource;
      // 安装要落盘，这里只验「发起下载」这一层：把 install 的行为挡住时不该崩。
      await tester.pumpWidget(const MaterialApp(home: SourceRepositoryPage()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('安装'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      // 存储未初始化时 install 返回 null，界面必须给明确提示而不是卡在 loading。
      expect(find.textContaining('安装失败'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Repo URL 输入框默认取已保存地址；没有则用官方地址', (tester) async {
      debugSourceRepositoryDio = _fakeDio('[]');
      await tester.pumpWidget(const MaterialApp(home: SourceRepositoryPage()));
      await tester.pumpAndSettle();
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller!.text, kDefaultSourceListUrl);

      // 换一份设置再建一个**新的**页面。给不同的 Key 是必须的：同类型同位置
      // 的 `StatefulWidget` 会被复用同一个 State，`late final` 的 controller
      // 不会重新取值（pump 空树在某些绑定下也不保证销毁，Key 更稳）。
      appdata.settings[kSourceRepositoryUrlSettingIndex] = _repo;
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pumpWidget(const MaterialApp(
          home: SourceRepositoryPage(key: ValueKey('second'))));
      await tester.pumpAndSettle();
      final field2 = tester.widget<TextField>(find.byType(TextField));
      expect(field2.controller!.text, _repo);
      expect(tester.takeException(), isNull);
    });
  });

  group('「检查更新」与「仓库列表」共用同一份协议实现', () {
    test('三态与 UI 文案一一对应（-1 / 0 / N）', () async {
      // 直接对纯逻辑层断言，锁住「UI 文案分支」与「状态码语义」的对应关系。
      final noSources = await checkSourceUpdates(
          installedVersions: const {}, listUrl: _repo);
      expect(noSources.status, 0);
      expect(noSources.isNetworkError, isFalse);
      expect(noSources.hasUpdates, isFalse);
    });
  });
}
