import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' as base;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cache_file_inventory.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/online_cover_pin_store.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/pages/tools.dart' show loadToolsCacheSnapshot;
import 'package:picakeep/tools/io_tools.dart';

import 'support/cover_lifecycle_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  configureCoverLifecycleSqlite();
  final cache = CoverCache.instance;
  final pins = OnlineCoverPinStore.instance;
  final local = CoverIdentity.fromSource('jm', '123')!;
  final history = CoverIdentity.fromSource('pixiv', '456')!;
  late Directory workspace;
  late CoverLifecycleStore store;

  Future<File> write(String relative,
      [List<int> bytes = const [1, 2, 3]]) async {
    final file = File(p.join(App.cachePath, relative));
    await file.parent.create(recursive: true);
    return file.writeAsBytes(bytes, flush: true);
  }

  Future<void> own(CoverOwnerKind kind, CoverIdentity identity) =>
      store.replaceOwnerScope(
          kind: kind,
          scope: kind.name,
          references: [CoverReference(identity: identity, ownerId: 'owner')]);

  Future<File> network(String name) async {
    final body = await write('online_images/$name.png');
    await write('online_images/$name.json', utf8.encode('{"extension":"png"}'));
    final key = CoverEntityKey.network('https://cover.invalid/$name').key;
    final ticket =
        await store.beginEntityPublication(history, key, visibleRequest: true);
    final published = await store.mutateEntity(key,
        (mutation) => mutation.publish(ticket, path: body.path, byteLength: 3));
    expect(published, isTrue);
    await cache.refreshProtection();
    return body;
  }

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('cache-cleanup-entry-');
    App.dataPath = p.join(workspace.path, 'data');
    App.cachePath = p.join(workspace.path, 'cache');
  });

  setUp(() async {
    for (final path in [App.dataPath, App.cachePath]) {
      final directory = Directory(path);
      if (await directory.exists()) await directory.delete(recursive: true);
    }
    await Directory(App.dataPath).create(recursive: true);
    await Directory(App.cachePath).create(recursive: true);
    pins.resetCache();
    LogManager.clear();
    store = await CoverLifecycleStore.forCurrentRoot();
    await store.beginOwnerRecoveryInventory([]);
    await cache.initialize();
  });

  tearDown(() async {
    await store.close();
    pins.resetCache();
  });
  tearDownAll(() => workspace.delete(recursive: true));

  test('base全局入口清理持久副本，保留一类、业务记录和冷加载旧pin及metadata', () async {
    await own(CoverOwnerKind.localWork, local);
    await own(CoverOwnerKind.history, history);
    final generated = await write('local/generated.png');
    await cache.registerLocalDisplay(local,
        sourceId: 'source', path: generated.path, generated: true);
    final persistent = await network('persistent');
    final old = await write('online_images/legacy.png');
    final oldMetadata = await write('online_images/legacy.json');
    await pins.pin(old.path);
    pins.resetCache();
    final ordinary = await write('preview/disposable.jpg');

    await base.eraseCache();

    expect(await generated.exists(), isTrue);
    expect(await persistent.exists(), isFalse);
    expect(await File('${p.withoutExtension(persistent.path)}.json').exists(),
        isFalse);
    expect(await old.exists(), isTrue);
    expect(await oldMetadata.exists(), isTrue);
    expect(
        await File(p.join(App.cachePath, 'online_images', 'pinned_covers.json'))
            .exists(),
        isTrue);
    expect(await ordinary.exists(), isFalse);
    expect((await store.inspect(history))!.references, hasLength(1));
    final coverLog =
        LogManager.logs.lastWhere((log) => log.title == 'CoverCache');
    expect(coverLog.content,
        contains('operation=manual category=all count=1 bytes=3'));
    expect(coverLog.content, isNot(contains(App.cachePath)));
  });

  test('全局入口和旧库存LRU都不能绕过未知恢复状态的实体守卫', () async {
    final unknown = await network('unknown');
    final metadata = File('${p.withoutExtension(unknown.path)}.json');
    await store.beginOwnerRecoveryInventory([CoverOwnerKind.history]);
    await eraseCache();
    final inventory = await scanCacheFiles([App.cachePath]);
    await trimCacheInventory(inventory,
        limitBytes: 1, isCurrent: () => true, isProtected: (_) => false);
    expect(await unknown.exists(), isTrue);
    expect(await metadata.exists(), isTrue);
  });

  test('单项用途清理不清其它用途或撤销其它封面分类', () async {
    await own(CoverOwnerKind.history, history);
    final retained = await network('retained');
    final pending = await store.beginEntityPublication(history, 'pending',
        visibleRequest: true);
    final preview = await write('preview/preview.jpg');
    final tile = await write('readerTile/tile.png');
    await eraseCache(purpose: 'preview');
    expect(await preview.exists(), isFalse);
    expect(await tile.exists(), isTrue);
    expect(await retained.exists(), isTrue);
    final entities = await store.entitiesForWork(history);
    expect(entities.single.categories, [CoverOwnerKind.history]);
    expect(
        await store.mutateEntity(
            'pending', (mutation) => mutation.canPublish(pending)),
        isFalse);
    final cleanupLog =
        LogManager.logs.lastWhere((log) => log.title == 'CacheCleanup');
    expect(
        cleanupLog.content,
        contains(
            'operation=purpose-preview count=1 bytes=3 reasons=cache-file'));
    expect(cleanupLog.content, isNot(contains(App.cachePath)));
  });

  test('旧索引损坏保留未知旧缓存，只有明确解除兼容保护后才能清理', () async {
    final body = await write('online_images/unknown-legacy.png');
    final metadata = await write('online_images/unknown-legacy.json');
    final index =
        await write('online_images/pinned_covers.json', utf8.encode('{broken'));
    pins.resetCache();
    await eraseCache();
    expect(pins.hasUnresolvedIndex, isTrue);
    expect(await body.exists(), isTrue);
    expect(await metadata.exists(), isTrue);
    expect(await index.exists(), isTrue);
    await pins.clearAll();
    await eraseCache();
    expect(await body.exists(), isFalse);
    expect(await metadata.exists(), isFalse);
  });

  test('工具统计包含未知旧本地副本但不删除或改写该文件', () async {
    final legacy = File(p.join(App.dataPath, 'local_library_cache',
        'managed_download_covers', 'unknown-old.png'));
    await legacy.parent.create(recursive: true);
    await legacy.writeAsBytes(List.filled(11, 2));
    final snapshot = await loadToolsCacheSnapshot();
    expect(snapshot.totalBytes, 11);
    expect(snapshot.purposeBytes['cover'], 11);
    expect(await legacy.readAsBytes(), List.filled(11, 2));
    await eraseCache();
    expect(await legacy.exists(), isTrue);
  });

  test('封面用途清理接管的旧目录文件，同时保留未知文件与原件', () async {
    await own(CoverOwnerKind.localWork, local);
    final work =
        await Directory(p.join(workspace.path, 'legacy-work')).create();
    final original =
        await File(p.join(work.path, 'source.jpg')).writeAsBytes([9]);
    final legacyRoot =
        p.join(App.dataPath, 'local_library_cache', 'managed_download_covers');
    final adopted = File(p.join(legacyRoot, 'adopted.png'));
    final unknown = File(p.join(legacyRoot, 'unknown.png'));
    await adopted.parent.create(recursive: true);
    await adopted.writeAsBytes([1, 2, 3]);
    await unknown.writeAsBytes([4, 5]);
    await registerLocalCoverSource(local, work.path, original.path);
    final sourceId = localCoverSourceId(local, work.path);
    final publish =
        await cache.prepareLocalDerivative(local, sourceId: sourceId);
    await publish(adopted.path);
    expect((await store.entitiesForWork(local)).single.retention,
        CoverRetention.local);
    await removeLocalCoverSource(local, work.path);
    await eraseCache(purpose: 'cover');
    expect(await adopted.exists(), isFalse);
    expect(await unknown.readAsBytes(), [4, 5]);
    expect(await original.readAsBytes(), [9]);
    final log =
        LogManager.logs.lastWhere((entry) => entry.title == 'CacheCleanup');
    expect(
        log.content,
        contains(
            'operation=purpose-cover count=1 bytes=3 reasons=managed-entity'));
    expect(log.content, isNot(contains(workspace.path)));
  });

  test('旧库存配额不把一类占用计入闲置上限，也不独立删除网络metadata', () async {
    final generated = await write('covers/generated.png', List.filled(100, 7));
    final other = await write('preview/ordinary.jpg', List.filled(10, 1));
    final orphanMetadata = await write('online_images/orphan.json');
    final key = CoverCacheGuard.key(generated.path);
    CoverCacheGuard.quotaExemptPaths.add(key);
    addTearDown(() => CoverCacheGuard.quotaExemptPaths.remove(key));
    final inventory = await scanCacheFiles([App.cachePath]);
    await trimCacheInventory(inventory,
        limitBytes: 13, isCurrent: () => true, isProtected: (_) => false);
    expect(await generated.exists(), isTrue);
    expect(await other.exists(), isTrue);
    expect(await orphanMetadata.exists(), isTrue);
  });

  test('配额清理只写脱敏汇总，不逐文件记录', () async {
    final removable = await write('preview/quota.jpg', List.filled(10, 1));
    final inventory = await scanCacheFiles([App.cachePath]);
    await trimCacheInventory(inventory,
        limitBytes: 1, isCurrent: () => true, isProtected: (_) => false);
    expect(await removable.exists(), isFalse);
    final quotaLog =
        LogManager.logs.lastWhere((log) => log.title == 'CacheQuota');
    expect(quotaLog.content,
        contains('operation=quota count=1 bytes=10 reasons=cache-file'));
    expect(quotaLog.content, isNot(contains(removable.path)));
    expect(quotaLog.content, isNot(contains('http')));
  });

  test('ImageDiskQuota 配额回收也写聚合摘要', () async {
    final removable =
        await write('preview/quota-admit.jpg', List.filled(10, 1));
    final previous = ImageDiskQuota.overrideForTesting;
    final quota = ImageDiskQuota(
        roots: () => [App.cachePath],
        idleLimitBytes: () => 1,
        space: (_) async => const ImageDiskSpace(1 << 30, 'fixture'));
    ImageDiskQuota.overrideForTesting = quota;
    addTearDown(() async {
      await quota.drain();
      ImageDiskQuota.overrideForTesting = previous;
    });
    await quota.refresh();
    await expectLater(
        quota.admitPublication(p.join(App.cachePath, 'preview', 'next.png'),
            maximumBytes: 1),
        throwsA(isA<ImageDiskQuotaExceeded>()));
    expect(await removable.exists(), isFalse);
    final quotaLog =
        LogManager.logs.lastWhere((log) => log.title == 'ImageDiskQuota');
    expect(quotaLog.content,
        contains('operation=quota count=1 bytes=10 reasons=cache-file'));
    expect(quotaLog.content, isNot(contains(removable.path)));
  });

  test('封面文件单项覆盖转存副本，保留原件和其它用途缓存', () async {
    await own(CoverOwnerKind.history, history);
    final original = await File(p.join(workspace.path, 'original.jpg'))
        .writeAsBytes([9, 8, 7]);
    final savedQuota = ImageDiskQuota.overrideForTesting;
    final quota = ImageDiskQuota(
        roots: () =>
            [App.cachePath, p.join(App.dataPath, 'cover_lifecycle', 'files')],
        idleLimitBytes: () => 1000000,
        space: (_) async => const ImageDiskSpace(1 << 30, 'fixture-volume'));
    ImageDiskQuota.overrideForTesting = quota;
    addTearDown(() async {
      await quota.drain();
      ImageDiskQuota.overrideForTesting = savedQuota;
      await original.delete();
    });
    final release =
        await cache.preserveBeforeDelete(history, coverPath: original.path);
    final preserved = (await store.entitiesForWork(history)).single;
    expect(
        p.isWithin(
            p.join(App.dataPath, 'cover_lifecycle', 'files'), preserved.path),
        isTrue);
    await release();
    final tile = await write('readerTile/keep.png');
    await eraseCache(purpose: 'cover');
    expect(await File(preserved.path).exists(), isFalse);
    expect(await tile.exists(), isTrue);
    expect(await original.readAsBytes(), [9, 8, 7]);
    expect((await store.inspect(history))!.references, hasLength(1));
  });

  test('工具统计刷新在超限时仍只读，单项清理后不会顺带全局回收', () async {
    final savedLimit = base.appdata.appSettings.cacheLimit;
    base.appdata.appSettings.cacheLimit = 1;
    addTearDown(() => base.appdata.appSettings.cacheLimit = savedLimit);
    final tile =
        await write('readerTile/over-limit.png', List.filled(2 << 20, 1));
    final preview = await write('preview/remove.png');
    final before = await loadToolsCacheSnapshot();
    expect(before.totalBytes, greaterThan(1 << 20));
    expect(await tile.exists(), isTrue);
    await eraseCache(purpose: 'preview');
    final after = await loadToolsCacheSnapshot();
    expect(after.totalBytes, 2 << 20);
    expect(await tile.exists(), isTrue);
    expect(await preview.exists(), isFalse);
  });
}
