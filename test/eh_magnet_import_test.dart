/// [importMagnetDownload] 的行为测试（83 步骤 7-A）。
///
/// 全部离线：临时目录 + 自造 zip，不依赖真实种子/网络。锁住 10 个契约：
/// ① 散图自然序与字节保真；② 单 zip；③ 多 zip 自然序；④ 路径穿越；⑤ 空；
/// ⑥ 取消清理；⑦ 旧页清理；⑧ gif/bmp 跳过；⑨ cover.jpeg 归一；⑩ zip bomb
/// （声明大小超限在写盘前抛出，39 §G4 修复）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/magnet_download/magnet_import.dart';

Uint8List _zip(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((name, bytes) {
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return ZipEncoder().encodeBytes(archive);
}

/// 自造「声明大小与实际大小不一致」的 zip 条目（不生成超大真实文件）。
///
/// 逐个写本地文件头 + 数据 + 中央目录 + EOCD，只支持 stored（不压缩），这样
/// 中央目录里的 `uncompressedSize` 可以随便填成 300 MiB，磁盘上仍只有几字节。
Uint8List _zipWithDeclaredSize(String name, String content, int declaredSize) {
  final nameBytes = Uint8List.fromList(name.codeUnits);
  final data = Uint8List.fromList(content.codeUnits);

  final builder = BytesBuilder(copy: false);
  // Local file header.
  final local = ByteData(30);
  local.setUint32(0, 0x04034b50, Endian.little); // signature
  local.setUint16(4, 20, Endian.little); // version needed
  local.setUint16(6, 0, Endian.little); // flags
  local.setUint16(8, 0, Endian.little); // method: stored
  local.setUint16(10, 0, Endian.little); // time
  local.setUint16(12, 0, Endian.little); // date
  local.setUint32(14, 0, Endian.little); // crc32（解压检查不校验它）
  local.setUint32(18, data.length, Endian.little); // compressed size
  local.setUint32(22, declaredSize, Endian.little); // uncompressed size（伪造）
  local.setUint16(26, nameBytes.length, Endian.little);
  local.setUint16(28, 0, Endian.little); // extra length
  builder.add(local.buffer.asUint8List());
  builder.add(nameBytes);
  builder.add(data);

  final centralOffset = builder.length;
  final central = ByteData(46);
  central.setUint32(0, 0x02014b50, Endian.little); // signature
  central.setUint16(4, 20, Endian.little); // version made by
  central.setUint16(6, 20, Endian.little); // version needed
  central.setUint16(8, 0, Endian.little); // flags
  central.setUint16(10, 0, Endian.little); // method
  central.setUint16(12, 0, Endian.little); // time
  central.setUint16(14, 0, Endian.little); // date
  central.setUint32(16, 0, Endian.little); // crc32
  central.setUint32(20, data.length, Endian.little); // compressed size
  central.setUint32(24, declaredSize, Endian.little); // uncompressed size（伪造）
  central.setUint16(28, nameBytes.length, Endian.little);
  central.setUint16(30, 0, Endian.little); // extra length
  central.setUint16(32, 0, Endian.little); // comment length
  central.setUint16(34, 0, Endian.little); // disk number
  central.setUint16(36, 0, Endian.little); // internal attrs
  central.setUint32(38, 0, Endian.little); // external attrs
  central.setUint32(42, 0, Endian.little); // local header offset
  builder.add(central.buffer.asUint8List());
  builder.add(nameBytes);

  final centralSize = 46 + nameBytes.length;
  final eocd = ByteData(22);
  eocd.setUint32(0, 0x06054b50, Endian.little);
  eocd.setUint16(8, 1, Endian.little); // entries on this disk
  eocd.setUint16(10, 1, Endian.little); // total entries
  eocd.setUint32(12, centralSize, Endian.little);
  eocd.setUint32(16, centralOffset, Endian.little);
  eocd.setUint16(20, 0, Endian.little); // comment length
  builder.add(eocd.buffer.asUint8List());

  return builder.toBytes();
}

Future<Directory> _temp(String tag) async {
  final dir = await Directory.systemTemp.createTemp('pk83_import_${tag}_');
  addTearDown(() async {
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });
  return dir;
}

Future<MagnetImportResult> _import(Directory source, Directory target,
    {bool Function()? isCancelled, List<int>? progress}) {
  return importMagnetDownload(
    sourceDir: source,
    targetDir: target,
    onProgress: (done, total) => progress?.add(done),
    isCancelled: isCancelled ?? () => false,
  );
}

Set<String> _names(Directory dir) =>
    dir.listSync().map((entity) => p.basename(entity.path)).toSet();

void main() {
  test('① 散图按自然序写入 1..N，字节保真，cover 单独保留', () async {
    final root = await _temp('scatter');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);
    await File(p.join(source.path, '01.jpg')).writeAsBytes([1, 2, 3]);
    await File(p.join(source.path, '2.jpg')).writeAsBytes([4, 5]);
    await File(p.join(source.path, '10.jpg')).writeAsBytes([6]);
    await File(p.join(source.path, 'cover.jpg')).writeAsBytes([9, 9]);

    final progress = <int>[];
    final result = await _import(source, target, progress: progress);

    expect(result.pageCount, 3);
    expect(result.coverFileName, 'cover.jpg');
    expect(progress, [1, 2, 3]);
    expect((await File(p.join(target.path, '1.jpg')).readAsBytes()),
        orderedEquals([1, 2, 3]));
    expect((await File(p.join(target.path, '2.jpg')).readAsBytes()),
        orderedEquals([4, 5]));
    expect((await File(p.join(target.path, '3.jpg')).readAsBytes()),
        orderedEquals([6]));
    expect(await File(p.join(target.path, 'cover.jpg')).readAsBytes(),
        orderedEquals([9, 9]));
    expect(_names(target), {'1.jpg', '2.jpg', '3.jpg', 'cover.jpg'});
  });

  test('② 只有单个 zip 时流式解出 2 页', () async {
    final root = await _temp('single_zip');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);
    await File(p.join(source.path, 'pages.zip')).writeAsBytes(_zip({
      'dir/a.jpg': [11],
      'dir/b.png': [12, 13],
    }));

    final result = await _import(source, target);

    expect(result.pageCount, 2);
    expect(result.coverFileName, isNull);
    expect(await File(p.join(target.path, '1.jpg')).readAsBytes(),
        orderedEquals([11]));
    expect(await File(p.join(target.path, '2.png')).readAsBytes(),
        orderedEquals([12, 13]));
  });

  test('③ 多个 zip 按文件名自然序依次解压，条目也按自然序', () async {
    final root = await _temp('multi_zip');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);
    await File(p.join(source.path, '10.zip')).writeAsBytes(_zip({
      '1.jpg': [1],
    }));
    await File(p.join(source.path, '2.zip')).writeAsBytes(_zip({
      '10.jpg': [10],
      '2.jpg': [2],
    }));

    final result = await _import(source, target);

    expect(result.pageCount, 3);
    // 10.zip 是词法序第一，但自然序上 2.zip 在前。
    expect(await File(p.join(target.path, '1.jpg')).readAsBytes(),
        orderedEquals([2]));
    expect(await File(p.join(target.path, '2.jpg')).readAsBytes(),
        orderedEquals([10]));
    expect(await File(p.join(target.path, '3.jpg')).readAsBytes(),
        orderedEquals([1]));
  });

  test('④ zip 内 ../escape.png 只按序号落盘，不写到 targetDir 外', () async {
    final root = await _temp('escape');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);
    await File(p.join(source.path, 'evil.zip')).writeAsBytes(_zip({
      '../escape.png': [7],
    }));

    final result = await _import(source, target);

    expect(result.pageCount, 1);
    expect(await File(p.join(target.path, '1.png')).readAsBytes(),
        orderedEquals([7]));
    expect(await File(p.join(root.path, 'escape.png')).exists(), isFalse);
    expect(
        await File(p.join(target.parent.path, 'escape.png')).exists(), isFalse);
  });

  test('⑤ 空目录抛 MagnetImportEmptyException', () async {
    final root = await _temp('empty');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);

    await expectLater(
        _import(source, target), throwsA(isA<MagnetImportEmptyException>()));
    expect(_names(target), isEmpty);
  });

  test('⑥ 取消时删除本次已写页，不留 1.* 残留', () async {
    final root = await _temp('cancel');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);
    await File(p.join(source.path, '1.jpg')).writeAsBytes([1]);
    await File(p.join(source.path, '2.jpg')).writeAsBytes([2]);
    var calls = 0;

    await expectLater(
      _import(source, target, isCancelled: () => ++calls >= 2),
      throwsA(isA<MagnetImportCancelled>()),
    );
    expect(await File(p.join(target.path, '1.jpg')).exists(), isFalse);
    expect(_names(target), isEmpty);
  });

  test('⑦ 导入前清理 targetDir 根下旧数字页，不碰 cover 与其他文件', () async {
    final root = await _temp('stale');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);
    await target.create(recursive: true);
    await File(p.join(source.path, '1.jpg')).writeAsBytes([1]);
    await File(p.join(source.path, '2.jpg')).writeAsBytes([2]);
    await File(p.join(target.path, '9.jpg')).writeAsBytes([99]);
    await File(p.join(target.path, 'cover.png')).writeAsBytes([8]);
    await File(p.join(target.path, 'keep.txt')).writeAsString('keep');

    final result = await _import(source, target);

    expect(result.pageCount, 2);
    expect(await File(p.join(target.path, '9.jpg')).exists(), isFalse);
    expect(await File(p.join(target.path, 'cover.png')).readAsBytes(),
        orderedEquals([8]));
    expect(await File(p.join(target.path, 'keep.txt')).readAsString(), 'keep');
  });

  test('⑧ gif/bmp 不当作页；混合时只导入白名单图片', () async {
    final root = await _temp('gif');
    final onlyUnsupported = Directory(p.join(root.path, 'only'));
    final onlyTarget = Directory(p.join(root.path, 'only_target'));
    await onlyUnsupported.create(recursive: true);
    await File(p.join(onlyUnsupported.path, 'a.gif')).writeAsBytes([1]);
    await File(p.join(onlyUnsupported.path, 'b.bmp')).writeAsBytes([2]);
    await expectLater(_import(onlyUnsupported, onlyTarget),
        throwsA(isA<MagnetImportEmptyException>()));
    expect(_names(onlyTarget), isEmpty);

    final mixed = Directory(p.join(root.path, 'mixed'));
    final mixedTarget = Directory(p.join(root.path, 'mixed_target'));
    await mixed.create(recursive: true);
    await File(p.join(mixed.path, '1.jpg')).writeAsBytes([1]);
    await File(p.join(mixed.path, '2.gif')).writeAsBytes([2]);
    final result = await _import(mixed, mixedTarget);
    expect(result.pageCount, 1);
    expect(_names(mixedTarget), {'1.jpg'});
    expect(await File(p.join(mixedTarget.path, '2.gif')).exists(), isFalse);
  });

  test('⑨ cover.jpeg 统一落为 cover.jpg', () async {
    final root = await _temp('cover_jpeg');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);
    await File(p.join(source.path, '1.jpg')).writeAsBytes([1]);
    await File(p.join(source.path, 'cover.jpeg')).writeAsBytes([2]);

    final result = await _import(source, target);

    expect(result.coverFileName, 'cover.jpg');
    expect(await File(p.join(target.path, 'cover.jpg')).exists(), isTrue);
  });

  test('⑩ zip bomb：声明大小超限时在写盘前抛出，目标目录不留任何页', () async {
    final root = await _temp('zip_bomb');
    final source = Directory(p.join(root.path, 'source'));
    final target = Directory(p.join(root.path, 'target'));
    await source.create(recursive: true);
    // 声明 300 MiB（> 单文件 256 MiB 上限），实际内容只有 8 字节。
    await File(p.join(source.path, 'bomb.zip')).writeAsBytes(_zipWithDeclaredSize(
      '1.jpg',
      'notreal!',
      magnetImportSingleFileLimitBytes + 1024 * 1024,
    ));

    await expectLater(
      _import(source, target),
      throwsA(isA<MagnetImportLimitExceeded>()),
    );
    expect(_names(target), isEmpty, reason: '超限必须在写盘前拦下');
    // staging 也随之清理（importMagnetDownload 的 finally）。
    expect(
        await Directory(p.join(target.path, '.magnet_import_staging')).exists(),
        isFalse);
  });

  test('⑩-b debugCheckZipEntrySize：单文件 / 合计 / 非法值都在写盘前抛', () {
    // 刚好等于上限：放行（上限是「超过才拦」）。
    expect(
      () => debugCheckZipEntrySize(
          magnetImportSingleFileLimitBytes, 0),
      returnsNormally,
    );
    // 单文件超 1 字节：拦。
    expect(
      () => debugCheckZipEntrySize(magnetImportSingleFileLimitBytes + 1, 0),
      throwsA(isA<MagnetImportLimitExceeded>()),
    );
    // 合计口径：已写部分 + 本条声明超过合计上限 ⇒ 拦（本条尚未写盘）。
    expect(
      () => debugCheckZipEntrySize(
          1024,
          magnetImportTotalLimitBytes - 1024 + 1,
        ),
      throwsA(isA<MagnetImportLimitExceeded>()),
    );
    // 合计刚好到上限：放行。
    expect(
      () => debugCheckZipEntrySize(
          magnetImportSingleFileLimitBytes,
          magnetImportTotalLimitBytes - magnetImportSingleFileLimitBytes,
        ),
      returnsNormally,
    );
    // 负数声明只可能来自损坏 / 恶意 zip：拦，不当 0 放行。
    expect(
      () => debugCheckZipEntrySize(-1, 0),
      throwsA(isA<MagnetImportLimitExceeded>()),
    );
  });
}
