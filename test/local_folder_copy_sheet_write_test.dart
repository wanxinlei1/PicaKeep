/// `showLocalFolderCopySheet` 写入模式回归（2026-12-19 真机反馈修复）：
///
/// 本次给面板加了「新建收藏夹」（`allowCreateFolder`，默认 false）并放宽了
/// `sourceFolder` 断言（允许无来源夹 + `comics` 的外部写入）。既有调用契约不能
/// 回归，所以这里用真实本地收藏库 + 真实组服务覆盖：
/// 1. 整夹复制多目标（`sourceFolder` + `comics: null` + `multiSelect: true`）:
///    来源夹禁用并标「来源」，确认后只写目标夹、源夹不动，`outcome.allCompleted`；
/// 2. 移动单选（`multiSelect: false` + 传入 `comics`）：面板只写目标夹（删除由
///    调用方 `_placeSelectedTo` 做），无 Checkbox；
/// 3. 新建收藏夹（`allowCreateFolder: true`）：空名/含引号就地报错；新夹先以
///    「待新建」出现在列表并自动勾选、提交前不落库、取消不建空夹；提交时才
///    `createFolder` 并写入；已有同名夹直接选中不重复建；
/// 4. 默认 `allowCreateFolder: false` 时面板没有新建区（既有复制/移动/更新信息
///    调用零回归）。
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/favorites/local_folder_copy_sheet.dart';
import 'package:picakeep/pages/share_plaza/plaza_destination.dart';
import 'package:picakeep/pages/share_plaza/plaza_entry.dart';
import 'package:picakeep/pages/share_plaza/plaza_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationCachePath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

FavoriteItem _item(String id) => FavoriteItem(
      target: id,
      name: '条目 $id',
      coverPath: '',
      author: '',
      type: FavoriteType.jm,
      tags: const <String>[],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
  );

  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  late Directory workspace;
  late Directory root;
  var serial = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_copy_sheet_write_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  setUp(() async {
    root = await Directory('${workspace.path}/${serial++}').create();
    setManagedDataRootOverride(root.path);
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
  });

  tearDown(() async {
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    await workspace.delete(recursive: true);
  });

  /// 写入走组服务的串行队列（真实异步 IO）：借 `runAsync` 推进真实事件循环，
  /// 再有界 pump；条件不达成即判失败。
  Future<void> until(WidgetTester tester, bool Function() ready,
      {int maxRounds = 300, String? reason}) async {
    for (var i = 0; i < maxRounds && !ready(); i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    await tester.pump();
  }

  /// 410×900 手机视口下挂一个按钮，点开面板；返回「取结果」的回调。
  Future<LocalFolderCopyOutcome? Function()> openSheet(
    WidgetTester tester, {
    String? sourceFolder,
    List<FavoriteItem>? comics,
    String verb = '复制',
    bool multiSelect = true,
    bool allowCreateFolder = false,
    PlazaDestination? plaza,
    bool initialSharing = false,
  }) async {
    tester.view.physicalSize = const Size(410, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    LocalFolderCopyOutcome? outcome;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                outcome = await showLocalFolderCopySheet(
                  context,
                  sourceFolder: sourceFolder,
                  comics: comics,
                  verb: verb,
                  multiSelect: multiSelect,
                  allowCreateFolder: allowCreateFolder,
                  plaza: plaza,
                  initialSharing: initialSharing,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    return () => outcome;
  }

  Future<void> submit(WidgetTester tester, String label) async {
    await tester.tap(find.widgetWithText(FilledButton, label));
    await until(tester,
        () => find.byType(BottomSheet).evaluate().isEmpty,
        reason: '提交必须真实落盘后才关闭面板');
    await tester.pumpAndSettle();
  }

  for (final confirm in [false, true]) {
    testWidgets('两档保留选择，分享确认=$confirm 只影响独立的草稿库', (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final db = sqlite3.openInMemory();
      addTearDown(db.dispose);
      final store = PlazaStore(database: db);
      final draft = emptyDraft()..['title'] = '周末清单';
      store.save(draft);
      final item = _item('42');
      final calls = <String?>[];
      final outcome = await openSheet(tester,
        verb: '添加', comics: [item], allowCreateFolder: true,
        plaza: PlazaDestination([plazaEntryFromFavorite(item)], store: store,
          onConfirm: (_, id, entries) async {
            calls.add(id);
            final updated = store.read(id!)!;
            addPlazaEntries(updated, entries);
            store.save(updated);
          },
        ),
      );
      await tester.tap(find.byKey(const ValueKey('copy-target-A')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '还没建的夹');
      await tester.tap(find.byKey(const ValueKey('destination-plaza')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('周末清单'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('destination-local')));
      await tester.pumpAndSettle();
      expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
      expect(find.text('还没建的夹'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('destination-plaza')));
      await tester.pumpAndSettle();
      expect(find.text('本地分享清单草稿'), findsOneWidget);
      expect(find.text('共 1 份 · 单选'), findsOneWidget);
      final draftSemantics = tester.getSemantics(
        find.byKey(ValueKey('plaza-destination-${draft['localId']}')),
      );
      expect(draftSemantics.flagsCollection.isSelected, Tristate.isTrue);
      expect(calls, isEmpty);
      expect((await store.drafts()).single['items'], isEmpty);
      if (confirm) {
        await tester.tap(find.byKey(const ValueKey('plaza-draft-save-button')));
      } else {
        await tester.binding.handlePopRoute();
      }
      await tester.pumpAndSettle();
      expect(calls, confirm ? [draft['localId']] : isEmpty);
      final items = plazaRows((await store.drafts()).single['items']);
      expect(items.length, confirm ? 1 : 0);
      expect(outcome(), isNull, reason: '分享路径不允许触发本地收藏回写或后台补全');
      expect(manager.getAllComics('A'), isEmpty);
      expect(manager.folderNames, isNot(contains('还没建的夹')));
    });
  }

  testWidgets('128：草稿选择器支持搜索、行内新建、取消不写库与直接保存', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final db = sqlite3.openInMemory();
    addTearDown(db.dispose);
    final store = PlazaStore(database: db);
    store.save(emptyDraft()..['title'] = '旧书单');
    final item = _item('77');

    // 先测试取消新建草稿不落盘。
    await openSheet(
      tester,
      sourceFolder: 'A',
      verb: '复制',
      comics: [item],
      multiSelect: true,
      allowCreateFolder: true,
      initialSharing: true,
      plaza: PlazaDestination([plazaEntryFromFavorite(item)], store: store),
    );
    expect(find.text('本地分享清单草稿'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('plaza-draft-search')), '不存在');
    await tester.pumpAndSettle();
    expect(find.text('没有找到匹配的草稿'), findsOneWidget);
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();
    expect(find.text('旧书单'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('plaza-new-draft-button')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('plaza-new-draft-input')), '周末新单');
    await tester.tap(find.byKey(const ValueKey('plaza-new-draft-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('周末新单'), findsOneWidget);
    expect(find.text('将新建 · 保存后创建'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect((await store.drafts()).map((d) => d['title']), ['旧书单']);

    // 再确认保存：直接写入新草稿而不跳编辑器。
    await openSheet(
      tester,
      sourceFolder: 'A',
      verb: '复制',
      comics: [item],
      multiSelect: true,
      allowCreateFolder: true,
      initialSharing: true,
      plaza: PlazaDestination([plazaEntryFromFavorite(item)], store: store),
    );
    await tester.tap(find.byKey(const ValueKey('plaza-new-draft-button')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('plaza-new-draft-input')), '周末新单');
    await tester.tap(find.byKey(const ValueKey('plaza-new-draft-confirm')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('plaza-draft-save-button')));
    await tester.pumpAndSettle();
    final drafts = await store.drafts();
    expect(drafts.length, 2);
    final created = drafts.firstWhere((d) => d['title'] == '周末新单');
    expect(plazaRows(created['items']).length, 1);
  });

  testWidgets('既有复制（整夹多目标）：源夹禁用并标「来源」，只写目标夹、allCompleted',
      (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.createFolder('B');
      await manager.addComic('A', _item('1'));
      await manager.addComic('A', _item('2'));
    });
    final readOutcome = await openSheet(tester,
        sourceFolder: 'A', multiSelect: true, verb: '复制');
    // 默认 allowCreateFolder=false：既有复制面板没有新建区（零回归）。
    expect(find.text('分享到广场'), findsNothing);
    expect(find.text('新收藏夹名称'), findsNothing);
    expect(find.text('新建并选中'), findsNothing);
    // 来源夹禁用并标「来源」；目标夹可点。
    expect(find.text('来源'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('copy-target-A')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('copy-target-B')), findsOneWidget);
    expect(find.byType(Checkbox), findsOneWidget,
        reason: '来源夹行被禁用并标「来源」，只有目标夹 B 有 Checkbox');

    await tester.tap(find.byKey(const ValueKey<String>('copy-target-B')));
    await tester.pumpAndSettle();
    expect(find.text('复制到 1 个收藏夹'), findsOneWidget);
    await submit(tester, '复制到 1 个收藏夹');

    final outcome = readOutcome();
    expect(outcome, isNotNull);
    expect(outcome!.targets, ['B']);
    expect(outcome.allCompleted, isTrue);
    expect(outcome.addedRelations, 2);
    expect(buildLocalFolderCopySummary(outcome), '已复制 2 本到「B」');
    expect(manager.getAllComics('A').length, 2, reason: '复制不动源夹');
    final copied = manager.getAllComics('B');
    expect(copied.length, 2);
    expect(copied.map((item) => item.target).toSet(), {'1', '2'});
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('既有移动（单选 + 传入 comics）：无 Checkbox；面板只加不删、由调用方删除',
      (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.createFolder('B');
      await manager.addComic('A', _item('1'));
      await manager.addComic('A', _item('2'));
    });
    final readOutcome = await openSheet(
      tester,
      sourceFolder: 'A',
      comics: <FavoriteItem>[_item('1')],
      verb: '移动',
      multiSelect: false,
    );
    expect(find.byType(Checkbox), findsNothing, reason: '单选不出现勾选框');
    expect(find.text('新收藏夹名称'), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('copy-target-B')));
    await tester.pumpAndSettle();
    expect(find.text('移动 1 本到「B」'), findsOneWidget);
    await submit(tester, '移动 1 本到「B」');

    final outcome = readOutcome();
    expect(outcome, isNotNull);
    expect(outcome!.target, 'B');
    expect(outcome.allCompleted, isTrue);
    expect(manager.getAllComics('B').length, 1);
    expect(manager.getAllComics('A').length, 2,
        reason: '面板只负责把书加进目标夹；「移动」的删除由调用方 _placeSelectedTo 做');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('新建收藏夹：空名校验、待新建、取消不建夹、提交才建夹并写入、同名不重复',
      (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.createFolder('B');
      await manager.addComic('A', _item('1'));
      await manager.addComic('A', _item('2'));
    });
    final readOutcome = await openSheet(
      tester,
      sourceFolder: 'A',
      multiSelect: true,
      allowCreateFolder: true,
    );
    expect(find.text('新收藏夹名称'), findsOneWidget);
    expect(find.text('新建并选中'), findsOneWidget);

    // 空名：就地报错，不建夹、不选目标。
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('请输入收藏夹名称'), findsOneWidget);
    expect(find.text('复制到 0 个收藏夹'), findsOneWidget);

    // 含英文双引号：不合法名字被拒绝。
    await tester.enterText(find.byType(TextField), '坏"名');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('收藏夹名称不合法'), findsOneWidget);
    expect(manager.folderNames, isNot(contains('坏"名')));

    // 新建并选中「新夹」：列表出现（待新建）且自动勾选；提交前不落库。
    await tester.enterText(find.byType(TextField), '新夹');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('copy-target-新夹')), findsOneWidget);
    expect(find.text('待新建'), findsOneWidget);
    expect(find.text('复制到 1 个收藏夹'), findsOneWidget);
    expect(manager.folderNames, isNot(contains('新夹')),
        reason: '提交前只暂存，不建夹');

    // 取消（点遮罩）：不建空夹、不写库、无结果。
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(readOutcome(), isNull);
    expect(manager.folderNames, isNot(contains('新夹')),
        reason: '取消面板不建空夹');
    expect(manager.getAllComics('B'), isEmpty);

    // 重开：草稿不残留；输入已有夹名 B → 直接选中，不新建、无「待新建」。
    final readOutcome2 = await openSheet(
      tester,
      sourceFolder: 'A',
      multiSelect: true,
      allowCreateFolder: true,
    );
    expect(find.text('待新建'), findsNothing);
    expect(find.text('新夹'), findsNothing);
    await tester.enterText(find.byType(TextField), 'B');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('待新建'), findsNothing, reason: '已有同名夹不新建');
    expect(find.text('复制到 1 个收藏夹'), findsOneWidget);
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue,
        reason: '重名输入直接选中已有夹');
    expect(manager.folderNames, isNot(contains('新夹')));

    // 新建并选中「新夹」再提交（B + 新夹 两个目标）→ 真正建夹并写入。
    await tester.enterText(find.byType(TextField), '新夹');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('复制到 2 个收藏夹'), findsOneWidget);
    await submit(tester, '复制到 2 个收藏夹');

    final outcome = readOutcome2();
    expect(outcome, isNotNull);
    expect(outcome!.targets, ['B', '新夹'],
        reason: '已有目标在前、待新建夹按兜底顺序排在后面');
    expect(outcome.allCompleted, isTrue);
    expect(manager.folderNames, contains('新夹'));
    expect(manager.getAllComics('新夹').length, 2);
    expect(manager.getAllComics('B').length, 2);
    expect(manager.getAllComics('A').length, 2, reason: '复制不动源夹');
    expect(buildLocalFolderCopySummary(outcome), '已复制 4 本到 2 个收藏夹');
    expect(find.text('待新建'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
