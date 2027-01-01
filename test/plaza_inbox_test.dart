import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/share_plaza/plaza_api.dart';
import 'package:picakeep/pages/share_plaza/plaza_inbox.dart';
import 'package:picakeep/pages/share_plaza/plaza_store.dart';

class _Api extends Fake with ChangeNotifier implements PlazaApi {
  @override
  PlazaJson? user = {'id': '1', 'isAdmin': true};
  @override
  bool get signedIn => user != null;
  @override
  String get endpoint => 'https://example.invalid';
  final calls = <(String, String, PlazaJson?)>[];
  final Map<String, PlazaJson> pages = {};
  var invalidated = 0;
  @override
  void changed() {
    invalidated++;
  }

  @override
  Future<PlazaJson> request(String path,
      {String method = 'GET',
      Map<String, String> query = const {},
      PlazaJson? body,
      bool auth = true,
      bool refresh = false,
      String? idempotency,
      String? cacheKey,
      PlazaJson? hit}) async {
    calls.add((method, path, body));
    if (method == 'GET') expect(query['tier'], 'all_age');
    return pages[path] ?? {};
  }
}

void main() {
  late _Api api;
  late List<String> opened;
  setUp(() {
    api = _Api();
    opened = [];
  });
  Future<void> show(WidgetTester tester, String section) async {
    await tester.pumpWidget(MaterialApp(
        home: PlazaInbox(
            api: api, tier: 'all_age', section: section, onOpen: opened.add)));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).last);
    await tester.pumpAndSettle();
  }

  testWidgets('通知可单条和全部已读，点更新通知跳转清单', (tester) async {
    api.pages['/me/notifications'] = {
      'unread': 1,
      'notifications': [
        {
          'id': 'n1',
          'message': '清单更新',
          'listId': 'l1',
          'kind': 'update',
          'createdAt': 0,
          'read': false
        },
      ]
    };
    await show(tester, 'notifications');
    await tap(tester, '清单更新');
    expect(opened, ['l1']);
    expect(api.calls[1].$2, '/me/notifications/read');
    expect(api.calls[1].$3, {'id': 'n1'});
    await tap(tester, '全部已读');
    expect(api.calls[3].$3, isEmpty);
  });

  testWidgets('普通用户不可进入管理，也不发送管理请求', (tester) async {
    api.user = {'id': '2', 'isAdmin': false};
    await show(tester, 'admin');
    expect(find.text('没有管理员权限'), findsOneWidget);
    expect(api.calls, isEmpty);
  });

  testWidgets('管理页处理必须填写理由，恢复沿用置顶设置', (tester) async {
    api.pages['/admin/reports'] = {
      'hidden': [
        {
          'id': 'l1',
          'title': '隐藏的清单',
          'pinned': true,
          'recommended': false,
          'status': 'hidden'
        },
      ]
    };
    await show(tester, 'admin');
    await tap(tester, '恢复');
    await tap(tester, '确认恢复显示');
    expect(find.text('请填写处理理由'), findsOneWidget);
    expect(api.calls, hasLength(1));
    await tester.enterText(find.byType(TextField), '处理完成');
    await tap(tester, '确认恢复显示');
    expect(api.calls[1].$2, '/admin/lists/l1');
    expect(api.calls[1].$3, {
      'reason': '处理完成',
      'action': 'restore',
      'pinned': true,
      'recommended': false
    });
    expect(api.invalidated, 1);
  });

  testWidgets('审批展示修改，要求二次确认，全年龄档不能盲审混合清单', (tester) async {
    api.pages['/me/proposals'] = {
      'proposals': [
        for (final n in [1, 2])
          {
            'id': 'p$n',
            'listId': 'l$n',
            'authorId': '1',
            'submitterId': '2',
            'createdAt': 0,
            'expectedVersion': 1,
            'list': {
              'title': '修改$n',
              'listType': n,
              'items': [
                {'title': '样本$n'}
              ]
            }
          },
      ]
    };
    await show(tester, 'proposals');
    await tap(tester, '修改1');
    expect(find.text('样本1'), findsOneWidget);
    await tap(tester, '通过');
    expect(api.calls, hasLength(1));
    await tap(tester, '通过');
    expect(api.calls[1].$2, '/proposals/p1/approve');
    expect(api.invalidated, 1);
    await tap(tester, '修改2');
    expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '通过').last)
            .onPressed,
        isNull);
  });

  testWidgets('登录账号变化后不再显示之前的通知', (tester) async {
    api.pages['/me/notifications'] = {
      'notifications': [
        {'id': 'n1', 'message': '有新消息', 'kind': 'update', 'createdAt': 0},
      ]
    };
    await show(tester, 'notifications');
    expect(find.text('有新消息'), findsOneWidget);
    api.user = null;
    api.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('登录 GitHub'), findsOneWidget);
    expect(find.text('有新消息'), findsNothing);
  });

  testWidgets('128：管理员可点击隐藏清单查看详情，并可用 feature 仅更新置顶/推荐',
      (tester) async {
    api.pages['/admin/reports'] = {
      'hidden': [
        {
          'id': 'h1',
          'title': '隐藏复核清单',
          'pinned': false,
          'recommended': false,
          'status': 'hidden'
        },
      ],
      'reports': [
        {
          'id': 'r1',
          'listId': 'p1',
          'title': '公开清单',
          'reason': '测试置顶',
          'createdAt': 0,
        },
      ],
    };
    await show(tester, 'admin');
    await tap(tester, '隐藏复核清单');
    expect(opened, ['h1']);
  });

  testWidgets('128：_moderate 支持 feature 仅更新置顶/推荐（无 reportId）', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => moderatePlazaListWithApi(context, api, {
              'id': 'p1',
              'title': '公开清单',
              'status': 'published',
              'pinned': false,
              'recommended': false,
            }),
            child: const Text('打开管理'),
          ),
        ),
      ),
    ));
    await tap(tester, '打开管理');
    expect(find.text('置顶/推荐'), findsOneWidget);
    await tap(tester, '置顶/推荐');
    expect(find.text('保存置顶/推荐'), findsOneWidget);
    await tester.tap(find.text('置顶').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '首页精选');
    await tap(tester, '保存置顶/推荐');
    expect(api.calls.single.$2, '/admin/lists/p1');
    expect(api.calls.single.$3, {
      'reason': '首页精选',
      'action': 'feature',
      'pinned': true,
      'recommended': false,
    });
    expect(api.invalidated, 1);
  });
}
