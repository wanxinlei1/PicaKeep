import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/pages/search_location.dart';

void main() {
  const a = SearchLocationTarget.download('a');
  const b = SearchLocationTarget.favorite('B', 2, 'b');
  const c = SearchLocationTarget.favorite('C', 2, 'b');
  test('倒序起点、去重点击、失效跳过、忽略旧请求、再次闪同一目标', () {
    final session = SearchLocationSession([a, b, c])..step(-1);
    expect(session.current, c);
    final first = session.serial;
    session.step(1);
    expect(session.serial, first);
    session.complete(first, missing: true);
    expect(session.current, b);
    session.complete(first, missing: true);
    expect(session.length, 2);
    session.complete(session.serial);
    session.step(1);
    expect(session.current, a);
    session.complete(session.serial, missing: true);
    expect(session.current, b);
    session.complete(session.serial, missing: true);
    expect(session.length, 0);
    expect(session.busy, isFalse);
  });

  testWidgets('多目标在原位置循环，单条显示重新定位问号按钮且归零隐藏', (tester) async {
    final session = SearchLocationSession([a, b])..step(1);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            floatingActionButton: SearchLocationNavigation(session: session))));
    expect(find.text('1/2'), findsOneWidget);
    expect(find.byKey(const ValueKey('search-location-relocate-fab')),
        findsNothing);
    expect(find.byTooltip('定位上一条'), findsOneWidget);
    expect(find.byTooltip('定位下一条'), findsOneWidget);
    expect(find.bySemanticsLabel('第 1 条，共 2 条'), findsOneWidget);
    session.complete(session.serial);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    await tester.pump();
    expect(find.text('2/2'), findsOneWidget);
    session.complete(session.serial, missing: true);
    await tester.pump();
    expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);
    expect(find.byKey(const ValueKey('search-location-relocate-fab')),
        findsOneWidget);
    expect(find.byIcon(Icons.question_mark), findsOneWidget);
    expect(find.byTooltip('重新定位'), findsOneWidget);
    // 单条状态下 busy 结束才能再次点击重新定位。
    session.complete(session.serial);
    await tester.pump();
    final prevSerial = session.serial;
    await tester.tap(find.byKey(const ValueKey('search-location-relocate-fab')));
    await tester.pump();
    expect(session.busy, isTrue);
    expect(session.serial, greaterThan(prevSerial));
    session.complete(session.serial, missing: true);
    await tester.pump();
    expect(find.byKey(const ValueKey('search-location-relocate-fab')),
        findsNothing);
  });

  testWidgets('搜索多选入口按有效选择数切换', (tester) async {
    Future<void> show(List<String> ids) => tester.pumpWidget(MaterialApp(
        home: Scaffold(
            floatingActionButton: SearchLocationLauncher(downloadIds: ids))));
    await show([]);
    expect(find.byIcon(Icons.my_location), findsNothing);
    await show(['a']);
    expect(find.byIcon(Icons.my_location), findsOneWidget);
    await show(['b', 'a']);
    expect(find.text('—/2'), findsOneWidget);
    expect(find.bySemanticsLabel('共 2 条待定位'), findsOneWidget);
    expect(find.byIcon(Icons.my_location), findsNothing);
  });

  testWidgets('129：local_album/local_archive/Pixiv 下载项被排除在已下载定位外',
      (tester) async {
    final album = LocalSearchResult(
      title: '相册',
      author: '',
      sourceLabel: '本地',
      downloadItem: CustomDownloadedItem(
        downloadedEps: const [1],
        id: 'local_album::1',
        name: '相册',
        subTitle: '',
        tags: const [],
        sourceKey: 'local',
        sourceName: '本地',
        cover: '',
        comicId: '1',
      ),
    );
    final archive = LocalSearchResult(
      title: '归档',
      author: '',
      sourceLabel: '本地',
      downloadItem: CustomDownloadedItem(
        downloadedEps: const [1],
        id: 'local_archive::2',
        name: '归档',
        subTitle: '',
        tags: const [],
        sourceKey: 'local',
        sourceName: '本地',
        cover: '',
        comicId: '2',
      ),
    );
    final pixiv = LocalSearchResult(
      title: 'Pixiv 插画',
      author: '',
      sourceLabel: 'Pixiv',
      downloadItem: CustomDownloadedItem(
        downloadedEps: const [1],
        id: 'pixiv12345',
        name: 'Pixiv 插画',
        subTitle: '',
        tags: const [],
        sourceKey: 'pixiv',
        sourceName: 'Pixiv',
        cover: '',
        comicId: '12345',
      ),
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        floatingActionButton: SearchLocationLauncher(
          results: [album, archive, pixiv],
        ),
      ),
    ));
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(find.text('没有可定位的作品'), findsOneWidget);
  });
}
