import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory root;
  late CoverLifecycleStore store;
  late Database observer;
  final jm = CoverIdentity.fromSource('jm', '123')!;
  final pixiv = CoverIdentity.fromSource('pixiv', '123')!;
  final added = CoverIdentity.fromSource('jm', '456')!;

  CoverReference ref(CoverIdentity identity, String owner) =>
      CoverReference(identity: identity, ownerId: owner);

  int writes(String table, String operation) => observer.select('''
        SELECT COUNT(*) AS count FROM fixture_writes
        WHERE table_name=? AND operation=?
      ''', [table, operation]).single['count'] as int;

  void resetWrites() => observer.execute('DELETE FROM fixture_writes');

  int committedChanges() {
    // DELETE 日志模式中，文件头变更计数每次写事务提交递增一次。
    // 从独立文件句柄观察真实提交，不给生产账本增加测试专用接口。
    final file =
        File(p.join(root.path, 'cover_lifecycle', 'ledger.db')).openSync();
    try {
      return ByteData.sublistView(file.readSync(28)).getUint32(24);
    } finally {
      file.closeSync();
    }
  }

  Future<bool> registerSource(String revision, {String? locator}) =>
      store.registerVerifiedSource(jm, 'original',
          kind: CoverSourceKind.downloadOriginal,
          locator: locator ?? p.join(root.path, 'original.png'),
          revision: revision);

  Future<void> publish(String key) async {
    final ticket =
        await store.beginEntityPublication(jm, key, localSourceId: 'original');
    expect(
        await store.mutateEntity(
            key,
            (mutation) => mutation.publish(ticket,
                path: p.join(root.path, '$key.png'), byteLength: 10)),
        isTrue);
  }

  setUpAll(() {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cover-write-cost-');
    store = await CoverLifecycleStore.open(root.path, sessionId: 'first');
    observer = sqlite3.open(p.join(root.path, 'cover_lifecycle', 'ledger.db'));
    observer.execute('''
      CREATE TABLE fixture_writes (table_name TEXT, operation TEXT);
    ''');
    for (final table in [
      'cover_works',
      'cover_refs',
      'cover_claims',
      'cover_recovery',
      'cover_sources',
      'cover_entity_works',
    ]) {
      for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
        observer.execute('''
          CREATE TRIGGER fixture_${table}_$operation AFTER $operation ON $table
          BEGIN
            INSERT INTO fixture_writes VALUES('$table', '$operation');
          END;
        ''');
      }
    }
  });

  tearDown(() async {
    observer.dispose();
    await store.close();
    await root.delete(recursive: true);
  });

  test('已核实来源一次提交，同会话并发重复登记零写入', () async {
    expect(
        observer.select('PRAGMA journal_mode').single.values.single, 'delete');
    final before = committedChanges();
    expect(await registerSource('v1'), isTrue);
    expect(committedChanges() - before, 1);
    expect((await store.inspect(jm))!.sources.single.verifiedInCurrentSession,
        isTrue);
    final generation = (await store.captureSource(jm, 'original'))!.generation;
    resetWrites();
    final repeatedBefore = committedChanges();

    expect(
        await Future.wait([
          registerSource('v1'),
          registerSource('v1',
              locator: p.join(root.path, 'nested', '..', 'original.png')),
          registerSource('v1'),
        ]),
        everyElement(isFalse));

    expect(observer.select('SELECT * FROM fixture_writes'), isEmpty);
    expect(committedChanges(), repeatedBefore);
    expect((await store.captureSource(jm, 'original'))!.generation, generation);
  });

  test('跨会话重核只迁移同版本派生物，真实换版降级旧实体', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: 'root',
        references: [ref(jm, 'download')]);
    await registerSource('v1');
    await publish('old-thumb');
    expect((await store.inspectEntity('old-thumb'))!.retention,
        CoverRetention.local);
    expect(await registerSource('v2'), isTrue);
    expect((await store.inspectEntity('old-thumb'))!.retention,
        CoverRetention.persistent);
    await publish('new-thumb');
    final generation = (await store.captureSource(jm, 'original'))!.generation;
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    expect((await store.inspect(jm))!.sources.single.verifiedInCurrentSession,
        isFalse);
    resetWrites();
    final before = committedChanges();

    expect(await registerSource('v2'), isTrue);

    expect(committedChanges() - before, 1);
    expect((await store.captureSource(jm, 'original'))!.generation,
        greaterThan(generation));
    expect((await store.inspect(jm))!.sources.single.verifiedInCurrentSession,
        isTrue);
    expect(
        observer.select('SELECT seen_session FROM cover_works WHERE identity=?',
            [jm.key]).single['seen_session'],
        'second');
    expect((await store.inspectEntity('new-thumb'))!.retention,
        CoverRetention.local);
    expect((await store.inspectEntity('old-thumb'))!.retention,
        CoverRetention.persistent);
  });

  test('原子登记取代异步旧探测，forget后同版登记不复活旧凭证与派生物', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: 'root',
        references: [ref(jm, 'local')]);
    final pending = await store.beginSourceObservation(jm, 'original');
    await registerSource('v1');
    expect(
        await store.commitSourceObservation(pending,
            kind: CoverSourceKind.downloadOriginal,
            locator: p.join(root.path, 'stale.png'),
            revision: 'stale'),
        isFalse);
    await publish('thumb');
    final captured = (await store.captureSource(jm, 'original'))!;
    final publication = await store.beginEntityPublication(jm, 'late-thumb',
        localSourceId: 'original', sourceTicket: captured);
    final beforeForget = await store.beginSourceObservation(jm, 'original');
    await store.forgetSource(jm, 'original');

    expect(await registerSource('v1'), isTrue);

    expect(
        await store.commitSourceObservation(beforeForget,
            kind: CoverSourceKind.downloadOriginal,
            locator: p.join(root.path, 'original.png'),
            revision: 'v1'),
        isFalse);
    expect(
        await store.mutateEntity(
            'late-thumb', (mutation) => mutation.canPublish(publication)),
        isFalse);
    expect((await store.inspectEntity('thumb'))!.retention,
        CoverRetention.persistent);
    expect((await store.inspect(jm))!.sources.single.revision, 'v1');
  });

  test('来源最终提交失败时预留代际和派生迁移一起回滚，可安全重试', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: 'root',
        references: [ref(jm, 'download')]);
    await registerSource('v1');
    await publish('thumb');
    final generation = (await store.captureSource(jm, 'original'))!.generation;
    observer.execute('''
      CREATE TRIGGER fixture_reject_source BEFORE UPDATE OF seen_session ON cover_works
      BEGIN SELECT RAISE(ABORT, 'fixture'); END;
    ''');
    resetWrites();
    final before = committedChanges();

    await expectLater(registerSource('v2'), throwsA(isA<SqliteException>()));

    expect(observer.select('SELECT * FROM fixture_writes'), isEmpty);
    expect(committedChanges(), before);
    expect((await store.captureSource(jm, 'original'))!.generation, generation);
    expect((await store.inspect(jm))!.sources.single.revision, 'v1');
    expect(
        (await store.inspectEntity('thumb'))!.retention, CoverRetention.local);
    observer.execute('DROP TRIGGER fixture_reject_source');
    final retryBefore = committedChanges();
    expect(await registerSource('v2'), isTrue);
    expect(committedChanges() - retryBefore, 1);
    expect((await store.inspectEntity('thumb'))!.retention,
        CoverRetention.persistent);
  });

  test('同会话重复完整快照不写库，也不复活清理后的申请', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'main',
        references: [ref(jm, 'a'), ref(pixiv, 'b')]);
    expect(writes('cover_works', 'INSERT'), 2);
    expect(writes('cover_refs', 'INSERT'), 2);
    expect(writes('cover_claims', 'INSERT'), 2);
    await store.clearCategory(CoverOwnerKind.history);
    resetWrites();

    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'main',
        references: [ref(pixiv, 'b'), ref(jm, 'a'), ref(jm, 'a')]);

    expect(observer.select('SELECT * FROM fixture_writes'), isEmpty);
    expect((await store.inspect(jm))!.retention, CoverRetention.unknown);
    expect((await store.recoveryStates()).single.state,
        CoverRecoveryState.complete);
  });

  test('partial只补差量，完整快照只删除目标scope差量', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'main',
        references: [ref(jm, 'kept'), ref(jm, 'removed')]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'other',
        references: [ref(pixiv, 'other')]);
    await store.clearCategory(CoverOwnerKind.history, scope: 'main');
    resetWrites();

    final incoming = [ref(jm, 'kept'), ref(added, 'new'), ref(added, 'new')];
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'main',
        references: incoming,
        unresolvedCount: 1);
    expect(writes('cover_works', 'INSERT'), 1);
    expect(writes('cover_refs', 'INSERT'), 1);
    expect(writes('cover_claims', 'INSERT'), 1);
    expect(writes('cover_refs', 'DELETE'), 0);
    expect((await store.inspect(jm))!.references, hasLength(2));
    resetWrites();

    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'main',
        references: incoming,
        unresolvedCount: 1);
    expect(observer.select('SELECT * FROM fixture_writes'), isEmpty);

    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'main', references: incoming);
    expect(writes('cover_refs', 'DELETE'), 1);
    expect(writes('cover_claims', 'DELETE'), 1);
    expect(writes('cover_refs', 'INSERT'), 0);
    expect(writes('cover_claims', 'INSERT'), 0);
    expect((await store.inspect(jm))!.references.single.ownerId, 'kept');
    expect((await store.inspect(jm))!.retention, CoverRetention.unknown);
    expect((await store.inspect(added))!.retention, CoverRetention.persistent);
    expect((await store.inspect(pixiv))!.references.single.scope, 'other');
  });

  test('重开相同快照只刷新恢复会话，缺失申请仍能补齐', () async {
    final incoming = [ref(jm, 'a')];
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'main', references: incoming);
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    resetWrites();
    expect((await store.recoveryStates()).single.state,
        CoverRecoveryState.unknown);

    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'main', references: incoming);
    expect(writes('cover_recovery', 'INSERT'), 1);
    expect(writes('cover_refs', 'INSERT'), 0);
    expect(writes('cover_claims', 'INSERT'), 0);
    expect((await store.recoveryStates()).single.state,
        CoverRecoveryState.complete);

    observer.execute('DELETE FROM cover_claims');
    resetWrites();
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'main', references: incoming);
    expect(writes('cover_claims', 'INSERT'), 1);
    expect(writes('cover_refs', 'INSERT'), 0);
    expect(writes('cover_recovery', 'INSERT'), 0);
    expect((await store.inspect(jm))!.retention, CoverRetention.persistent);
  });

  test('批量中途失败整体回滚，释放语句后可重试', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'main',
        references: [ref(jm, 'old')]);
    observer.execute('''
      CREATE TRIGGER fixture_reject BEFORE INSERT ON cover_refs
      WHEN NEW.owner_id='reject'
      BEGIN SELECT RAISE(ABORT, 'fixture'); END;
    ''');
    resetWrites();
    final incoming = [ref(pixiv, 'accepted'), ref(added, 'reject')];
    await expectLater(
        store.replaceOwnerScope(
            kind: CoverOwnerKind.history, scope: 'main', references: incoming),
        throwsA(isA<SqliteException>()));
    expect(observer.select('SELECT * FROM fixture_writes'), isEmpty);
    expect((await store.inspect(jm))!.references.single.ownerId, 'old');
    expect(await store.inspect(pixiv), isNull);
    observer.execute('DROP TRIGGER fixture_reject');
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'main', references: incoming);
    expect((await store.inspect(pixiv))!.references.single.ownerId, 'accepted');
  });

  test('同根队列让出事件循环时仍保序，其他根独立执行', () async {
    final sameRoot =
        await CoverLifecycleStore.open(root.path, sessionId: 'first');
    final independent = await CoverLifecycleStore.open(
        p.join(root.path, 'independent'),
        sessionId: 'first');
    final entered = Completer<void>();
    final release = Completer<void>();
    var secondStarted = false;
    var eventTurn = false;
    var yieldedBeforeSecond = false;
    var independentRanFirst = false;
    try {
      final first = store.mutateEntity('first', (_) async {
        entered.complete();
        await release.future;
        Timer.run(() => eventTurn = true);
        final busy = Stopwatch()..start();
        while (busy.elapsed < const Duration(milliseconds: 12)) {}
      });
      await entered.future;
      final second = sameRoot.mutateEntity('second', (_) {
        secondStarted = true;
        yieldedBeforeSecond = eventTurn;
      });
      await independent.mutateEntity('independent', (_) {
        independentRanFirst = !secondStarted;
      });
      release.complete();
      await Future.wait([first, second]);
      expect(secondStarted, isTrue);
      expect(independentRanFirst, isTrue);
      expect(yieldedBeforeSecond, isTrue, reason: '连续账本工作之间应允许事件队列运行');
    } finally {
      if (!release.isCompleted) release.complete();
      await sameRoot.close();
      await independent.close();
    }
  });

  test('5000条快照批量写入后重复快照零写入', () async {
    final incoming = [
      for (var index = 0; index < 5000; index++)
        ref(CoverIdentity.fromSource('jm', '$index')!, 'owner-$index')
    ];
    final first = Stopwatch()..start();
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: 'scale',
        references: incoming);
    first.stop();
    expect(writes('cover_refs', 'INSERT'), 5000);
    expect(writes('cover_claims', 'INSERT'), 5000);
    resetWrites();
    final repeated = Stopwatch()..start();
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: 'scale',
        references: incoming);
    repeated.stop();
    expect(observer.select('SELECT * FROM fixture_writes'), isEmpty);
    // 只记录真实耗时；机器、SQLite和测试计数触发器会影响数值，不设时间阈值。
    // ignore: avoid_print
    print('5000条封面快照：首次 ${first.elapsedMilliseconds}ms，'
        '重复 ${repeated.elapsedMilliseconds}ms（含写量计数触发器）');
  });
}
