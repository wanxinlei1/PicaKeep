/// 手动指定作品页（89 §14.16）的 widget 测试。
///
/// 覆盖：初始预填、来源 chip 排序、选源自动搜索、结果点击回传、按 id 或链接、
/// 加载中 / 失败 / 空结果 / 未登录 / 不支持搜索 的提示、单源自动搜索、取消回传 null。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/comic_source/comic_source.dart'
    show ComicSource, SearchPageData;
import 'package:picakeep/network/base_comic.dart' show BaseComic;
import 'package:picakeep/network/res.dart' show Res;
import 'package:picakeep/pages/venera_match_manual_specify_page.dart';

class _FakeComic extends BaseComic {
  const _FakeComic({
    required this.title,
    required this.id,
    this.subTitle = '',
  });

  @override
  final String title;
  @override
  final String id;
  @override
  final String subTitle;
  @override
  String get cover => '';
  @override
  List<String> get tags => const <String>[];
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'id': id, 'title': title};
}

/// 支持关键词搜索的源（`searchPageData != null`）。
ComicSource _searchSource(
  String key,
  String name, {
  bool requiresLogin = false,
}) =>
    ComicSource.named(
      key: key,
      name: name,
      requiresLogin: requiresLogin,
      searchPageData: SearchPageData(
        loadPage: (keyword, page, option) async =>
            const Res<List<BaseComic>>(<BaseComic>[]),
      ),
    );

/// 不支持关键词搜索、只能按 id / 链接指定的源。
ComicSource _idOnlySource(String key, String name) => ComicSource.named(
      key: key,
      name: name,
      requiresLogin: false,
    );

/// 打开页面的宿主：button 触发 `showVeneraManualMatchPage`，`popped` 收返回值。
class _Host extends StatelessWidget {
  const _Host({required this.directoryName, required this.sources, this.searchFetcher, required this.popped});

  final String directoryName;
  final List<ComicSource> sources;
  final VeneraManualMatchSearchFetcher? searchFetcher;
  final void Function(VeneraManualMatchSelection?) popped;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: TextButton(
              key: const ValueKey('open-manual-page'),
              onPressed: () async {
                popped(await showVeneraManualMatchPage(
                  context,
                  directoryName: directoryName,
                  sources: sources,
                  searchFetcher: searchFetcher,
                ));
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _open(
  WidgetTester tester, {
  required String directoryName,
  required List<ComicSource> sources,
  VeneraManualMatchSearchFetcher? searchFetcher,
  required void Function(VeneraManualMatchSelection?) popped,
  bool settle = true,
}) async {
  await tester.binding.setSurfaceSize(const Size(820, 1200));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(_Host(
    directoryName: directoryName,
    sources: sources,
    searchFetcher: searchFetcher,
    popped: popped,
  ));
  await tester.tap(find.byKey(const ValueKey('open-manual-page')));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    // 加载中用例：页面上有持续动画（转圈），不能 pumpAndSettle；推进到转场结束即可。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }
}

void main() {
  testWidgets('初始：条目名、关键词预填、来源与模式 chip；未选源搜索有提示', (tester) async {
    await _open(
      tester,
      directoryName: '命运石之门',
      sources: <ComicSource>[
        _searchSource('picacg', 'PicACG'),
        _searchSource('jm', 'JM'),
      ],
      popped: (_) {},
    );

    expect(find.byType(VeneraMatchManualSpecifyPage), findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('venera-manual-entry-name')))
          .data,
      '命运石之门',
    );
    final keyword = tester.widget<TextField>(
      find.byKey(const ValueKey('venera-manual-keyword')),
    );
    expect(keyword.controller!.text, '命运石之门');
    // 选源 chip 按传入顺序（管理页已按显示名排序）。
    expect(find.byKey(const ValueKey('venera-manual-source-picacg')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('venera-manual-source-jm')), findsOneWidget);
    // 默认「按名称搜索」模式：没有 id/链接输入框。
    expect(find.byKey(const ValueKey('venera-manual-target')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('venera-manual-search')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-manual-error')), findsOneWidget);
    expect(find.text('请先选择来源'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选源 → 自动按标题搜索 → 结果（标题/作者）→ 点结果回传', (tester) async {
    final calls = <String>[];
    VeneraManualMatchSelection? popped;
    await _open(
      tester,
      directoryName: '命运石之门',
      sources: <ComicSource>[
        _searchSource('picacg', 'PicACG'),
        _searchSource('jm', 'JM'),
      ],
      searchFetcher: (source, keyword) async {
        calls.add('${source.key}|$keyword');
        return const Res<List<BaseComic>>(<BaseComic>[
          _FakeComic(
            title: '命运石之门',
            id: '123456',
            subTitle: '作者甲',
          ),
        ]);
      },
      popped: (value) => popped = value,
    );

    await tester.tap(find.byKey(const ValueKey('venera-manual-source-picacg')));
    await tester.pumpAndSettle();

    // 只搜选中的源；关键词自动用条目名。
    expect(calls, <String>['picacg|命运石之门']);
    expect(find.byKey(const ValueKey('venera-manual-result-123456')),
        findsOneWidget);
    expect(find.text('命运石之门'), findsWidgets);
    expect(find.text('作者甲'), findsOneWidget);
    expect(
      find.text('在「PicACG」搜索「命运石之门」的结果（1 条）'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('venera-manual-result-123456')));
    await tester.pumpAndSettle();

    expect(popped, isNotNull);
    expect(popped!.sourceKey, 'picacg');
    expect(popped!.target, '123456');
    expect(find.byType(VeneraMatchManualSpecifyPage), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('可改关键词重新搜索；结果只来自当前选中的源', (tester) async {
    final calls = <String>[];
    VeneraManualMatchSelection? popped;
    await _open(
      tester,
      directoryName: '旧标题',
      sources: <ComicSource>[
        _searchSource('picacg', 'PicACG'),
        _searchSource('jm', 'JM'),
      ],
      searchFetcher: (source, keyword) async {
        calls.add('${source.key}|$keyword');
        if (source.key == 'jm' && keyword == '新标题') {
          return const Res<List<BaseComic>>(<BaseComic>[
            _FakeComic(title: '新标题', id: '999'),
          ]);
        }
        return const Res<List<BaseComic>>(<BaseComic>[]);
      },
      popped: (value) => popped = value,
    );

    await tester.tap(find.byKey(const ValueKey('venera-manual-source-picacg')));
    await tester.pumpAndSettle();
    expect(calls, <String>['picacg|旧标题']);
    expect(find.byKey(const ValueKey('venera-manual-empty')), findsOneWidget);

    // 改词 → 点搜索：仍在 picacg 上搜。
    await tester.enterText(
      find.byKey(const ValueKey('venera-manual-keyword')),
      '新标题',
    );
    await tester.tap(find.byKey(const ValueKey('venera-manual-search')));
    await tester.pumpAndSettle();
    expect(calls, <String>['picacg|旧标题', 'picacg|新标题']);
    expect(find.byKey(const ValueKey('venera-manual-empty')), findsOneWidget);

    // 换源 → 自动用当前关键词搜 jm。
    await tester.tap(find.byKey(const ValueKey('venera-manual-source-jm')));
    await tester.pumpAndSettle();
    expect(calls, <String>['picacg|旧标题', 'picacg|新标题', 'jm|新标题']);
    expect(find.byKey(const ValueKey('venera-manual-result-999')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('venera-manual-result-999')));
    await tester.pumpAndSettle();
    expect(popped?.sourceKey, 'jm');
    expect(popped?.target, '999');
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载中 / 搜索失败 / 空结果 / 空关键词 都有可读提示', (tester) async {
    final gate = Completer<Res<List<BaseComic>>>();
    await _open(
      tester,
      directoryName: '慢',
      sources: <ComicSource>[_searchSource('picacg', 'PicACG')],
      searchFetcher: (source, keyword) async {
        if (keyword == '失败') {
          return const Res<List<BaseComic>>.error('网络错误');
        }
        if (keyword == '慢') return gate.future;
        return const Res<List<BaseComic>>(<BaseComic>[]);
      },
      popped: (_) {},
      settle: false,
    );

    // 单源自动选中 → 自动搜索，此刻还挂在 fetcher 上 → 加载中提示。
    expect(find.byKey(const ValueKey('venera-manual-searching')),
        findsOneWidget);
    expect(find.text('正在搜索…'), findsOneWidget);

    gate.complete(const Res<List<BaseComic>>(<BaseComic>[]));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-manual-empty')), findsOneWidget);
    expect(find.text('没有找到相关作品，换个关键词再试'), findsOneWidget);

    // 搜索失败提示。
    await tester.enterText(
      find.byKey(const ValueKey('venera-manual-keyword')),
      '失败',
    );
    await tester.tap(find.byKey(const ValueKey('venera-manual-search')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-manual-error')), findsOneWidget);
    expect(find.text('网络错误'), findsOneWidget);

    // 空关键词提示。
    await tester.enterText(
      find.byKey(const ValueKey('venera-manual-keyword')),
      '   ',
    );
    await tester.tap(find.byKey(const ValueKey('venera-manual-search')));
    await tester.pumpAndSettle();
    expect(find.text('请输入要搜索的作品名'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未登录 / 不支持搜索的源有可读提示；「按 id 或链接」仍可回传', (tester) async {
    VeneraManualMatchSelection? popped;
    await _open(
      tester,
      directoryName: '只有 id 的条目',
      sources: <ComicSource>[
        _searchSource('needlogin', '需登录源', requiresLogin: true),
        _idOnlySource('idonly', '仅ID源'),
      ],
      popped: (value) => popped = value,
    );

    // 未登录源：选源后自动搜索被拦，给出「需要登录」的可读提示。
    await tester
        .tap(find.byKey(const ValueKey('venera-manual-source-needlogin')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-manual-error')), findsOneWidget);
    expect(find.textContaining('需要登录'), findsOneWidget);

    // 不支持搜索的源：提示改用 id / 链接。
    await tester
        .tap(find.byKey(const ValueKey('venera-manual-source-idonly')));
    await tester.pumpAndSettle();
    expect(find.textContaining('不支持关键词搜索'), findsWidgets);

    // 切到「按 id 或链接」→ 填 target → 确认指定 → 回传。
    await tester.tap(find.byKey(const ValueKey('venera-manual-mode-target')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-manual-keyword')), findsNothing);
    expect(find.byKey(const ValueKey('venera-manual-target')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('venera-manual-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('请输入作品 id 或链接'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('venera-manual-target')),
      'https://example.com/comic/1',
    );
    await tester.tap(find.byKey(const ValueKey('venera-manual-confirm')));
    await tester.pumpAndSettle();

    expect(popped, isNotNull);
    expect(popped!.sourceKey, 'idonly');
    expect(popped!.target, 'https://example.com/comic/1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('空来源列表有提示；返回取消时结果为 null', (tester) async {
    VeneraManualMatchSelection? popped = const VeneraManualMatchSelection(
      sourceKey: 'sentinel',
      target: 'sentinel',
    );
    var returned = false;
    await _open(
      tester,
      directoryName: '无来源条目',
      sources: const <ComicSource>[],
      popped: (value) {
        returned = true;
        popped = value;
      },
    );

    expect(find.byKey(const ValueKey('venera-manual-no-source')),
        findsOneWidget);
    expect(find.text('没有可用的来源，请先到「设置 → 漫画源」启用来源'), findsOneWidget);

    // 返回（取消）→ 回传 null。
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(returned, isTrue);
    expect(popped, isNull);
    expect(tester.takeException(), isNull);
  });
}
