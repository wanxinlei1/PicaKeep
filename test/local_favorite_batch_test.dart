import 'dart:collection';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart'
    show LocalFavoriteGroupNameConflictException;
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/online_comic/local_favorite_actions.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

FavoriteItem item(String id,
        {FavoriteType type = const FavoriteType(2), String name = 'Fixture'}) =>
    FavoriteItem(
        target: id,
        name: name,
        coverPath: '',
        author: 'Author',
        type: type,
        tags: []);

class _FailingTags extends ListBase<String> {
  @override
  int get length => 0;
  @override
  set length(int value) {}
  @override
  String operator [](int index) => throw RangeError.index(index, this);
  @override
  void operator []=(int index, String value) =>
      throw RangeError.index(index, this);
  @override
  String join([String separator = '']) =>
      throw StateError('fixture metadata failure');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));
  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  late Directory workspace;
  late Directory root;
  var serial = 0;
  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk04_batch_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    // `App.dataPath` 是 `static late final`：整个文件只在这里定一次，各用例只换
    // 受管根，绝不重新赋值它。
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });
  setUp(() async {
    root = await Directory('${workspace.path}/${serial++}').create();
    setManagedDataRootOverride(root.path);
    // 写入口全部经组服务的串行队列，结构操作还要写 journal；组库与 pending 索引
    // 必须显式钉到本用例的临时目录，不能落到 ambient 根或 `App.dataPath`。
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
  });
  tearDown(() async {
    // 顺序是硬约束：先让组服务 settle 在飞操作并关 sidecar，再关 legacy 句柄，
    // 最后复位单例（dispose 之后 init 会明确报错，下一用例需要重开）。
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });
  tearDownAll(() async {
    await coverOwnerBindingsSettledForTesting();
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    await workspace.delete(recursive: true);
  });

  /// 换受管根：把组服务与 manager 一起指到同一份根清单。
  ///
  /// **不可在队列内（如 `onProgress` 回调）调用**：`service.dispose()` 会先等
  /// `manager.settleQueue()`，而那时当前批次正占着队首，会自我等待死锁。队列内
  /// 只排一个 `manager.init(...)`（见下面的用例），由 manager 自己通知服务收敛。
  ///
  /// 显式重开而不是只换 manager，是为了让 sidecar 一直留在本用例钉的 `groups/`：
  /// 只换 manager 时服务会经 `_reopenForRoots` 按 **ambient** 受管根重开（那里不传
  /// groupRootPath），组库会从 `groups/` 挪到 ambient 根。
  Future<void> openRoots(List<String> roots) async {
    await LocalFavoriteGroupService.instance.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: roots,
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: roots);
  }

  /// 驱动真实异步 IO：`testWidgets` 的假时钟不会推进文件/队列 Future，必须借
  /// `runAsync` 让真实事件循环跑一轮，再有界 pump。上限只是防挂死，不是等时长；
  /// 每轮都检查条件，条件不达成即判失败。
  Future<void> until(WidgetTester tester, bool Function() ready,
      {int maxRounds = 300, String? reason}) async {
    for (var i = 0; i < maxRounds && !ready(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    // 条件可能在上一帧的 build 之后才成立；补一帧让收尾的提示/overlay 真正上屏。
    await tester.pump();
  }

  test(
      'two comics/two folders deduplicate inputs, preserve metadata and emit once',
      () async {
    await manager.createFolder('A');
    await manager.createFolder('B');
    var events = 0;
    final subscription = manager.allFoldersStream.listen((_) => events++);
    final result = await manager.addComicsToFolders(['A', 'B', 'A'],
        [item('123'), item('123'), item('123', type: FavoriteType.nhentai)]);
    await Future<void>.delayed(Duration.zero);
    expect(result.addedRelations, 4);
    expect(result.addedComics, 2);
    expect(result.completedComics, 2);
    expect(result.allCompleted, isTrue);
    expect(events, 1, reason: '整批只发一次文件夹通知');
    final repeated = await manager.addComicsToFolders([
      'A',
      'B'
    ], [
      item('123', name: 'Overwrite'),
      item('123', type: FavoriteType.nhentai)
    ]);
    await Future<void>.delayed(Duration.zero);
    expect(repeated.alreadyPresentRelations, 4);
    expect(repeated.allCompleted, isTrue);
    // 保留旧契约：没有任何新增关系时不得再发文件夹通知（单条 `addComic` 也是
    // 只在 `added` 时才 emit）。若这里变成 2，说明批量入口无条件 emit 了。
    expect(events, 1, reason: '全部已存在时不应再发通知');
    expect(
        manager.getAllComics('A').map((c) => c.name), everyElement('Fixture'));
    await subscription.cancel();
  });

  test('partial SQL failure preserves successes and retry is idempotent',
      () async {
    await manager.createFolder('A');
    await manager.createFolder('B');
    final db = sqlite3.open('${root.path}/local_favorite.db');
    db.execute(
        'CREATE TRIGGER reject BEFORE INSERT ON "B" WHEN NEW.target = \'2\' BEGIN SELECT RAISE(ABORT, \'fixture failure\'); END;');
    final result =
        await manager.addComicsToFolders(['A', 'B'], [item('1'), item('2')]);
    expect(result.addedRelations, 3);
    expect(result.failedRelations, 1);
    expect(result.addedComics, 2);
    expect(result.completedComics, 1);
    expect(result.allCompleted, isFalse);
    db.execute('DROP TRIGGER reject');
    db.dispose();
    final retry =
        await manager.addComicsToFolders(['A', 'B'], [item('1'), item('2')]);
    expect(retry.addedRelations, 1);
    expect(retry.alreadyPresentRelations, 3);
    expect(retry.allCompleted, isTrue);
  });

  test(
      'writes use actual primary/secondary folder routing, not merged existence',
      () async {
    final secondary = await Directory('${root.path}/secondary').create();
    await openRoots([secondary.path]);
    await manager.createFolder('Shared');
    await manager.createFolder('Original');
    await manager.addComic('Shared', item('123'));
    await openRoots([root.path]);
    await manager.createFolder('Shared');
    await openRoots([root.path, secondary.path]);
    expect(manager.comicExists('Shared', '123', 2), isTrue);
    final result =
        await manager.addComicsToFolders(['Shared', 'Original'], [item('123')]);
    expect(result.addedRelations, 2);
    for (final pair in [(root.path, 'Shared'), (secondary.path, 'Original')]) {
      final db = sqlite3.open('${pair.$1}/local_favorite.db');
      expect(db.select('SELECT * FROM "${pair.$2}"'), hasLength(1));
      db.dispose();
    }
  });

  test('re-init during a yield settles the batch into the old root first',
      () async {
    await manager.createFolder('A');
    final oldRoot = root.path;
    final next = await Directory('${root.path}/next').create();
    final rootsDuringBatch = <List<String>>[];
    Future<void>? switchStore;
    final result = await manager
        .addComicsToFolders(['A'], List.generate(100, (i) => item('$i')),
            onProgress: (done, total) {
      rootsDuringBatch.add(manager.rootPaths);
      // 新合同：切根请求先 settle 在飞操作，不中途换库。这里只能在队列内排一个
      // `manager.init`（它是同一串行队列的下一棒）；不能在回调里调 openRoots，
      // 那会 await settleQueue 而当前批次正占着队首，自我等待死锁。
      if (done == 32) switchStore = manager.init(dataRoots: [next.path]);
    });
    // 批次运行期间（含请求切根之后）仍然指向旧根，没有任何一行被写进新库。
    expect(rootsDuringBatch, isNotEmpty);
    expect(rootsDuringBatch.every((roots) => roots.single == oldRoot), isTrue,
        reason: '切根必须等批次 settle 之后才生效');
    expect(result.addedRelations, 100);
    expect(result.failedRelations, 0);
    expect(result.allCompleted, isTrue);

    await switchStore;
    expect(manager.rootPaths, [next.path], reason: '切根请求最终必须真的完成');
    expect(manager.folderNames, isEmpty, reason: '新根没有旧夹');
    final old = sqlite3.open('$oldRoot/local_favorite.db');
    expect(old.select('SELECT * FROM A'), hasLength(100),
        reason: '旧根必须拿到完整的 100 行，不能被中途切库截断');
    old.dispose();
    final fresh = sqlite3.open('${next.path}/local_favorite.db');
    expect(
        fresh
            .select("SELECT name FROM sqlite_master WHERE type='table'")
            .map((row) => row['name']),
        isNot(contains('A')),
        reason: '新根不得出现旧夹或被旧数据污染');
    fresh.dispose();
  });

  Future<void> launch(WidgetTester tester,
      {List<FavoriteItem>? items,
      void Function(LocalFavoriteBatchResult?)? result}) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                      onPressed: () async {
                        result?.call(await showAddToLocalFavoriteFolders(
                            context, items ?? [item('1'), item('2')]));
                      },
                      child: const Text('Open'),
                    )))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets('cancel staged folder creates nothing; zero targets shows error',
      (tester) async {
    LocalFavoriteBatchResult? result;
    await launch(tester, result: (r) => result = r);
    await tester.tap(find.text('添加到所选收藏夹'));
    await tester.pumpAndSettle();
    expect(find.text('请至少选择一个收藏夹'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Staged');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(manager.folderNames, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(result, isNull);
    expect(manager.folderNames, isEmpty);
  });

  testWidgets(
      'multi-folder submit creates staged folder and returns real counts',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    LocalFavoriteBatchResult? result;
    await launch(tester, result: (r) => result = r);
    await tester.tap(find.text('A'));
    await tester.enterText(find.byType(TextField), 'B');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加到所选收藏夹'));
    await until(tester, () => result != null, reason: '提交必须真正落盘后才返回结果');
    expect(result?.addedRelations, 4);
    expect(result?.addedComics, 2);
    expect(result?.createdFolders, ['B']);
    expect(manager.getAllComics('A'), hasLength(2));
    expect(manager.getAllComics('B'), hasLength(2));
  });

  testWidgets(
      'SQLite case conflict reports failed relations while valid folder succeeds',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    LocalFavoriteBatchResult? result;
    await launch(tester, result: (r) => result = r);
    await tester.tap(find.text('A'));
    await tester.enterText(find.byType(TextField), 'a');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加到所选收藏夹'));
    await until(tester, () => result != null, reason: '提交必须真正落盘后才返回结果');
    expect(result?.addedRelations, 2);
    expect(result?.failedRelations, 2);
    expect(result?.folderCreationFailures.keys, ['a']);
    expect(result?.allCompleted, isFalse);
    expect(manager.getAllComics('A'), hasLength(2));
    // 失败的建夹不得留下 prepared，下一次有效写入仍应能完成。
    await tester.runAsync(() => manager.createFolder('B'));
    expect(manager.folderNames, containsAll(['A', 'B']));
    expect(manager.folderNames, isNot(contains('a')));
  });

  test('重命名在写入恢复记录前拒绝目标表名冲突，保留两个夹和后续写入能力', () async {
    await manager.createFolder('Alpha');
    await manager.createFolder('Beta');
    await expectLater(manager.rename('Beta', 'ALPHA'),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()));
    expect(manager.folderNames, containsAll(['Alpha', 'Beta']));
    await manager.rename('Beta', 'Gamma');
    expect(manager.folderNames, containsAll(['Alpha', 'Gamma']));
    expect(manager.folderNames, isNot(contains('Beta')));
  });

  testWidgets(
      'new single folder survives insert failure without a success Snackbar',
      (tester) async {
    final broken = FavoriteItem(
        target: '123',
        name: 'Broken',
        coverPath: '',
        author: '',
        type: FavoriteType.jm,
        tags: _FailingTags());
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () =>
                        showLocalFavoriteFoldersWithFeedback(context, broken),
                    child: const Text('Open'))))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Empty');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('待新建'), findsOneWidget);
    expect(manager.folderNames, isEmpty);
    await tester.tap(find.text('完成'));
    await until(
        tester, () => find.textContaining('空夹已保留').evaluate().isNotEmpty,
        reason: '新建夹必须真实落盘并给出失败反馈');
    expect(manager.folderNames, ['Empty']);
    expect(manager.getAllComics('Empty'), isEmpty);
    expect(find.textContaining('空夹已保留'), findsOneWidget);
  });

  testWidgets(
      'partial merged-store removal keeps actual checkbox and reports error',
      (tester) async {
    final secondary = await tester
        .runAsync(() => Directory('${root.path}/secondary').create());
    await tester.runAsync(() async {
      await openRoots([secondary!.path]);
      await manager.createFolder('A');
      await manager.addComic('A', item('123'));
      await openRoots([root.path]);
      await manager.createFolder('A');
      await manager.addComic('A', item('123'));
      await openRoots([root.path, secondary.path]);
    });
    final db = sqlite3.open('${secondary!.path}/local_favorite.db');
    db.execute(
        "CREATE TRIGGER reject_delete BEFORE DELETE ON A BEGIN SELECT RAISE(ABORT,'fixture delete failure'); END;");
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () =>
                        showLocalFavoriteFolders(context, item('123')),
                    child: const Text('Open'))))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    // 取消勾选只进入暂存，主库此时不应发生删除。
    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isFalse);
    final primary = sqlite3.open('${root.path}/local_favorite.db');
    expect(primary.select('SELECT * FROM A'), hasLength(1));

    // 提交时删除被副库触发器拒绝：主库已删、副库仍在，且停留在对话框并报错。
    await tester.tap(find.text('完成'));
    await until(tester, () => find.text('部分收藏取消失败，请重试').evaluate().isNotEmpty,
        reason: '删除失败必须在持久完成之后才暴露');
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(primary.select('SELECT * FROM A'), isEmpty);
    primary.dispose();
    expect(db.select('SELECT * FROM A'), hasLength(1));
    db.dispose();
  });

  testWidgets('batch reports created empty folder when all inserts fail',
      (tester) async {
    LocalFavoriteBatchResult? result;
    final broken = FavoriteItem(
        target: '123',
        name: 'Broken',
        coverPath: '',
        author: '',
        type: FavoriteType.jm,
        tags: _FailingTags());
    await launch(tester, items: [broken], result: (r) => result = r);
    await tester.enterText(find.byType(TextField), 'Empty');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加到所选收藏夹'));
    await until(tester, () => result != null, reason: '提交必须真正落盘后才返回结果');
    expect(result?.createdFolders, ['Empty']);
    expect(result?.failedRelations, 1);
    expect(result?.allCompleted, isFalse);
    expect(localFavoriteBatchMessage(result!), contains('空夹已保留'));
    expect(manager.getAllComics('Empty'), isEmpty);
  });

  test('dispose during a yield settles committed rows before closing',
      () async {
    await manager.createFolder('A');
    Future<void>? closing;
    // `onProgress` 由 manager 的串行队列触发，而该队列跑在 `Zone.root`
    // （见 `LocalFavoritesManager.runExclusive`）：测试的 `Invoker` 不在那个 zone，
    // 回调里 `expect` 会抛 `OutsideTestException` 而非给出断言结论。所以回调只
    // 采样，断言全部留到批次 Future 完成之后，断的内容与强度不变。
    final storageReadySeen = <bool>[];
    final result = await manager.addComicsToFolders(
        ['A'], List.generate(65, (i) => item('$i')), onProgress: (done, total) {
      // dispose 也进同一串行队列：它排在当前批次之后，既不会打断在飞写入，
      // 也不会让已提交的行丢失。
      storageReadySeen.add(manager.isStorageReady);
      if (done == 32) closing = manager.dispose();
    });
    expect(storageReadySeen, isNotEmpty,
        reason: '批次必须真的让出事件循环并回报进度');
    expect(storageReadySeen, everyElement(isTrue),
        reason: 'dispose 不能打断在飞批次');
    expect(result.addedRelations, 65);
    expect(result.failedRelations, 0);
    await closing;
    expect(manager.isStorageReady, isFalse, reason: 'dispose 必须真正完成');
    // 关闭后不再对外暴露已提交状态（读入口先看 storageReady，不碰已关句柄）。
    expect(manager.isComicFavorited('64', FavoriteType.jm), isFalse,
        reason: 'dispose 后成员查询必须为否，且不能读已关闭的句柄');
    final db = sqlite3.open('${root.path}/local_favorite.db');
    expect(db.select('SELECT * FROM A'), hasLength(65),
        reason: 'dispose 前已提交的行必须完整留在旧库');
    db.dispose();
  });

  testWidgets(
      'large submission exposes progress and blocks duplicate/close actions',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    LocalFavoriteBatchResult? result;
    var returns = 0;
    await launch(tester, items: List.generate(160, (i) => item('$i')),
        result: (r) {
      result = r;
      returns++;
    });
    await tester.tap(find.text('A'));
    final button = find.widgetWithText(FilledButton, '添加到所选收藏夹');
    final submit = tester.widget<FilledButton>(button).onPressed!;
    submit();
    submit();
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(tester.widget<FilledButton>(button).onPressed, isNull);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    final pops = tester.widgetList<PopScope>(find.byType(PopScope));
    expect(pops.any((p) => !p.canPop), isTrue);
    await tester.binding.handlePopRoute();
    expect(result, isNull);
    expect(find.byType(AlertDialog), findsOneWidget);
    await until(tester, () => result != null, reason: '提交必须真正落盘后才返回结果');
    expect(result?.addedRelations, 160);
    expect(returns, 1);
    expect(manager.getAllComics('A'), hasLength(160));
  });

  testWidgets('320px large text long folders keyboard keeps actions reachable',
      (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      for (var i = 0; i < 20; i++) {
        await manager.createFolder('Long folder name repeated repeated $i');
      }
    });
    await tester.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.5)),
            child: child!),
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () =>
                        showAddToLocalFavoriteFolders(context, [item('1')]),
                    child: const Text('Open'))))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byType(TextField));
    await tester.tap(find.byType(TextField));
    tester.view.viewInsets = const FakeViewPadding(bottom: 250);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('取消').hitTestable(), findsOneWidget);
    expect(find.text('添加到所选收藏夹').hitTestable(), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });
}
