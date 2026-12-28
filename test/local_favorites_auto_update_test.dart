import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_auto_update.dart';
import 'package:picakeep/foundation/local_favorites_update.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:shared_preferences/shared_preferences.dart';

FavoriteItem _comic(String target, {String? coverPath}) => FavoriteItem(
      target: target,
      name: 'N-$target',
      coverPath:
          coverPath ?? 'https://img.test/$target.jpg',
      author: 'author',
      type: FavoriteType.picacg,
      tags: const <String>[],
    );

LocalFavoriteUpdateReport _report({
  int updated = 0,
  int unchanged = 0,
  int failed = 0,
  int unsupported = 0,
  bool cancelled = false,
}) =>
    LocalFavoriteUpdateReport(
      total: 1,
      updated: updated,
      unchanged: unchanged,
      unsupported: unsupported,
      failed: failed,
      cancelled: cancelled,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // 测试里失败路径会走 LogManager.addLog；关掉文件记录，避免碰真实日志文件。
    LogManager.recordingEnabled = false;
  });

  tearDown(() {
    LogManager.recordingEnabled = true;
  });

  group('是否「需要更新」（124 §124.2）', () {
    test('coverPath 只有 http(s) 才算可显示封面', () {
      expect(localFavoriteCoverLooksOnline(''), isFalse);
      expect(localFavoriteCoverLooksOnline('   '), isFalse);
      expect(localFavoriteCoverLooksOnline('cover.webp'), isFalse);
      expect(localFavoriteCoverLooksOnline('/local/cover.jpg'), isFalse);
      expect(localFavoriteCoverLooksOnline('https://img.test/1.jpg'), isTrue);
      expect(localFavoriteCoverLooksOnline(' http://img.test/1.jpg '), isTrue);
      expect(localFavoriteCoverLooksOnline('HTTPS://img.test/1.jpg'), isTrue);
    });

    test('无记录 → 需要（没更新过 / 没封面）', () {
      expect(
        localFavoriteNeedsAutoUpdate(
          _comic('a', coverPath: ''),
          now: DateTime(2026, 12, 26, 12),
        ),
        isTrue,
      );
      expect(
        localFavoriteNeedsAutoUpdate(
          _comic('a'),
          now: DateTime(2026, 12, 26, 12),
        ),
        isTrue,
      );
    });

    test('成功记录 → 不再自动跑（即使 coverPath 仍不是 URL）', () {
      final now = DateTime(2026, 12, 26, 12);
      final record = LocalFavoriteAutoUpdateRecord(
        lastAttemptAt: now.subtract(const Duration(days: 30)),
        succeeded: true,
      );
      expect(
        localFavoriteNeedsAutoUpdate(
          _comic('a', coverPath: 'cover.webp'),
          record: record,
          now: now,
        ),
        isFalse,
      );
    });

    test('失败记录：12h 内不重试，满 12h 可重试；未来时间按刚失败处理', () {
      final now = DateTime(2026, 12, 26, 12);
      LocalFavoriteAutoUpdateRecord failed(Duration ago) =>
          LocalFavoriteAutoUpdateRecord(
            lastAttemptAt: now.subtract(ago),
            succeeded: false,
          );

      expect(
        localFavoriteNeedsAutoUpdate(_comic('a'),
            record: failed(const Duration(minutes: 1)), now: now),
        isFalse,
      );
      expect(
        localFavoriteNeedsAutoUpdate(_comic('a'),
            record: failed(const Duration(hours: 11, minutes: 59)), now: now),
        isFalse,
      );
      expect(
        localFavoriteNeedsAutoUpdate(_comic('a'),
            record: failed(const Duration(hours: 12)), now: now),
        isTrue,
      );
      expect(
        localFavoriteNeedsAutoUpdate(_comic('a'),
            record: failed(const Duration(hours: 13)), now: now),
        isTrue,
      );
      expect(
        localFavoriteNeedsAutoUpdate(
          _comic('a'),
          record: LocalFavoriteAutoUpdateRecord(
            lastAttemptAt: now.add(const Duration(hours: 1)),
            succeeded: false,
          ),
          now: now,
        ),
        isFalse,
      );
    });
  });

  group('自动更新队列（串行 / 去重 / 冷却 / 开关）', () {
    test('成功一次后写成功记录，再入队不再跑', () async {
      final records = <String, LocalFavoriteAutoUpdateRecord>{};
      var calls = 0;
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          calls++;
          return _report(updated: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => records,
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
      );
      final comic = _comic('a');
      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 1);
      expect(
        records[localFavoriteAutoUpdateRecordKey('夹', comic)]!.succeeded,
        isTrue,
      );

      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 1, reason: '成功过 → 成功不再自动跑');
    });

    test('unchanged（幂等成功）算成功，不再重跑', () async {
      final records = <String, LocalFavoriteAutoUpdateRecord>{};
      var calls = 0;
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          calls++;
          return _report(unchanged: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => records,
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
      );
      await queue.enqueue('夹', _comic('a'));
      await queue.waitForIdle();
      expect(calls, 1);
      expect(records.values.single.succeeded, isTrue);
    });

    test('失败记失败记录：12h 内不再入队，冷却后重试并可在成功后停止', () async {
      var now = DateTime(2026, 12, 26, 12);
      final records = <String, LocalFavoriteAutoUpdateRecord>{};
      var calls = 0;
      var succeed = false;
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          calls++;
          return succeed ? _report(updated: 1) : _report(failed: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => records,
        recordsWriter: (value) async {},
        now: () => now,
      );
      final comic = _comic('a');

      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 1);
      expect(records.values.single.succeeded, isFalse);

      now = now.add(const Duration(hours: 1));
      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 1, reason: '失败 1h：冷却中');

      now = now.add(const Duration(hours: 12)); // 共 13h
      succeed = true;
      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 2, reason: '冷却已过可重试');
      expect(records.values.single.succeeded, isTrue);

      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 2);
    });

    test('unsupported 不算成功：记失败并冷却', () async {
      var now = DateTime(2026, 12, 26, 12);
      final records = <String, LocalFavoriteAutoUpdateRecord>{};
      var calls = 0;
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          calls++;
          return _report(unsupported: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => records,
        recordsWriter: (value) async {},
        now: () => now,
      );
      final comic = _comic('a');
      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 1);
      expect(records.values.single.succeeded, isFalse);

      now = now.add(const Duration(hours: 1));
      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 1);
    });

    test('runner 抛异常：不崩、不算成功，记失败冷却', () async {
      var now = DateTime(2026, 12, 26, 12);
      final records = <String, LocalFavoriteAutoUpdateRecord>{};
      var calls = 0;
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          calls++;
          throw StateError('boom');
        },
        enabledReader: () async => true,
        recordsReader: () async => records,
        recordsWriter: (value) async {},
        now: () => now,
      );
      final comic = _comic('a');
      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 1);
      expect(records.values.single.succeeded, isFalse);

      now = now.add(const Duration(hours: 1));
      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 1);
    });

    test('开关关闭：不入队、不调 runner', () async {
      var calls = 0;
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          calls++;
          return _report(updated: 1);
        },
        enabledReader: () async => false,
        recordsReader: () async => <String, LocalFavoriteAutoUpdateRecord>{},
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
      );
      final comic = _comic('a');
      await queue.enqueue('夹', comic);
      await queue.waitForIdle();
      expect(calls, 0);
      expect(queue.isPendingOrRunning('夹', comic), isFalse);
    });

    test('同一条目并发入队去重 + 不同条目串行（同时只跑一条）', () async {
      final gate = Completer<void>();
      final started = <String>[];
      var active = 0;
      var maxActive = 0;
      final records = <String, LocalFavoriteAutoUpdateRecord>{};
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          started.add(comic.target);
          active++;
          if (active > maxActive) maxActive = active;
          await gate.future;
          active--;
          return _report(updated: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => records,
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
      );
      final a = _comic('a');
      final b = _comic('b');
      unawaited(queue.enqueue('夹', a));
      unawaited(queue.enqueue('夹', a)); // 同一条目重复入队
      unawaited(queue.enqueue('夹', b));
      for (var i = 0; i < 200 && started.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(started, <String>['a'], reason: '先去重、再开始第一条');
      expect(queue.isPendingOrRunning('夹', b), isTrue);
      gate.complete();
      await queue.waitForIdle();
      expect(started, <String>['a', 'b']);
      expect(maxActive, 1, reason: '串行：同时只跑一条');
      expect(records.length, 2);
    });
  });

  group('开关 / 记录持久化（prefs）', () {
    test('开关缺失 → 默认开；写入后可读回', () async {
      expect(await loadLocalFavoriteAutoUpdateEnabled(), isTrue);
      await saveLocalFavoriteAutoUpdateEnabled(false);
      expect(await loadLocalFavoriteAutoUpdateEnabled(), isFalse);
      await saveLocalFavoriteAutoUpdateEnabled(true);
      expect(await loadLocalFavoriteAutoUpdateEnabled(), isTrue);
    });

    test('记录往返：成功 / 失败、时间戳保留；损坏 JSON 当空表', () async {
      final at = DateTime(2026, 12, 26, 12, 0, 0);
      await saveLocalFavoriteAutoUpdateRecords(<String,
          LocalFavoriteAutoUpdateRecord>{
        '夹|1|a': LocalFavoriteAutoUpdateRecord(
          lastAttemptAt: at,
          succeeded: true,
        ),
        '夹|1|b': LocalFavoriteAutoUpdateRecord(
          lastAttemptAt: at.subtract(const Duration(hours: 2)),
          succeeded: false,
        ),
      });
      final loaded = await loadLocalFavoriteAutoUpdateRecords();
      expect(loaded['夹|1|a']!.succeeded, isTrue);
      expect(loaded['夹|1|a']!.lastAttemptAt, at);
      expect(loaded['夹|1|b']!.succeeded, isFalse);
      expect(
        loaded['夹|1|b']!.lastAttemptAt,
        at.subtract(const Duration(hours: 2)),
      );

      SharedPreferences.setMockInitialValues(<String, Object>{
        localFavoriteAutoUpdateRecordsPrefKey: '{not-json',
      });
      expect(await loadLocalFavoriteAutoUpdateRecords(), isEmpty);
    });
  });

  // ── 124 §124.21：更新信息成功 → 写自动更新成功记录 ────────────────────────
  group('更新信息成功记录（124 §124.21）', () {
    test('mark：写 ok=true + 时间戳，保留其它记录；有成功记录后不再「需要」', () async {
      final older = DateTime(2026, 12, 25, 9);
      const otherKey = '另一个夹|1|x';
      await saveLocalFavoriteAutoUpdateRecords(<String,
          LocalFavoriteAutoUpdateRecord>{
        otherKey: LocalFavoriteAutoUpdateRecord(
          lastAttemptAt: older,
          succeeded: false,
        ),
      });
      final at = DateTime(2026, 12, 26, 17, 37);
      final comic = _comic('manual-1');
      await markLocalFavoriteAutoUpdateSucceeded(
        folder: '夹',
        comic: comic,
        now: at,
      );

      final records = await loadLocalFavoriteAutoUpdateRecords();
      final key = localFavoriteAutoUpdateRecordKey('夹', comic);
      expect(records[key], isNotNull);
      expect(records[key]!.succeeded, isTrue, reason: 'ok 必须为 true');
      expect(records[key]!.lastAttemptAt, at);
      // 其它条目原样保留（只改这一条）。
      expect(records[otherKey]!.succeeded, isFalse);
      expect(records[otherKey]!.lastAttemptAt, older);
      // 与自动队列同一判据：有成功记录 → 不再需要自动更新。
      expect(
        localFavoriteNeedsAutoUpdate(
          _comic('manual-1', coverPath: 'cover.webp'),
          record: records[key],
          now: at.add(const Duration(days: 30)),
        ),
        isFalse,
      );
    });

    test('同会话：外部写成功记录后队列缓存能感知，不再把该条重新入队', () async {
      final runnerCalls = <String>[];
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          runnerCalls.add(comic.target);
          return _report(updated: 1);
        },
        enabledReader: () async => true,
        now: () => DateTime(2026, 12, 26, 17, 37),
        itemInterval: Duration.zero,
      );

      // 先跑一条：让队列把当时的记录表（空 / 仅 first）读进 `_recordsCache`。
      final first = _comic('first');
      await queue.enqueue('夹', first);
      await queue.waitForIdle();
      expect(runnerCalls, ['first']);

      // 模拟用户手动「更新信息」/ 导入后更新成功：不经过队列，直接写 prefs。
      final manual = _comic('manual');
      await markLocalFavoriteAutoUpdateSucceeded(folder: '夹', comic: manual);

      // 同一队列（同一会话）再次滚动到 manual：若还拿旧缓存就会把它当「从未
      // 更新过」重新入队、再拉一遍详情；缓存按修订号重读后应直接跳过。
      await queue.enqueue('夹', manual);
      await queue.waitForIdle();
      expect(runnerCalls, ['first'], reason: '手动更新成功 → 自动队列不得重复入队');
      expect(
        (await loadLocalFavoriteAutoUpdateRecords())[
                localFavoriteAutoUpdateRecordKey('夹', manual)]!
            .succeeded,
        isTrue,
      );
    });

    test('记录 JSON 损坏时 mark 不抛异常，并重新写出该条成功记录', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        localFavoriteAutoUpdateRecordsPrefKey: '{not-json',
      });
      final comic = _comic('x');
      await expectLater(
        markLocalFavoriteAutoUpdateSucceeded(folder: '夹', comic: comic),
        completes,
      );
      final records = await loadLocalFavoriteAutoUpdateRecords();
      expect(
        records[localFavoriteAutoUpdateRecordKey('夹', comic)]!.succeeded,
        isTrue,
      );
    });
  });

  // ── 124 §124.10 F1：滚动时暂停队列、滚停恢复 + 条目间隔 ──────────────────
  group('滚动暂停 / 恢复（124 §124.10 F1）', () {
    Future<void> waitUntil(bool Function() ready,
        {int attempts = 2000, String? reason}) async {
      for (var i = 0; i < attempts && !ready(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(ready(), isTrue, reason: reason);
    }

    test('pause 后不再开始下一条：当前条自然结束，resume 后继续', () async {
      final gate = Completer<void>();
      final started = <String>[];
      final records = <String, LocalFavoriteAutoUpdateRecord>{};
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          started.add(comic.target);
          if (comic.target == 'a') await gate.future;
          return _report(updated: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => records,
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
        itemInterval: Duration.zero,
      );
      final a = _comic('a');
      final b = _comic('b');
      await queue.enqueue('夹', a);
      await queue.enqueue('夹', b);
      await waitUntil(() => started.length == 1, reason: '第一条应已开始');
      expect(started, <String>['a']);

      queue.pause();
      expect(queue.isPaused, isTrue);
      gate.complete();
      // 当前条自然结束：记录写入 + 回到循环头 → 看到 paused → 等待。
      await waitUntil(() => records.isNotEmpty, reason: '在跑的那条要照常记成功');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(started, <String>['a'], reason: 'pause 后不得开始下一条');
      expect(queue.isPendingOrRunning('夹', b), isTrue,
          reason: '暂停只停开始，不丢排队条目');
      expect(queue.isIdle, isFalse);

      queue.resume();
      expect(queue.isPaused, isFalse);
      await queue.waitForIdle();
      expect(started, <String>['a', 'b'], reason: 'resume 后继续跑完');
      expect(queue.isIdle, isTrue);
    });

    test('暂停期间 enqueue 仍可入队但不开始；resume 后跑完', () async {
      final started = <String>[];
      final records = <String, LocalFavoriteAutoUpdateRecord>{};
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          started.add(comic.target);
          return _report(updated: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => records,
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
        itemInterval: Duration.zero,
      );
      queue.pause();
      await queue.enqueue('夹', _comic('a'));
      await queue.enqueue('夹', _comic('b'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(started, isEmpty, reason: '暂停中不得开跑');
      expect(queue.isPendingOrRunning('夹', _comic('a')), isTrue);

      queue.resume();
      await queue.waitForIdle();
      expect(started, <String>['a', 'b']);
    });

    test('重复 pause / resume 幂等；未暂停时 resume 无副作用', () async {
      final started = <String>[];
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          started.add(comic.target);
          return _report(updated: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => <String, LocalFavoriteAutoUpdateRecord>{},
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
        itemInterval: Duration.zero,
      );
      queue.resume();
      queue.pause();
      queue.pause();
      await queue.enqueue('夹', _comic('a'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(started, isEmpty);
      queue.resume();
      queue.resume();
      await queue.waitForIdle();
      expect(started, <String>['a']);
    });

    test('dispose 唤醒暂停等待：drain 不悬挂（waitForIdle 可返回）', () async {
      final started = <String>[];
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          started.add(comic.target);
          return _report(updated: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => <String, LocalFavoriteAutoUpdateRecord>{},
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
        itemInterval: Duration.zero,
      );
      queue.pause();
      await queue.enqueue('夹', _comic('a'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(started, isEmpty);
      queue.dispose();
      await queue.waitForIdle().timeout(const Duration(seconds: 2));
      expect(started, isEmpty, reason: 'dispose 清空排队，不再开跑');
      expect(queue.isIdle, isTrue);
    });

    test('条目间隔：上一条结束后至少隔 itemInterval 才开下一条', () async {
      const interval = Duration(milliseconds: 80);
      final sw = Stopwatch()..start();
      final starts = <String, int>{};
      final ends = <String, int>{};
      final queue = LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) async {
          starts[comic.target] = sw.elapsedMilliseconds;
          ends[comic.target] = sw.elapsedMilliseconds;
          return _report(updated: 1);
        },
        enabledReader: () async => true,
        recordsReader: () async => <String, LocalFavoriteAutoUpdateRecord>{},
        recordsWriter: (value) async {},
        now: () => DateTime(2026, 12, 26, 12),
        itemInterval: interval,
      );
      await queue.enqueue('夹', _comic('a'));
      await queue.enqueue('夹', _comic('b'));
      await queue.waitForIdle();
      expect(starts.keys, <String>['a', 'b']);
      final gap = starts['b']! - ends['a']!;
      // Timer 精度/调度会略大于 interval，只断下界（留 20ms 余量）。
      expect(gap, greaterThanOrEqualTo(interval.inMilliseconds - 20),
          reason: 'a 结束(${ends['a']}ms) → b 开始(${starts['b']}ms) 的间隔应 ≥ 80ms');
    });
  });
}
