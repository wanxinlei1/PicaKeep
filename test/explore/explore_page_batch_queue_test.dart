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
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex;
import 'package:picakeep/foundation/pixiv_bookmark_state.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/explore/explore_page.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart'
    show OnlineBatchDownloadEntryBuilder;
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_common/online_recommendation_card.dart';
import '../support/cover_lifecycle_fixture.dart';

/// 53 号计划 C3/D2/D5：探索主栏接入「操作任务队列」。
///
/// 覆盖：通知出现 / 完成 2s 后消失 / 失败常驻无按钮；点击通知在
/// 推荐列表（精确偏移）与 Pixiv 瀑布流（估算 + 微调）两个分支定位并闪烁；
/// 宿主与底部 ActionBar 间距 12~16dp；取消、换源后通知清理。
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

PixivComicBrief _pixiv(String id) => PixivComicBrief(
      id: id,
      title: '作品 $id',
      author: '作者',
      tags: const <String>['标签'],
      cover: '',
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: 600,
      height: 900,
    );

class _Provider implements ExploreProvider {
  _Provider({
    required this.sourceKey,
    required this.name,
    required this.comics,
    this.overviewSections,
  });

  final String sourceKey;
  final String name;
  final List<BaseComic> comics;
  final List<ExploreSection>? overviewSections;

  @override
  late final ExploreSourceDescriptor descriptor = ExploreSourceDescriptor(
    sourceKey: sourceKey,
    name: name,
    requiresLogin: false,
    entries: <ExploreEntry>[
      ExploreEntry(
        id: '$sourceKey.home',
        label: '主页',
        kind: ExploreSectionKind.recommend,
        singlePage: overviewSections == null,
      ),
    ],
  );

  @override
  bool get isLoggedIn => true;

  @override
  String get contextFingerprint => 'explore-queue-$sourceKey';

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
      ExploreRequest request) async {
    return ExploreSuccess<ExploreComicPage>(ExploreComicPage(
      sourceKey: sourceKey,
      entryId: request.entryId,
      items: List<BaseComic>.of(comics),
    ));
  }

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
      ExploreRequest request) async {
    final sections = overviewSections;
    if (sections == null) {
      return const ExploreFailure(
          ExploreError(ExploreErrorCode.unsupported, '单页入口'));
    }
    return ExploreSuccess<ExploreOverview>(ExploreOverview(
      sourceKey: sourceKey,
      entryId: request.entryId,
      sections: sections,
    ));
  }

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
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
  late _Provider jm;
  late _Provider picacg;
  late _Provider pixiv;
  final originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    temp = await Directory.systemTemp.createTemp('pk-explore-page-queue-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: '${temp.path}/data');
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  setUp(() {
    PixivBookmarkStateStore.shared.clear();
    // 57 计划：页面测试显式打开计数行 / 单条文案（出厂默认关），保持既有文案断言。
    appdata.settings[227] = '1';
    appdata.settings[228] = '1';
    originalSources = List<ComicSource>.of(ComicSource.sources);
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: 'jm',
        name: '禁漫',
        data: const <String, dynamic>{'token': 'fixture'},
      ))
      ..add(ComicSource.named(
        key: 'picacg',
        name: '哔咔',
        data: const <String, dynamic>{'token': 'fixture'},
      ))
      ..add(ComicSource.named(
        key: 'pixiv',
        name: 'Pixiv',
        data: const <String, dynamic>{'token': 'fixture', 'userId': '99'},
      ));
    jm = _Provider(
      sourceKey: 'jm',
      name: '禁漫',
      comics: <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')],
    );
    picacg = _Provider(
      sourceKey: 'picacg',
      name: '哔咔',
      comics: <BaseComic>[for (var i = 0; i < 6; i++) _Comic('$i')],
    );
    pixiv = _Provider(
      sourceKey: 'pixiv',
      name: 'Pixiv',
      comics: const <BaseComic>[],
      overviewSections: <ExploreSection>[
        ExploreSection(
          id: 'recommend',
          title: '推荐',
          entryId: 'pixiv.home',
          items: <BaseComic>[for (var i = 0; i < 24; i++) _pixiv('$i')],
        ),
      ],
    );
    final registry = ExploreRegistry()
      ..register(jm)
      ..register(picacg)
      ..register(pixiv);
    ExploreBindings.debugSetInstance(ExploreBindings.forTesting(registry));
    // 探索页默认瀑布流两列；显式固定避免读取上一个用例的残留设置。
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
  });

  tearDown(() {
    ExploreBindings.debugSetInstance(null);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
  });

  Future<void> selectSource(WidgetTester tester, String label) async {
    final tab =
        find.ancestor(of: find.text(label), matching: find.byType(Tab)).first;
    await tester.ensureVisible(tab);
    await tester.tap(tab);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  Future<void> pumpPage(
    WidgetTester tester, {
    String sourceLabel = '禁漫',
    OnlineBatchDownloadEntryBuilder? builder,
  }) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: ExplorePage(
        batchDownloadEntryBuilder: builder ??
            (context, source, comic, key) async => _entryFor(comic, key),
      ),
    ));
    await tester.pumpAndSettle();
    await selectSource(tester, sourceLabel);
  }

  testWidgets('通知出现：准备完成后 2s + 240ms 自动消失', (tester) async {
    await pumpPage(tester);
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OperationQueueCapsule), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('失败通知常驻且无按钮；点击弹轻提示并清理', (tester) async {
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
      );
    }
    await tester.pump(const Duration(seconds: 30));
    expect(find.byType(OperationQueueCapsule), findsOneWidget);

    await tester.tap(find.byType(OperationQueueCapsule));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      tester
          .widget<Text>(
              find.byKey(const ValueKey('operation-queue-light-toast-text')))
          .data,
      contains('读取作品信息失败'),
    );

    // 反选后失败通知也应退场（目标已不在多选内）。
    await tester.tap(find
        .descendant(
          of: find.byType(OnlineComicListItem),
          matching: find.text('作品 0'),
        )
        .first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OperationQueueCapsule), findsNothing);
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

    final capsuleRect = tester
        .getRect(find.byKey(const ValueKey('operation-queue-capsule-surface')));
    final actionBarRect = tester.getRect(find.byType(BatchDownloadActionBar));
    final gap = actionBarRect.top - capsuleRect.bottom;
    expect(gap, greaterThanOrEqualTo(12));
    expect(gap, lessThanOrEqualTo(16));
    expect(capsuleRect.bottom, lessThan(actionBarRect.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('推荐列表：点击通知定位到屏外条目并闪烁', (tester) async {
    await pumpPage(
      tester,
      builder: (context, source, comic, key) async {
        if (comic.id == '20') return Completer<BatchDownloadEntry?>().future;
        return _entryFor(comic, key);
      },
    );

    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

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

    scrollable.position.jumpTo(0);
    await tester.pump();
    final slots = _queueSlots().evaluate().toList();
    expect(slots, isNotEmpty);
    final lastId = (slots.last.widget.key! as ValueKey<String>)
        .value
        .replaceFirst('operation-queue-icon-slot-', '');
    await tester.tap(find.byKey(ValueKey('operation-queue-icon-slot-$lastId')));
    await tester.pump();

    final sawFlash = await _driveReveal(tester);
    expect(sawFlash, isTrue, reason: '定位完成后目标卡必须呼吸闪烁两下');

    final itemText = find.descendant(
      of: find.byType(OperationQueueItemHighlight),
      matching: find.text('作品 20'),
    );
    expect(itemText, findsOneWidget);
    final itemRect = tester.getRect(find.ancestor(
      of: itemText,
      matching: find.byType(OperationQueueItemHighlight),
    ));
    final viewportRect = tester.getRect(find.byType(ListView));
    expect(itemRect.top, greaterThanOrEqualTo(viewportRect.top));
    expect(itemRect.bottom, lessThanOrEqualTo(viewportRect.bottom));
    final expectedTop =
        viewportRect.top + (viewportRect.height - itemRect.height) * 0.32;
    expect(itemRect.top, closeTo(expectedTop, 4),
        reason: '推荐列表按 onlineComicHeight + 8 精确累加，alignment=.32');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Pixiv 瀑布流：点击通知定位到屏外条目并闪烁', (tester) async {
    await pumpPage(
      tester,
      sourceLabel: 'Pixiv',
      builder: (context, source, comic, key) async {
        if (comic.id == '12') return Completer<BatchDownloadEntry?>().future;
        return _entryFor(comic, key);
      },
    );
    expect(find.byType(OnlineRecommendationCard), findsWidgets);

    await tester.longPress(find.byType(OnlineRecommendationCard).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final scrollView = find.byKey(const Key('explore-recommend-scroll'));
    final scrollable = tester.state<ScrollableState>(find.descendant(
      of: scrollView,
      matching: find.byType(Scrollable),
    ));
    await tester.scrollUntilVisible(
      find.text('作品 12'),
      360,
      scrollable: find.descendant(
        of: scrollView,
        matching: find.byType(Scrollable),
      ),
    );
    // `scrollUntilVisible` 默认把目标贴到视口顶部，会被悬浮工具栏盖住；
    // 往回滚一点让目标落到可命中区域再长按。
    scrollable.position.jumpTo(
      (scrollable.position.pixels - 300)
          .clamp(0, scrollable.position.maxScrollExtent),
    );
    await tester.pump();
    await tester.longPress(find.text('作品 12'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    scrollable.position.jumpTo(0);
    await tester.pump();
    final slots = _queueSlots().evaluate().toList();
    expect(slots, isNotEmpty);
    final lastId = (slots.last.widget.key! as ValueKey<String>)
        .value
        .replaceFirst('operation-queue-icon-slot-', '');
    await tester.tap(find.byKey(ValueKey('operation-queue-icon-slot-$lastId')));
    await tester.pump();

    final sawFlash = await _driveReveal(tester);
    expect(sawFlash, isTrue, reason: '瀑布流估算 + 微调后目标构建并起播闪烁');

    final cardText = find.descendant(
      of: find.byType(OnlineRecommendationCard),
      matching: find.text('作品 12'),
    );
    expect(cardText, findsOneWidget, reason: '目标卡片必须进入构建窗口');
    final cardRect = tester.getRect(find.ancestor(
      of: cardText,
      matching: find.byType(OperationQueueItemHighlight),
    ));
    final viewportRect = tester.getRect(scrollView);
    expect(cardRect.bottom, greaterThanOrEqualTo(viewportRect.top));
    expect(cardRect.top, lessThanOrEqualTo(viewportRect.bottom),
        reason: '瀑布流不承诺像素级，但目标必须进入视口');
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
    expect(find.byType(OperationQueueCapsule), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源后通知清理', (tester) async {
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

    await selectSource(tester, '哔咔');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: '换源走 `_clearBatchSelection`，队列必须随之清理');
    expect(tester.takeException(), isNull);
  });
}
