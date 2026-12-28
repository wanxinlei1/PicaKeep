// 通用预览在真实详情页基类里的贴边行为：
// - 开启 fullBleedAfterDescription 的源（EH / JS / NH）预览区贴屏幕左右边缘；
// - 标题仍按 ListTile 的 16dp 对齐，网格只留单元 4dp 内边距；
// - 未开启的源保持基类原有 16dp 页面内边距，避免影响其它详情区块。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/base_online_comic_page.dart';

class _PreviewBasePage extends BaseOnlineComicPage<int> {
  const _PreviewBasePage({required this.fullBleed});

  final bool fullBleed;

  @override
  bool get fullBleedAfterDescription => fullBleed;

  @override
  String get id => 'preview-base';

  @override
  String get tag => fullBleed ? 'preview-base-bleed' : 'preview-base-padded';

  @override
  String get sourceKey => 'test';

  @override
  String get source => '测试';

  @override
  Future<Res<int>> loadData() async => const Res(1);

  @override
  Future<bool> loadFavoriteState(int data) async => false;

  @override
  String extractTitle(int data) => '预览排版测试';

  @override
  String extractCover(int data) => '';

  @override
  Map<String, List<String>> extractTags(int data) => {};

  @override
  List<String> extractEpisodes(int data) => const [];

  @override
  Widget? buildSectionAfterDescription(BuildContext context, int data) {
    return BoundedComicPreview(
      document: ComicPreviewDocument([
        for (var page = 1; page <= 9; page++)
          ComicPreviewEntry(
            pageNumber: page,
            target: Uri.parse('https://example.org/s/a/$page'),
          ),
      ]),
      scope: 'preview-base',
      currentScope: () => 'preview-base',
      headers: (_) => const {},
      onRead: (_) async {},
    );
  }

  @override
  void onTagTap(BuildContext context, String tag, String category) {}

  @override
  void onRead(BuildContext context, int data, {int ep = 1}) {}

  @override
  void onFavorite(BuildContext context, int data) {}

  @override
  Future<void> onDownload(BuildContext context, int data) async {}
}

Finder _tile(int page) => find.byWidgetPredicate(
    (widget) =>
        widget is Semantics &&
        widget.properties.label == '第 $page 页，点击阅读',
    skipOffstage: false);

Finder _cardFrame() => find.byWidgetPredicate((widget) {
      if (widget is! DecoratedBox) return false;
      final decoration = widget.decoration;
      if (decoration is! BoxDecoration) return false;
      final border = decoration.border;
      return decoration.borderRadius == BorderRadius.circular(8) &&
          border is Border &&
          border.top.width > 0;
    });

Future<void> _pump(WidgetTester tester,
    {required bool fullBleed, double width = 390}) async {
  tester.view.physicalSize = Size(width, 1300);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(home: _PreviewBasePage(fullBleed: fullBleed)),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('开启贴边：预览区占满 390，标题 16dp，卡片距屏幕 4dp、宽 122',
      (tester) async {
    await _pump(tester, fullBleed: true);
    expect(tester.takeException(), isNull);

    final preview = tester.getRect(find.byType(BoundedComicPreview));
    expect(preview.left, 0);
    expect(preview.width, 390);

    final title = tester.getRect(find.text('预览'));
    expect(title.left, 16, reason: 'ListTile 标题仍与其它区块对齐');

    final cell = tester.getRect(_tile(1));
    expect(cell.left, 0);
    expect(cell.width, 130, reason: '390 / 3 列');

    final card = tester.getRect(_cardFrame().first);
    expect(card.left, 4, reason: '网格 padding 为 0，只留单元内边距 4dp');
    expect(card.width, 122);
  });

  testWidgets('411 / 432 宽贴边后仍固定 3 列（回归：贴边曾变 4 列）',
      (tester) async {
    for (final width in [411.0, 432.0]) {
      await _pump(tester, fullBleed: true, width: width);
      expect(tester.takeException(), isNull);

      final preview = tester.getRect(find.byType(BoundedComicPreview));
      expect(preview.width, width);

      final cellWidth = width / 3;
      final first = tester.getRect(_tile(1));
      expect(first.left, 0);
      expect(first.width, closeTo(cellWidth, 0.01));
      expect(tester.getRect(_tile(3)).left, closeTo(cellWidth * 2, 0.01));
      // 第 4 个必须在第二行行首，不能出现在第一行第 4 列。
      expect(tester.getRect(_tile(4)).left, 0);
      expect(tester.getRect(_tile(4)).top,
          greaterThan(tester.getRect(_tile(1)).top));

      final card = tester.getRect(_cardFrame().first);
      expect(card.left, 4);
      expect(card.width, closeTo(cellWidth - 8, 0.01));
    }
  });

  testWidgets('未开启贴边：保持基类 16dp 内边距，卡片不会贴边', (tester) async {
    await _pump(tester, fullBleed: false);
    expect(tester.takeException(), isNull);

    final preview = tester.getRect(find.byType(BoundedComicPreview));
    expect(preview.left, 16);
    expect(preview.width, 358);

    final title = tester.getRect(find.text('预览'));
    expect(title.left, 32, reason: '基类 16 + ListTile 16');

    final card = tester.getRect(_cardFrame().first);
    expect(card.left, 20, reason: '基类 16 + 单元内边距 4');
  });
}
