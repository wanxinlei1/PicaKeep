/// `.nomedia` 护栏单测（89 §15 T4）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:picakeep/foundation/download_directory_migration.dart'
    show kNoMediaFileName;
import 'package:picakeep/foundation/no_media_guard.dart';

void main() {
  late Directory temp;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('pk_nomedia_');
  });
  tearDown(() async {
    try {
      await temp.delete(recursive: true);
    } catch (_) {}
  });

  test('没有 .nomedia 就写一个空文件', () async {
    final root = Directory(p.join(temp.path, 'downloads'));
    await root.create();
    final marker = File(p.join(root.path, kNoMediaFileName));
    expect(await marker.exists(), isFalse);

    expect(await ensureNoMediaInRoot(root.path), isTrue);
    expect(await marker.exists(), isTrue);
    expect(await marker.readAsString(), isEmpty);
  });

  test('已有 .nomedia 不动（内容/时间戳保持）', () async {
    final root = Directory(p.join(temp.path, 'downloads'));
    await root.create();
    final marker = File(p.join(root.path, kNoMediaFileName));
    await marker.writeAsString('keep me');
    final before = await marker.lastModified();

    expect(await ensureNoMediaInRoot(root.path), isTrue);
    expect(await marker.readAsString(), 'keep me');
    expect(await marker.lastModified(), before);
  });

  test('幂等：连续两次调用结果一致', () async {
    final root = Directory(p.join(temp.path, 'downloads'));
    await root.create();
    expect(await ensureNoMediaInRoot(root.path), isTrue);
    expect(await ensureNoMediaInRoot(root.path), isTrue);
    expect(
      await File(p.join(root.path, kNoMediaFileName)).exists(),
      isTrue,
    );
  });

  test('目录不存在 → false，且不创建目录', () async {
    final missing = p.join(temp.path, 'nope');
    expect(await ensureNoMediaInRoot(missing), isFalse);
    expect(await Directory(missing).exists(), isFalse);
  });

  test('空路径 → false', () async {
    expect(await ensureNoMediaInRoot(''), isFalse);
    expect(await ensureNoMediaInRoot('   '), isFalse);
  });
}
