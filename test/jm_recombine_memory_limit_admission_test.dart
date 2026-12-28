/// 056 · JM 图片重组内存上限：准入算术、调度器预算与拒绝文案（纯逻辑）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/foundation/image_loader/jm_image_recombine.dart';
import 'package:picakeep/foundation/image_pipeline/jm_recombine_schedule_policy.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/log.dart';

/// 轮询等待条件成立（真正的解码需要真实事件循环，不能只 pump 微任务）。
Future<void> _untilCount(bool Function() ready) async {
  for (var attempt = 0; attempt < 2000 && !ready(); attempt++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(ready(), isTrue, reason: '等待条件未在超时前成立');
}

Uint8List _smallPng() {
  final image = img.Image(width: 8, height: 20, numChannels: 4);
  for (var y = 0; y < image.height; y++) {
    for (var x = 0; x < image.width; x++) {
      image.setPixelRgba(x, y, y * 10, x * 20, 50, 255);
    }
  }
  return img.encodePng(image);
}

void main() {
  const encoded = 1939432;

  test('128 档与 053 完全一致：3000x3600 下载 124,881,872 / 阅读 134,117,464', () {
    expect(
        JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 3000,
            height: 3600,
            encoding: JmDownloadImageEncoding.losslessPng,
            fileOutput: true),
        124881872);
    expect(
        JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 3000,
            height: 3600,
            encoding: JmDownloadImageEncoding.legacyJpeg,
            fileOutput: true),
        124881872);
    expect(
        JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 3000,
            height: 3600,
            encoding: JmDownloadImageEncoding.losslessPng,
            fileOutput: false),
        134117464);
    // 不传 ceilingBytes 的默认路径与 053 的精确断言逐字节一致。
    expect(JmRecombineLimits.defaultWorkingBytes, 128 << 20);
    expect(JmRecombineLimits.maximumWorkingBytes, 128 << 20);
  });

  test('192 档：4000x4000 下载与阅读都通过，估算按 053 的 deflateBound/scratch 校准', () {
    const ceiling = 192 << 20;
    expect(
        JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 4000,
            height: 4000,
            encoding: JmDownloadImageEncoding.losslessPng,
            fileOutput: true,
            ceilingBytes: ceiling),
        166481872);
    // 196,536,016 = 2E + 8P + PNG deflateBound 容量 64,035,326
    // + scratch 621,826。计划草案的 192,642,500 + 2E 比 053 最终代码少
    // 14,652：053 按 zlib deflateBound（含 >>12/>>14/>>25 与 12B/64KiB
    // IDAT 开销）以及 2*(4W+1)+64KiB+512KiB scratch 精算，不是"表内常数"。
    // 3000×3600 的 134,117,464 与计划 134,107,575 相差 9,889 同理。
    expect(
        JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 4000,
            height: 4000,
            encoding: JmDownloadImageEncoding.losslessPng,
            fileOutput: false,
            ceilingBytes: ceiling),
        196536016);
    expect(
        () => JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 5000,
            height: 5000,
            fileOutput: true,
            ceilingBytes: ceiling),
        throwsA(isA<JmRecombineLimit>()
            .having((e) => e.reason, 'reason', 'jm-recombine-budget')
            .having((e) => e.maximumWorkingBytes, 'ceiling', ceiling)));
  });

  test('256 档：5000x5000 下载通过而阅读仍拒；6000x6000 全拒', () {
    const ceiling = 256 << 20;
    expect(
        JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 5000,
            height: 5000,
            encoding: JmDownloadImageEncoding.losslessPng,
            fileOutput: true,
            ceilingBytes: ceiling),
        254927440);
    // 阅读 PNG 走 12 B/px 口径：300,660,845 + 2E 仍超 256 MiB，
    // 这是设计内结果，不是 bug；下载成功不代表阅读也能拼。
    expect(
        () => JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 5000,
            height: 5000,
            encoding: JmDownloadImageEncoding.losslessPng,
            fileOutput: false,
            ceilingBytes: ceiling),
        throwsA(isA<JmRecombineLimit>()
            .having((e) => e.reason, 'reason', 'jm-recombine-budget')
            .having((e) => e.limitStage, 'limitStage', 'encode')));
    expect(
        () => JmRecombineLimits.admit(
            encodedBytes: encoded,
            width: 6000,
            height: 6000,
            fileOutput: true,
            ceilingBytes: ceiling),
        throwsA(isA<JmRecombineLimit>()
            .having((e) => e.limitStage, 'limitStage', 'decode')));
  });

  test('64 MiB 压缩输入上限与工作内存上限分开：input 阶段不可用调高内存解决', () {
    expect(
        () => JmRecombineLimits.admitEncodedBytes((64 << 20) + 1,
            ceilingBytes: 256 << 20),
        throwsA(isA<JmRecombineLimit>()
            .having((e) => e.reason, 'reason', 'jm-recombine-budget')
            .having((e) => e.limitStage, 'limitStage', 'input')));
    // 输入刚好 64 MiB 时是工作内存超限（decode），不是 input 阶段。
    expect(
        () => JmRecombineLimits.admitEncodedBytes(64 << 20),
        throwsA(isA<JmRecombineLimit>()
            .having((e) => e.limitStage, 'limitStage', 'decode')
            .having((e) => e.maximumWorkingBytes, 'ceiling', 128 << 20)));
  });

  test('JmRecombineLimit 的 maximumWorkingBytes 返回本次实际上限', () {
    const defaultLimit = JmRecombineLimit('jm-recombine-budget',
        encodedBytes: 12, estimatedWorkingBytes: 14424);
    expect(defaultLimit.maximumWorkingBytes, 128 << 20);
    for (final limit in JmRecombineMemoryLimit.values) {
      final refusal = JmRecombineLimit('jm-recombine-budget',
          encodedBytes: 12,
          estimatedWorkingBytes: 14424,
          ceilingBytes: limit.bytes);
      expect(refusal.maximumWorkingBytes, limit.bytes);
    }
  });

  test('文案：128/192 指路设置，256 提示已到上限，input/其他 reason 不指路', () {
    const path = '设置 → 下载 → 禁漫 (jm) 网络 → JM 图片重组内存上限';
    const at128 = JmRecombineLimit('jm-recombine-budget',
        encodedBytes: 12, limitStage: 'decode');
    expect(at128.message, contains('当前上限 128 MiB'));
    expect(at128.message, contains(path));

    const at192 = JmRecombineLimit('jm-recombine-budget',
        encodedBytes: 12, limitStage: 'decode', ceilingBytes: 192 << 20);
    expect(at192.message, contains('当前上限 192 MiB'));
    expect(at192.message, contains(path));

    const at256 = JmRecombineLimit('jm-recombine-budget',
        encodedBytes: 12, limitStage: 'decode', ceilingBytes: 256 << 20);
    expect(at256.message, contains('已到上限 256 MiB'));
    expect(at256.message, isNot(contains('调高')));

    const input = JmRecombineLimit('jm-recombine-budget',
        encodedBytes: 64 << 20, limitStage: 'input', ceilingBytes: 192 << 20);
    expect(input.message, contains('压缩输入超过 64 MiB 上限'));
    expect(input.message, isNot(contains('调高')));
    expect(input.message, isNot(contains(path)));
    expect(input.message, contains('原文件未修改'));

    for (final reason in [
      'jm-recombine-output-budget',
      'jm-recombine-animation',
      'jm-recombine-jpeg-dimensions',
    ]) {
      final limit = JmRecombineLimit(reason,
          encodedBytes: 12, limitStage: 'encode', ceilingBytes: 192 << 20);
      expect(limit.message, isNot(contains(path)), reason: reason);
      expect(limit.message, isNot(contains('调高')), reason: reason);
    }
    // 既有文案关键字不能丢。
    expect(at128.message, contains('重组超出安全内存预算'));
    expect(at128.message, contains('原文件未修改'));
    expect(at128.message, isNot(contains('切换')));
  });

  test('JSON：默认 128 路径不新增键；非默认额外输出 ceilingBytes', () {
    const defaultLimit = JmRecombineLimit('jm-recombine-budget',
        encodedBytes: 12,
        width: 20,
        height: 30,
        estimatedWorkingBytes: 14424,
        limitStage: 'decode');
    final defaultJson = defaultLimit.toString();
    expect(defaultJson, contains('"maximumWorkingBytes":134217728'));
    expect(defaultJson, isNot(contains('ceilingBytes')));

    const at192 = JmRecombineLimit('jm-recombine-budget',
        encodedBytes: 12,
        estimatedWorkingBytes: 14424,
        limitStage: 'decode',
        ceilingBytes: 192 << 20);
    expect(at192.toString(), contains('"maximumWorkingBytes":201326592'));
    expect(at192.toString(), contains('"ceilingBytes":201326592'));
  });

  test('调度器预算按策略折算（默认 768 MiB），三档提交都不被 ImageWorkBudgetExceeded 拒绝',
      () async {
    // 原生可用内存不可用时，调度器预算 = max(策略档位, 并发上限 × 单张额度)；
    // 默认策略是 768 MiB 档 / 3 路并发，两者恰好相等。
    JmRecombine.resetScheduleForTesting();
    expect(JmRecombine.memoryBudgetBytesForTesting, 768 << 20);
    expect(JmRecombine.maxConcurrentForTesting, 2,
        reason: '原生不可用 ⇒ 并发退回 min(maxConcurrent, 2)');
    final png = _smallPng();
    for (final limit in JmRecombineMemoryLimit.values) {
      final stages = <(JmRecombineStage, int)>[];
      JmRecombine.stageHookForTesting = (stage, estimate) async {
        stages.add((stage, estimate));
      };
      try {
        final result = await JmRecombine.recombine(png,
            epsId: '220981',
            scrambleId: kJmScrambleId,
            pictureName: 'tier-${limit.mib}',
            originalExtension: '.png',
            maximumWorkingBytes: limit.bytes);
        expect(result.bytes, isNotEmpty);
      } finally {
        JmRecombine.stageHookForTesting = null;
      }
      expect(stages.map((e) => e.$1), [
        JmRecombineStage.queued,
        JmRecombineStage.decoding,
        JmRecombineStage.encoding,
        JmRecombineStage.completed,
      ]);
      expect(stages.first.$2, limit.bytes, reason: 'queued 阶段必须暴露所选档位');
      for (final entry in stages.skip(1)) {
        expect(entry.$2, greaterThan(0));
        expect(entry.$2, lessThanOrEqualTo(limit.bytes));
      }
    }
  });

  test('固定 3 路时并发由策略决定，低预算不会把已选并发抬高', () async {
    // 固定模式的并发就是用户选的数（再受可用内存夹取），预算至少按
    // 「并发 × 单张额度」给，否则调度器会在预算上静默少开。
    JmRecombine.resetScheduleForTesting();
    JmRecombine.availableMemoryBytesForTesting = 8 << 30;
    JmRecombine.applySchedulePolicy(const JmRecombineSchedulePolicy(
        mode: JmRecombineScheduleMode.fixed,
        maxConcurrent: 3,
        memoryBudgetMib: 256));
    expect(JmRecombine.maxConcurrentForTesting, 3);
    // 固定模式预算 = max(档位, 并发 × 单张额度) = 3 × 128 MiB；否则调度器会在
    // 用户填的 256 MiB 上静默只开 2 路。
    expect(JmRecombine.memoryBudgetBytesForTesting, 3 * (128 << 20));
    final png = _smallPng();
    final releases = [Completer<void>(), Completer<void>()];
    var entered = 0;
    JmRecombine.stageHookForTesting = (stage, estimate) async {
      if (stage == JmRecombineStage.decoding && entered < 2) {
        final ordinal = entered++;
        await releases[ordinal].future;
      }
    };
    try {
      final first = JmRecombine.recombine(png,
          epsId: '220981',
          scrambleId: kJmScrambleId,
          pictureName: 'budget-first',
          originalExtension: '.png');
      final second = JmRecombine.recombine(png,
          epsId: '220981',
          scrambleId: kJmScrambleId,
          pictureName: 'budget-second',
          originalExtension: '.png');
      await _untilCount(() => entered == 2);
      expect(JmRecombine.activeCountForTesting, 2);
      releases[0].complete();
      releases[1].complete();
      await Future.wait([first, second]);
      expect(JmRecombine.activeCountForTesting, 0);
    } finally {
      JmRecombine.stageHookForTesting = null;
      for (final release in releases) {
        if (!release.isCompleted) release.complete();
      }
      JmRecombine.resetScheduleForTesting();
    }
  });

  test('智能模式在可用内存吃紧时把并发降到 1，第三页排队', () async {
    // 可用 512 MiB ⇒ reserve = 256 MiB + 128 MiB = 384 MiB，
    // budget = min(768 MiB, 512-384 = 128 MiB) = 128 MiB ⇒ 只装得下 1 张。
    JmRecombine.resetScheduleForTesting();
    JmRecombine.availableMemoryBytesForTesting = 512 << 20;
    // 策略与默认值相同 ⇒ `applySchedulePolicy` 的幂等保护会跳过重建，
    // 这里必须显式重建，新的可用内存读数才会生效。
    JmRecombine.rebuildSchedulerForTesting();
    expect(JmRecombine.maxConcurrentForTesting, 1);
    expect(JmRecombine.memoryBudgetBytesForTesting, 128 << 20);
    final png = _smallPng();
    final held = Completer<void>();
    var decoding = 0;
    JmRecombine.stageHookForTesting = (stage, estimate) async {
      if (stage == JmRecombineStage.decoding && decoding++ == 0) {
        await held.future;
      }
    };
    try {
      final first = JmRecombine.recombine(png,
          epsId: '220981',
          scrambleId: kJmScrambleId,
          pictureName: 'lowmem-first',
          originalExtension: '.png');
      await _untilCount(() => decoding == 1);
      final second = JmRecombine.recombine(png,
          epsId: '220981',
          scrambleId: kJmScrambleId,
          pictureName: 'lowmem-second',
          originalExtension: '.png');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(JmRecombine.activeCountForTesting, 1,
          reason: '智能模式按可用内存应降到 1 路');
      expect(decoding, 1);
      held.complete();
      await Future.wait([first, second]);
      expect(decoding, 2);
    } finally {
      JmRecombine.stageHookForTesting = null;
      if (!held.isCompleted) held.complete();
      JmRecombine.resetScheduleForTesting();
    }
  });

  test('recombineToFile 接收所选上限，JmRecombineMemory 日志记录同一 ceiling', () async {
    final directory =
        await Directory.systemTemp.createTemp('jm_file_ceiling_056_');
    addTearDown(() => directory.delete(recursive: true));
    final stages = <(JmRecombineStage, int)>[];
    JmRecombine.stageHookForTesting = (stage, estimate) async {
      stages.add((stage, estimate));
    };
    final savedLogging = LogManager.recordingEnabled;
    LogManager.recordingEnabled = true;
    LogManager.clear();
    try {
      final result = await JmRecombine.recombineToFile(
        _smallPng(),
        epsId: '220981',
        scrambleId: kJmScrambleId,
        pictureName: 'file-ceiling',
        originalExtension: '.png',
        stagingPath: '${directory.path}/page.part',
        maximumWorkingBytes: 192 << 20,
      );
      expect(result.length, greaterThan(0));
      expect(await File('${directory.path}/page.part').length(), result.length);
      expect(stages.first, (JmRecombineStage.queued, 192 << 20));
      final memoryLogs = LogManager.logs
          .where((log) => log.title == 'JmRecombineMemory')
          .toList();
      expect(memoryLogs, hasLength(1));
      final payload = jsonDecode(memoryLogs.single.content) as Map;
      expect(payload['completed'], isTrue);
      expect(payload['ceiling'], 192 << 20);
      expect(payload['estimate'], greaterThan(0));
    } finally {
      JmRecombine.stageHookForTesting = null;
      LogManager.recordingEnabled = savedLogging;
      LogManager.clear();
    }
  });
}
