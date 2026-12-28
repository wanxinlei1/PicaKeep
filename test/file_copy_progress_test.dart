/// 077 P1：M1/M4 共用的带字节进度复制 helper。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/file_copy_progress.dart';

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk77_copy_');
    // 2026-10-27：sendfile 已翻默认开启，但本文件大量用例断言的是**分块路径**
    // （节流、缓冲区租约、fsync/fstat 计数、长度探针）。统一在测试里关掉 sendfile，
    // 让这些用例继续验证分块实现；100 系列用例会自己显式打开。
    debugCopySendfileOverride = 0;
    // P5：本文件锁的是 legacy 引擎的既有契约（sendfile/分块/节流）。若用
    // `--dart-define=PICA_COPY_KERNEL=kernel` 跑，内核会绕过 sendfile 分支，
    // 这些断言会假红。显式钉死 legacy；内核行为由 copy_kernel_test.dart 覆盖。
    debugCopyKernelOverride = false;
  });
  tearDown(() async {
    debugCopyChunkBytesOverride = 0;
    debugCopyFsyncOverride = -1;
    debugCopyFstatOverride = -1;
    debugCopyKernelOverride = null;
    debugCopyLengthProbe = null;
    debugCopySyncProbe = null;
    debugCopyProgressThrottleWideOverride = null;
    debugCopySendfileOverride = -1;
    debugCopySendfileCount = 0;
    debugCopyPreallocateOverride = null;
    debugCopyPreallocateCount = 0;
    debugCopySourceStatCount = 0;
    debugCopyKernelCallCount = 0;
    debugResetCopyBufferPool();
    debugResetCopyHotPathCounters();
    debugCopySyncCallCount = 0;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 句柄可能延迟释放。
    }
  });

  test('三档块大小（64/128/512 KiB）内容与长度一致、回调单调不减', () async {
    // 取 2 MiB + 123 字节：不是任何一档的整数倍，覆盖最后一块不满的情况。
    final bytes = List<int>.generate(2 * 1024 * 1024 + 123, (i) => i % 251);
    for (final chunk in <int>[64 * 1024, 128 * 1024, 512 * 1024]) {
      debugCopyChunkBytesOverride = chunk;
      expect(effectiveCopyChunkBytes(), chunk, reason: 'seam 未生效：$chunk');

      final source = File(p.join(workspace.path, 'src_$chunk.bin'));
      await source.writeAsBytes(bytes);
      final target = p.join(workspace.path, 'dst_$chunk.bin');
      final reports = <int>[];
      final total = await copyFileWithProgress(source, target,
          onBytes: (processed, _) => reports.add(processed));

      expect(total, bytes.length, reason: '块 $chunk：返回值');
      expect(await File(target).length(), bytes.length, reason: '块 $chunk：长度');
      expect(await File(target).readAsBytes(), bytes, reason: '块 $chunk：内容');
      expect(reports, isNotEmpty, reason: '块 $chunk：回调为空');
      for (var i = 1; i < reports.length; i++) {
        expect(reports[i], greaterThanOrEqualTo(reports[i - 1]),
            reason: '块 $chunk：回调非单调 @$i');
      }
      expect(reports.last, bytes.length, reason: '块 $chunk：末次回调');
    }
    debugCopyChunkBytesOverride = 0;
  });

  test('字节回调单调、最终等于文件大小，内容一致', () async {
    final source = File(p.join(workspace.path, 'source.bin'));
    final bytes = List<int>.generate(2 * 1024 * 1024 + 123, (i) => i % 251);
    await source.writeAsBytes(bytes);
    final target = p.join(workspace.path, 'target.bin');
    final reports = <int>[];
    final total = await copyFileWithProgress(source, target,
        onBytes: (processed, total) => reports.add(processed));

    expect(total, bytes.length);
    expect(reports, isNotEmpty);
    for (var i = 1; i < reports.length; i++) {
      expect(reports[i], greaterThanOrEqualTo(reports[i - 1]));
    }
    expect(reports.last, bytes.length);
    expect(await File(target).readAsBytes(), bytes);
  });

  // -------------------------------------------------------------------------
  // 126 · knownTotal（预扫已知大小时不再 stat 源文件）
  // -------------------------------------------------------------------------

  test('126 · 传入 knownTotal 时输出仍逐字节一致', () async {
    debugCopyChunkBytesOverride = 64 * 1024;
    final bytes = List<int>.generate(700 * 1024, (i) => (i * 13) % 251);
    final src = File(p.join(workspace.path, 'kt_src.bin'));
    await src.writeAsBytes(bytes);
    final out = p.join(workspace.path, 'kt_out.bin');

    final reported = <int>[];
    final n = await copyFileWithProgress(
      src,
      out,
      knownTotal: bytes.length,
      onBytes: (processed, total) {
        reported.add(processed);
        // 分母必须是调用方给的 knownTotal，不是内部重新 stat 的值。
        expect(total, bytes.length);
      },
    );

    expect(n, bytes.length);
    expect(await File(out).length(), bytes.length);
    expect(await File(out).readAsBytes(), bytes, reason: '必须逐字节一致');
    expect(reported, isNotEmpty);
    expect(reported.last, bytes.length);
  });

  test('126 · knownTotal 偏小也不会截断（循环读到 EOF 为止）', () async {
    // 关键安全性：`total` 只用于进度分母与预分配，**不用作循环上界**。
    // 否则源文件在扫描后被追加内容时会被截断。
    debugCopyChunkBytesOverride = 64 * 1024;
    final bytes = List<int>.generate(400 * 1024, (i) => (i * 7) % 253);
    final src = File(p.join(workspace.path, 'kt_short_src.bin'));
    await src.writeAsBytes(bytes);
    final out = p.join(workspace.path, 'kt_short_out.bin');

    await copyFileWithProgress(src, out,
        knownTotal: 100 * 1024, onBytes: (_, __) {});

    expect(await File(out).length(), bytes.length,
        reason: 'knownTotal 偏小只影响进度，绝不能截断输出');
    expect(await File(out).readAsBytes(), bytes);
  });

  test('126 · 空文件 + knownTotal=0 不预分配、不回调、建空文件', () async {
    final src = File(p.join(workspace.path, 'kt_empty.bin'));
    await src.writeAsBytes(const <int>[]);
    final out = p.join(workspace.path, 'kt_empty_out.bin');
    debugCopyPreallocateCount = 0;
    var callbacks = 0;

    final n = await copyFileWithProgress(src, out,
        knownTotal: 0, onBytes: (_, __) => callbacks++);

    expect(n, 0);
    expect(callbacks, 0);
    expect(debugCopyPreallocateCount, 0, reason: '0 字节不该 truncate');
    expect(await File(out).exists(), isTrue);
    expect(await File(out).length(), 0);
  });

  test('P5 · knownTotal 存在时适配层零 stat；缺失时才回退一次', () async {
    debugCopyChunkBytesOverride = 64 * 1024;
    final bytes = List<int>.generate(200 * 1024, (i) => (i * 5 + 1) % 251);
    final src = File(p.join(workspace.path, 'stat_seam.bin'));
    await src.writeAsBytes(bytes);
    debugCopySourceStatCount = 0;

    await copyFileWithProgress(
      src,
      p.join(workspace.path, 'stat_seam_known.bin'),
      knownTotal: bytes.length,
      onBytes: (_, __) {},
    );
    expect(debugCopySourceStatCount, 0,
        reason: '给了 knownTotal 就不能再 source.length()（每文件省一次 FUSE stat）');

    await copyFileWithProgress(
      src,
      p.join(workspace.path, 'stat_seam_unknown.bin'),
      onBytes: (_, __) {},
    );
    expect(debugCopySourceStatCount, 1,
        reason: '没给 knownTotal 时必须回退一次 stat，且只回退一次');
  });

  test('默认生效块大小等于 kCopyChunkBytes（未覆盖时）', () {
    expect(debugCopyChunkBytesOverride, 0);
    // 2026-10-26 翻默认：64 KiB → 512 KiB（依据见 kCopyChunkBytes 注释里的 2×2 矩阵）。
    // 这条断言是**生产默认值的锁**：有人误改常量会在这里红。
    expect(kCopyChunkBytes, 512 * 1024);
    expect(effectiveCopyChunkBytes(), kCopyChunkBytes);
  });

  test('空文件不产生字节回调，但会创建空目标', () async {
    final source = File(p.join(workspace.path, 'empty.bin'));
    await source.writeAsBytes(const <int>[]);
    final target = p.join(workspace.path, 'empty_copy.bin');
    final reports = <int>[];
    final total = await copyFileWithProgress(source, target,
        onBytes: (processed, total) => reports.add(processed));
    expect(total, 0);
    expect(reports, isEmpty);
    expect(await File(target).exists(), isTrue);
    expect(await File(target).length(), 0);
  });

  test('块大小整数倍：长度精确，不因边界多写/少写', () async {
    final source = File(p.join(workspace.path, 'aligned.bin'));
    final bytes = List<int>.generate(kCopyChunkBytes * 2, (i) => i % 251);
    await source.writeAsBytes(bytes);
    final target = p.join(workspace.path, 'aligned_copy.bin');
    final reports = <int>[];
    final total = await copyFileWithProgress(source, target,
        onBytes: (processed, total) => reports.add(processed));

    expect(total, bytes.length);
    expect(reports.last, bytes.length);
    expect(await File(target).length(), bytes.length);
    expect(await File(target).readAsBytes(), bytes);
  });

  test('目标已存在且更长时被截断，不留残尾', () async {
    final source = File(p.join(workspace.path, 'short.bin'));
    await source.writeAsBytes(List<int>.filled(1000, 7));
    final targetFile = File(p.join(workspace.path, 'stale.bin'));
    await targetFile.writeAsBytes(List<int>.filled(300 * 1024, 9));

    final total = await copyFileWithProgress(source, targetFile.path,
        onBytes: (_, __) {});

    expect(total, 1000);
    expect(await targetFile.length(), 1000);
    expect(await targetFile.readAsBytes(), List<int>.filled(1000, 7));
  });

  test('onBytes 为 null 时走 File.copy 快路径', () async {
    final source = File(p.join(workspace.path, 'fast.bin'));
    await source.writeAsString('fast');
    final target = p.join(workspace.path, 'fast_copy.bin');
    final total = await copyFileWithProgress(source, target);
    expect(total, 4);
    expect(await File(target).readAsString(), 'fast');
  });

  // -------------------------------------------------------------------------
  // 094 P0-2：两个开关 + 三条 seam 的真断言
  // -------------------------------------------------------------------------

  /// 造一个 2 MiB + 123 B（非任何档位整数倍）的源，跑一次复制并返回回调次数。
  Future<File> copyFixture(String name) async {
    final source = File(p.join(workspace.path, name));
    await source.writeAsBytes(
        List<int>.generate(2 * 1024 * 1024 + 123, (i) => i % 251));
    return source;
  }

  test('094 · 默认组合（不设任何 seam）= fsync 0 / fstat 1，flush=0 次、路径 stat=0 次',
      () async {
    // 不设 debugCopyFsyncOverride / debugCopyFstatOverride：走编译期默认值，
    // 这正是"生产构建未传 define"的路径。
    expect(debugCopyFsyncOverride, -1);
    expect(debugCopyFstatOverride, -1);
    // 094 P1 决策：两刀都翻（fsync 因区间不重叠且更快；fstat 因纯收益零风险）。
    expect(kCopyFsyncDefault, 0, reason: '094 P1：fsync 默认已翻 0');
    expect(kCopyFstatDefault, 1, reason: '094 P1：fstat 默认已翻 1');
    expect(effectiveCopyFsyncEnabled(), 0, reason: '默认必须跳过 flush（fsync=0）');
    expect(effectiveCopyFstatEnabled(), 1, reason: '默认必须用句柄 fstat（fstat=1）');
    expect(copyHotPathExperimentSuffix, '',
        reason: '默认组合（现在的 (0,1)）不得在结束行追加任何字段');

    debugResetCopyHotPathCounters();
    final source = await copyFixture('default.bin');
    final target = p.join(workspace.path, 'default_copy.bin');
    await copyFileWithProgress(source, target, onBytes: (_, __) {});

    expect(debugCopyFlushCount, 0, reason: '默认组合不得 flush');
    expect(debugCopyPathStatCount, 0, reason: '默认组合不得路径 stat');
    expect(await File(target).length(), 2 * 1024 * 1024 + 123);
  });

  test('094 · 四种组合 00/01/10/11 内容与长度都正确，且计数符合开关', () async {
    // 本用例测的是**分块路径**的 fsync/fstat 计数；sendfile 默认开启会绕过它。
    debugCopySendfileOverride = 0;
    const bytes = 2 * 1024 * 1024 + 123;
    final expected = List<int>.generate(bytes, (i) => i % 251);
    // 位序 (fsync, fstat)
    const combos = <(int, int, int, int)>[
      (0, 0, 0, 1), // 00：不 flush、路径 stat
      (0, 1, 0, 0), // 01：不 flush、fstat（= 094 之后的默认组合）
      (1, 0, 1, 1), // 10：flush、路径 stat（= 094 之前的默认组合）
      (1, 1, 1, 0), // 11：flush、fstat
    ];
    for (final (fsync, fstat, wantFlush, wantStat) in combos) {
      debugCopyFsyncOverride = fsync;
      debugCopyFstatOverride = fstat;
      debugResetCopyHotPathCounters();
      final tag = '$fsync$fstat';

      final source = File(p.join(workspace.path, 'combo_$tag.bin'));
      await source.writeAsBytes(expected);
      final target = p.join(workspace.path, 'combo_${tag}_copy.bin');
      final reports = <int>[];
      final total = await copyFileWithProgress(source, target,
          onBytes: (processed, _) => reports.add(processed));

      expect(total, bytes, reason: '$tag：返回值');
      expect(await File(target).length(), bytes, reason: '$tag：长度');
      expect(await File(target).readAsBytes(), expected, reason: '$tag：内容');
      expect(reports.last, bytes, reason: '$tag：末次回调');
      expect(debugCopyFlushCount, wantFlush, reason: '$tag：flush 次数');
      expect(debugCopyPathStatCount, wantStat, reason: '$tag：路径 stat 次数');
      // 非默认组合必须能自报档位；默认组合 01 必须为空串。
      expect(copyHotPathExperimentSuffix,
          tag == '01' ? '' : ' fsync=$fsync fstat=$fstat',
          reason: '$tag：结束行后缀');
    }
  });

  test('094 · sync 补偿：fsync=0 才真的调 sync，fsync=1 一次都不调', () async {
    var syncRuns = 0;
    debugCopySyncProbe = () async => syncRuns++;

    debugCopyFsyncOverride = 0;
    expect(await syncCopiedDataToDisk(), isTrue);
    expect(syncRuns, 1, reason: 'fsync=0 时删源前必须 sync 一次');

    debugCopyFsyncOverride = 1;
    expect(await syncCopiedDataToDisk(), isTrue);
    expect(syncRuns, 1, reason: 'fsync=1 时不得产生任何 sync（默认路径零变化）');
  });

  test('094 · debugCopyLengthProbe 返回偏小长度 ⇒ 抛 FileSystemException 且不删源',
      () async {
    debugCopySendfileOverride = 0; // 走分块路径才能命中注入点
    debugCopyFsyncOverride = 1;
    debugCopyFstatOverride = 1; // 走 fstat 分支，才能命中注入点
    debugCopyLengthProbe = (_) async => 1024; // 故意少报
    final source = await copyFixture('short_probe.bin');
    final target = p.join(workspace.path, 'short_probe_copy.bin');

    await expectLater(
      copyFileWithProgress(source, target, onBytes: (_, __) {}),
      throwsA(isA<FileSystemException>().having(
        (e) => e.message,
        'message',
        contains('复制后长度不一致'),
      )),
    );
    expect(await source.exists(), isTrue, reason: '失败路径不得删除源');
    expect(await source.length(), 2 * 1024 * 1024 + 123, reason: '源内容未被动过');
  });

  test('094 · fstat 抛错时回退路径 stat（不判失败）', () async {
    debugCopySendfileOverride = 0; // 走分块路径才能命中注入点
    debugCopyFsyncOverride = 1;
    debugCopyFstatOverride = 1;
    debugCopyLengthProbe =
        (_) async => throw const FileSystemException('模拟句柄不可用');
    debugResetCopyHotPathCounters();
    final source = await copyFixture('fstat_throws.bin');
    final target = p.join(workspace.path, 'fstat_throws_copy.bin');

    final total =
        await copyFileWithProgress(source, target, onBytes: (_, __) {});

    expect(total, 2 * 1024 * 1024 + 123, reason: '必须成功完成，不得直接判失败');
    expect(await File(target).length(), 2 * 1024 * 1024 + 123);
    expect(debugCopyPathStatCount, 1, reason: 'fstat 失败后必须回退一次路径 stat');
    expect(debugCopyFlushCount, 1, reason: '回退不影响 flush 开关');
  });

  test('094 · 开关解析只认 0/1，其余回落默认', () {
    expect(parseCopyHotPathSwitch('0', 1), 0);
    expect(parseCopyHotPathSwitch('1', 0), 1);
    for (final raw in <String?>[
      null,
      '',
      ' 1',
      '1 ',
      '0x1',
      '2',
      '-1',
      'true',
      'yes',
      '01',
    ]) {
      expect(parseCopyHotPathSwitch(raw, 1), 1, reason: 'raw=$raw');
      expect(parseCopyHotPathSwitch(raw, 0), 0, reason: 'raw=$raw');
    }
    expect(formatCopyHotPathTag(0, 1), 'fsync=0 fstat=1');
    // 094 P1 之后的默认组合是 (0, 1) ⇒ 只有它返回空串。
    expect(formatCopyHotPathExperimentSuffix(fsync: 0, fstat: 1), '');
    expect(formatCopyHotPathExperimentSuffix(fsync: 1, fstat: 0),
        ' fsync=1 fstat=0');
    expect(formatCopyHotPathExperimentSuffix(fsync: 0, fstat: 0),
        ' fsync=0 fstat=0');
    expect(formatCopyHotPathExperimentSuffix(fsync: 1, fstat: 1),
        ' fsync=1 fstat=1');
  });

  // -------------------------------------------------------------------------
  // 099 · 进度节流降频
  // -------------------------------------------------------------------------

  test('099 · 5 MiB 文件：legacy 回调 5 次、wide 回调 2 次', () async {
    const total = 5 * 1024 * 1024;
    final source = File(p.join(workspace.path, 'throttle.bin'));
    await source.writeAsBytes(List<int>.generate(total, (i) => i % 251));

    Future<int> run(bool wide) async {
      debugCopyProgressThrottleWideOverride = wide;
      debugCopyProgressReportCount = 0;
      final target = p.join(workspace.path, 'throttle_$wide.bin');
      final reports = <int>[];
      await copyFileWithProgress(source, target,
          onBytes: (processed, _) => reports.add(processed));
      // 内容与长度必须完全一致（两种模式都一样）。
      expect(await File(target).length(), total, reason: 'wide=$wide');
      expect(await File(target).readAsBytes(), await source.readAsBytes(),
          reason: 'wide=$wide');
      // 「写完必回调」：最后一次必须是 total。
      expect(reports.last, total, reason: 'wide=$wide');
      return debugCopyProgressReportCount;
    }

    final legacyCount = await run(false);
    final wideCount = await run(true);

    // legacy：1/2/3/4/5 MiB 各一次（文件小、耗时 <100ms，时间阈值不介入）。
    expect(legacyCount, 5, reason: 'legacy 应按 1 MiB 步进回调 5 次');
    // wide：4 MiB 一次 + 写完一次。
    expect(wideCount, 2, reason: 'wide 应按 4 MiB 步进 + 收尾共 2 次');
    expect(wideCount, lessThan(legacyCount),
        reason: 'wide 必须显著少于 legacy，否则降频没生效');
  });

  test('099 · 节流档位解析：只认小写 wide，其余一律旧阈值', () {
    // 默认（不设 seam、未传 define）必须是旧阈值 ⇒ 生产逐字不变。
    debugCopyProgressThrottleWideOverride = null;
    expect(effectiveCopyProgressThrottleWide(), isFalse);
    expect(effectiveCopyProgressThrottleBytes(), kCopyProgressLegacyBytes);
    expect(effectiveCopyProgressThrottleIntervalMs(),
        kCopyProgressLegacyIntervalMs);
    expect(copyProgressThrottleExperimentSuffix, '');

    debugCopyProgressThrottleWideOverride = true;
    expect(effectiveCopyProgressThrottleBytes(), kCopyProgressWideBytes);
    expect(
        effectiveCopyProgressThrottleIntervalMs(), kCopyProgressWideIntervalMs);
    expect(copyProgressThrottleExperimentSuffix, ' throttle=wide');

    debugCopyProgressThrottleWideOverride = false;
    expect(copyProgressThrottleExperimentSuffix, '');
  });

  test('099 · 小文件（<4 MiB）在 wide 下仍必有一次收尾回调', () async {
    final source = File(p.join(workspace.path, 'small.bin'));
    await source.writeAsBytes(List<int>.filled(300 * 1024, 7));
    debugCopyProgressThrottleWideOverride = true;
    debugCopyProgressReportCount = 0;
    final reports = <int>[];
    await copyFileWithProgress(source, p.join(workspace.path, 'small_c.bin'),
        onBytes: (processed, _) => reports.add(processed));
    expect(reports, isNotEmpty, reason: '小文件也必须报一次，否则进度条不动');
    expect(reports.last, 300 * 1024);
    expect(debugCopyProgressReportCount, reports.length);
  });
  // -------------------------------------------------------------------------
  // 100 · 小文件走内核 sendfile
  // -------------------------------------------------------------------------

  test('100 · <1 MiB 走 File.copy，≥1 MiB 走分块', () async {
    debugCopySendfileOverride = 1;

    // 小文件：400 KiB < 1 MiB ⇒ 走 sendfile
    final small = File(p.join(workspace.path, 'sf_small.bin'));
    await small.writeAsBytes(List<int>.filled(400 * 1024, 3));
    debugCopySendfileCount = 0;
    final smallReports = <int>[];
    final smallTotal = await copyFileWithProgress(
        small, p.join(workspace.path, 'sf_small_out.bin'),
        onBytes: (a, b) => smallReports.add(a));
    expect(debugCopySendfileCount, 1, reason: '400 KiB 必须走 File.copy');
    expect(smallTotal, 400 * 1024);
    // 文件完成级进度：只报一次，且是 total（进度条不会停 0）
    expect(smallReports, <int>[400 * 1024]);
    expect(await File(p.join(workspace.path, 'sf_small_out.bin')).readAsBytes(),
        await small.readAsBytes());

    // 大文件：恰好 3 MiB（不小于阈值）⇒ 仍走分块
    final big = File(p.join(workspace.path, 'sf_big.bin'));
    await big.writeAsBytes(List<int>.generate(3 * 1024 * 1024, (i) => i % 251));
    debugCopySendfileCount = 0;
    final bigReports = <int>[];
    await copyFileWithProgress(big, p.join(workspace.path, 'sf_big_out.bin'),
        onBytes: (a, b) => bigReports.add(a));
    expect(debugCopySendfileCount, 0, reason: '恰好 3 MiB 不算小文件，走分块');
    expect(bigReports.last, 3 * 1024 * 1024, reason: '分块路径最后必须报 total');
    expect(await File(p.join(workspace.path, 'sf_big_out.bin')).length(),
        3 * 1024 * 1024);
  });

  test('100 · 关闭 sendfile 后小文件回到分块路径', () async {
    debugCopySendfileOverride = 0;
    final small = File(p.join(workspace.path, 'sf_off.bin'));
    await small.writeAsBytes(List<int>.filled(400 * 1024, 9));
    debugCopySendfileCount = 0;
    await copyFileWithProgress(small, p.join(workspace.path, 'sf_off_out.bin'),
        onBytes: (_, __) {});
    expect(debugCopySendfileCount, 0, reason: '关闭时不得走 File.copy');
    expect(effectiveCopySendfileEnabled(), isFalse);
    // 2026-10-27 翻默认后方向反过来：默认（开启）不输出，显式关闭才输出。
    expect(copySendfileExperimentSuffix, ' sendfile=0', reason: '显式关闭时必须可追溯');
    debugCopySendfileOverride = 1;
    expect(copySendfileExperimentSuffix, '', reason: '默认开启时日志逐字不变');
  });

  test('100 · 空文件走 sendfile 不回调（与既有语义一致）', () async {
    debugCopySendfileOverride = 1;
    final empty = File(p.join(workspace.path, 'sf_empty.bin'));
    await empty.writeAsBytes(<int>[]);
    final reports = <int>[];
    final n = await copyFileWithProgress(
        empty, p.join(workspace.path, 'sf_empty_out.bin'),
        onBytes: (a, b) => reports.add(a));
    expect(n, 0);
    expect(reports, isEmpty, reason: '空文件不回调');
    expect(await File(p.join(workspace.path, 'sf_empty_out.bin')).length(), 0);
  });
  // -------------------------------------------------------------------------
  // 101 · 缓冲区跨文件复用
  // -------------------------------------------------------------------------

  test('101 · 多个文件复制只分配一次缓冲区', () async {
    debugResetCopyBufferPool();
    debugCopyChunkBytesOverride = 64 * 1024;
    for (var i = 0; i < 5; i++) {
      final src = File(p.join(workspace.path, 'buf_$i.bin'));
      await src.writeAsBytes(List<int>.filled(200 * 1024, i));
      await copyFileWithProgress(src, p.join(workspace.path, 'buf_${i}_o.bin'),
          onBytes: (_, __) {});
    }
    expect(debugCopyBufferAllocCount, 1, reason: '同块大小下 5 个文件必须只分配 1 次缓冲区');
  });

  test('101 · 块大小变化时缓冲区重建', () async {
    debugResetCopyBufferPool();
    final src = File(p.join(workspace.path, 'bufx.bin'));
    await src.writeAsBytes(List<int>.filled(300 * 1024, 5));

    debugCopyChunkBytesOverride = 64 * 1024;
    await copyFileWithProgress(src, p.join(workspace.path, 'bufx_a.bin'),
        onBytes: (_, __) {});
    expect(debugCopyBufferAllocCount, 1);

    debugCopyChunkBytesOverride = 128 * 1024;
    await copyFileWithProgress(src, p.join(workspace.path, 'bufx_b.bin'),
        onBytes: (_, __) {});
    expect(debugCopyBufferAllocCount, 2, reason: '块大小变了必须重建');

    debugCopyChunkBytesOverride = 128 * 1024;
    await copyFileWithProgress(src, p.join(workspace.path, 'bufx_c.bin'),
        onBytes: (_, __) {});
    expect(debugCopyBufferAllocCount, 2, reason: '同大小继续复用');
  });

  test('101 · 复用缓冲区不影响内容正确性', () async {
    debugResetCopyBufferPool();
    debugCopyChunkBytesOverride = 64 * 1024;
    for (var i = 0; i < 3; i++) {
      final src = File(p.join(workspace.path, 'reuse_$i.bin'));
      final bytes =
          List<int>.generate(150 * 1024 + i, (j) => (i * 31 + j) % 251);
      await src.writeAsBytes(bytes);
      final out = p.join(workspace.path, 'reuse_${i}_o.bin');
      await copyFileWithProgress(src, out, onBytes: (_, __) {});
      expect(await File(out).readAsBytes(), bytes, reason: 'i=$i');
    }
  });
  test('101 · 租约独占：并发复制不共享同一块内存', () async {
    debugResetCopyBufferPool();
    debugCopyChunkBytesOverride = 64 * 1024;

    // 4 个文件并发复制（不同内容），全部完成后逐个比对内容。
    // 若 buffer 被共享且发生交错，内容会串写 —— 这里用内容比对抓它，
    // 而不是只比长度（长度对、内容错正是全局单例的风险）。
    final sources = <File>[];
    final bytesList = <List<int>>[];
    for (var i = 0; i < 4; i++) {
      final bytes = List<int>.generate(
          300 * 1024 + i * 7919, (j) => (i * 17 + j * 3) % 251);
      final f = File(p.join(workspace.path, 'lease_$i.bin'));
      await f.writeAsBytes(bytes);
      sources.add(f);
      bytesList.add(bytes);
    }

    await Future.wait(<Future<void>>[
      for (var i = 0; i < 4; i++)
        copyFileWithProgress(
            sources[i], p.join(workspace.path, 'lease_${i}_o.bin'),
            onBytes: (_, __) {}),
    ]);

    for (var i = 0; i < 4; i++) {
      expect(
          await File(p.join(workspace.path, 'lease_${i}_o.bin')).readAsBytes(),
          bytesList[i],
          reason: '第 $i 个文件内容必须逐字节一致（串写会在这里暴露）');
    }
    // 4 并发各借一块 ⇒ 至少 4 次分配（不是共享一块）
    expect(debugCopyBufferAllocCount, greaterThanOrEqualTo(4),
        reason: '并发下必须各自独占，不能共享单例');
    // 全部归还后池里应有闲置块
    expect(debugCopyBufferIdleCount, greaterThan(0), reason: '用完必须归还');
  });
  // -------------------------------------------------------------------------
  // 110 · 预分配
  // -------------------------------------------------------------------------

  test('130 · 预分配默认关闭（真机 A/B 两次都显示开着更慢）', () async {
    debugCopyChunkBytesOverride = 64 * 1024;
    // 130：本机实测开着更慢（两轮 A/B 都是），因此默认关。
    expect(kCopyPreallocateEnabled, isFalse, reason: '130：本机实测开着更慢，默认必须关');
    final big = File(p.join(workspace.path, 'pre_off.bin'));
    await big.writeAsBytes(List<int>.generate(2 * 1024 * 1024, (i) => i % 251));
    debugCopyPreallocateCount = 0;
    await copyFileWithProgress(big, p.join(workspace.path, 'pre_off_o.bin'),
        onBytes: (_, __) {});
    expect(debugCopyPreallocateCount, 0, reason: '默认构建不得 truncate');
    expect(await File(p.join(workspace.path, 'pre_off_o.bin')).length(),
        2 * 1024 * 1024,
        reason: '不预分配也必须写出完整长度');
  });

  test('110 · 开关打开时才按 ≥1 MiB 阈值预分配（保留供换设备复测）', () async {
    debugCopyChunkBytesOverride = 64 * 1024;
    debugCopyPreallocateOverride = true;
    addTearDown(() => debugCopyPreallocateOverride = null);

    // 小文件（512 KiB）：不预分配
    final small = File(p.join(workspace.path, 'pre_small.bin'));
    await small.writeAsBytes(List<int>.filled(512 * 1024, 3));
    debugCopyPreallocateCount = 0;
    await copyFileWithProgress(small, p.join(workspace.path, 'pre_small_o.bin'),
        onBytes: (_, __) {});
    expect(debugCopyPreallocateCount, 0, reason: '512 KiB < 1 MiB，不该 truncate');

    // 大文件（2 MiB）：预分配
    final big = File(p.join(workspace.path, 'pre_big.bin'));
    await big.writeAsBytes(List<int>.generate(2 * 1024 * 1024, (i) => i % 251));
    debugCopyPreallocateCount = 0;
    await copyFileWithProgress(big, p.join(workspace.path, 'pre_big_o.bin'),
        onBytes: (_, __) {});
    expect(debugCopyPreallocateCount, 1, reason: '2 MiB ≥ 1 MiB，必须预分配');
  });

  test('110 · 预分配后长度精确，不因 truncate 翻倍', () async {
    debugCopyChunkBytesOverride = 64 * 1024;
    // 这条锁的是 TwinTrack 踩过的坑：`truncate(size)` 后指针在末尾，
    // 忘了 `setPosition(0)` 会从末尾开始写 ⇒ 目标长度 = 2 × size。
    for (final sizeMb in <int>[1, 2, 3]) {
      final bytes =
          List<int>.generate(sizeMb * 1024 * 1024, (i) => (i * 7) % 251);
      final src = File(p.join(workspace.path, 'pre$sizeMb.bin'));
      await src.writeAsBytes(bytes);
      final out = p.join(workspace.path, 'pre${sizeMb}_o.bin');
      await copyFileWithProgress(src, out, onBytes: (_, __) {});
      final written = File(out);
      expect(await written.length(), sizeMb * 1024 * 1024,
          reason: '$sizeMb MiB：长度必须精确，翻倍说明 setPosition(0) 丢了');
      expect(await written.readAsBytes(), bytes, reason: '$sizeMb MiB 内容必须一致');
    }
  });

  test('110 · 预分配在 close 前不影响 fstat 校验', () async {
    debugCopyChunkBytesOverride = 64 * 1024;
    final src = File(p.join(workspace.path, 'pre_fstat.bin'));
    await src.writeAsBytes(List<int>.generate(1536 * 1024, (i) => i % 97));
    final out = p.join(workspace.path, 'pre_fstat_o.bin');
    // fstat 开启（默认）：句柄长度必须等于 written，否则会抛。
    expect(effectiveCopyFstatEnabled(), 1);
    final n = await copyFileWithProgress(src, out, onBytes: (_, __) {});
    expect(n, 1536 * 1024);
    expect(await File(out).length(), 1536 * 1024);
  });
}
