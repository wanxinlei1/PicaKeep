// 详情页预览区（手动翻页形态）的回归用例。
//
// 1. 单元 `Container` 只给 `foregroundDecoration` 却设了 `clipBehavior`：
//    Flutter 断言要求 `decoration != null || clipBehavior == Clip.none`，
//    缺 `decoration` 时每个单元 build 期都会抛 → 整个预览区空白。
//    这里直接用真实 `BoundedComicPreview` 构建单元（`_PreviewTile` 是私有类，
//    只能从整棵组件树触发），断言 `takeException()` 为 null。
//
// 2. 「sliver → box 断言回归」：预览区改成横向 `PageView` 后**只有一种 box 形态**，
//    `.sliver` 工厂已删除。此前的错位是「box 放进了 `CustomScrollView.slivers`」
//    （抛「A RenderSliver expected a RenderSliver child」），现在把它放回正确的
//    位置——详情页基类的 **box 插槽**（`Column` 的子节点）——断言不抛异常、提示
//    文案照常出现、不再有网格。这正是三个调用点现在的形态。
//
// 3. scope 失效（来源/账号已变）：换成提示、不画网格、不抛异常。
//
// 缩略图全部为 null（显示「预览不可用」），不碰网络、不解码图片：
// 三个回归点都发生在 build 期，不需要真实缩略图即可触发。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';

ComicPreviewDocument _document({int count = 24, Uri? next}) =>
    ComicPreviewDocument([
      for (var page = 1; page <= count; page++)
        ComicPreviewEntry(
            pageNumber: page, target: Uri.parse('https://example.org/$page'))
    ], next: next);

void main() {
  testWidgets('box 形态构建单元不抛异常（Container clip 断言回归）',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: Column(children: [
      BoundedComicPreview(
        document: _document(),
        scope: 'account-a',
        currentScope: () => 'account-a',
        headers: (_) => const <String, String>{},
        onRead: (_) async {},
      ),
    ])))));
    await tester.pump();

    // 回归点：缺 `decoration` 时每个单元 build 期抛 assertion，下面这条会失败。
    expect(tester.takeException(), isNull);
    // 每个单元都是「透明圆角 decoration + 前景描边 + antiAlias 裁剪」的 Container。
    final tiles = find.byWidgetPredicate((widget) =>
        widget is Container &&
        widget.decoration != null &&
        widget.foregroundDecoration != null &&
        widget.clipBehavior == Clip.antiAlias);
    expect(tiles, findsWidgets);
    // 首屏第一个页码单元已构建。
    expect(find.text('1'), findsOneWidget);
    // 翻页形态的骨架也在：一个横向 PageView + 底部翻页条。
    expect(find.byType(PageView), findsOneWidget);
    expect(find.text(BoundedComicPreview.previousPageLabel), findsOneWidget);
    expect(find.text(BoundedComicPreview.nextPageLabel), findsOneWidget);
  });

  testWidgets('box 形态放进详情页 box 插槽不抛 RenderSliver 断言（sliver 形态已删）',
      (tester) async {
    // 旧 bug：把预览区放进 `CustomScrollView.slivers`（期望 RenderSliver）。
    // 新形态：放进 `Column`（详情页基类 `afterDescription` 插槽的真实形态）。
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: Column(children: [
      BoundedComicPreview(
        // 文档是打开时（account-a）的快照，当前已经是 account-b。
        document: _document(count: 6),
        scope: 'account-a',
        currentScope: () => 'account-b',
        headers: (_) => const <String, String>{},
        onRead: (_) async {},
      ),
    ])))));
    await tester.pump();

    // 回归点：box 返回值塞进 slivers 会在这里抛 RenderSliver 断言；
    // 放进 box 插槽则必须干净。
    expect(tester.takeException(), isNull);
    expect(find.text('来源或账号已改变，请重新打开详情'), findsOneWidget);
    expect(find.byType(GridView), findsNothing);
    expect(find.byType(PageView), findsNothing);
  });

  testWidgets('box 形态 scope 失效时显示提示，不抛异常', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: BoundedComicPreview(
      document: _document(count: 6),
      scope: 'account-a',
      currentScope: () => 'account-b',
      headers: (_) => const <String, String>{},
      onRead: (_) async {},
    ))));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('来源或账号已改变，请重新打开详情'), findsOneWidget);
  });

  // 「完全没有任何预览 → 整块不渲染」：声明式源（H-Comic 这类）没有预览数据时，
  // 预览区曾照画标题 + 520 高的空白块 + 「暂无逐页预览」，用户要求「没有预览
  // 的时候不用显示」。下面四条分别守住新行为与**不能被误伤**的三种渲染路径。

  Widget host(ComicPreviewDocument document,
          {Future<ComicPreviewDocument> Function(
                  Uri, StreamImageAbortSignal)? loadDocumentWithAbort}) =>
      MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(
                  child: Column(children: [
        BoundedComicPreview(
          document: document,
          scope: 'account-a',
          currentScope: () => 'account-a',
          headers: (_) => const <String, String>{},
          onRead: (_) async {},
          loadDocumentWithAbort: loadDocumentWithAbort,
        ),
      ]))));

  void expectHidden(WidgetTester tester) {
    // 整块零尺寸：标题、PageView、翻页条、旧「暂无」文案全部不在。
    expect(find.text('预览'), findsNothing);
    expect(find.byType(PageView), findsNothing);
    expect(find.byType(GridView), findsNothing);
    expect(find.text('暂无逐页预览'), findsNothing);
    expect(find.text(BoundedComicPreview.previousPageLabel), findsNothing);
    expect(find.text(BoundedComicPreview.nextPageLabel), findsNothing);
    final box = tester.renderObject<RenderBox>(
        find.byType(BoundedComicPreview, skipOffstage: false));
    expect(box.size.width * box.size.height, 0,
        reason: '隐藏时不能占任何高度（旧行为是固定的 viewportHeight）');
  }

  testWidgets('空 entries + 无 next + 无 error：预览区整块不渲染', (tester) async {
    await tester.pumpWidget(host(const ComicPreviewDocument([])));
    await tester.pump();

    expectHidden(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空 entries + 无 next：即使给了分页回调也不渲染（不会再取到数据）',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(host(const ComicPreviewDocument([]),
        loadDocumentWithAbort: (next, abort) async {
      calls++;
      return _document(count: 12);
    }));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));

    expectHidden(tester);
    expect(calls, 0, reason: 'next 为 null 时不应发分页请求');
    expect(tester.takeException(), isNull);
  });

  testWidgets('空 entries + 有 next：仍然渲染（先渲染以便触发预取，不先隐藏）',
      (tester) async {
    final pending = Completer<ComicPreviewDocument>();
    await tester.pumpWidget(host(
        ComicPreviewDocument(const [], next: Uri.parse('https://c/?o=0')),
        loadDocumentWithAbort: (next, abort) => pending.future));
    await tester.pump();

    // 首批还没回来：已经渲染，标题 + PageView + 页码指示都在（不闪、不隐藏）。
    expect(find.text('预览'), findsOneWidget);
    expect(find.byType(PageView), findsOneWidget);
    expect(find.text(BoundedComicPreview.nextPageLabel), findsOneWidget);
    final box =
        tester.renderObject<RenderBox>(find.byType(BoundedComicPreview));
    expect(box.size.height, greaterThan(0));

    // 首批回来（空结果且游标前进）→ 正常渲染网格。
    pending.complete(ComicPreviewDocument(_document(count: 4).entries));
    for (var i = 0; i < 4 && find.text('1').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('预览'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('有 error：仍然渲染错误与重试', (tester) async {
    var calls = 0;
    await tester.pumpWidget(host(
        ComicPreviewDocument(const [],
            next: Uri.parse('https://c/?o=0'), error: '预览加载失败，请重试'),
        loadDocumentWithAbort: (next, abort) async {
      calls++;
      return _document(count: 12);
    }));
    await tester.pump();

    expect(find.byType(BoundedComicPreview), findsOneWidget);
    expect(find.text('预览'), findsOneWidget);
    expect(find.text('预览加载失败，请重试'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(calls, 0, reason: '错误态下不自动重发，等用户点重试');

    // 点重试 → 取回数据 → 网格照常出现。
    await tester.tap(find.text('重试'));
    for (var i = 0; i < 4 && find.text('1').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(calls, 1);
    expect(find.text('预览加载失败，请重试'), findsNothing);
    expect(find.text('1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('预取回空结果且到底：从渲染态变成隐藏', (tester) async {
    var calls = 0;
    await tester.pumpWidget(host(
        ComicPreviewDocument(const [], next: Uri.parse('https://c/?o=0')),
        loadDocumentWithAbort: (next, abort) async {
      calls++;
      await Future<void>.delayed(Duration.zero);
      // 空结果 + 游标前进到新值但已经是 null：入口条件保证 _next != null 才会
      // 发起请求，返回 next == null 即「到底了」。
      return const ComicPreviewDocument([], next: null);
    }));
    // 预取在途：仍然渲染。
    expect(find.text('预览'), findsOneWidget);
    for (var i = 0; i < 10 && find.text('预览').evaluate().isNotEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(calls, 1);
    expectHidden(tester);
    expect(tester.takeException(), isNull);
  });
}
