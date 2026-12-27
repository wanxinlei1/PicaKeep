/// 「搬一条」控制器（89 §15.7 / §15.10 T5）与 pending 持久化的测试。
///
/// 真实临时目录 + 真实 `VeneraImportStaging.build` 造 staging 库；引擎走真实
/// `VeneraMoveEngine`（可按需注入 [VeneraMoveHooks] 模拟失败）。SharedPreferences
/// 用 `setMockInitialValues` 的 InMemory store。全部普通 `test()`（非 testWidgets：
/// FakeAsync 里真实异步 IO 不会完成）。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:picakeep/foundation/venera_move.dart';
import 'package:picakeep/foundation/venera_move_controller.dart';
import 'package:picakeep/foundation/venera_move_pending.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  late Directory workspace;
  late String stagingRoot;
  late String targetRoot;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace = await Directory.systemTemp.createTemp('pk_venera_move_ctrl_');
    stagingRoot = p.join(workspace.path, 'venera_root');
    targetRoot = p.join(workspace.path, 'app_download');
    await Directory(stagingRoot).create(recursive: true);
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 SQLite 句柄偶尔延迟释放；残留交给系统临时目录清理。
    }
  });

  VeneraCoveredItem covered(String sourceKey, String comicId, String title) =>
      VeneraCoveredItem(sourceKey: sourceKey, comicId: comicId, title: title);

  Map<String, VeneraCoveredItem> coverageOf(List<VeneraCoveredItem> items) =>
      <String, VeneraCoveredItem>{
        for (final item in items) veneraDirectoryName(item.title): item,
      };

  List<Map<String, Object?>> readRows(String root) {
    final dbPath = p.join(root, 'download.db');
    if (!File(dbPath).existsSync()) return const <Map<String, Object?>>[];
    final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    try {
      final has = db.select(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'download' "
        'LIMIT 1',
      ).isNotEmpty;
      if (!has) return const <Map<String, Object?>>[];
      return <Map<String, Object?>>[
        for (final row in db.select(
          'SELECT id, title, directory, json FROM download ORDER BY rowid',
        ))
          <String, Object?>{
            'id': row['id'],
            'title': row['title'],
            'directory': row['directory'],
            'json': row['json'],
          },
      ];
    } finally {
      db.dispose();
    }
  }

  /// 在暂存根造目录（每个目录一个 1.jpg）+ 用 build 归一写入 staging 库。
  /// 返回归一后的统一 id 列表，**按 build 的实际写入顺序**（`download` 表
  /// rowid 顺序；中文目录名按 Unicode 排序，不能按入参顺序假设）。
  Future<List<String>> seedNormalized(List<String> names) async {
    for (final name in names) {
      final dir = Directory(p.join(stagingRoot, name));
      await dir.create(recursive: true);
      await File(p.join(dir.path, '1.jpg')).writeAsBytes(<int>[1, 2, 3]);
    }
    final build = await VeneraImportStaging.build(
      rootPath: stagingRoot,
      coverageIndex: coverageOf(<VeneraCoveredItem>[
        for (var i = 0; i < names.length; i++)
          covered('nhentai', '${100 + i}', names[i]),
      ]),
    );
    expect(build.normalized, names.length);
    final ids = readRows(stagingRoot)
        .map((row) => row['id']! as String)
        .toList(growable: false);
    expect(ids, hasLength(names.length));
    expect(ids.every((id) => id.startsWith('nhentai')), isTrue,
        reason: 'seedNormalized 只用于全部归一的目录');
    return ids;
  }

  VeneraMoveController makeController({
    VeneraMoveHooks? hooks,
    Future<String?> Function()? stagingRootLoader,
    Future<String> Function()? targetRootLoader,
  }) {
    final controller = VeneraMoveController(
      engineFactory: (s, t) => VeneraMoveEngine(
        stagingRoot: s,
        targetRoot: t,
        hooks: hooks,
        progressIntervalMs: 10,
      ),
      stagingRootLoader: stagingRootLoader ?? () async => stagingRoot,
      targetRootLoader: targetRootLoader ?? () async => targetRoot,
    );
    addTearDown(controller.dispose);
    return controller;
  }

  group('pending 存储（venera_move_pending.dart）', () {
    test('save / load 往返（保留字段与顺序）；空记录 / null 清键', () async {
      expect(kVeneraMovePendingPrefsKey, startsWith('venera_'));
      expect(await loadVeneraMovePending(), isNull);

      final pending = VeneraMovePending(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        pendingIds: const <String>['nhentai101', 'jm202'],
        failedIds: const <String>['jm202'],
        updatedAt: 123456,
      );
      expect(await saveVeneraMovePending(pending), isTrue);

      final loaded = await loadVeneraMovePending();
      expect(loaded, isNotNull);
      expect(loaded!.stagingRoot, stagingRoot);
      expect(loaded.targetRoot, targetRoot);
      expect(loaded.pendingIds, <String>['nhentai101', 'jm202']);
      expect(loaded.failedIds, <String>['jm202']);
      expect(loaded.updatedAt, 123456);
      expect(loaded.isEmpty, isFalse);

      // 空记录（无任何 id）写入会清键。
      expect(
        await saveVeneraMovePending(
          VeneraMovePending(stagingRoot: stagingRoot, targetRoot: targetRoot),
        ),
        isTrue,
      );
      expect(await loadVeneraMovePending(), isNull);

      // save(null) 也清键。
      await saveVeneraMovePending(pending);
      expect(await loadVeneraMovePending(), isNotNull);
      expect(await saveVeneraMovePending(null), isTrue);
      expect(await loadVeneraMovePending(), isNull);
    });

    test('parse：损坏 / 缺根 / 无 id → null；id 去空去重保序', () {
      expect(parseVeneraMovePending(null), isNull);
      expect(parseVeneraMovePending(''), isNull);
      expect(parseVeneraMovePending('   '), isNull);
      expect(parseVeneraMovePending('不是 json'), isNull);
      expect(parseVeneraMovePending('[]'), isNull);
      expect(parseVeneraMovePending('{}'), isNull);
      expect(
        parseVeneraMovePending(
          jsonEncode(<String, Object?>{
            'stagingRoot': '',
            'targetRoot': targetRoot,
            'pendingIds': <String>['a'],
          }),
        ),
        isNull,
        reason: '缺根 → 不可续跑提示',
      );
      expect(
        parseVeneraMovePending(
          jsonEncode(<String, Object?>{
            'stagingRoot': stagingRoot,
            'targetRoot': targetRoot,
            'pendingIds': <String>[],
            'failedIds': <String>[],
          }),
        ),
        isNull,
        reason: '没有任何 id 的记录视为空',
      );

      final parsed = parseVeneraMovePending(
        jsonEncode(<String, Object?>{
          'stagingRoot': ' $stagingRoot ',
          'targetRoot': targetRoot,
          'pendingIds': <Object?>[' b ', 'a', 'b', '', null, '  '],
          'failedIds': <Object?>['a', 'a'],
          'updatedAt': '42',
        }),
      );
      expect(parsed, isNotNull);
      expect(parsed!.stagingRoot, stagingRoot, reason: '根去首尾空白');
      expect(parsed.pendingIds, <String>['b', 'a']);
      expect(parsed.failedIds, <String>['a']);
      expect(parsed.updatedAt, 42);
      expect(
        parseVeneraMovePending(
          jsonEncode(<String, Object?>{
            'stagingRoot': stagingRoot,
            'targetRoot': targetRoot,
            'pendingIds': <String>['x'],
            'schema': 999,
          }),
        ),
        isNotNull,
        reason: '未知 schema 但字段可读：按当前口径读，不丢记录',
      );
    });

    test('copyWith 只改给定字段；toJson 含 schema / 两根 / 两个清单', () {
      const base = VeneraMovePending(
        stagingRoot: 's',
        targetRoot: 't',
        pendingIds: <String>['a'],
        failedIds: <String>['a'],
        updatedAt: 5,
      );
      final next = base.copyWith(
        pendingIds: const <String>['b'],
        failedIds: const <String>[],
        updatedAt: 6,
      );
      expect(next.stagingRoot, 's');
      expect(next.targetRoot, 't');
      expect(next.pendingIds, <String>['b']);
      expect(next.failedIds, isEmpty);
      expect(next.updatedAt, 6);
      expect(next.isEmpty, isFalse);
      final json = next.toJson();
      expect(json['schema'], VeneraMovePending.schemaVersion);
      expect(json['stagingRoot'], 's');
      expect(json['targetRoot'], 't');
      expect(json['pendingIds'], <String>['b']);
    });
  });

  group('VeneraMoveController：基本状态与成功路径', () {
    test('初始 idle / hasPending=false / 单例存在', () async {
      final c = makeController();
      expect(c.status, VeneraMoveStatus.idle);
      expect(c.isRunning, isFalse);
      expect(c.isCancelling, isFalse);
      expect(c.isBusy, isFalse);
      expect(c.progress, isNull);
      expect(c.result, isNull);
      expect(c.errorMessage, isNull);
      expect(c.hasPending, isFalse);
      expect(await c.refreshPending(), isFalse);
      expect(VeneraMoveController.instance, isA<VeneraMoveController>());
    });

    test('start() 全部成功：running → done；进度帧、监听器、结果、pending 清空', () async {
      final ids = await seedNormalized(<String>['A作品', 'B作品']);
      final c = makeController();
      var notifications = 0;
      final frames = <VeneraMoveProgress>[];
      final statuses = <VeneraMoveStatus>[];
      c.addListener(() {
        notifications++;
        final progress = c.progress;
        if (progress != null) frames.add(progress);
        if (statuses.isEmpty || statuses.last != c.status) statuses.add(c.status);
      });

      final result = await c.start();
      expect(result.moved, 2);
      expect(result.failed, 0);
      expect(result.skipped, 0);
      expect(result.stopped, isFalse);
      expect(result.totalEntries, 2);
      expect(c.status, VeneraMoveStatus.done);
      expect(c.isRunning, isFalse);
      expect(c.isBusy, isFalse);
      expect(c.result, same(result));
      expect(c.errorMessage, isNull);
      expect(c.progress, isNotNull);
      expect(c.progress!.isComplete, isTrue);
      expect(c.progress!.movedEntries, 2);
      expect(c.hasPending, isFalse);
      expect(await loadVeneraMovePending(), isNull);
      expect(notifications, greaterThan(3));
      expect(statuses, containsAllInOrder(<VeneraMoveStatus>[
        VeneraMoveStatus.running,
        VeneraMoveStatus.done,
      ]));
      expect(frames, isNotEmpty);
      expect(
        frames.any((f) => f.totalEntries == 2 && f.doneEntries == 0),
        isTrue,
        reason: '应上报 0/2 起始帧',
      );
      expect(frames.last.doneEntries, 2);
      expect(frames.last.totalEntries, 2);
      expect(readRows(targetRoot).map((r) => r['id']), ids);
      expect(readRows(stagingRoot), isEmpty);
      expect(File(p.join(targetRoot, '.nomedia')).existsSync(), isTrue);
    });

    test('start() 目标已配置为空 → error 状态；不写 pending', () async {
      final c = makeController(targetRootLoader: () async => '');
      final result = await c.start();
      expect(c.status, VeneraMoveStatus.error);
      expect(c.errorMessage, contains('无法确定本应用下载目录'));
      expect(result.totalEntries, 0);
      expect(c.hasPending, isFalse);
      expect(await loadVeneraMovePending(), isNull);
    });

    test('start() 未配置暂存根（null）→ error 状态；可通过参数覆盖根', () async {
      final ids = await seedNormalized(<String>['作品']);
      final c = makeController(stagingRootLoader: () async => null);
      final result = await c.start();
      expect(c.status, VeneraMoveStatus.error);
      expect(c.errorMessage, contains('尚未选择 venera 下载目录'));
      expect(result.totalEntries, 0);

      // 显式传两个根 → 正常跑（不被缓存/上一次 error 影响）。
      final retried = await c.start(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
      );
      expect(retried.moved, 1);
      expect(c.status, VeneraMoveStatus.done);
      expect(c.errorMessage, isNull);
      expect(readRows(targetRoot).map((r) => r['id']), ids);
    });

    test('staging 根不存在 / 清单为空 → done 且空结果，不建目标根', () async {
      final c = makeController(
        stagingRootLoader: () async => p.join(workspace.path, '没有这个根'),
      );
      final result = await c.start();
      expect(c.status, VeneraMoveStatus.done);
      expect(result.totalEntries, 0);
      expect(result.moved, 0);
      expect(result.entries, isEmpty);
      expect(c.hasPending, isFalse);
      expect(Directory(targetRoot).existsSync(), isFalse);
    });

    test('根配置非法（两参数相同）→ error：ArgumentError 被转成状态', () async {
      final c = makeController();
      final result = await c.start(
        stagingRoot: stagingRoot,
        targetRoot: stagingRoot,
      );
      expect(c.status, VeneraMoveStatus.error);
      expect(c.errorMessage, contains('不能是同一个目录'));
      expect(result.totalEntries, 0);
    });
  });

  group('VeneraMoveController：失败 / pending / 续跑', () {
    test('有失败条目 → done + pending 记失败 id；重启后 refreshPending 看到；重试成功清空', () async {
      final ids = await seedNormalized(<String>['失败作品']);
      var failWrite = true;
      final hooks = VeneraMoveHooks(
        beforeStep: (step, path) async {
          if (failWrite && step == VeneraMoveSteps.beforeWriteRow) {
            throw StateError('模拟写库失败');
          }
        },
      );
      final c = makeController(hooks: hooks);
      final result = await c.start();
      expect(result.failed, 1);
      expect(result.moved, 0);
      expect(c.status, VeneraMoveStatus.done, reason: '跑完（含失败）不是 error');
      expect(c.hasPending, isTrue);
      expect(c.pending!.pendingIds, ids);
      expect(c.pending!.failedIds, ids);
      expect(c.pending!.stagingRoot, stagingRoot);
      expect(c.pending!.targetRoot, targetRoot);
      expect(readRows(targetRoot), isEmpty);
      expect(await Directory(p.join(stagingRoot, '失败作品')).exists(), isTrue);

      final saved = await loadVeneraMovePending();
      expect(saved, isNotNull);
      expect(saved!.pendingIds, ids);
      expect(saved.failedIds, ids);
      expect(saved.stagingRoot, stagingRoot);
      expect(saved.targetRoot, targetRoot);

      // 模拟重启：新控制器一开始不知道，refreshPending 后查到。
      failWrite = false;
      final restarted = makeController(hooks: hooks);
      expect(restarted.hasPending, isFalse);
      expect(restarted.status, VeneraMoveStatus.idle);
      expect(await restarted.refreshPending(), isTrue);
      expect(restarted.status, VeneraMoveStatus.idle, reason: '读盘不改运行状态');
      expect(restarted.hasPending, isTrue);
      expect(restarted.pending!.pendingIds, ids);

      // 续跑：幂等重跑失败条目 → 成功，pending 清空。
      final retry = await restarted.start();
      expect(retry.moved, 1);
      expect(retry.failed, 0);
      expect(restarted.status, VeneraMoveStatus.done);
      expect(restarted.hasPending, isFalse);
      expect(await loadVeneraMovePending(), isNull);
      expect(readRows(targetRoot).map((r) => r['id']), ids);
    });

    test('取消：条目边界停 → cancelled、已搬保留、pending 记剩余 id；续跑补齐', () async {
      final ids = await seedNormalized(<String>['A作品', 'B作品', 'C作品']);
      final c = makeController();
      var cancelSent = false;
      c.addListener(() {
        if (!cancelSent && c.progress?.doneEntries == 1) {
          cancelSent = true;
          c.cancel();
          c.cancel(); // 幂等
          expect(c.isCancelling, isTrue);
        }
      });

      final result = await c.start();
      expect(cancelSent, isTrue);
      expect(result.stopped, isTrue);
      expect(result.moved, 1);
      expect(result.entries, hasLength(1));
      expect(result.remainingIds, ids.skip(1).toList());
      expect(c.status, VeneraMoveStatus.cancelled);
      expect(c.isRunning, isFalse);
      expect(c.isCancelling, isFalse);
      expect(c.result!.stopped, isTrue);
      expect(c.hasPending, isTrue);
      expect(c.pending!.pendingIds, ids.skip(1).toList());
      expect(c.pending!.failedIds, isEmpty);
      expect(readRows(targetRoot).map((r) => r['id']), ids.take(1).toList());
      expect(
        readRows(stagingRoot).map((r) => r['id']).toSet(),
        ids.skip(1).toSet(),
      );

      // 续跑（不取消）：剩下两条搬完，pending 清空。
      final retry = await c.start();
      expect(retry.moved, 2);
      expect(retry.stopped, isFalse);
      expect(c.status, VeneraMoveStatus.done);
      expect(c.hasPending, isFalse);
      expect(await loadVeneraMovePending(), isNull);
      expect(readRows(targetRoot).map((r) => r['id']).toSet(), ids.toSet());
      expect(readRows(stagingRoot), isEmpty);
    });

    test('取消后的失败项与剩余项一起进 pending；failedIds 只含失败', () async {
      final ids = await seedNormalized(<String>['A作品', 'B作品', 'C作品']);
      var failSecond = true;
      final hooks = VeneraMoveHooks(
        beforeStep: (step, path) async {
          // 第二条（B作品）写行时失败。
          if (failSecond &&
              step == VeneraMoveSteps.beforeWriteRow &&
              path.contains('B作品')) {
            failSecond = false;
            throw StateError('模拟第二条失败');
          }
        },
      );
      final c = makeController(hooks: hooks);
      var cancelSent = false;
      c.addListener(() {
        if (!cancelSent && c.progress?.doneEntries == 2) {
          cancelSent = true;
          c.cancel();
        }
      });
      final result = await c.start();
      expect(cancelSent, isTrue);
      expect(result.stopped, isTrue);
      expect(result.entries, hasLength(2));
      expect(result.entries[0].moved, isTrue);
      expect(result.entries[1].failed, isTrue);
      expect(result.remainingIds, <String>[ids[2]]);
      expect(c.status, VeneraMoveStatus.cancelled);
      expect(c.pending!.pendingIds, <String>[ids[1], ids[2]]);
      expect(c.pending!.failedIds, <String>[ids[1]]);
    });

    test('clearPending()：清内存与持久化；refreshPending 读回', () async {
      await saveVeneraMovePending(
        VeneraMovePending(
          stagingRoot: stagingRoot,
          targetRoot: targetRoot,
          pendingIds: const <String>['x1'],
          failedIds: const <String>['x1'],
          updatedAt: 1,
        ),
      );
      final c = makeController();
      expect(await c.refreshPending(), isTrue);
      expect(c.hasPending, isTrue);
      expect(c.pending!.pendingIds, <String>['x1']);
      await c.clearPending();
      expect(c.hasPending, isFalse);
      expect(c.pending, isNull);
      expect(await loadVeneraMovePending(), isNull);
      expect(await c.refreshPending(), isFalse);
    });

    test('运行中 refreshPending 不覆盖内存态；防重入的 start 直接返回上一轮结果', () async {
      await seedNormalized(<String>['作品甲', '作品乙']);
      final c = makeController();
      var injected = false;
      Future<bool>? refreshDuringRun;
      Future<VeneraMoveResult>? reentrantStart;
      c.addListener(() {
        if (injected || c.status != VeneraMoveStatus.running) return;
        if (c.progress == null) return;
        injected = true;
        refreshDuringRun = c.refreshPending();
        reentrantStart = c.start();
      });
      final first = await c.start();
      expect(injected, isTrue);
      expect(first.moved, 2);
      expect(await refreshDuringRun!, isTrue, reason: '运行中 refresh 返回当前 hasPending');
      expect(
        (await reentrantStart!).totalEntries,
        0,
        reason: '重入 start 不启动第二轮，返回占位空结果（此时还没有上一轮结果）',
      );
      expect(c.status, VeneraMoveStatus.done);
      expect(c.result, same(first));
      expect(readRows(targetRoot), hasLength(2));
    });
  });

  group('VeneraMoveController：moveOne 单条', () {
    test('moveOne()：只搬指定一条，成功 / 跳过会从 pending 销账；已搬 / 不存在 → failed', () async {
      final ids = await seedNormalized(<String>['作品甲', '作品乙']);
      var failAll = true;
      final hooks = VeneraMoveHooks(
        beforeStep: (step, path) async {
          if (failAll && step == VeneraMoveSteps.beforeWriteRow) {
            throw StateError('模拟写库失败');
          }
        },
      );
      final c = makeController(hooks: hooks);
      // 先让两条都失败，制造 pending。
      final result = await c.start();
      expect(result.failed, 2);
      expect(c.hasPending, isTrue);
      expect(c.pending!.pendingIds, ids);
      expect(c.pending!.failedIds, ids);

      // 修好 → 单条搬第一条：只剩第二条在 pending。
      failAll = false;
      final one = await c.moveOne(ids[0]);
      expect(one.moved, isTrue);
      expect(one.id, ids[0]);
      expect(c.hasPending, isTrue);
      expect(c.pending!.pendingIds, <String>[ids[1]]);
      expect(
        c.pending!.failedIds,
        <String>[ids[1]],
        reason: '成功搬走的 id 从失败清单销账；未搬的第 2 条仍是上次的失败项',
      );
      expect(c.status, VeneraMoveStatus.done, reason: 'moveOne 不改批量状态');
      expect(readRows(targetRoot).map((r) => r['id']), <String>[ids[0]]);

      // 再搬第二条：pending 清空。
      final two = await c.moveOne(ids[1]);
      expect(two.moved, isTrue);
      expect(c.hasPending, isFalse);
      expect(await loadVeneraMovePending(), isNull);

      // 已搬走的再 moveOne → failed（暂存库里没有记录）。
      final again = await c.moveOne(ids[0]);
      expect(again.failed, isTrue);
      expect(again.reason, contains('没有这条下载记录'));

      // 空 id / 不存在。
      expect((await c.moveOne('  ')).failed, isTrue);
      expect((await c.moveOne('nope')).failed, isTrue);
      expect(readRows(targetRoot), hasLength(2));
    });

    test('moveOne()：未归一 id → failed 原因「尚未归一」；不产生文件/行', () async {
      await Directory(p.join(stagingRoot, '无线索作品')).create(recursive: true);
      await File(p.join(stagingRoot, '无线索作品', '1.jpg')).writeAsBytes(<int>[1]);
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: const <String, VeneraCoveredItem>{},
      );
      final rawId = readRows(stagingRoot).single['id']! as String;
      expect(rawId, startsWith('venera_'));
      final c = makeController();
      final r = await c.moveOne(rawId);
      expect(r.failed, isTrue);
      expect(r.reason, contains('尚未归一'));
      expect(readRows(targetRoot), isEmpty);
      expect(Directory(p.join(stagingRoot, '无线索作品')).existsSync(), isTrue);
    });

    test('moveOne()：批量搬迁进行中 → 拒绝（failed），不并发写', () async {
      final ids = await seedNormalized(<String>['作品丙']);
      final c = makeController();
      Future<VeneraMoveEntryResult>? duringRun;
      c.addListener(() {
        if (duringRun == null &&
            c.status == VeneraMoveStatus.running &&
            c.progress != null) {
          duringRun = c.moveOne(ids[0]);
        }
      });
      final result = await c.start();
      expect(result.moved, 1);
      expect(duringRun, isNotNull);
      final rejected = await duringRun!;
      expect(rejected.failed, isTrue);
      expect(rejected.reason, contains('已有搬迁任务进行中'));
    });

    test('moveOne()：配置缺失 → failed（不抛）', () async {
      final c = makeController(stagingRootLoader: () async => '');
      final r = await c.moveOne('nhentai100');
      expect(r.failed, isTrue);
      expect(r.reason, contains('尚未选择 venera 下载目录'));
    });
  });

  group('VeneraMoveController：异常路径', () {
    test('引擎 list 抛错（staging 库损坏）→ error 状态，errorMessage 留原因', () async {
      // 造一个损坏的 download.db。
      final dbPath = p.join(stagingRoot, 'download.db');
      await File(dbPath).writeAsBytes(utf8.encode('这不是一个 SQLite 数据库' * 8));
      // 让 listMovableEntries 能进入（源目录存在与否不影响读库）。
      await Directory(p.join(stagingRoot, '作品')).create(recursive: true);
      final c = makeController();
      final result = await c.start();
      expect(c.status, VeneraMoveStatus.error);
      expect(c.errorMessage, isNotNull);
      expect(result.totalEntries, 0);
      expect(c.isRunning, isFalse);
    });

    test('引擎工厂抛非 ArgumentError → error 状态', () async {
      final c = VeneraMoveController(
        engineFactory: (s, t) => throw StateError('模拟引擎初始化失败'),
        stagingRootLoader: () async => stagingRoot,
        targetRootLoader: () async => targetRoot,
      );
      addTearDown(c.dispose);
      final result = await c.start();
      expect(c.status, VeneraMoveStatus.error);
      expect(c.errorMessage, contains('初始化搬迁失败'));
      expect(result.totalEntries, 0);
    });
  });

  group('与下载库模型对齐', () {
    test('搬过来的行能被 CustomDownloadedItem.fromJson 读回（id/sourceKey/comicId）', () async {
      await Directory(p.join(stagingRoot, '模型对齐作品')).create(recursive: true);
      await File(p.join(stagingRoot, '模型对齐作品', '1.jpg'))
          .writeAsBytes(<int>[1]);
      await VeneraImportStaging.build(
        rootPath: stagingRoot,
        coverageIndex: coverageOf(<VeneraCoveredItem>[
          covered('jm', '350234', '模型对齐作品'),
        ]),
      );
      final c = makeController();
      final r = await c.start();
      expect(r.moved, 1);
      final row = readRows(targetRoot).single;
      expect(row['id'], 'jm350234');
      expect(row['title'], '模型对齐作品');
      expect(row['directory'], '模型对齐作品');
      final json =
          jsonDecode(row['json']! as String) as Map<String, dynamic>;
      final parsed = CustomDownloadedItem.fromJson(json);
      expect(parsed.id, 'jm350234');
      expect(parsed.sourceKey, 'jm');
      expect(parsed.comicId, '350234');
    });
  });

  group('VeneraMoveController：可搬清单探测 + 数据变更通知（T6/T7 新增）', () {
    test('listMovableEntries：返回可搬清单（只读）；不改状态 / 不写 pending', () async {
      final ids = await seedNormalized(<String>['作品甲', '作品乙']);
      final c = makeController();
      final entries = await c.listMovableEntries();
      expect(
        entries.map((entry) => entry.id).toList(),
        unorderedEquals(ids),
      );
      expect(
        entries.map((entry) => entry.name).toList(),
        unorderedEquals(<String>['作品甲', '作品乙']),
      );
      expect(c.status, VeneraMoveStatus.idle, reason: '探测不改变状态机');
      expect(c.result, isNull);
      expect(c.progress, isNull);
      expect(await loadVeneraMovePending(), isNull, reason: '探测不写 pending');
      expect(readRows(targetRoot), isEmpty, reason: '探测不搬文件 / 不写目标库');
    });

    test('listMovableEntries：根可显式覆盖 loader；未配置 / loader 抛错 / 根非法 → 空清单', () async {
      final ids = await seedNormalized(<String>['作品甲']);
      final throwy = VeneraMoveController(
        engineFactory: (s, t) =>
            VeneraMoveEngine(stagingRoot: s, targetRoot: t),
        stagingRootLoader: () async => throw StateError('读配置失败'),
        targetRootLoader: () async => throw StateError('读配置失败'),
      );
      addTearDown(throwy.dispose);
      expect(await throwy.listMovableEntries(), isEmpty, reason: 'loader 抛错不抛给 UI');
      expect(
        (await throwy.listMovableEntries(
          stagingRoot: stagingRoot,
          targetRoot: targetRoot,
        ))
            .map((entry) => entry.id),
        ids,
        reason: '显式根绕过 loader',
      );
      final none = makeController(
        stagingRootLoader: () async => '',
        targetRootLoader: () async => targetRoot,
      );
      expect(await none.listMovableEntries(), isEmpty, reason: '未配置暂存根');
      final bad = makeController(
        stagingRootLoader: () async => stagingRoot,
        targetRootLoader: () async => stagingRoot,
      );
      expect(
        await bad.listMovableEntries(),
        isEmpty,
        reason: '两根相同（引擎构造抛）→ 空清单',
      );
    });

    test('onDataChanged：批量结束有搬成 → 通知一次；空清单 → 不通知', () async {
      var calls = 0;
      final c = VeneraMoveController(
        engineFactory: (s, t) =>
            VeneraMoveEngine(stagingRoot: s, targetRoot: t),
        stagingRootLoader: () async => stagingRoot,
        targetRootLoader: () async => targetRoot,
        onDataChanged: () => calls++,
      );
      addTearDown(c.dispose);
      expect(await c.listMovableEntries(), isEmpty);
      await c.start(); // 空清单 → done 0 条
      expect(calls, 0, reason: '没有搬成任何条目不发通知');
      await seedNormalized(<String>['通知作品']);
      final result = await c.start();
      expect(result.moved, 1);
      expect(calls, 1);
    });

    test('onDataChanged：moveOne 成功 → 通知一次；失败不通知', () async {
      final ids = await seedNormalized(<String>['单条作品甲', '单条作品乙']);
      var calls = 0;
      final c = VeneraMoveController(
        engineFactory: (s, t) =>
            VeneraMoveEngine(stagingRoot: s, targetRoot: t),
        stagingRootLoader: () async => stagingRoot,
        targetRootLoader: () async => targetRoot,
        onDataChanged: () => calls++,
      );
      addTearDown(c.dispose);
      final moved = await c.moveOne(ids[0]);
      expect(moved.moved, isTrue);
      expect(calls, 1);
      final moved2 = await c.moveOne(ids[1]);
      expect(moved2.moved, isTrue);
      expect(calls, 2);
      final again = await c.moveOne(ids[0]);
      expect(again.failed, isTrue);
      expect(calls, 2, reason: '失败不通知');
    });
  });
}
