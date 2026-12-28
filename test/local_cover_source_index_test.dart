import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_cover_cache.dart';

import 'support/image_disk_quota_fixture.dart';

/// 暂停一次真实副本的可用性检查，保留其余文件和索引读写。
final class _CopyGate extends IOOverrides {
  _CopyGate(this.path, {this.pauseIndexRead = false});
  final String path;
  final bool pauseIndexRead;
  final entered = Completer<void>();
  final released = Completer<void>();

  void release() {
    if (!released.isCompleted) released.complete();
  }

  @override
  File createFile(String requestedPath) {
    final file = super.createFile(requestedPath);
    return p.equals(p.normalize(requestedPath), p.normalize(path))
        ? _ObservedCopy(file, this)
        : file;
  }
}

class _ObservedCopy implements File {
  _ObservedCopy(this.file, this.gate);
  final File file;
  final _CopyGate gate;

  @override
  String get path => file.path;

  @override
  Uri get uri => file.uri;

  @override
  File get absolute => file.absolute;

  @override
  Directory get parent => file.parent;

  @override
  Future<bool> exists() async {
    if (!gate.pauseIndexRead && !gate.entered.isCompleted) {
      gate.entered.complete();
      await gate.released.future;
    }
    return file.exists();
  }

  @override
  bool existsSync() => file.existsSync();

  @override
  Future<int> length() => file.length();

  @override
  Future<FileStat> stat() => file.stat();

  @override
  FileStat statSync() => file.statSync();

  @override
  Future<Uint8List> readAsBytes() => file.readAsBytes();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    if (gate.pauseIndexRead && !gate.entered.isCompleted) {
      gate.entered.complete();
      await gate.released.future;
    }
    return file.readAsString(encoding: encoding);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('未预期的副本文件调用：${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedOverrides = IOOverrides.current;
  late Directory workspace;
  late Directory sourceRoot;
  late ImageDiskQuota quota;

  File indexFile() => File(
      p.join(App.dataPath, 'local_library_cache', kLocalCoverCacheIndexName));

  Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

  Future<File> write(String path, String text) async {
    // 子目录用例带 /，Windows 下先统一路径写法，保证夹具的来源指纹与
    // copiesForVerifiedSource 规范化后检查的是同一份路径文本。
    final file = File(p.normalize(p.absolute(path)));
    await file.parent.create(recursive: true);
    return file.writeAsBytes(bytes(text), flush: true);
  }

  Future<File> source(String name, [String text = '真实来源']) =>
      write(p.join(sourceRoot.path, name), text);

  Future<File> copy(String name, [String text = '真实副本']) =>
      write(p.join(LocalCoverCache.rootDirectory().path, name), text);

  String key(File original, String owner) => LocalCoverCache.entryKeyFor(
      sourceId: 'source::$owner',
      originalId: 'work-$owner',
      sourceRelative: original.path);

  Map<String, Object?> record(File file, String fingerprint,
          {bool absolute = false}) =>
      {
        'file': absolute
            ? file.path
            : p.relative(file.path, from: LocalCoverCache.rootDirectory().path),
        'fp': fingerprint,
        'at': 1710000000000,
      };

  Future<void> writeIndex(Map<String, Object?> entries) async {
    final file = indexFile();
    await file.parent.create(recursive: true);
    await file.writeAsString(
        jsonEncode({
          'version': kLocalCoverCacheIndexVersion,
          'entries': entries,
          'missing': <String, Object?>{},
        }),
        flush: true);
  }

  Future<Map<String, dynamic>> diskEntries() async {
    final data = jsonDecode(await indexFile().readAsString()) as Map;
    return Map<String, dynamic>.from(data['entries'] as Map);
  }

  Future<String> store(File original, String owner, String text) async {
    final path = await LocalCoverCache.storeBytes(
        entryKey: key(original, owner),
        bytes: bytes(text),
        fingerprint: await LocalCoverCache.fingerprintForAsync(original),
        extension: '.png');
    expect(path, isNotNull);
    return path!;
  }

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('local_cover_source_');
    App.dataPath = p.join(workspace.path, 'data');
    App.cachePath = p.join(workspace.path, 'cache');
    await Directory(App.dataPath).create(recursive: true);
    await Directory(App.cachePath).create(recursive: true);
  });

  setUp(() async {
    final cache = Directory(p.join(App.dataPath, 'local_library_cache'));
    expect(p.isWithin(workspace.path, cache.path), isTrue);
    if (await cache.exists()) await cache.delete(recursive: true);
    LocalCoverCache.debugResetForTest();
    sourceRoot = await workspace.createTemp('sources_');
    quota = installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
  });

  tearDown(() async {
    IOOverrides.global = savedOverrides;
    await quota.drain();
    LocalCoverCache.debugResetForTest();
  });

  tearDownAll(() async {
    ImageDiskQuota.overrideForTesting = savedQuota;
    IOOverrides.global = savedOverrides;
    await workspace.delete(recursive: true);
  });

  test('大量无关索引冷加载后只返回当前来源的多个有效副本', () async {
    final original = await source('target/cover.png');
    final other = await source('other/cover.png', '另一来源');
    final fingerprint = await LocalCoverCache.fingerprintForAsync(original);
    final otherFingerprint = await LocalCoverCache.fingerprintForAsync(other);
    final first = await copy('first.png');
    final second = await write(
        p.join(App.dataPath, 'local_library_cache', 'managed_download_covers',
            'second.png'),
        '旧目录中的真实副本');
    final unrelated = await copy('unrelated.png');
    final stale = await copy('stale.png');
    final part = await copy('incomplete.png.part');
    final empty = await copy('empty.png', '');
    final missing =
        File(p.join(LocalCoverCache.rootDirectory().path, 'lost.png'));
    final outside = await source('outside-copy.png');
    await writeIndex({
      for (var i = 0; i < 1024; i++)
        key(other, 'unrelated-$i'): record(unrelated, otherFingerprint),
      key(original, 'first'): record(first, fingerprint),
      key(original, 'second'): record(second, fingerprint, absolute: true),
      key(original, 'stale'): record(stale, '旧来源指纹'),
      key(original, 'part'): record(part, fingerprint),
      key(original, 'empty'): record(empty, fingerprint),
      key(original, 'missing'): record(missing, fingerprint),
      key(original, 'outside'): record(outside, fingerprint, absolute: true),
    });

    expect(await LocalCoverCache.copiesForVerifiedSource(original.path),
        unorderedEquals([first.path, second.path]));
    expect(await original.readAsBytes(), bytes('真实来源'));
    expect(await first.exists(), isTrue);
    expect(await second.exists(), isTrue);
  });

  test('storeBytes新增关联及同键换版后来源索引不返回旧副本', () async {
    final original = await source('cover.png', '第一版');
    final first = await store(original, 'first', '首份副本');
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), [first]);
    final second = await store(original, 'second', '第二份副本');
    expect(await LocalCoverCache.copiesForVerifiedSource(original.path),
        unorderedEquals([first, second]));
    final oldFingerprint = await LocalCoverCache.fingerprintForAsync(original);

    await original.writeAsBytes(bytes('长度不同的第二版来源'), flush: true);
    final replacement = await store(original, 'first', '新版本副本');
    expect(replacement, isNot(first));
    expect(await LocalCoverCache.copiesForVerifiedSource(original.path),
        [replacement]);
    expect(
        await LocalCoverCache.lookup(key(original, 'first'),
            fingerprint: oldFingerprint),
        isNull);
    expect(await File(replacement).readAsBytes(), bytes('新版本副本'));
  });

  test('lookup移除缺失条目后即使同路径文件恢复也不能复活来源关联', () async {
    final original = await source('cover.png');
    final stored = await store(original, 'missing', '将被外部删除');
    await File(stored).delete();
    expect(await LocalCoverCache.lookup(key(original, 'missing')), isNull);
    expect(
        (await diskEntries()).containsKey(key(original, 'missing')), isFalse);
    await File(stored).writeAsBytes(bytes('同路径重建的文件'), flush: true);

    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), isEmpty);
    LocalCoverCache.debugResetForTest();
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), isEmpty);
    expect(await File(stored).readAsBytes(), bytes('同路径重建的文件'));
  });

  test('revalidateSources保留真实副本文件但清掉来源关联，重开也不重建旧关系', () async {
    final original = await source('cover.png');
    final stored = await store(original, 'before-rescan', '保留的文件');
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), [stored]);

    await LocalCoverCache.revalidateSources();
    expect(await File(stored).exists(), isTrue);
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), isEmpty);
    LocalCoverCache.debugResetForTest();
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), isEmpty);
    expect(await File(stored).readAsBytes(), bytes('保留的文件'));
  });

  test('debugReset按磁盘新增和删除项重建索引，不混入旧内存关系', () async {
    final original = await source('cover.png');
    final other = await source('other.png');
    final fingerprint = await LocalCoverCache.fingerprintForAsync(original);
    final otherFingerprint = await LocalCoverCache.fingerprintForAsync(other);
    final first = await copy('first.png');
    final second = await copy('second.png');
    final otherCopy = await copy('other.png');
    await writeIndex({key(original, 'first'): record(first, fingerprint)});
    expect(await LocalCoverCache.copiesForVerifiedSource(original.path),
        [first.path]);

    await writeIndex({
      key(original, 'second'): record(second, fingerprint),
      key(other, 'other'): record(otherCopy, otherFingerprint),
    });
    expect(await LocalCoverCache.copiesForVerifiedSource(original.path),
        [first.path],
        reason: '外部写盘不会直接修改已加载的内存快照');
    LocalCoverCache.debugResetForTest();
    expect(await LocalCoverCache.copiesForVerifiedSource(original.path),
        [second.path]);
    expect(await LocalCoverCache.copiesForVerifiedSource(other.path),
        [otherCopy.path]);
    expect(await first.exists(), isTrue);
  });

  test('legacy接管及哈希占位键只保留文件，不从文件名或指纹猜测来源', () async {
    final original = await source('cover.png');
    final fingerprint = await LocalCoverCache.fingerprintForAsync(original);
    final hashed = await copy('4f90a19.png');
    final legacy = await write(
        p.join(App.dataPath, 'local_library_cache', 'managed_download_covers',
            'unassigned.png'),
        '旧版无来源文件');
    await writeIndex({
      '4f90a19': record(hashed, fingerprint),
      'legacy::4f90a19.png': record(hashed, fingerprint),
      'source::work::relative/cover.png': record(hashed, fingerprint),
    });
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), isEmpty);
    expect(await LocalCoverCache.lookup('legacy::unassigned.png'), legacy.path);

    final added = await write(
        p.join(App.dataPath, 'local_library_cache', 'archive_covers',
            'added-after-load.png'),
        '加载后出现的旧文件');
    await LocalCoverCache.adoptLegacyCovers();
    expect(await LocalCoverCache.lookup('legacy::added-after-load.png'),
        added.path);
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), isEmpty);
    expect(await hashed.exists(), isTrue);
    expect(await legacy.exists(), isTrue);
    expect(await added.exists(), isTrue);
  });

  test('来源键后缀仅Windows不区分大小写，仍使用真实来源指纹', () async {
    final original = await source('mixed-case/cover.png');
    final fingerprint = await LocalCoverCache.fingerprintForAsync(original);
    final stored = await copy('mixed-case.png');
    final upper = original.path.replaceAll('\\', '/').toUpperCase();
    await writeIndex({'source::work::$upper': record(stored, fingerprint)});

    expect(await LocalCoverCache.copiesForVerifiedSource(original.path),
        Platform.isWindows ? [stored.path] : isEmpty);
    if (Platform.isWindows) {
      expect(await LocalCoverCache.copiesForVerifiedSource(upper), isEmpty,
          reason: 'key不区分大小写不等于改变包含来源路径的指纹文本比较规则');
    }
  });

  test('并发冷加载都等待同一份完整磁盘索引，不读取初始化中的空表', () async {
    final original = await source('cover.png');
    final fingerprint = await LocalCoverCache.fingerprintForAsync(original);
    final stored = await copy('cold-load.png');
    await writeIndex({key(original, 'cold-load'): record(stored, fingerprint)});
    final gate = _CopyGate(indexFile().path, pauseIndexRead: true);
    IOOverrides.global = gate;
    final first = LocalCoverCache.copiesForVerifiedSource(original.path);
    Future<List<String>>? second;
    try {
      await gate.entered.future.timeout(const Duration(seconds: 10));
      var secondCompleted = false;
      second =
          LocalCoverCache.copiesForVerifiedSource(original.path).then((value) {
        secondCompleted = true;
        return value;
      });
      await Future<void>(() {});
      expect(secondCompleted, isFalse, reason: '索引读盘尚未放行时第二个读取也必须等待');
      gate.release();
      expect(await first, [stored.path]);
      expect(await second, [stored.path]);
    } finally {
      gate.release();
      try {
        await first;
        await second;
      } finally {
        IOOverrides.global = savedOverrides;
      }
    }
  });

  test('合法来源路径包含双冒号时保留完整绝对后缀的旧匹配语义', () async {
    final original = await source('album::edition/cover.png');
    final stored = await store(original, 'with-delimiter', '带分隔符路径的副本');
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), [stored]);
    LocalCoverCache.debugResetForTest();
    expect(
        await LocalCoverCache.copiesForVerifiedSource(original.path), [stored]);
  }, skip: Platform.isWindows ? 'Windows真实路径不允许冒号目录名' : false);

  test('旧副本检查等待期间同键换版，晚到查询不返回已替换的索引对象', () async {
    final original = await source('cover.png', '第一版');
    final first = await store(original, 'concurrent', '旧副本');
    final gate = _CopyGate(first);
    IOOverrides.global = gate;
    final pending = LocalCoverCache.copiesForVerifiedSource(original.path);
    try {
      await gate.entered.future.timeout(const Duration(seconds: 10));
      await original.writeAsBytes(bytes('第二版来源长度不同'), flush: true);
      final replacement = await store(original, 'concurrent', '新副本');
      expect(await File(first).exists(), isTrue,
          reason: '旧副本仍受兼容保护，不能靠文件已删除掩盖旧索引对象被返回');
      gate.release();
      expect(await pending, isEmpty, reason: '旧查询沿用开始时的来源指纹，不能发布已替换的旧条目');
      expect(await LocalCoverCache.copiesForVerifiedSource(original.path),
          [replacement]);
      expect(await File(replacement).readAsBytes(), bytes('新副本'));
    } finally {
      gate.release();
      try {
        await pending;
      } finally {
        IOOverrides.global = savedOverrides;
      }
    }
  });
}
