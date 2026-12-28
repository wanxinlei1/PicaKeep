/// P4：TwinTrack 单文件复制内核的边界与适配层测试。
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/copy_kernel.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/file_copy_progress.dart';

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_copy_kernel_');
    // 适配层默认仍是 legacy；本文件的适配用例显式打开 kernel。
    debugCopyKernelOverride = null;
    debugCopySendfileOverride = -1;
    debugCopyChunkBytesOverride = 0;
    debugCopyFsyncOverride = -1;
    debugCopyFstatOverride = -1;
    debugCopyLengthProbe = null;
    debugCopyPreallocateOverride = null;
    debugCopyProgressThrottleWideOverride = null;
    debugCopySendfileCount = 0;
    debugCopyPreallocateCount = 0;
    debugCopyProgressReportCount = 0;
    debugCopyFileWithProgressCalls = 0;
    debugCopySourceStatCount = 0;
    debugCopyKernelCallCount = 0;
    debugMigrationCopyFileStatCalls = 0;
    debugResetCopyIoProbe();
    debugResetCopyBufferPool();
    debugResetCopyHotPathCounters();
  });

  tearDown(() async {
    debugCopyKernelOverride = null;
    debugCopySendfileOverride = -1;
    debugCopyChunkBytesOverride = 0;
    debugCopyFsyncOverride = -1;
    debugCopyFstatOverride = -1;
    debugCopyLengthProbe = null;
    debugCopyPreallocateOverride = null;
    debugCopyProgressThrottleWideOverride = null;
    debugCopySendfileCount = 0;
    debugCopyPreallocateCount = 0;
    debugCopyProgressReportCount = 0;
    debugCopyFileWithProgressCalls = 0;
    debugCopySourceStatCount = 0;
    debugCopyKernelCallCount = 0;
    debugMigrationCopyFileStatCalls = 0;
    debugResetCopyIoProbe();
    debugResetCopyBufferPool();
    debugResetCopyHotPathCounters();
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 句柄可能延迟释放。
    }
  });

  group('copyFileTo', () {
    test('4 MiB + 123 B：默认 128 KiB 切片，预分配后内容与长度一致', () async {
      const total = 4 * 1024 * 1024 + 123;
      final bytes = List<int>.generate(total, (i) => (i * 31 + 7) % 251);
      final source = File(p.join(workspace.path, 'big_src.bin'));
      await source.writeAsBytes(bytes, flush: true);
      final target = p.join(workspace.path, 'big_dst.bin');
      final deltas = <int>[];

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: total,
        preallocate: true,
        onBytes: deltas.add,
      );

      expect(outcome.isSuccess, isTrue);
      expect(outcome.preallocated, isTrue, reason: '4 MiB ≥ 1 MiB，应预分配');
      expect(outcome.writtenBytes, total);
      expect(outcome.actualLength, total);
      expect(await File(target).length(), total);
      expect(await File(target).readAsBytes(), bytes, reason: '必须逐字节一致');
      expect(deltas.fold<int>(0, (sum, value) => sum + value), total);
      expect(deltas, isNotEmpty);
      expect(
        deltas.every((value) => value > 0 && value <= 128 * 1024),
        isTrue,
        reason: '默认写切片必须不超过 128 KiB',
      );
      expect(deltas.length, greaterThan(1), reason: '4 MiB 必须被切成多片');
    });

    test('预分配 2 MiB 但源实际 0 字节：长度判据会假成功，双判必须失败', () async {
      const claimedSize = 2 * 1024 * 1024;
      final source = File(p.join(workspace.path, 'empty_claim_src.bin'));
      await source.writeAsBytes(const <int>[]);
      final target = p.join(workspace.path, 'empty_claim_dst.bin');

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: claimedSize,
        preallocate: true,
      );

      expect(outcome.writtenBytes, 0);
      expect(outcome.actualLength, claimedSize, reason: 'truncate 后磁盘长度就是源大小');
      expect(outcome.lengthMatches, isTrue, reason: '只判长度会被预分配骗过');
      expect(outcome.writtenEnough, isFalse);
      expect(outcome.isSuccess, isFalse);
      expect(outcome.failureReason, contains('少于源大小'));
      expect(await File(target).length(), claimedSize,
          reason: '半成品保留在目标，由上层清理');
    });

    test('短读：0 < read < maxRead 时必须继续循环', () async {
      const total = 300 * 1024;
      final bytes = List<int>.generate(total, (i) => (i * 3 + 1) % 251);
      final source = File(p.join(workspace.path, 'short_read_src.bin'));
      await source.writeAsBytes(bytes, flush: true);
      final target = p.join(workspace.path, 'short_read_dst.bin');
      var readCalls = 0;

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: total,
        readProbe: (input, buffer, maxBytes) {
          readCalls++;
          return input.readInto(buffer, 0, math.min(maxBytes, 64 * 1024));
        },
      );

      expect(outcome.isSuccess, isTrue);
      expect(readCalls, greaterThan(1), reason: '必须多次短读，不能首读即 EOF');
      expect(await File(target).readAsBytes(), bytes);
    });

    test('提前 EOF：预分配长度=源大小也不能判成功', () async {
      const claimedSize = 1024 * 1024;
      final actualBytes = List<int>.filled(300 * 1024, 9);
      final source = File(p.join(workspace.path, 'eof_src.bin'));
      await source.writeAsBytes(actualBytes, flush: true);
      final target = p.join(workspace.path, 'eof_dst.bin');

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: claimedSize,
        preallocate: true,
      );

      expect(outcome.writtenBytes, actualBytes.length);
      expect(outcome.actualLength, claimedSize);
      expect(outcome.writtenEnough, isFalse);
      expect(outcome.isSuccess, isFalse);
    });

    test('分项计时：open/read/write/fstat/close 与 onBytes 的调用次数可对账', () async {
      const total = 1024 * 1024;
      final source = File(p.join(workspace.path, 'metrics_src.bin'));
      await source.writeAsBytes(List<int>.filled(total, 7), flush: true);
      final target = p.join(workspace.path, 'metrics_dst.bin');
      final metrics = CopyKernelMetrics();

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: total,
        metrics: metrics,
      );

      expect(outcome.isSuccess, isTrue);
      expect(metrics.openInCalls, 1, reason: '源句柄 open 一次');
      expect(metrics.openCalls, 1, reason: '目标写句柄 open 一次');
      expect(metrics.readCalls, greaterThan(0));
      // 1 MiB 按 512 KiB 读 = 2 次；每次按 128 KiB 切片写 = 8 次。
      expect(metrics.writeCalls, metrics.readCalls * 4);
      expect(metrics.onBytesCalls, 0, reason: '没传 onBytes 就不该有回调计数');
      expect(metrics.fstatCalls, 1);
      expect(metrics.closeCalls, 2, reason: '输入/输出两个句柄都要关');
      expect(metrics.writeUs, greaterThanOrEqualTo(0));
    });

    test('分项计时：onBytes 每次 write 切片都计数，且单独于 write 计时', () async {
      const total = 300 * 1024;
      final source = File(p.join(workspace.path, 'metrics_cb_src.bin'));
      await source.writeAsBytes(List<int>.filled(total, 3), flush: true);
      final target = p.join(workspace.path, 'metrics_cb_dst.bin');
      final metrics = CopyKernelMetrics();
      var callbacks = 0;

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: total,
        metrics: metrics,
        onBytes: (_) => callbacks++,
      );

      expect(outcome.isSuccess, isTrue);
      expect(callbacks, metrics.onBytesCalls);
      expect(metrics.onBytesCalls, metrics.writeCalls);
      expect(metrics.onBytesCalls, greaterThan(1));
    });

    test('0 字节文件：成功、建空目标、不回调、不预分配', () async {
      final source = File(p.join(workspace.path, 'empty_src.bin'));
      await source.writeAsBytes(const <int>[]);
      final target = p.join(workspace.path, 'empty_dst.bin');
      final deltas = <int>[];

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: 0,
        preallocate: true,
        onBytes: deltas.add,
      );

      expect(outcome.isSuccess, isTrue);
      expect(outcome.writtenBytes, 0);
      expect(outcome.actualLength, 0);
      expect(outcome.preallocated, isFalse);
      expect(deltas, isEmpty);
      expect(await File(target).exists(), isTrue);
      expect(await File(target).length(), 0);
    });

    test('fstat 抛错：告警并回退路径 stat，复制仍成功', () async {
      const total = 300 * 1024;
      final bytes = List<int>.generate(total, (i) => (i * 7 + 3) % 251);
      final source = File(p.join(workspace.path, 'fstat_src.bin'));
      await source.writeAsBytes(bytes, flush: true);
      final target = p.join(workspace.path, 'fstat_dst.bin');
      var fstatErrors = 0;
      var pathStats = 0;

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: total,
        fstatProbe: (_) async =>
            throw const FileSystemException('模拟写句柄 fstat 失败'),
        hooks: CopyKernelHooks(
          onFstatError: (_, __) => fstatErrors++,
          onPathStat: () => pathStats++,
        ),
      );

      expect(outcome.isSuccess, isTrue);
      expect(outcome.fstatError, isA<FileSystemException>());
      expect(outcome.usedPathStat, isTrue);
      expect(outcome.pathStatError, isNull);
      expect(outcome.actualLength, total);
      expect(fstatErrors, 1);
      expect(pathStats, 1, reason: 'fstat 失败后必须恰好回退一次路径 stat');
      expect(await File(target).readAsBytes(), bytes);
    });

    test('fstat 返回偏小长度：交叉校验必须失败', () async {
      const total = 300 * 1024;
      final source = File(p.join(workspace.path, 'fstat_short_src.bin'));
      await source.writeAsBytes(List<int>.filled(total, 3), flush: true);
      final target = p.join(workspace.path, 'fstat_short_dst.bin');

      final outcome = await copyFileTo(
        source,
        target,
        knownSize: total,
        fstatProbe: (_) async => 1024,
      );

      expect(outcome.writtenEnough, isTrue);
      expect(outcome.lengthMatches, isFalse);
      expect(outcome.isSuccess, isFalse);
      expect(outcome.failureReason, contains('复制后长度不一致'));
    });

    // 读到 `knownSize` 就停 + 源句柄 fstat 复核：替代原来"多读一次到 EOF"。
    // 两条用例一起钉住两件事：①正常文件不多读一次；②源在扫描后变大能被发现。
    for (final readInto in [false, true]) {
      test('bounded + detectSourceGrowth：readInto=$readInto 正常文件不探 EOF',
          () async {
        const total = 512 * 1024; // 正好一块：旧 readToEof 会读 2 次
        final bytes = List<int>.generate(total, (i) => (i * 13 + 1) % 251);
        final source = File(p.join(workspace.path, 'bounded_src.bin'));
        await source.writeAsBytes(bytes, flush: true);
        final target = p.join(workspace.path, 'bounded_dst.bin');
        final metrics = CopyKernelMetrics();

        final outcome = await copyFileTo(
          source,
          target,
          knownSize: total,
          detectSourceGrowth: true,
          readBuffer: readInto ? Uint8List(kCopyKernelReadBlockBytes) : null,
          metrics: metrics,
        );

        expect(outcome.isSuccess, isTrue, reason: outcome.failureReason ?? '');
        expect(metrics.readCalls, 1, reason: '512 KiB 正好一块，不该多读一次');
        expect(metrics.sourceFstatCalls, 1, reason: '安全阀只多一次源句柄 fstat');
        expect(outcome.sourceLength, total);
        expect(outcome.sourceGrewBeyondKnown, isFalse);
        expect(await File(target).readAsBytes(), bytes);
      });

      test('bounded + detectSourceGrowth：readInto=$readInto 源变大保留源', () async {
        const scanned = 200 * 1024;
        const actual = 300 * 1024;
        final source = File(p.join(workspace.path, 'grown_src.bin'));
        await source.writeAsBytes(List<int>.filled(actual, 9), flush: true);
        final target = p.join(workspace.path, 'grown_dst.bin');

        final outcome = await copyFileTo(
          source,
          target,
          knownSize: scanned,
          detectSourceGrowth: true,
          readBuffer: readInto ? Uint8List(kCopyKernelReadBlockBytes) : null,
        );

        expect(outcome.writtenBytes, scanned, reason: '按扫描时的大小停读');
        expect(outcome.sourceLength, actual);
        expect(outcome.sourceGrewBeyondKnown, isTrue);
        expect(outcome.writtenEnough, isTrue, reason: '写入量本身够，只是源变大了');
        expect(outcome.lengthMatches, isTrue);
        expect(outcome.isSuccess, isFalse, reason: '第三重判据必须把这单拦下');
        expect(outcome.failureReason, contains('变大了'));
        expect(outcome.failureReason, contains('$scanned'));
        expect(outcome.failureReason, contains('$actual'));
        // 源一个字节都没动（调用方据此保留源、计入 failures）。
        expect(source.lengthSync(), actual);
      });
    }
  });

  group('copyFileWithProgress kernel 适配', () {
    setUp(() {
      debugCopyKernelOverride = true;
      debugCopySendfileOverride = 1; // 故意打开：kernel 路径不应走 sendfile
      debugCopyChunkBytesOverride = 64 * 1024;
    });

    test('内容、进度与既有 seam 都正确，sendfile 计数保持 0', () async {
      const total = 300 * 1024;
      final bytes = List<int>.generate(total, (i) => (i * 11 + 5) % 251);
      final source = File(p.join(workspace.path, 'adapter_src.bin'));
      await source.writeAsBytes(bytes, flush: true);
      final target = p.join(workspace.path, 'adapter_dst.bin');
      final reports = <int>[];

      final written = await copyFileWithProgress(
        source,
        target,
        onBytes: (processed, denominator) {
          expect(denominator, total);
          reports.add(processed);
        },
      );

      expect(effectiveCopyKernelEnabled(), isTrue);
      expect(written, total);
      expect(debugCopySendfileCount, 0,
          reason: 'kernel 引擎不实现 sendfile 分支，计数必须诚实为 0');
      expect(debugCopyFileWithProgressCalls, 1);
      expect(debugCopyProgressReportCount, reports.length);
      expect(reports, isNotEmpty);
      expect(reports.last, total);
      expect(await File(target).readAsBytes(), bytes);
    });

    test('fsync/fstat/prealloc 开关在 kernel 路径仍生效', () async {
      const total = 2 * 1024 * 1024;
      final bytes = List<int>.generate(total, (i) => (i * 13 + 9) % 251);
      final source = File(p.join(workspace.path, 'switch_src.bin'));
      await source.writeAsBytes(bytes, flush: true);
      final target = p.join(workspace.path, 'switch_dst.bin');
      debugCopyFsyncOverride = 1;
      debugCopyFstatOverride = 1;
      debugCopyPreallocateOverride = true;
      debugCopyLengthProbe =
          (_) async => throw const FileSystemException('模拟句柄不可用');
      debugResetCopyHotPathCounters();
      debugCopyPreallocateCount = 0;

      final written = await copyFileWithProgress(
        source,
        target,
        onBytes: (_, __) {},
      );

      expect(written, total);
      expect(debugCopyFlushCount, 1, reason: 'fsync=1 时 kernel 也必须 flush');
      expect(debugCopyPathStatCount, 1, reason: 'fstat 注入抛错后必须回退一次路径 stat');
      expect(debugCopyPreallocateCount, 1, reason: '2 MiB ≥ 1 MiB');
      expect(await File(target).length(), total);
      expect(await File(target).readAsBytes(), bytes);
    });
  });

  group('P5 · 迁移主链接入 kernel', () {
    // P12 起默认走文件级快路径；本组测的是 P4 适配器主链的分派与计数，
    // 必须显式回到条目级路径，否则内核调用计数会被快路径绕过。
    setUp(() => debugFastCopyEnabled = false);
    tearDown(() => debugFastCopyEnabled = true);

    test('kernel 模式下目录 summary 与源树一致、内容逐字节一致', () async {
      debugCopyKernelOverride = true;
      debugCopyChunkBytesOverride = 64 * 1024;
      final source = Directory(p.join(workspace.path, 'summary_src', 'comic'));
      await Directory(p.join(source.path, 'sub')).create(recursive: true);
      final bytesA =
          List<int>.generate(600 * 1024 + 7, (i) => (i * 19 + 3) % 251);
      final bytesB =
          List<int>.generate(130 * 1024 + 1, (i) => (i * 7 + 1) % 253);
      await File(p.join(source.path, '1.jpg')).writeAsBytes(bytesA);
      await File(p.join(source.path, 'sub', '2.jpg')).writeAsBytes(bytesB);
      await File(p.join(source.path, 'empty.bin')).writeAsBytes(const <int>[]);
      final destination = p.join(workspace.path, 'summary_dst', 'comic');

      final scan = await scanEntryForCopy(source);
      debugMigrationCopyFileStatCalls = 0;

      final summary = await debugCopyEntitySummary(
        source,
        destination,
        chunked: true,
        fileSizes: scan.sizes,
      );

      expect(summary.files, 3);
      expect(summary.bytes, scan.bytes);
      expect(summary.bytes, bytesA.length + bytesB.length);
      expect(debugMigrationCopyFileStatCalls, 0,
          reason: '预扫 map 已给出大小，复制阶段不得再逐文件 stat');
      expect(debugCopyKernelCallCount, 3);
      expect(await File(p.join(destination, '1.jpg')).readAsBytes(), bytesA);
      expect(await File(p.join(destination, 'sub', '2.jpg')).readAsBytes(),
          bytesB);
      expect(await File(p.join(destination, 'empty.bin')).length(), 0);
    });

    test('整条迁移主链 kernel 模式：内容一致、summary 交叉校验通过、零额外 stat', () async {
      debugCopyKernelOverride = true;
      debugCopyChunkBytesOverride = 64 * 1024;
      final from = Directory(p.join(workspace.path, 'chain_from'))
        ..createSync(recursive: true);
      final comic = Directory(p.join(from.path, 'comic'))
        ..createSync(recursive: true);
      final bytesA =
          List<int>.generate(700 * 1024 + 13, (i) => (i * 17 + 5) % 251);
      final bytesB =
          List<int>.generate(90 * 1024 + 9, (i) => (i * 29 + 1) % 249);
      final bytesSolo = List<int>.generate(33, (i) => (i * 11 + 2) % 251);
      await File(p.join(comic.path, '1.jpg')).writeAsBytes(bytesA);
      await Directory(p.join(comic.path, 'sub')).create();
      await File(p.join(comic.path, 'sub', '2.jpg')).writeAsBytes(bytesB);
      await File(p.join(comic.path, 'empty.bin')).writeAsBytes(const <int>[]);
      await File(p.join(from.path, 'solo.bin')).writeAsBytes(bytesSolo);
      final to = p.join(workspace.path, 'chain_to');

      final result = await migrateDownloadEntries(
        from: from.path,
        to: to,
        onProgress: (_) {},
      );

      expect(result.movedEntries, 2, reason: 'comic 目录 + solo.bin 两个条目');
      expect(result.failures, isEmpty);
      // 副本逐字节一致（含空文件）。
      expect(await File(p.join(to, 'comic', '1.jpg')).readAsBytes(), bytesA);
      expect(await File(p.join(to, 'comic', 'sub', '2.jpg')).readAsBytes(),
          bytesB);
      expect(await File(p.join(to, 'comic', 'empty.bin')).length(), 0);
      expect(await File(p.join(to, 'solo.bin')).readAsBytes(), bytesSolo);
      // 4 个文件全部经适配层进入内核；适配层没有因缺 knownTotal 回退 stat。
      expect(debugCopyKernelCallCount, 4);
      expect(debugCopySourceStatCount, 0,
          reason: 'knownTotal 来自预扫，copyFileWithProgress 不得再 source.length()');
      expect(debugMigrationCopyFileStatCalls, 0,
          reason: 'onBytes != null 也不得逐文件 stat');
      expect(copyKernelExperimentSuffix, ' copyKernel=kernel');
      expect(downloadRenameDiagnostics.summary, contains('copyKernel=kernel'),
          reason: '结束行必须自证这次迁移走的是新内核');
    });

    test('onBytes == null 分支复用预扫大小，不额外 length()', () async {
      final source = Directory(p.join(workspace.path, 'silent_src', 'comic'));
      await Directory(p.join(source.path, 'sub')).create(recursive: true);
      await File(p.join(source.path, 'a.jpg')).writeAsString('A');
      await File(p.join(source.path, 'sub', 'b.jpg')).writeAsString('BB');
      final sizes = <String, int>{
        p.join('a.jpg'): 1,
        p.join('sub', 'b.jpg'): 2,
      };
      debugMigrationCopyFileStatCalls = 0;

      final summary = await debugCopyEntitySummary(
        source,
        p.join(workspace.path, 'silent_dst', 'comic'),
        fileSizes: sizes,
      );

      expect(summary.files, 2);
      expect(summary.bytes, 3);
      expect(debugMigrationCopyFileStatCalls, 0,
          reason: '有预扫 map 时，File.copy 分支不得再 entity.length()');

      // 反证 seam 真的能抓到 stat：不传 map 时必须逐文件回退一次。
      final withoutSizes = await debugCopyEntitySummary(
        source,
        p.join(workspace.path, 'silent_dst2', 'comic'),
      );
      expect(withoutSizes.files, 2);
      expect(withoutSizes.bytes, 3);
      expect(debugMigrationCopyFileStatCalls, 2);
    });

    test('整条迁移主链 + onProgress == null：静默分支同样零额外 stat', () async {
      final from = Directory(p.join(workspace.path, 'silent_chain_from'))
        ..createSync(recursive: true);
      final comic = Directory(p.join(from.path, 'comic'))
        ..createSync(recursive: true);
      final bytesA = List<int>.generate(70 * 1024, (i) => (i * 3 + 1) % 251);
      await File(p.join(comic.path, '1.jpg')).writeAsBytes(bytesA);
      await Directory(p.join(comic.path, 'sub')).create();
      await File(p.join(comic.path, 'sub', '2.jpg')).writeAsString('BB');
      final to = p.join(workspace.path, 'silent_chain_to');
      debugMigrationCopyFileStatCalls = 0;
      debugCopyFileWithProgressCalls = 0;

      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
      expect(await File(p.join(to, 'comic', '1.jpg')).readAsBytes(), bytesA);
      expect(
          await File(p.join(to, 'comic', 'sub', '2.jpg')).readAsString(), 'BB');
      expect(debugCopyFileWithProgressCalls, 0,
          reason: 'onProgress == null 必须保持 File.copy 快路径');
      expect(debugMigrationCopyFileStatCalls, 0,
          reason: 'onBytes == null 分支也必须复用预扫 map，不得额外 length()');
    });

    // 构建期开关的**真实分派**契约：本用例在两种构建下都必须绿。
    // 默认 `flutter test` ⇒ define 缺失 ⇒ 断言 legacy（不产生 copyKernel 后缀、
    // 内核计数 0）；`--dart-define=PICA_COPY_KERNEL=kernel` ⇒ 断言真进内核。
    // 这样"改了 define 但适配层不认"或"override 假绿"都会被抓到。
    test('P5 · 构建期 PICA_COPY_KERNEL 契约：effective 与真实分派一致', () async {
      const define =
          String.fromEnvironment('PICA_COPY_KERNEL', defaultValue: 'legacy');
      const expectKernel = define == 'kernel';
      expect(effectiveCopyKernelEnabled(), expectKernel);
      expect(
          copyKernelExperimentSuffix, expectKernel ? ' copyKernel=kernel' : '');

      final source = File(p.join(workspace.path, 'define_src.bin'));
      await source.writeAsBytes(List<int>.filled(120 * 1024, 4));
      await copyFileWithProgress(
        source,
        p.join(workspace.path, 'define_dst.bin'),
        onBytes: (_, __) {},
      );

      expect(debugCopyKernelCallCount, expectKernel ? 1 : 0,
          reason: 'define=$define 时必须按构建期开关分派');
    });

    test('PICA_COPY_PROBE 默认关闭：探针不采集、日志无 copyIo 后缀', () async {
      expect(kCopyIoProbeEnabled, isFalse, reason: '生产默认必须是空串，否则热路径全程采集探针');
      debugResetCopyIoProbe();
      final source = File(p.join(workspace.path, 'probe_src.bin'));
      await source.writeAsBytes(List<int>.filled(200 * 1024, 5));

      await copyFileWithProgress(
        source,
        p.join(workspace.path, 'probe_dst.bin'),
        onBytes: (_, __) {},
      );

      expect(copyIoProbe.files, 0);
      expect(copyIoProbe.suffix, isEmpty);
      expect(copyIoProbe.suffix.contains('copyIo'), isFalse);
    });

    test('kernel + knownTotal 偏小：仍写到真实 EOF，不截断', () async {
      debugCopyKernelOverride = true;
      debugCopyChunkBytesOverride = 64 * 1024;
      final bytes = List<int>.generate(400 * 1024, (i) => (i * 7) % 253);
      final source = File(p.join(workspace.path, 'eof_src.bin'));
      await source.writeAsBytes(bytes);
      final out = p.join(workspace.path, 'eof_dst.bin');

      final written = await copyFileWithProgress(
        source,
        out,
        knownTotal: 100 * 1024,
        onBytes: (_, __) {},
      );

      expect(written, bytes.length);
      expect(await File(out).length(), bytes.length);
      expect(await File(out).readAsBytes(), bytes,
          reason: 'knownTotal 只做进度分母，kernel 必须读到真实 EOF');
      expect(debugCopySourceStatCount, 0);
      expect(debugCopyKernelCallCount, 1);
    });
  });
}
