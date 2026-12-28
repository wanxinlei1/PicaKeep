import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/explore/explore_result_page.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart'
    show OnlineBatchDownloadEntryBuilder;
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import '../support/cover_lifecycle_fixture.dart';

/// 53 号计划 C4/D2：探索结果页接入「操作任务队列」。
///
/// 覆盖：通知出现 / 完成 2s 后消失 / 失败常驻且无按钮；点击通知定位到
/// 屏外条目并触发 2.4s 呼吸闪烁；宿主与底部 ActionBar 间距 ≥12dp；
/// 取消选中与刷新后通知清理。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

class _Comic extends BaseComic {
  const _Comic(this.id);

  @override
  final String id;

  @override
  String get title => '作品 $id';

  @override
  String get cover => '';

  @override
  String get subTitle => '';

  @override
  String get description => '';

  @override
  List<String> get tags => const <String>[];

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'kind': 'fake', 'id': id};
}

class _Provider implements ExploreProvider {
  List<BaseComic> comics = const <BaseComic>[];
  final requests = <ExploreRequest>[];

  @override
  bool get isLoggedIn => true;

  @override
  String get contextFingerprint => 'explore-result-queue-fixture';

  @override
  ExploreSourceDescriptor get descriptor => const ExploreSourceDescriptor(
        sourceKey: 'sample',
        name: 'Sample source',
        requiresLogin: false,
        entries: <ExploreEntry>[
          ExploreEntry(
            id: 'latest',
            label: '最新',
            kind: ExploreSectionKind.recommend,
            singlePage: true,
          ),
        ],
      );

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
      ExploreRequest request) async {
    requests.add(request);
    return ExploreSuccess<ExploreComicPage>(ExploreComicPage(
      sourceKey: 'sample',
      entryId: request.entryId,
      items: List<BaseComic>.of(comics),
    ));
  }

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
          ExploreRequest request) async =>
      throw UnimplementedError();

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
          ExploreRequest request) async =>
      throw UnimplementedError();
}

Finder _queueSlots() => find.byWidgetPredicate((widget) {
      final key = widget.key;
      return key is ValueKey<String> &&
          key.value.startsWith('operation-queue-icon-slot-');
    });

Finder _highlightSurface() =>
    find.byKey(const ValueKey('operation-queue-highlight-surface'));

Future<bool> _driveReveal(WidgetTester tester, {int steps = 40}) async {
  var sawFlash = false;
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    if (_highlightSurface().evaluate().isNotEmpty) sawFlash = true;
  }
  return sawFlash;
}

BatchDownloadEntry _entryFor(BaseComic comic, String key) => BatchDownloadEntry(
      key: key,
      title: comic.title,
      enqueue: () async => const Res<bool>(true),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late List<ComicSource> originalSources;
  late _Provider provider;
  final originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    temp = await Directory.systemTemp.createTemp('pk-explore-result-queue-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: '${temp.path}/data');
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  setUp(() {
    // 57 计划：页面测试显式打开计数行 / 单条文案（出厂默认关），保持既有文案断言。
    appdata.settings[227] = '1';
    appdata.settings[228] = '1';
    originalSources = List<ComicSource>.of(ComicSource.sources);
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: 'sample',
        name: 'Sample source',
        data: const <String, dynamic>{'token': 'fixture'},
      ));
    provider = _Provider();
    final registry = ExploreRegistry()..register(provider);
    ExploreBindings.debugSetInstance(ExploreBindings.forTesting(registry));
  });

  tearDown(() {
    ExploreBindings.debugSetInstance(null);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
  });

  Future<void> pumpPage(
    WidgetTester tester, {
    List<BaseComic>? comics,
    OnlineBatchDownloadEntryBuilder? builder,
  }) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    provider.comics =
        comics ?? <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')];
    await tester.pumpWidget(MaterialApp(
      home: ExploreResultPage(
        sourceKey: 'sample',
        entryId: 'latest',
        batchDownloadEntryBuilder: builder ??
            (context, source, comic, key) async => _entryFor(comic, key),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('通知出现：准备完成后 2s + 240ms 自动消失', (tester) async {
    await pumpPage(tester);
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    expect(find.byKey(const ValueKey('operation-queue-single-text')),
        findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.byType(OperationQueueCapsule), findsOneWidget,
        reason: '完成项 2s 保留期内仍可见');
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: '完成项 2s + 240ms 退场后自动消失');
    expect(tester.takeException(), isNull);
  });

  testWidgets('失败通知常驻，胶囊内无按钮且不展示详情正文', (tester) async {
    await pumpPage(
      tester,
      builder: (context, source, comic, key) async {
        if (comic.id == '0') throw StateError('模拟准备失败');
        return _entryFor(comic, key);
      },
    );
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(OperationQueueCapsule),
        matching: find.byIcon(Icons.error_outline),
      ),
      findsOneWidget,
      reason: '失败只用红色图标表达，不改变胶囊底色',
    );
    for (final buttonType in <Type>[
      TextButton,
      IconButton,
      FilledButton,
      ElevatedButton,
    ]) {
      expect(
        find.descendant(
          of: find.byType(OperationQueueCapsule),
          matching: find.byType(buttonType),
        ),
        findsNothing,
        reason: '失败项没有重试/关闭按钮，重试 = 取消选中再重新选中',
      );
    }
    expect(
      tester
          .widget<Text>(
              find.byKey(const ValueKey('operation-queue-single-text')))
          .data,
      '作品 0',
      reason: '胶囊正文只放条目标题；失败原因走轻提示',
    );

    await tester.pump(const Duration(seconds: 30));
    expect(find.byType(OperationQueueCapsule), findsOneWidget,
        reason: '失败项常驻，不自动消失');

    await tester.tap(find.byType(OperationQueueCapsule));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final toast = tester.widget<Text>(
        find.byKey(const ValueKey('operation-queue-light-toast-text')));
    expect(toast.data, contains('读取作品信息失败'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('胶囊底边与底部 ActionBar 顶边间距 12~16dp', (tester) async {
    await pumpPage(
      tester,
      builder: (context, source, comic, key) async {
        if (comic.id == '0') return Completer<BatchDownloadEntry?>().future;
        return _entryFor(comic, key);
      },
    );
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    final capsuleRect = tester
        .getRect(find.byKey(const ValueKey('operation-queue-capsule-surface')));
    final actionBarRect = tester.getRect(find.byType(BatchDownloadActionBar));
    final gap = actionBarRect.top - capsuleRect.bottom;
    expect(gap, greaterThanOrEqualTo(12), reason: '通知必须位于底栏上方，不得压住按钮');
    expect(gap, lessThanOrEqualTo(16));
    expect(capsuleRect.bottom, lessThan(actionBarRect.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击通知图标定位到屏外条目并触发闪烁', (tester) async {
    await pumpPage(
      tester,
      builder: (context, source, comic, key) async {
        if (comic.id == '20') return Completer<BatchDownloadEntry?>().future;
        return _entryFor(comic, key);
      },
    );

    // 选中首项，建立第一条（即将完成的）通知。
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 滚到第 20 项并选中，模拟「多选时翻到很远的位置」。
    final scrollable = tester.state<ScrollableState>(find.descendant(
      of: find.byType(ListView),
      matching: find.byType(Scrollable),
    ));
    scrollable.position.jumpTo(3000);
    await tester.pump();
    expect(find.text('作品 20'), findsOneWidget);
    await tester.longPress(find.text('作品 20'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 回到顶部后点击通知图标位（目标此时在屏幕外）。
    scrollable.position.jumpTo(0);
    await tester.pump();
    final slots = _queueSlots().evaluate().toList();
    expect(slots, isNotEmpty);
    final lastId = (slots.last.widget.key! as ValueKey<String>)
        .value
        .replaceFirst('operation-queue-icon-slot-', '');
    await tester.tap(find.byKey(ValueKey('operation-queue-icon-slot-$lastId')));
    await tester.pump();

    expect(
      find.byKey(const ValueKey('operation-queue-light-toast-text')),
      findsOneWidget,
      reason: '点击通知先弹轻提示',
    );
    final sawFlash = await _driveReveal(tester);
    expect(sawFlash, isTrue, reason: '定位完成后目标卡必须呼吸闪烁两下');

    expect(find.byType(OnlineComicListItem), findsWidgets);
    final cardText = find.descendant(
      of: find.byType(OnlineComicListItem),
      matching: find.text('作品 20'),
    );
    expect(cardText, findsOneWidget, reason: '屏外目标必须被懒构建并进入视口');
    final itemFinder = find.ancestor(
      of: cardText,
      matching: find.byType(OperationQueueItemHighlight),
    );
    final itemRect = tester.getRect(itemFinder);
    final viewportRect = tester.getRect(find.byType(ListView));
    expect(itemRect.top, greaterThanOrEqualTo(viewportRect.top));
    expect(itemRect.bottom, lessThanOrEqualTo(viewportRect.bottom));
    final expectedTop =
        viewportRect.top + (viewportRect.height - itemRect.height) * 0.32;
    expect(itemRect.top, closeTo(expectedTop, 4),
        reason: '定高列表精确偏移 + alignment=.32');
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消选中后通知清理', (tester) async {
    await pumpPage(
      tester,
      builder: (context, source, comic, key) async {
        if (comic.id == '0') return Completer<BatchDownloadEntry?>().future;
        return _entryFor(comic, key);
      },
    );
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(OperationQueueCapsule), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: 'cancel() 后桥接层必须退场全部任务');
    expect(tester.takeException(), isNull);
  });

  testWidgets('刷新后通知清理', (tester) async {
    await pumpPage(
      tester,
      builder: (context, source, comic, key) async {
        if (comic.id == '0') return Completer<BatchDownloadEntry?>().future;
        return _entryFor(comic, key);
      },
    );
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(OperationQueueCapsule), findsOneWidget);

    final requestCountBefore = provider.requests.length;
    await tester.tap(find.byTooltip('换一批'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(provider.requests.length, greaterThan(requestCountBefore),
        reason: '刷新应重新加载列表');
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: '刷新前 `_clearBatchSelection` 必须清理通知');
    expect(tester.takeException(), isNull);
  });
}
