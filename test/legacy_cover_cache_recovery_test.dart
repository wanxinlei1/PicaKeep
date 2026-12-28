import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cache_file_inventory.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_thumbnail_cache.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_cover_cache.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedQuota = ImageDiskQuota.overrideForTesting;
  late Directory root;
  late CoverLifecycleStore store;
  late ImageDiskQuota quota;
  final identity = CoverIdentity.fromSource('jm', '481')!;

  File index() => File(
      p.join(App.dataPath, 'local_library_cache', kLocalCoverCacheIndexName));

  Future<File> write(String path, List<int> bytes) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    return file.writeAsBytes(bytes, flush: true);
  }

  Future<void> trim() async {
    final claim = await quota.admitWorkspace(p.join(App.cachePath, 'probe.raw'),
        peakBytes: 1);
    await claim.abort();
  }

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    root = await Directory.systemTemp.createTemp('legacy-cover-recovery-');
    App.dataPath = p.join(root.path, 'data');
    App.cachePath = p.join(root.path, 'cache');
  });

  setUp(() async {
    for (final path in [App.dataPath, App.cachePath]) {
      expect(p.isWithin(root.path, path), isTrue);
      final directory = Directory(path);
      if (await directory.exists()) await directory.delete(recursive: true);
    }
    await Directory(App.dataPath).create(recursive: true);
    await Directory(App.cachePath).create(recursive: true);
    LocalCoverCache.debugResetForTest();
    LocalCoverCache.installLegacyProtection();
    quota = ImageDiskQuota(
        roots: () => [App.cachePath, LocalCoverCache.rootDirectory().path],
        idleLimitBytes: () => 0,
        space: (_) async => const ImageDiskSpace(16 << 30, 'fixture'));
    ImageDiskQuota.overrideForTesting = quota;
    store = await CoverLifecycleStore.forCurrentRoot();
    await store.beginOwnerRecoveryInventory([]);
    await CoverCache.instance.initialize();
  });

  tearDown(() async {
    await quota.drain();
    await store.close();
    ImageDiskQuota.overrideForTesting = savedQuota;
    CoverCacheGuard.legacyLocalRoots.clear();
    CoverCacheGuard.legacyLocalIndexes.clear();
    CoverCacheGuard.managedPaths.clear();
    CoverCacheGuard.quotaExemptPaths.clear();
    CoverCacheGuard.metadataPaths.clear();
    LocalCoverCache.debugResetForTest();
  });

  tearDownAll(() => root.delete(recursive: true));

  test('未开卡旧缩略图在冷启动零配额下仍保留，不能猜测作品身份', () async {
    final legacy = await write(
        p.join(
            LocalCoverCache.rootDirectory().path, 'thumbs', 'unknown-old.png'),
        [1, 2, 3]);
    await trim();
    expect(await legacy.exists(), isTrue);
    expect(await CoverCacheGuard.delete(legacy.path, manual: true), isFalse);
    expect(quota.idleBytes, greaterThan(0));
    expect(await store.listEntities(), isEmpty);
  });

  test('旧全局LRU也不让兼容一类占用挤掉其它用途的限额内缓存', () async {
    final legacy = await write(
        p.join(LocalCoverCache.rootDirectory().path, 'thumbs',
            'before-first-card.png'),
        List.filled(100, 1));
    final reader = await write(
        p.join(App.cachePath, 'readerTile', 'tile.png'), List.filled(30, 1));
    final inventory = await scanCacheFiles(
        [App.cachePath, LocalCoverCache.rootDirectory().path]);
    await trimCacheInventory(inventory,
        limitBytes: 30, isCurrent: () => true, isProtected: (_) => false);
    expect(await legacy.exists(), isTrue);
    expect(await reader.exists(), isFalse);
    expect(inventory.totalBytes, 130);
  });

  test('来源恢复即可接管旧确定缩略图，来源换版后遵循账本降级回收', () async {
    final work = p.join(root.path, 'downloads', 'jm481');
    final source = await write(p.join(work, 'cover.jpg'), [1, 2, 3]);
    final thumb = await write(
        CoverThumbnailCache.thumbnailPathForCover(source.path), [9, 8]);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: 'download-root',
        references: [CoverReference(identity: identity, ownerId: 'jm481')]);
    await registerLocalCoverSource(identity, work, source.path);
    final entity = (await store.entitiesForWork(identity)).single;
    expect(entity.path, thumb.path);
    expect(entity.retention, CoverRetention.local);
    expect(await CoverCacheGuard.delete(thumb.path, manual: true), isFalse);
    await source.writeAsBytes([1, 2, 3, 4, 5], flush: true);
    await source
        .setLastModified(DateTime.now().add(const Duration(seconds: 2)));
    await registerLocalCoverSource(identity, work, source.path);
    expect((await store.inspectEntity(entity.key))!.retention,
        CoverRetention.persistent);
    expect(await CoverCacheGuard.delete(thumb.path), isTrue);
    expect(await source.readAsBytes(), [1, 2, 3, 4, 5]);
  });

  test('没有旧派生物时不创建空实体，重复来源登记及重开不重写定位索引', () async {
    final work = p.join(root.path, 'downloads', 'jm481');
    final source = await write(p.join(work, 'cover.jpg'), [1, 2, 3]);
    await registerLocalCoverSource(identity, work, source.path);
    final ledger =
        sqlite3.open(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'));
    final locations = sqlite3
        .open(p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db'));
    try {
      expect(ledger.select('SELECT entity_key FROM cover_entities'), isEmpty,
          reason: '只读探测旧缩略图不应发布 derivative-start 占位实体');
      locations.execute('''
        CREATE TABLE registration_writes(value INTEGER);
        CREATE TRIGGER count_display_insert AFTER INSERT ON local_displays
        BEGIN INSERT INTO registration_writes VALUES(1); END;
        CREATE TRIGGER count_display_update AFTER UPDATE ON local_displays
        BEGIN INSERT INTO registration_writes VALUES(1); END;
      ''');
      await registerLocalCoverSource(identity, work, source.path);
      await store.close();
      store = await CoverLifecycleStore.forCurrentRoot();
      await CoverCache.instance.initialize();
      await registerLocalCoverSource(identity, work, source.path);
      expect(locations.select('SELECT * FROM registration_writes'), isEmpty);
      expect(ledger.select('SELECT entity_key FROM cover_entities'), isEmpty);
      expect(
          (await store.inspect(identity))!.sources.single.locator, source.path);
    } finally {
      ledger.dispose();
      locations.dispose();
    }
  });

  test('旧完整路径索引只接管当前来源指纹匹配的副本', () async {
    final work = p.join(root.path, 'album');
    final source = await write(p.join(work, '001.jpg'), [1, 2, 3]);
    final cacheRoot = LocalCoverCache.rootDirectory().path;
    final legacyRoot =
        p.join(App.dataPath, 'local_library_cache', 'managed_download_covers');
    final good = await write(p.join(legacyRoot, 'known.png'), [7, 8]);
    final unknown = await write(p.join(cacheRoot, 'old-version.png'), [5, 6]);
    final fingerprint = await LocalCoverCache.fingerprintForAsync(source);
    await write(
        index().path,
        utf8.encode(jsonEncode({
          'version': 1,
          'entries': {
            LocalCoverCache.entryKeyFor(
                sourceId: 'illust::known',
                originalId: '481',
                sourceRelative: source.path): {
              'file': good.path,
              'fp': fingerprint,
              'at': 0
            },
            LocalCoverCache.entryKeyFor(
                sourceId: 'illust::other',
                originalId: '481',
                sourceRelative: source.path): {
              'file': p.basename(unknown.path),
              'fp': 'old-version',
              'at': 0
            }
          }
        })));
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: 'album-root',
        references: [CoverReference(identity: identity, ownerId: 'album')]);
    await registerLocalCoverSource(identity, work, source.path);
    final entities = await store.entitiesForWork(identity);
    expect(entities.map((item) => item.path), [good.path]);
    expect(entities.single.retention, CoverRetention.local);
    expect(CoverCacheGuard.isLegacyLocalProtected(unknown.path), isTrue);
    await removeLocalCoverSource(identity, work);
    expect(
        await CoverCache.instance.clear(category: CoverOwnerKind.localWork), 2);
    expect(await good.exists(), isFalse);
    expect(await unknown.exists(), isTrue);
    expect(await source.readAsBytes(), [1, 2, 3]);
  });

  test('坏索引不被空索引或新负缓存覆盖，旧正式文件仍受兼容保护', () async {
    const broken = '{"version":1,"entries":';
    await write(index().path, utf8.encode(broken));
    final old = await write(
        p.join(
            LocalCoverCache.rootDirectory().path, 'thumbs', 'unresolved.png'),
        [1]);
    await LocalCoverCache.markMissing('new-observation');
    await LocalCoverCache.adoptLegacyCovers();
    await trim();
    expect(await index().readAsString(), broken);
    expect(await old.exists(), isTrue);
  });

  test('未知索引版本原样保留，不以新版本空表重置', () async {
    final payload = jsonEncode({
      'version': 99,
      'entries': {'future': 'value'}
    });
    await write(index().path, utf8.encode(payload));
    await LocalCoverCache.markMissing('new-observation');
    expect(await index().readAsString(), payload);
  });

  test('没有新索引时首次加载也接管旧目录，重复启动幂等且原件不移动', () async {
    final legacy = await write(
        p.join(App.dataPath, 'local_library_cache', 'managed_download_covers',
            'old-first.jpg'),
        [1, 2]);
    expect(await LocalCoverCache.lookup('legacy::old-first.jpg'), legacy.path);
    LocalCoverCache.debugResetForTest();
    expect(await LocalCoverCache.lookup('legacy::old-first.jpg'), legacy.path);
    expect(await legacy.exists(), isTrue);
  });

  test('索引发布中断只留下有效part时可恢复，重复读取不丢旧记录', () async {
    final file = await write(
        p.join(LocalCoverCache.rootDirectory().path, 'retained.jpg'), [3, 4]);
    await write(
        '${index().path}.part',
        utf8.encode(jsonEncode({
          'version': 1,
          'entries': {
            'before-interruption': {
              'file': p.basename(file.path),
              'fp': 'v1',
              'at': 0
            }
          }
        })));
    expect(await LocalCoverCache.lookup('before-interruption'), file.path);
    expect(await index().exists(), isTrue);
    LocalCoverCache.debugResetForTest();
    expect(await LocalCoverCache.lookup('before-interruption'), file.path);
    expect(await file.readAsBytes(), [3, 4]);
  });
}
