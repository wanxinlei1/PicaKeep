/// 093 并发标定：`PICA_MIGRATION_CONCURRENCY` 构建期 seam 的解析与优先级。
///
/// 为什么单独一个文件：并发数是**实验档位**，它的语义（0/负数/超范围怎么办、
/// 哪个覆盖优先、日志什么时候才长出来）与迁移的数据安全用例没有关系，混在
/// `download_directory_migration_test.dart` 里会被几百个文件系统用例淹掉。
///
/// 关键约束：这些用例**不能**依赖宿主平台。Windows 测试机上 `Platform.isAndroid`
/// 恒 false，直接调 `debugMigrationConcurrencyFor` 断言"Android 返回 1"只会走进
/// 一个 `if (Platform.isAndroid) { ... } return; }` 的空分支 —— 那是假绿。
/// 所以平台作为参数传给 [resolveMigrationConcurrency]。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugMigrationConcurrencyOverride = 0;
    debugResetRenameDiagnostics();
  });

  tearDown(() {
    debugMigrationConcurrencyOverride = 0;
    debugResetRenameDiagnostics();
  });

  group('093：并发解析优先级与平台默认', () {
    test('未覆盖时 Android 恒 4，与条目数无关', () {
      // 2026-10-25 并发标定（093）：Android 默认由 1 翻为 4。
      // 真机 A/B（1070 文件 / 602.86 MiB / profile AOT）：
      //   copy 墙钟 1→17,002 / 2→13,018 / 4→9,711 ms，三档区间不重叠，4 并发 −42.9%。
      // 原先「恒 1」的依据（FUSE 下 EXDEV 回退互抢 IO）只对 **move** 路径成立；
      // copy 路径全程不 rename，那条顾虑不适用。
      for (final entries in <int>[0, 1, 49, 50, 100, 500, 501, 100000]) {
        expect(
          resolveMigrationConcurrency(
            entries: entries,
            isAndroid: true,
            debugOverride: 0,
            buildOverride: 0,
          ),
          4,
          reason: 'Android 默认必须恒 4（条目数 $entries）',
        );
      }
    });

    test('未覆盖时桌面仍按条目数自适应（证明不是把默认一起改坏了）', () {
      int desktop(int entries) => resolveMigrationConcurrency(
            entries: entries,
            isAndroid: false,
            debugOverride: 0,
            buildOverride: 0,
          );
      expect(desktop(0), 1);
      expect(desktop(49), 1);
      expect(desktop(50), 2);
      expect(desktop(500), 2);
      expect(desktop(501), 4);
      expect(desktop(100000), 4);
    });

    test('构建期 define=1/2/4 覆盖 Android 的默认 1', () {
      for (final build in <int>[1, 2, 4]) {
        expect(
          resolveMigrationConcurrency(
            entries: 53,
            isAndroid: true,
            debugOverride: 0,
            buildOverride: build,
          ),
          build,
          reason: 'define=$build 必须原样生效',
        );
      }
    });

    test('单测覆盖优先于构建期覆盖（0 = 未设置）', () {
      debugMigrationConcurrencyOverride = 2;
      expect(
        resolveMigrationConcurrency(
          entries: 53,
          isAndroid: true,
          debugOverride: debugMigrationConcurrencyOverride,
          buildOverride: 4,
        ),
        2,
        reason: 'debug 覆盖 > 构建期 define',
      );
      debugMigrationConcurrencyOverride = 0;
      expect(
        resolveMigrationConcurrency(
          entries: 53,
          isAndroid: true,
          debugOverride: 0,
          buildOverride: 4,
        ),
        4,
        reason: 'debug 覆盖清零后回落到构建期 define',
      );
    });

    test('单测覆盖超出 1..8 时被 clamp（内存 seam 不产生 0/巨量 worker）', () {
      expect(
        resolveMigrationConcurrency(
          entries: 53,
          isAndroid: true,
          debugOverride: 99,
          buildOverride: 0,
        ),
        kMigrationConcurrencyMax,
      );
      expect(
        resolveMigrationConcurrency(
          entries: 53,
          isAndroid: true,
          debugOverride: -3,
          buildOverride: 0,
        ),
        4,
        reason: '负数视为未设置 ⇒ 走 Android 默认 4',
      );
    });

    test('debugMigrationConcurrencyForPlatform 与 debugMigrationConcurrencyFor 同源', () {
      expect(debugMigrationConcurrencyOverride, 0);
      expect(
        debugMigrationConcurrencyForPlatform(53, isAndroid: true),
        4,
      );
      // 与既有入口必须给出同一个答案，否则两者会各自漂移。
      final entries = Platform.isAndroid ? 53 : 120;
      expect(
        debugMigrationConcurrencyFor(entries),
        debugMigrationConcurrencyForPlatform(
          entries,
          isAndroid: Platform.isAndroid,
        ),
      );
    });
  });

  group('093：构建期 define 的解析（非法值回落默认）', () {
    test('未传 / 空串 / 空白 ⇒ 0（未覆盖）', () {
      expect(debugParseMigrationConcurrencyDefine(null), 0);
      expect(debugParseMigrationConcurrencyDefine(''), 0);
      expect(debugParseMigrationConcurrencyDefine('   '), 0);
    });

    test('0 与负数 ⇒ 0（"关闭覆盖"，不是"零并发"）', () {
      expect(debugParseMigrationConcurrencyDefine('0'), 0);
      expect(debugParseMigrationConcurrencyDefine('-1'), 0);
      expect(debugParseMigrationConcurrencyDefine('-8'), 0);
      expect(debugParseMigrationConcurrencyDefine('-9999'), 0);
    });

    test('超范围（> 8）⇒ 0，不 clamp 成 8', () {
      expect(debugParseMigrationConcurrencyDefine('9'), 0);
      expect(debugParseMigrationConcurrencyDefine('16'), 0);
      expect(debugParseMigrationConcurrencyDefine('99999'), 0);
      expect(
        debugParseMigrationConcurrencyDefine('9'),
        isNot(kMigrationConcurrencyMax),
        reason: '超范围必须回落未覆盖，不能悄悄记成有效档位',
      );
    });

    test('非数字 / 半截数字 ⇒ 0', () {
      expect(debugParseMigrationConcurrencyDefine('abc'), 0);
      expect(debugParseMigrationConcurrencyDefine('2x'), 0);
      expect(debugParseMigrationConcurrencyDefine('1.5'), 0);
      expect(debugParseMigrationConcurrencyDefine('0x4'), 0);
    });

    test('合法 1..8 全部原样解析，边界 1 与 8 都算有效', () {
      for (var i = kMigrationConcurrencyMin;
          i <= kMigrationConcurrencyMax;
          i++) {
        expect(debugParseMigrationConcurrencyDefine('$i'), i);
      }
      expect(debugParseMigrationConcurrencyDefine(' 4 '), 4,
          reason: '前后空白应被 trim 掉');
      expect(kMigrationConcurrencyMin, 1);
      expect(kMigrationConcurrencyMax, 8);
    });
  });

  group('093：实验日志后缀', () {
    test('未覆盖（0）时后缀为空串 ⇒ 结束行逐字不变', () {
      expect(formatMigrationConcurrencyExperimentSuffix(0), '');
      expect(migrationConcurrencyExperimentSuffix, '',
          reason: '测试构建未传 PICA_MIGRATION_CONCURRENCY，必须为空');
      expect(
        downloadRenameDiagnostics.summary.contains('实验覆盖'),
        isFalse,
        reason: '常规构建的 summary 不得出现实验字段',
      );
      expect(downloadRenameDiagnostics.summary.contains(' conc='), isFalse);
    });

    test('覆盖生效时后缀含 conc=<n>（实验覆盖）', () {
      for (final value in <int>[1, 2, 4, 8]) {
        expect(
          formatMigrationConcurrencyExperimentSuffix(value),
          ' conc=$value（实验覆盖）',
        );
      }
    });
  });
}
