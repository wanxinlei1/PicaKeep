/// 120 §13 P0-3：写库后后台静默补全 helper（`online_detail_backfill.dart`）测试。
///
/// 真实本地收藏库（临时目录）+ 真实组服务队列；不联网（fetcher / infoFetcher
/// 全部注入 fake）。覆盖 §13.8.4 T2：
/// - 范围过滤：只补 `added` + `alreadyPresent`，`failed` 不补（不取数、不写库）；
/// - 同 target 多夹/多 type 只取一次详情、跨夹跨 type 都写；
/// - 详情 null / 空 / 空 tags DTO / 抛异常 → 跳过不写、不抛、计数正确；
/// - 真实库写回为详情全量且其它字段不变；noChange 不当失败；
/// - 记录 / folder 不存在 → unchanged、failed=0、不抛不新建；
/// - 入参惰性可迭代表只遍历一次（入口 `toList` 固化）；
/// - 不依赖 BuildContext（纯 test + `unawaited` 后仍落库）；
/// - 日志计数可查。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_backfill.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// 可观察「被遍历了几次」的惰性 Iterable（模拟一次性 / 惰性入参）。
class _CountingIterable extends Iterable<LocalFavoriteRelationResult> {
  _CountingIterable(this._items);

  final List<LocalFavoriteRelationResult> _items;
  int iterations = 0;

  @override
  Iterator<LocalFavoriteRelationResult> get iterator {
    iterations++;
    return _items.iterator;
  }
}

FavoriteItem _item(
  String target, {
  String name = '列表名',
  String author = '列表作者',
  String coverPath = 'https://x.invalid/list-cover.jpg',
  List<String> tags = const ['列表标签'],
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

LocalFavoriteRelationResult _rel(
  String folder,
  String target,
  LocalFavoriteAddStatus status, {
  FavoriteType? type,
}) =>
    LocalFavoriteRelationResult(folder, target, type ?? FavoriteType.jm, status);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  late Directory workspace;
  late Directory root;
  var serial = 0;

  // infoFetcher 用例走统一入口，成功结果会写入进程内详情缓存 → 每例前清空。
  setUp(clearOnlineDetailInfoCache);

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('pk120_backfill_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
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
    await manager.createFolder('B');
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

  List<String> tagsOf(String folder, String target, {FavoriteType? type}) {
    final item = manager
        .getAllComics(folder)
        .firstWhere((c) => c.target == target && c.type == (type ?? FavoriteType.jm));
    return item.tags;
  }

  String? lastBackfillLog() {
    for (final log in LogManager.logs.reversed) {
      if (log.title == 'OnlineDetailBackfill') return log.content;
    }
    return null;
  }

  group('范围过滤：只补 added + alreadyPresent', () {
    test('failed relation 不取数、不写库；added+alreadyPresent 才补', () async {
      await manager.addComic('A', _item('t1', tags: const ['列表A']));
      await manager.addComic('B', _item('t2', tags: const ['列表B']));
      await manager.addComic('A', _item('t3', tags: const ['旧T3']));

      final called = <String>[];
      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [
          _rel('A', 't1', LocalFavoriteAddStatus.added),
          _rel('B', 't2', LocalFavoriteAddStatus.alreadyPresent),
          _rel('A', 't3', LocalFavoriteAddStatus.failed),
        ],
        fetcher: (sourceKey, target) async {
          called.add(target);
          return ['详情-$target'];
        },
      );

      expect(called, ['t1', 't2'], reason: 'failed 的 target 不取数');
      expect(report.totalRelations, 2);
      expect(report.targets, 2);
      expect(report.fetched, 2);
      expect(report.skippedNoDetail, 0);
      expect(report.written, 2);
      expect(report.unchanged, 0);
      expect(report.failed, 0);

      expect(tagsOf('A', 't1'), ['详情-t1']);
      expect(tagsOf('B', 't2'), ['详情-t2']);
      expect(tagsOf('A', 't3'), ['旧T3'], reason: 'failed relation 不写库');
    });

    test('同一 target 既有 added 又 failed → fetch 1 次，只写 added 的夹', () async {
      await manager.addComic('A', _item('t1', tags: const ['列表A']));
      await manager.addComic('B', _item('t1', tags: const ['旧B']));

      var calls = 0;
      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [
          _rel('A', 't1', LocalFavoriteAddStatus.added),
          _rel('B', 't1', LocalFavoriteAddStatus.failed),
        ],
        fetcher: (_, __) async {
          calls++;
          return ['详情'];
        },
      );
      expect(calls, 1);
      expect(report.totalRelations, 1);
      expect(report.targets, 1);
      expect(report.fetched, 1);
      expect(report.written, 1);
      expect(report.unchanged, 0);
      expect(report.failed, 0);
      expect(tagsOf('A', 't1'), ['详情']);
      expect(tagsOf('B', 't1'), ['旧B']);
    });
  });

  group('去重 / 分组：同 target 只 fetch 一次、跨夹跨 type 都写', () {
    test('同 target 多夹 + 重复 relation → fetch 1 次；每夹都写详情全量', () async {
      await manager.addComic('A', _item('t1', tags: const ['列表A']));
      await manager.addComic('B', _item('t1', tags: const ['列表B']));

      final called = <String>[];
      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [
          _rel('A', 't1', LocalFavoriteAddStatus.added),
          _rel('B', 't1', LocalFavoriteAddStatus.added),
          // 同夹同 target 同 type 的重复 relation 只写一次。
          _rel('A', 't1', LocalFavoriteAddStatus.alreadyPresent),
          _rel('B', 't1', LocalFavoriteAddStatus.alreadyPresent),
        ],
        fetcher: (_, target) async {
          called.add(target);
          return ['详情A', '详情B'];
        },
      );

      expect(called, ['t1']);
      // totalRelations 按计划口径 = 入参中 added+alreadyPresent 的关系数（去重前）。
      expect(report.totalRelations, 4);
      expect(report.targets, 1);
      expect(report.fetched, 1);
      expect(report.skippedNoDetail, 0);
      expect(report.written, 2,
          reason: '去重后的 (folder,target,type) 只有 A/t1 与 B/t1 两条 update');
      expect(report.unchanged, 0);
      expect(report.failed, 0);
      expect(tagsOf('A', 't1'), ['详情A', '详情B']);
      expect(tagsOf('B', 't1'), ['详情A', '详情B']);
    });

    test('同 target 跨 type（jm + nhentai）→ fetch 1 次、两条记录都写', () async {
      await manager.addComic('A', _item('777', tags: const ['旧JM'], type: FavoriteType.jm));
      await manager.addComic('A', _item('777', tags: const ['旧NH'], type: FavoriteType.nhentai));

      var calls = 0;
      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [
          _rel('A', '777', LocalFavoriteAddStatus.added, type: FavoriteType.jm),
          _rel('A', '777', LocalFavoriteAddStatus.alreadyPresent,
              type: FavoriteType.nhentai),
        ],
        fetcher: (_, __) async {
          calls++;
          return ['详情全量'];
        },
      );
      expect(calls, 1, reason: '按 target 去重取数');
      expect(report.targets, 1);
      expect(report.written, 2);
      expect(tagsOf('A', '777', type: FavoriteType.jm), ['详情全量']);
      expect(tagsOf('A', '777', type: FavoriteType.nhentai), ['详情全量']);
    });
  });

  group('失败 / 空：跳过不写、不抛、计数正确', () {
    test('fetcher null / [] / 抛异常 → 该 target 跳过；其它 target 照常写', () async {
      await manager.addComic('A', _item('t-null', tags: const ['列表-null']));
      await manager.addComic('A', _item('t-empty', tags: const ['列表-empty']));
      await manager.addComic('A', _item('t-throw', tags: const ['列表-throw']));
      await manager.addComic('A', _item('t-ok', tags: const ['列表-ok']));

      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [
          _rel('A', 't-null', LocalFavoriteAddStatus.added),
          _rel('A', 't-empty', LocalFavoriteAddStatus.added),
          _rel('A', 't-throw', LocalFavoriteAddStatus.added),
          _rel('A', 't-ok', LocalFavoriteAddStatus.added),
        ],
        fetcher: (_, target) async {
          switch (target) {
            case 't-null':
              return null;
            case 't-empty':
              return <String>[];
            case 't-throw':
              throw StateError('boom');
            default:
              return ['详情-ok'];
          }
        },
      );

      expect(report.totalRelations, 4);
      expect(report.targets, 4);
      expect(report.fetched, 1);
      expect(report.skippedNoDetail, 3);
      expect(report.written, 1);
      expect(report.unchanged, 0);
      expect(report.failed, 0);

      expect(tagsOf('A', 't-null'), ['列表-null']);
      expect(tagsOf('A', 't-empty'), ['列表-empty']);
      expect(tagsOf('A', 't-throw'), ['列表-throw']);
      expect(tagsOf('A', 't-ok'), ['详情-ok'], reason: '一个失败不影响其它成功');
    });

    test('infoFetcher 返回空 tags 的 DTO（非 null）→ 同样跳过不写（不误写空）', () async {
      // infoFetcher 走统一入口 → target 需能通过 jm 的规范化（纯数字）。
      await manager.addComic('A', _item('101', tags: const ['列表1']));
      await manager.addComic('A', _item('102', tags: const ['列表2']));

      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [
          _rel('A', '101', LocalFavoriteAddStatus.added),
          _rel('A', '102', LocalFavoriteAddStatus.added),
        ],
        infoFetcher: (sourceKey, target) async {
          if (target == '101') {
            return OnlineDetailInfo(
              sourceKey: 'jm',
              target: '101',
              tags: const [],
              fetchedAt: DateTime(2026, 12, 20),
              title: '只有标题',
            );
          }
          return OnlineDetailInfo(
            sourceKey: 'jm',
            target: '102',
            tags: const ['详情2'],
            fetchedAt: DateTime(2026, 12, 20),
          );
        },
      );

      expect(report.targets, 2);
      expect(report.fetched, 1);
      expect(report.skippedNoDetail, 1);
      expect(report.written, 1);
      expect(report.failed, 0);
      expect(tagsOf('A', '101'), ['列表1'], reason: '空 tags DTO 不写空标签');
      expect(tagsOf('A', '102'), ['详情2']);
    });

    test('同时传 fetcher 与 infoFetcher：fetcher 优先（直通），infoFetcher 0 次', () async {
      await manager.addComic('A', _item('t1', tags: const ['列表']));
      var infoCalls = 0;
      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [_rel('A', 't1', LocalFavoriteAddStatus.added)],
        fetcher: (_, __) async => ['直通详情'],
        infoFetcher: (_, __) async {
          infoCalls++;
          return null;
        },
      );
      expect(infoCalls, 0);
      expect(report.written, 1);
      expect(tagsOf('A', 't1'), ['直通详情']);
    });
  });

  group('真实库写回 / noChange / 记录与夹不存在', () {
    test('写库为详情全量：name / author / cover / time 不变，report written=1', () async {
      await manager.addComic(
        'A',
        _item('501',
            name: '保留名称',
            author: '保留作者',
            coverPath: 'https://x.invalid/keep.jpg',
            tags: const ['列表标签']),
      );
      final before = tagsOf('A', '501');
      expect(before, ['列表标签']);
      final itemBefore =
          manager.getAllComics('A').firstWhere((c) => c.target == '501');
      final timeBefore = itemBefore.time;
      final coverBefore = itemBefore.coverPath;

      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [_rel('A', '501', LocalFavoriteAddStatus.added)],
        fetcher: (_, __) async => ['详情全量'],
      );

      expect(report.written, 1);
      expect(report.unchanged, 0);
      expect(report.failed, 0);
      final itemAfter =
          manager.getAllComics('A').firstWhere((c) => c.target == '501');
      expect(itemAfter.tags, ['详情全量']);
      expect(itemAfter.name, '保留名称');
      expect(itemAfter.author, '保留作者');
      expect(itemAfter.coverPath, coverBefore);
      expect(itemAfter.time, timeBefore);
    });

    test('库中已是同 tags → unchanged=1、failed=0、written=0、不抛', () async {
      await manager.addComic('A', _item('601', tags: const ['详情全量']));
      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [_rel('A', '601', LocalFavoriteAddStatus.alreadyPresent)],
        fetcher: (_, __) async => ['详情全量'],
      );
      expect(report.written, 0);
      expect(report.unchanged, 1);
      expect(report.failed, 0);
      expect(report.skippedNoDetail, 0);
      expect(tagsOf('A', '601'), ['详情全量']);
    });

    test('记录不存在 / folder 不存在 → unchanged，不抛、库与原夹不变、failed=0', () async {
      await manager.addComic('A', _item('701', tags: const ['原']));
      final foldersBefore = manager.folderNames;

      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [
          _rel('A', 'missing', LocalFavoriteAddStatus.added),
          _rel('不存在的夹', '701', LocalFavoriteAddStatus.added),
        ],
        fetcher: (_, __) async => ['详情'],
      );

      expect(report.fetched, 2);
      expect(report.written, 0);
      expect(report.unchanged, 2);
      expect(report.failed, 0);
      expect(manager.folderNames, foldersBefore);
      expect(tagsOf('A', '701'), ['原']);
    });
  });

  group('入参固化 / 无 context / 空入参 / 日志', () {
    test('惰性 Iterable 只遍历一次（入口 toList）；全 failed / 空 → 不取数、不写库', () async {
      final lazy = _CountingIterable([
        _rel('A', 't1', LocalFavoriteAddStatus.failed),
      ]);
      var calls = 0;
      final failedOnly = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: lazy,
        fetcher: (_, __) async {
          calls++;
          return ['详情'];
        },
      );
      expect(lazy.iterations, 1, reason: '入口 toList 固化，只遍历一次');
      expect(calls, 0);
      expect(failedOnly.totalRelations, 0);
      expect(failedOnly.targets, 0);
      expect(failedOnly.written, 0);
      expect(failedOnly.failed, 0);

      final empty = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: const [],
        fetcher: (_, __) async {
          calls++;
          return ['详情'];
        },
      );
      expect(calls, 0);
      expect(empty.totalRelations, 0);
      expect(empty.targets, 0);
    });

    test('可迭代正常写入时也只遍历一次', () async {
      await manager.addComic('A', _item('t1', tags: const ['列表']));
      final lazy = _CountingIterable([
        _rel('A', 't1', LocalFavoriteAddStatus.added),
      ]);
      final report = await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: lazy,
        fetcher: (_, __) async => ['详情'],
      );
      expect(lazy.iterations, 1);
      expect(report.totalRelations, 1);
      expect(report.written, 1);
      expect(tagsOf('A', 't1'), ['详情']);
    });

    test('不依赖 BuildContext：unawaited 启动后等事件循环完成仍落库', () async {
      await manager.addComic('A', _item('801', tags: const ['列表']));

      // 没有 context / State / mounted：fire-and-forget，之后再等它落库。
      unawaited(backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [_rel('A', '801', LocalFavoriteAddStatus.added)],
        fetcher: (_, __) async => ['详情落库'],
      ));

      for (var i = 0;
          i < 200 && tagsOf('A', '801').first != '详情落库';
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(tagsOf('A', '801'), ['详情落库']);
    });

    test('日志记录计数（totalRelations/targets/fetched/skippedNoDetail/written/unchanged/failed）', () async {
      await manager.addComic('A', _item('901', tags: const ['列表']));
      await backfillLocalFavoriteDetailTags(
        sourceKey: 'jm',
        relations: [_rel('A', '901', LocalFavoriteAddStatus.added)],
        fetcher: (_, __) async => ['详情'],
      );
      final log = lastBackfillLog();
      expect(log, isNotNull);
      expect(log, contains('totalRelations=1'));
      expect(log, contains('targets=1'));
      expect(log, contains('fetched=1'));
      expect(log, contains('skippedNoDetail=0'));
      expect(log, contains('written=1'));
      expect(log, contains('unchanged=0'));
      expect(log, contains('failed=0'));
    });
  });
}
