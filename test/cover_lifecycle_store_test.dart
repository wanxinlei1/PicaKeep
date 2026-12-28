import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory root;
  late Directory sharedRoot;
  late CoverLifecycleStore store;
  final jm = CoverIdentity.fromSource('jm', '123')!;
  final pixiv = CoverIdentity.fromSource('pixiv', '123')!;

  CoverReference ref(CoverIdentity identity, String owner) =>
      CoverReference(identity: identity, ownerId: owner);

  Future<bool> publish(CoverIdentity identity, String key,
      {bool visible = false,
      CoverOwnerKind? requestCategory,
      String? localSourceId,
      int bytes = 10}) async {
    final ticket = await store.beginEntityPublication(identity, key,
        visibleRequest: visible,
        requestCategory: requestCategory,
        localSourceId: localSourceId);
    return store.mutateEntity(
        key,
        (mutation) => mutation.publish(ticket,
            path: p.join(root.path, '$key.png'), byteLength: bytes));
  }

  Future<void> recovered([List<CoverOwnerKind> kinds = const []]) async {
    await store.beginOwnerRecoveryInventory(kinds);
    for (final kind in kinds) {
      await store.markOwnerKindEnumerated(kind, complete: true);
    }
  }

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    sharedRoot = await Directory.systemTemp.createTemp('cover-shared-');
    App.dataPath = sharedRoot.path;
  });

  tearDownAll(() async {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    await sharedRoot.delete(recursive: true);
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cover-lifecycle-');
    store = await CoverLifecycleStore.open(root.path, sessionId: 'first');
  });

  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });

  test('真实重开保留多个业务对象，删除单夹关联不影响历史和另一夹', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'favorites-db',
        references: [
          ref(jm, 'folder-a'),
          ref(jm, 'folder-b'),
          ref(jm, 'folder-b')
        ]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'history-db',
        references: [ref(jm, 'history-123'), ref(pixiv, 'pixiv-123')]);
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    expect(
        (await store.recoveryStates())
            .every((item) => item.state == CoverRecoveryState.unknown),
        isTrue);
    expect((await store.inspect(jm))!.references, hasLength(3));
    expect((await store.inspect(pixiv))!.references, hasLength(1));

    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'favorites-db',
        references: [ref(jm, 'folder-b')]);
    final record = (await store.inspect(jm))!;
    expect(record.references.map((item) => item.ownerId),
        unorderedEquals(['folder-b', 'history-123']));
    expect(record.retention, CoverRetention.persistent);
  });

  test('未知身份和失败快照不会撤销旧关联，完整空快照只替换本scope', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'first-db',
        references: [ref(jm, 'old')]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'second-db',
        references: [ref(jm, 'other-root')]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'first-db',
        references: [ref(pixiv, 'new')],
        unresolvedCount: 1);
    expect((await store.inspect(jm))!.references, hasLength(2));
    expect((await store.inspect(pixiv))!.references, hasLength(1));
    expect(
        (await store.recoveryStates())
            .singleWhere((item) => item.scope == 'first-db')
            .state,
        CoverRecoveryState.partial);

    await store.markScopeFailed(
        kind: CoverOwnerKind.localFavorite, scope: 'first-db');
    expect((await store.inspect(jm))!.references, hasLength(2));
    final failed = (await store.recoveryStates())
        .singleWhere((item) => item.scope == 'first-db');
    expect(failed.state, CoverRecoveryState.failed);
    expect(failed.unresolvedCount, 1);

    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite, scope: 'first-db', references: []);
    expect((await store.inspect(jm))!.references.single.ownerId, 'other-root');
    expect((await store.inspect(pixiv))!.retention, CoverRetention.unknown);
    expect(
        (await store.recoveryStates())
            .any((item) => item.kind == CoverOwnerKind.networkFavorite),
        isFalse);
  });

  test('SQL中途失败整体回滚，后续事件仍可提交', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'db',
        references: [ref(jm, 'old')]);
    final database =
        sqlite3.open(p.join(root.path, 'cover_lifecycle', 'ledger.db'));
    try {
      database.execute('''
        CREATE TRIGGER fail_ref BEFORE INSERT ON cover_refs
        WHEN NEW.owner_id = 'reject'
        BEGIN SELECT RAISE(ABORT, 'fixture'); END;
      ''');
      await expectLater(
          store.replaceOwnerScope(
              kind: CoverOwnerKind.history,
              scope: 'db',
              references: [ref(pixiv, 'reject')]),
          throwsA(isA<SqliteException>()));
      expect((await store.inspect(jm))!.references.single.ownerId, 'old');
      expect(await store.inspect(pixiv), isNull);
      expect((await store.recoveryStates()).single.state,
          CoverRecoveryState.complete);
      database.execute('DROP TRIGGER fail_ref');
      await store.replaceOwnerScope(
          kind: CoverOwnerKind.history,
          scope: 'db',
          references: [ref(pixiv, 'accepted')]);
      expect(
          (await store.inspect(pixiv))!.references.single.ownerId, 'accepted');
    } finally {
      database.dispose();
    }
  });

  test('排队时冻结快照，并发事件按顺序生效', () async {
    final mutable = [ref(jm, 'first')];
    final first = store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'one', references: mutable);
    mutable.clear();
    final second = store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'two',
        references: [ref(jm, 'second')]);
    await Future.wait([first, second]);
    expect((await store.inspect(jm))!.references, hasLength(2));
  });

  test('弃置调用方的微任务环境不会阻塞后续账本操作', () async {
    final abandoned = Zone.current.fork(
        specification: ZoneSpecification(
            scheduleMicrotask: (self, parent, zone, callback) {}));
    abandoned.run(() {
      unawaited(store.replaceOwnerScope(
          kind: CoverOwnerKind.history,
          scope: 'abandoned',
          references: [ref(jm, 'first')]));
    });
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'active',
        references: [ref(jm, 'second')]);
    expect((await store.inspect(jm))!.references.map((item) => item.ownerId),
        unorderedEquals(['first', 'second']));
  });

  test('首次懒开来自弃置调用方时，后续调用仍能取得共享账本', () async {
    final abandoned = Zone.current.fork(
        specification: ZoneSpecification(
            scheduleMicrotask: (self, parent, zone, callback) {}));
    abandoned.run(() {
      unawaited(CoverLifecycleStore.forCurrentRoot());
    });
    final shared = await CoverLifecycleStore.forCurrentRoot();
    expect(shared.dataRoot, App.dataPath);
    await shared.close();
  });

  test('共享账本打开失败传回调用方，修复版本后允许重试', () async {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    final path = p.join(sharedRoot.path, 'cover_lifecycle', 'ledger.db');
    final unsupported = sqlite3.open(path);
    unsupported.userVersion = 42;
    unsupported.dispose();
    await expectLater(CoverLifecycleStore.forCurrentRoot(), throwsStateError);
    final repaired = sqlite3.open(path);
    repaired.userVersion = 1;
    repaired.dispose();
    final shared = await CoverLifecycleStore.forCurrentRoot();
    expect(shared.dataRoot, App.dataPath);
    await shared.close();
  });

  test('迟到来源不能覆盖新探测，原件仍原地存在且重开后重新核实', () async {
    final original =
        await File(p.join(root.path, 'original.png')).writeAsBytes([1, 2, 3]);
    final old = await store.beginSourceObservation(jm, 'download');
    final fresh = await store.beginSourceObservation(jm, 'download');
    expect(
        await store.commitSourceObservation(fresh,
            kind: CoverSourceKind.downloadOriginal,
            locator: original.path,
            revision: 'new'),
        isTrue);
    expect(
        await store.commitSourceObservation(old,
            kind: CoverSourceKind.downloadOriginal,
            locator: original.path,
            revision: 'old'),
        isFalse);
    final record = (await store.inspect(jm))!;
    expect(record.sources.single.revision, 'new');
    expect(record.retention, CoverRetention.local);
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    final reloaded = (await store.inspect(jm))!;
    expect(reloaded.sources.single.locator, original.path);
    expect(reloaded.sources.single.verifiedInCurrentSession, isFalse);
    expect(reloaded.retention, CoverRetention.unknown);
    expect(await original.readAsBytes(), [1, 2, 3]);
  });

  test('跨根、跨实例与重开后的旧来源凭证均被拒绝', () async {
    final old = await store.beginSourceObservation(jm, 'same');
    final otherRoot = await Directory(p.join(root.path, 'other')).create();
    final other =
        await CoverLifecycleStore.open(otherRoot.path, sessionId: 'first');
    try {
      await other.beginSourceObservation(jm, 'same');
      expect(
          await other.commitSourceObservation(old,
              kind: CoverSourceKind.downloadOriginal,
              locator: p.join(root.path, 'wrong.png')),
          isFalse);
      expect((await other.inspect(jm))!.sources, isEmpty);
    } finally {
      await other.close();
    }
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    expect(
        await store.commitSourceObservation(old,
            kind: CoverSourceKind.downloadOriginal,
            locator: p.join(root.path, 'old.png')),
        isFalse);
  });

  test('未知账本版本拒绝接管，不重置成空账本', () async {
    await store.close();
    final database =
        sqlite3.open(p.join(root.path, 'cover_lifecycle', 'ledger.db'));
    database.userVersion = 42;
    database.dispose();
    await expectLater(
        CoverLifecycleStore.open(root.path, sessionId: 'unsupported'),
        throwsStateError);
    final preserved =
        sqlite3.open(p.join(root.path, 'cover_lifecycle', 'ledger.db'));
    expect(preserved.userVersion, 42);
    preserved.dispose();
  });

  test('字节身份区分鉴权与尺寸，等价请求头不因顺序和大小写分裂', () {
    String key(Map<String, String> headers, [String variant = 'original']) =>
        CoverEntityKey.network('https://cover.invalid/1',
                headers: headers, variant: variant)
            .key;
    expect(key({'Cookie': 'private', 'Referer': 'site'}),
        key({'referer': 'site', 'cookie': 'private'}));
    expect(key({'Cookie': 'private'}), isNot(key({'Cookie': 'other'})));
    expect(
        key({'Cookie': 'private'}), isNot(key({'Cookie': 'private'}, 'small')));
    expect(key({'Cookie': 'private'}), isNot(contains('private')));
    expect(CoverEntityKey.local('source', revision: '1').key,
        isNot(CoverEntityKey.local('source', revision: '2').key));
  });

  test('共享实体只计一次，分类清理不改业务关系且普通恢复不复活申请', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'db',
        references: [ref(jm, 'history')]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'db',
        references: [ref(pixiv, 'favorite')]);
    await recovered();
    await publish(jm, 'shared', bytes: 25);
    await publish(pixiv, 'shared', bytes: 25);
    final before = await store.statistics();
    expect(before.totalBytes, 25);
    expect(before.categories[CoverOwnerKind.history]!.reclaimableBytes, 0);
    final late =
        await store.beginEntityPublication(jm, 'shared', visibleRequest: true);
    await store.clearCategory(CoverOwnerKind.history);
    expect(
        await store.mutateEntity(
            'shared', (mutation) => mutation.canPublish(late)),
        isFalse);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'db',
        references: [ref(jm, 'history')]);
    expect((await store.inspect(jm))!.references, hasLength(1));
    expect((await store.inspectEntity('shared'))!.categories,
        [CoverOwnerKind.localFavorite]);
    expect(
        (await store.statistics())
            .categories[CoverOwnerKind.localFavorite]!
            .reclaimableBytes,
        25);
    await publish(jm, 'shared');
    expect((await store.inspectEntity('shared'))!.categories,
        [CoverOwnerKind.localFavorite]);
    await publish(jm, 'shared', visible: true);
    expect((await store.inspectEntity('shared'))!.categories,
        [CoverOwnerKind.localFavorite]);
    await publish(jm, 'shared',
        visible: true, requestCategory: CoverOwnerKind.history);
    expect(
        (await store.inspectEntity('shared'))!.categories,
        unorderedEquals(
            [CoverOwnerKind.localFavorite, CoverOwnerKind.history]));
  });

  test('仅取消在飞发布不修改其它分类申请，旧票据拒绝且新请求成功', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'history',
        references: [ref(jm, 'history')]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'favorite',
        references: [ref(pixiv, 'favorite')]);
    await recovered();
    await publish(jm, 'history-entity', bytes: 7);
    await publish(pixiv, 'favorite-entity', bytes: 11);
    final old =
        await store.beginEntityPublication(jm, 'pending', visibleRequest: true);
    await store.invalidateEntityPublications();
    expect(
        await store.mutateEntity(
            'pending', (mutation) => mutation.canPublish(old)),
        isFalse);
    expect((await store.inspectEntity('history-entity'))!.categories,
        [CoverOwnerKind.history]);
    expect((await store.inspectEntity('favorite-entity'))!.categories,
        [CoverOwnerKind.localFavorite]);
    expect((await store.statistics()).totalBytes, 18);
    expect((await store.inspect(jm))!.references, hasLength(1));
    await publish(jm, 'pending', visible: true);
    expect((await store.inspectEntity('pending'))!.categories,
        [CoverOwnerKind.history]);
  });

  test('明确退休scope删除恢复行，重启后不会阻塞其余已完整恢复范围', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: 'removed-root',
        references: [ref(jm, 'removed-work')]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: 'remaining-root',
        references: [ref(pixiv, 'remaining-work')]);
    await publish(jm, 'old-cache');
    final pending =
        await store.beginEntityPublication(jm, 'pending', visibleRequest: true);
    await store.retireOwnerScope(CoverOwnerKind.localWork, 'removed-root');
    expect((await store.inspect(jm))!.references, isEmpty);
    expect(
        await store.mutateEntity(
            'pending', (mutation) => mutation.canPublish(pending)),
        isFalse);
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    await store.beginOwnerRecoveryInventory([CoverOwnerKind.localWork]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: 'remaining-root',
        references: [ref(pixiv, 'remaining-work')]);
    await store.markOwnerKindEnumerated(CoverOwnerKind.localWork,
        complete: true);
    expect(await store.isRecoveryComplete(), isTrue);
    expect(
        (await store.recoveryStates())
            .any((state) => state.scope == 'removed-root'),
        isFalse);
    expect((await store.inspect(pixiv))!.references, hasLength(1));
  });

  test('恢复失败、partial、未枚举根及旧scope均禁止上一会话零关联回收', () async {
    await publish(jm, 'session');
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'old-root', references: []);
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    expect(
        await store
            .deletionCandidates(CoverEntityDeletionReason.previousSession),
        isEmpty);
    await store.beginOwnerRecoveryInventory([CoverOwnerKind.history]);
    await store.markOwnerKindEnumerated(CoverOwnerKind.history,
        complete: false);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'old-root', references: []);
    expect(await store.isRecoveryComplete(), isFalse);
    await store.markOwnerKindEnumerated(CoverOwnerKind.history, complete: true);
    expect(await store.isRecoveryComplete(), isTrue);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'new-root',
        references: [],
        unresolvedCount: 1);
    expect(
        await store
            .deletionCandidates(CoverEntityDeletionReason.previousSession),
        isEmpty);
    await store.markScopeFailed(
        kind: CoverOwnerKind.history, scope: 'new-root');
    expect(
        await store
            .deletionCandidates(CoverEntityDeletionReason.previousSession),
        isEmpty);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history, scope: 'new-root', references: []);
    expect(
        (await store
                .deletionCandidates(CoverEntityDeletionReason.previousSession))
            .single
            .key,
        'session');
    await store.touchEntity('session');
    expect(
        await store
            .deletionCandidates(CoverEntityDeletionReason.previousSession),
        isEmpty);
  });

  test('本地生成物须同时有来源与本地owner，跨会话及清配额仍保留', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: 'root',
        references: [ref(jm, 'local')]);
    await publish(jm, 'unbound');
    expect((await store.inspectEntity('unbound'))!.retention,
        CoverRetention.persistent);
    final source = await store.beginSourceObservation(jm, 'generated');
    await store.commitSourceObservation(source,
        kind: CoverSourceKind.localGenerated,
        locator: p.join(root.path, 'generated.png'));
    await publish(jm, 'generated', localSourceId: 'generated');
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    expect((await store.inspectEntity('generated'))!.retention,
        CoverRetention.local);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: 'root',
        references: [ref(jm, 'local')]);
    await recovered([CoverOwnerKind.localWork]);
    await store.clearAllClaims();
    expect((await store.inspectEntity('generated'))!.retention,
        CoverRetention.local);
    expect(
        (await store.deletionCandidates(CoverEntityDeletionReason.quota))
            .map((entity) => entity.key),
        isNot(contains('generated')));
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork, scope: 'root', references: []);
    expect((await store.inspectEntity('generated'))!.retention,
        CoverRetention.session);
    expect(
        await store
            .deletionCandidates(CoverEntityDeletionReason.previousSession),
        isEmpty);
  });

  test('lease与代际保护删除，实体移除重建不会重用旧ticket', () async {
    await recovered();
    await publish(jm, 'managed');
    final lease = await store.acquireEntityLease('managed');
    expect(await store.deletionCandidates(CoverEntityDeletionReason.quota),
        isEmpty);
    await lease.release();
    await lease.release();
    final stale = await store.beginEntityPublication(jm, 'managed');
    final oldGeneration = (await store.inspectEntity('managed'))!.generation;
    final removed = await store.mutateEntity(
        'managed',
        (mutation) => [
              mutation.canDelete(
                  generation: oldGeneration,
                  reason: CoverEntityDeletionReason.quota),
              mutation.remove(
                  generation: oldGeneration,
                  reason: CoverEntityDeletionReason.quota),
            ]);
    expect(removed, [true, true]);
    await publish(jm, 'managed');
    expect(
        await store.mutateEntity(
            'managed', (mutation) => mutation.canPublish(stale)),
        isFalse);
    expect(
        await store.mutateEntity(
            'managed',
            (mutation) => mutation.canDelete(
                generation: oldGeneration,
                reason: CoverEntityDeletionReason.quota)),
        isFalse);
  });

  test('异步mutation不依附调用方Zone，过期view不可重用且异常后继续串行', () async {
    await recovered();
    await publish(jm, 'managed');
    final entered = Completer<void>();
    final release = Completer<void>();
    CoverEntityMutation? expired;
    final abandoned = Zone.current.fork(
        specification: ZoneSpecification(
            scheduleMicrotask: (self, parent, zone, callback) {}));
    abandoned.run(() {
      unawaited(store.mutateEntity('managed', (mutation) async {
        expired = mutation;
        entered.complete();
        await release.future;
      }));
    });
    await entered.future;
    final clear = store.clearAllClaims();
    release.complete();
    await clear;
    expect(() => expired!.record, throwsStateError);
    await expectLater(
        store.mutateEntity('managed', (_) async {
          await Future<void>.value();
          throw StateError('fixture');
        }),
        throwsStateError);
    expect((await store.inspectEntity('managed'))!.key, 'managed');
  });

  test('已知下载原件不能进入实体删除视图，来源撤销拒绝迟到观察', () async {
    final source = await store.beginSourceObservation(jm, 'original');
    final path = p.join(root.path, 'original.png');
    await store.commitSourceObservation(source,
        kind: CoverSourceKind.downloadOriginal, locator: path);
    final ticket = await store.beginEntityPublication(jm, 'bad');
    await expectLater(
        store.mutateEntity('bad',
            (mutation) => mutation.publish(ticket, path: path, byteLength: 10)),
        throwsArgumentError);
    expect(await store.inspectEntity('bad'), isNull);
    final late = await store.beginSourceObservation(jm, 'original');
    await store.removeSourceObservation(jm, 'original');
    expect(
        await store.commitSourceObservation(late,
            kind: CoverSourceKind.downloadOriginal, locator: path),
        isFalse);
  });

  test('schema1原地迁移保留旧索引、来源、引用和恢复信息', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'old-db',
        references: [ref(jm, 'old')]);
    final source = await store.beginSourceObservation(jm, 'original');
    await store.commitSourceObservation(source,
        kind: CoverSourceKind.downloadOriginal,
        locator: p.join(root.path, 'original.png'));
    await store.close();
    final database =
        sqlite3.open(p.join(root.path, 'cover_lifecycle', 'ledger.db'));
    database.execute('DROP TABLE cover_claims');
    database.userVersion = 1;
    database.dispose();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'migrated');
    final record = (await store.inspect(jm))!;
    expect(record.references.single.ownerId, 'old');
    expect(record.sources.single.id, 'original');
    expect(record.retention, CoverRetention.persistent);
    expect((await store.recoveryStates()).single.state,
        CoverRecoveryState.unknown);
    await store.clearCategory(CoverOwnerKind.history);
    await store.close();
    store = await CoverLifecycleStore.open(root.path, sessionId: 'third');
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'old-db',
        references: [ref(jm, 'old')]);
    expect((await store.inspect(jm))!.retention, CoverRetention.unknown);
  });

  test('原件派生物绑定来源代际，删除再观察同源也不能复活旧生成结果', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: 'root',
        references: [ref(jm, 'download')]);
    final observation = await store.beginSourceObservation(jm, 'original');
    await store.commitSourceObservation(observation,
        kind: CoverSourceKind.downloadOriginal,
        locator: p.join(root.path, 'original.png'));
    final captured = (await store.captureSource(jm, 'original'))!;
    final old = await store.beginEntityPublication(jm, 'thumb',
        localSourceId: 'original', sourceTicket: captured);
    final accepted = await store.mutateEntity(
        'thumb',
        (mutation) => mutation.publish(old,
            path: p.join(root.path, 'thumb.png'), byteLength: 5));
    expect(accepted, isTrue);
    expect(
        (await store.inspectEntity('thumb'))!.retention, CoverRetention.local);
    await store.forgetSource(jm, 'original');
    expect(await store.captureSource(jm, 'original'), isNull);
    final reobserved = await store.beginSourceObservation(jm, 'original');
    expect(await store.captureSource(jm, 'original'), isNull,
        reason: '新探测未提交时不能把新代际与旧来源组合');
    await store.commitSourceObservation(reobserved,
        kind: CoverSourceKind.downloadOriginal,
        locator: p.join(root.path, 'new-original.png'));
    final stale =
        await store.beginEntityPublication(jm, 'thumb', sourceTicket: captured);
    expect(
        await store.mutateEntity(
            'thumb', (mutation) => mutation.canPublish(stale)),
        isFalse);
    final freshSource = (await store.captureSource(jm, 'original'))!;
    final fresh = await store.beginEntityPublication(jm, 'thumb',
        sourceTicket: freshSource);
    expect(
        await store.mutateEntity(
            'thumb',
            (mutation) => mutation.publish(fresh,
                path: p.join(root.path, 'thumb.png'), byteLength: 5)),
        isTrue);
    expect((await store.entitiesForWork(jm)).single.key, 'thumb');
  });

  test('网络共用任务加入者沿用生产代际，等待期间清理后不会重新申请', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.history,
        scope: 'db',
        references: [ref(jm, 'history')]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localFavorite,
        scope: 'db',
        references: [ref(pixiv, 'favorite')]);
    expect(await store.hasOwnerScopeReferences(CoverOwnerKind.history, 'db'),
        isTrue);
    expect(
        await store.hasOwnerScopeReferences(CoverOwnerKind.history, 'missing'),
        isFalse);
    final producer =
        await store.beginEntityPublication(jm, 'network', visibleRequest: true);
    final joined = await store.joinEntityPublication(producer, pixiv);
    expect(
        await store.mutateEntity(
            'network',
            (mutation) => mutation.publish(producer,
                path: p.join(root.path, 'network.img'), byteLength: 4)),
        isTrue);
    expect(
        await store.mutateEntity(
            'network',
            (mutation) => mutation.publish(joined,
                path: p.join(root.path, 'network.img'), byteLength: 4)),
        isTrue);
    expect((await store.inspectEntity('network'))!.workKeys, hasLength(2));
    await store.clearCategory(CoverOwnerKind.localFavorite);
    final lateJoin = await store.joinEntityPublication(producer, pixiv);
    expect(
        await store.mutateEntity(
            'network', (mutation) => mutation.canPublish(lateJoin)),
        isFalse);
    expect((await store.inspectEntity('network'))!.categories,
        [CoverOwnerKind.history]);
  });

  test('派生物继承生成前清理代际，正式路径迟到确定也不能复活', () async {
    final prototype = await store.beginEntityPublication(jm, 'prototype');
    await store.clearAllClaims();
    final late = await store.beginEntityPublication(jm, 'late-path',
        inheritedEpochs: prototype);
    expect(
        await store.mutateEntity(
            'late-path', (mutation) => mutation.canPublish(late)),
        isFalse);
    final fresh = await store.beginEntityPublication(jm, 'fresh-path');
    expect(
        await store.mutateEntity(
            'fresh-path', (mutation) => mutation.canPublish(fresh)),
        isTrue);
  });

  test('同一物理根多个账本实例共用异步实体操作边界', () async {
    final other = await CoverLifecycleStore.open(root.path, sessionId: 'first');
    final entered = Completer<void>();
    final release = Completer<void>();
    try {
      final first = store.mutateEntity('network', (_) async {
        entered.complete();
        await release.future;
      });
      await entered.future;
      var secondStarted = false;
      final second = other.mutateEntity('network', (_) {
        secondStarted = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(secondStarted, isFalse);
      release.complete();
      await Future.wait([first, second]);
      expect(secondStarted, isTrue);
    } finally {
      if (!release.isCompleted) release.complete();
      await other.close();
    }
  });

  test('来源新版本只降级旧实体，同版本重核不复活更早版本', () async {
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: 'root',
        references: [ref(jm, 'local')]);
    final path = p.join(root.path, 'original.png');
    Future<void> observe(String revision) async {
      final source = await store.beginSourceObservation(jm, 'source');
      await store.commitSourceObservation(source,
          kind: CoverSourceKind.downloadOriginal,
          locator: path,
          revision: revision);
    }

    await observe('v1');
    await publish(jm, 'old-thumb', localSourceId: 'source');
    final pending = await store.beginSourceObservation(jm, 'source');
    expect((await store.inspectEntity('old-thumb'))!.retention,
        CoverRetention.local);
    expect(await store.captureSource(jm, 'source'), isNull);
    await store.commitSourceObservation(pending,
        kind: CoverSourceKind.downloadOriginal, locator: path, revision: 'v1');
    expect((await store.inspectEntity('old-thumb'))!.retention,
        CoverRetention.local);
    await observe('v2');
    expect((await store.inspectEntity('old-thumb'))!.retention,
        CoverRetention.persistent);
    await publish(jm, 'new-thumb', localSourceId: 'source');
    await observe('v2');
    expect((await store.inspectEntity('new-thumb'))!.retention,
        CoverRetention.local);
    expect((await store.inspectEntity('old-thumb'))!.retention,
        CoverRetention.persistent);
  });
}
