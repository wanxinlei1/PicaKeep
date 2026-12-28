import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/favorite_fill_glyph.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_components.dart';

void main() {
  Future<void> pumpIcon(WidgetTester tester, bool favorited) =>
      tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(child: OnlineComicFavoriteIcon(favorited: favorited)),
        ),
      ));

  ({double fill, double iconScale, double ring}) motion(WidgetTester tester) =>
      tester
          .widget<FavoriteFillGlyph>(find.byType(FavoriteFillGlyph))
          .motion;

  testWidgets('首次挂载即已收藏：直接实心，不播放', (tester) async {
    await pumpIcon(tester, true);
    await tester.pump();
    expect(motion(tester).fill, 1, reason: '挂载即终态，不重播');
    expect(motion(tester).iconScale, 1);
  });

  testWidgets('首次挂载未收藏：空心，不播放', (tester) async {
    await pumpIcon(tester, false);
    await tester.pump();
    expect(motion(tester).fill, 0);
    expect(motion(tester).ring, -1);
  });

  testWidgets('false → true 播完整 D 方案；true → false 只淡出', (tester) async {
    await pumpIcon(tester, false);
    await tester.pump();
    expect(motion(tester).fill, 0);

    await pumpIcon(tester, true);
    await tester.pump();
    final start = motion(tester);
    expect(start.fill, 0);
    expect(start.ring, -1, reason: '收缩段不画圆环');

    await tester.pump(favoriteFillDuration * .6);
    expect(motion(tester).fill, greaterThan(0));
    expect(motion(tester).ring, greaterThanOrEqualTo(0));

    await tester.pump(favoriteFillDuration);
    expect(motion(tester).fill, 1);
    expect(motion(tester).ring, 1);
    expect(motion(tester).iconScale, 1);

    // 取消收藏：只淡出，不出圆环、不缩放。
    await pumpIcon(tester, false);
    await tester.pump();
    expect(motion(tester).fill, 1, reason: '从实心开始淡出');
    expect(motion(tester).ring, -1, reason: '取消不该有庆祝感');

    await tester.pump(favoriteFillDuration * .6);
    expect(motion(tester).fill, lessThan(1));
    expect(motion(tester).fill, greaterThan(0));
    expect(motion(tester).ring, -1);
    expect(motion(tester).iconScale, 1);

    await tester.pump(favoriteFillDuration);
    expect(motion(tester).fill, 0);
  });

  testWidgets('收藏态用 #FF3B5C，未收藏用 onSurface 70%', (tester) async {
    await pumpIcon(tester, true);
    await tester.pump();
    var glyph =
        tester.widget<FavoriteFillGlyph>(find.byType(FavoriteFillGlyph));
    expect(favoriteFillColor, const Color(0xFFFF3B5C));
    expect(glyph.fillColor, favoriteFillColor);
    expect(glyph.color, favoriteFillColor, reason: '收藏态的描边也应是红色');

    await pumpIcon(tester, false);
    await tester.pump();
    glyph = tester.widget<FavoriteFillGlyph>(find.byType(FavoriteFillGlyph));
    expect(glyph.color.a, moreOrLessEquals(0.7, epsilon: 1e-6));
    expect(glyph.color, isNot(favoriteFillColor));
  });

  testWidgets('图标盒保持 24×24，圆环靠 OverflowBox 溢出绘制', (tester) async {
    await pumpIcon(tester, true);
    await tester.pump();
    expect(tester.getSize(find.byType(FavoriteFillGlyph)), const Size(24, 24),
        reason: '布局盒不能变大，否则会顶动整行图标区');
    expect(find.byType(OverflowBox), findsOneWidget,
        reason: '32dp 圆环必须能画出 24dp 盒');
  });

  testWidgets('OnlineComicIconAction 的 iconWidget 优先于 icon', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: OnlineComicIconAction(
          icon: Icons.bookmark_border,
          iconWidget: const Text('GLYPH'),
          label: '收藏',
          onTap: () {},
        ),
      ),
    ));
    expect(find.text('GLYPH'), findsOneWidget);
    expect(find.byIcon(Icons.bookmark_border), findsNothing);
    expect(find.text('收藏'), findsOneWidget);
  });
}
