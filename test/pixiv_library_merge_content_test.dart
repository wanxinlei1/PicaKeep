// Pixiv 下载根合并：内容 manifest / ZIP 安全解析 / worker 复制校验的纯测试。
//
// 全部夹具都在系统临时目录中创建，tearDown 清理；不接触真实 App.dataPath、
// 数据库或用户数据。ZIP 安全用例同时断言“不落地解压任何条目文件”。

import 'dart:convert';
import 'dart:io';
import 'dart:io' as io show ZLibEncoder;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_worker.dart';

late Directory _tempDir;

String _path(String relative) => p.join(_tempDir.path, relative);

List<int> _text(String value) => utf8.encode(value);

Future<File> _writeFile(String relative, List<int> bytes) async {
  final file = File(_path(relative));
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

Future<String> _directoryEntity(
  String relative,
  Map<String, List<int>> files, {
  List<String> directories = const <String>[],
}) async {
  final root = Directory(_path(relative));
  await root.create(recursive: true);
  for (final entry in files.entries) {
    await _writeFile('$relative/${entry.key}', entry.value);
  }
  for (final directory in directories) {
    await Directory(_path('$relative/$directory')).create(recursive: true);
  }
  return root.path;
}

Future<PixivMergeContentException> _expectContentFailure(
  String path,
  String expectedReason,
) async {
  try {
    await buildEntityManifest(path);
  } on PixivMergeContentException catch (error) {
    expect(error.reason, expectedReason, reason: error.toString());
    expect(error.message, isNotEmpty);
    return error;
  }
  fail('buildEntityManifest($path) 应失败并给出 $expectedReason');
}

// ---------------------------------------------------------------------------
// 用 archive 生成“正常 zip”（测试跨压缩参数/时间戳/顺序）
// ---------------------------------------------------------------------------

Uint8List _archiveZip(
  Map<String, List<int>> files, {
  List<String> directories = const <String>[],
  int level = 6,
  DateTime? modified,
  bool reverse = false,
  Set<String> stored = const <String>{},
}) {
  final entries = <ArchiveFile>[];
  for (final entry in files.entries) {
    final file = ArchiveFile.bytes(entry.key, entry.value);
    if (stored.contains(entry.key)) file.compression = CompressionType.none;
    entries.add(file);
  }
  for (final directory in directories) {
    entries.add(ArchiveFile.directory(directory));
  }
  final ordered = reverse ? entries.reversed.toList() : entries;
  final archive = Archive();
  for (final entry in ordered) {
    archive.addFile(entry);
  }
  return Uint8List.fromList(
    ZipEncoder().encode(archive, level: level, modified: modified),
  );
}

// ---------------------------------------------------------------------------
// 合并专用的“原始 ZIP”构造器：可精确制造坏 CRC、危险条目名、加密标记、
// 声明大小（zip64 extra）等安全用例，不依赖第三方库对异常输入的容忍度。
// ---------------------------------------------------------------------------

class _RawZipEntry {
  _RawZipEntry({
    required this.nameBytes,
    this.data = const <int>[],
    this.method = 8,
    this.flags = 0,
    this.externalAttributes = 0,
    this.extra = const <int>[],
    this.declaredUncompressedSize,
    this.declaredCompressedSize,
    this.crc32Override,
  });

  final List<int> nameBytes;
  final List<int> data;
  final int method;
  final int flags;
  final int externalAttributes;
  final List<int> extra;
  final int? declaredUncompressedSize;
  final int? declaredCompressedSize;
  final int? crc32Override;

  factory _RawZipEntry.named(
    String name, [
    List<int> data = const <int>[],
  ]) {
    return _RawZipEntry(nameBytes: utf8.encode(name), data: data);
  }
}

List<int> _le16(int value) => <int>[value & 0xff, (value >> 8) & 0xff];

List<int> _le32(int value) => <int>[
      value & 0xff,
      (value >> 8) & 0xff,
      (value >> 16) & 0xff,
      (value >> 24) & 0xff,
    ];

List<int> _le64(int value) {
  final low = value & 0xFFFFFFFF;
  final high = value ~/ 0x100000000;
  return <int>[..._le32(low), ..._le32(high)];
}

final List<int> _crcTable = List<int>.generate(256, (value) {
  var crc = value;
  for (var bit = 0; bit < 8; bit++) {
    crc = (crc & 1) == 0 ? crc >> 1 : (crc >> 1) ^ 0xedb88320;
  }
  return crc & 0xffffffff;
});

int _crc32(List<int> data) {
  var crc = 0xffffffff;
  for (final byte in data) {
    crc = _crcTable[(crc ^ byte) & 0xff] ^ (crc >> 8);
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}

Uint8List _buildRawZip(List<_RawZipEntry> entries) {
  final out = BytesBuilder(copy: false);
  final central = BytesBuilder(copy: false);
  var offset = 0;
  for (final entry in entries) {
    final compressed = entry.method == 8
        ? Uint8List.fromList(io.ZLibEncoder(raw: true).convert(entry.data))
        : entry.data;
    final crc = entry.crc32Override ?? _crc32(entry.data);
    final declaredUncompressed =
        entry.declaredUncompressedSize ?? entry.data.length;
    final declaredCompressed =
        entry.declaredCompressedSize ?? compressed.length;
    var extra = <int>[...entry.extra];
    var uncompressedField = declaredUncompressed;
    if (declaredUncompressed > 0xFFFFFFFF) {
      // zip64 extra：仅未压缩大小溢出 4 字节时首字段就是它（顺序按规范）。
      extra = <int>[
        ...extra,
        0x01,
        0x00,
        0x08,
        0x00,
        ..._le64(declaredUncompressed),
      ];
      uncompressedField = 0xFFFFFFFF;
    }
    final local = <int>[
      ..._le32(0x04034b50),
      ..._le16(20),
      ..._le16(entry.flags),
      ..._le16(entry.method),
      ..._le16(0),
      ..._le16(0),
      ..._le32(crc),
      ..._le32(declaredCompressed),
      ..._le32(uncompressedField),
      ..._le16(entry.nameBytes.length),
      ..._le16(extra.length),
    ];
    out.add(local);
    out.add(entry.nameBytes);
    out.add(extra);
    out.add(compressed);

    central.add(<int>[
      ..._le32(0x02014b50),
      ..._le16(20),
      ..._le16(20),
      ..._le16(entry.flags),
      ..._le16(entry.method),
      ..._le16(0),
      ..._le16(0),
      ..._le32(crc),
      ..._le32(declaredCompressed),
      ..._le32(uncompressedField),
      ..._le16(entry.nameBytes.length),
      ..._le16(extra.length),
      ..._le16(0),
      ..._le16(0),
      ..._le16(0),
      ..._le32(entry.externalAttributes),
      ..._le32(offset),
    ]);
    central.add(entry.nameBytes);
    central.add(extra);

    offset += local.length +
        entry.nameBytes.length +
        extra.length +
        compressed.length;
  }
  final cd = central.takeBytes();
  final cdOffset = offset;
  out.add(cd);
  out.add(<int>[
    ..._le32(0x06054b50),
    ..._le16(0),
    ..._le16(0),
    ..._le16(entries.length),
    ..._le16(entries.length),
    ..._le32(cd.length),
    ..._le32(cdOffset),
    ..._le16(0),
  ]);
  return out.takeBytes();
}

Future<String> _writeRawZip(String relative, List<_RawZipEntry> entries) async {
  await _writeFile(relative, _buildRawZip(entries));
  return _path(relative);
}

/// 仅含 zip64 EOCD 的“抬头”：声明 entryCount 个条目但没有中央目录记录。
/// 用于验证条目数上限比较（恰好 max 不报 zipTooManyEntries，max+1 报）。
Uint8List _zip64CountOnlyArchive(int entryCount) {
  final zip64 = <int>[
    ..._le32(0x06064b50),
    ..._le64(44),
    ..._le16(45),
    ..._le16(45),
    ..._le32(0),
    ..._le32(0),
    ..._le64(entryCount),
    ..._le64(entryCount),
    ..._le64(0),
    ..._le64(0),
  ];
  final locator = <int>[
    ..._le32(0x07064b50),
    ..._le32(0),
    ..._le64(0),
    ..._le32(1),
  ];
  final eocd = <int>[
    ..._le32(0x06054b50),
    ..._le16(0),
    ..._le16(0),
    ..._le16(0xFFFF),
    ..._le16(0xFFFF),
    ..._le32(0xFFFFFFFF),
    ..._le32(0xFFFFFFFF),
    ..._le16(0),
  ];
  return Uint8List.fromList(<int>[...zip64, ...locator, ...eocd]);
}

void main() {
  setUp(() async {
    _tempDir = await Directory.systemTemp.createTemp('pik_merge_content_');
  });

  tearDown(() async {
    try {
      if (await _tempDir.exists()) await _tempDir.delete(recursive: true);
    } on FileSystemException {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      try {
        if (await _tempDir.exists()) await _tempDir.delete(recursive: true);
      } catch (_) {
        // 临时目录清理失败不掩盖测试主体结果。
      }
    }
  });

  group('目录 manifest', () {
    test('同相对路径/大小/sha256 相同；mtime 不同仍相等；路径为规范相对路径', () async {
      final files = <String, List<int>>{
        '1.jpg': <int>[1, 2, 3, 4],
        '2.jpg': const <int>[],
        'pages/3.png': _text('第三页'),
        '.hidden': _text('hidden'),
      };
      final a = await _directoryEntity(
        'dir/a',
        files,
        directories: const <String>['emptyDir'],
      );
      final b = await _directoryEntity(
        'dir/b',
        files,
        directories: const <String>['emptyDir'],
      );

      final ma = await buildEntityManifest(a);
      final mb = await buildEntityManifest(b);

      expect(ma.form, PixivForm.directory);
      expect(manifestsEqual(ma, mb), isTrue);
      expect(sameEntryList(ma, mb), isTrue);
      expect(ma.canonicalDigest, mb.canonicalDigest);

      final paths = ma.entries.map((entry) => entry.path).toList();
      expect(paths, orderedEquals([...paths]..sort()));
      expect(ma.entries.firstWhere((e) => e.path == '1.jpg').size, 4);
      expect(
        ma.entries.firstWhere((e) => e.path == '1.jpg').sha256,
        sha256.convert(<int>[1, 2, 3, 4]).toString(),
      );
      expect(
        ma.entries.firstWhere((e) => e.path == '2.jpg').sha256,
        sha256.convert(const <int>[]).toString(),
        reason: '0 字节文件应使用空内容 sha256 并可校验',
      );
      expect(ma.files.map((entry) => entry.path), contains('.hidden'));
      expect(ma.entries.any((entry) => entry.path == '.hidden'), isTrue,
          reason: '隐藏文件必须参与目录 manifest');
      expect(ma.directories, containsAll(<String>['emptyDir', 'pages']));
      expect(ma.fileCount, 4);
      expect(ma.contentBytes,
          4 + 0 + _text('第三页').length + _text('hidden').length);

      // 所有路径均为 '/' 分隔的相对路径，不含 .. / 绝对路径。
      for (final entry in ma.entries) {
        expect(entry.path.startsWith('/'), isFalse);
        expect(entry.path.contains('\\'), isFalse);
        expect(entry.path.split('/'), isNot(contains('..')));
        expect(entry.path.split('/'), isNot(contains('.')));
      }

      // mtime 不参与内容等价：把 b 的全部文件/目录 mtime 改掉仍相等。
      for (final entity in Directory(b).listSync(recursive: true)) {
        if (entity is File) {
          await entity.setLastModified(DateTime.utc(2001, 1, 2, 3, 4, 5));
        }
      }
      final mbAfterMtime = await buildEntityManifest(b);
      expect(manifestsEqual(ma, mbAfterMtime), isTrue);
      expect(ma.canonicalDigest, mbAfterMtime.canonicalDigest);
    });

    test('同大小不同字节不等；额外文件/少文件/额外空目录不再相等', () async {
      final a = await _directoryEntity(
        'diff/a',
        <String, List<int>>{
          '1.jpg': <int>[1, 2, 3],
          'sub/2.jpg': <int>[4, 5]
        },
        directories: const <String>['emptyDir'],
      );
      final b = await _directoryEntity(
        'diff/b',
        <String, List<int>>{
          '1.jpg': <int>[1, 2, 3],
          'sub/2.jpg': <int>[4, 5]
        },
        directories: const <String>['emptyDir'],
      );
      final ma = await buildEntityManifest(a);
      final mb = await buildEntityManifest(b);
      expect(manifestsEqual(ma, mb), isTrue);

      // 同大小、不同字节（不是按 size 判重）。
      await _writeFile('diff/b/1.jpg', <int>[1, 2, 9]);
      final mbChanged = await buildEntityManifest(b);
      expect(mbChanged.entries.firstWhere((e) => e.path == '1.jpg').size, 3);
      expect(manifestsEqual(ma, mbChanged), isFalse);
      expect(sameEntryList(ma, mbChanged), isFalse);
      expect(ma.canonicalDigest, isNot(mbChanged.canonicalDigest));

      await _writeFile('diff/b/1.jpg', <int>[1, 2, 3]);
      await _writeFile('diff/b/extra.jpg', <int>[9]);
      final mbExtraFile = await buildEntityManifest(b);
      expect(manifestsEqual(ma, mbExtraFile), isFalse);
      await File(_path('diff/b/extra.jpg')).delete();

      await File(_path('diff/b/sub/2.jpg')).delete();
      final mbMissingFile = await buildEntityManifest(b);
      expect(manifestsEqual(ma, mbMissingFile), isFalse);
      await _writeFile('diff/b/sub/2.jpg', <int>[4, 5]);

      await Directory(_path('diff/b/anotherEmpty')).create();
      final mbExtraEmptyDir = await buildEntityManifest(b);
      expect(
        mbExtraEmptyDir.directories,
        containsAll(<String>['emptyDir', 'anotherEmpty']),
      );
      expect(manifestsEqual(ma, mbExtraEmptyDir), isFalse,
          reason: '额外空目录属于目录集合，必须使 manifest 不等');
      await Directory(_path('diff/b/anotherEmpty')).delete();

      expect(manifestsEqual(ma, await buildEntityManifest(b)), isTrue);
    });

    test('JSON 往返：digest 可重算、篡改 digest 被拒绝；摘要对象字段一致', () async {
      final root = await _directoryEntity(
        'json/dir',
        <String, List<int>>{'a.txt': _text('alpha'), 'b/c.txt': _text('gamma')},
        directories: const <String>['empty'],
      );
      final manifest = await buildEntityManifest(root);
      final encoded = jsonEncode(manifest.toJson());
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;
      final restored = PixivEntityManifest.fromJson(
        Map<String, Object?>.from(decoded),
      );
      expect(restored.form, manifest.form);
      expect(restored.canonicalDigest, manifest.canonicalDigest);
      expect(restored.entries.length, manifest.entries.length);
      expect(sameEntryList(restored, manifest), isTrue);
      expect(jsonEncode(restored.toJson()), encoded);

      final tampered = Map<String, Object?>.from(decoded)
        ..['canonicalDigest'] = '0' * 64;
      expect(
        () => PixivEntityManifest.fromJson(tampered),
        throwsFormatException,
        reason: '存档 digest 与重算结果不符必须拒绝',
      );

      final summary = PixivManifestSummary.fromManifest(manifest);
      expect(summary.form, PixivForm.directory);
      expect(summary.canonicalDigest, manifest.canonicalDigest);
      expect(summary.fileCount, manifest.fileCount);
      expect(summary.directoryCount, manifest.directoryCount);
      expect(summary.contentBytes, manifest.contentBytes);
      expect(summary.wholeFileBytes, manifest.contentBytes);
      expect(summary.wholeFileSha256, isNull);
      expect(summary.copyBytes, manifest.contentBytes);
      expect(
        PixivManifestSummary.fromJson(summary.toJson()).toJson(),
        summary.toJson(),
      );
    });

    test('空目录（含仅有空子目录）判 conflict(emptyDirectory)；空文件目录合法', () async {
      await Directory(_path('empty/root')).create(recursive: true);
      await _expectContentFailure(_path('empty/root'), 'emptyDirectory');

      await Directory(_path('empty/onlyDirs/a/b')).create(recursive: true);
      await _expectContentFailure(_path('empty/onlyDirs'), 'emptyDirectory');

      final root = await _directoryEntity(
          'empty/withEmptyFile', <String, List<int>>{'0.jpg': const <int>[]});
      final manifest = await buildEntityManifest(root);
      expect(manifest.fileCount, 1);
      expect(manifest.entries.single.sha256,
          sha256.convert(const <int>[]).toString());
    });

    test('路径规范：拒绝 ../、绝对路径、反斜杠、空段、点段、控制字符与超限', () {
      expect(isValidPixivManifestEntryPath('a/b.jpg'), isTrue);
      expect(isValidPixivManifestEntryPath('1.jpg'), isTrue);
      expect(isValidPixivManifestEntryPath('..'), isFalse);
      expect(isValidPixivManifestEntryPath('../x.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('a/../b.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('/abs.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('a\\b.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('a//b.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('./a.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('a/./b.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('a\u0000b.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('a\u0001b.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath('C:/x.jpg'), isFalse);
      expect(isValidPixivManifestEntryPath(''), isFalse);
      expect(isValidPixivManifestEntryPath('a/'), isFalse);
    });

    test('目录含链接（根/内部文件/子目录）拒绝且不跟随', () async {
      final realDir = await _directoryEntity(
        'links/realDir',
        <String, List<int>>{'page.jpg': _text('real')},
      );

      // 根链接。
      try {
        await Link(_path('links/rootLink')).create(realDir);
      } on FileSystemException catch (error) {
        markTestSkipped('环境不能创建符号链接：$error');
        return;
      }
      await _expectContentFailure(_path('links/rootLink'), 'containsLink');

      // 内部文件链接。
      final fileLinkDir = await _directoryEntity(
        'links/fileLinkDir',
        <String, List<int>>{'page.jpg': _text('real')},
      );
      try {
        await Link(_path('links/fileLinkDir/link.jpg'))
            .create(_path('links/fileLinkDir/page.jpg'));
      } on FileSystemException catch (error) {
        markTestSkipped('环境不能创建文件符号链接：$error');
        return;
      }
      await _expectContentFailure(fileLinkDir, 'containsLink');

      // 子目录链接。
      final dirLinkDir = await _directoryEntity(
        'links/dirLinkDir',
        <String, List<int>>{'page.jpg': _text('real')},
      );
      try {
        await Link(_path('links/dirLinkDir/subLink')).create(realDir);
      } on FileSystemException catch (error) {
        markTestSkipped('环境不能创建目录符号链接：$error');
        return;
      }
      await _expectContentFailure(dirLinkDir, 'containsLink');
    });
  });

  group('形态与单图', () {
    test('单图 manifest 正向 sha256；mtime 不参与；不支持扩展判 conflict', () async {
      final bytes = _text('single-image-bytes');
      final file = await _writeFile('single/one.jpg', bytes);
      final manifest = await buildEntityManifest(file.path);
      expect(manifest.form, PixivForm.singleImage);
      expect(manifest.entries.length, 1);
      final entry = manifest.entries.single;
      expect(entry.isDirectory, isFalse);
      expect(entry.path, 'one.jpg');
      expect(entry.size, bytes.length);
      expect(entry.sha256, sha256.convert(bytes).toString());
      expect(manifest.wholeFileSha256, sha256.convert(bytes).toString());
      expect(manifest.wholeFileBytes, bytes.length);
      expect(manifest.copyBytes, bytes.length);
      expect(manifest.contentBytes, bytes.length);

      await file.setLastModified(DateTime.utc(2010, 5, 6));
      final afterMtime = await buildEntityManifest(file.path);
      expect(manifestsEqual(manifest, afterMtime), isTrue);

      final unsupported = await _writeFile('single/note.txt', bytes);
      expect(await detectPixivForm(unsupported.path), PixivForm.unknown);
      await _expectContentFailure(unsupported.path, 'formUnsupported');
      await _expectContentFailure(_path('single/missing.jpg'), 'entityMissing');

      expect(
        await detectPixivForm(_path('single/one.jpg')),
        PixivForm.singleImage,
      );
    });

    test('形态矩阵：目录 vs zip / zip vs 单图 / 单图 vs 目录 均不相等', () async {
      final content = _text('same-content-123');
      final dirPath = await _directoryEntity(
        'matrix/dir',
        <String, List<int>>{'1.jpg': content},
      );
      final zipPath = await _writeFile(
        'matrix/book.zip',
        _archiveZip(<String, List<int>>{'1.jpg': content}),
      );
      final singlePath = await _writeFile('matrix/one.jpg', content);

      final dirManifest = await buildEntityManifest(dirPath);
      final zipManifest = await buildEntityManifest(zipPath.path);
      final singleManifest = await buildEntityManifest(singlePath.path);

      expect(dirManifest.form, PixivForm.directory);
      expect(zipManifest.form, PixivForm.zip);
      expect(singleManifest.form, PixivForm.singleImage);

      expect(manifestsEqual(dirManifest, zipManifest), isFalse);
      expect(manifestsEqual(zipManifest, singleManifest), isFalse);
      expect(manifestsEqual(singleManifest, dirManifest), isFalse);
      expect(sameEntryList(dirManifest, zipManifest), isFalse);
      expect(sameEntryList(zipManifest, singleManifest), isFalse);
    });

    test('单图内容等价只按大小+sha256（文件名是外壳，不参与内容等价）', () async {
      final bytes = _text('renamed-image');
      final a = await _writeFile('single-rename/a.jpg', bytes);
      final b = await _writeFile('single-rename/b.jpg', bytes);
      final ma = await buildEntityManifest(a.path);
      final mb = await buildEntityManifest(b.path);
      expect(manifestsEqual(ma, mb), isTrue);
      expect(sameEntryList(ma, mb), isTrue);

      final changed =
          await _writeFile('single-rename/c.jpg', _text('renamed-imagf'));
      expect(
        manifestsEqual(ma, await buildEntityManifest(changed.path)),
        isFalse,
      );
    });
  });

  group('ZIP manifest（展开逐条哈希）', () {
    test('同内容不同压缩参数/时间戳/顺序判相等；整 zip 字节不同', () async {
      final files = <String, List<int>>{
        '1.jpg': _text('first-page'),
        'sub/2.png': List<int>.generate(2000, (i) => (i * 37) & 0xff),
        '.hidden': _text('hidden-page'),
        'empty.txt': const <int>[],
      };
      final dirs = <String>['sub', 'emptyDir'];
      final zipA = await _writeFile(
        'zip-equiv/a.zip',
        _archiveZip(
          files,
          directories: dirs,
          level: 1,
          modified: DateTime.utc(2020, 1, 1),
          stored: const <String>{'1.jpg'},
        ),
      );
      final zipB = await _writeFile(
        'zip-equiv/b.zip',
        _archiveZip(
          files,
          directories: dirs,
          level: 9,
          modified: DateTime.utc(2024, 6, 7),
          reverse: true,
          stored: const <String>{'sub/2.png'},
        ),
      );
      final bytesA = await zipA.readAsBytes();
      final bytesB = await zipB.readAsBytes();
      expect(bytesA.length, isNot(bytesB.length),
          reason: '测试必须让整 zip 字节确实不同，否则测不到“整字节不等但内部等价”');

      final ma = await buildEntityManifest(zipA.path);
      final mb = await buildEntityManifest(zipB.path);
      expect(ma.form, PixivForm.zip);
      expect(manifestsEqual(ma, mb), isTrue);
      expect(sameEntryList(ma, mb), isTrue);
      expect(ma.canonicalDigest, mb.canonicalDigest);
      expect(ma.wholeFileSha256, isNot(mb.wholeFileSha256));
      expect(ma.wholeFileBytes, bytesA.length);
      expect(mb.wholeFileBytes, bytesB.length);

      final byPath = <String, PixivManifestEntry>{
        for (final entry in ma.entries) entry.path: entry,
      };
      expect(byPath.keys,
          containsAll(<String>['1.jpg', 'sub/2.png', '.hidden', 'empty.txt']));
      expect(
          byPath['1.jpg']!.sha256, sha256.convert(files['1.jpg']!).toString());
      expect(byPath['empty.txt']!.size, 0);
      expect(byPath['empty.txt']!.sha256,
          sha256.convert(const <int>[]).toString());
      expect(ma.directories, containsAll(<String>['sub', 'emptyDir']));

      final summary = PixivManifestSummary.fromManifest(ma);
      expect(summary.copyBytes, ma.wholeFileBytes);
      expect(summary.wholeFileSha256, ma.wholeFileSha256);
      expect(
        PixivManifestSummary.fromJson(summary.toJson()).toJson(),
        summary.toJson(),
      );

      // manifest JSON 往返后同一 digest。
      final roundTrip = PixivEntityManifest.fromJson(
        Map<String, Object?>.from(
          jsonDecode(jsonEncode(ma.toJson())) as Map<String, dynamic>,
        ),
      );
      expect(roundTrip.canonicalDigest, ma.canonicalDigest);
      expect(sameEntryList(roundTrip, ma), isTrue);
    });

    test('条目内容变化/条目缺失/目录集合变化判不等', () async {
      final baseFiles = <String, List<int>>{
        '1.jpg': _text('page-one'),
        '2.jpg': _text('page-two'),
      };
      final base = await _writeFile(
        'zip-diff/base.zip',
        _archiveZip(baseFiles, directories: const <String>['sub']),
      );
      final baseManifest = await buildEntityManifest(base.path);

      final changed = await _writeFile(
        'zip-diff/changed.zip',
        _archiveZip(
          <String, List<int>>{
            '1.jpg': _text('page-one'),
            '2.jpg': _text('page-two-changed'),
          },
          directories: const <String>['sub'],
        ),
      );
      expect(
        manifestsEqual(baseManifest, await buildEntityManifest(changed.path)),
        isFalse,
      );

      final missing = await _writeFile(
        'zip-diff/missing.zip',
        _archiveZip(
          <String, List<int>>{'1.jpg': _text('page-one')},
          directories: const <String>['sub'],
        ),
      );
      expect(
        manifestsEqual(baseManifest, await buildEntityManifest(missing.path)),
        isFalse,
      );

      final extraDir = await _writeFile(
        'zip-diff/extra-dir.zip',
        _archiveZip(baseFiles, directories: const <String>['sub', 'extra']),
      );
      final extraDirManifest = await buildEntityManifest(extraDir.path);
      expect(extraDirManifest.directories, contains('extra'));
      expect(manifestsEqual(baseManifest, extraDirManifest), isFalse);
    });

    test('隐藏条目与 __MACOSX 不剔除；空文件 0 字节参与哈希', () async {
      final files = <String, List<int>>{
        '.hidden': _text('hidden'),
        'dir/.dot.jpg': _text('dot'),
        '__MACOSX/._1.jpg': _text('resource-fork'),
        'empty.bin': const <int>[],
      };
      final zip = await _writeFile(
        'zip-hidden/book.zip',
        _archiveZip(files),
      );
      final manifest = await buildEntityManifest(zip.path);
      final paths = manifest.entries.map((entry) => entry.path).toSet();
      expect(paths, containsAll(files.keys));
      expect(manifest.fileCount, 4);
      expect(
        manifest.entries
            .firstWhere((entry) => entry.path == 'empty.bin')
            .sha256,
        sha256.convert(const <int>[]).toString(),
      );
      expect(manifest.entries.any((entry) => entry.path == '__MACOSX/._1.jpg'),
          isTrue);
    });

    test('空 zip 与只有目录条目的 zip 判 conflict(zipEmpty)', () async {
      await _expectContentFailure(
        await _writeRawZip('zip-empty/empty.zip', const <_RawZipEntry>[]),
        'zipEmpty',
      );
      await _expectContentFailure(
        await _writeRawZip('zip-empty/only_dir.zip', <_RawZipEntry>[
          _RawZipEntry(
            nameBytes: utf8.encode('onlydir/'),
            method: 0,
            externalAttributes: (0x4000 << 16) | 0x10,
          ),
        ]),
        'zipEmpty',
      );
    });
  });

  group('ZIP 安全', () {
    test('传统加密 bit0 / AES extra 0x9901 判 conflict(zipEncrypted)，不尝试解密',
        () async {
      final classic =
          await _writeRawZip('zip-safe/encrypted.zip', <_RawZipEntry>[
        _RawZipEntry(
          nameBytes: utf8.encode('page.jpg'),
          data: _text('secret'),
          flags: 0x0001,
        ),
      ]);
      await _expectContentFailure(classic, 'zipEncrypted');

      final aesExtra = <int>[
        0x01, 0x99, // header id 0x9901 little endian
        0x07, 0x00, // data size 7
        0x01, 0x00, // AES version
        0x41, 0x45, // vendor 'AE'
        0x03, // strength
        0x08, 0x00, // real compression method = deflate
      ];
      final aes = await _writeRawZip('zip-safe/aes.zip', <_RawZipEntry>[
        _RawZipEntry(
          nameBytes: utf8.encode('page.jpg'),
          data: _text('secret'),
          extra: aesExtra,
        ),
      ]);
      await _expectContentFailure(aes, 'zipEncrypted');
    });

    test('损坏 CRC / 截断 zip 判 conflict(zipCorrupt)', () async {
      final badCrc = await _writeRawZip('zip-safe/bad_crc.zip', <_RawZipEntry>[
        _RawZipEntry(
          nameBytes: utf8.encode('page.jpg'),
          data: _text('hello-crc'),
          crc32Override: 0x12345678,
        ),
      ]);
      await _expectContentFailure(badCrc, 'zipCorrupt');

      final valid = _buildRawZip(<_RawZipEntry>[
        _RawZipEntry.named('page.jpg', _text('hello-truncate')),
      ]);
      final truncated = await _writeFile(
        'zip-safe/truncated.zip',
        valid.sublist(0, valid.length - 10),
      );
      await _expectContentFailure(truncated.path, 'zipCorrupt');

      final badDeflate =
          await _writeRawZip('zip-safe/bad_deflate.zip', <_RawZipEntry>[
        _RawZipEntry(
          nameBytes: utf8.encode('page.jpg'),
          data: const <int>[],
          declaredCompressedSize: 4,
        ),
      ]);
      await _expectContentFailure(badDeflate, 'zipCorrupt');
    });

    test('重复条目路径与仅大小写不同的条目判 conflict(zipDuplicateEntry)', () async {
      await _expectContentFailure(
        await _writeRawZip('zip-safe/dup.zip', <_RawZipEntry>[
          _RawZipEntry.named('page.jpg', _text('a')),
          _RawZipEntry.named('page.jpg', _text('b')),
        ]),
        'zipDuplicateEntry',
      );
      await _expectContentFailure(
        await _writeRawZip('zip-safe/case_dup.zip', <_RawZipEntry>[
          _RawZipEntry.named('Page.jpg', _text('a')),
          _RawZipEntry.named('page.jpg', _text('b')),
        ]),
        'zipDuplicateEntry',
      );
    });

    test('zip-slip 路径：../、绝对路径、反斜杠、盘符、NUL/控制字符、空段/点段', () async {
      final names = <String>[
        '../outside.jpg',
        '/absolute.jpg',
        'dir\\backslash.jpg',
        'C:/drive.jpg',
        'dir\u0000nul.jpg',
        'dir\u0001ctrl.jpg',
        './dot.jpg',
        'a//empty.jpg',
        'a/../b.jpg',
      ];
      await Directory(_path('zip-safe')).create(recursive: true);
      final before = <String, String>{};
      var index = 0;
      final zipPaths = <String>[];
      for (final name in names) {
        final relative = 'zip-safe/unsafe_${index++}.zip';
        final zipPath = await _writeRawZip(relative, <_RawZipEntry>[
          _RawZipEntry(
            nameBytes: utf8.encode(name),
            data: _text('payload-$index'),
          ),
          _RawZipEntry.named('safe-inner.jpg', _text('inner')),
        ]);
        zipPaths.add(zipPath);
        before[zipPath] =
            sha256.convert(await File(zipPath).readAsBytes()).toString();
        await _expectContentFailure(zipPath, 'zipUnsafeEntry');
      }

      // 不产生任何解压文件，zip 本身也未被改写。
      final files = await Directory(_path('zip-safe'))
          .list(recursive: true)
          .where((entity) => entity is File)
          .map((entity) => entity.path)
          .toList();
      for (final file in files) {
        expect(p.basename(file).endsWith('.zip'), isTrue,
            reason: '不应落地解压出非 zip 文件：$file');
      }
      for (final zipPath in zipPaths) {
        expect(
          sha256.convert(await File(zipPath).readAsBytes()).toString(),
          before[zipPath],
          reason: '只读校验不得改动 zip 文件',
        );
      }
    });

    test('符号链接与特殊 Unix 条目判 conflict(zipUnsupportedEntry)', () async {
      final symlink = await _writeRawZip('zip-safe/symlink.zip', <_RawZipEntry>[
        _RawZipEntry(
          nameBytes: utf8.encode('link.bin'),
          data: _text('target'),
          externalAttributes: (0xA000 << 16) | 0x1FF,
        ),
      ]);
      await _expectContentFailure(symlink, 'zipUnsupportedEntry');

      final fifo = await _writeRawZip('zip-safe/fifo.zip', <_RawZipEntry>[
        _RawZipEntry(
          nameBytes: utf8.encode('pipe.bin'),
          data: const <int>[],
          externalAttributes: (0x1000 << 16) | 0x1FF,
        ),
      ]);
      await _expectContentFailure(fifo, 'zipUnsupportedEntry');
    });

    test('不受支持压缩方法 / 多卷标记判 conflict(zipUnsupportedEntry)', () async {
      final unsupportedMethod = await _writeRawZip(
        'zip-safe/method.zip',
        <_RawZipEntry>[
          _RawZipEntry(
            nameBytes: utf8.encode('page.jpg'),
            data: _text('data'),
            method: 12,
          ),
        ],
      );
      await _expectContentFailure(unsupportedMethod, 'zipUnsupportedEntry');

      final valid = _buildRawZip(<_RawZipEntry>[
        _RawZipEntry.named('page.jpg', _text('data')),
      ]);
      final patched = Uint8List.fromList(valid);
      // EOCD 固定 22 字节，disk number 在偏移 +4。
      patched[patched.length - 22 + 4] = 1;
      final multiDisk = await _writeFile('zip-safe/multidisk.zip', patched);
      await _expectContentFailure(multiDisk.path, 'zipUnsupportedEntry');
    });

    test('限额常量边界：条目数恰好 max 不报 zipTooManyEntries，max+1 报', () async {
      expect(kMergeZipMaxEntries, 100000);
      final atMax = await _writeFile(
        'zip-safe/entries_at_max.zip',
        _zip64CountOnlyArchive(kMergeZipMaxEntries),
      );
      await _expectContentFailure(atMax.path, 'zipCorrupt');

      final overMax = await _writeFile(
        'zip-safe/entries_over_max.zip',
        _zip64CountOnlyArchive(kMergeZipMaxEntries + 1),
      );
      await _expectContentFailure(overMax.path, 'zipTooManyEntries');
    });

    test('限额常量边界：单条解压大小恰好 8 GiB 不报 zipTooLarge，+1 报', () async {
      expect(kMergeZipMaxEntryBytes, 8 * 1024 * 1024 * 1024);
      final atMax =
          await _writeRawZip('zip-safe/entry_at_max.zip', <_RawZipEntry>[
        _RawZipEntry(
          nameBytes: utf8.encode('big.bin'),
          data: const <int>[],
          declaredUncompressedSize: kMergeZipMaxEntryBytes,
        ),
      ]);
      await _expectContentFailure(atMax, 'zipCorrupt');

      final overMax =
          await _writeRawZip('zip-safe/entry_over_max.zip', <_RawZipEntry>[
        _RawZipEntry(
          nameBytes: utf8.encode('big.bin'),
          data: const <int>[],
          declaredUncompressedSize: kMergeZipMaxEntryBytes + 1,
        ),
      ]);
      await _expectContentFailure(overMax, 'zipTooLarge');
    });

    test('限额常量边界：解压总量恰好 32 GiB 不报 zipTooLarge，+1 报', () async {
      expect(kMergeZipMaxTotalBytes, 32 * 1024 * 1024 * 1024);
      final atMax =
          await _writeRawZip('zip-safe/total_at_max.zip', <_RawZipEntry>[
        for (final name in <String>['a.bin', 'b.bin', 'c.bin', 'd.bin'])
          _RawZipEntry(
            nameBytes: utf8.encode(name),
            data: const <int>[],
            declaredUncompressedSize: kMergeZipMaxEntryBytes,
          ),
      ]);
      await _expectContentFailure(atMax, 'zipCorrupt');

      final overMax =
          await _writeRawZip('zip-safe/total_over_max.zip', <_RawZipEntry>[
        for (final name in <String>['a.bin', 'b.bin', 'c.bin', 'd.bin'])
          _RawZipEntry(
            nameBytes: utf8.encode(name),
            data: const <int>[],
            declaredUncompressedSize: kMergeZipMaxEntryBytes,
          ),
        _RawZipEntry.named('one-more.bin', <int>[1]),
      ]);
      await _expectContentFailure(overMax, 'zipTooLarge');
    });
  });

  group('worker copy / verify', () {
    test('目录复制成功：字节/空目录/隐藏文件保持，进度单调，独立校验通过', () async {
      final source = await _directoryEntity(
        'worker/dir_source',
        <String, List<int>>{
          '1.jpg': _text('one'),
          'sub/2.jpg': _text('two-two'),
          '.hidden': _text('hidden'),
          'zero.bin': const <int>[],
        },
        directories: const <String>['emptySub'],
      );
      final sourceManifest = await buildEntityManifest(source);
      final target = _path('worker/staging/item');

      final events = <MergeEntityProgress>[];
      final result = await copyMergeEntity(
        sourcePath: source,
        targetPath: target,
        sourceManifest: sourceManifest,
        onProgress: events.add,
      );

      expect(result.form, PixivForm.directory);
      expect(result.copiedBytes, sourceManifest.copyBytes);
      expect(manifestsEqual(result.sourceManifest, sourceManifest), isTrue);
      expect(manifestsEqual(result.targetManifest, sourceManifest), isTrue);
      expect(sameEntryList(result.targetManifest, sourceManifest), isTrue);

      // 内容真实到位、空目录/隐藏项都在。
      expect(await File(p.join(target, '1.jpg')).readAsString(), 'one');
      expect(
          await File(p.join(target, 'sub', '2.jpg')).readAsString(), 'two-two');
      expect(await File(p.join(target, '.hidden')).readAsString(), 'hidden');
      expect(await File(p.join(target, 'zero.bin')).length(), 0);
      expect(await Directory(p.join(target, 'emptySub')).exists(), isTrue);
      // 源仍在原处、没被删/改。
      expect(manifestsEqual(await buildEntityManifest(source), sourceManifest),
          isTrue);

      expect(events, isNotEmpty);
      expect(events.first.processedBytes, 0);
      expect(events.last.processedBytes, sourceManifest.copyBytes);
      expect(
          events.every((event) => event.totalBytes == sourceManifest.copyBytes),
          isTrue);
      for (var i = 1; i < events.length; i++) {
        expect(
            events[i].processedBytes >= events[i - 1].processedBytes, isTrue);
      }
      expect(
        events.any((event) => event.relativePath == '1.jpg'),
        isTrue,
      );
      expect(events.any((event) => event.relativePath == '.hidden'), isTrue);

      final verify = await verifyMergeEntity(
        targetPath: target,
        expected: sourceManifest,
      );
      expect(verify.verified, isTrue, reason: verify.message);
      expect(verify.actualManifest!.canonicalDigest,
          sourceManifest.canonicalDigest);

      // 目标已存在：copy 必须拒绝（不覆盖），且源内容不变。
      Object? refusal;
      try {
        await copyMergeEntity(
          sourcePath: source,
          targetPath: target,
          sourceManifest: sourceManifest,
        );
      } catch (error) {
        refusal = error;
      }
      expect(refusal, isA<PixivMergeWorkerException>());
      expect((refusal! as PixivMergeWorkerException).reason, 'targetExists');
      expect(await File(p.join(target, '1.jpg')).readAsString(), 'one');
    });

    test('zip 原文件字节复制 + 内部条目重新解析校验成功；单图复制成功', () async {
      final zip = await _writeFile(
        'worker/book.zip',
        _archiveZip(
          <String, List<int>>{
            '1.jpg': _text('zip-one'),
            '2.jpg': _text('zip-two')
          },
          directories: const <String>['sub'],
        ),
      );
      final zipManifest = await buildEntityManifest(zip.path);
      final zipTarget = _path('worker/staging_zip/book.zip');
      final zipResult = await copyMergeEntity(
        sourcePath: zip.path,
        targetPath: zipTarget,
        sourceManifest: zipManifest,
      );
      expect(zipResult.form, PixivForm.zip);
      expect(zipResult.targetManifest.form, PixivForm.zip);
      expect(manifestsEqual(zipResult.targetManifest, zipManifest), isTrue);
      expect(
        sha256.convert(await File(zipTarget).readAsBytes()).toString(),
        zipManifest.wholeFileSha256,
      );
      expect(
        await File(zipTarget).readAsBytes(),
        await zip.readAsBytes(),
        reason: 'zip 必须原字节复制，不重新打包',
      );
      final zipVerify = await verifyMergeEntity(
        targetPath: zipTarget,
        expected: zipManifest,
      );
      expect(zipVerify.verified, isTrue);
      expect(zipVerify.actualManifest!.wholeFileSha256,
          zipManifest.wholeFileSha256);

      final single = await _writeFile('worker/one.jpg', _text('single-bytes'));
      final singleManifest = await buildEntityManifest(single.path);
      final singleTarget = _path('worker/staging_single/one.jpg');
      final singleResult = await copyMergeEntity(
        sourcePath: single.path,
        targetPath: singleTarget,
        sourceManifest: singleManifest,
      );
      expect(singleResult.form, PixivForm.singleImage);
      expect(singleResult.targetManifest.wholeFileSha256,
          singleManifest.wholeFileSha256);
      expect(singleResult.copiedBytes, singleManifest.copyBytes);
      expect(await File(singleTarget).readAsString(), 'single-bytes');
      expect(
        (await verifyMergeEntity(
                targetPath: singleTarget, expected: singleManifest))
            .verified,
        isTrue,
      );
    });

    test('verify 失败：zip 整文件字节不同但内部内容等价 → 失败；内容变化/缺失也失败', () async {
      final zipA = await _writeFile(
        'worker/verify_a.zip',
        _archiveZip(<String, List<int>>{'1.jpg': _text('a')}, level: 1),
      );
      final zipB = await _writeFile(
        'worker/verify_b.zip',
        _archiveZip(
          <String, List<int>>{'1.jpg': _text('a')},
          level: 9,
          modified: DateTime.utc(2030, 1, 2),
          stored: const <String>{'1.jpg'},
        ),
      );
      final expected = await buildEntityManifest(zipA.path);
      final other = await buildEntityManifest(zipB.path);
      expect(manifestsEqual(expected, other), isTrue);
      expect(expected.wholeFileSha256, isNot(other.wholeFileSha256));

      final wholeMismatch = await verifyMergeEntity(
        targetPath: zipB.path,
        expected: expected,
      );
      expect(wholeMismatch.verified, isFalse);
      expect(wholeMismatch.reason, 'stagingVerifyFailed');
      expect(wholeMismatch.message, contains('整文件'));

      final zipC = await _writeFile(
        'worker/verify_c.zip',
        _archiveZip(<String, List<int>>{'1.jpg': _text('changed')}, level: 1),
      );
      final contentMismatch = await verifyMergeEntity(
        targetPath: zipC.path,
        expected: expected,
      );
      expect(contentMismatch.verified, isFalse);
      expect(contentMismatch.reason, 'stagingVerifyFailed');

      final missing = await verifyMergeEntity(
        targetPath: _path('worker/nope.zip'),
        expected: expected,
      );
      expect(missing.verified, isFalse);
      expect(missing.reason, 'entityMissing');

      final zipCBytes = await zipC.readAsBytes();
      final corruptPath = await _writeFile(
        'worker/verify_corrupt.zip',
        Uint8List.fromList(zipCBytes.sublist(0, zipCBytes.length - 1)),
      );
      final corrupt = await verifyMergeEntity(
        targetPath: corruptPath.path,
        expected: expected,
      );
      expect(corrupt.verified, isFalse);
      expect(corrupt.reason, 'zipCorrupt');
    });

    test('verify 失败：目录内容/额外空目录与期望不一致', () async {
      final source = await _directoryEntity(
        'worker/verify_dir',
        <String, List<int>>{'1.jpg': _text('aaa'), '2.jpg': _text('bbb')},
      );
      final expected = await buildEntityManifest(source);
      final target = _path('worker/verify_dir_target');
      final result = await copyMergeEntity(
        sourcePath: source,
        targetPath: target,
        sourceManifest: expected,
      );
      expect(result.form, PixivForm.directory);

      // 同大小改一个字节。
      await File(p.join(target, '1.jpg')).writeAsBytes(_text('aab'));
      final changed =
          await verifyMergeEntity(targetPath: target, expected: expected);
      expect(changed.verified, isFalse);
      expect(changed.reason, 'stagingVerifyFailed');

      await File(p.join(target, '1.jpg')).writeAsBytes(_text('aaa'));
      await Directory(p.join(target, 'extraEmpty')).create();
      final extraDir =
          await verifyMergeEntity(targetPath: target, expected: expected);
      expect(extraDir.verified, isFalse);
      expect(extraDir.reason, 'stagingVerifyFailed');
    });

    test(
        'copy 失败：源相对计划已变化 → sourceChanged；目标已存在 → targetExists；目标在源内 → pathInvalid',
        () async {
      final source = await _directoryEntity(
        'worker/fail_source',
        <String, List<int>>{'1.jpg': _text('aaa')},
      );
      final planned = await buildEntityManifest(source);
      await _writeFile('worker/fail_source/1.jpg', _text('aab'));

      Object? changedError;
      try {
        await copyMergeEntity(
          sourcePath: source,
          targetPath: _path('worker/fail_staging'),
          sourceManifest: planned,
        );
      } catch (error) {
        changedError = error;
      }
      expect(changedError, isA<PixivMergeWorkerException>());
      expect(
          (changedError! as PixivMergeWorkerException).reason, 'sourceChanged');
      expect(
          await FileSystemEntity.type(_path('worker/fail_staging'),
              followLinks: false),
          FileSystemEntityType.notFound);

      final current = await buildEntityManifest(source);
      await _writeFile('worker/existing_target', _text('occupied'));
      Object? existsError;
      try {
        await copyMergeEntity(
          sourcePath: source,
          targetPath: _path('worker/existing_target'),
          sourceManifest: current,
        );
      } catch (error) {
        existsError = error;
      }
      expect(existsError, isA<PixivMergeWorkerException>());
      expect(
          (existsError! as PixivMergeWorkerException).reason, 'targetExists');
      expect(await File(_path('worker/existing_target')).readAsString(),
          'occupied');

      Object? insideError;
      try {
        await copyMergeEntity(
          sourcePath: source,
          targetPath: p.join(source, 'child_staging'),
        );
      } catch (error) {
        insideError = error;
      }
      expect(insideError, isA<PixivMergeWorkerException>());
      expect((insideError! as PixivMergeWorkerException).reason, 'pathInvalid');
      expect(
          await Directory(p.join(source, 'child_staging')).exists(), isFalse);
    });

    test('copy 不跟随链接：含链接的源实体在扫描阶段以 containsLink 拒绝', () async {
      final source = await _directoryEntity(
        'worker/link_source',
        <String, List<int>>{'1.jpg': _text('one')},
      );
      try {
        await Link(p.join(source, 'link.jpg')).create(p.join(source, '1.jpg'));
      } on FileSystemException catch (error) {
        markTestSkipped('环境不能创建符号链接：$error');
        return;
      }
      Object? error;
      try {
        await copyMergeEntity(
          sourcePath: source,
          targetPath: _path('worker/link_staging'),
        );
      } catch (caught) {
        error = caught;
      }
      expect(error, isA<PixivMergeContentException>());
      expect((error! as PixivMergeContentException).reason, 'containsLink');
      expect(await Directory(_path('worker/link_staging')).exists(), isFalse);
    });
  });

  group('模型与报告 JSON', () {
    test('MergeReport/MergePlan 全字段 JSON 往返，publishIncomplete 字段保留', () async {
      final single = await _writeFile('model/one.jpg', _text('image-bytes'));
      final manifest = await buildEntityManifest(single.path);
      final item = MergeItemPlan(
        itemKey: 'root|pixiv123',
        workId: 'pixiv123',
        rowId: 'pixiv123',
        title: '标题',
        subtitle: '副标题',
        sourceFolderId: 'root',
        sourceFolderName: 'root',
        sourceName: 'one.jpg',
        sourcePath: single.path,
        sourceRow: const MergeSourceRowSnapshot(
          id: 'pixiv123',
          title: '标题',
          subtitle: '副标题',
          time: 123456,
          directory: 'one.jpg',
          size: 11,
          json: '{"sourceKey":"pixiv"}',
        ),
        manifest: PixivManifestSummary.fromManifest(manifest),
        manifestFile: 'manifests/m1/item.json',
        state: MergeItemState.failed,
        reason: MergeReasonCode.publishIncomplete.wire,
        reasonMessage: '已独占创建目标文件后写入或读回失败',
        targetFolderId: 'root',
        targetFolderName: 'root',
        targetName: 'one.jpg',
        targetPath: 'C:/target/one.jpg',
        targetRowId: 'pixiv123',
        oldTarget: 'local_download::pixiv_folder::lib::root::pixiv123',
        newTarget: 'local_download::pixiv_folder::tlib::root::pixiv123',
        historyStatus: MergeHistoryMapStatus.skipped,
        historyReason: 'failed',
        stage: MergeItemStage.failed,
        failedReason: MergeReasonCode.publishIncomplete.wire,
        retryable: false,
        error: 'disk full',
        targetCoverStatus: MergeCoverStatus.pending,
        coverFailure: 'not attempted',
        targetRowDigest: 'digest',
        finalPath: 'C:/target/one.jpg',
        stagingPath: 'C:/target/.pixiv_merge_staging_m1/item/one.jpg',
        handlingSteps: kPixivLibraryMergePublishIncompleteHandlingSteps,
        elapsedMs: 42,
        updatedAt: 1700000000000,
      ).copyWith(stage: MergeItemStage.failed, error: '').copyWith(error: null);

      expect(item.isPublishIncomplete, isTrue);
      expect(item.form, PixivForm.singleImage);
      expect(item.bytes, manifest.copyBytes);
      expect(item.manifestDigest, manifest.canonicalDigest);
      expect(item.retained, isTrue);
      expect(item.copyWith(failedReason: null).failedReason, isNull);
      expect(item.copyWith(manifest: null).form, PixivForm.unknown);
      expect(item.copyWith(manifest: null).bytes, 0);
      expect(
          item.copyWith(manifest: item.manifest).form, PixivForm.singleImage);

      final retained = MergeRetainedItem(
        retainedKey: 'source:failed:root|pixiv123',
        side: MergeSide.source,
        kind: MergeRetainedKind.failed,
        reason: MergeReasonCode.publishIncomplete.wire,
        itemKey: 'root|pixiv123',
        rowId: 'pixiv123',
        workId: 'pixiv123',
        title: '标题',
        folderId: 'root',
        folder: 'root',
        sourcePath: single.path,
        targetPath: 'C:/target/one.jpg',
        sourceExists: true,
        targetExists: true,
        sourceAccessible: true,
        targetAccessible: true,
        isDirectory: false,
        bytes: 11,
        exportable: true,
      );
      final duplicateRetained = MergeRetainedItem(
        retainedKey: 'target:unknownEntry:root:file',
        side: MergeSide.target,
        kind: MergeRetainedKind.unknownEntry,
        reason: MergeReasonCode.targetUnknownEntryRetained.wire,
        targetPath: 'C:/target/unknown.bin',
        targetExists: true,
        targetAccessible: true,
        exportable: false,
      );
      expect(retained.toJson()['status'], 'retained');
      expect(retained.toJson()['side'], 'source');
      expect(duplicateRetained.toJson()['side'], 'target');

      final retainedCounts = MergeRetainedCounts.fromItems(
          <MergeRetainedItem>[retained, duplicateRetained]);
      expect(retainedCounts.sourceTotal, 1);
      expect(retainedCounts.targetTotal, 1);
      expect(retainedCounts.retainedTotal, 2);
      expect(
          retainedCounts.countFor(MergeSide.source, MergeRetainedKind.failed),
          1);
      expect(
          retainedCounts.countFor(
              MergeSide.target, MergeRetainedKind.unknownEntry),
          1);

      final summary = MergeSummary.fromItems(
        <MergeItemPlan>[item],
        moveBytes: item.bytes,
        copiedBytes: 3,
        elapsedMs: 99,
      );
      expect(summary.failedCount, 1);
      expect(summary.movedCount, 0);
      expect(summary.totalCount, 1);
      expect(summary.safetyMargin, pixivMergeSafetyMarginBytes(item.bytes));
      expect(summary.estimatedRequired,
          item.bytes + pixivMergeSafetyMarginBytes(item.bytes));

      final folders = <MergeFolderPlan>[
        const MergeFolderPlan(
          sourceFolderId: 'root',
          sourceName: 'root',
          targetFolderId: 'root',
          targetName: 'root',
          targetPath: '.',
        ),
        const MergeFolderPlan(
          sourceFolderId: 'f1',
          sourceName: '画集',
          targetFolderId: 'new-uuid',
          targetName: '画集（合并）',
          targetPath: '画集（合并）',
          targetPosition: 7,
          isNew: true,
          createdByMerge: true,
          moveItemCount: 2,
        ),
      ];
      final mapping = MergeHistoryMapping(
        oldTarget: item.oldTarget!,
        newTarget: item.newTarget!,
        itemKey: item.itemKey,
        workId: item.workId,
        sourceFolderId: 'root',
        targetFolderId: 'root',
      );
      final history = MergeHistoryReport(
        backups: const <MergeHistoryBackup>[
          MergeHistoryBackup(
            dbKey: 'primary',
            attempt: 1,
            fileName: 'history-primary-r1.db',
            sourceDbPath: 'C:/data/history.db',
            size: 4096,
            sha256: 'abc',
            backupComplete: true,
            reusedBackupFile: true,
            createdAt: 1,
            validatedAt: 2,
          ),
        ],
        activeBackupByDbKey: const <String, String>{
          'primary': 'history-primary-r1.db'
        },
        databaseStates: const <MergeHistoryDatabaseState>[
          MergeHistoryDatabaseState(
            dbKey: 'primary',
            dbPath: 'C:/data/history.db',
            state: 'applied',
            applied: true,
          ),
        ],
        mappings: <MergeHistoryMapping>[mapping],
        aliasMappings: <MergeHistoryMapping>[mapping],
        mappingCount: 1,
        mainRowSelectionStats: const <String, int>{'time': 1, 'readEpisode': 1},
        unmappedOldTargets: const <MergeUnmappedHistoryTarget>[
          MergeUnmappedHistoryTarget(
            target: 'local_download::pixiv_folder::lib::root::pixiv999',
            reason: 'conflict',
            status: 'retained',
          ),
        ],
        anomalies: const <String>['none'],
        imageFavoritesAudit: const MergeImageFavoritesAudit(
          oldTargetRowCount: 0,
          newTargetRowCount: 0,
          conclusion: 'not-referenced',
        ),
        barrierReleased: true,
        extra: const <String, Object?>{'audit': 1},
      );

      final report = MergeReport(
        mergeId: 'm1',
        generatedAt: 100,
        updatedAt: 200,
        partial: true,
        phase: MergePhase.stopped,
        sourceRoot: 'C:/source',
        targetRoot: 'C:/target',
        currentRoot: 'C:/source',
        appVersion: '1.0.0+1',
        stopRequested: true,
        targetWritesStarted: true,
        summary: summary,
        items: <MergeItemPlan>[item],
        retainedItems: <MergeRetainedItem>[retained, duplicateRetained],
        retainedCounts: retainedCounts,
        folders: folders,
        history: history,
        blockers: const <MergeBlocker>[
          MergeBlocker(
              code: 'blocker',
              message: '阻塞',
              paths: <String>['C:/x'],
              detail: '详情'),
        ],
        errors: const <String>['e1'],
        ownedResidualPaths: const <String>['C:/target/.pixiv_merge_staging_m1'],
        managedFilesExcluded: const <String>['download.db', '.nomedia'],
        lastError: 'last-error',
      );

      final decoded = jsonDecode(jsonEncode(report.toJson()));
      final restored = MergeReport.fromJson(
        Map<String, Object?>.from(decoded as Map<String, dynamic>),
      );
      expect(restored.toJson(), report.toJson());
      expect(restored.schemaVersion, kPixivLibraryMergeReportSchemaVersion);
      expect(restored.partial, isTrue);
      expect(restored.phase, MergePhase.stopped);
      expect(restored.stopRequested, isTrue);
      expect(restored.targetWritesStarted, isTrue);
      expect(restored.currentRoot, 'C:/source');
      expect(restored.items.single.failedReason, 'publishIncomplete');
      expect(restored.items.single.finalPath, 'C:/target/one.jpg');
      expect(restored.items.single.stagingPath,
          'C:/target/.pixiv_merge_staging_m1/item/one.jpg');
      expect(restored.items.single.handlingSteps,
          kPixivLibraryMergePublishIncompleteHandlingSteps);
      expect(restored.items.single.manifest!.canonicalDigest,
          manifest.canonicalDigest);
      expect(restored.retainedItems.first.retainedKey,
          'source:failed:root|pixiv123');
      expect(restored.retainedCounts.retainedTotal, 2);
      expect(restored.history.aliasMappings.single.newTarget, item.newTarget);
      expect(
          restored.history.imageFavoritesAudit!.conclusion, 'not-referenced');
      expect(restored.managedFilesExcluded,
          containsAll(<String>['download.db', '.nomedia']));
      expect(restored.folders.last.targetName, '画集（合并）');

      final plan = MergePlan(
        mergeId: 'm1',
        sourceRoot: 'C:/source',
        targetRoot: 'C:/target',
        sourceLibraryId: 'lib-s',
        targetLibraryId: 'lib-t',
        fingerprint: 'fp',
        folders: folders,
        items: <MergeItemPlan>[item],
        historyMappings: <MergeHistoryMapping>[mapping],
        retainedItems: <MergeRetainedItem>[retained, duplicateRetained],
        retainedCounts: retainedCounts,
        summary: summary,
        blockers: const <MergeBlocker>[],
        createdAt: 1,
        updatedAt: 2,
      );
      final planDecoded = jsonDecode(jsonEncode(plan.toJson()));
      final planRestored = MergePlan.fromJson(
        Map<String, Object?>.from(planDecoded as Map<String, dynamic>),
      );
      expect(planRestored.toJson(), plan.toJson());
      expect(planRestored.items.single.itemKey, 'root|pixiv123');
      expect(planRestored.historyMappings.single.oldTarget, item.oldTarget);
      expect(
          planRestored.schemaVersion, kPixivLibraryMergeJournalSchemaVersion);
    });

    test('计数去重/摘要/限额余量/原因码/工作 ID 判据', () {
      final items = <MergeRetainedItem>[
        const MergeRetainedItem(
          retainedKey: 'same-key',
          side: MergeSide.source,
          kind: MergeRetainedKind.conflict,
          reason: 'formMismatch',
        ),
        const MergeRetainedItem(
          retainedKey: 'same-key',
          side: MergeSide.source,
          kind: MergeRetainedKind.conflict,
          reason: 'formMismatch',
        ),
        const MergeRetainedItem(
          retainedKey: 'dup',
          side: MergeSide.source,
          kind: MergeRetainedKind.duplicate,
          reason: 'duplicateInTarget',
        ),
        const MergeRetainedItem(
          retainedKey: 'unknown-target',
          side: MergeSide.target,
          kind: MergeRetainedKind.unknownEntry,
          reason: 'targetUnknownEntryRetained',
        ),
      ];
      final counts = MergeRetainedCounts.fromItems(items);
      expect(counts.retainedTotal, 3, reason: '按 retainedKey 去重');
      expect(counts.sourceTotal, 2);
      expect(counts.targetTotal, 1);
      expect(counts.countFor(MergeSide.source, MergeRetainedKind.conflict), 1);
      expect(counts.countFor(MergeSide.source, MergeRetainedKind.duplicate), 1);
      expect(
          counts.countFor(MergeSide.target, MergeRetainedKind.unknownEntry), 1);
      expect(counts.countFor(MergeSide.target, MergeRetainedKind.conflict), 0);

      final states = <MergeItemPlan>[
        _stateItem(MergeItemState.move),
        _stateItem(MergeItemState.success),
        _stateItem(MergeItemState.duplicate),
        _stateItem(MergeItemState.conflict),
        _stateItem(MergeItemState.failed),
        _stateItem(MergeItemState.unprocessed),
      ];
      final summary = MergeSummary.fromItems(states, moveBytes: 100);
      expect(summary.movedCount, 2);
      expect(summary.successCount, 2);
      expect(summary.duplicateCount, 1);
      expect(summary.conflictCount, 1);
      expect(summary.failedCount, 1);
      expect(summary.unprocessedCount, 1);
      expect(summary.totalCount, 6);
      expect(summary.moveBytes, 100);
      expect(summary.safetyMargin, kPixivLibraryMergeMinSafetyMarginBytes);
      expect(summary.estimatedRequired,
          100 + kPixivLibraryMergeMinSafetyMarginBytes);

      expect(pixivMergeSafetyMarginBytes(0), 64 * 1024 * 1024);
      expect(pixivMergeSafetyMarginBytes(1), 64 * 1024 * 1024);
      const twoGiB = 2 * 1024 * 1024 * 1024;
      expect(pixivMergeSafetyMarginBytes(twoGiB), 107374183);
      expect(pixivMergeEstimatedRequiredBytes(twoGiB), twoGiB + 107374183);
      expect(() => pixivMergeSafetyMarginBytes(-1), throwsArgumentError);

      expect(
          MergeReasonCode.tryParse('zipCorrupt'), MergeReasonCode.zipCorrupt);
      expect(MergeReasonCode.tryParse('nope'), isNull);
      expect(MergeReasonCode.describe('zipCorrupt'), contains('ZIP'));
      expect(MergeReasonCode.describe('custom-code'), 'custom-code');
      expect(MergeItemState.tryParse('success'), MergeItemState.success);
      expect(MergeItemState.tryParse('nope'), isNull);
      expect(
        MergeItemState.values.where((state) => state.isRetained).toSet(),
        <MergeItemState>{
          MergeItemState.duplicate,
          MergeItemState.conflict,
          MergeItemState.failed,
          MergeItemState.unprocessed,
        },
      );
      expect(MergeItemState.move.isMoveLike, isTrue);
      expect(MergeItemState.success.isMoveLike, isTrue);
      expect(MergeItemState.failed.isMoveLike, isFalse);
      expect(MergePhase.completed.wire, 'completed');

      expect(isPixivMergeWorkId('pixiv123'), isTrue);
      expect(isPixivMergeWorkId('pixiv'), isFalse);
      expect(isPixivMergeWorkId('pixiv123x'), isFalse);
      expect(isPixivMergeWorkId('123'), isFalse);

      final pixivJson = jsonEncode(<String, Object?>{
        'id': 'pixiv123',
        'name': 'title',
        'sourceKey': 'pixiv',
        'sourceName': 'pixiv',
        'comicId': '123',
      });
      expect(
          isPixivMergeDownloadRow(id: 'pixiv123', rawJson: pixivJson), isTrue);
      expect(isPixivMergeDownloadRow(id: 'pixiv123', rawJson: ''), isTrue);
      expect(
          isPixivMergeDownloadRow(id: 'pixiv123', rawJson: '{broken'), isTrue);
      final otherJson = jsonEncode(<String, Object?>{
        'id': 'other-1',
        'name': 'x',
        'sourceKey': 'jm',
        'sourceName': 'jm',
      });
      expect(
          isPixivMergeDownloadRow(id: 'other-1', rawJson: otherJson), isFalse);
      expect(isPixivMergeDownloadRow(id: 'other-1', rawJson: ''), isFalse);
    });
  });
}

MergeItemPlan _stateItem(MergeItemState state) {
  return MergeItemPlan(
    itemKey: 'root|pixiv1',
    workId: 'pixiv1',
    sourceFolderId: 'root',
    sourcePath: 'C:/source/pixiv1.jpg',
    state: state,
    reason: state == MergeItemState.success
        ? MergeReasonCode.moved.wire
        : MergeReasonCode.unknown.wire,
  );
}
