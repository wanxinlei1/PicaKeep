/// 127 号计划 §127.2 F：AI 结果条目点击进入 JS 详情入口（而不是静默回落清单页 /
/// 占位 sheet）。
///
/// 本文件不加载 JS 源（不跑 `JsSources.load`）：`jsComicPageBuilderFor` 构造的
/// 入口页应显示带原因的「JS 源还没有装载」错误页，以此证明路由命中 JS 分支。
/// `JsComicPage` 内部的详情加载 / 渲染有独立测试覆盖，这里只验证 AI 展示层的
/// 来源 switch 选择。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:picakeep/pages/ai/ai_item_list_page.dart';

const String _sourceKey = 'custom_js_jstest';

AiResultItem _jsItem() => const AiResultItem(
      id: 'work-7',
      title: '绅士作品',
      author: 'JS 作者',
      coverUrl: '',
      source: _sourceKey,
      tags: <String>['js'],
      availability: <String, dynamic>{},
    );

void _useTallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  testWidgets('AI 结果卡片点 JS 条目 → 打开 JS 详情入口（带原因错误页），不回落清单页',
      (tester) async {
    _useTallSurface(tester);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(
          body: SingleChildScrollView(
            child: AiResultListEntryCard(
              message: AiChatMessage.resultList(items: <Map<String, dynamic>>[
                <String, dynamic>{
                  'id': 'work-7',
                  'title': '绅士作品',
                  'author': 'JS 作者',
                  'coverUrl': '',
                  'source': _sourceKey,
                  'tags': <String>['js'],
                  'availability': <String, dynamic>{},
                },
              ]),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('绅士作品'), findsOneWidget);

    await tester.tap(find.text('绅士作品'));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('JS 源还没有装载'),
      findsOneWidget,
      reason: 'JS 结果应进入 jsComicPageBuilderFor 的入口页（未装载时带原因的错误页）',
    );
    expect(find.byType(AiItemListPage), findsNothing,
        reason: 'JS 源不得回落到「查看全部」清单页');
  });

  testWidgets('AI 结果清单页点 JS 条目 → 打开 JS 详情入口，不落到占位 sheet',
      (tester) async {
    _useTallSurface(tester);
    final savedSources = List<ComicSource>.of(ComicSource.sources);
    addTearDown(() {
      ComicSource.sources
        ..clear()
        ..addAll(savedSources);
    });
    ComicSource.sources.add(ComicSource.named(
      key: _sourceKey,
      name: '绅士漫画',
      requiresLogin: false,
    ));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: AiItemListPage(title: '工具结果', items: <AiResultItem>[_jsItem()]),
      ),
    );
    await tester.pump();
    expect(find.text('绅士作品'), findsOneWidget);
    expect(find.text('绅士漫画'), findsOneWidget,
        reason: 'JS 源卡片角标应显示注册源名');
    expect(find.text(_sourceKey), findsNothing,
        reason: '卡片角标不应把 custom_js_<key> 原样贴给用户');

    await tester.tap(find.text('绅士作品'));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('JS 源还没有装载'),
      findsOneWidget,
      reason: 'JS 结果应进入 jsComicPageBuilderFor 的入口页，而不是 fallback sheet',
    );
    expect(find.text('打开原网页'), findsNothing,
        reason: 'JS 源不得落到占位 sheet（那里只能查本地库或开原网页）');
  });
}
