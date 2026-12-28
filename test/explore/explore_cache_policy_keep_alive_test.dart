/// 探索页缓存策略在**上下文核对**上的分流。
///
/// 这是本计划的红线所在：保活 ≠ 永不清。未变时必须不重拉（用户要的），
/// 变了时必须清掉对应源（隐私与正确性，优先于保活）。
///
/// 三条触发通路（`ComicSource.availabilityChanges` / App `resumed` /
/// `onExploreRouteRestored`）都汇到 `_verifyContext`，所以这里直接压 `resumed`
/// 这条最容易在测试里驱动的路径；`ExploreBindings.refreshContext` 的返回值由
/// 语料的 `accountVersion`（进 `contextFingerprint`）控制。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/network/base_comic.dart';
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

class _FakeComic extends BaseComic {
  const _FakeComic(this.id, this.title);
  @override
  final String id;
  @override
  final String title;
  @override
  String get subTitle => '';
  @override
  String get cover => '';
  @override
  List<String> get tags => const <String>[];
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => {'kind': 'fake', 'id': id};
}

class _FakeProvider implements ExploreProvider {
  _FakeProvider({required this.descriptor});

  @override
  ExploreSourceDescriptor descriptor;

  /// 进 `contextFingerprint`，用来模拟"换账号 / 换站点"。
  String accountVersion = 'account-1';

  int overviewCalls = 0;

  @override
  bool get isLoggedIn => true;

  @override
  String get contextFingerprint => 'fp/$accountVersion';

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
      ExploreRequest request) async {
    overviewCalls++;
    return ExploreSuccess<ExploreOverview>(ExploreOverview(
      sourceKey: descriptor.sourceKey,
      entryId: request.entryId,
      sections: <ExploreSection>[
        ExploreSection(
          id: 'sec-$accountVersion',
          title: '内容-$accountVersion',
          entryId: request.entryId,
          items: <BaseComic>[_FakeComic('c-$accountVersion', '条目 $accountVersion')],
        ),
      ],
    ));
  }

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
          ExploreRequest request) async =>
      ExploreSuccess<ExploreComicPage>(ExploreComicPage(
        sourceKey: descriptor.sourceKey,
        entryId: request.entryId,
        items: <BaseComic>[const _FakeComic('list', '列表条目')],
      ));

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
          ExploreRequest request) async =>
      ExploreSuccess<ExploreDirectory>(ExploreDirectory(
        sourceKey: descriptor.sourceKey,
        groups: const <ExploreCategoryGroup>[],
      ));
}

ExploreSourceDescriptor _descriptor() => const ExploreSourceDescriptor(
      sourceKey: 'jm',
      name: '禁漫',
      requiresLogin: true,
      entries: <ExploreEntry>[
        ExploreEntry(
            id: 'jm.home',
            label: '主页',
            kind: ExploreSectionKind.recommend,
            availableAsTab: true),
      ],
    );

ExploreSourceDescriptor _secondDescriptor() => const ExploreSourceDescriptor(
      sourceKey: 'picacg',
      name: '哔咔',
      requiresLogin: true,
      entries: <ExploreEntry>[
        ExploreEntry(
            id: 'picacg.home',
            label: '主页',
            kind: ExploreSectionKind.recommend,
            availableAsTab: true),
      ],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  final originalPaths = PathProviderPlatform.instance;
  late _FakeProvider provider;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_explore_policy_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  late List<ComicSource> originalSources;
  late _FakeProvider secondProvider;

  setUp(() {
    // 卡片渲染走 `ComicSource.find(key)`；不注册就会渲染成「源未注册」，
    // 断言"内容还在"的用例会假失败（与 explore_page_test 同款接缝）。
    originalSources = List<ComicSource>.of(ComicSource.sources);
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: 'jm',
        name: '禁漫',
        data: <String, dynamic>{'token': 'token-jm'},
      ))
      ..add(ComicSource.named(
        key: 'picacg',
        name: '哔咔',
        data: <String, dynamic>{'token': 'token-picacg'},
      ));
    provider = _FakeProvider(descriptor: _descriptor());
    secondProvider = _FakeProvider(descriptor: _secondDescriptor());
    final registry = ExploreRegistry()
      ..register(provider)
      ..register(secondProvider);
    ExploreBindings.debugSetInstance(ExploreBindings.forTesting(registry));
  });

  tearDown(() {
    ExploreBindings.debugSetInstance(null);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicyOff;
  });

  Widget app() {
    final observer = NaviObserver();
    return MaterialApp(
      home: Scaffold(
        body: NaviPane(
          observer: observer,
          paneItems: [
            PaneItemEntry(
                label: '探索', icon: Icons.explore_outlined, activeIcon: Icons.explore),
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
    );
  }

  Future<void> resume(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
  }

  testWidgets('档位 0（关闭）：指纹变化时清掉对应源并重拉', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicyOff;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    final before = provider.overviewCalls;
    expect(before, greaterThan(0));
    expect(find.text('条目 account-1'), findsOneWidget);

    provider.accountVersion = 'account-2';
    await resume(tester);

    expect(provider.overviewCalls, greaterThan(before),
        reason: '关闭档维持改动前的清空重拉语义');
    expect(find.text('条目 account-2'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  /// 一个源换账号时，**变化的那个源必须重拉**（两档一致 —— 这是红线，不是分叉）。
  ///
  /// 两个档位各写一条独立用例（而不是循环）：`handleAppLifecycleStateChanged`
  /// 在一次用例里重复投递同一状态时，第二次可能不再分发到 `WidgetsBindingObserver`
  /// （实测：循环的第二轮收不到 `resumed`，会假失败）。
  for (final (label, policy) in <(String, String)>[
    ('档位 0（关闭）', exploreCachePolicyOff),
    ('档位 1（会话内）', exploreCachePolicySession),
  ]) {
    testWidgets('$label：变化的源在核对后重返必须重拉（红线：保活 ≠ 永不清）',
        (tester) async {
      appdata.settings[exploreCachePolicySettingIndex] = policy;
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();

      await tester.tap(find.text('哔咔'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('禁漫'));
      await tester.pumpAndSettle();

      // 只有哔咔换账号。
      secondProvider.accountVersion = 'account-2';
      await resume(tester);

      await tester.tap(find.text('哔咔'));
      await tester.pumpAndSettle();

      expect(secondProvider.overviewCalls, greaterThan(1),
          reason: '变化的源必须重拉，否则会串号显示上一个账号的内容');
      expect(find.text('条目 account-2'), findsOneWidget);
      expect(find.text('条目 account-1'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('档位 1（会话内）：resumed 且指纹未变时不清、不重拉', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicySession;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    final before = provider.overviewCalls;
    expect(find.text('条目 account-1'), findsOneWidget);

    await resume(tester);
    // 再来一次：确认不是"第一次恰好被别的东西挡了"。
    await resume(tester);

    expect(provider.overviewCalls, before,
        reason: '保活档在身份未变时不得重拉（用户要的正是这个）');
    expect(find.text('条目 account-1'), findsOneWidget,
        reason: '内容必须原地保留，不能被打回加载态');
    expect(tester.takeException(), isNull);
  });

  testWidgets('档位 2（跨重启占位）：行为等同档位 1', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] =
        exploreCachePolicyPersistent;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    final before = provider.overviewCalls;

    await resume(tester);

    expect(provider.overviewCalls, before);
    expect(find.text('条目 account-1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  /// 与上面「关闭档」那条**互为对照**：同样只有一个源换账号，保活档必须
  /// **只**丢那一个源，另一个源原样留着。
  testWidgets('档位 1（会话内）：一个源的身份变了，另一个源的已加载内容不受影响',
      (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicySession;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    await tester.tap(find.text('哔咔'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('禁漫'));
    await tester.pumpAndSettle();
    final jmLoaded = provider.overviewCalls;
    expect(jmLoaded, greaterThan(0));

    secondProvider.accountVersion = 'account-2';
    await resume(tester);

    // 变化的源：重拉。
    await tester.tap(find.text('哔咔'));
    await tester.pumpAndSettle();
    expect(secondProvider.overviewCalls, greaterThan(1),
        reason: '变化的源必须重拉，否则会串号显示上一个账号的内容');
    expect(find.text('条目 account-2'), findsOneWidget);

    // 未变化的源：不重拉。
    await tester.tap(find.text('禁漫'));
    await tester.pumpAndSettle();
    expect(provider.overviewCalls, jmLoaded,
        reason: '保活档：只有变化的源被清，未变化的源不得重拉（用户要的正是这个）');
    expect(tester.takeException(), isNull);
  });

  /// 档位变更通知**不会**打断当前页。
  ///
  /// 值得单独钉住的是"不要为了显得有产出而就地重拉"：探索页此刻可能正被用户
  /// 看着，改档后立刻清屏重载是明显的倒退。真正的"关闭"效果由**主 tab 宿主**
  /// 承担（关档时切走即销毁），见 `test/main_pane_host_test.dart`。
  testWidgets('改档位通知不打断当前页（不清屏、不重拉）', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicySession;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    final before = provider.overviewCalls;
    expect(find.text('条目 account-1'), findsOneWidget);

    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicyOff;
    notifyExploreCachePolicyChanged();
    await tester.pumpAndSettle();

    expect(provider.overviewCalls, before, reason: '改档不该打断正在看的内容');
    expect(find.text('条目 account-1'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 而且要真的生效：下一条 getter 立刻读到新档位（不是等下次进页面）。
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicySession;
    notifyExploreCachePolicyChanged();
    await tester.pumpAndSettle();
    await resume(tester);
    expect(provider.overviewCalls, before, reason: '重新开档后仍然保活');
    expect(tester.takeException(), isNull);
  });

  testWidgets('开档（保活）时改档位不额外重拉', (tester) async {
    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicyOff;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    final before = provider.overviewCalls;

    appdata.settings[exploreCachePolicySettingIndex] = exploreCachePolicySession;
    notifyExploreCachePolicyChanged();
    await tester.pumpAndSettle();

    expect(provider.overviewCalls, before,
        reason: '打开保活不该惊动已经加载好的内容');
    expect(find.text('条目 account-1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
