/// 120 §13 P0-2：批量 tags 回写 API（`backfillComicTags`）的定向测试。
///
/// 真实本地收藏库（临时目录）+ 真实组服务串行队列；不联网。
/// 覆盖：
/// - 只写 tags，不碰 name/author/coverPath/time/显示顺序；
/// - 按 `(folder, target, typeKey)` 定位（同 target 不同 type 不串改）；
/// - 多条 changed → 全部落库，report 正确，**一次** folders 流事件（一次 emit）；
/// - 全部 noChange → changed=0 且不 emit；空 tags 不写（unchanged）；
/// - 记录不存在 / folder 不存在 → `unchanged`（false 不当失败），不抛、不新建；
/// - 混合列表；空 updates 直接返回全 0（不排队、不 emit）；
/// - 与并发 `updateComicInfo` 串行（`_runStructural`/`runExclusive`）。
///
/// 单条写库异常隔离（每条 try/catch 计 failed 并继续）为**实现要求**：不通过
/// 「folder 不存在」制造异常（那走 unchanged），也不为测试加生产 seam；以代码审查
/// + 120 §13 回写区标注【异常隔离未自动化】覆盖。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

FavoriteItem _item(
  String target, {
  String name = '原标题',
  String author = '原作者',
  String coverPath = 'https://x.invalid/old-cover.jpg',
  List<String> tags = const ['原标签'],
  FavoriteType? type,
}) =>
    FavoriteItem(
      target: target,
      name: name,
      author: author,
      coverPath: coverPath,
      type: type ?? FavoriteType.jm,
      tags: List<String>.from(tags),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  final savedRecording = LogManager.recordingEnabled;
  late Directory workspace;
  late Directory root;
  var serial = 0;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('pk120_tag_batch_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    LogManager.recordingEnabled = false;
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    LogManager.recordingEnabled = savedRecording;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用；不影响结论。
    }
  });

  setUp(() async {
    root = await Directory('${workspace.path}/case-${serial++}').create();
    setManagedDataRootOverride(root.path);
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('A');
  });

  tearDown(() async {
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
        .exists()) {
      await closeCoverLifecycleFixture();
    }
  });

  Future<void> drainMicrotasks() async {
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }

  group('backfillComicTags：只写 tags、按 (folder,target,type) 定位', () {
    test('只写 tags：name / author / coverPath / time / 显示顺序不变', () async {
      await manager.addComic('A', _item('101', name: '保留名', author: '保留作者'));
      await manager.addComic('A', _item('102', name: '第二条', author: '作者二'));
      final before = manager.getAllComics('A');
      final firstBefore = before.firstWhere((c) => c.target == '101');
      final timeBefore = firstBefore.time;

      final report = await manager.backfillComicTags([
        LocalFavoriteTagUpdate(
          folder: 'A',
          target: '101',
          typeKey: FavoriteType.jm.key,
          tags: const ['详情全量A', '详情全量B'],
        ),
      ]);
      expect(report.changed, 1);
      expect(report.unchanged, 0);
      expect(report.failed, 0);

      final after = manager.getAllComics('A');
      expect(after.length, 2);
      expect(after.map((c) => c.target).toList(), ['101', '102'],
          reason: '显示顺序不变');
      final firstAfter = after.firstWhere((c) => c.target == '101');
      expect(firstAfter.tags, ['详情全量A', '详情全量B']);
      expect(firstAfter.name, '保留名');
      expect(firstAfter.author, '保留作者');
      expect(firstAfter.coverPath, firstBefore.coverPath);
      expect(firstAfter.time, timeBefore);
    });

    test('同 target 不同 type：只改指定 type，另一条不串改', () async {
      await manager.addComic('A', _item('777', name: 'JM 条目',
          type: FavoriteType.jm, tags: const ['旧JM标签']));
      await manager.addComic('A', _item('777', name: 'NH 条目',
          type: FavoriteType.nhentai, tags: const ['旧NH标签']));

      final report = await manager.backfillComicTags([
        LocalFavoriteTagUpdate(
          folder: 'A',
          target: '777',
          typeKey: FavoriteType.jm.key,
          tags: const ['新JM标签'],
        ),
      ]);
      expect(report.changed, 1);

      final all = manager.getAllComics('A');
      final jm = all.firstWhere((c) => c.type == FavoriteType.jm);
      final nh = all.firstWhere((c) => c.type == FavoriteType.nhentai);
      expect(jm.tags, ['新JM标签']);
      expect(nh.tags, ['旧NH标签'], reason: '另一 type 不得被串改');
      expect(nh.name, 'NH 条目');
    });
  });

  group('backfillComicTags：多条 / 一次 emit / noChange', () {
    test('多条 changed：全部落库；一次 folders 流事件（一次 emit）', () async {
      for (final id in ['201', '202', '203']) {
        await manager.addComic('A', _item(id));
      }
      await drainMicrotasks();

      var events = 0;
      final sub = manager.allFoldersStream.listen((_) => events++);
      addTearDown(sub.cancel);

      final report = await manager.backfillComicTags([
        for (final id in ['201', '202', '203'])
          LocalFavoriteTagUpdate(
            folder: 'A',
            target: id,
            typeKey: FavoriteType.jm.key,
            tags: ['详情-$id'],
          ),
      ]);
      await drainMicrotasks();

      expect(report.changed, 3);
      expect(report.unchanged, 0);
      expect(report.failed, 0);
      final all = manager.getAllComics('A');
      expect(
        {for (final c in all) c.target: c.tags},
        {
          '201': ['详情-201'],
          '202': ['详情-202'],
          '203': ['详情-203'],
        },
      );
      expect(events, 1, reason: '批量 changed>0 只触发一次 folders 通知');
    });

    test('全部 noChange（库已是同 tags）：changed=0、不 emit、计数 unchanged', () async {
      await manager.addComic('A', _item('301', tags: const ['已是详情']));
      await drainMicrotasks();

      var events = 0;
      final sub = manager.allFoldersStream.listen((_) => events++);
      addTearDown(sub.cancel);

      final report = await manager.backfillComicTags([
        LocalFavoriteTagUpdate(
          folder: 'A',
          target: '301',
          typeKey: FavoriteType.jm.key,
          tags: const ['已是详情'],
        ),
      ]);
      await drainMicrotasks();

      expect(report.changed, 0);
      expect(report.unchanged, 1);
      expect(report.failed, 0);
      expect(events, 0, reason: 'changed==0 不 emit');
      expect(manager.getAllComics('A').single.tags, ['已是详情']);
    });

    test('空 tags 的 update：不写库（保留原值），计 unchanged', () async {
      await manager.addComic('A', _item('302', tags: const ['保留原值']));
      final report = await manager.backfillComicTags([
        LocalFavoriteTagUpdate(
          folder: 'A',
          target: '302',
          typeKey: FavoriteType.jm.key,
          tags: const [],
        ),
      ]);
      expect(report.changed, 0);
      expect(report.unchanged, 1);
      expect(report.failed, 0);
      expect(manager.getAllComics('A').single.tags, ['保留原值']);
    });
  });

  group('backfillComicTags：记录 / folder 不存在 → unchanged（M2）', () {
    test('记录不存在 → unchanged=1、failed=0、不抛、不新建', () async {
      final report = await manager.backfillComicTags([
        LocalFavoriteTagUpdate(
          folder: 'A',
          target: 'does-not-exist',
          typeKey: FavoriteType.jm.key,
          tags: const ['详情'],
        ),
      ]);
      expect(report.changed, 0);
      expect(report.unchanged, 1);
      expect(report.failed, 0);
      expect(manager.getAllComics('A'), isEmpty);
      expect(manager.folderNames, ['A']);
    });

    test('folder 不存在 → unchanged=1、failed=0、不抛、不新建夹', () async {
      final foldersBefore = manager.folderNames;
      final report = await manager.backfillComicTags([
        LocalFavoriteTagUpdate(
          folder: '不存在夹',
          target: '401',
          typeKey: FavoriteType.jm.key,
          tags: const ['详情'],
        ),
      ]);
      expect(report.changed, 0);
      expect(report.unchanged, 1);
      expect(report.failed, 0);
      expect(manager.folderNames, foldersBefore);
    });

    test('混合列表（可 changed + 不存在）：可改的写入且仅 changed>0 时一次 emit', () async {
      await manager.addComic('A', _item('402', tags: const ['旧']));
      await drainMicrotasks();

      var events = 0;
      final sub = manager.allFoldersStream.listen((_) => events++);
      addTearDown(sub.cancel);

      final report = await manager.backfillComicTags([
        LocalFavoriteTagUpdate(
          folder: 'A',
          target: '402',
          typeKey: FavoriteType.jm.key,
          tags: const ['新'],
        ),
        LocalFavoriteTagUpdate(
          folder: 'A',
          target: '403',
          typeKey: FavoriteType.jm.key,
          tags: const ['无记录'],
        ),
        LocalFavoriteTagUpdate(
          folder: '不存在夹',
          target: '404',
          typeKey: FavoriteType.jm.key,
          tags: const ['无夹'],
        ),
      ]);
      await drainMicrotasks();

      expect(report.changed, 1);
      expect(report.unchanged, 2);
      expect(report.failed, 0);
      expect(events, 1);
      expect(manager.getAllComics('A').single.tags, ['新']);
    });
  });

  group('backfillComicTags：空列表与队列语义', () {
    test('空 updates → 全 0（isEmpty），不排队、不 emit、库不变', () async {
      await manager.addComic('A', _item('501', tags: const ['旧']));
      await drainMicrotasks();

      var events = 0;
      final sub = manager.allFoldersStream.listen((_) => events++);
      addTearDown(sub.cancel);

      final report = await manager.backfillComicTags(const []);
      await drainMicrotasks();

      expect(report.isEmpty, isTrue);
      expect(report.changed, 0);
      expect(report.unchanged, 0);
      expect(report.failed, 0);
      expect(events, 0);
      expect(manager.getAllComics('A').single.tags, ['旧']);
    });

    test('与并发 updateComicInfo 串行：先排队先执行，不交错', () async {
      await manager.addComic('A', _item('601', tags: const ['旧'], name: '旧名'));

      // 不 await：先后发起（批次在前、单条更新在后）→ 队列按发起顺序串行执行。
      final batch = manager.backfillComicTags([
        LocalFavoriteTagUpdate(
          folder: 'A',
          target: '601',
          typeKey: FavoriteType.jm.key,
          tags: const ['批量详情'],
        ),
      ]);
      final single = manager.updateComicInfo(
        'A',
        '601',
        FavoriteType.jm.key,
        name: '并发改名',
      );
      final report = await batch;
      expect(await single, isTrue);
      expect(report.changed, 1);

      final item = manager.getAllComics('A').single;
      expect(item.tags, ['批量详情'], reason: '两次写入都生效且未交错清空');
      expect(item.name, '并发改名');
    });
  });
}
