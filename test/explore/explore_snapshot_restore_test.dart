/// 探索页快照**恢复路径**（021 读侧 + 023 收口）的回归。
///
/// 019 只落了写侧：用户选「重启后仍保持」后重启仍会重新请求一次网络。这里压的是
/// 读侧的契约：
///
/// 1. 档位 `'2'` + 快照**摘要相符** ⇒ **首次加载不发列表网络请求**，直接渲染快照内容；
/// 2. `meta.contextDigest` 与当前源不一致 ⇒ 快照作废，照常走网络；
/// 3. 档位 `'1'`（会话内保持）⇒ 即使盘上有快照也不读（该档位不跨重启）；
/// 4. **023**：恢复出来的列表要能继续翻页（`nextHandle` 重铸），拿不到可用句柄时
///    页尾必须出现「从头刷新」而不是静默死按钮；下拉刷新**不得**读回页面自己刚写的
///    快照（缺陷 B）；老快照按版本号判废。
///
/// 「重启」在测试里的等价物是**新建一个 `ExplorePage`**（新 `_ExploreFeedState`
/// 实例，`_restoreAttempted` 归零），同时数据目录里留着上个进程写的快照文件 ——
/// 这正是真实冷启动时读侧的处境。
///
/// 三处接缝，走错会假失败或根本跑不完：
/// * `ExploreSnapshotStore.instance` 落 `App.dataPath`，所以测试必须用**同一个**
///   instance 读写、并在 `setUp` 里清基目录；换成 `forTesting` 等于读侧看不到。
/// * **所有真实文件 I/O 必须包在 `tester.runAsync` 里**：`testWidgets` 的
///   fake-async 区不会等到真正的磁盘 I/O 完成，裸 `await store.save(...)` 会挂到
///   测试超时（实测：整文件 10 分钟不返回）。生产代码里那次 `store.load` 是普通
///   `async`，在真机上正常，只有在测试里才需要这样包 —— 因此断言的计时也必须
///   让恢复分支真正跑完，见 [pumpUntil]。
/// * 探索页（pixiv 榜单的浮动布局动画）**不会**进 `pumpAndSettle` 的静默态，
///   一律用有界 `pump` 推进；用 `pumpAndSettle` 会直接挂到测试超时。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/explore/explore_selection_state.dart';
import 'package:picakeep/foundation/explore/explore_snapshot_store.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/pages/explore/explore_page.dart';
import 'package:picakeep/pages/explore/explore_route_scope.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

class _Provider implements ExploreProvider {
  _Provider({
    required this.sourceKey,
    required this.title,
  });

  final String sourceKey;

  /// 网络侧返回的标题；恢复路径命中时这条内容不该出现。
  final String title;

  /// 带 `continuation` 的那次请求返回的标题（用来断言"续页真的发生"）。
  final String continuationTitle = '续页内容';

  /// 非空时首屏响应的 `nextToken` 就是它，让 `toSnapshot()` 能写出真实 `nextHandle`。
  String? nextCursor;

  /// 概览是否可用。默认 `unsupported`：让推荐入口回落到列表路径（本文件的既有
  /// 假环境）。另有一例把它置真，断言**概览入口在持久档下也不读快照**（缺陷 D）。
  bool overviewSupported = false;

  int overviewCalls = 0;

  /// 每次列表请求的入口 id：断言要能区分"哪个入口"真的打了网络。
  final List<String> comicEntryIds = <String>[];

  /// 每次列表请求带的续页句柄（首个请求应为 null）。
  final List<String?> continuationTokens = <String?>[];

  int get comicCalls => comicEntryIds.length;

  int comicCallsFor(String entryId) =>
      comicEntryIds.where((id) => id == entryId).length;

  @override
  late final ExploreSourceDescriptor descriptor = ExploreSourceDescriptor(
    sourceKey: sourceKey,
    name: '测试$sourceKey',
    requiresLogin: false,
    entries: [
      ExploreEntry(
          id: '$sourceKey.home',
          label: '主页',
          kind: ExploreSectionKind.recommend),
      ExploreEntry(
          id: '$sourceKey.ranking',
          label: '榜单',
          kind: ExploreSectionKind.ranking,
          options: const [ExploreOption(id: 'day', label: '日榜')],
          defaultOptionId: 'day'),
    ],
  );

  @override
  String get contextFingerprint => '$sourceKey-offline';

  @override
  bool get isLoggedIn => true;

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(ExploreRequest r) async {
    overviewCalls++;
    if (!overviewSupported) {
      return const ExploreFailure(
          ExploreError(ExploreErrorCode.unsupported, '分页'));
    }
    return ExploreSuccess(ExploreOverview(
      sourceKey: sourceKey,
      entryId: r.entryId,
      sections: [
        ExploreSection(
          id: 'overview',
          title: '概览分区',
          entryId: r.entryId,
          items: [_comic(id: 'ov-1', title: '概览内容')],
        ),
      ],
    ));
  }

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(ExploreRequest r) async {
    comicEntryIds.add(r.entryId);
    continuationTokens.add(r.continuation);
    if (r.continuation != null) {
      return ExploreSuccess(ExploreComicPage(
          sourceKey: sourceKey,
          entryId: r.entryId,
          items: [_comic(id: 'net-2', title: continuationTitle)]));
    }
    return ExploreSuccess(ExploreComicPage(
        sourceKey: sourceKey,
        entryId: r.entryId,
        items: [_comic(id: 'net-1', title: title)],
        nextToken: nextCursor));
  }

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
          ExploreRequest r) async =>
      const ExploreFailure(ExploreError(ExploreErrorCode.unsupported, '无目录'));
}

PixivComicBrief _comic({required String id, required String title}) =>
    PixivComicBrief(
      id: id,
      title: title,
      cover: '',
      author: '作者',
      tags: const [],
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: 600,
      height: 900,
    );

/// 快照里那一条（模拟上个进程写盘的内容）。
///
/// 目录类字段给 `null`：真实 `toSnapshot()` 在无目录入口时就是这些值。
/// [contextDigest] 必须由 [currentDigest] / [digestWithToken] **现算**，不要手写
/// 常数 —— 写死一个常数等于在测「摘要不符」这一支，而不是在测恢复。
Map<String, dynamic> _snapshotPayload({
  required String title,
  required String contextDigest,
  bool hasMore = false,
  String? nextHandle,
}) {
  return {
    'meta': {'contextDigest': contextDigest},
    'items': [_comic(id: 'snap-1', title: title).toJson()],
    'hasMore': hasMore,
    'optionId': 'day',
    'optionValues': const <String>['day'],
    'categoryKind': null,
    'categoryValue': null,
    // `_categoryKeyOf` 把 optionId 算进 categoryKey，读写两侧必须成套。
    'categoryOptionId': null,
    'categoryId': null,
    'nextHandle': nextHandle,
  };
}

const String _rankingSnapshotId = 'pixiv|pixiv.ranking|day|anon';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  final originalPaths = PathProviderPlatform.instance;
  late List<ComicSource> originalSources;
  late _Provider provider;

  /// 当前上下文下的摘要 —— 与页面读/写两侧调的是**同一个**入口
  /// （`ExploreBindings.instance.contextDigestFor`），不要另写一套拼装。
  String currentDigest([String sourceKey = 'pixiv']) =>
      ExploreBindings.instance!.contextDigestFor(sourceKey);

  /// 用临时换掉的 token 算一次摘要，专供「摘要不符」用例。
  ///
  /// **必须 `try/finally`**：用例中途若抛异常，泄漏的 token 会污染同一用例内
  /// 后续断言（`setUp` 里 `ComicSource.sources` 是整体重建的，所以不会跨用例）。
  String digestWithToken(String token, [String sourceKey = 'pixiv']) {
    final data = ComicSource.find(sourceKey)!.data;
    final before = data['token'];
    data['token'] = token;
    try {
      return currentDigest(sourceKey);
    } finally {
      data['token'] = before;
    }
  }

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_snapshot_restore_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    // Windows 上目录句柄可能还没放掉；删不掉不是本测试的失败。
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } on FileSystemException {
      // 临时目录残留交给系统清理。
    }
  });

  setUp(() async {
    // 点页签会走 `_persistPixivSelection` → `Appdata.updateSettings` →
    // `SharedPreferences`；不 mock 会以 `MissingPluginException` 直接判失败。
    SharedPreferences.setMockInitialValues(<String, Object>{});
    originalSources = List<ComicSource>.of(ComicSource.sources);
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: 'pixiv',
        name: '测试pixiv',
        data: <String, dynamic>{'token': 'token-pixiv'},
      ));
    provider = _Provider(sourceKey: 'pixiv', title: '网络内容');
    final registry = ExploreRegistry()..register(provider);
    ExploreBindings.debugSetInstance(ExploreBindings.forTesting(registry));
  });

  tearDown(() {
    ExploreBindings.debugSetInstance(null);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicyOff;
    // **页签选择会落盘到 `settings[exploreSelectionSettingIndex]`**，`appdata` 是
    // 进程级单例、跨用例存活。不重置的话，上一个用例点了「榜单」，下一个用例的
    // 探索页会直接开在榜单页签上（`_restorePixivSelection`）—— 表现是"单独跑绿、
    // 全量跑红"这种依赖执行顺序的假失败。
    if (appdata.settings.length > exploreSelectionSettingIndex) {
      appdata.settings[exploreSelectionSettingIndex] = '';
    }
  });

  /// 清基目录 + 写一份快照，全部走真实 I/O（必须 `runAsync`）。
  Future<void> seedSnapshot(WidgetTester tester, Map<String, dynamic> payload,
      {String id = _rankingSnapshotId}) async {
    await tester.runAsync(() async {
      await ExploreSnapshotStore.instance.clearAll();
      await ExploreSnapshotStore.instance.save(id, payload);
    });
  }

  /// 交替"真实异步放行 + 有界 pump"，直到 [until] 成立；轮次用尽则 expect 失败。
  ///
  /// 退出条件必须是**新状态出现**（`provider.comicCalls >= N`、某个新标题出现），
  /// **不能**是「若干轮后仍在」—— 后者只能证明用例自己跑不完，证明不了它抓得到缺陷。
  ///
  /// [minRounds] 存在的理由：判据里的 widget（比如各个 `_ExploreFeed`）在**加载中
  /// 就已经挂在树上**（`_entryWidgets` 会缓存并复用），若判据写成「某个 widget 存在」
  /// 就会在第 0 轮立即成立、把"页面还在转圈"误判成"已经稳定"。前几轮必须无条件放行
  /// 真实异步，让恢复分支里那次 `store.load` 真的跑完（旧 `pumpFeedAsync` 固定 12 轮
  /// 之所以能跑通，靠的正是这个不提前退出的副作用）。
  Future<void> pumpUntil(WidgetTester tester, bool Function() until,
      {int maxRounds = 60, int minRounds = 0}) async {
    for (var i = 0; i < maxRounds; i++) {
      if (i >= minRounds && until()) return;
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(until(), isTrue, reason: '等待条件在 $maxRounds 轮内未成立（不要靠超时失败）');
  }

  /// 条件成立后再空转若干轮，把"请求已发出"与"响应已渲染"之间的间隔走完。
  ///
  /// 计数器型判据（`comicEntryIds.contains(...)`）是在 `loadComics` **进入时**就
  /// 成立的，而条目要等响应回来才上屏；判据一成立就断言，会看到转圈或空白。
  /// 旧的 `pumpFeedAsync` 固定跑满 12 轮，靠的就是这个副作用。
  Future<void> settleRounds(WidgetTester tester, {int rounds = 8}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// 「榜单这一轮加载结束了」的判据。
  ///
  /// **必须在榜单入口上判定**：探索页挂着不只一个 `_ExploreFeed`，推荐入口那一个
  /// 也会打网络（本文件的假 provider 让概览返回 `unsupported`，推荐因此回落到列表
  /// 路径）。用 `provider.comicCalls > 0` 之类的全局计数会**在推荐那一轮就成立**，
  /// 于是 `openRanking` 提前返回、榜单还在恢复中，断言看到的全是半成品 ——
  /// 这正是"单独跑绿、全量跑红"的来源。
  ///
  /// 三个 accepted 终态（都以**榜单**为准）：①榜单这一轮走了网络（`comicEntryIds`
  /// 里出现 `pixiv.ranking`）；②榜单已经渲染出恢复出来的条目；③榜单已给出显式
  /// 出口（「加载更多」或「从头刷新」）。②③ 都不会在"还在转圈"时出现。
  bool rankingSettled() =>
      provider.comicEntryIds.contains('pixiv.ranking') ||
      find.text('快照内容').evaluate().isNotEmpty ||
      find.text('加载更多').evaluate().isNotEmpty ||
      find.text('从头刷新').evaluate().isNotEmpty;

  /// 进入探索页 → pixiv 源 → 榜单页签（榜单带选项，且走列表控制器）。
  ///
  /// 全程有界 `pump`：本页的浮动布局动画不会静默，`pumpAndSettle` 会挂死。
  ///
  /// 页面**首次挂载**放在 `runAsync` 里：`_load()` 的首次快照读取是真实磁盘 I/O，
  /// 若在 fake-async 区发起，这个 await 永远不会完成，页面会一直停在转圈
  /// （实测：`loadingSpinner=1` 且 `comicCalls=0`）。
  Future<void> openRanking(WidgetTester tester,
      {bool Function()? until, int maxRounds = 60}) async {
    // 页签选择会落盘（`settings[exploreSelectionSettingIndex]`），`appdata` 是进程
    // 级单例：不清的话本用例会直接开在上个用例选过的页签上，`openRanking` 里那次
    // 点击变成"再次点中同一页签"，什么也不发生。**先清掉**，让每个用例都从推荐
    // 页签开始、点击真的切换。
    if (appdata.settings.length > exploreSelectionSettingIndex) {
      appdata.settings[exploreSelectionSettingIndex] = '';
    }
    final observer = NaviObserver();
    await tester.runAsync(() => tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: NaviPane(
          observer: observer,
          paneItems: [
            PaneItemEntry(
                label: '探索',
                icon: Icons.explore_outlined,
                activeIcon: Icons.explore),
          ],
          paneActions: const [],
          pageBuilder: (_) => Navigator(
            observers: [observer],
            onGenerateRoute: (_) => MaterialPageRoute(
              builder: (_) => ExploreRouteScope(
                observer: observer,
                child: const ExplorePage(),
              ),
            ),
          ),
        ),
      ),
    )));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.widgetWithText(Tab, '测试pixiv'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('explore-tab-榜单')));
    await tester.pump(const Duration(milliseconds: 800));
    await pumpUntil(tester, until ?? rankingSettled, maxRounds: maxRounds);
    // 判据成立 ≠ 已经画完：再空转几轮让响应上屏（见 [settleRounds]）。
    await settleRounds(tester);
  }

  /// 用**测试自己的** registry 走一次真实铸造，拿一个可存进快照的 raw handle。
  ///
  /// 种子 handle 由另一个会话铸出，与「上个进程留下的 handle」在语义上等价：
  /// 新会话重铸时不校验旧 sessionId（`_Base64ContinuationCodec.decode` 只把它
  /// 当普通字段读入）。整个「跨重启重铸」方案就建立在这条性质上。
  String seedRawHandle({String cursor = 'cursor-2'}) {
    final registry = ExploreRegistry()..register(provider);
    final sid = registry.createSession();
    final raw = registry.mintContinuation(
      sessionId: sid,
      sourceKey: 'pixiv',
      entryId: 'pixiv.ranking',
      optionId: 'day',
      category: null,
      cursor: cursor,
    );
    expect(raw, isNotNull, reason: '测试自己没有铸出种子句柄，后续断言无意义');
    return raw!;
  }

  testWidgets('档位 2：榜单快照直接渲染，不再为该入口打网络请求', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    await seedSnapshot(tester,
        _snapshotPayload(title: '快照内容', contextDigest: currentDigest()));

    await openRanking(tester);

    expect(find.text('快照内容'), findsOneWidget,
        reason: '恢复路径命中时应直接渲染快照里的条目');
    expect(provider.comicCallsFor('pixiv.ranking'), 0,
        reason: '命中快照就不得再为榜单打一次网络请求（019 之后仍会打，是本次修的问题）');
    expect(tester.takeException(), isNull);
  });

  testWidgets('档位 2：摘要不符的快照作废，回落到网络', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    // 「账号/配置变过」在测试里的等价物是**摘要变了**：线上那一侧由 token /
    // name / settings 决定，这里用另一个 token 算出真实的"另一份摘要"。
    await seedSnapshot(
        tester,
        _snapshotPayload(
            title: '快照内容',
            contextDigest: digestWithToken('token-别的账号')));

    await openRanking(tester);

    expect(provider.comicCallsFor('pixiv.ranking'), greaterThan(0),
        reason: '摘要不符（换过账号/站点/启用态）时必须重拉，不能拿陈旧快照顶上');
    expect(find.text('网络内容'), findsOneWidget);
    expect(find.text('快照内容'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('档位 1：盘上有快照也不读（该档位不跨重启）', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicySession;
    await seedSnapshot(tester,
        _snapshotPayload(title: '快照内容', contextDigest: currentDigest()));

    await openRanking(tester);

    expect(provider.comicCallsFor('pixiv.ranking'), greaterThan(0),
        reason: '会话内保持的契约是"应用运行期间保持"，跨重启必须重拉');
    expect(find.text('网络内容'), findsOneWidget);
    expect(find.text('快照内容'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('档位 2：恢复之后的刷新仍走网络（恢复只限首次）', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    await seedSnapshot(tester,
        _snapshotPayload(title: '快照内容', contextDigest: currentDigest()));

    await openRanking(tester);
    expect(provider.comicCallsFor('pixiv.ranking'), 0,
        reason: '首次加载命中快照（榜单入口零网络）');

    // 下拉刷新：必须重新请求，而不是又读一次快照。
    // pixiv 榜单走 `_recommendList`（`CustomScrollView`），不是 `ListView`。
    await tester.fling(
        find.byType(CustomScrollView).first, const Offset(0, 320), 1200);
    await tester.pump(const Duration(milliseconds: 200));
    await pumpUntil(tester, () => provider.comicCallsFor('pixiv.ranking') > 0);

    expect(provider.comicCallsFor('pixiv.ranking'), greaterThan(0),
        reason: '刷新是用户显式要新数据（`_restoreAttempted` 已置位，不得再读快照）');
    expect(find.text('网络内容'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // ── 023：缺陷 A（恢复后续页）─────────────────────────────────────────────

  testWidgets('023/1：恢复后点「加载更多」真的续页（带 continuation 的请求）',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    await seedSnapshot(
        tester,
        _snapshotPayload(
          title: '快照内容',
          contextDigest: currentDigest(),
          hasMore: true,
          nextHandle: seedRawHandle(),
        ));

    await openRanking(tester);
    expect(find.text('快照内容'), findsOneWidget);
    expect(provider.comicCallsFor('pixiv.ranking'), 0,
        reason: '命中快照的首次加载不得为榜单发任何列表请求');

    await tester.tap(find.text('加载更多'));
    await pumpUntil(
        tester, () => find.text(provider.continuationTitle).evaluate().isNotEmpty);

    expect(provider.comicCallsFor('pixiv.ranking'), 1,
        reason: '续页请求应当恰好发出一次');
    expect(provider.continuationTokens.last, isNotNull,
        reason: '续页请求必须带上重铸出的续页句柄');
    expect(find.text(provider.continuationTitle), findsOneWidget,
        reason: '续页回来的条目要真的追加进列表');
    expect(find.text('快照内容'), findsOneWidget,
        reason: '续页是追加，不该把恢复出来的条目冲掉');
    expect(tester.takeException(), isNull);
  });

  testWidgets('023/2a：快照里的句柄结构不合法 → 首帧即「从头刷新」，不出现死按钮',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    await seedSnapshot(
        tester,
        _snapshotPayload(
          title: '快照内容',
          contextDigest: currentDigest(),
          hasMore: true,
          // 合法 base64、但不是 JSON —— 重铸必失败。
          nextHandle: base64Url.encode(utf8.encode('not-a-token')),
        ));

    await openRanking(tester);

    expect(find.text('从头刷新'), findsOneWidget,
        reason: '拿不到可用句柄时必须显式给出口，而不是渲染一个点了没反应的按钮');
    expect(find.text('加载更多'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('023/2b：快照 hasMore=true 却完全不含 nextHandle → 出现「从头刷新」且 moreError 非空',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    await seedSnapshot(
        tester,
        _snapshotPayload(
          title: '快照内容',
          contextDigest: currentDigest(),
          hasMore: true,
          // 关键：**不给** nextHandle。B1 点名的场景 —— 旧实现里它会静默退回缺陷 A。
          nextHandle: null,
        ));

    await openRanking(tester);

    expect(find.text('快照内容'), findsOneWidget,
        reason: '快照内容本身仍然是可用的，不该整页作废');

    // 若页尾还渲染着「加载更多」，就真的点一下 —— 这条路正是缺陷 A 的现场
    // （旧实现里点下去什么也不会发生）。一步走实施后它首帧就该是「从头刷新」，
    // 那次点击自然跳过；两种形态都断言同一个终态。
    if (find.text('加载更多').evaluate().isNotEmpty) {
      await tester.tap(find.text('加载更多'));
      await settleRounds(tester);
    }

    expect(find.text('从头刷新'), findsOneWidget,
        reason: '能翻却没有句柄 ⇒ 必须是显式出口（点了没反应就是缺陷 A 本体）');
    expect(find.text('加载更多'), findsNothing,
        reason: '不得留下"点了没反应"的按钮');
    expect(tester.takeException(), isNull);
  });

  testWidgets('023/2c：来自别的源的合法句柄 → 落到同一个出口', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    // 另一个源的 registry 铸出的 handle：decode 成功、上下文校验失败。
    final other = ExploreRegistry()
      ..register(_Provider(sourceKey: 'jm', title: '别的源'));
    final sid = other.createSession();
    final foreign = other.mintContinuation(
      sessionId: sid,
      sourceKey: 'jm',
      entryId: 'jm.ranking',
      optionId: 'day',
      category: null,
      cursor: 'cursor-foreign',
    );
    await seedSnapshot(
        tester,
        _snapshotPayload(
          title: '快照内容',
          contextDigest: currentDigest(),
          hasMore: true,
          nextHandle: foreign,
        ));

    await openRanking(tester);

    expect(find.text('从头刷新'), findsOneWidget,
        reason: '跨入口的句柄不得被当成有效续页，必须显式失败');
    expect(tester.takeException(), isNull);
  });

  // ── 023：缺陷 B（刷新重入恢复分支）────────────────────────────────────────

  testWidgets('023/3：首屏未命中快照后下拉刷新，仍必须走网络（不得读回自己刚写的快照）',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    // 先放一份摘要不符的，确保首屏是"未命中 → 走网络 → 写盘"的真实顺序。
    await seedSnapshot(
        tester,
        _snapshotPayload(
            title: '陈旧内容', contextDigest: digestWithToken('token-别的账号')));

    await openRanking(tester,
        until: () => provider.comicCallsFor('pixiv.ranking') > 0);
    final baseline = provider.comicCallsFor('pixiv.ranking');
    expect(find.text('网络内容'), findsOneWidget);

    // 首屏这一轮已经写了盘。刷新前再 seed 一份**摘要相符**的：
    // 旧实现下 `_restoreAttempted` 仍为 false ⇒ 刷新会读回它、零网络。
    await tester.runAsync(() async {
      await ExploreSnapshotStore.instance.save(
          _rankingSnapshotId,
          _snapshotPayload(
              title: '刷新前放进盘的快照', contextDigest: currentDigest()));
    });

    await tester.fling(
        find.byType(CustomScrollView).first, const Offset(0, 320), 1200);
    await tester.pump(const Duration(milliseconds: 200));
    // 等待条件必须对**两种结局**都成立（修复前：读回快照；修复后：走网络），否则
    // 失败会以"轮次用尽"的形式出现，而不是断言级的 "Expected/Actual"。
    await pumpUntil(
        tester,
        () =>
            provider.comicCallsFor('pixiv.ranking') > baseline ||
            find.text('刷新前放进盘的快照').evaluate().isNotEmpty);
    await settleRounds(tester);

    expect(provider.comicCallsFor('pixiv.ranking'), greaterThan(baseline),
        reason: '刷新是用户显式要新数据，必须真的发请求（不得读回页面自己刚写的那份快照）');
    expect(find.text('刷新前放进盘的快照'), findsNothing,
        reason: '刚刚 seed 的那份快照不得被刷新这一轮渲染出来');
    expect(tester.takeException(), isNull);
  });

  // ── 023：缺陷 C（判废判据跨进程守恒）──────────────────────────────────────

  testWidgets('023/4：摘要跨进程守恒（内存态 bump 不影响，落盘 token 变化才影响）',
      (tester) async {
    final before = currentDigest();

    // 模拟"设置保存 / 登录态变更"触发的 bump：`onlineGeneration` 变了。
    ComicSource.notifyAvailabilityChanged('pixiv');
    expect(ComicSource.find('pixiv')!.onlineGeneration, greaterThan(0),
        reason: '前提：这次调用确实 bump 了内存态计数');
    expect(currentDigest(), before,
        reason: '摘要只能由落盘物决定；内存态计数变化不得让快照判废');

    // 换账号（落盘 token 变了）⇒ 摘要必须变。
    expect(digestWithToken('token-别的账号'), isNot(before),
        reason: '落盘身份变了，旧快照本就该判废');
    expect(currentDigest(), before, reason: '`digestWithToken` 必须还原现场');
  });

  testWidgets('023/5：写→读往返（meta.contextDigest / nextHandle / version==2）',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    provider.nextCursor = 'cursor-1';
    // 从空目录开始：盘上若有别的用例留下的同名文件，第一次轮询就会读到它，
    // 断言会拿"上一次的产物"去比"这一次的摘要"。
    await tester.runAsync(() => ExploreSnapshotStore.instance.clearAll());

    await openRanking(tester,
        until: () => provider.comicCallsFor('pixiv.ranking') > 0);

    // 写盘是 `unawaited` 的：`runAsync` 让那次真实异步真正跑完（fake-async 区不推
    // 进磁盘 I/O），然后再读回来。**不能**在 fake-async 区里轮询 —— 那样写盘永远
    // 停在"已调度"状态，轮询只会一直读到 null。
    Map<String, dynamic>? written;
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      final candidate = await tester.runAsync<Map<String, dynamic>?>(
          () => ExploreSnapshotStore.instance.load(_rankingSnapshotId));
      // 判据必须包含"摘要就是**当前**这一份"：只看 `!= null` 会读到上一个用例
      // 留下的同名文件（那些用例用的是另一个 token 的摘要），断言随后拿
      // "上一次的产物"去比"这一次的摘要"，红因与写盘路径无关。
      final meta = candidate?['meta'];
      if (candidate != null &&
          meta is Map &&
          meta['contextDigest'] == currentDigest()) {
        written = candidate;
        break;
      }
    }

    expect(written, isNotNull, reason: '持久档下成功加载后应写盘');
    expect(written!['version'], 2);
    expect(written['meta'], isA<Map>());
    expect((written['meta'] as Map)['contextDigest'], currentDigest(),
        reason: '写侧必须与 `_currentContextDigest()` 同源，否则读侧永远摘要不符');

    final handle = written['nextHandle'] as String?;
    expect(handle, isNotNull, reason: '`nextCursor` 非空时快照必须带上续页句柄');
    final registry = ExploreRegistry()..register(provider);
    final reminted = registry.mintContinuationFromRaw(
      raw: handle!,
      sessionId: registry.createSession(),
      sourceKey: 'pixiv',
      entryId: 'pixiv.ranking',
      optionId: 'day',
      category: null,
    );
    expect(reminted, isNotNull,
        reason: '写进快照的 handle 必须能被新会话重铸 —— 这是跨重启续页的前提');
    expect(tester.takeException(), isNull);
  });

  // ── 023：老快照判废（B5 拆成两条，测的是两段不同的代码）───────────────────

  testWidgets('023/6a：version==1 的老快照在 load 阶段判废（含反向对照）',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    await tester.runAsync(() async {
      final store = ExploreSnapshotStore.instance;
      await store.clearAll();
      await store.save(_rankingSnapshotId,
          _snapshotPayload(title: '快照内容', contextDigest: currentDigest()));

      // 该源目录下 clearAll 之后只剩刚写的那一份，取它即可（不复制 sha1 推导）。
      final dir = Directory('${App.dataPath}/explore_snapshots/pixiv');
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList();
      expect(files, hasLength(1),
          reason: 'clearAll + save 后该源目录应只有一份快照');
      final file = files.single;

      final decoded =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(decoded['version'], 2, reason: '前提：正常写盘就是版本 2');

      decoded['version'] = 1;
      await file.writeAsString(jsonEncode(decoded), flush: true);
      expect(await store.load(_rankingSnapshotId), isNull,
          reason: 'version:1 的老快照必须在 load 阶段被判废');

      // 反向对照：证明上一条断言真的在测版本号，而不是在测"文件不存在/路径写错"。
      decoded['version'] = 2;
      await file.writeAsString(jsonEncode(decoded), flush: true);
      expect(await store.load(_rankingSnapshotId), isNotNull,
          reason: '同一份文件把 version 改回 2 后必须能读出来');
    });
  });

  testWidgets('023/6b：version==2 但 meta 无 contextDigest → 读侧判废、走网络',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    final payload =
        _snapshotPayload(title: '快照内容', contextDigest: currentDigest())
          ..remove('meta');
    await seedSnapshot(tester, payload);

    final loaded = await tester.runAsync(
        () => ExploreSnapshotStore.instance.load(_rankingSnapshotId));
    expect(loaded, isNotNull,
        reason: '版本号对得上 ⇒ load 这一关必须放行（本条测的是 `_isSnapshotCompatible`）');

    await openRanking(tester,
        until: () => provider.comicCallsFor('pixiv.ranking') > 0);

    expect(provider.comicCallsFor('pixiv.ranking'), greaterThan(0),
        reason: 'meta 缺 contextDigest ⇒ 判废、回落网络');
    expect(find.text('快照内容'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('023/修订：概览入口在持久档下也不读快照（与新文案一致）',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    provider.overviewSupported = true;
    await seedSnapshot(tester,
        _snapshotPayload(title: '快照内容', contextDigest: currentDigest()));

    final observer = NaviObserver();
    await tester.runAsync(() => tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: NaviPane(
          observer: observer,
          paneItems: [
            PaneItemEntry(
                label: '探索',
                icon: Icons.explore_outlined,
                activeIcon: Icons.explore),
          ],
          paneActions: const [],
          pageBuilder: (_) => Navigator(
            observers: [observer],
            onGenerateRoute: (_) => MaterialPageRoute(
              builder: (_) => ExploreRouteScope(
                observer: observer,
                child: const ExplorePage(),
              ),
            ),
          ),
        ),
      ),
    )));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.widgetWithText(Tab, '测试pixiv'));
    await tester.pump(const Duration(milliseconds: 400));
    await pumpUntil(tester, () => provider.overviewCalls > 0);

    expect(provider.overviewCalls, greaterThan(0),
        reason: '推荐（概览型）入口必须走概览，不读快照 —— 设置页文案已如实收窄');
    expect(find.text('概览内容'), findsOneWidget);
    expect(find.text('快照内容'), findsNothing,
        reason: '概览入口不写也不读快照，盘上那份不该被渲染');
    expect(tester.takeException(), isNull);
  });
}
