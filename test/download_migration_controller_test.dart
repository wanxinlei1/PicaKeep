/// 078 §P0-1：`DownloadMigrationController` 的 pending 持久化契约。
///
/// 只测 controller 自己的行为（继承/写回/销账/外层异常），不碰真实搬移：
/// 搬移由 `test/download_directory_migration_test.dart` 覆盖，这里用
/// `debugDownloadMigrationRunner` 注入结果。
///
/// 末尾「落相册可见性前后的目标库硬断言」组例外：它需要真实的
/// `download.db` 才能量出 `beforeRows=3 → afterRows=null` 这个跨越。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_media_visibility.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/migration_marker_io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 本文件新增的库闸门用例要读真实 `download.db`：桌面端没有
  // `sqlite3_flutter_libs` 的打包库，必须指到仓库里的 dll。
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  final controller = DownloadMigrationController.instance;
  late String previousDownloadRoot;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    previousDownloadRoot = appdata.settings[22];
    // 088 P1-3：controller.start 现在校验 settings[22] == to；这些用例不测
    // 设置写回，统一让配置已经指向默认的 `/new`。
    appdata.settings[22] = '/new';
  });

  tearDown(() {
    debugDownloadMigrationRunner = null;
    debugResetDownloadMediaVisibility();
    debugResetMediaGateProbe();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(kMigrationMediaChannel, null);
    appdata.settings[22] = previousDownloadRoot;
  });

  DownloadMigrationResult result({
    List<String> failures = const <String>[],
    List<String> failedNames = const <String>[],
    List<String> cleanupPendingNames = const <String>[],
    DownloadDatabaseStatus databaseStatus = DownloadDatabaseStatus.ok,
  }) =>
      DownloadMigrationResult(
        movedEntries: 1,
        skippedEntries: 0,
        failures: failures,
        stopped: false,
        failedNames: failedNames,
        cleanupPendingNames: cleanupPendingNames,
        // P2-1：databaseSettled 收紧后，注入的结果必须显式声明库已到位，
        // 否则所有"清 pending"用例都会按未验证库保留记录。
        databaseStatus: databaseStatus,
      );

  group('PendingDownloadMigration JSON', () {
    test('旧记录（只有 from/to）→ 两个空列表，不丢记录', () {
      final pending = PendingDownloadMigration.fromJson(
          <String, Object?>{'from': '/old', 'to': '/new'});
      expect(pending, isNotNull);
      expect(pending!.failedEntries, isEmpty);
      expect(pending.cleanupPending, isEmpty);
    });

    test('新记录带两个集合 → 原样往返', () {
      const original = PendingDownloadMigration(
        from: '/old',
        to: '/new',
        failedEntries: <String>['B'],
        cleanupPending: <String>['A'],
      );
      final restored = PendingDownloadMigration.fromJson(original.toJson())!;
      expect(restored.from, '/old');
      expect(restored.to, '/new');
      expect(restored.failedEntries, ['B']);
      expect(restored.cleanupPending, ['A']);
      expect(
          original.toJson()['schema'], PendingDownloadMigration.schemaVersion);
    });

    test('非法名字被清洗：空串/./../含路径分隔符，去重，超上限截断', () {
      final pending = PendingDownloadMigration.fromJson(<String, Object?>{
        'from': '/old',
        'to': '/new',
        'failedEntries': <Object?>[
          '',
          '  ',
          '.',
          '..',
          'a/b',
          r'a\b',
          'ok',
          'ok',
          '另一个',
        ],
        'cleanupPending': <Object?>['c'],
      })!;
      expect(pending.failedEntries, ['ok', '另一个']);
      expect(pending.cleanupPending, ['c']);
    });

    test('缺 from/to 的记录返回 null（无法定位迁移）', () {
      expect(PendingDownloadMigration.fromJson(<String, Object?>{'from': ''}),
          isNull);
      expect(PendingDownloadMigration.fromJson('not a map'), isNull);
    });
  });

  group('start：继承与写回', () {
    test('同 from/to 时继承旧失败集合，并作为 retryEntries/cleanupEntries 传入', () async {
      await controller.loadPending();
      // 先模拟"上次失败"留下的记录。
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'download_migration_pending',
        jsonEncode(const PendingDownloadMigration(
          from: '/old',
          to: '/new',
          failedEntries: <String>['B'],
          cleanupPending: <String>['A'],
        ).toJson()),
      );
      await controller.loadPending();
      expect(controller.pending, isNotNull);

      Set<String>? seenRetry;
      Set<String>? seenCleanup;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        seenRetry = retryEntries;
        seenCleanup = cleanupEntries;
        return result(
            failedNames: const <String>['B'],
            cleanupPendingNames: const <String>['A']);
      };

      await controller.start(from: '/old', to: '/new');

      expect(seenRetry, {'B'});
      expect(seenCleanup, {'A'});
      // 结果仍有失败 → pending 保留失败名。
      expect(controller.pending!.failedEntries, ['B']);
      expect(controller.pending!.cleanupPending, ['A']);
    });

    test('不同 from/to 时不继承旧集合（避免误删/误跳过）', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'download_migration_pending',
        jsonEncode(const PendingDownloadMigration(
          from: '/old',
          to: '/new',
          failedEntries: <String>['B'],
          cleanupPending: <String>['A'],
        ).toJson()),
      );
      await controller.loadPending();

      Set<String>? seenRetry;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        seenRetry = retryEntries;
        return result();
      };

      appdata.settings[22] = '/elsewhere';
      await controller.start(from: '/other', to: '/elsewhere');
      expect(seenRetry, isNull);
    });

    test('旧目录确认为空且无失败 → 清 pending', () async {
      final empty = await Directory.systemTemp.createTemp('pk078_empty_');
      addTearDown(() => empty.delete(recursive: true));
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async =>
          result();

      final target = p.join(empty.path, 'new');
      appdata.settings[22] = target;
      await controller.start(from: empty.path, to: target);
      expect(controller.pending, isNull);
    });

    test('旧目录仍有条目 → 保留 pending', () async {
      final source = await Directory.systemTemp.createTemp('pk078_left_');
      addTearDown(() => source.delete(recursive: true));
      await File(p.join(source.path, 'comic.jpg')).writeAsString('X');
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
        required bool deleteSourceAsWeGo,
      }) async =>
          result();

      final target = p.join(source.path, 'new');
      appdata.settings[22] = target;
      await controller.start(from: source.path, to: target);
      expect(controller.pending, isNotNull);
    });

    test('downloadEntriesState == unknown（父目录也不在）→ 保留 pending', () async {
      final gone = p.join(Directory.systemTemp.path, 'pk078_unmounted', 'dl');
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
        required bool deleteSourceAsWeGo,
      }) async =>
          result();

      final target = p.join(gone, 'new');
      appdata.settings[22] = target;
      await controller.start(from: gone, to: target);
      expect(controller.pending, isNotNull, reason: 'unknown 不得当空清记录');
    });

    test('runner 抛外层异常 → pending 不清、旧失败集合仍在、异常 rethrow', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'download_migration_pending',
        jsonEncode(const PendingDownloadMigration(
          from: '/old',
          to: '/new',
          failedEntries: <String>['B'],
          cleanupPending: <String>['A'],
        ).toJson()),
      );
      await controller.loadPending();

      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async =>
          throw const DownloadMigrationException('源目录或目标目录为空');

      await expectLater(
        controller.start(from: '/old', to: '/new'),
        throwsA(isA<DownloadMigrationException>()),
      );
      expect(controller.pending, isNotNull, reason: '异常路径不得清 pending');
      expect(controller.pending!.failedEntries, ['B']);
      expect(controller.pending!.cleanupPending, ['A']);
      expect(controller.isRunning, isFalse);
    });

    test('重启模拟：第一次失败写 pending → 重新 loadPending → 第二次仍带失败集合', () async {
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async =>
          result(
              failures: const <String>['B: 失败'],
              failedNames: const <String>['B']);

      // 用一个"父目录存在、源目录不存在"的路径 → 三态 empty，但因为有失败仍保留。
      final root = await Directory.systemTemp.createTemp('pk078_restart_');
      addTearDown(() => root.delete(recursive: true));
      final from = p.join(root.path, 'old');
      final target = p.join(root.path, 'new');
      appdata.settings[22] = target;
      await controller.start(from: from, to: target);
      expect(controller.pending!.failedEntries, ['B']);

      // 模拟进程重启：新 controller 从 prefs 读回来（单例复用，但 loadPending
      // 会重新解析 prefs，等价于冷启动路径）。
      final restored = await controller.loadPending();
      expect(restored!.failedEntries, ['B']);

      Set<String>? seenRetry;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        seenRetry = retryEntries;
        return result();
      };
      appdata.settings[22] = target;
      await controller.start(from: from, to: target);
      expect(seenRetry, {'B'});
    });

    // 复查 S5：低存储模式不消费 `cleanupEntries`，也不应把上一轮默认模式
    // 留下的待清理集合写回 pending（否则会变成永远清不掉的死数据）。
    test('低存储模式：cleanupEntries 传 null，pending 的 cleanupPending 写空', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'download_migration_pending',
        jsonEncode(const PendingDownloadMigration(
          from: '/old',
          to: '/new',
          failedEntries: <String>['B'],
          cleanupPending: <String>['A'],
        ).toJson()),
      );
      await controller.loadPending();
      await controller.setLowStorageMode(true);
      addTearDown(() => controller.setLowStorageMode(false));

      Set<String>? seenCleanup;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        seenCleanup = cleanupEntries;
        // 模拟低存储模式下的真实返回：只有 failedNames，没有 cleanupPendingNames。
        return result(
            failures: const <String>['B: 失败'],
            failedNames: const <String>['B']);
      };

      await controller.start(from: '/old', to: '/new');

      expect(seenCleanup, isNull, reason: '低存储模式必须忽略 cleanupEntries');
      expect(controller.pending!.failedEntries, ['B']);
      expect(controller.pending!.cleanupPending, isEmpty,
          reason: '低存储模式不得保留 cleanupPending（死数据）');
    });

    test('databaseStatus=notChecked ⇒ 不销账（P2-1 严格 settled）', () async {
      final empty = await Directory.systemTemp.createTemp('pk088_notchecked_');
      addTearDown(() => empty.delete(recursive: true));
      final target = p.join(empty.path, 'new');
      appdata.settings[22] = target;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async =>
          result(databaseStatus: DownloadDatabaseStatus.notChecked);

      await controller.start(from: empty.path, to: target);

      expect(controller.pending, isNotNull, reason: '库状态未校验不等于库已到位');
      expect(controller.pending!.databasePending, isTrue);
    });

    test('两个并发 start 只有一个进 runner（P1-2）', () async {
      final source = await Directory.systemTemp.createTemp('pk088_race_');
      addTearDown(() => source.delete(recursive: true));
      await File(p.join(source.path, 'comic.jpg')).writeAsString('X');
      final target = p.join(source.path, 'new');
      appdata.settings[22] = target;

      var runnerCalls = 0;
      final release = Completer<void>();
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        runnerCalls++;
        await release.future;
        return result();
      };

      final first = controller.start(from: source.path, to: target);
      final second = await controller.start(from: source.path, to: target);

      expect(second, isNull, reason: '前置阶段的同步闸门必须挡住第二个调用');
      release.complete();
      await first;
      expect(runnerCalls, 1);
    });
  });

  group('落相册可见性前后的目标库硬断言（088 收官修复）', () {
    late Directory workspace;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('pk088_ctrl_gate_');
    });

    tearDown(() async {
      try {
        await workspace.delete(recursive: true);
      } catch (_) {
        // Windows 上可能还有句柄，留在临时目录即可。
      }
    });

    Future<void> createDownloadDb(String root, int rows) async {
      await Directory(root).create(recursive: true);
      final db = sqlite3.open(p.join(root, kDownloadDatabaseFileName));
      try {
        db.execute(
            'create table if not exists download (id text primary key);');
        for (var i = 0; i < rows; i++) {
          db.execute("insert into download (id) values ('id$i');");
        }
      } finally {
        db.dispose();
      }
    }

    test('写入迁移隔离标记期间目标库消失 ⇒ start 返回 null、不跑 runner、pending 保留', () async {
      // 复制前始终写入 .nomedia；在真实写入期间模拟目标库被外部删除。
      SharedPreferences.setMockInitialValues(<String, Object>{
        kDownloadRootMediaVisiblePrefsKey: true,
      });
      debugResetDownloadMediaVisibility();

      final from = p.join(workspace.path, 'old');
      await Directory(from).create(recursive: true);
      await File(p.join(from, 'comic.jpg')).writeAsString('X');
      final to = p.join(workspace.path, 'new');
      await createDownloadDb(to, 3);
      await File(p.join(to, 'cover.jpg')).writeAsString('IMG');
      appdata.settings[22] = to;

      var runnerRan = false;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        runnerRan = true;
        return result();
      };

      LogManager.clear();
      var markerWrites = 0;
      final migrated = await runWithMigrationMarkerWrite(
        root: to,
        body: () => controller.start(from: from, to: to),
        afterWrite: () async {
          markerWrites++;
          await File(p.join(to, kDownloadDatabaseFileName)).delete();
        },
      );

      expect(markerWrites, 1, reason: '必须在真实标记写入期间触发故障');
      expect(migrated, isNull, reason: '库在写入隔离标记期间丢了必须硬中止');
      expect(runnerRan, isFalse, reason: '中止时不得把文件搬到残缺的目标上');
      expect(controller.isRunning, isFalse, reason: '中止后必须回到可重试状态');
      expect(controller.pending, isNotNull, reason: '中止不得销账');
      expect(downloadMediaGateProbe.blocked, isTrue);
      expect(downloadMediaGateProbe.beforeRows, 3, reason: '写入标记之前库是读得到的');
      expect(downloadMediaGateProbe.afterRows, isNull);
      expect(File(p.join(from, 'comic.jpg')).existsSync(), isTrue,
          reason: '源内容一个字节都不能动');
      expect(LogManager.logs.any((log) => log.content.contains('落相册可见性后目标库丢失')),
          isTrue,
          reason: '中止必须留一行可追溯的日志');
    });

    test('目标本来就没有库 ⇒ 不判丢库，正常跑 runner', () async {
      final from = p.join(workspace.path, 'old');
      await Directory(from).create(recursive: true);
      final to = p.join(workspace.path, 'new');
      appdata.settings[22] = to;
      var runnerRan = false;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        runnerRan = true;
        return result();
      };

      await controller.start(from: from, to: to);

      expect(runnerRan, isTrue);
      expect(downloadMediaGateProbe.blocked, isFalse);
      expect(downloadMediaGateProbe.beforeRows, isNull,
          reason: '库本来就不存在，这一步不可能"丢库"');
    });
  });
}
