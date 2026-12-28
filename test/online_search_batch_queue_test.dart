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
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex;
import 'package:picakeep/foundation/pixiv_bookmark_state.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart'
    show OnlineBatchDownloadEntryBuilder;
import 'package:picakeep/pages/online_common/online_recommendation_card.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

/// 53 号计划 C5：在线搜索结果页接入「操作任务队列」的页面级测试。
///
/// 覆盖：通知出现与完成 2s + 240ms 自动消失；失败通知常驻、胶囊内无按钮且
/// 不展示详情正文；胶囊底边与底部 ActionBar 间距 ≥12dp；普通列表点击通知
/// 定位屏外条目并触发闪烁；Pixiv 瀑布流分支点击通知定位并闪烁；取消选中、
/// 换源、改查询后通知清理。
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
      tags: const <String>[],
      cover: '',
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: 600,
      height: 900,
    );

/// 可搜索的假源：`loadPage` 立即返回固定条目，并记录每次请求。
class _SourceFixture {
  _SourceFixture({
    required this.key,
    required this.name,
    this.items = const <BaseComic>[],
  });

  final String key;
  final String name;
  List<BaseComic> items;
  final List<({String keyword, int page, String option})> requests =
      <({String keyword, int page, String option})>[];

  late final ComicSource source = ComicSource.named(
    key: key,
    name: name,
    data: const <String, dynamic>{'token': 'fixture'},
    searchPageData: SearchPageData(
      defaultOption: '',
      loadPage: (keyword, page, option) async {
        requests.add((keyword: keyword, page: page, option: option));
        return Res<List<BaseComic>>(
          List<BaseComic>.of(items),
          subData: 1, // 单页即可滚动，避免连续模式自动续页。
        );
      },
    ),
    comicPageBuilder: (comic) => Scaffold(body: Text('detail-${comic.id}')),
  );
}

BatchDownloadEntry _entryFor(BaseComic comic, String key) => BatchDownloadEntry(
      key: key,
      title: comic.title,
      enqueue: () async => const Res<bool>(true),
    );

Finder _queueSlots() => find.byWidgetPredicate((widget) {
      final key = widget.key;
      return key is ValueKey<String> &&
          key.value.startsWith('operation-queue-icon-slot-');
    });

Finder _highlightSurface() =>
    find.byKey(const ValueKey('operation-queue-highlight-surface'));

/// 点击通知后的定位/闪烁是异步滚动 + 动画，按 100ms 步进驱动并记录是否看到
/// 高亮层（2.4s 内任意一帧出现即算起播）。
Future<bool> _driveReveal(WidgetTester tester, {int steps = 40}) async {
  var sawFlash = false;
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    if (_highlightSurface().evaluate().isNotEmpty) sawFlash = true;
  }
  return sawFlash;
}

/// 点击当前胶囊最后一个图标位（任务按插入顺序排列，最后一条即最近选中的
/// 目标）。调用前必须已有多条任务，否则单条模式没有图标位 key。
Future<void> _tapLatestQueueSlot(WidgetTester tester) async {
  final slots = _queueSlots().evaluate().toList();
  expect(slots, isNotEmpty, reason: '多选后胶囊应出现图标位');
  final lastId = (slots.last.widget.key! as ValueKey<String>)
      .value
      .replaceFirst('operation-queue-icon-slot-', '');
  await tester.tap(find.byKey(ValueKey('operation-queue-icon-slot-$lastId')));
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late List<ComicSource> originalSources;
  late List<String> originalSettings;
  final originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    temp = await Directory.systemTemp.createTemp('pk-online-search-queue-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: '${temp.path}/data');
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setTagTranslationsForTesting(<String, Map<String, String>>{}, ready: true);
    PixivBookmarkStateStore.shared.clear();
    originalSources = List<ComicSource>.of(ComicSource.sources);
    originalSettings = List<String>.of(appdata.settings);
    // 57 计划：页面测试显式打开计数行 / 单条文案（出厂默认关），保持既有文案断言。
    appdata.settings[227] = '1';
    appdata.settings[228] = '1';
    appdata.searchHistory.clear();
    appdata.blockingKeyword.clear();
    appdata.settings[25] = '0'; // 连续模式：普通列表 / 瀑布流走懒加载分支。
    appdata.settings[64] = '0'; // 页控件放底部，避免窄屏侧栏干扰列表宽度。
    appdata.settings[83] = '1'; // 隐藏被屏蔽条目，不产生不定高占位。
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    appdata.searchHistory.clear();
    resetTagTranslationsForTesting();
  });

  void useSources(List<ComicSource> sources) {
    ComicSource.sources
      ..clear()
      ..addAll(sources);
  }

  Future<void> pumpPage(
    WidgetTester tester,
    ComicSource source, {
    OnlineBatchDownloadEntryBuilder? builder,
  }) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: OnlineSearchResultPage(
        source: source,
        keyword: 'kw',
        option: '',
        batchDownloadEntryBuilder: builder ??
            (context, selectedSource, comic, key) async =>
                _entryFor(comic, key),
      ),
    ));
    // 首帧 + loadPage 的异步结果各推进一拍；不使用 pumpAndSettle，
    // 以免某用例故意挂起的准备 Future 让页面永远有等待动画。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('通知出现：准备完成后 2s + 240ms 自动消失', (tester) async {
    final fixture = _SourceFixture(
      key: 'alpha',
      name: 'Alpha',
      items: <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')],
    );
    useSources(<ComicSource>[fixture.source]);
    await pumpPage(tester, fixture.source);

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
    final fixture = _SourceFixture(
      key: 'alpha',
      name: 'Alpha',
      items: <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')],
    );
    useSources(<ComicSource>[fixture.source]);
    await pumpPage(
      tester,
      fixture.source,
      builder: (context, selectedSource, comic, key) async {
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
    expect(
      find.descendant(
        of: find.byType(OperationQueueCapsule),
        matching: find.textContaining('读取作品信息失败'),
      ),
      findsNothing,
      reason: '胶囊内不得出现失败详情正文',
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

  testWidgets('胶囊底边与底部 ActionBar 顶边间距 ≥12dp', (tester) async {
    final fixture = _SourceFixture(
      key: 'alpha',
      name: 'Alpha',
      items: <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')],
    );
    useSources(<ComicSource>[fixture.source]);
    await pumpPage(
      tester,
      fixture.source,
      builder: (context, selectedSource, comic, key) async {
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

  testWidgets('普通列表：点击通知图标定位到屏外条目', (tester) async {
    final fixture = _SourceFixture(
      key: 'alpha',
      name: 'Alpha',
      items: <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')],
    );
    useSources(<ComicSource>[fixture.source]);
    // 首项与目标都保持「准备中」，使两条任务常驻，图标位不会在翻选过程中
    // 因为完成项 2s 到期而退场（否则胶囊会退回单条模式、没有图标位 key）。
    await pumpPage(
      tester,
      fixture.source,
      builder: (context, selectedSource, comic, key) async {
        if (comic.id == '0' || comic.id == '20') {
          return Completer<BatchDownloadEntry?>().future;
        }
        return _entryFor(comic, key);
      },
    );

    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final scrollable = tester.state<ScrollableState>(find
        .descendant(
            of: find.byType(ListView), matching: find.byType(Scrollable))
        .first);
    scrollable.position.jumpTo(3000);
    await tester.pump();
    expect(find.text('作品 20'), findsOneWidget, reason: '跳转后目标条目应已构建');
    await tester.longPress(find.text('作品 20'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 回到顶部后点击通知图标位（目标此时在屏幕外）。
    scrollable.position.jumpTo(0);
    await tester.pump();
    expect(find.byKey(const ValueKey('online-search-alpha-20')), findsNothing,
        reason: '回到顶部后目标应在懒加载窗口外、尚未构建');
    await _tapLatestQueueSlot(tester);
    final toast = tester.widget<Text>(
        find.byKey(const ValueKey('operation-queue-light-toast-text')));
    expect(toast.data, contains('作品 20'), reason: '点击通知先弹对应条目的轻提示');

    // `revealLazyItem` 内含 220ms 动画与两次微调，按帧推进。
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    final itemFinder = find.byKey(const ValueKey('online-search-alpha-20'));
    expect(itemFinder, findsOneWidget, reason: '屏外目标必须被懒构建');
    final itemRect = tester.getRect(itemFinder);
    final viewportRect = tester.getRect(find.byType(ListView));
    expect(itemRect.top, lessThan(viewportRect.bottom), reason: '定位后目标必须进入视口');
    expect(itemRect.bottom, greaterThan(viewportRect.top));
    expect(tester.takeException(), isNull);
  });

  // 普通列表与 Pixiv 分支同口径：目标 GlobalKey 必须挂在 item 树内。分两轮
  // 点击，验证 2.4s 闪烁结束后再次点击仍可复现（不是一次性动画）。
  testWidgets('普通列表：点击通知图标触发呼吸闪烁', (tester) async {
    final fixture = _SourceFixture(
      key: 'alpha',
      name: 'Alpha',
      items: <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')],
    );
    useSources(<ComicSource>[fixture.source]);
    await pumpPage(
      tester,
      fixture.source,
      builder: (context, selectedSource, comic, key) async {
        if (comic.id == '0' || comic.id == '20') {
          return Completer<BatchDownloadEntry?>().future;
        }
        return _entryFor(comic, key);
      },
    );
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final scrollable = tester.state<ScrollableState>(find
        .descendant(
            of: find.byType(ListView), matching: find.byType(Scrollable))
        .first);
    scrollable.position.jumpTo(3000);
    await tester.pump();
    await tester.longPress(find.text('作品 20'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    scrollable.position.jumpTo(0);
    await tester.pump();
    await _tapLatestQueueSlot(tester);

    final sawFlash = await _driveReveal(tester);
    expect(sawFlash, isTrue, reason: '定位完成后目标卡必须呼吸闪烁两下');
    final itemFinder = find.byKey(const ValueKey('online-search-alpha-20'));
    expect(itemFinder, findsOneWidget, reason: '定位后目标条目必须被懒构建');
    final highlightFinder = find.descendant(
      of: itemFinder,
      matching: find.byType(OperationQueueItemHighlight),
    );
    expect(highlightFinder, findsOneWidget,
        reason: '普通列表条目必须在 item 树内挂 OperationQueueItemHighlight');
    final highlight =
        tester.widget<OperationQueueItemHighlight>(highlightFinder);
    final targetGlobalKey = highlight.key;
    expect(targetGlobalKey, isA<GlobalKey>(),
        reason: '目标 GlobalKey 必须真的挂到条目树内');
    expect((targetGlobalKey! as GlobalKey).currentContext, isNotNull,
        reason: 'isBuilt 等价断言——GlobalKey.currentContext 非空');

    // `_driveReveal` 已推进 4s，2.4s 两波闪烁必须已退场；再点一次可复现。
    expect(_highlightSurface(), findsNothing,
        reason: '2.4s 闪烁结束后高亮表面必须退场');
    await _tapLatestQueueSlot(tester);
    final sawSecondFlash = await _driveReveal(tester);
    expect(sawSecondFlash, isTrue, reason: '第二轮点击仍必须复现闪烁');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Pixiv 瀑布流：点击通知定位到屏外条目并触发闪烁', (tester) async {
    final fixture = _SourceFixture(
      key: 'pixiv',
      name: 'Pixiv',
      items: <BaseComic>[for (var i = 0; i < 20; i++) _pixiv('$i')],
    );
    useSources(<ComicSource>[fixture.source]);
    // 首项与目标都保持准备中，确保两条图标位在整段滚动/回顶期间都在场。
    await pumpPage(
      tester,
      fixture.source,
      builder: (context, selectedSource, comic, key) async {
        if (comic.id == '0' || comic.id == '12') {
          return Completer<BatchDownloadEntry?>().future;
        }
        return _entryFor(comic, key);
      },
    );
    expect(find.byType(OnlineRecommendationCard), findsWidgets);

    await tester.longPress(find.byKey(const ValueKey('pixiv-search-item-0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final scrollView = find.byType(CustomScrollView);
    final scrollable = tester.state<ScrollableState>(find
        .descendant(of: scrollView, matching: find.byType(Scrollable))
        .first);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('pixiv-search-item-12')),
      360,
      scrollable: find
          .descendant(of: scrollView, matching: find.byType(Scrollable))
          .first,
    );
    // `scrollUntilVisible` 默认把目标贴到视口顶部；往回滚一点让目标落到可命中
    // 区域再长按（与探索页瀑布流用例同款做法）。
    scrollable.position.jumpTo(
      (scrollable.position.pixels - 300)
          .clamp(0, scrollable.position.maxScrollExtent),
    );
    await tester.pump();
    await tester.longPress(find.byKey(const ValueKey('pixiv-search-item-12')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    scrollable.position.jumpTo(0);
    await tester.pump();
    expect(find.byKey(const ValueKey('pixiv-search-item-12')), findsNothing,
        reason: '回到顶部后目标应在瀑布流懒构建窗口外');
    await _tapLatestQueueSlot(tester);
    final toast = tester.widget<Text>(
        find.byKey(const ValueKey('operation-queue-light-toast-text')));
    expect(toast.data, contains('作品 12'), reason: '点击通知先弹对应条目的轻提示');

    final sawFlash = await _driveReveal(tester, steps: 40);
    expect(sawFlash, isTrue, reason: '瀑布流估算 + 微调后目标构建并起播闪烁');

    final cardFinder = find.byKey(const ValueKey('pixiv-search-item-12'));
    expect(cardFinder, findsOneWidget, reason: '目标卡片必须进入构建窗口');
    final highlightFinder = find.ancestor(
      of: cardFinder,
      matching: find.byType(OperationQueueItemHighlight),
    );
    expect(highlightFinder, findsOneWidget);
    final highlight =
        tester.widget<OperationQueueItemHighlight>(highlightFinder);
    final targetGlobalKey = highlight.key;
    expect(targetGlobalKey, isA<GlobalKey>(),
        reason: 'M3：目标 GlobalKey 必须真的挂到条目树内');
    expect((targetGlobalKey! as GlobalKey).currentContext, isNotNull,
        reason: 'M3：isBuilt 等价断言——GlobalKey.currentContext 非空');

    final cardRect = tester.getRect(cardFinder);
    final viewportRect = tester.getRect(scrollView);
    expect(cardRect.bottom, greaterThanOrEqualTo(viewportRect.top));
    expect(cardRect.top, lessThanOrEqualTo(viewportRect.bottom),
        reason: '瀑布流不承诺像素级，但目标必须进入视口');
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消选中后通知清理', (tester) async {
    final fixture = _SourceFixture(
      key: 'alpha',
      name: 'Alpha',
      items: <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')],
    );
    useSources(<ComicSource>[fixture.source]);
    await pumpPage(
      tester,
      fixture.source,
      builder: (context, selectedSource, comic, key) async {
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

  testWidgets('换源后通知清理', (tester) async {
    final alpha = _SourceFixture(
      key: 'alpha',
      name: 'Alpha',
      items: <BaseComic>[for (var i = 0; i < 10; i++) _Comic('$i')],
    );
    final beta = _SourceFixture(
      key: 'beta',
      name: 'Beta',
      items: <BaseComic>[for (var i = 0; i < 10; i++) _Comic('b$i')],
    );
    useSources(<ComicSource>[alpha.source, beta.source]);
    await pumpPage(
      tester,
      alpha.source,
      builder: (context, selectedSource, comic, key) async {
        if (comic.id == '0') return Completer<BatchDownloadEntry?>().future;
        return _entryFor(comic, key);
      },
    );
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(OperationQueueCapsule), findsOneWidget);

    await tester.tap(find.byTooltip('切换源'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Beta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(beta.requests, isNotEmpty, reason: '切源后应使用新源重新搜索');
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: '换源走 `_clearBatchSelection`，队列必须随之清理');
    expect(tester.takeException(), isNull);
  });

  testWidgets('改查询后通知清理', (tester) async {
    final fixture = _SourceFixture(
      key: 'alpha',
      name: 'Alpha',
      items: <BaseComic>[for (var i = 0; i < 40; i++) _Comic('$i')],
    );
    useSources(<ComicSource>[fixture.source]);
    await pumpPage(
      tester,
      fixture.source,
      builder: (context, selectedSource, comic, key) async {
        if (comic.id == '0') return Completer<BatchDownloadEntry?>().future;
        return _entryFor(comic, key);
      },
    );
    await tester.longPress(find.text('作品 0'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(OperationQueueCapsule), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'new keyword');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(fixture.requests.length, greaterThanOrEqualTo(2),
        reason: '提交新关键词应重新发起搜索');
    expect(fixture.requests.last.keyword, 'new keyword');
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: '提交新查询前 `_clearBatchSelection` 必须清理旧查询的通知');
    expect(tester.takeException(), isNull);
  });
}
