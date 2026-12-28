/// `SpeedSampler`（132/133）的纯 Dart 契约测试。
///
/// 直译 TwinTrack `test/transfer/speed_sampler_test.dart` 的核心用例，另加
/// 迁移壳新增的 [SpeedSampler.markStart]：壳拿不到"开始写第一个字节"的时刻，
/// 只能在首个带字节的上报帧补一个 0 字节基准点，否则首个增量样本跨度恒为 0。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/speed_sampler.dart';

void main() {
  group('SpeedSampler', () {
    late DateTime now;
    late SpeedSampler sampler;

    setUp(() {
      now = DateTime(2026, 10, 24, 12);
      sampler = SpeedSampler(clock: () => now);
    });

    test('空采样器速度为 0', () {
      expect(sampler.bytesPerSecond, 0);
      expect(sampler.rawBytesPerSecond, 0);
      expect(sampler.displayBytesPerSecond, 0);
    });

    test('markStart + 1 秒后 1 MiB 约为 1 MiB/s', () {
      sampler.markStart();
      now = now.add(const Duration(seconds: 1));
      sampler.add(1024 * 1024);

      expect(
        sampler.bytesPerSecond,
        closeTo(1024 * 1024, 1024 * 1024 * 0.05),
      );
    });

    test('markStart 不产生字节样本，也不触发重算', () {
      sampler.markStart();
      expect(sampler.sampleCount, 1);
      expect(sampler.bytesPerSecond, 0);
      expect(sampler.rawBytesPerSecond, 0);

      // 已有样本时再调用是 no-op（不会被重复重置时间基准）。
      now = now.add(const Duration(milliseconds: 100));
      sampler.markStart();
      expect(sampler.sampleCount, 1);
    });

    test('同一 50 ms 内多次 add 只产生一个样本', () {
      sampler.markStart();
      now = now.add(const Duration(seconds: 1));
      sampler.add(100);
      now = now.add(const Duration(milliseconds: 20));
      sampler.add(200);
      expect(sampler.sampleCount, 2);

      now = now.add(const Duration(milliseconds: 40));
      sampler.add(300);
      expect(sampler.sampleCount, 3);
    });

    test('500 ms 内不重算，rawBytesPerSecond 保持不变', () {
      sampler.markStart();
      now = now.add(const Duration(seconds: 1));
      sampler.add(1024 * 1024);
      final raw = sampler.rawBytesPerSecond;
      expect(raw, greaterThan(0));

      now = now.add(const Duration(milliseconds: 100));
      sampler.add(1024 * 1024);
      expect(sampler.rawBytesPerSecond, raw);
    });

    test('下降按 0.8/0.2 平滑，上升直接采用新值', () {
      sampler.markStart();
      now = now.add(const Duration(seconds: 1));
      sampler.add(2 * 1024 * 1024);
      expect(sampler.bytesPerSecond, closeTo(2 * 1024 * 1024, 100));

      now = now.add(const Duration(seconds: 1));
      sampler.add(1);
      // 窗口内 2 MiB + 1 B / 2 s = 1 MiB/s；下降被 20% 旧值托住。
      final declined = sampler.bytesPerSecond;
      expect(declined, greaterThan(1024 * 1024));
      expect(declined, lessThan(2 * 1024 * 1024));

      // 回升：窗口外旧样本被裁掉，500 ms 后重算直接取新值。
      now = now.add(const Duration(seconds: 2));
      sampler.add(8 * 1024 * 1024);
      expect(sampler.bytesPerSecond, greaterThan(2 * 1024 * 1024));
    });

    test('冷启动 span 小于 200 ms 时返回 0', () {
      sampler.markStart();
      now = now.add(const Duration(milliseconds: 100));
      sampler.add(1024 * 1024);
      expect(sampler.bytesPerSecond, 0);
    });

    test('reset 清空窗口与速度，下次 markStart 从零开始', () {
      sampler.markStart();
      now = now.add(const Duration(seconds: 1));
      sampler.add(1024 * 1024);
      expect(sampler.bytesPerSecond, greaterThan(0));

      sampler.reset();
      expect(sampler.sampleCount, 0);
      expect(sampler.bytesPerSecond, 0);
      expect(sampler.rawBytesPerSecond, 0);
    });
  });
}
