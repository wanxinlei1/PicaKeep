import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/online_cover_pin_store.dart';

void main() {
  late Directory tmpDir;
  late OnlineCoverPinStore store;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('pin_store_test_');
    store = OnlineCoverPinStore.forTesting(
        '${tmpDir.path}${Platform.pathSeparator}pinned_covers.json');
    store.resetCache();
  });

  tearDown(() async {
    try {
      await tmpDir.delete(recursive: true);
    } catch (_) {}
  });

  test('新建 store 时 isPinned 返回 false', () {
    expect(store.isPinned('/some/path/cover.jpg'), isFalse);
  });

  test('pin 后 isPinned 返回 true', () async {
    await store.pin('/cache/online_images/abc123.jpg');
    expect(store.isPinned('/cache/online_images/abc123.jpg'), isTrue);
  });

  test('unpin 后 isPinned 返回 false', () async {
    await store.pin('/cache/online_images/abc123.jpg');
    await store.unpin('/cache/online_images/abc123.jpg');
    expect(store.isPinned('/cache/online_images/abc123.jpg'), isFalse);
  });

  test('clearAll 后 isPinned 返回 false', () async {
    await store.pinAll([
      '/cache/online_images/a.jpg',
      '/cache/online_images/b.jpg',
    ]);
    await store.clearAll();
    expect(store.isPinned('/cache/online_images/a.jpg'), isFalse);
    expect(store.isPinned('/cache/online_images/b.jpg'), isFalse);
  });

  test('pinnedPaths 返回已 pin 的路径集合', () async {
    await store.pinAll(['/cache/x.jpg', '/cache/y.jpg']);
    final paths = await store.pinnedPaths();
    expect(
        paths,
        containsAll([store.isPinned('/cache/x.jpg') ? '/cache/x.jpg' : null]
            .whereType<String>()));
    // 用 store 检查来绕过路径归一化差异
    expect(store.isPinned('/cache/x.jpg'), isTrue);
    expect(store.isPinned('/cache/y.jpg'), isTrue);
  });

  test('pinnedPathsSync 在加载前返回空集', () {
    final sync = store.pinnedPathsSync();
    expect(sync, isEmpty);
  });

  test('pinnedPathsSync 在加载后返回正确集合', () async {
    await store.pin('/cache/z.jpg');
    final sync = store.pinnedPathsSync();
    expect(sync, isNotEmpty);
  });

  test('持久化后重新加载可恢复 pin 状态', () async {
    await store.pinAll(['/cache/p1.jpg', '/cache/p2.jpg']);
    // 重置内存缓存，模拟重启
    store.resetCache();
    expect(store.isPinned('/cache/p1.jpg'), isFalse);
    // 从磁盘加载
    await store.pinnedPaths();
    expect(store.isPinned('/cache/p1.jpg'), isTrue);
    expect(store.isPinned('/cache/p2.jpg'), isTrue);
  });

  test('clearAll 删除落盘文件', () async {
    await store.pin('/cache/del.jpg');
    // 确认文件存在
    final file =
        File('${tmpDir.path}${Platform.pathSeparator}pinned_covers.json');
    expect(await file.exists(), isTrue);
    await store.clearAll();
    expect(await file.exists(), isFalse);
  });

  test('unpinAll 批量移除', () async {
    await store.pinAll(['/a.jpg', '/b.jpg', '/c.jpg']);
    await store.unpinAll(['/a.jpg', '/c.jpg']);
    expect(store.isPinned('/a.jpg'), isFalse);
    expect(store.isPinned('/b.jpg'), isTrue);
    expect(store.isPinned('/c.jpg'), isFalse);
  });

  test('旧索引仅剩part时仍可恢复保护，不重写兼容索引', () async {
    final body = '${tmpDir.path}${Platform.pathSeparator}legacy.png';
    final part =
        File('${tmpDir.path}${Platform.pathSeparator}pinned_covers.json.part');
    await part.writeAsString(jsonEncode([body]));
    await store.pinnedPaths();
    expect(store.isPinned(body), isTrue);
    expect(store.isProtected(body.replaceFirst('.png', '.json')), isTrue);
    expect(await part.exists(), isTrue);
  });

  test('旧索引局部格式错误保留已知路径并保护未知目录，普通写入不覆盖原索引', () async {
    final file =
        File('${tmpDir.path}${Platform.pathSeparator}pinned_covers.json');
    final body = '${tmpDir.path}${Platform.pathSeparator}known.png';
    final contents = jsonEncode([body, 42]);
    await file.writeAsString(contents);
    await store.pinnedPaths();
    expect(store.hasUnresolvedIndex, isTrue);
    expect(store.isPinned(body), isTrue);
    expect(
        store.isProtected('${tmpDir.path}${Platform.pathSeparator}unknown.png'),
        isTrue);
    await store.pin('${tmpDir.path}${Platform.pathSeparator}new.png');
    expect(await file.readAsString(), contents);
  });
}
