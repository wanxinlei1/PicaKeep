// 广场清单详情 · 清单权限展示 smoke 测试。
//
// 覆盖：公共 / 半公共显示权限徽标 + 编辑按钮（进编辑器并带入对应权限初值）；
// 仅自己只显示锁与文字、无徽标无编辑按钮；320 宽权限行不溢出。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mock_data.dart';
import 'models.dart';
import 'pages/list_detail_page.dart';
import 'pages/share_list_editor_page.dart';
import 'tokens.dart';
import 'widgets/editor_rating_section.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

String _textOf(WidgetTester tester, String key) {
  final Finder finder = _k(key);
  expect(finder, findsOneWidget, reason: '应存在 $key');
  final Widget widget = tester.widget(finder);
  if (widget is Text) return widget.data ?? widget.textSpan!.toPlainText();
  fail('$key 不是 Text（实际 ${widget.runtimeType}）');
}

Future<void> _pumpDetail(
  WidgetTester tester,
  ShareList list, {
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildSharePlazaTheme(Brightness.light),
      home: ListDetailPage(list: list, shelf: ShareShelf.allAges),
    ),
  );
  await tester.pumpAndSettle();
  expect(find.text('清单详情'), findsOneWidget);
}

Future<void> _openEditorFromDetail(WidgetTester tester) async {
  expect(_k('detail-permission-edit-button'), findsOneWidget);
  await tester.ensureVisible(_k('detail-permission-edit-button'));
  await tester.pumpAndSettle();
  await tester.tap(_k('detail-permission-edit-button'));
  await tester.pumpAndSettle();
  expect(find.byType(ShareListEditorPage), findsOneWidget);
  expect(find.text('编辑清单'), findsOneWidget);
}

Future<void> _revealEditorPermission(WidgetTester tester) async {
  await tester.scrollUntilVisible(
    _k('editor-permission-helper'),
    160,
    scrollable: find
        .descendant(
          of: _k('editor-scroll'),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pumpAndSettle();
  expect(_k('editor-permission-section'), findsOneWidget);
}

Future<void> _revealEditorRating(WidgetTester tester) async {
  await tester.scrollUntilVisible(
    _k('editor-rating-helper'),
    160,
    scrollable: find
        .descendant(
          of: _k('editor-scroll'),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pumpAndSettle();
}

bool _ratingEnabled(WidgetTester tester) => tester
    .widget<EditorRatingSection>(find.byType(EditorRatingSection))
    .enabled;

void main() {
  test('广场样目覆盖三类权限：2 公共 / 2 半公共 / 其余仅自己', () {
    final List<ShareList> lists = SharePlazaMock.lists;
    expect(
      lists
          .where(
            (ShareList l) => l.permission == ShareListPermission.public,
          )
          .map((ShareList l) => l.id)
          .toSet(),
      <String>{'rainy-rereads', 'book-fair-eight'},
    );
    expect(
      lists
          .where(
            (ShareList l) => l.permission == ShareListPermission.semiPublic,
          )
          .map((ShareList l) => l.id)
          .toSet(),
      <String>{'late-night-pages', 'goodbye-letters'},
    );
    expect(
      lists.where(
        (ShareList l) => l.permission == ShareListPermission.private,
      ),
      isNotEmpty,
    );
    expect(lists.length, 10, reason: '权限用例复用现有 10 份清单，不改数量');
  });

  testWidgets('公共清单（他人）：权限徽标 + 编辑按钮；进编辑器不显示清单权限', (
    WidgetTester tester,
  ) async {
    final ShareList list = SharePlazaMock.byId('rainy-rereads')!;
    expect(list.permission, ShareListPermission.public);
    await _pumpDetail(tester, list);
    expect(_k('detail-permission-row'), findsOneWidget);
    expect(_k('detail-permission-badge'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('detail-permission-badge'),
        matching: find.text('公共'),
      ),
      findsOneWidget,
    );
    expect(_textOf(tester, 'detail-permission-hint'), '谁都可以编辑和添加');
    expect(_k('detail-permission-edit-button'), findsOneWidget);
    // 作者签名保留在 Hero 作者行下方（留给用户自己写）。
    expect(find.text('在旧书摊前走不动路。'), findsOneWidget);

    await _openEditorFromDetail(tester);
    await _revealEditorRating(tester);
    // 编辑他人清单：内容分级开关置灰不可点，R18 不被切换。
    expect(_ratingEnabled(tester), isFalse);
    final String helperBefore = _textOf(tester, 'editor-rating-helper');
    expect(helperBefore, contains('全年龄：'));
    await tester.tap(_k('editor-rating-r18'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(_textOf(tester, 'editor-rating-helper'), helperBefore);
    expect(
      find.byKey(
        const ValueKey<String>('editor-permission-section'),
        skipOffstage: false,
      ),
      findsNothing,
      reason: '编辑他人清单不显示清单权限',
    );
    expect(find.text('清单权限', skipOffstage: false), findsNothing);
    expect(
      _k('editor-permission-helper'),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('自己的半公共清单：徽标 + 编辑按钮，进编辑器仍显示半公共权限', (
    WidgetTester tester,
  ) async {
    final ShareList list = SharePlazaMock.byId('goodbye-letters')!;
    expect(list.permission, ShareListPermission.semiPublic);
    expect(list.author.githubId, SharePlazaMock.currentUser.githubId);
    await _pumpDetail(tester, list);
    expect(_k('detail-permission-badge'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('detail-permission-badge'),
        matching: find.text('半公共'),
      ),
      findsOneWidget,
    );
    expect(_textOf(tester, 'detail-permission-hint'), '需要经过发布者确认');
    expect(_k('detail-permission-edit-button'), findsOneWidget);

    await _openEditorFromDetail(tester);
    expect(_ratingEnabled(tester), isTrue, reason: '编辑自己的清单内容分级可改');
    await _revealEditorPermission(tester);
    expect(
      _textOf(tester, 'editor-permission-helper'),
      contains('半公共 · 谁都可以提交编辑和添加；需要经过发布者确认后才会生效。'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('他人的半公共清单：编辑时同样不显示清单权限', (
    WidgetTester tester,
  ) async {
    final ShareList list = SharePlazaMock.byId('late-night-pages')!;
    expect(list.permission, ShareListPermission.semiPublic);
    expect(list.author.githubId, isNot(SharePlazaMock.currentUser.githubId));
    await _pumpDetail(tester, list);
    expect(_k('detail-permission-badge'), findsOneWidget);
    expect(_k('detail-permission-edit-button'), findsOneWidget);
    await _openEditorFromDetail(tester);
    await _revealEditorRating(tester);
    expect(_ratingEnabled(tester), isFalse);
    expect(
      find.byKey(
        const ValueKey<String>('editor-permission-section'),
        skipOffstage: false,
      ),
      findsNothing,
    );
    expect(find.text('清单权限', skipOffstage: false), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('自己的仅自己清单：显示锁与说明，不出现徽标和编辑按钮', (
    WidgetTester tester,
  ) async {
    final ShareList list = SharePlazaMock.byId('after-work-light')!;
    expect(list.permission, ShareListPermission.private);
    expect(SharePlazaMock.isCurrentUser(list.author), isTrue);
    await _pumpDetail(tester, list);
    expect(_k('detail-permission-row'), findsOneWidget);
    expect(_k('detail-permission-badge'), findsNothing);
    expect(_k('detail-permission-edit-button'), findsNothing);
    expect(_textOf(tester, 'detail-permission-hint'), '只有你可以编辑和添加');
    expect(tester.takeException(), isNull);
  });

  testWidgets('别人的仅自己清单：权限行整行不显示（只有作者本人看才显示）', (
    WidgetTester tester,
  ) async {
    final ShareList list = SharePlazaMock.byId('city-corners')!;
    expect(list.permission, ShareListPermission.private);
    expect(SharePlazaMock.isCurrentUser(list.author), isFalse);
    await _pumpDetail(tester, list);
    expect(_k('detail-permission-row'), findsNothing);
    expect(_k('detail-permission-badge'), findsNothing);
    expect(_k('detail-permission-edit-button'), findsNothing);
    expect(find.text('只有你可以编辑和添加'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320 宽：公共清单权限行（徽标 + 编辑按钮）不溢出', (
    WidgetTester tester,
  ) async {
    await _pumpDetail(
      tester,
      SharePlazaMock.byId('rainy-rereads')!,
      size: const Size(320, 844),
    );
    await tester.ensureVisible(_k('detail-permission-edit-button'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final Rect button = tester.getRect(_k('detail-permission-edit-button'));
    expect(button.right, lessThanOrEqualTo(320.0));
    expect(button.height, greaterThanOrEqualTo(44.0));
  });
}
