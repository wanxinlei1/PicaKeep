import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/comic_preview.dart';

void main() {
  test('EH retains independent, sprite, missing-image page identity and query',
      () {
    final result = parseEhPreviews('''
      <div id="gdt" class="gt100">
      <a href="/s/a/42-1"><div style="width:100px;height:140px;background:transparent url(//ehgt.org/sprite.jpg) 0px 0px no-repeat"></div></a>
      <a href="/s/b/42-2"><div style="width:100px;height:140px;background-image:url(/sprite.webp);background-position:-100px 0px;background-size:200px 140px"></div></a>
      <a href="/s/c/42-3"><img data-src="/third.jpg"></a>
      <a href="/s/d/42-4"></a></div>
      <table class="ptt"><tr><td><a href="?p=1">2</a></td><td><a href="?p=2">3</a></td></tr></table>
      ''', Uri.parse('https://exhentai.org/g/42/token/?nw=1'));
    expect(result.entries.map((e) => e.pageNumber), [1, 2, 3, 4]);
    expect(
        result.entries[0].thumbnail.toString(), 'https://ehgt.org/sprite.jpg');
    expect(result.entries[0].crop!.width, 100);
    expect(result.entries[1].crop!.x, 100);
    expect(result.entries[1].crop!.backgroundWidth, 200);
    expect(result.entries[2].thumbnail.toString(),
        'https://exhentai.org/third.jpg');
    expect(result.entries[3].thumbnail, isNull);
    expect(result.next.toString(), 'https://exhentai.org/g/42/token/?nw=1&p=1');
  });
  test('EH 真实雪碧图格式：纵向偏移 0 不带 px 时仍能裁切（回归截图全格不可用）',
      () {
    // 2026-12-15 真实 EH 画廊页（63 页 / 每页 20 格）的实际片段：
    // `background:... url(...) -200px 0 no-repeat`，y 偏移是没有 px 的 0；
    // 同一张雪碧图被 20 个 <a> 共用，必须靠 background-position 裁切。
    final result = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="https://e-hentai.org/s/aaa/42-1"><div title="Page 1: 001.webp" style="width:197px;height:300px;background:transparent url(https://img.invalid/42-0.webp) -0px 0 no-repeat"></div></a>
      <a href="https://e-hentai.org/s/bbb/42-2"><div title="Page 2: 002.webp" style="width:197px;height:300px;background:transparent url(https://img.invalid/42-0.webp) -200px 0 no-repeat"></div></a>
      <a href="https://e-hentai.org/s/ccc/42-3"><div title="Page 3: 003.webp" style="width:197px;height:300px;background:transparent url(https://img.invalid/42-0.webp) -400px 0 no-repeat"></div></a>
      </div>
      <table class="ptt"><tr>
        <td class="ptds"><a href="https://e-hentai.org/g/42/token/" onclick="return false">1</a></td>
        <td onclick="document.location=this.firstChild.href"><a href="https://e-hentai.org/g/42/token/?p=1" onclick="return false">2</a></td>
        <td onclick="document.location=this.firstChild.href"><a href="https://e-hentai.org/g/42/token/?p=1" onclick="return false">&gt;</a></td>
      </tr></table>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    expect(result.entries.map((e) => e.pageNumber), [1, 2, 3]);
    expect(result.entries.every((e) => e.thumbnail != null), isTrue,
        reason: '共享雪碧图有裁切几何时必须出图，不能退化成「预览裁切不可用」');
    expect(result.entries.every((e) => e.sharedSheet), isTrue);
    for (var i = 0; i < result.entries.length; i++) {
      final crop = result.entries[i].crop!;
      expect(crop.x, 200.0 * i);
      expect(crop.y, 0);
      expect(crop.width, 197);
      expect(crop.height, 300);
    }
    expect(result.next.toString(), 'https://e-hentai.org/g/42/token/?p=1');
  });
  test('EH background-position 声明中的无单位 0 同样可解析', () {
    final result = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="/s/a/42-1"><div style="width:197px;height:300px;background-image:url(/sheet.webp);background-position:-0px 0;background-size:394px 300px"></div></a>
      <a href="/s/b/42-2"><div style="width:197px;height:300px;background-image:url(/sheet.webp);background-position:-197px 0;background-size:394px 300px"></div></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    expect(result.entries.every((e) => e.thumbnail != null), isTrue);
    expect(result.entries.first.crop!.x, 0);
    expect(result.entries.last.crop!.x, 197);
  });
  test('EH 200px sprite, independent CSS and final page never guess slots', () {
    final result = parseEhPreviews('''<div id="gdt" class="gt200">
      <a href="/s/a/42-41"><div style="width:200px;height:280px;background:transparent url(/s.jpg) -3800px 0px"></div></a>
      <a href="/s/b/42-42"><div style="background:transparent url(/one.jpg)"></div></a>
      <a href="/s/c/42-43"><div style="background:transparent url(/bad.jpg) -4000px 0px"></div></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/?p=1'));
    expect(result.entries.first.pageNumber, 41);
    expect(result.entries.first.crop!.x, 3800);
    expect(result.entries[1].crop, isNull);
    expect(result.entries[2].thumbnail, isNull);
    expect(result.next, isNull);
  });
  test('NH genuine targets and lazy images retain hole without original pages',
      () {
    final result = parseNhentaiPreviews('''
      <a class="gallerythumb" href="/g/42/1/"><img src="data:image/gif,x" data-src="//t.example/one.webp"></a>
      <a class="gallerythumb" href="/g/42/2/"></a>
      <a class="gallerythumb" href="/g/42/3/"><img src="../last.jpg"></a>
      ''', Uri.parse('https://nhentai.net/g/42/'));
    expect(result.entries.map((e) => e.pageNumber), [1, 2, 3]);
    expect(result.entries.first.thumbnail.toString(),
        'https://t.example/one.webp');
    expect(result.entries[1].thumbnail, isNull);
    expect(result.entries.last.thumbnail.toString(),
        'https://nhentai.net/g/last.jpg');
    expect(
        result.entries.every((e) => e.crop == null && !e.sharedSheet), isTrue);
    expect(result.next, isNull);
  });
  test('EH shared sprite without proven geometry fails explicitly', () {
    final result = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="/s/a/42-1"><div style="width:200px;height:280px;background-image:url(/sheet.webp)"></div></a>
      <a href="/s/b/42-2"><div style="width:200px;height:280px;background-image:url(/sheet.webp)"></div></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    expect(result.entries.map((e) => e.pageNumber), [1, 2]);
    for (final entry in result.entries) {
      expect(entry.thumbnail, isNull,
          reason: 'a shared sheet without a proven crop must not be drawn '
              'as a whole page');
      expect(entry.crop, isNull);
      expect(entry.sharedSheet, isTrue);
    }
  });
  test('EH shared image URL without background geometry fails explicitly', () {
    final result = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="/s/a/42-1"><img src="/same.jpg"></a>
      <a href="/s/b/42-2"><img src="/same.jpg"></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    expect(result.entries.map((e) => e.pageNumber), [1, 2]);
    for (final entry in result.entries) {
      expect(entry.thumbnail, isNull);
      expect(entry.crop, isNull);
      expect(entry.sharedSheet, isTrue);
    }
  });
  test('EH shared sprite with a proven per-page position keeps its crop', () {
    final result = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="/s/a/42-1"><div style="width:200px;height:280px;background:transparent url(/sheet.webp) 0px 0px no-repeat"></div></a>
      <a href="/s/b/42-2"><div style="width:200px;height:280px;background:transparent url(/sheet.webp) -200px 0px no-repeat"></div></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    expect(result.entries.map((e) => e.pageNumber), [1, 2]);
    expect(result.entries.first.crop!.x, 0);
    expect(result.entries.first.crop!.width, 200);
    expect(result.entries[1].crop!.x, 200);
    expect(result.entries.first.thumbnail, isNotNull);
    expect(result.entries[1].thumbnail, isNotNull);
    expect(result.entries.every((e) => e.sharedSheet), isTrue);
    expect(result.entries.every((e) => !e.crop!.inferred), isTrue);
  });
  test('EH shared sprite with identical positions never reuses page one', () {
    final result = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="/s/a/42-1"><div style="width:200px;height:280px;background-image:url(/sheet.webp);background-position:0px 0px;background-size:400px 280px"></div></a>
      <a href="/s/b/42-2"><div style="width:200px;height:280px;background-image:url(/sheet.webp);background-position:0px 0px;background-size:400px 280px"></div></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    for (final entry in result.entries) {
      expect(entry.thumbnail, isNull);
      expect(entry.crop, isNull);
      expect(entry.sharedSheet, isTrue);
    }
  });
  test('EH unique background with background-size stays a whole image', () {
    for (final size in ['400px 560px', '600px 840px', '800px 1120px']) {
      final result = parseEhPreviews('''
        <div id="gdt" class="gt200">
        <a href="/s/a/42-1"><div style="width:200px;height:280px;background-image:url(/only.jpg);background-size:$size"></div></a>
        </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
      final entry = result.entries.single;
      expect(entry.thumbnail, isNotNull, reason: size);
      expect(entry.crop, isNull, reason: size);
      expect(entry.sharedSheet, isFalse, reason: size);
    }
  });
  test('EH distinct background URLs stay independent whole images', () {
    final result = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="/s/a/42-1"><div style="width:200px;height:280px;background-image:url(/one.jpg)"></div></a>
      <a href="/s/b/42-2"><div style="width:200px;height:280px;background-image:url(/two.jpg)"></div></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    expect(result.entries.map((e) => e.pageNumber), [1, 2]);
    for (final entry in result.entries) {
      expect(entry.thumbnail, isNotNull);
      expect(entry.crop, isNull);
      expect(entry.sharedSheet, isFalse);
    }
  });
  test('EH single background page one is a whole image but later pages fail',
      () {
    final first = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="/s/a/42-1"><div style="width:200px;height:280px;background-image:url(/only.webp)"></div></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    expect(first.entries.single.thumbnail, isNotNull);
    expect(first.entries.single.crop, isNull);
    expect(first.entries.single.sharedSheet, isFalse);

    for (final html in [
      '''<div id="gdt" class="gt200">
      <a href="/s/a/42-21"><div style="width:200px;height:280px;background-image:url(/only.webp)"></div></a>
      </div>''',
      '''<div id="gdt">
      <a href="/s/a/42-21"><div style="width:200px;height:280px;background-image:url(/only.webp)"></div></a>
      </div>''',
    ]) {
      final later = parseEhPreviews(
          html, Uri.parse('https://e-hentai.org/g/42/token/?p=1'));
      final entry = later.entries.single;
      expect(entry.thumbnail, isNull,
          reason: 'a lone background after page one has no proven column');
      expect(entry.crop, isNull);
      expect(entry.sharedSheet, isTrue);
    }
  });
  test('EH data URI placeholder does not hide the real sprite URL', () {
    final result = parseEhPreviews('''
      <div id="gdt" class="gt200">
      <a href="/s/a/42-1"><div style="width:200px;height:280px;background-image:url(data:image/gif;base64,R0lGODlhAQABAAAAACw=)"><div style="background-image:url(/only.webp)"></div></div></a>
      </div>''', Uri.parse('https://e-hentai.org/g/42/token/'));
    final entry = result.entries.single;
    expect(entry.thumbnail.toString(), 'https://e-hentai.org/only.webp');
    expect(entry.crop, isNull);
    expect(entry.sharedSheet, isFalse);
  });
  test('EH shared background with unknown extension or missing class fails',
      () {
    for (final html in [
      '''<div id="gdt" class="gt100">
      <a href="/s/a/42-1"><div style="width:100px;height:140px;background-image:url(/sheet.avif)"></div></a>
      <a href="/s/b/42-2"><div style="width:100px;height:140px;background-image:url(/sheet.avif)"></div></a>
      </div>''',
      '''<div id="gdt">
      <a href="/s/a/42-1"><div style="width:200px;height:280px;background-image:url(/sheet.webp)"></div></a>
      <a href="/s/b/42-2"><div style="width:200px;height:280px;background-image:url(/sheet.webp)"></div></a>
      </div>''',
    ]) {
      final result =
          parseEhPreviews(html, Uri.parse('https://e-hentai.org/g/42/token/'));
      for (final entry in result.entries) {
        expect(entry.thumbnail, isNull);
        expect(entry.crop, isNull);
        expect(entry.sharedSheet, isTrue);
      }
    }
  });

  // 预览区「手动翻页」形态（实现见 `BoundedComicPreview`）：横滑 + 按钮翻页、
  // 首/末页禁用、停在末页自动预取、失败可重试、scope 失效只给提示。
  _previewPagingTests();
}

// 预览区「手动翻页」形态的 widget 用例。
//
// 形态（详见 `BoundedComicPreview` 类注释）：
// - 横向 `PageView`，**一页 = 一屏**：手机竖屏 3 列 × 3 行 = 9 个单元；更宽屏幕
//   列数自然变多、行数仍是 3（`pageSize = 列数 × 3`，不写死）；
// - 底部「上一页 / 下一页」按钮 + 「第 x / y 页」指示，首/末页禁用；
// - 每页仍是 venera 网格几何（手机固定 3 列、比例 0.68、圆角 8 + `outline` 描边、
//   图 `BoxFit.contain` 居中、图下默认正文页码；标题是 ListTile 形态的「预览」），
//   网格高度恰好 3 行且 `NeverScrollableScrollPhysics`（页内不滚动）；
// - 停在最后一页自动预取下一批；预取失败给错误 + 重试，不无限转圈；
// - scope 不匹配时只显示提示，不画网格、不抛异常；
// - 旋转/分屏改变列数时当前页夹紧到新的最后一页，不会停在空白页。
//
// ⚠️ 一页多少个现在**取决于视口宽度**，所以每个 widget 用例都先钉住视口尺寸。

ComicPreviewDocument _pages(int count, {int from = 1, Uri? next}) =>
    ComicPreviewDocument([
      for (var page = from; page < from + count; page++)
        ComicPreviewEntry(
            pageNumber: page, target: Uri.parse('https://example.org/$page'))
    ], next: next);

/// 手机竖屏视口（iPhone 14 尺寸）。
const _phoneSize = Size(390, 844);

/// 手机详情页里预览区的可用宽：预览区贴满屏幕（网格左右 padding 为 0），
/// 手机封顶 3 列，390 → 单元宽 130。
const _phoneWidth = 390.0;

/// 把预览区放进详情页真实的位置：`Column`（基类 `afterDescription` 是 box 插槽）。
Widget _host(Widget preview) => MaterialApp(
    home: Scaffold(
        body: SingleChildScrollView(child: Column(children: [preview]))));

/// 钉住视口再 pump：一页格子数由宽度决定，不钉住尺寸断言就不稳定。
Future<void> _pumpPreview(WidgetTester tester, Widget preview,
    {Size size = _phoneSize}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(_host(preview));
}

/// 网格所在的 `GridView`（一页一个；PageView 只建可见页）。
GridView _grid(WidgetTester tester) =>
    tester.widget<GridView>(find.byType(GridView));

/// 单元 `Semantics`（label =「第 N 页，点击阅读」）：单元可见文本只有页码数字，
/// 用 Semantics 定位「第几格」比文本更稳（翻页条里也有数字）。
Finder _tile(int page) => find.byWidgetPredicate(
    (widget) =>
        widget is Semantics && widget.properties.label == '第 $page 页，点击阅读',
    skipOffstage: false);

/// 把像素坐标按 0.1 取整，用来把「同一行 / 同一列」的单元分组。
int _px(double value) => (value * 10).round();

int _indicatorPage(WidgetTester tester) {
  final text = tester
      .widgetList<Text>(find.descendant(
          of: find.byType(BoundedComicPreview), matching: find.byType(Text)))
      .map((text) => text.data ?? '')
      .firstWhere((data) => data.startsWith('第 '));
  return int.parse(RegExp(r'第 (\d+)').firstMatch(text)!.group(1)!);
}

void _previewPagingTests() {
  test('布局：手机宽 3 列 × 3 行 = 9 个一页，更宽自然多列', () {
    final phone = ComicPreviewLayout.of(_phoneWidth);
    expect(phone.columns, 3);
    expect(phone.pageSize, 9);
    expect(phone.cellWidth, closeTo(390 / 3, 0.001));
    expect(phone.cellHeight, closeTo(390 / 3 / 0.68, 0.001));
    expect(phone.gridHeight, closeTo(phone.cellHeight * 3, 0.001));

    // 手机宽度封顶 3 列：贴边后 411/432dp 的屏幕不会因可用宽 >390 变成 4 列。
    for (final width in [393.0, 411.0, 432.0]) {
      final layout = ComicPreviewLayout.of(width);
      expect(layout.columns, 3, reason: '$width 宽仍为 3 列');
      expect(layout.cellWidth, closeTo(width / 3, 0.001));
      expect(layout.pageSize, 9);
    }

    // 更宽屏幕只增列、不增行：列数随宽度自然变化，没有写死。
    expect(ComicPreviewLayout.of(600).columns, 5);
    expect(ComicPreviewLayout.of(600).pageSize, 15);
    expect(ComicPreviewLayout.of(1200).columns, 10);
    expect(ComicPreviewLayout.of(1200).pageSize, 30);

    // 边界：极窄至少 1 列；非法宽度不抛异常、退化为空布局。
    expect(ComicPreviewLayout.of(100).columns, 1);
    expect(ComicPreviewLayout.of(0).isEmpty, isTrue);
    expect(ComicPreviewLayout.of(double.infinity).isEmpty, isTrue);
    expect(ComicPreviewLayout.of(-10).isEmpty, isTrue);
  });
  test('contain：图（含雪碧图裁切块）居中放进格子，不裁切、不变形', () {
    expect(BoundedComicPreview.previewImageFit, BoxFit.contain);

    // 普通竖图 200x280 放进手机格子的图区（约 116.7x151.3，竖长）：contain 按高度
    // 缩放到贴满高度，宽度小于图区、**左右居中留白**；源矩形就是整张图（不裁切）。
    const figure = Size(116.7, 151.3);
    final portrait = BoundedComicPreview.previewImageGeometry(
        const Rect.fromLTWH(0, 0, 200, 280), figure);
    expect(portrait.source, const Rect.fromLTWH(0, 0, 200, 280),
        reason: 'contain 不裁切内容');
    expect(portrait.destination.height, closeTo(figure.height, 1e-9),
        reason: '高度贴满图区');
    expect(portrait.destination.width, lessThan(figure.width),
        reason: '宽度按比例缩进 → 左右留白');
    expect(portrait.destination.width / portrait.destination.height,
        closeTo(200 / 280, 1e-9), reason: '与源图同比例 → 不变形');
    expect(portrait.destination.center.dx, closeTo(58.35, 1e-9),
        reason: '居中放置');
    expect(portrait.destination.center.dy, closeTo(75.65, 1e-9),
        reason: '居中放置');

    // 有 crop 的雪碧图：只画裁切块（源矩形就是裁切块），同样按 contain 居中。
    const crop = Rect.fromLTWH(100, 0, 100, 140);
    final sprite = BoundedComicPreview.previewImageGeometry(
        crop, const Size(100, 100));
    expect(sprite.source, crop, reason: '源矩形就是裁切块，不外扩');
    expect(sprite.destination.height, closeTo(100, 1e-9));
    expect(sprite.destination.width, lessThan(100));
    expect(sprite.destination.center.dx, closeTo(50, 1e-9), reason: '居中');
    expect(sprite.destination.center.dy, closeTo(50, 1e-9), reason: '居中');

    // 宽图放进更方的格子：改由宽度贴满、上下留白。
    final landscape = BoundedComicPreview.previewImageGeometry(
        const Rect.fromLTWH(0, 0, 280, 200), const Size(100, 100));
    expect(landscape.destination.width, closeTo(100, 1e-9));
    expect(landscape.destination.height, lessThan(100));

    // 非法尺寸：返回空矩形让调用方跳过绘制，不抛异常 / 不产出 NaN。
    final empty = BoundedComicPreview.previewImageGeometry(
        Rect.zero, const Size(100, 100));
    expect(empty.source.isEmpty, isTrue);
    expect(empty.destination.isEmpty, isTrue);
    final noBox = BoundedComicPreview.previewImageGeometry(
        const Rect.fromLTWH(0, 0, 10, 10), Size.zero);
    expect(noBox.source.isEmpty, isTrue);
  });
  testWidgets('手机 390 宽：一页 3 列 × 3 行 = 9 个单元，一屏刚好填满且网格不滚动',
      (tester) async {
    await _pumpPreview(
        tester,
        BoundedComicPreview(
          document: _pages(30),
          scope: 'account-a',
          currentScope: () => 'account-a',
          headers: (_) => const <String, String>{},
          onRead: (_) async {},
        ));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // 区块标题是 venera `ListTile(title: Text("Preview".tl))` 的中文文案「预览」：
    // 左对齐 + ListTile 的行内边距/高度，标题档位是 bodyLarge。
    expect(find.text('预览'), findsOneWidget);
    expect(find.text('Preview'), findsNothing);
    expect(find.widgetWithText(ListTile, '预览'), findsOneWidget);
    final theme = Theme.of(tester.element(find.byType(BoundedComicPreview)));
    final previewRect = tester.getRect(find.byType(BoundedComicPreview));
    final titleRect = tester.getRect(find.text('预览'));
    expect(titleRect.left - previewRect.left, closeTo(16, 0.5),
        reason: '标题左对齐（ListTile 默认 contentPadding 16）');
    expect(titleRect.center.dx, lessThan(previewRect.center.dx),
        reason: '标题不能居中');
    final titleStyle =
        DefaultTextStyle.of(tester.element(find.text('预览'))).style;
    expect(titleStyle.fontSize, theme.textTheme.bodyLarge?.fontSize,
        reason: 'ListTile 标题档位是 bodyLarge（venera 同款）');
    // 横向 PageView 存在，初始第 1 页。
    final pageView = tester.widget<PageView>(find.byType(PageView));
    expect(pageView.scrollDirection, Axis.horizontal);
    expect(pageView.controller!.initialPage, 0);

    // venera 网格几何：手机固定 3 列、比例 0.68；网格列数直接取布局结果。
    final grid = _grid(tester);
    expect(grid.gridDelegate,
        isA<SliverGridDelegateWithFixedCrossAxisCount>());
    final delegate =
        grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
    expect(delegate.crossAxisCount, 3);
    expect(delegate.crossAxisCount, BoundedComicPreview.phoneColumns);
    expect(delegate.childAspectRatio, BoundedComicPreview.childAspectRatio);
    expect(delegate.childAspectRatio, 0.68);
    expect(grid.physics, isA<NeverScrollableScrollPhysics>(),
        reason: '一页就是一屏，页内不能有任何滚动');

    // 第一页恰好 9 格（页码 1..9 在树上），第 10 格属于第 2 页、不构建。
    final layout = ComicPreviewLayout.of(_phoneWidth);
    expect(layout.columns, 3);
    expect(layout.pageSize, 9);
    final rects = <Rect>[];
    for (var page = 1; page <= layout.pageSize; page++) {
      expect(_tile(page), findsOneWidget, reason: '第 $page 格');
      rects.add(tester.getRect(_tile(page)));
    }
    expect(_tile(10), findsNothing, reason: '第 10 格属于第 2 页');

    // 3 列 × 3 行：按左上角分组，纵向 3 个不同 top、横向 3 个不同 left。
    expect(rects.map((rect) => _px(rect.top)).toSet().length, 3, reason: '3 行');
    expect(rects.map((rect) => _px(rect.left)).toSet().length, 3,
        reason: '手机宽度下 3 列');
    // 单元矩形 = 网格项矩形：宽高由布局算出，比例 0.68。
    for (final rect in rects) {
      expect(rect.width, closeTo(layout.cellWidth, 0.01));
      expect(rect.height, closeTo(layout.cellHeight, 0.01));
      expect(rect.width / rect.height, closeTo(0.68, 0.001));
    }

    // 一屏刚好填满：网格高度 = 3 行 × 格高，最后一行底边贴住网格底边，
    // 网格自身没有可滚动范围。
    final gridRect = tester.getRect(find.byType(GridView));
    expect(gridRect.height, closeTo(layout.gridHeight, 0.01));
    expect(rects.map((rect) => rect.bottom).reduce((a, b) => a > b ? a : b),
        closeTo(gridRect.bottom, 0.01));
    final gridScrollable = tester.state<ScrollableState>(find.descendant(
        of: find.byType(GridView), matching: find.byType(Scrollable)));
    expect(gridScrollable.position.maxScrollExtent, lessThan(0.5),
        reason: '一页一屏：页内不能滚动');

    // 视口高度随内容自适应：整块 = 标题 + 3 行网格 + 翻页条，网格区（PageView）
    // 高度就等于 3 行，没有额外留白，也没有页内滚动区域。
    final blockRect = tester.getRect(find.byType(BoundedComicPreview));
    final pageViewRect = tester.getRect(find.byType(PageView));
    expect(pageViewRect.height, closeTo(layout.gridHeight, 0.01));
    expect(gridRect.top, closeTo(pageViewRect.top, 0.01));
    expect(gridRect.bottom, closeTo(pageViewRect.bottom, 0.01));
    expect(pageViewRect.top - blockRect.top, lessThan(80),
        reason: '网格上方只有标题行');
    expect(blockRect.bottom - pageViewRect.bottom, lessThan(80),
        reason: '网格下方只有翻页条');

    // 圆角 8 + `outline` 实色描边：与 venera 一致，每个单元一个。
    final scheme = theme.colorScheme;
    final frames = tester
        .widgetList<Container>(find.descendant(
            of: find.byType(BoundedComicPreview),
            matching: find.byWidgetPredicate((widget) =>
                widget is Container &&
                widget.foregroundDecoration is BoxDecoration)))
        .toList();
    expect(frames, hasLength(rects.length), reason: '每个单元一个描边框');
    for (final frame in frames) {
      final decoration = frame.foregroundDecoration as BoxDecoration;
      expect(decoration.borderRadius, BorderRadius.circular(8));
      final border = decoration.border as Border;
      expect(border.top.color, scheme.outline, reason: 'outline 实色描边');
      expect(border.top.color, isNot(scheme.outlineVariant),
          reason: '不是降 alpha 的 outlineVariant');
    }

    // 单元内边距照 venera：手机（`context.width < changePoint`）是 4dp。
    final tilePadding = tester.widget<Padding>(
        find.descendant(of: _tile(1), matching: find.byType(Padding)).first);
    expect(tilePadding.padding, const EdgeInsets.all(4),
        reason: '手机（宽 < 600）单元内边距 4dp，与 venera 一致');

    // 图下只写页码（venera `Text((index + 1).toString())`），且只出现本页页码。
    for (var page = 1; page <= layout.pageSize; page++) {
      expect(find.text('$page', skipOffstage: false), findsOneWidget,
          reason: '第 $page 格页码');
    }
    expect(find.text('${layout.pageSize + 1}', skipOffstage: false), findsNothing,
        reason: '第 2 页的单元不在第 1 页');
    // 页码不是「第 N 页」这种文案（那是 Semantics label 与翻页条的事）。
    expect(
        find.byWidgetPredicate(
            (widget) => widget is Text && widget.data == '第 1 页'),
        findsNothing);

    // 图下页码与 venera `Text((index + 1).toString())` 一致：**不加 style**，
    // 用主题默认正文（bodyMedium）渲染，居中在格子下方。
    final number = tester.widget<Text>(find.text('1'));
    expect(number.style, isNull, reason: '页码不加显式样式（venera 同款）');
    final numberDefault =
        DefaultTextStyle.of(tester.element(find.text('1'))).style;
    expect(numberDefault.fontSize, theme.textTheme.bodyMedium?.fontSize,
        reason: '页码按默认正文档位渲染');
    expect(tester.getCenter(find.text('1')).dx,
        closeTo(tester.getRect(_tile(1)).center.dx, 0.5),
        reason: '页码居中');

    // 30 条 = 4 页（9 + 9 + 9 + 3）。
    expect(find.text('第 1 / 4 页'), findsOneWidget);
  });

  testWidgets('左右滑动可翻页', (tester) async {
    await _pumpPreview(
        tester,
        BoundedComicPreview(
          document: _pages(30),
          scope: 'account-a',
          currentScope: () => 'account-a',
          headers: (_) => const <String, String>{},
          onRead: (_) async {},
        ));
    await tester.pump();
    expect(_indicatorPage(tester), 1);

    // 起点放在网格左内边距里（不在任何单元的点击热区上），避免点按手势参与竞技场；
    // 网格只认竖直拖拽，横向拖拽由 PageView 接管。
    final viewport = tester.getRect(find.byType(PageView));
    final start = Offset(viewport.left + 2, viewport.top + 24);
    // 拖 3/4 页宽：松手后按最近页吸附，稳定前进一页（拖满整页宽会在相邻两页间跳）。
    final travel = viewport.width * 0.75;

    // 向左滑 = 下一页（第 10..18 个）。
    await tester.dragFrom(start, Offset(-travel, 0));
    await tester.pumpAndSettle();
    expect(_indicatorPage(tester), 2);
    expect(_tile(10), findsOneWidget);
    expect(_tile(18), findsOneWidget);
    expect(_tile(1), findsNothing);

    // 向右滑 = 上一页（回到第 1..9 个）。
    await tester.dragFrom(start, Offset(travel, 0));
    await tester.pumpAndSettle();
    expect(_indicatorPage(tester), 1);
    expect(_tile(1), findsOneWidget);
    expect(_tile(10), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('按钮可翻页，首/末页按钮禁用', (tester) async {
    await _pumpPreview(
        tester,
        BoundedComicPreview(
          document: _pages(30),
          scope: 'account-a',
          currentScope: () => 'account-a',
          headers: (_) => const <String, String>{},
          onRead: (_) async {},
        ));
    await tester.pump();

    TextButton buttonOf(String label) => tester.widget<TextButton>(
        find.ancestor(of: find.text(label), matching: find.byType(TextButton)));

    // 首页：上一页禁用、下一页可用。
    expect(find.text(BoundedComicPreview.previousPageLabel), findsOneWidget);
    expect(find.text(BoundedComicPreview.nextPageLabel), findsOneWidget);
    expect(buttonOf(BoundedComicPreview.previousPageLabel).onPressed, isNull);
    expect(buttonOf(BoundedComicPreview.nextPageLabel).onPressed, isNotNull);
    expect(find.text('第 1 / 4 页'), findsOneWidget);

    // 点下一页 → 第 2 页（第 10..18 个）。
    await tester.tap(find.text(BoundedComicPreview.nextPageLabel));
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 4 页'), findsOneWidget);
    expect(_tile(10), findsOneWidget);
    expect(_tile(18), findsOneWidget);
    expect(_tile(9), findsNothing);
    expect(buttonOf(BoundedComicPreview.previousPageLabel).onPressed, isNotNull);
    expect(buttonOf(BoundedComicPreview.nextPageLabel).onPressed, isNotNull);

    // 点上一页 → 回到第 1 页。
    await tester.tap(find.text(BoundedComicPreview.previousPageLabel));
    await tester.pumpAndSettle();
    expect(find.text('第 1 / 4 页'), findsOneWidget);
    expect(_tile(1), findsOneWidget);

    // 跳到末页（第 4 页 = 第 28..30 个）：下一页禁用。
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.text(BoundedComicPreview.nextPageLabel));
      await tester.pumpAndSettle();
    }
    expect(find.text('第 4 / 4 页'), findsOneWidget);
    expect(_tile(28), findsOneWidget);
    expect(_tile(30), findsOneWidget);
    expect(_tile(27), findsNothing);
    expect(buttonOf(BoundedComicPreview.nextPageLabel).onPressed, isNull);
    expect(buttonOf(BoundedComicPreview.previousPageLabel).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('停在最后一页自动预取下一批：失败给错误 + 重试，重试成功页码连续', (tester) async {
    var attempts = 0, chosen = 0;
    await _pumpPreview(
        tester,
        BoundedComicPreview(
          document: _pages(24, next: Uri.parse('https://example.org/?p=1')),
          scope: 'account-a',
          currentScope: () => 'account-a',
          headers: (_) => const <String, String>{},
          onRead: (page) async => chosen = page,
          loadDocumentWithAbort: (next, _) async {
            expect(next.queryParameters['p'], '1');
            attempts++;
            if (attempts == 1) throw StateError('synthetic failure');
            return _pages(6, from: 25);
          },
        ));
    await tester.pump();
    // 24 条 = 3 页（9 + 9 + 6）：第 1 页不是最后一页，不发请求。
    expect(attempts, 0);
    await tester.tap(find.text(BoundedComicPreview.nextPageLabel));
    await tester.pumpAndSettle();
    expect(attempts, 0);
    expect(find.text('第 2 / 3 页'), findsOneWidget);

    // 翻到最后一页（第 3 页）→ 触发预取；第一次故意失败。
    await tester.tap(find.text(BoundedComicPreview.nextPageLabel));
    await tester.pumpAndSettle();
    expect(attempts, 1);
    expect(find.text('预览加载失败，请重试'), findsOneWidget);
    // 失败态：不无限转圈（末页的加载指示不出现）。
    expect(
        find.descendant(
            of: find.byType(BoundedComicPreview),
            matching: find.byType(CircularProgressIndicator)),
        findsNothing);

    // 重试成功：+6 条（第 25..30 个）→ 共 30 条 = 4 页，仍停在第 3 页（19..27）。
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.text('预览加载失败，请重试'), findsNothing);
    expect(find.text('第 3 / 4 页'), findsOneWidget);
    expect(_tile(25), findsOneWidget, reason: '第 3 页含第 19..27 个');
    expect(_tile(28), findsNothing, reason: '第 4 页尚未翻过去');

    // 第 4 页 = 第 28..30 个：点单元 → 读到正确的页码。
    await tester.tap(find.text(BoundedComicPreview.nextPageLabel));
    await tester.pumpAndSettle();
    expect(find.text('第 4 / 4 页'), findsOneWidget);
    expect(_tile(28), findsOneWidget);
    // 页码文本在点击热区外，用单元 Semantics 定位热区。
    final tile = _tile(28);
    expect(tile, findsOneWidget);
    await tester.tap(find.descendant(of: tile, matching: find.byType(InkWell)));
    await tester.pump();
    expect(chosen, 28);
    expect(tester.takeException(), isNull);
  });

  testWidgets('首批为空（源只实现分页）时自动取首批，不留一屏空白', (tester) async {
    var attempts = 0;
    await _pumpPreview(
        tester,
        BoundedComicPreview(
          // `thumbnails == null` 但源实现了 loadThumbnails：JS 详情页给出的
          // 「空首批 + 偏移 0 的起始游标」，常态是纯空文档（连 entries 都没有）。
          document:
              ComicPreviewDocument(const [], next: Uri.parse('https://c/?o=0')),
          scope: 'account-a',
          currentScope: () => 'account-a',
          headers: (_) => const <String, String>{},
          onRead: (_) async {},
          loadDocumentWithAbort: (next, _) async {
            attempts++;
            return _pages(12, from: 1, next: Uri.parse('https://c/?o=12'));
          },
        ));
    // 首批回来之前底部有加载指示（无限动画），用有限次 pump 而不是 pumpAndSettle。
    for (var i = 0; i < 8 && attempts == 0; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    // 唯一一页就是最后一页、且是空页 → 立刻取首批（不需要用户先翻页）。
    expect(attempts, 1);
    for (var i = 0; i < 4 && _tile(1).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    // 首批 12 条 = 2 页（9 + 3）：第 1 页恰好 9 个，第 10 个已在第 2 页、不构建。
    expect(_tile(1), findsOneWidget);
    expect(_tile(9), findsOneWidget);
    expect(_tile(10), findsNothing);
    // 已经不是最后一页了：不再自动取下一批。
    expect(attempts, 1);
    expect(find.text('第 1 / 2 页'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('scope 不匹配时整个预览区换成提示，不画网格、不抛异常', (tester) async {
    await _pumpPreview(
        tester,
        BoundedComicPreview(
          // 文档是打开时（account-a）的快照。
          document: _pages(6, next: Uri.parse('https://example.org/?p=1')),
          scope: 'account-a',
          // 但当前已经是 account-b（换了账号）。
          currentScope: () => 'account-b',
          headers: (_) => const <String, String>{},
          onRead: (_) async {},
          loadDocumentWithAbort: (next, _) async =>
              const ComicPreviewDocument([]),
        ));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('来源或账号已改变，请重新打开详情'), findsOneWidget);
    expect(find.byType(PageView), findsNothing);
    expect(find.byType(GridView), findsNothing);
  });

  testWidgets('窄屏 320 宽：仍排 3 列 × 3 行，不溢出', (tester) async {
    await _pumpPreview(
        tester,
        BoundedComicPreview(
          document: _pages(20),
          scope: 'account-a',
          currentScope: () => 'account-a',
          headers: (_) => const <String, String>{},
          onRead: (_) async {},
        ),
        size: const Size(320, 640));
    await tester.pump();

    // 320 宽：网格左右 padding 为 0，手机封顶 3 列。
    final layout = ComicPreviewLayout.of(320);
    expect(layout.columns, 3);
    expect(layout.pageSize, 9);
    expect(_tile(1), findsOneWidget);
    expect(_tile(9), findsOneWidget);
    expect(_tile(10), findsNothing);
    // 窄屏下所有格子都排进 3 行（不溢出，也没有单元的宽高比被压缩）。
    final rects = [
      for (var page = 1; page <= 9; page++) tester.getRect(_tile(page))
    ];
    expect(rects.map((rect) => _px(rect.left)).toSet().length, 3);
    expect(rects.map((rect) => _px(rect.top)).toSet().length, 3);
    // 任何 RenderFlex 溢出 / 布局断言都会落在这里。
    expect(tester.takeException(), isNull);
  });

  testWidgets('变宽导致一页格子数变多时，当前页夹紧到新的最后一页，不停在空白页',
      (tester) async {
    await _pumpPreview(
        tester,
        BoundedComicPreview(
          document: _pages(45),
          scope: 'account-a',
          currentScope: () => 'account-a',
          headers: (_) => const <String, String>{},
          onRead: (_) async {},
        ));
    await tester.pump();
    // 手机 390 宽：3 列 × 3 行 = 9 个一页 → 45 条 = 5 页。
    expect(find.text('第 1 / 5 页'), findsOneWidget);
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.text(BoundedComicPreview.nextPageLabel));
      await tester.pumpAndSettle();
    }
    expect(find.text('第 5 / 5 页'), findsOneWidget);
    expect(_tile(37), findsOneWidget);

    // 变宽到 1200：ceil(1200 / 130) = 10 列 → 30 个一页，45 条只剩 2 页。
    tester.view.physicalSize = const Size(1200, 900);
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 2 页'), findsOneWidget,
        reason: '原来的第 5 页越界，应夹到新的最后一页（第 2 页）');
    expect(_tile(31), findsOneWidget);
    expect(_tile(45), findsOneWidget);
    expect(_tile(30), findsNothing);
    expect(tester.takeException(), isNull);

    // 再变回手机宽度：页数恢复 5 页，当前第 2 页仍在范围内、不用动。
    tester.view.physicalSize = _phoneSize;
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 5 页'), findsOneWidget);
    expect(_tile(10), findsOneWidget);
    expect(_tile(19), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
