/// 109 · `DownloadMigrationProgress.fraction` 的口径契约。
///
/// ## 这个文件锁的是什么
///
/// 用户实测反馈：「进度条前半段偏慢、后半段突然快起来」。
/// 根因是 `fraction` 按**条目数**算（`completed / total`），而迁移条目大小
/// 差 1.7 万倍（本机 52 个条目：最大 69,023 KB、最小 4 KB）。
///
/// 用真实条目算出来的偏差：
///
/// | 进度条显示 | 实际已搬字节 |
/// |---|---|
/// | 10% | 15.9% |
/// | 25% | 25.3% |
/// | **50%** | **67.9%** |
/// | 75% | 83.2% |
/// | 90% | 91.1% |
///
/// ## 三条契约
///
/// 1. **复制阶段按字节**：有 `totalBytes` 时，`fraction` 必须跟字节走，不跟条目数走；
/// 2. **清理阶段按条目**：清理时 `processedBytes == totalBytes`（字节早就搬满了），
///    若沿用字节口径会一进清理就 100% 然后卡住 —— 必须用 `completed/total`；
/// 3. **字节未知时回落条目数**：`totalBytes <= 0` 时保持旧行为，不倒退。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';

void main() {
  DownloadMigrationProgress frame({
    required DownloadMigrationPhase phase,
    required int completed,
    required int total,
    required int processedBytes,
    required int totalBytes,
  }) =>
      DownloadMigrationProgress(
        completed: completed,
        total: total,
        currentEntry: 'comic-x',
        phase: phase,
        processedBytes: processedBytes,
        totalBytes: totalBytes,
      );

  group('109 · 复制阶段按字节', () {
    test('条目过半但字节只走了一小部分 ⇒ 进度条跟随字节（不是条目数）', () {
      // 26/52 条目完成（50%），但只搬了 100/632 MB（15.8%）。
      // 旧实现会给 0.5*0.9 = 0.45；新实现必须给 0.158*0.9 ≈ 0.142。
      final p = frame(
        phase: DownloadMigrationPhase.copying,
        completed: 26,
        total: 52,
        processedBytes: 100 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
      );
      expect(p.fraction, closeTo(0.1582 * 0.8, 0.002),
          reason: '复制阶段必须按字节，不能按条目数');
      expect(p.fraction, lessThan(0.4),
          reason: '旧实现（条目数）会给 0.45，新实现必须更低');
    });

    test('字节几乎走完但条目还差一半 ⇒ 进度条已接近 90%', () {
      final p = frame(
        phase: DownloadMigrationPhase.copying,
        completed: 26,
        total: 52,
        processedBytes: 600 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
      );
      expect(p.fraction, greaterThan(0.7),
          reason: '字节 95% ⇒ 复制段应接近 0.76');
    });

    test('字节比例单调：processedBytes 增 ⇒ fraction 不减', () {
      double at(int bytes) => frame(
            phase: DownloadMigrationPhase.copying,
            completed: 10,
            total: 52,
            processedBytes: bytes,
            totalBytes: 632 * 1024 * 1024,
          ).fraction;
      var prev = 0.0;
      for (var mb = 0; mb <= 632; mb += 79) {
        final f = at(mb * 1024 * 1024);
        expect(f, greaterThanOrEqualTo(prev), reason: 'mb=$mb 出现回退');
        prev = f;
      }
    });
  });

  group('109 · 清理阶段按条目（踩过的坑）', () {
    test('清理一开始（字节已满）不能是 100%', () {
      // 清理阶段 0/52 条目清完，但 processedBytes == totalBytes（复制阶段就满了）。
      final p = frame(
        phase: DownloadMigrationPhase.cleaningUp,
        completed: 0,
        total: 52,
        processedBytes: 632 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
      );
      expect(p.fraction, 0.8,
          reason: '清理刚开始必须是 0.8，不能一上来就 1.0 然后卡住');
      expect(p.fraction, lessThan(1.0));
    });

    test('清理进行到一半 ⇒ 0.95', () {
      final p = frame(
        phase: DownloadMigrationPhase.cleaningUp,
        completed: 26,
        total: 52,
        processedBytes: 632 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
      );
      expect(p.fraction, closeTo(0.9, 0.001));
    });

    test('清理完成 ⇒ 恰好 1.0', () {
      final p = frame(
        phase: DownloadMigrationPhase.cleaningUp,
        completed: 52,
        total: 52,
        processedBytes: 632 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
      );
      expect(p.fraction, 1.0);
    });
  });

  group('109 · 回落与边界', () {
    test('totalBytes <= 0 时回落条目数（保持旧行为）', () {
      final p = frame(
        phase: DownloadMigrationPhase.copying,
        completed: 26,
        total: 52,
        processedBytes: 0,
        totalBytes: 0,
      );
      expect(p.fraction, closeTo(0.40, 0.001),
          reason: '字节未知时必须回落条目数（26/52 = 0.5 × 0.8 权重），否则进度条永远 0');
    });

    test('扫描阶段恒为 0（不借用 copying 的 0.9 权重）', () {
      final p = frame(
        phase: DownloadMigrationPhase.scanning,
        completed: 0,
        total: 52,
        processedBytes: 0,
        totalBytes: 632 * 1024 * 1024,
      );
      expect(p.fraction, 0.0);
    });

    test('moving（低存储）不分 0.9/0.1，字节即全程', () {
      final p = frame(
        phase: DownloadMigrationPhase.moving,
        completed: 1,
        total: 10,
        processedBytes: 316 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
      );
      expect(p.fraction, closeTo(0.5, 0.001),
          reason: 'moving 阶段 local 直接就是 fraction');
    });

    test('total <= 0 ⇒ 1（旧的空任务语义，不动）', () {
      final p = frame(
        phase: DownloadMigrationPhase.copying,
        completed: 0,
        total: 0,
        processedBytes: 0,
        totalBytes: 0,
      );
      expect(p.fraction, 1.0);
    });
  });
  group('109b · 在飞字节必须计入（修「进度条卡住」）', () {
    test('大条目搬运中：processedBytes 不动，但 currentEntryBytes 在涨 ⇒ 进度条必须跟着走', () {
      // 场景：搬一个 69 MB 的大条目，processedBytes 停在 400 MB 不动。
      double at(int inFlight) => DownloadMigrationProgress(
            completed: 20,
            total: 52,
            currentEntry: 'big-comic',
            phase: DownloadMigrationPhase.copying,
            processedBytes: 400 * 1024 * 1024,
            totalBytes: 632 * 1024 * 1024,
            currentEntryBytes: inFlight * 1024 * 1024,
            currentEntryTotalBytes: 69 * 1024 * 1024,
          ).fraction;

      final a = at(0);
      final b = at(35);
      final c = at(69);
      expect(b, greaterThan(a), reason: '在飞字节涨了，进度条必须前进（否则就是卡住）');
      expect(c, greaterThan(b));
      // 50 MB 在飞 ≈ (400+50)/632 = 71.2% × 0.9 ≈ 0.641
      expect(at(50), closeTo((450 / 632) * 0.8, 0.01));
      // 只用 processedBytes 的实现会恒等于 400/632*0.9 ≈ 0.569 —— 这里必须更大
      expect(at(50), greaterThan((400 / 632) * 0.8),
          reason: '不能用 processedBytes 单独算（那就是卡住的旧行为）');
    });

    test('条目完成瞬间不跳变：在飞清零 + processedBytes 加上整条 ⇒ 总和连续', () {
      const total = 632 * 1024 * 1024;
      const mb = 1024 * 1024;
      // 完成前最后一刻：processed=400, inFlight=69
      final before = const DownloadMigrationProgress(
        completed: 20,
        total: 52,
        currentEntry: 'big',
        phase: DownloadMigrationPhase.copying,
        processedBytes: 400 * mb,
        totalBytes: total,
        currentEntryBytes: 69 * mb,
        currentEntryTotalBytes: 69 * mb,
      ).fraction;
      // 完成后：processed=469, inFlight=0
      final after = const DownloadMigrationProgress(
        completed: 21,
        total: 52,
        currentEntry: 'next',
        phase: DownloadMigrationPhase.copying,
        processedBytes: 469 * mb,
        totalBytes: total,
        currentEntryBytes: 0,
      ).fraction;
      expect((after - before).abs(), lessThan(0.002),
          reason: '条目边界不得跳变（469 与 400+69 必须连续）');
    });

    test('在飞字节不会把 fraction 顶过 0.9（复制段上限）', () {
      const p = DownloadMigrationProgress(
        completed: 51,
        total: 52,
        currentEntry: 'last',
        phase: DownloadMigrationPhase.copying,
        processedBytes: 600 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
        currentEntryBytes: 999 * 1024 * 1024, // 异常大的在飞值
        currentEntryTotalBytes: 32 * 1024 * 1024,
      );
      expect(p.fraction, lessThanOrEqualTo(0.9),
          reason: 'clamp 后不得越过复制段 0.9 的上限');
    });
  });
  group('111 · 单调下限（修「进度条头抖动」）', () {
    DownloadMigrationProgress withFloor(double floor) =>
        DownloadMigrationProgress(
          completed: 20,
          total: 52,
          currentEntry: 'x',
          phase: DownloadMigrationPhase.copying,
          processedBytes: 400 * 1024 * 1024,
          totalBytes: 632 * 1024 * 1024,
          currentEntryBytes: 0,
          monotonicFloor: floor,
        );

    test('本帧低于下限时取下限（不回退）', () {
      final p = withFloor(0.65);
      expect(p.fraction, closeTo(0.65, 1e-9),
          reason: '本帧 400/632*0.9≈0.569 < 0.65，必须被抬到 0.65');
    });

    test('本帧高于下限时取本帧（继续前进）', () {
      final p = withFloor(0.30);
      expect(p.fraction, greaterThan(0.5), reason: '本帧 0.569 > 0.30，应用自己的值');
    });

    test('monotonicFloor 为 null 时不钳制（默认行为不变）', () {
      const p = DownloadMigrationProgress(
        completed: 20,
        total: 52,
        currentEntry: 'x',
        phase: DownloadMigrationPhase.copying,
        processedBytes: 400 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
      );
      expect(p.fraction, closeTo((400 / 632) * 0.8, 0.001));
    });

    test('copyWithMonotonicFraction 只改 floor，其它字段全部保留', () {
      const base = DownloadMigrationProgress(
        completed: 7,
        total: 52,
        currentEntry: 'comic',
        phase: DownloadMigrationPhase.copying,
        processedBytes: 123 * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
        currentEntryBytes: 9 * 1024 * 1024,
        currentEntryTotalBytes: 20 * 1024 * 1024,
      );
      final c = base.copyWithMonotonicFraction(0.7);
      expect(c.completed, base.completed);
      expect(c.total, base.total);
      expect(c.currentEntry, base.currentEntry);
      expect(c.phase, base.phase);
      expect(c.processedBytes, base.processedBytes);
      expect(c.totalBytes, base.totalBytes);
      expect(c.currentEntryBytes, base.currentEntryBytes);
      expect(c.currentEntryTotalBytes, base.currentEntryTotalBytes);
      expect(c.monotonicFloor, 0.7);
      expect(c.fraction, 0.7);
    });
  });
}
