import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_pipeline/derived_image_store.dart';

void main() {
  late Directory root;
  var available = 1 << 30;
  ImageDiskQuota quota(int limit) => ImageDiskQuota(
      roots: () => [root.path],
      idleLimitBytes: () => limit,
      headroomBytes: 10,
      space: (_) async => ImageDiskSpace(available, 'fixture-volume'));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cover-quota-');
    available = 1 << 30;
  });
  tearDown(() async {
    CoverCacheGuard.quotaExemptPaths.clear();
    CoverCacheGuard.metadataPaths.clear();
    CoverCacheGuard.managedPaths.clear();
    CoverCacheGuard.deleteManaged = null;
    await root.delete(recursive: true);
  });

  test('一类占用不挤压二三类普通配额，既有一类不被LRU清理', () async {
    final local = await File(p.join(root.path, 'local.img'))
        .writeAsBytes(List.filled(40000, 1));
    final persistent = await File(p.join(root.path, 'persistent.img'))
        .writeAsBytes(List.filled(1000, 1));
    CoverCacheGuard.quotaExemptPaths.add(CoverCacheGuard.key(local.path));
    final manager = quota(20000);
    final ticket = await manager.admitPublication(p.join(root.path, 'new.img'),
        maximumBytes: 1000);
    expect(manager.idleBytes, 1000);
    expect(await local.exists(), isTrue);
    expect(await persistent.exists(), isTrue);
    await ticket.abort();
  });

  test('新一类可绕过普通cap入场，但仍校验真实磁盘余量', () async {
    final manager = quota(0);
    final path = p.join(root.path, 'local.img');
    final ticket = await manager.admitPublication(path,
        maximumBytes: 40000, quotaExempt: true);
    await File(path).writeAsBytes(List.filled(40000, 1));
    CoverCacheGuard.quotaExemptPaths.add(CoverCacheGuard.key(path));
    await ticket.commit([path]);
    expect(manager.idleBytes, 0);
    expect(await File(path).exists(), isTrue);
    await expectLater(
        manager.admitPublication(p.join(root.path, 'ordinary.img'),
            maximumBytes: 1),
        throwsA(isA<ImageDiskQuotaExceeded>()));
    available = 20;
    await expectLater(
        manager.admitPublication(p.join(root.path, 'other-local.img'),
            maximumBytes: 1000, quotaExempt: true),
        throwsA(isA<ImageDiskQuotaExceeded>()));
    expect(await File(path).length(), 40000);
  });

  test('受管网络metadata不单独触发实体删除，仍计入普通占用', () async {
    final metadata = await File(p.join(root.path, 'cover.json'))
        .writeAsBytes(List.filled(100, 1));
    final key = CoverCacheGuard.key(metadata.path);
    CoverCacheGuard.metadataPaths.add(key);
    CoverCacheGuard.managedPaths.add(key);
    var attempted = 0;
    CoverCacheGuard.deleteManaged = (_, __) async {
      attempted++;
      return false;
    };
    final manager = quota(0);
    final ticket = await manager
        .admitWorkspace(p.join(root.path, 'trigger.raw'), peakBytes: 1);
    await ticket.abort();
    expect(attempted, 0);
    expect(await metadata.exists(), isTrue);
    expect(manager.idleBytes, 100);
  });

  Future<File> online(String name, int bytes, int year) async {
    final file = File(p.join(root.path, 'online_images', name));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(bytes, 1), flush: true);
    await file.setLastModified(DateTime(year));
    return file;
  }

  Future<void> trim(ImageDiskQuota manager) async {
    final claim = await manager.admitWorkspace(p.join(root.path, 'trigger.raw'),
        peakBytes: 1);
    await claim.abort();
  }

  test('旧未登记网络metadata较老时也不能绕过正文lease被独立清理', () async {
    final body = await online('legacy.png', 100, 2002);
    final metadata = await online('legacy.json', 10, 2000);
    final release = DerivedImageStore.protectPath(body.path);
    addTearDown(release);
    final manager = quota(0);
    await trim(manager);
    expect(await body.exists(), isTrue);
    expect(await metadata.exists(), isTrue);
    expect(manager.idleBytes, 110);
  });

  test('旧网络正文回收时成对删除metadata，释放占用不挤掉其它缓存', () async {
    final body = await online('legacy.png', 100, 2001);
    final metadata = await online('legacy.json', 10, 2000);
    final newer = await File(p.join(root.path, 'newer.png'))
        .writeAsBytes(List.filled(30, 1));
    await newer.setLastModified(DateTime(2003));
    final manager = quota(30);
    await trim(manager);
    expect(await body.exists(), isFalse);
    expect(await metadata.exists(), isFalse);
    expect(await newer.exists(), isTrue);
    expect(manager.idleBytes, 30);
  });

  test('受管网络实体已成对删除后同步扣除metadata占用，不留下虚假账单', () async {
    final body = await online('managed.png', 100, 2001);
    final metadata = await online('managed.json', 10, 2000);
    CoverCacheGuard.managedPaths.add(CoverCacheGuard.key(body.path));
    CoverCacheGuard.managedPaths.add(CoverCacheGuard.key(metadata.path));
    CoverCacheGuard.metadataPaths.add(CoverCacheGuard.key(metadata.path));
    var deletions = 0;
    CoverCacheGuard.deleteManaged = (path, _) async {
      expect(path, CoverCacheGuard.key(body.path));
      deletions++;
      await body.delete();
      await metadata.delete();
      return true;
    };
    final manager = quota(0);
    await trim(manager);
    expect(deletions, 1);
    expect(manager.idleBytes, 0);
  });
}
