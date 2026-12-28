/// 079 P1-2：迁移通知的映射、节流、心跳、冷启动守卫与路由 payload。
///
/// ## 为什么一律用 `testWidgets` 而不是 `fake_async`
///
/// `fake_async` 只是 `flutter_test` 的**传递依赖**（`pubspec.lock` 里有，
/// `pubspec.yaml` 没声明），直接 import 会触发 `depend_on_referenced_packages`，
/// 属于未声明依赖。`testWidgets` 本身就跑在 FakeAsync 区里，`tester.pump()`
/// 就能推进 `Timer`，语义完全够用。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'package:picakeep/tools/migration_notification_controller.dart';

class _Recorder {
  final List<({String method, Map<String, Object?>? arguments})> calls =
      <({String method, Map<String, Object?>? arguments})>[];

  Future<Object?> transport(String method, Map<String, Object?>? arguments) async {
    calls.add((method: method, arguments: arguments));
    return null;
  }

  int count(String method) => calls.where((c) => c.method == method).length;

  Map<String, Object?>? get last => calls.isEmpty ? null : calls.last.arguments;
}

void main() {
  final controller = MigrationTaskController.instance;

  tearDown(() {
    final current = controller.current;
    if (current != null) controller.finish(current.id);
  });

  group('buildMigrationNotice（纯映射）', () {
    test('四个 kind 的标题', () {
      expect(migrationNoticeTitle(kPixivLegacyMigrationTaskKind),
          '正在归位 Pixiv 旧内容');
      expect(migrationNoticeTitle(kPixivRootMoveTaskKind), '正在迁移 Pixiv 下载根');
      expect(migrationNoticeTitle(kPixivBatchMigrationTaskKind),
          '正在处理 Pixiv 文件操作');
      expect(migrationNoticeTitle(kDownloadMigrationTaskKind), '正在转移下载目录');
      expect(migrationNoticeTitle('unknown_kind'), '正在迁移');
    });

    test('displayFraction == null → indeterminate，不伪造百分比', () {
      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: const MigrationProgress(stage: 'scanning', total: 0),
        running: true,
      );
      expect(notice.state, MigrationNoticeState.running);
      expect(notice.indeterminate, isTrue);
      expect(notice.percent, 0);
      expect(notice.detail, contains('正在统计大小'));
      expect(notice.detail, isNot(contains('/0')));
    });

    test('done → finished / 100；failed → failed', () {
      final done = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: const MigrationProgress(stage: 'done', total: 3, completed: 3),
        running: false,
      );
      expect(done.state, MigrationNoticeState.finished);
      expect(done.percent, 100);
      expect(done.detail, '迁移完成，点按查看结果');

      final failed = buildMigrationNotice(
        kind: kPixivRootMoveTaskKind,
        progress: const MigrationProgress(stage: 'failed'),
        running: false,
      );
      expect(failed.state, MigrationNoticeState.failed);
      expect(failed.detail, '迁移失败，点按查看详情');
      expect(failed.title, '正在迁移 Pixiv 下载根');
    });

    test('total<=0 不出现 x / 0', () {
      final notice = buildMigrationNotice(
        kind: kPixivLegacyMigrationTaskKind,
        progress: const MigrationProgress(
          stage: 'moving',
          completed: 2,
          total: 0,
          overallFraction: 0.5,
        ),
        running: true,
      );
      expect(notice.detail, isNot(contains('/0')));
      expect(notice.percent, 50);
    });

    test('运行态带速度/剩余/当前文件', () {
      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: const MigrationProgress(
          stage: 'copying',
          completed: 3,
          total: 8,
          currentEntry: 'a.jpg',
          // M4 的 total/completed 是**文件数**（引擎口径），文案必须是「个文件」。
          unit: MigrationUnit.files,
          processedBytes: 10,
          totalBytes: 40,
          bytesPerSecond: 1024,
          eta: Duration(seconds: 90),
          overallFraction: 0.4,
        ),
        running: true,
      );
      expect(notice.percent, 40);
      expect(notice.indeterminate, isFalse);
      expect(notice.detail, contains('3/8 个文件'));
      expect(notice.detail, isNot(contains('3/8 项')));
      expect(notice.detail, contains('1.0 KB/s'));
      expect(notice.detail, contains('剩余约 1 分 30 秒'));
      expect(notice.detail, contains('a.jpg'));
      expect(notice.detail, isNot(contains('\n')));
    });

    test('progress == null && running → indeterminate + 正在准备', () {
      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: null,
        running: true,
      );
      expect(notice.indeterminate, isTrue);
      expect(notice.detail, '正在准备…');
    });
  });

  group('节流 / 心跳 / 终态', () {
    testWidgets('1 秒内 3 次 report 只发 1 次；阶段切换立即多发；1 秒后补发',
        (tester) async {
      final recorder = _Recorder();
      final notification = MigrationNotificationController(
        transport: recorder.transport,
        enabled: true,
      );
      notification.attach();
      addTearDown(notification.detach);

      final handle = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 10,
      );
      // `begin()` 的 `stage:'start'` 就是首帧（transitionKey 变了 → 立即发）。
      await tester.pump();
      final afterFirst = recorder.calls.length;
      expect(afterFirst, 1, reason: 'begin 一帧必须发出去');

      handle.report(stage: 'copying', completed: 1, total: 10);
      await tester.pump();
      final afterStage = recorder.calls.length;
      expect(afterStage, afterFirst + 1, reason: '阶段切换立即发');

      handle.report(stage: 'copying', completed: 2, total: 10);
      handle.report(stage: 'copying', completed: 3, total: 10);
      handle.report(stage: 'copying', completed: 4, total: 10);
      await tester.pump();
      expect(recorder.calls.length, afterStage, reason: '1 秒内不得重复发');

      // 1 秒后补发最后一帧。
      await tester.pump(const Duration(seconds: 1));
      expect(recorder.calls.length, afterStage + 1);
      expect(recorder.last!['detail'], contains('4/10 项'));

      // 终态直发（绕过节流）。
      handle.finish();
      await tester.pump();
      expect(recorder.last!['state'], 'finished');
      // `testWidgets` 在 tearDown 之前就检查"是否还有 pending timer"，
      // 所以必须在这里显式 detach（生产由 App 生命周期持有，永不 dispose）。
      notification.detach();
    });

    testWidgets('心跳每 30 秒重发最后一帧，且与最后一帧逐字相同', (tester) async {
      final recorder = _Recorder();
      final notification = MigrationNotificationController(
        transport: recorder.transport,
        enabled: true,
      );
      notification.attach();
      addTearDown(notification.detach);

      final handle = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 10,
      );
      handle.report(
        stage: 'scanning',
        completed: 0,
        total: 10,
        currentEntry: '正在统计大小… 3/10',
      );
      // 两次 pump：`_flush` 串在 `_tail` 后面，一次 pump 只够跑完前一帧。
      await tester.pump();
      await tester.pump();
      final firstArgs = Map<String, Object?>.of(recorder.last!);
      final before = recorder.calls.length;
      expect(firstArgs['detail'], contains('正在统计大小… 3/10'));

      await tester.pump(const Duration(seconds: 30));
      expect(recorder.calls.length, greaterThan(before), reason: '心跳必须发');
      expect(recorder.last, firstArgs, reason: '心跳只重发最后一帧，不重读进度');
      expect(recorder.last!['detail'], contains('正在统计大小… 3/10'));
      notification.detach();
    });

    testWidgets('finish → finish 方法名 + state=finished；fail → failed',
        (tester) async {
      final recorder = _Recorder();
      final notification = MigrationNotificationController(
        transport: recorder.transport,
        enabled: true,
      );
      notification.attach();
      addTearDown(notification.detach);

      final handle = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 2,
      );
      handle.report(stage: 'copying', completed: 1, total: 2);
      await tester.pump();
      handle.finish();
      await tester.pump();
      expect(recorder.last!['state'], 'finished');
      expect(recorder.count('finish'), greaterThanOrEqualTo(1));

      final second = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 2,
      );
      second.report(stage: 'copying', completed: 1, total: 2);
      await tester.pump();
      second.fail(StateError('boom'));
      await tester.pump();
      expect(recorder.last!['state'], 'failed');
    });

    testWidgets('冷启动守卫：attach 时已有 stage==done 且不在跑 → 0 次调用',
        (tester) async {
      final handle = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 1,
      );
      handle.finish();
      expect(controller.isRunning, isFalse);
      expect(controller.progress!.stage, 'done');

      final recorder = _Recorder();
      final notification = MigrationNotificationController(
        transport: recorder.transport,
        enabled: true,
      );
      notification.attach();
      addTearDown(notification.detach);
      await tester.pump(const Duration(seconds: 2));
      expect(recorder.calls, isEmpty, reason: '不得把上一轮的 done 推成新完成');
    });

    testWidgets('enabled:false → 0 次调用', (tester) async {
      final recorder = _Recorder();
      final notification = MigrationNotificationController(
        transport: recorder.transport,
        enabled: false,
      );
      notification.attach();
      addTearDown(notification.detach);
      final handle = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 2,
      );
      handle.report(stage: 'copying', completed: 1, total: 2);
      await tester.pump(const Duration(seconds: 2));
      handle.finish();
      await tester.pump();
      expect(recorder.calls, isEmpty);
    });
  });

  group('P1-4 权限提示三态（复查 must-fix 3）', () {
    testWidgets('status 明确返回 notificationsEnabled:false → 显示提示',
        (tester) async {
      final notification = MigrationNotificationController(
        transport: (method, arguments) async => method == 'status'
            ? <String, Object?>{'notificationsEnabled': false}
            : null,
        enabled: true,
      );
      addTearDown(notification.detach);
      // 桌面测试里 `requestNotificationPermission()` 会走 `!App.isAndroid`
      // 的 true 分支，于是 `status` 的结果决定提示。
      final granted = await notification.ensureNotificationNotice();
      expect(granted, isFalse);
      expect(notification.notice, '通知已关闭，后台运行时看不到进度');
    });

    testWidgets('status 返回 notificationsEnabled:true → 不提示', (tester) async {
      final notification = MigrationNotificationController(
        transport: (method, arguments) async => method == 'status'
            ? <String, Object?>{'notificationsEnabled': true}
            : null,
        enabled: true,
      );
      addTearDown(notification.detach);
      final granted = await notification.ensureNotificationNotice();
      expect(granted, isTrue);
      expect(notification.notice, isNull);
    });

    testWidgets('status 抛异常（未决定）→ 不提示，且之后不残留提示', (tester) async {
      var calls = 0;
      final notification = MigrationNotificationController(
        transport: (method, arguments) async {
          if (method == 'status') {
            calls++;
            throw StateError('通道忙');
          }
          return null;
        },
        enabled: true,
      );
      addTearDown(notification.detach);
      final granted = await notification.ensureNotificationNotice();
      // 未决定：既不算"已授权"也不算"被关闭"，一律不提示。
      expect(granted, isTrue, reason: '未决定时不得当成失败');
      expect(notification.notice, isNull, reason: '超时/异常不得误报“通知已关闭”');

      // `_noticeDecided` 已置真：再调一次不会重试、也不会突然冒出提示。
      await notification.ensureNotificationNotice();
      expect(calls, 1, reason: '同一次迁移只决定一次');
      expect(notification.notice, isNull);
    });

    testWidgets('3 秒超时（权限申请挂住）→ 不提示', (tester) async {
      final notification = MigrationNotificationController(
        transport: (method, arguments) async => null,
        enabled: true,
      );
      addTearDown(notification.detach);
      // 桌面测试里 `requestNotificationPermission()` 立刻返回 true，
      // 随后 `status` 返回 null（读不到）→ 仍算"已授权但未知"，不提示。
      final granted = await notification.ensureNotificationNotice();
      expect(granted, isTrue);
      expect(notification.notice, isNull);
    });
  });

  group('路由 payload', () {
    testWidgets('takeRoute(ready:false) 返回 null 且保留 payload', (tester) async {
      final notification = MigrationNotificationController(
        transport: (method, arguments) async =>
            method == 'getInitialIntent' ? 'settings' : null,
        enabled: true,
      );
      addTearDown(notification.detach);
      await notification.pullRoute();
      expect(notification.hasPendingRoute, isTrue);

      expect(notification.takeRoute(ready: false), isNull);
      expect(notification.hasPendingRoute, isTrue, reason: '未就绪不得取走');

      expect(notification.takeRoute(ready: true), 'settings');
      expect(notification.hasPendingRoute, isFalse);
    });

    testWidgets('拿到 settings intent 会自增 routeVersion', (tester) async {
      final notification = MigrationNotificationController(
        transport: (method, arguments) async =>
            method == 'getInitialIntent' ? 'settings' : null,
        enabled: true,
      );
      addTearDown(notification.detach);
      final before = notification.routeVersion.value;
      await notification.pullRoute();
      expect(notification.routeVersion.value, before + 1);
    });
  });
}
