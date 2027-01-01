// 分享清单编辑/草稿页 · 冒烟测试（widget test；不启动 runner、不构建 APK）。
//
// 覆盖：入口接入（编辑 / 新建）、编辑载入、标题与空条目不发布、内容分级切换
// 与统计、R18 模式与「过滤后 0 条」警告、自定义标签（添加 / 删除 / 3 个上限 /
// 24 字）、公开开关与备注（默认关 / 展开 / 500 字上限）、添加 / 删除 / 排序、
// 保存草稿、返回确认（保存 / 放弃 / 取消）、发布确认的类型预告与额度、提交中
// 防重复、成功 / 失败重试、额度 -1 与更新共用额度、320 / 360 响应式与深色模式。
//
// 全部为本地 mock：不联网、不读写磁盘。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_entry.dart';
import 'models.dart';
import 'mock_data.dart';
import 'pages/share_list_editor_page.dart';
import 'tokens.dart';
import 'widgets/editor_item_card.dart';

// ───────────────────────────── 通用工具 ─────────────────────────────

Finder _key(String key) => find.byKey(ValueKey<String>(key));

Future<void> _setViewport(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 把编辑页当作根路由直接 pump（不涉及返回栈的场景）。
///
/// 用 UniqueKey 包一层：同一测试里多次 pump 不同页面时强制重建 State，避免
/// 上一轮的滚动位置 / 未保存状态被复用。
Future<void> _pumpEditor(
  WidgetTester tester,
  Widget page, {
  Size size = const Size(390, 844),
  Brightness brightness = Brightness.light,
}) async {
  await _setViewport(tester, size);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildSharePlazaTheme(brightness),
      home: KeyedSubtree(key: UniqueKey(), child: page),
    ),
  );
  await tester.pumpAndSettle();
}

/// 入口接线用的宿主：首页一个按钮 → push 真实编辑器路由。
/// 用于验证 [SharePlazaEditorEntry.editRoute] / [createRoute] 与返回栈。
class _EditorHost extends StatelessWidget {
  const _EditorHost({required this.list, required this.shelf});

  final ShareList? list;
  final ShareShelf shelf;

  @override
  Widget build(BuildContext context) {
    final bool create = list == null;
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Text('入口测试页'),
            const SizedBox(height: 12),
            FilledButton(
              key: const ValueKey<String>('open-editor'),
              onPressed: () {
                Navigator.of(context).push<void>(
                  create
                      ? SharePlazaEditorEntry.createRoute(shelf: shelf)
                      : SharePlazaEditorEntry.editRoute(
                          list: list!,
                          shelf: shelf,
                        ),
                );
              },
              child: Text(create ? '新建清单入口' : '编辑清单入口'),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _pumpHost(
  WidgetTester tester, {
  ShareList? list,
  ShareShelf shelf = ShareShelf.allAges,
  Size size = const Size(390, 844),
}) async {
  await _setViewport(tester, size);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildSharePlazaTheme(Brightness.light),
      home: _EditorHost(list: list, shelf: shelf),
    ),
  );
  await tester.pumpAndSettle();
}

/// 编辑页自己的滚动列表（ReorderableListView 的 Scrollable；.first 是外层列表，
/// 文本输入框内部的 Scrollable 在它之后）。
Finder _editorScrollable() => find
    .descendant(
      of: _key('editor-scroll'),
      matching: find.byType(Scrollable),
    )
    .first;

Future<void> _scrollEditorToTop(WidgetTester tester) async {
  final ScrollableState state =
      tester.state<ScrollableState>(_editorScrollable());
  if (state.position.pixels != 0) {
    state.position.jumpTo(0);
    await tester.pumpAndSettle();
  }
}

Future<void> _jumpEditorToEnd(WidgetTester tester) async {
  final ScrollableState state =
      tester.state<ScrollableState>(_editorScrollable());
  state.position.jumpTo(state.position.maxScrollExtent);
  await tester.pumpAndSettle();
}

/// 让懒构建的 item（或 footer 里的控件）进入树并滚进视口。
Future<void> _reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    // 目标可能在视口上方（已被回收）：先回到顶部，再向下把它找出来。
    await _scrollEditorToTop(tester);
    await tester.scrollUntilVisible(
      target,
      180,
      scrollable: _editorScrollable(),
    );
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

/// 把 `topUid` 这张卡对齐到视口顶部，让紧随其后的卡片都进入树（含展开一张的
/// 情况），这样 `find.byType(EditorItemCard)` 读到的顺序才完整、可靠。
///
/// 排序后最上面的卡可能换成别的 uid，所以由调用方给出期望的顶部 uid。
Future<void> _frameItems(WidgetTester tester, {String topUid = '0'}) async {
  await _scrollEditorToTop(tester);
  final Finder top = _key('editor-item-$topUid');
  await tester.scrollUntilVisible(
    top,
    180,
    scrollable: _editorScrollable(),
  );
  await tester.pumpAndSettle();
  await Scrollable.ensureVisible(
    tester.element(top),
    alignment: 0.0,
    duration: Duration.zero,
  );
  await tester.pumpAndSettle();
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final Finder finder = _key(key);
  await _reveal(tester, finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// 只 pump 一帧的点击：用于「点完立刻观察提交中 loading」的场景（不能让
/// pumpAndSettle 把 700ms 的模拟提交提前走完）。
Future<void> _tapAndPumpOnce(WidgetTester tester, String key) async {
  final Finder finder = _key(key);
  await _reveal(tester, finder);
  await tester.tap(finder);
  await tester.pump();
}

String _textOfKey(WidgetTester tester, String key) {
  final Finder finder = _key(key);
  expect(finder, findsOneWidget, reason: '应存在 $key');
  final Widget widget = tester.widget(finder);
  if (widget is Text) return widget.data ?? widget.textSpan!.toPlainText();
  if (widget is RichText) return widget.text.toPlainText();
  fail('$key 不是 Text（实际 ${widget.runtimeType}）');
}

String _fieldText(WidgetTester tester, String key) {
  final Finder finder = _key(key);
  expect(finder, findsOneWidget, reason: '应存在输入框 $key');
  final Widget widget = tester.widget(finder);
  if (widget is TextField) return widget.controller!.text;
  if (widget is EditableText) return widget.controller.text;
  fail('$key 不是输入框（实际 ${widget.runtimeType}）');
}

Future<void> _enterField(WidgetTester tester, String key, String text) async {
  await _reveal(tester, _key(key));
  await tester.enterText(_key(key), text);
  await tester.pump();
}

/// 当前树里（已构建的）条目卡顺序。
List<String> _cardTitles(WidgetTester tester) => tester
    .widgetList<EditorItemCard>(find.byType(EditorItemCard))
    .map((EditorItemCard card) => card.item.title)
    .toList(growable: false);

ShareList _emptyShareList() => ShareList(
      id: 'editor-smoke-empty',
      title: '空清单',
      description: '',
      author: const ShareAuthor(nickname: '纸灯', tint: AuthorTint.plum),
      updatedLabel: '刚刚',
      tags: const <String>[],
      items: const <ShareItem>[],
      type: ShareListType.allAges,
    );

ShareList _stressList(int count) {
  final List<ShareItem> base = <ShareItem>[
    for (final ShareItem item in SharePlazaMock.byId('rainy-rereads')!.items)
      if (item.safe) item,
  ];
  return ShareList(
    id: 'editor-stress-100',
    title: '100 条压力清单',
    description: '',
    author: SharePlazaMock.currentUser,
    updatedLabel: '刚刚',
    tags: const <String>['慢阅读'],
    items: <ShareItem>[
      for (int i = 0; i < count; i++)
        ShareItem(
          title: '压力作品 $i',
          author: base[i % base.length].author,
          source: base[i % base.length].source,
          tag: base[i % base.length].tag,
          safe: true,
          motif: base[i % base.length].motif,
          sourceName: base[i % base.length].sourceName,
          sourceId: base[i % base.length].sourceId,
          sizeLabel: base[i % base.length].sizeLabel,
          sourceTags: base[i % base.length].sourceTags,
          labels: const <String>['标签一', '标签二', '标签三'],
          note: '',
        ),
    ],
    type: ShareListType.allAges,
    permission: ShareListPermission.private,
  );
}

// ───────────────────────────── 测试 ─────────────────────────────

void main() {
  testWidgets('入口接入：editRoute / createRoute 打开真实编辑器；无修改直接返回', (
    WidgetTester tester,
  ) async {
    // ── 编辑入口：载入传入清单的可编辑副本 ───────────────────────────
    final ShareList mixed = SharePlazaMock.byId('late-night-pages')!;
    await _pumpHost(tester, list: mixed);
    await tester.tap(_key('open-editor'));
    await tester.pumpAndSettle();

    expect(find.text('编辑清单'), findsOneWidget);
    expect(_fieldText(tester, 'editor-title-field'), mixed.title);
    expect(_fieldText(tester, 'editor-description-field'), mixed.description);
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 3 条 · 仅 R18 档 3 条');
    expect(find.textContaining('保存在本机，发布前不会上传'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-status-line'), '草稿已载入 · 尚未改动');
    expect(tester.takeException(), isNull);

    // 没有修改：点返回直接回宿主页，不弹确认、不静默保存任何东西。
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('入口测试页'), findsOneWidget);
    expect(_key('editor-leave-sheet'), findsNothing);

    // ── 新建入口：预置 3 条全年龄样目、标题为空、默认全年龄 ──────────
    await _pumpHost(tester);
    await tester.tap(_key('open-editor'));
    await tester.pumpAndSettle();
    expect(find.text('新建清单'), findsOneWidget);
    expect(_fieldText(tester, 'editor-title-field'), isEmpty);
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 3 条 · 仅 R18 档 0 条');
    await _reveal(tester, _key('editor-item-0'));
    expect(_cardTitles(tester), <String>['猫与旧书店', '雨夜慢车', '纸上花园']);
    expect(tester.takeException(), isNull);

    // 新建草稿初始无改动：返回直接回宿主（不弹确认）。
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('入口测试页'), findsOneWidget);
    expect(_key('editor-leave-sheet'), findsNothing);

    // ── R18 档下新建：默认内容分级 R18 ────────────────────────────────
    await _pumpHost(tester, shelf: ShareShelf.r18);
    await tester.tap(_key('open-editor'));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'editor-stats-line'), '仅 R18 档可见 · 3 条');
    expect(find.textContaining('R18：整份清单只进 R18 档'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('入口测试页'), findsOneWidget);
  });

  testWidgets('编辑载入、分级切换与实时统计、R18 模式、过滤后 0 条警告', (
    WidgetTester tester,
  ) async {
    final ShareList mixed = SharePlazaMock.byId('late-night-pages')!;
    await _pumpEditor(
      tester,
      ShareListEditorPage.edit(list: mixed, shelf: ShareShelf.allAges),
    );

    // 初始：全年龄模式 + 混合清单 → 3 条安全 / 3 条仅 R18。
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 3 条 · 仅 R18 档 3 条');
    expect(
      _textOfKey(tester, 'editor-stats-note'),
      '全年龄档只展示全年龄条目，其余自动过滤。',
    );
    expect(
      find.text('全年龄：自动过滤仅 R18 条目；过滤后 0 条时，整份清单只会落在 R18 档。'),
      findsOneWidget,
    );

    // 切到 R18：整份只进 R18 档，统计实时更新（6 条）。
    await _tapKey(tester, 'editor-rating-r18');
    expect(_textOfKey(tester, 'editor-stats-line'), '仅 R18 档可见 · 6 条');
    expect(
      _textOfKey(tester, 'editor-stats-note'),
      '整份清单只进 R18 档，全年龄档不会出现。',
    );
    expect(find.textContaining('R18：整份清单只进 R18 档'), findsOneWidget);

    // 切回全年龄：恢复混合统计。
    await _tapKey(tester, 'editor-rating-all-ages');
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 3 条 · 仅 R18 档 3 条');

    // 仅 R18 清单：初始分级是 R18；切到全年龄后过滤为 0 条 → 明确警告只落 R18 档。
    final ShareList matureOnly = SharePlazaMock.byId('midnight-screening')!;
    await _pumpEditor(
      tester,
      ShareListEditorPage.edit(list: matureOnly, shelf: ShareShelf.r18),
    );
    expect(_textOfKey(tester, 'editor-stats-line'), '仅 R18 档可见 · 5 条');
    expect(find.textContaining('R18：整份清单只进 R18 档'), findsOneWidget);

    await _tapKey(tester, 'editor-rating-all-ages');
    expect(
      _textOfKey(tester, 'editor-stats-line'),
      '全年龄可见 0 条 · 仅 R18 档可见 5 条',
    );
    expect(
      _textOfKey(tester, 'editor-stats-note'),
      '全年龄档过滤后 0 条，整份清单只会落在 R18 档。',
    );
    expect(find.byKey(const ValueKey<String>('editor-stats')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('标题必填、空白标题不算填写；空条目不发布；两个校验就地提示', (
    WidgetTester tester,
  ) async {
    // ── 新建（3 条样目、标题为空）─────────────────────────────────────
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );

    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(find.text('给清单起个标题，再发布。'), findsOneWidget);
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(find.text('发布到广场'), findsNothing);
    expect(find.textContaining('还差一点'), findsOneWidget);

    // 只输空格：仍算空标题，仍不发布。
    await _enterField(tester, 'editor-title-field', '   ');
    expect(find.text('给清单起个标题，再发布。'), findsOneWidget);
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(find.text('给清单起个标题，再发布。'), findsOneWidget);

    // 填入真实标题：错误立刻消失；可以打开发布确认（标题按 trim 后展示）。
    await _enterField(tester, 'editor-title-field', '  我的第一份清单  ');
    expect(find.text('给清单起个标题，再发布。'), findsNothing);
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_key('publish-confirm-sheet'), findsOneWidget);
    expect(_textOfKey(tester, 'publish-list-title'), '我的第一份清单');
    await _tapKey(tester, 'publish-back-edit');
    expect(_key('publish-confirm-sheet'), findsNothing);

    // ── 空清单（有标题、0 条作品）→ 条目不发布 ─────────────────────────
    await _pumpEditor(
      tester,
      ShareListEditorPage.edit(
          list: _emptyShareList(), shelf: ShareShelf.allAges),
    );
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 0 条 · 还没有条目');
    await _reveal(tester, _key('editor-empty-items'));
    expect(_key('editor-empty-items'), findsOneWidget);

    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(find.text('至少添加 1 部作品，才能发布。'), findsOneWidget);
    expect(find.text('给清单起个标题，再发布。'), findsNothing);
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(find.text('发布到广场'), findsNothing);

    // 通过「添加作品」补 1 条 → 错误消失 → 可以打开发布确认。
    // 上一条校验 SnackBar 收起后再点：页尾按钮在浮层下面时会被盖住。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await _tapKey(tester, 'editor-add-items-button');
    expect(_key('editor-pick-page'), findsOneWidget);
    expect(_key('editor-pick-downloaded-list'), findsOneWidget);
    await _tapKey(tester, 'editor-pick-downloaded-item-猫与旧书店');
    await _tapKey(tester, 'editor-pick-confirm');
    expect(_key('editor-pick-page'), findsNothing);
    expect(find.text('至少添加 1 部作品，才能发布。'), findsNothing);
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 1 条 · 仅 R18 档 0 条');
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_key('publish-confirm-sheet'), findsOneWidget);
    expect(_textOfKey(tester, 'publish-type-title'), '全年龄');
    expect(_textOfKey(tester, 'publish-all-ages-visible'), '1 条');
    await _tapKey(tester, 'publish-back-edit');
    expect(tester.takeException(), isNull);
  });

  testWidgets('自定义标签：展开来源标签、+ 推荐 / 任意添加、3 个上限与 24 字限制', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _reveal(tester, _key('editor-item-expand-0'));
    await _tapKey(tester, 'editor-item-expand-0');

    // 展开态：来源标签 + 已有 3 个自定义标签；旧内联输入 / 满额提示都不在。
    expect(find.text('收起卡片'), findsOneWidget);
    expect(find.text('类别 · 短篇'), findsOneWidget);
    expect(find.text('来源 · 本地收藏'), findsOneWidget);
    expect(find.text('#旧书摊'), findsOneWidget);
    expect(find.text('#重读'), findsOneWidget);
    expect(find.text('#周末慢慢看'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-label-count-0'), '3 / 3');
    expect(_key('editor-label-input-0'), findsNothing);
    expect(_key('editor-label-full-0'), findsNothing);
    expect(find.textContaining('已添加 3 个自定义标签'), findsNothing);
    // 三个标签按内容宽度收紧、同一行左对齐排开。
    final Rect firstPill = tester.getRect(_key('editor-label-remove-0-旧书摊'));
    final Rect secondPill = tester.getRect(_key('editor-label-remove-0-重读'));
    final Rect thirdPill = tester.getRect(
      _key('editor-label-remove-0-周末慢慢看'),
    );
    expect(firstPill.width, lessThan(150));
    expect((secondPill.top - firstPill.top).abs(), lessThan(1));
    expect((thirdPill.top - firstPill.top).abs(), lessThan(1));
    expect(secondPill.left, greaterThanOrEqualTo(firstPill.right));
    expect(thirdPill.left, greaterThanOrEqualTo(secondPill.right));

    // 满 3 个时点 +：不打开 sheet，给可移除的轻提示。
    await _tapKey(tester, 'editor-label-add-0');
    expect(_key('editor-label-sheet'), findsNothing);
    expect(find.text('自定义标签已满 3 个，先移除一个吧'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2400));
    await tester.pumpAndSettle();

    // 移除一个 → 2 / 3；点 + 打开带推荐的 sheet（空输入有默认词表推荐）。
    await _tapKey(tester, 'editor-label-remove-0-周末慢慢看');
    expect(find.text('#周末慢慢看'), findsNothing);
    expect(_textOfKey(tester, 'editor-label-count-0'), '2 / 3');
    await _tapKey(tester, 'editor-label-add-0');
    expect(_key('editor-label-sheet'), findsOneWidget);
    expect(find.text('添加自定义标签'), findsOneWidget);
    expect(_key('editor-label-sheet-suggestion-慢阅读'), findsOneWidget);

    // 输入时给标签库推荐；点推荐「添加」→ 回卡片 3 / 3。
    await _enterField(tester, 'editor-label-sheet-field', '女仆');
    expect(_key('editor-label-sheet-suggestion-女仆'), findsOneWidget);
    expect(_key('editor-label-sheet-suggestion-慢阅读'), findsNothing);
    await _tapKey(tester, 'editor-label-sheet-suggestion-女仆');
    expect(_key('editor-label-sheet'), findsNothing);
    expect(find.text('#女仆'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-label-count-0'), '3 / 3');
    expect(_key('editor-label-full-0'), findsNothing);

    // 移除「重读」→ + → 空输入直接提交：报错「标签不能为空」。
    await _tapKey(tester, 'editor-label-remove-0-重读');
    await _tapKey(tester, 'editor-label-add-0');
    expect(_key('editor-label-sheet'), findsOneWidget);
    await _tapKey(tester, 'editor-label-sheet-submit');
    expect(find.text('标签不能为空'), findsOneWidget);
    expect(_key('editor-label-sheet'), findsOneWidget);

    // 重复标签：输入已有「旧书摊」→ 推荐里不出现；直接添加报错。
    await _enterField(tester, 'editor-label-sheet-field', '旧书摊');
    expect(_key('editor-label-sheet-suggestion-旧书摊'), findsNothing);
    await _tapKey(tester, 'editor-label-sheet-submit');
    expect(find.text('这个标签已经加过了'), findsOneWidget);
    expect(_key('editor-label-sheet'), findsOneWidget);

    // 25 字超限：明确报错，不静默截断。
    const String overLong = '一二三四五六七八九十一二三四五六七八九十一二三四五';
    expect(overLong.runes.length, 25);
    await _enterField(tester, 'editor-label-sheet-field', overLong);
    await _tapKey(tester, 'editor-label-sheet-submit');
    expect(find.text('每个标签最多 24 个字'), findsOneWidget);
    expect(_key('editor-label-sheet'), findsOneWidget);

    // 推荐之外的任意自定义 tag 也能加：输入后点「添加」。
    await _enterField(tester, 'editor-label-sheet-field', '  我的私藏  ');
    expect(_key('editor-label-sheet-suggestion-我的私藏'), findsNothing);
    await _tapKey(tester, 'editor-label-sheet-submit');
    expect(_key('editor-label-sheet'), findsNothing);
    expect(find.text('#我的私藏'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-label-count-0'), '3 / 3');

    // 再腾一个位置：恰好 24 字可以添加。
    await _tapKey(tester, 'editor-label-remove-0-女仆');
    await _tapKey(tester, 'editor-label-add-0');
    const String exact24 = '一二三四五六七八九十一二三四五六七八九十一二三四';
    expect(exact24.runes.length, 24);
    await _enterField(tester, 'editor-label-sheet-field', exact24);
    await _tapKey(tester, 'editor-label-sheet-submit');
    expect(_key('editor-label-sheet'), findsNothing);
    expect(find.text('#$exact24'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-label-count-0'), '3 / 3');
    expect(tester.takeException(), isNull);

    // 收起卡片（只断言这张卡；其它卡也可能显示「展开卡片」）。
    await _tapKey(tester, 'editor-item-expand-0');
    expect(
      find.descendant(
        of: _key('editor-item-0'),
        matching: find.text('展开卡片'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _key('editor-item-0'),
        matching: find.text('收起卡片'),
      ),
      findsNothing,
    );
    expect(_key('editor-label-input-0'), findsNothing);
    expect(_key('editor-label-full-0'), findsNothing);
    expect(_key('editor-label-sheet'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('卡片摘要任意位置点按可展开 / 收起（不只「展开卡片」按钮）', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _frameItems(tester);
    // 点标题（摘要区）展开。
    await tester.tap(find.text('猫与旧书店'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _key('editor-item-0'),
        matching: find.text('收起卡片'),
      ),
      findsOneWidget,
    );
    expect(_key('editor-label-remove-0-旧书摊'), findsOneWidget);
    // 再点标题收起。
    await tester.tap(find.text('猫与旧书店'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _key('editor-item-0'),
        matching: find.text('展开卡片'),
      ),
      findsOneWidget,
    );
    expect(_key('editor-label-remove-0-旧书摊'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开卡「查看详情」：打开条目 sheet，展示当前标题与编辑中的标签', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _frameItems(tester);
    await _tapKey(tester, 'editor-item-expand-0');
    // 改一个标签，确认详情 sheet 读的是当前编辑值。
    await _tapKey(tester, 'editor-label-remove-0-周末慢慢看');
    await _tapKey(tester, 'editor-label-add-0');
    await _enterField(tester, 'editor-label-sheet-field', '我的私藏');
    await _tapKey(tester, 'editor-label-sheet-submit');
    expect(_key('editor-label-sheet'), findsNothing);
    expect(find.text('#我的私藏'), findsOneWidget);

    await _tapKey(tester, 'editor-item-detail-0');
    final Finder sheet = _key('detail-item-sheet');
    expect(sheet, findsOneWidget);
    expect(
      find.descendant(of: sheet, matching: find.text('猫与旧书店')),
      findsOneWidget,
    );
    final Finder sheetScrollable =
        find.descendant(of: sheet, matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(
      _key('detail-item-sheet-custom-labels'),
      160,
      scrollable: sheetScrollable,
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: sheet, matching: find.text('#我的私藏')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sheet, matching: find.text('#周末慢慢看')),
      findsNothing,
    );

    await tester.tap(_key('detail-item-sheet-view-detail'));
    await tester.pumpAndSettle();
    expect(_key('detail-item-sheet'), findsNothing);
    expect(find.text('预览占位：将打开来源作品详情页'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('公开与备注区块已移除；旧开关 / 备注输入不再存在', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _jumpEditorToEnd(tester);
    expect(_key('editor-public-switch'), findsNothing);
    expect(_key('editor-public-helper'), findsNothing);
    expect(_key('editor-notes-toggle'), findsNothing);
    expect(_key('editor-notes-field'), findsNothing);
    expect(find.text('公开与备注'), findsNothing);
    expect(find.textContaining('公开自定义标签与备注'), findsNothing);
    expect(_key('editor-add-items-button'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('添加作品页：默认已下载多选、来源角标、清单抽屉与加入清单', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _tapKey(tester, 'editor-add-items-button');
    expect(_key('editor-pick-page'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-pick-title'), '添加作品');
    // 默认就是已下载页：只保留选择页自己的标题 / 返回，不出现原页的标题与下载图标。
    expect(_key('editor-pick-downloaded-list'), findsOneWidget);
    expect(_key('editor-pick-downloaded-item-猫与旧书店'), findsOneWidget);
    expect(_key('editor-pick-downloaded-item-雨夜慢车'), findsOneWidget);
    expect(_key('editor-pick-downloaded-item-晚班车第七节车厢'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-pick-selection'), '点选想加入的作品');
    expect(
      tester.widget<FilledButton>(_key('editor-pick-confirm')).enabled,
      isFalse,
    );
    // 预置 3 条里的下载条目已加入，不可再选。
    expect(
      find.descendant(
        of: _key('editor-pick-downloaded-item-猫与旧书店'),
        matching: find.text('已加入'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _key('editor-pick-downloaded-item-雨夜慢车'),
        matching: find.text('已加入'),
      ),
      findsOneWidget,
    );
    await tester.tap(
      _key('editor-pick-downloaded-item-猫与旧书店'),
      warnIfMissed: false,
    );
    await tester.pump();
    expect(_textOfKey(tester, 'editor-pick-selection'), '点选想加入的作品');

    // 选仅 R18 的晚班车；收起时组件角标显示已选总数。
    await _tapKey(tester, 'editor-pick-downloaded-item-晚班车第七节车厢');
    expect(_textOfKey(tester, 'editor-pick-selection'), '已选 1 部');
    expect(
      find.descendant(
        of: _key('editor-pick-count-fab'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );

    // 展开来源组件：已下载 1 / 收藏 0（不显示 0 角标）/ 清单 1。
    await _tapKey(tester, 'editor-pick-selector-fab');
    expect(_key('editor-pick-selector-downloaded'), findsOneWidget);
    expect(_key('editor-pick-selector-favorites'), findsOneWidget);
    expect(_key('editor-pick-selector-list'), findsOneWidget);
    expect(
      find.descendant(
        of: _key('editor-pick-count-downloaded'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    expect(
      _key('editor-pick-count-favorites'),
      findsNothing,
    );
    expect(_key('editor-pick-count-list'), findsNothing);
    // 角标在胶囊右上角外侧（与 FAB 角标一致），不再挤在文字后面。
    final Rect optionRect = tester.getRect(
      _key('editor-pick-selector-downloaded'),
    );
    final Rect badgeRect = tester.getRect(
      _key('editor-pick-count-downloaded'),
    );
    expect(badgeRect.top, lessThan(optionRect.top));
    expect(badgeRect.right, greaterThan(optionRect.right));

    // 「清单」只显示选择到的条目；移除后抽屉与角标同步归零。
    await _tapKey(tester, 'editor-pick-selector-list');
    final Finder sheet = _key('editor-pick-selected-sheet');
    expect(sheet, findsOneWidget);
    expect(
      find.descendant(
        of: sheet,
        matching: find.text('晚班车第七节车厢'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sheet, matching: find.text('猫与旧书店')),
      findsNothing,
    );
    expect(_textOfKey(tester, 'editor-pick-selected-count'), '已选 1 部');
    await _tapKey(tester, 'editor-pick-selected-remove-晚班车第七节车厢');
    expect(_textOfKey(tester, 'editor-pick-selected-count'), '已选 0 部');
    expect(
      find.descendant(
        of: sheet,
        matching: find.text('晚班车第七节车厢'),
      ),
      findsNothing,
    );
    await _tapKey(tester, 'editor-pick-selected-done');
    expect(_key('editor-pick-selected-sheet'), findsNothing);
    expect(_textOfKey(tester, 'editor-pick-selection'), '点选想加入的作品');

    // 再选一次并确认：原样回到编辑器，统计与条目更新。
    await _tapKey(tester, 'editor-pick-downloaded-item-晚班车第七节车厢');
    await _tapKey(tester, 'editor-pick-confirm');
    expect(_key('editor-pick-page'), findsNothing);
    await _scrollEditorToTop(tester);
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 3 条 · 仅 R18 档 1 条');
    expect(find.text('已添加 1 部作品到清单'), findsOneWidget);
    await _reveal(tester, _key('editor-item-3'));
    expect(find.text('晚班车第七节车厢'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除刚加入的条目并撤销', (WidgetTester tester) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _tapKey(tester, 'editor-add-items-button');
    await _tapKey(tester, 'editor-pick-downloaded-item-晚班车第七节车厢');
    await _tapKey(tester, 'editor-pick-confirm');
    await _scrollEditorToTop(tester);
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 3 条 · 仅 R18 档 1 条');
    await _reveal(tester, _key('editor-item-delete-3'));
    await tester.tap(_key('editor-item-delete-3'));
    await tester.pumpAndSettle();
    expect(find.text('已移除「晚班车第七节车厢」'), findsOneWidget);
    await _scrollEditorToTop(tester);
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 3 条 · 仅 R18 档 0 条');
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    await _scrollEditorToTop(tester);
    expect(_textOfKey(tester, 'editor-stats-line'), '全年龄可见 3 条 · 仅 R18 档 1 条');
    await _reveal(tester, _key('editor-item-3'));
    expect(find.text('晚班车第七节车厢'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('100 条作品：列表懒构建；展开首条只重建可见卡，仍能滚到第 100 条', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      ShareListEditorPage.edit(
        list: _stressList(100),
        shelf: ShareShelf.allAges,
      ),
    );
    await _frameItems(tester);
    final int beforeExpand = find.byType(EditorItemCard).evaluate().length;
    expect(beforeExpand, lessThan(20), reason: '100 条时只构建可见的几张卡');
    expect(_key('editor-item-99'), findsNothing);

    await _tapKey(tester, 'editor-item-expand-0');
    expect(find.text('收起卡片'), findsOneWidget);
    final int afterExpand = find.byType(EditorItemCard).evaluate().length;
    expect(
      afterExpand,
      lessThan(20),
      reason: '展开一条只重建可见卡，不会建满 100 张',
    );
    expect(_key('editor-item-99'), findsNothing);
    expect(tester.takeException(), isNull);

    // 滚到末尾：第 100 条仍可正常构建。
    await tester.scrollUntilVisible(
      _key('editor-item-99'),
      300,
      scrollable: _editorScrollable(),
    );
    await tester.pumpAndSettle();
    expect(_key('editor-item-99'), findsOneWidget);
    expect(find.byType(EditorItemCard).evaluate().length, lessThan(20));
    expect(tester.takeException(), isNull);

    // 卡片被滚出缓存、再滚回来：展开状态仍按 uid 保留，不闪回收起。
    await _frameItems(tester);
    expect(_key('editor-item-0'), findsOneWidget);
    expect(
      find.descendant(
        of: _key('editor-item-0'),
        matching: find.text('收起卡片'),
      ),
      findsOneWidget,
    );
    expect(_key('editor-label-remove-0-标签一'), findsOneWidget);
    expect(find.byType(EditorItemCard).evaluate().length, lessThan(20));
    expect(tester.takeException(), isNull);
  });

  testWidgets('添加作品跟清单是谁的无关：编辑他人 / 自己的清单都打开同一个选择页', (
    WidgetTester tester,
  ) async {
    for (final (String id, bool isOwner) in <(String, bool)>[
      ('rainy-rereads', false),
      ('goodbye-letters', true),
    ]) {
      await _pumpEditor(
        tester,
        ShareListEditorPage.edit(
          list: SharePlazaMock.byId(id)!,
          shelf: ShareShelf.allAges,
          isOwner: isOwner,
        ),
      );
      await _reveal(tester, _key('editor-add-items-button'));
      await _tapKey(tester, 'editor-add-items-button');
      expect(_key('editor-pick-page'), findsOneWidget);
      expect(_key('editor-pick-downloaded-list'), findsOneWidget);
      await _tapKey(tester, 'editor-pick-selector-fab');
      expect(_key('editor-pick-selector-downloaded'), findsOneWidget);
      expect(_key('editor-pick-selector-favorites'), findsOneWidget);
      expect(_key('editor-pick-selector-list'), findsOneWidget);
      await _tapKey(tester, 'editor-pick-selector-favorites');
      expect(_key('editor-pick-fav-toolbar'), findsOneWidget);
      expect(_key('editor-pick-folder-default-短篇'), findsOneWidget);
      await _tapKey(tester, 'editor-pick-back');
      expect(_key('editor-pick-page'), findsNothing);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('保存草稿与返回确认：保存 / 放弃 / 取消；系统返回同样拦截', (
    WidgetTester tester,
  ) async {
    final ShareList list = SharePlazaMock.byId('rainy-rereads')!;
    await _pumpHost(tester, list: list);
    await tester.tap(_key('open-editor'));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'editor-status-line'), '草稿已载入 · 尚未改动');

    // 改标题 → 未保存状态。
    await tester.enterText(_key('editor-title-field'), '改过的清单标题');
    await tester.pump();
    expect(_textOfKey(tester, 'editor-status-line'), '有未保存的修改 · 保存后只留在本机');

    // 返回 → 确认弹层。取消 → 留在编辑器，改动保留。
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(_key('editor-leave-sheet'), findsOneWidget);
    expect(find.text('保存这次修改吗？'), findsOneWidget);
    await _tapKey(tester, 'editor-leave-cancel');
    expect(_key('editor-leave-sheet'), findsNothing);
    expect(_fieldText(tester, 'editor-title-field'), '改过的清单标题');
    expect(_textOfKey(tester, 'editor-status-line'), '有未保存的修改 · 保存后只留在本机');

    // 再返回 → 放弃修改 → 直接回宿主（不写入）。
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    await _tapKey(tester, 'editor-leave-discard');
    expect(find.text('入口测试页'), findsOneWidget);
    // 重新进入：没有静默保存，仍是原清单标题。
    await tester.tap(_key('open-editor'));
    await tester.pumpAndSettle();
    expect(_fieldText(tester, 'editor-title-field'), list.title);

    // 改标题 → 顶部「保存草稿」→ 显示已保存时间 / 不占发布额度。
    await tester.enterText(_key('editor-title-field'), '本地草稿标题');
    await tester.pump();
    await _tapKey(tester, 'editor-save-top');
    final String savedStatus = _textOfKey(tester, 'editor-status-line');
    expect(savedStatus, startsWith('草稿已保存到本机 · '));
    expect(savedStatus, contains('不占发布额度'));
    expect(find.text('草稿已保存到本机 · 不占发布额度'), findsOneWidget);
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(_key('editor-published-banner'), findsNothing);

    // 已保存后再点保存：不重复写，不弹确认。
    await _tapKey(tester, 'editor-save-top');
    expect(_textOfKey(tester, 'editor-status-line'), savedStatus);

    // 已保存 → 返回不弹确认（没有未保存修改），直接回宿主。
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('入口测试页'), findsOneWidget);
    expect(_key('editor-leave-sheet'), findsNothing);

    // 重新进入 → 改标题 → 系统返回 → 同样走确认 → 「保存草稿」→ 回宿主。
    await tester.tap(_key('open-editor'));
    await tester.pumpAndSettle();
    await tester.enterText(_key('editor-title-field'), '准备保存后离开');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_key('editor-leave-sheet'), findsOneWidget);
    await _tapKey(tester, 'editor-leave-save');
    await tester.pumpAndSettle();
    expect(find.text('入口测试页'), findsOneWidget);

    // 底部「保存草稿」与顶部动作等效：新草稿空标题也能保存（草稿不校验发布条件）。
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _tapKey(tester, 'editor-save-bottom');
    final String bottomSaved = _textOfKey(tester, 'editor-status-line');
    expect(bottomSaved, startsWith('草稿已保存到本机 · '));
    expect(find.text('给清单起个标题，再发布。'), findsNothing);
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('发布确认：标题 / 类型预告 / 两档可见数 / 发布时间 / 额度；返回修改不扣额度', (
    WidgetTester tester,
  ) async {
    final ShareList mixed = SharePlazaMock.byId('late-night-pages')!;
    await _pumpEditor(
      tester,
      ShareListEditorPage.edit(list: mixed, shelf: ShareShelf.allAges),
    );

    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();

    expect(_key('publish-confirm-sheet'), findsOneWidget);
    expect(_textOfKey(tester, 'publish-sheet-title'), '确认发布');
    expect(_textOfKey(tester, 'publish-list-title'), mixed.title);
    expect(_textOfKey(tester, 'publish-type-title'), '部分可见');
    expect(
      _textOfKey(tester, 'publish-type-description'),
      contains('全年龄档只展示全年龄条目'),
    );
    expect(_textOfKey(tester, 'publish-all-ages-visible'), '3 条');
    expect(_textOfKey(tester, 'publish-r18-visible'), '6 条');
    expect(find.text('发布时间'), findsOneWidget);
    expect(_textOfKey(tester, 'publish-time'), '立即发布');
    expect(find.text('全年龄档：仅展示全年龄条目（自动筛选）'), findsOneWidget);
    expect(find.text('R18 档：仅开启 R18 开关后可见'), findsOneWidget);
    expect(find.textContaining('仅 R18 条目不会出现在全年龄档'), findsOneWidget);
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 10 / 10 次');
    expect(find.text('发布与更新共用，本地草稿不占额度。'), findsOneWidget);
    expect(find.text('发布到广场'), findsOneWidget);
    expect(find.text('返回修改'), findsOneWidget);
    expect(_key('publish-simulate-failure'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 返回修改：不扣额度、不发布、无已发布状态。
    await _tapKey(tester, 'publish-back-edit');
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(_textOfKey(tester, 'editor-status-line'), '草稿已载入 · 尚未改动');
    expect(_key('editor-published-banner'), findsNothing);

    // 切 R18 模式：类型预告变「仅 R18 档可见」，全年龄档 0 条。
    await _tapKey(tester, 'editor-rating-r18');
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-type-title'), '仅 R18 档可见');
    expect(_textOfKey(tester, 'publish-all-ages-visible'), '0 条');
    expect(_textOfKey(tester, 'publish-r18-visible'), '6 条');
    expect(find.text('全年龄档：不会展示这份清单'), findsOneWidget);
    await _tapKey(tester, 'publish-back-edit');

    // 新建（全年龄）：类型预告为「全年龄」，两档可见数 3 / 3。
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _enterField(tester, 'editor-title-field', '全年龄新清单');
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-type-title'), '全年龄');
    expect(_textOfKey(tester, 'publish-all-ages-visible'), '3 条');
    expect(_textOfKey(tester, 'publish-r18-visible'), '3 条');
    expect(find.text('全年龄档：所有访客可见'), findsOneWidget);
    expect(find.text('R18 档：仅开启 R18 开关后可见'), findsOneWidget);
    await _tapKey(tester, 'publish-back-edit');
    expect(tester.takeException(), isNull);
  });

  testWidgets('发布：提交中 loading / 防重复；成功额度 -1、状态已发布；再次编辑走更新并共用额度', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _enterField(tester, 'editor-title-field', '我的第一份清单');

    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 10 / 10 次');
    expect(_textOfKey(tester, 'publish-type-title'), '全年龄');

    // 同一帧内连点两次「发布到广场」：第二次必须被忽略。
    await tester.tap(_key('publish-submit'));
    await tester.tap(_key('publish-submit'), warnIfMissed: false);
    await tester.pump();
    expect(find.text('正在发布…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    // 提交中：返回修改不可用，也没有模拟失败入口。
    await tester.tap(_key('publish-back-edit'), warnIfMissed: false);
    await tester.pump();
    expect(_key('publish-confirm-sheet'), findsOneWidget);
    expect(_key('publish-simulate-failure'), findsNothing);

    // 700ms 后成功：显示已发布反馈与剩余 9 / 10；不能再次提交。
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-success-title'), '已发布到广场');
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 9 / 10 次');
    expect(_key('publish-submit'), findsNothing);
    // 成功 sheet 与页面底部主按钮都叫「完成并返回」，这里只断言 sheet 内的一枚。
    expect(
      find.descendant(
        of: _key('publish-confirm-sheet'),
        matching: find.text('完成并返回'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _key('publish-confirm-sheet'),
        matching: find.text('继续编辑'),
      ),
      findsOneWidget,
    );

    // 留在编辑器：页面状态变为已发布，额度 9 / 10，主按钮变「完成并返回」。
    await _tapKey(tester, 'publish-success-stay');
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(_key('editor-published-banner'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-published-title'), '已发布到广场');
    expect(_textOfKey(tester, 'editor-status-line'), '已发布到广场 · 今日剩余 9 / 10 次');
    expect(find.text('完成并返回'), findsOneWidget);
    expect(find.text('发布到广场'), findsNothing);

    // 编辑后再发布 → 走「更新」；额度在 9 的基础上再 -1（发布与更新共用）。
    await _scrollEditorToTop(tester);
    await tester.enterText(_key('editor-title-field'), '我的第一份清单（改）');
    await tester.pump();
    expect(_textOfKey(tester, 'editor-status-line'), '有未保存的修改 · 保存后只留在本机');
    expect(find.text('预览并更新'), findsOneWidget);
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-sheet-title'), '确认更新');
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 9 / 10 次');
    expect(find.text('更新到广场'), findsOneWidget);
    expect(find.text('发布到广场'), findsNothing);
    await _tapKey(tester, 'publish-submit');
    expect(_textOfKey(tester, 'publish-success-title'), '已更新到广场');
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 8 / 10 次');
    await _tapKey(tester, 'publish-success-stay');
    expect(_textOfKey(tester, 'editor-status-line'), '已发布到广场 · 今日剩余 8 / 10 次');
    expect(_textOfKey(tester, 'editor-published-title'), '已更新到广场');
    expect(tester.takeException(), isNull);
  });

  testWidgets('模拟失败：提交中 → 失败提示、额度不扣、草稿保留；返回修改 / 重试发布成功', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _enterField(tester, 'editor-title-field', '会先失败一次的清单');

    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    await _tapAndPumpOnce(tester, 'publish-simulate-failure');
    expect(find.text('正在发布…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-failure-title'), '发布没有完成');
    expect(find.textContaining('草稿还在本机，发布额度也没有被扣除'), findsOneWidget);
    expect(_key('publish-retry'), findsOneWidget);
    expect(_key('publish-back-edit'), findsOneWidget);

    // 返回修改：不扣额度、状态仍未发布、内容还在。
    await _tapKey(tester, 'publish-back-edit');
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(find.textContaining('发布没有完成，草稿仍保留在本机'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-status-line'), '有未保存的修改 · 保存后只留在本机');
    expect(_fieldText(tester, 'editor-title-field'), '会先失败一次的清单');
    expect(_key('editor-published-banner'), findsNothing);

    // 重新打开：额度仍是 10 / 10；模拟失败后直接「重试发布」成功，只扣 1 次。
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 10 / 10 次');
    await _tapAndPumpOnce(tester, 'publish-simulate-failure');
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-failure-title'), '发布没有完成');
    expect(find.textContaining('发布额度也没有被扣除'), findsOneWidget);
    await _tapAndPumpOnce(tester, 'publish-retry');
    expect(find.text('正在发布…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-success-title'), '已发布到广场');
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 9 / 10 次');
    await _tapKey(tester, 'publish-success-stay');
    expect(_textOfKey(tester, 'editor-status-line'), '已发布到广场 · 今日剩余 9 / 10 次');
    expect(tester.takeException(), isNull);
  });

  testWidgets('额度用尽后不再发起发布；成功页「完成并返回」回到来源页', (
    WidgetTester tester,
  ) async {
    // 预置额度 1：一次发布后额度用尽。
    await _pumpHost(tester, shelf: ShareShelf.allAges);
    await tester.tap(_key('open-editor'));
    await tester.pumpAndSettle();
    // 通过编辑入口的页面无法直接改初始额度；直接用页面路由验证更简单。
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();

    await _setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildSharePlazaTheme(Brightness.light),
        home: ShareListEditorPage.edit(
          key: UniqueKey(),
          list: SharePlazaMock.byId('rainy-rereads')!,
          shelf: ShareShelf.allAges,
          initialPublishQuota: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 1 / 10 次');
    await _tapKey(tester, 'publish-submit');
    expect(_textOfKey(tester, 'publish-success-title'), '已发布到广场');
    expect(_textOfKey(tester, 'publish-quota-text'), '今日剩余 0 / 10 次');
    await _tapKey(tester, 'publish-success-stay');
    expect(_textOfKey(tester, 'editor-status-line'), '已发布到广场 · 今日剩余 0 / 10 次');

    // 再改标题 → 想更新，但额度已用尽：只提示，不开确认 sheet。
    await _scrollEditorToTop(tester);
    await tester.enterText(_key('editor-title-field'), '没有额度的更新');
    await tester.pump();
    expect(find.text('预览并更新'), findsOneWidget);
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_key('publish-confirm-sheet'), findsNothing);
    expect(find.textContaining('今日发布额度已用完'), findsOneWidget);
    expect(
      _fieldText(tester, 'editor-title-field'),
      '没有额度的更新',
      reason: '额度用尽时编辑器内容与草稿应完整保留',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('320 / 360 不溢出：编辑、展开、24 字标签、500 字备注、选择与发布 sheet；深色不破版', (
    WidgetTester tester,
  ) async {
    for (final Size size in const <Size>[
      Size(390, 844),
      Size(360, 800),
      Size(320, 800),
    ]) {
      final ShareList mixed = SharePlazaMock.byId('late-night-pages')!;
      await _pumpEditor(
        tester,
        ShareListEditorPage.edit(list: mixed, shelf: ShareShelf.allAges),
        size: size,
      );

      expect(tester.takeException(), isNull, reason: '$size 首屏溢出');

      // 展开第一张、输入 24 字标签（最宽的标签形态）。
      await _reveal(tester, _key('editor-item-expand-0'));
      await _tapKey(tester, 'editor-item-expand-0');
      // mock 已自带 3 个标签（上限 3）；先移除一个腾出位置，才能测 24 字最宽标签。
      // late-night-pages 首条是《雨夜慢车》（雨声 / 慢节奏 / 适合雨天的短篇）。
      await _tapKey(tester, 'editor-label-remove-0-雨声');
      expect(_textOfKey(tester, 'editor-label-count-0'), '2 / 3');
      const String exact24 = '一二三四五六七八九十一二三四五六七八九十一二三四';
      await _tapKey(tester, 'editor-label-add-0');
      await _enterField(tester, 'editor-label-sheet-field', exact24);
      expect(tester.takeException(), isNull, reason: '$size 标签 sheet 溢出');
      await _tapKey(tester, 'editor-label-sheet-submit');
      expect(tester.takeException(), isNull, reason: '$size 展开 / 添加 24 字标签溢出');

      // 发布确认 sheet。
      await _scrollEditorToTop(tester);
      await tester.tap(_key('editor-primary-button'));
      await tester.pumpAndSettle();
      expect(_key('publish-confirm-sheet'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 发布确认 sheet 溢出');
      await _tapKey(tester, 'publish-back-edit');

      // 添加作品：独立选择页（默认已下载）→ 展开来源组件 → 收藏视图 → 搜索 →
      // 文件夹 → 清单抽屉 → 返回。
      await _tapKey(tester, 'editor-add-items-button');
      expect(_key('editor-pick-page'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 添加作品选择页溢出');
      await _tapKey(tester, 'editor-pick-selector-fab');
      expect(tester.takeException(), isNull, reason: '$size 来源组件展开溢出');
      await _tapKey(tester, 'editor-pick-selector-favorites');
      expect(_key('editor-pick-fav-toolbar'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 收藏视图溢出');
      await _tapKey(tester, 'editor-pick-fav-search-toggle');
      expect(tester.takeException(), isNull, reason: '$size 搜索收藏夹展开溢出');
      await _tapKey(tester, 'editor-pick-fav-search-toggle');
      await _tapKey(tester, 'editor-pick-folder-default-短篇');
      expect(tester.takeException(), isNull, reason: '$size 收藏夹内容溢出');
      await _tapKey(tester, 'editor-pick-folder-search-toggle');
      expect(tester.takeException(), isNull, reason: '$size 文件夹内搜索溢出');
      await _tapKey(tester, 'editor-pick-selector-fab');
      await _tapKey(tester, 'editor-pick-selector-list');
      expect(_key('editor-pick-selected-sheet'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 清单抽屉溢出');
      await _tapKey(tester, 'editor-pick-selected-done');
      await _tapKey(tester, 'editor-pick-back');
      expect(_key('editor-pick-page'), findsNothing);
      expect(tester.takeException(), isNull, reason: '$size 关闭后溢出');

      // 滚到底：页尾也要过一遍。
      await _jumpEditorToEnd(tester);
      expect(tester.takeException(), isNull, reason: '$size 页尾溢出');
    }

    // 深色模式：主题为 dark，首屏 + 展开 + 发布确认不破版。
    await _setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildSharePlazaTheme(Brightness.dark),
        home: ShareListEditorPage.edit(
          key: UniqueKey(),
          list: SharePlazaMock.byId('late-night-pages')!,
          shelf: ShareShelf.allAges,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final BuildContext context = tester.element(find.byType(Scaffold).first);
    expect(Theme.of(context).brightness, Brightness.dark);
    expect(tester.takeException(), isNull, reason: '深色首屏溢出');
    await _reveal(tester, _key('editor-item-expand-0'));
    await _tapKey(tester, 'editor-item-expand-0');
    expect(tester.takeException(), isNull, reason: '深色展开溢出');
    await _scrollEditorToTop(tester);
    await tester.tap(_key('editor-primary-button'));
    await tester.pumpAndSettle();
    expect(_key('publish-confirm-sheet'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '深色发布确认溢出');
    await _tapKey(tester, 'publish-back-edit');
    expect(tester.takeException(), isNull);
  });

  testWidgets('清单标签：固定词表多选、主题≤5 / 总数≤12、主题不满时描述补位并写回', (
    WidgetTester tester,
  ) async {
    final ShareList mixed = SharePlazaMock.byId('late-night-pages')!;
    await _pumpEditor(
      tester,
      ShareListEditorPage.edit(list: mixed, shelf: ShareShelf.allAges),
    );
    await _reveal(tester, _key('editor-list-tags-count'));
    // late-night-pages：深夜(描述) / 情绪浓度高(描述) / 慎入(主题) /
    // C109(主题) / 悬疑(主题) → 主题 3、总数 5。
    expect(_textOfKey(tester, 'editor-list-tags-count'), '主题 3/5 · 共 5/12');
    expect(_key('editor-list-tags-guide'), findsOneWidget);
    expect(_key('editor-list-tags-guide-xp'), findsOneWidget);
    expect(find.text('XP 方向'), findsOneWidget);
    expect(find.text('主题是什么'), findsOneWidget);
    expect(find.text('特点 / 气质'), findsOneWidget);

    await _tapKey(tester, 'editor-list-tags-pick');
    expect(_key('plaza-list-tag-sheet'), findsOneWidget);
    expect(_key('plaza-list-tag-kind-theme'), findsOneWidget);
    expect(_key('plaza-list-tag-search'), findsOneWidget);
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 3 / 5 · 共 5 / 12',
    );

    // 补满 2 个主题标签（3 → 5）。
    await tester.tap(_key('plaza-list-tag-option-纯爱'));
    await tester.pumpAndSettle();
    await tester.tap(_key('plaza-list-tag-option-后宫'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 5 / 5 · 共 7 / 12',
    );

    // 第 6 个主题标签被拒绝，并提示上限。
    await tester.tap(_key('plaza-list-tag-option-人外'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 5 / 5 · 共 7 / 12',
    );
    expect(_key('plaza-list-tag-limit-hint'), findsOneWidget);
    expect(find.textContaining('主题标签最多选 5 个'), findsOneWidget);

    // 主题满 5 后，描述标签可继续补到总数 12（5 主题 + 7 描述）。
    for (final String tag in <String>['治愈', '慢阅读', '周末', '雨天', '安静']) {
      await tester.enterText(_key('plaza-list-tag-search'), tag);
      await tester.pumpAndSettle();
      final Finder option = _key('plaza-list-tag-option-$tag');
      expect(option, findsOneWidget, reason: '固定词表应有 $tag');
      if (tag == '治愈') {
        expect(
          _key('plaza-list-tag-kind-descriptive'),
          findsOneWidget,
          reason: '搜索描述标签时，描述分组头应出现',
        );
      }
      await tester.tap(option);
      await tester.pumpAndSettle();
    }
    await tester.enterText(_key('plaza-list-tag-search'), '');
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 5 / 5 · 共 12 / 12',
    );

    // 总数已满 12：再加描述标签也被拒绝。
    await tester.enterText(_key('plaza-list-tag-search'), '轻松');
    await tester.pumpAndSettle();
    await tester.tap(_key('plaza-list-tag-option-轻松'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 5 / 5 · 共 12 / 12',
    );
    expect(find.textContaining('最多选 12 个清单标签'), findsOneWidget);
    await tester.enterText(_key('plaza-list-tag-search'), '');
    await tester.pumpAndSettle();

    await tester.tap(_key('plaza-list-tag-done'));
    await tester.pumpAndSettle();
    expect(_key('plaza-list-tag-sheet'), findsNothing);
    await _reveal(tester, _key('editor-list-tags-count'));
    expect(_textOfKey(tester, 'editor-list-tags-count'), '主题 5/5 · 共 12/12');
    expect(_key('editor-list-tag-纯爱'), findsOneWidget);
    expect(_key('editor-list-tag-安静'), findsOneWidget);
    expect(_textOfKey(tester, 'editor-status-line'), '有未保存的修改 · 保存后只留在本机');

    // 主题不满 5 时，描述标签可以补到 12：移除 1 个主题，再加 1 个描述。
    await _tapKey(tester, 'editor-list-tags-pick');
    await tester.tap(_key('plaza-list-tag-option-纯爱'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 4 / 5 · 共 11 / 12',
    );
    await tester.enterText(_key('plaza-list-tag-search'), '轻松');
    await tester.pumpAndSettle();
    await tester.tap(_key('plaza-list-tag-option-轻松'));
    await tester.pumpAndSettle();
    await tester.enterText(_key('plaza-list-tag-search'), '');
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 4 / 5 · 共 12 / 12',
    );
    expect(_key('plaza-list-tag-limit-hint'), findsNothing);
    await tester.tap(_key('plaza-list-tag-done'));
    await tester.pumpAndSettle();
    await _reveal(tester, _key('editor-list-tags-count'));
    expect(_textOfKey(tester, 'editor-list-tags-count'), '主题 4/5 · 共 12/12');
    expect(_key('editor-list-tag-纯爱'), findsNothing);
    expect(_key('editor-list-tag-轻松'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '标签库搜索添加：自定义组在 XP 后；点添加聚焦搜索，建议加入分组并登记词表',
    (WidgetTester tester) async {
      final ShareList mixed = SharePlazaMock.byId('late-night-pages')!;
      await _pumpEditor(
        tester,
        ShareListEditorPage.edit(list: mixed, shelf: ShareShelf.allAges),
      );
      await _reveal(tester, _key('editor-list-tags-count'));
      await _tapKey(tester, 'editor-list-tags-pick');
      expect(_key('plaza-list-tag-sheet'), findsOneWidget);

      // 新的「我觉得吧 · 自定义」分组在 XP 向下面、题材上面。
      expect(find.text('我觉得吧 · 自定义'), findsOneWidget);
      final double xpY = tester.getTopLeft(find.text('XP 向')).dy;
      final double customY = tester.getTopLeft(find.text('我觉得吧 · 自定义')).dy;
      final double themeY = tester.getTopLeft(find.text('题材')).dy;
      expect(xpY, lessThan(customY));
      expect(customY, lessThan(themeY));
      expect(_key('plaza-list-tag-add-xp'), findsOneWidget);
      expect(_key('plaza-list-tag-add-custom'), findsOneWidget);
      expect(_key('plaza-list-tag-add-format'), findsOneWidget);

      final Finder tagListScroll = find
          .descendant(
            of: _key('plaza-list-tag-list'),
            matching: find.byType(Scrollable),
          )
          .first;

      // 点自定义组的「添加」→ 焦点进搜索框 + 出现目标提示条。
      await tester.tap(_key('plaza-list-tag-add-custom'));
      await tester.pumpAndSettle();
      final EditableText searchEditable = tester.widget(
        find.descendant(
          of: _key('plaza-list-tag-search'),
          matching: find.byType(EditableText),
        ),
      );
      expect(searchEditable.focusNode.hasFocus, isTrue, reason: '点添加应聚焦搜索框');
      expect(
        find.textContaining('正在从标签库添加到「我觉得吧 · 自定义」'),
        findsOneWidget,
      );
      expect(_key('plaza-list-tag-search-target'), findsOneWidget);

      // 搜「萝莉」→ 标签库建议（lolicon 萝莉 / tags · 标签）→ 点添加。
      await tester.enterText(_key('plaza-list-tag-search'), '萝莉');
      await tester.pumpAndSettle();
      expect(_key('plaza-list-tag-suggestions'), findsOneWidget);
      expect(find.text('lolicon'), findsOneWidget);
      expect(find.text('tags · 标签'), findsWidgets);
      expect(_key('plaza-list-tag-suggestion-add-萝莉'), findsOneWidget);
      await tester.tap(_key('plaza-list-tag-suggestion-add-萝莉'));
      await tester.pumpAndSettle();
      expect(
        _textOfKey(tester, 'plaza-list-tag-sheet-count'),
        '主题 4 / 5 · 共 6 / 12',
      );
      expect(
        find.textContaining('已添加「萝莉」到「我觉得吧 · 自定义」'),
        findsOneWidget,
      );
      expect(_key('plaza-list-tag-option-萝莉'), findsOneWidget);

      // 清空搜索，滚到「形式」的添加：搜索「条漫」→ 加入形式（主题 5/5）。
      await tester.enterText(_key('plaza-list-tag-search'), '');
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        _key('plaza-list-tag-add-format'),
        140,
        scrollable: tagListScroll,
      );
      await tester.pumpAndSettle();
      await tester.tap(_key('plaza-list-tag-add-format'));
      await tester.pumpAndSettle();
      expect(find.textContaining('正在从标签库添加到「形式」'), findsOneWidget);
      await tester.enterText(_key('plaza-list-tag-search'), '条漫');
      await tester.pumpAndSettle();
      await tester.tap(_key('plaza-list-tag-suggestion-add-条漫'));
      await tester.pumpAndSettle();
      expect(
        _textOfKey(tester, 'plaza-list-tag-sheet-count'),
        '主题 5 / 5 · 共 7 / 12',
      );
      expect(
        find.textContaining('已添加「条漫」到「形式」'),
        findsOneWidget,
      );
      expect(_key('plaza-list-tag-option-条漫'), findsOneWidget);

      // 再加一个描述标签：场景 / 其他 ← 夏日祭。
      await tester.enterText(_key('plaza-list-tag-search'), '');
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        _key('plaza-list-tag-add-scene'),
        140,
        scrollable: tagListScroll,
      );
      await tester.pumpAndSettle();
      await tester.tap(_key('plaza-list-tag-add-scene'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('plaza-list-tag-search'), '夏日祭');
      await tester.pumpAndSettle();
      await tester.tap(_key('plaza-list-tag-suggestion-add-夏日祭'));
      await tester.pumpAndSettle();
      expect(
        _textOfKey(tester, 'plaza-list-tag-sheet-count'),
        '主题 5 / 5 · 共 8 / 12',
      );
      expect(
        find.textContaining('已添加「夏日祭」到「场景 / 其他」'),
        findsOneWidget,
      );

      // 完成：回写编辑器，自定义主题计入主题数（3 + 萝莉 + 条漫 = 5）。
      await tester.enterText(_key('plaza-list-tag-search'), '');
      await tester.pumpAndSettle();
      await tester.tap(_key('plaza-list-tag-done'));
      await tester.pumpAndSettle();
      await _reveal(tester, _key('editor-list-tags-count'));
      expect(_textOfKey(tester, 'editor-list-tags-count'), '主题 5/5 · 共 8/12');
      expect(_key('editor-list-tag-萝莉'), findsOneWidget);
      expect(_key('editor-list-tag-条漫'), findsOneWidget);
      expect(_key('editor-list-tag-夏日祭'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 再次打开：新标签已登记进词表，成为对应分组的常规 chips（不再靠建议）。
      await _tapKey(tester, 'editor-list-tags-pick');
      expect(_key('plaza-list-tag-sheet'), findsOneWidget);
      for (final String tag in <String>['萝莉', '条漫', '夏日祭']) {
        await tester.enterText(_key('plaza-list-tag-search'), tag);
        await tester.pumpAndSettle();
        expect(_key('plaza-list-tag-option-$tag'), findsOneWidget, reason: tag);
      }
      await tester.tap(_key('plaza-list-tag-cancel'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('作者栏：自定义下方留空；点添加聚焦搜索，作者名加入并计入主题与总数', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _reveal(tester, _key('editor-list-tags-count'));
    await _tapKey(tester, 'editor-list-tags-pick');
    expect(_key('plaza-list-tag-sheet'), findsOneWidget);

    // 作者栏：留空、提示「心仪作者要推？」、位于自定义下面/题材上面。
    expect(find.text('作者'), findsOneWidget);
    expect(find.text('心仪作者要推？'), findsOneWidget);
    expect(_key('plaza-list-tag-add-author'), findsOneWidget);
    expect(find.textContaining('自定义 · 搜 tag 表添加'), findsNothing);
    final double customY = tester.getTopLeft(find.text('我觉得吧 · 自定义')).dy;
    final double authorY = tester.getTopLeft(find.text('作者')).dy;
    final double themeY = tester.getTopLeft(find.text('题材')).dy;
    expect(customY, lessThan(authorY));
    expect(authorY, lessThan(themeY));
    expect(_key('plaza-list-tag-suggestions'), findsNothing);

    // 点作者栏的「添加」→ 焦点进搜索框 → 输入作者名 → 出现添加作者建议。
    await tester.tap(_key('plaza-list-tag-add-author'));
    await tester.pumpAndSettle();
    final EditableText searchEditable = tester.widget(
      find.descendant(
        of: _key('plaza-list-tag-search'),
        matching: find.byType(EditableText),
      ),
    );
    expect(searchEditable.focusNode.hasFocus, isTrue);
    expect(find.textContaining('正在添加作者'), findsOneWidget);
    await tester.enterText(_key('plaza-list-tag-search'), '林见鹿');
    await tester.pumpAndSettle();
    expect(_key('plaza-list-tag-suggestions'), findsOneWidget);
    expect(find.text('添加作者'), findsOneWidget);
    expect(find.text('author · 作者'), findsOneWidget);
    expect(_key('plaza-list-tag-suggestion-add-林见鹿'), findsOneWidget);
    await tester.tap(_key('plaza-list-tag-suggestion-add-林见鹿'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 1 / 5 · 共 1 / 12',
    );
    expect(find.textContaining('已添加作者「林见鹿」'), findsOneWidget);
    expect(_key('plaza-list-tag-option-林见鹿'), findsOneWidget);

    // 完成 → 回写编辑器；作者计入主题与总数。
    await tester.tap(_key('plaza-list-tag-done'));
    await tester.pumpAndSettle();
    await _reveal(tester, _key('editor-list-tags-count'));
    expect(_textOfKey(tester, 'editor-list-tags-count'), '主题 1/5 · 共 1/12');
    expect(_key('editor-list-tag-林见鹿'), findsOneWidget);

    // 重开：作者标签已登记进词表，成为作者栏的常规 chip。
    await _tapKey(tester, 'editor-list-tags-pick');
    await tester.enterText(_key('plaza-list-tag-search'), '林见鹿');
    await tester.pumpAndSettle();
    expect(_key('plaza-list-tag-option-林见鹿'), findsOneWidget);
    expect(_key('plaza-list-tag-suggestions'), findsNothing);
    await tester.tap(_key('plaza-list-tag-cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Comiket 场次：点添加填 1–300 数字，生成 C 场次；越界提示；登记词表', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _reveal(tester, _key('editor-list-tags-count'));
    await _tapKey(tester, 'editor-list-tags-pick');
    expect(_key('plaza-list-tag-sheet'), findsOneWidget);
    final Finder tagListScroll = find
        .descendant(
          of: _key('plaza-list-tag-list'),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      _key('plaza-list-tag-add-event'),
      140,
      scrollable: tagListScroll,
    );
    await tester.pumpAndSettle();
    // C110 已作为固定场次 chip 出现在分组里。
    expect(_key('plaza-list-tag-option-C110'), findsOneWidget);
    await tester.tap(_key('plaza-list-tag-add-event'));
    await tester.pumpAndSettle();
    final EditableText searchEditable = tester.widget(
      find.descendant(
        of: _key('plaza-list-tag-search'),
        matching: find.byType(EditableText),
      ),
    );
    expect(searchEditable.focusNode.hasFocus, isTrue);
    expect(find.textContaining('正在添加 Comiket 场次'), findsOneWidget);

    // 非数字 / 0 / 301 都就地提示，且不出建议。
    for (final String bad in <String>['0', '301', 'abc']) {
      await tester.enterText(_key('plaza-list-tag-search'), bad);
      await tester.pumpAndSettle();
      expect(
        find.text('Comiket 场次请输入 1–300 的数字'),
        findsOneWidget,
        reason: bad,
      );
      expect(_key('plaza-list-tag-suggestions'), findsNothing, reason: bad);
    }

    // 300 合法，出现 C300 建议；改 111 → C111（110 已是固定 C110）。
    await tester.enterText(_key('plaza-list-tag-search'), '300');
    await tester.pumpAndSettle();
    expect(find.text('Comiket 场次请输入 1–300 的数字'), findsNothing);
    expect(_key('plaza-list-tag-suggestion-add-C300'), findsOneWidget);
    await tester.enterText(_key('plaza-list-tag-search'), '111');
    await tester.pumpAndSettle();
    expect(_key('plaza-list-tag-suggestions'), findsOneWidget);
    expect(find.text('添加场次'), findsOneWidget);
    expect(find.text('event · Comiket 场次'), findsOneWidget);
    await tester.tap(_key('plaza-list-tag-suggestion-add-C111'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'plaza-list-tag-sheet-count'),
      '主题 1 / 5 · 共 1 / 12',
    );
    expect(find.textContaining('已添加场次「C111」'), findsOneWidget);
    expect(_key('plaza-list-tag-option-C111'), findsOneWidget);

    // 完成回写；重开时 C111 已成为场次分组的常规 chip（不再出建议）。
    await tester.tap(_key('plaza-list-tag-done'));
    await tester.pumpAndSettle();
    await _reveal(tester, _key('editor-list-tags-count'));
    expect(_textOfKey(tester, 'editor-list-tags-count'), '主题 1/5 · 共 1/12');
    expect(_key('editor-list-tag-C111'), findsOneWidget);
    await _tapKey(tester, 'editor-list-tags-pick');
    await tester.enterText(_key('plaza-list-tag-search'), '111');
    await tester.pumpAndSettle();
    expect(_key('plaza-list-tag-option-C111'), findsOneWidget);
    expect(_key('plaza-list-tag-suggestions'), findsNothing);
    await tester.tap(_key('plaza-list-tag-cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('清单权限：内容分级下方三档（公共 / 半公共 / 仅自己），切换说明并计入未保存', (
    WidgetTester tester,
  ) async {
    await _pumpEditor(
      tester,
      const ShareListEditorPage.create(shelf: ShareShelf.allAges),
    );
    await _reveal(tester, _key('editor-permission-private'));
    expect(_key('editor-permission-section'), findsOneWidget);
    expect(find.text('清单权限'), findsOneWidget);
    expect(find.text('公共'), findsOneWidget);
    expect(find.text('半公共'), findsOneWidget);
    expect(find.text('仅自己'), findsOneWidget);
    expect(
      _textOfKey(tester, 'editor-permission-helper'),
      contains('仅自己 · 只有你可以编辑和添加；其他人只能查看这份清单。'),
    );
    expect(_textOfKey(tester, 'editor-status-line'), '新草稿 · 保存后只留在本机');

    // 公共：谁都可以编辑添加，直接生效。
    await tester.tap(_key('editor-permission-public'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'editor-permission-helper'),
      contains('公共 · 谁都可以编辑和添加作品；改动直接生效，不需要经过你确认。'),
    );
    expect(
      _textOfKey(tester, 'editor-status-line'),
      '有未保存的修改 · 保存后只留在本机',
    );

    // 半公共：谁都可以提交，需要你确认后生效。
    await tester.tap(_key('editor-permission-semi-public'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'editor-permission-helper'),
      contains('半公共 · 谁都可以提交编辑和添加；需要经过发布者确认后才会生效。'),
    );
    expect(
      _textOfKey(tester, 'editor-status-line'),
      '有未保存的修改 · 保存后只留在本机',
    );

    // 改回「仅自己」= 回到初始值，不再算未保存修改。
    await tester.tap(_key('editor-permission-private'));
    await tester.pumpAndSettle();
    expect(
      _textOfKey(tester, 'editor-permission-helper'),
      contains('仅自己 · 只有你可以编辑和添加；其他人只能查看这份清单。'),
    );
    expect(_textOfKey(tester, 'editor-status-line'), '新草稿 · 保存后只留在本机');
    expect(tester.takeException(), isNull);
  });
}
