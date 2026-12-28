import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/layout.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_network_favorite_owners.dart'
    show synchronizeNetworkFavoriteCoverOwners;
import 'package:picakeep/foundation/download_export/download_export_page.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex;
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';
import 'support/cover_lifecycle_fixture.dart';

/// 53 号计划 C2/D3/D4 网络收藏页接入：
/// 通知出现/完成消失/失败常驻、点击通知定位并闪烁、底栏间距几何断言，
/// 以及六源网格 + Pixiv 瀑布流两个定位分支。
class _Paths extends PathProviderPlatform {
  _Paths(this.path);

  final String path;

  @override
  Future<String?> getApplicationCachePath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _OfflineClient();
}

class _OfflineClient implements HttpClient {
  @override
  set autoUncompress(bool value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      throw const SocketException('Offline cover fixture');

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network call: ${invocation.memberName}');
}

class _BatchFixture {
  _BatchFixture({required this.items, this.sourceKey = 'jm'}) {
    source = ComicSource.named(
      key: sourceKey,
      name: '批量下载测试源',
      data: {'token': 'offline-account', 'userId': '99'},
      favoriteData: FavoriteData(
        key: sourceKey,
        title: '平台收藏',
        loadComic: (page, [folder]) async =>
            Res<List<BaseComic>>(List<BaseComic>.of(items), subData: 1),
      ),
    );
  }

  final List<BaseComic> items;
  final String sourceKey;
  late final ComicSource source;
  final cancelIds = <String>{};
  String? pendingComicId;
  Completer<BatchDownloadEntry?>? pendingEntry;

  BatchDownloadEntry _entry(BaseComic comic, String key) => BatchDownloadEntry(
        key: key,
        title: comic.title,
        enqueue: () async => const Res(true),
      );

  Future<BatchDownloadEntry?> _buildEntry(
    BuildContext context,
    ComicSource source,
    BaseComic comic,
    String? folderId,
    String key,
  ) async {
    if (cancelIds.contains(comic.id)) return null;
    if (comic.id == pendingComicId) return pendingEntry!.future;
    return _entry(comic, key);
  }
}

JmComicBrief _comic(String id) => JmComicBrief(
      id: id,
      title: '批量作品$id',
      author: '作者$id',
      coverUrl: 'https://offline.invalid/$id.png',
      tags: const [],
    );

PixivComicBrief _pixiv(String id) => PixivComicBrief(
      id: id,
      title: '瀑布作品$id',
      cover: 'https://offline.invalid/$id.jpg',
      author: '作者$id',
      tags: const [],
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: 800,
      height: 1200,
    );

Finder _queueSlot(String id) =>
    find.byKey(ValueKey('operation-queue-icon-slot-$id'));

Finder _queueSlots() => find.byWidgetPredicate((widget) {
      final key = widget.key;
      return key is ValueKey<String> &&
          key.value.startsWith('operation-queue-icon-slot-');
    });

Finder _highlightSurface() =>
    find.byKey(const ValueKey('operation-queue-highlight-surface'));

/// 点击通知后的定位/闪烁是异步滚动 + 动画，按 100ms 步进驱动并记录是否看到
/// 高亮层（2.4s 内任意一帧出现即算起播）。
Future<bool> _driveReveal(WidgetTester tester, {int steps = 30}) async {
  var sawFlash = false;
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    if (_highlightSurface().evaluate().isNotEmpty) sawFlash = true;
  }
  return sawFlash;
}

Future<void> _pumpPage(WidgetTester tester, _BatchFixture fixture) async {
  tester.view.physicalSize = const Size(430, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  ComicSource.sources
    ..clear()
    ..add(fixture.source);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: NetworkFavoriteWidget(
        source: fixture.source,
        onExitSource: () {},
        batchEntryBuilder: fixture._buildEntry,
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  late Directory temp;
  late List<String> settings;
  late List<ComicSource> sources;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    temp = await Directory.systemTemp.createTemp('pk-network-queue-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
  });

  tearDownAll(() async {
    HistoryManager().dispose();
    await LocalFavoritesManager().dispose();
    await synchronizeNetworkFavoriteCoverOwners(dataRoot: App.dataPath);
    final ledger = File('${App.dataPath}/cover_lifecycle/ledger.db');
    if (await ledger.exists()) await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  setUp(() {
    settings = List<String>.of(appdata.settings);
    // 57 计划：页面测试显式打开计数行 / 单条文案（出厂默认关），保持既有文案断言。
    appdata.settings[227] = '1';
    appdata.settings[228] = '1';
    if (appdata.settings.length <= comicTileDisplayConfigSettingIndex) {
      appdata.settings.addAll(List<String>.filled(32, ''));
    }
    sources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings[44] = '0,1.0';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
    HttpOverrides.global = _OfflineHttp();
  });

  tearDown(() {
    HttpOverrides.global = savedHttp;
    appdata.settings
      ..clear()
      ..addAll(settings);
    ComicSource.sources
      ..clear()
      ..addAll(sources);
  });

  testWidgets('完成通知：准备出现、2s 后自动消失', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1')]);
    await _pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    expect(
      find.byKey(const ValueKey('operation-queue-single-text')),
      findsOneWidget,
      reason: '单条只显示文案，不显示计数行',
    );
    expect(find.byKey(const ValueKey('operation-queue-counts')), findsNothing);

    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.byType(OperationQueueCapsule), findsOneWidget,
        reason: '完成项在 2s 保留期内仍可见');
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: '完成项 2s + 240ms 退场后自动消失，不留常驻通知');
    expect(tester.takeException(), isNull);
  });

  testWidgets('失败通知常驻，胶囊内无按钮且不展示详情正文', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1')])..cancelIds.add('1');
    await _pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(OperationQueueCapsule),
        matching: find.byIcon(Icons.error_outline),
      ),
      findsOneWidget,
      reason: '失败只用红色图标表达，不改变胶囊底色',
    );
    // 拍板：失败项没有任何按钮，重试 = 取消选中再重新选中。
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
    final title = tester
        .widget<Text>(find.byKey(const ValueKey('operation-queue-single-text')))
        .data;
    expect(title, '批量作品1', reason: '胶囊正文只放条目标题');

    await tester.pump(const Duration(seconds: 30));
    expect(find.byType(OperationQueueCapsule), findsOneWidget,
        reason: '失败项不自动消失（常驻）');

    // 点击失败条目：轻提示补充失败原因（胶囊本体仍无详情）。
    await tester.tap(find.byType(OperationQueueCapsule));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final toastText = tester
        .widget<Text>(
            find.byKey(const ValueKey('operation-queue-light-toast-text')))
        .data;
    expect(toastText, contains('读取作品信息失败'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消选中即清理对应通知（失败项退场）', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1')])..cancelIds.add('1');
    await _pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(OperationQueueCapsule), findsOneWidget);

    await tester.tap(find.byType(DownloadedComicTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: '反选后目标已不在多选内，对应通知（含失败项）必须退场');
    expect(tester.takeException(), isNull);
  });

  testWidgets('导出清单前置：完成通知后进入字段配置页', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1')]);
    await _pumpPage(tester, fixture);
    await tester.longPress(find.byType(DownloadedComicTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 先让准备阶段的完成通知退场，保证导出任务出现时是单条模式（否则两条
    // 任务会切成图标位 + 计数行，看不到单条完成文案）。
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OperationQueueCapsule), findsNothing);

    // 底栏导出入口（icon-only，语义由 tooltip 提供）。导出链路里面有真实的
    // SharedPreferences 异步调用，fake async 的 pump 推不动平台 channel，
    // 需要 runAsync 让真实事件循环跑几拍（与 `favorite_export_entries_test`
    // 的 `_until/_flush` 同款做法）。
    await tester.tap(find.byTooltip('导出清单'));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
      if (find
          .byType(DownloadExportFieldConfigPage, skipOffstage: false)
          .evaluate()
          .isNotEmpty) {
        break;
      }
    }

    // 完成通知与字段页同帧出现：完成项保留 2s，失败则常驻（本用例走成功路径）。
    // 字段页是 opaque 路由，压在其下的收藏页会被 Overlay 标为 offstage，因此
    // 用 skipOffstage:false 断言底层队列通知的文案仍处在树中。
    expect(
      find.text('导出清单已准备', skipOffstage: false),
      findsOneWidget,
      reason: '进入导出字段页之前必须先完成「导出清单已准备」通知',
    );
    expect(
      find.text('导出清单准备失败', skipOffstage: false),
      findsNothing,
      reason: '本用例的准备链路不应失败',
    );
    expect(find.byType(DownloadExportFieldConfigPage, skipOffstage: false),
        findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('导出清单已准备', skipOffstage: false), findsNothing,
        reason: '完成通知 2s + 240ms 后退场');
  });

  testWidgets('胶囊底边与 BatchDownloadActionBar 顶边间距 ≥12dp', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1')])
      ..pendingComicId = '1'
      ..pendingEntry = Completer<BatchDownloadEntry?>();
    await _pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 等待项的轨道动画是循环的，这里不能用 pumpAndSettle。
    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    final capsuleRect = tester
        .getRect(find.byKey(const ValueKey('operation-queue-capsule-surface')));
    final actionBarRect = tester.getRect(find.byType(BatchDownloadActionBar));
    final gap = actionBarRect.top - capsuleRect.bottom;
    expect(gap, greaterThanOrEqualTo(12),
        reason: '胶囊不得压住底栏按钮（位置规则：底栏上方 12~16dp）');
    expect(gap, lessThanOrEqualTo(16));
    expect(capsuleRect.bottom, lessThan(actionBarRect.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('六源网格：点击通知图标定位到屏外条目并触发闪烁', (tester) async {
    final fixture =
        _BatchFixture(items: [for (var i = 0; i < 40; i++) _comic('$i')]);
    await _pumpPage(tester, fixture);

    // 选中首项（建立第一条准备通知）。
    await tester.longPress(find.byType(DownloadedComicTile).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 滚动到第 20 项并选中（模拟「用户在多选时翻到很远的位置」）。
    final scrollable = tester.state<ScrollableState>(find.descendant(
      of: find.byType(GridView),
      matching: find.byType(Scrollable),
    ));
    final itemExtent = SliverGridDelegateWithComics().resolveMetrics(
      tester.getSize(find.byType(GridView)).width - 8,
    );
    expect(itemExtent.crossAxisCount, 1);
    scrollable.position.jumpTo(20 * itemExtent.mainAxisStride - 300);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('network-favorite-item:jm:20')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 回到顶部后点击通知图标位（此时目标在屏幕外）。
    scrollable.position.jumpTo(0);
    await tester.pump();
    final slots = _queueSlots();
    expect(slots, findsWidgets);
    final slotWidgets = slots.evaluate().toList();
    final lastId = (slotWidgets.last.widget.key! as ValueKey<String>)
        .value
        .replaceFirst('operation-queue-icon-slot-', '');
    await tester.tap(_queueSlot(lastId));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('operation-queue-light-toast-text')),
      findsOneWidget,
      reason: '点击通知先弹轻提示（2.6s 内可见）',
    );

    final sawFlash = await _driveReveal(tester);
    expect(sawFlash, isTrue, reason: '定位完成后目标卡必须呼吸闪烁两下');

    final itemRect = tester
        .getRect(find.byKey(const ValueKey('network-favorite-item:jm:20')));
    final viewportRect = tester.getRect(find.byType(GridView));
    expect(itemRect.top, greaterThanOrEqualTo(viewportRect.top));
    expect(itemRect.bottom, lessThanOrEqualTo(viewportRect.bottom),
        reason: '目标条目必须落在视口内');
    final expectedTop =
        viewportRect.top + (viewportRect.height - itemRect.height) * 0.32;
    expect(itemRect.top, closeTo(expectedTop, 4),
        reason: 'ensureVisible alignment=.32（视口剩余空间口径）');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Pixiv 瀑布流：点击通知图标定位到屏外条目并触发闪烁', (tester) async {
    final fixture = _BatchFixture(
      sourceKey: 'pixiv',
      items: [for (var i = 0; i < 20; i++) _pixiv('$i')],
    );
    await _pumpPage(tester, fixture);
    expect(find.byType(OnlineWaterfallCard), findsWidgets);

    await tester.longPress(find.byType(OnlineWaterfallCard).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final scrollable = tester.state<ScrollableState>(find.descendant(
      of: find.byKey(const ValueKey('pixiv-network-favorites-waterfall')),
      matching: find.byType(Scrollable),
    ));
    scrollable.position.jumpTo(1400);
    await tester.pump();
    final targetCard = find.byKey(const ValueKey('pixiv-favorite-item-10'));
    expect(targetCard, findsOneWidget, reason: 'jumpTo 后第 11 项应已构建');
    await tester.tap(targetCard);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    scrollable.position.jumpTo(0);
    await tester.pump();
    final slots = _queueSlots();
    expect(slots, findsWidgets);
    final lastId = (slots.evaluate().last.widget.key! as ValueKey<String>)
        .value
        .replaceFirst('operation-queue-icon-slot-', '');
    await tester.tap(_queueSlot(lastId));
    await tester.pump();

    final sawFlash = await _driveReveal(tester, steps: 40);
    expect(sawFlash, isTrue, reason: '瀑布流估算 + 微调后目标构建并起播闪烁');
    final cardRect =
        tester.getRect(find.byKey(const ValueKey('pixiv-favorite-item-10')));
    final viewportRect = tester.getRect(
        find.byKey(const ValueKey('pixiv-network-favorites-waterfall')));
    expect(cardRect.bottom, greaterThanOrEqualTo(viewportRect.top));
    expect(cardRect.top, lessThanOrEqualTo(viewportRect.bottom),
        reason: '目标卡片必须进入视口（不承诺像素级对齐）');
    expect(tester.takeException(), isNull);
  });
}
