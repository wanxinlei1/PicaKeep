// 「关联页面管理」页拖拽把手的真实组件测试。
//
// ## 这个页面为什么需要专门测
//
// 它是**两个入口共用的同一页**：设置 → 漫画源 → 关联页面可见性与顺序，以及
// 探索页页签条末尾的「排序来源」。所以这一页的行为变化会同时反映到两处。
//
// ## 覆盖范围
//
// 1. 每行都有可见的拖拽把手（`Icons.drag_handle`），且位于勾选框**左边**；
// 2. 把手本身包着 `ReorderableDragStartListener` —— 按住把手可直接拖，不必
//    先长按（用户对照 venera 管理页提出的形态）；
// 3. 行外层仍是 `ReorderableDelayedDragStartListener` —— 长按整行也能拖，
//    既有手感不丢；
// 4. `buildDefaultDragHandles` 已关闭（否则桌面端会在行尾再浮一个拖拽图标、
//    移动端没有，与把手重复或缺失）；
// 5. 勾选框仍在、仍能写 `pageVisibility`（把手不能侵占它的位置与点击）；
// 6. 三个分区（探索与排行榜 / 分类 / 网络收藏）都出自同一个 `itemBuilder`，
//    抽查其中两个即可确认不是"只给探索加了"。
//
// ## 为什么不用 `pumpAndSettle`
//
// 保存期间 `_saving` 会挂出 `LinearProgressIndicator`（无限动画），
// `pumpAndSettle` 永不返回；异步落盘走 `ComicSourcePreferences.saveConfig`
// （真实文件 IO，fake clock 推不动）。所以只做"点一下 + 两帧"的断言，不等落盘，
// 落盘链路本身由 `search_sources_sort_test.dart` 覆盖同一套 `saveConfig`。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';

/// 最小 `PathProvider` 假实现：`App.init` 要一个可写数据目录。
///
/// 只覆盖实际被读到的两个方法（与 `test/explore/explore_page_test.dart` 的
/// `_Paths` 同一口径）；多覆写平台接口里没有的成员会被 analyze 判成
/// `override_on_non_overriding_member`。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

/// 只提供描述符的假 provider：本页只读 `descriptor.entries`，不加载任何内容。
class _FakeProvider implements ExploreProvider {
  _FakeProvider({required this.descriptor});

  @override
  final ExploreSourceDescriptor descriptor;

  @override
  bool get isLoggedIn => true;

  @override
  String get contextFingerprint => 'fake';

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
          ExploreRequest request) async =>
      const ExploreFailure<ExploreDirectory>(
          ExploreError(ExploreErrorCode.unsupported, '测试不加载内容'));

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
          ExploreRequest request) async =>
      const ExploreFailure<ExploreOverview>(
          ExploreError(ExploreErrorCode.unsupported, '测试不加载内容'));

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
          ExploreRequest request) async =>
      const ExploreFailure<ExploreComicPage>(
          ExploreError(ExploreErrorCode.unsupported, '测试不加载内容'));
}

ExploreSourceDescriptor _descriptorFor(String key, String name) {
  return ExploreSourceDescriptor(
    sourceKey: key,
    name: name,
    requiresLogin: false,
    entries: <ExploreEntry>[
      ExploreEntry(
        id: '$key.home',
        label: '$name 主页',
        kind: ExploreSectionKind.recommend,
      ),
      ExploreEntry(
        id: '$key.ranking',
        label: '$name 榜单',
        kind: ExploreSectionKind.ranking,
      ),
      ExploreEntry(
        id: '$key.categories',
        label: '$key 分类',
        kind: ExploreSectionKind.category,
        availableAsTab: true,
      ),
    ],
  );
}

void main() {
  late Directory workspace;
  late PathProviderPlatform originalPaths;
  late List<ComicSource> originalSources;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pages_settings_drag_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    await LogFileService.instance.dispose();
    PathProviderPlatform.instance = originalPaths;
    for (var attempt = 0; attempt < 4 && await workspace.exists(); attempt++) {
      try {
        await workspace.delete(recursive: true);
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  setUp(() {
    originalPaths = PathProviderPlatform.instance;
    originalSources = List.of(ComicSource.sources);
    // 两个源 × 三个入口：策略上是"同一源多个入口"，正好覆盖本页按页面键
    // （`${sourceKey}/${entryId}`）罗列的行为。
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(key: 'jm', name: '禁漫'))
      ..add(ComicSource.named(key: 'eh', name: 'E-Hentai'));
    final registry = ExploreRegistry();
    for (final (key, name) in [('jm', '禁漫'), ('eh', 'E-Hentai')]) {
      registry.register(_FakeProvider(descriptor: _descriptorFor(key, name)));
    }
    ExploreBindings.debugSetInstance(ExploreBindings.forTesting(registry));
  });

  tearDown(() {
    ExploreBindings.debugSetInstance(null);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
  });

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(
      home: ComicSourcePagesSettingsPage(),
    ));
    await tester.pump();
  }

  /// 找某一行的拖拽把手（`ListTile.trailing` 里那枚 `Icons.drag_handle`）。
  Finder dragHandles() => find.byIcon(Icons.drag_handle);

  group('每行都有可见拖拽把手', () {
    testWidgets('探索分区：每行一枚把手，且数量等于行数', (tester) async {
      await pumpPage(tester);

      final rows = tester.widgetList<ListTile>(find.byType(ListTile)).length;
      expect(rows, greaterThan(0), reason: '默认分区应列出条目');
      expect(dragHandles(), findsNWidgets(rows),
          reason: '每一行都要有把手，不能只加在部分行上');
      expect(tester.takeException(), isNull);
    });

    testWidgets('把手在勾选框左边（与「搜索源管理」同一位置）', (tester) async {
      await pumpPage(tester);

      final handle = tester.getRect(dragHandles().first);
      final checkbox = tester.getRect(find.byType(Checkbox).first);
      expect(handle.right, lessThanOrEqualTo(checkbox.left + 0.5),
          reason: '用户要的位置是勾选框左边');
    });

    testWidgets('把手可点且不触发勾选变化', (tester) async {
      await pumpPage(tester);

      final before = ComicSourceSettings.fromSettings(appdata.settings)
          .pageVisibility
          .length;
      await tester.tap(dragHandles().first);
      await tester.pump();

      final after = ComicSourceSettings.fromSettings(appdata.settings)
          .pageVisibility
          .length;
      expect(after, before, reason: '点把手不应写可见性');
      expect(tester.takeException(), isNull);
    });
  });

  group('两种拖动方式都在', () {
    testWidgets('把手包 ReorderableDragStartListener（按住即可拖）', (tester) async {
      await pumpPage(tester);

      final wrapped = find.ancestor(
        of: dragHandles().first,
        matching: find.byType(ReorderableDragStartListener),
      );
      expect(wrapped, findsOneWidget,
          reason: 'venera 那种"按住把手直接拖"必须有这层 listener');
    });

    testWidgets('行外层是 ReorderableDelayedDragStartListener（长按整行仍可拖）',
        (tester) async {
      await pumpPage(tester);

      final wrapped = find.ancestor(
        of: dragHandles().first,
        matching: find.byType(ReorderableDelayedDragStartListener),
      );
      expect(wrapped, findsOneWidget,
          reason: '既有"长按整行"手感不能丢');
    });

    testWidgets('默认把手已关闭（避免桌面端再浮一个）', (tester) async {
      await pumpPage(tester);

      final list = tester.widget<ReorderableListView>(
          find.byType(ReorderableListView));
      expect(list.buildDefaultDragHandles, isFalse);
    });
  });

  group('勾选框仍然可用', () {
    testWidgets('勾选框存在于每行，且写 pageVisibility', (tester) async {
      await pumpPage(tester);

      final rows = tester.widgetList<ListTile>(find.byType(ListTile)).length;
      expect(find.byType(Checkbox), findsNWidgets(rows),
          reason: '把手的加入不能把勾选框挤掉');

      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      // 点勾选框后页面进入 `_saving`（进度条），不 pumpAndSettle。
      final config = ComicSourceSettings.fromSettings(appdata.settings);
      expect(config.pageVisibility.isNotEmpty, isTrue,
          reason: '勾选应写入 pageVisibility');
      expect(tester.takeException(), isNull);
    });
  });

  group('三个分区共用同一个 itemBuilder', () {
    testWidgets('切到「分类」分区后仍有把手', (tester) async {
      await pumpPage(tester);

      await tester.tap(find.text('探索与排行榜'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('分类').last);
      await tester.pumpAndSettle();

      expect(dragHandles(), findsWidgets,
          reason: '分类分区的行也要有把手（用户要求"不是全加就是复用"，这里是复用）');
    });
  });
}
