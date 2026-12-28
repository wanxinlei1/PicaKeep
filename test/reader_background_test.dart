/// 059 · 阅读器背景色（`settings[81]`）纯函数矩阵。
///
/// 只测 `lib/foundation/reader_background.dart`：解析/编码/归一化/主题解析。
/// 三条持久化路径见 `reader_background_settings_test.dart`，
/// Widget/入口见 `reader_background_workflow_test.dart`。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/reader_background.dart';

void main() {
  final light = ColorScheme.fromSeed(seedColor: Colors.purple);
  final dark =
      ColorScheme.fromSeed(seedColor: Colors.purple, brightness: Brightness.dark);

  ReaderBackgroundSetting parse(String? raw) =>
      ReaderBackgroundSetting.parse(raw);

  group('parse / encode', () {
    test('默认/缺失/空串 → 跟随深色（2）', () {
      for (final raw in <String?>[null, '']) {
        final setting = parse(raw);
        expect(setting.mode, ReaderBackgroundMode.followDark, reason: '$raw');
        expect(setting.customColor, isNull, reason: '$raw');
        expect(setting.encode(), '2', reason: '$raw');
      }
    });

    test('五种合法档位', () {
      expect(parse('0').mode, ReaderBackgroundMode.white);
      expect(parse('1').mode, ReaderBackgroundMode.black);
      expect(parse('2').mode, ReaderBackgroundMode.followDark);
      expect(parse('3').mode, ReaderBackgroundMode.theme);
      final custom = parse('4');
      expect(custom.mode, ReaderBackgroundMode.custom);
      expect(custom.customColor, isNull, reason: '无后缀的自定义档没有颜色');
      for (final raw in ['0', '1', '2', '3', '4']) {
        expect(parse(raw).encode(), raw);
      }
    });

    test('未知 mode token 回落跟随深色，并丢弃颜色后缀', () {
      for (final raw in [
        '9',
        'white',
        ' 1',
        '01',
        'unknown',
        '9:#AABBCC',
        'follow-dark',
      ]) {
        final setting = parse(raw);
        expect(setting.mode, ReaderBackgroundMode.followDark, reason: raw);
        expect(setting.customColor, isNull, reason: raw);
        expect(setting.encode(), '2', reason: raw);
      }
    });

    test('合法 mode + 合法颜色：大小写归一，即使 mode 不是 custom 也保留', () {
      final lower = parse('4:#aabbcc');
      expect(lower.mode, ReaderBackgroundMode.custom);
      expect(lower.customColor, const Color(0xFFAABBCC));
      expect(lower.encode(), '4:#AABBCC');

      final whiteWithMemory = parse('0:#aabbcc');
      expect(whiteWithMemory.mode, ReaderBackgroundMode.white);
      expect(whiteWithMemory.customColor, const Color(0xFFAABBCC));
      expect(whiteWithMemory.encode(), '0:#AABBCC');

      for (final token in ['1', '2', '3']) {
        expect(parse('$token:#112233').encode(), '$token:#112233');
      }
    });

    test('合法 mode + 非法颜色：保留 mode，颜色置空', () {
      for (final raw in [
        '4:#AARRGGBB', // 8 位 ARGB，不接受
        '4:#ABC', // 3 位缩写，不接受
        '4:#GGHHII', // 非十六进制
        '4:red', // 命名色，不接受
        '4:#AABBCCDD',
        '4:#AABBCC ',
        '4:#112233:extra',
      ]) {
        final setting = parse(raw);
        expect(setting.mode, isNot(ReaderBackgroundMode.followDark),
            reason: '合法 mode 不应因颜色非法被丢弃：$raw');
        expect(setting.customColor, isNull, reason: raw);
      }
      expect(parse('4:#GGHHII').mode, ReaderBackgroundMode.custom);
      expect(parse('4:#GGHHII').encode(), '4');
    });

    test('withMode 保留颜色后缀，切回自定义不丢色', () {
      final setting = parse('4:#AABBCC');
      final asWhite = setting.withMode(ReaderBackgroundMode.white);
      expect(asWhite.mode, ReaderBackgroundMode.white);
      expect(asWhite.customColor, const Color(0xFFAABBCC));
      expect(asWhite.encode(), '0:#AABBCC');
      final back = asWhite.withMode(ReaderBackgroundMode.custom);
      expect(back.encode(), '4:#AABBCC');
    });

    test('normalize 幂等，短值/脏值落 2，旧 0/1 不迁移', () {
      final inputs = <String?>[
        null,
        '',
        '0',
        '1',
        '2',
        '3',
        '4',
        '4:#aabbcc',
        '0:#aabbcc',
        '9',
        '4:#GGHHII',
        ' 1',
        '01',
      ];
      for (final raw in inputs) {
        final once = normalizeReaderBackgroundSetting(raw);
        expect(normalizeReaderBackgroundSetting(once), once, reason: '$raw');
      }
      expect(normalizeReaderBackgroundSetting(null), '2');
      expect(normalizeReaderBackgroundSetting(''), '2');
      expect(normalizeReaderBackgroundSetting('9'), '2');
      expect(normalizeReaderBackgroundSetting('0'), '0',
          reason: '旧用户 0 必须原样保留（白），不得迁移成 2');
      expect(normalizeReaderBackgroundSetting('1'), '1',
          reason: '旧用户 1 必须原样保留（黑），不得迁移成 2');
      expect(normalizeReaderBackgroundSetting('4:#aabbcc'), '4:#AABBCC');
    });
  });

  group('resolve', () {
    test('白：纯白背景 + 黑色前景 + 白色描边', () {
      final theme = resolveReaderBackgroundTheme(
          setting: parse('0'), colorScheme: light);
      expect(theme.background, Colors.white);
      expect(theme.foreground, Colors.black);
      expect(theme.outline, Colors.white);
      expect(theme.isDark, isFalse);
    });

    test('黑：纯黑背景 + 白色前景 + 黑色描边', () {
      final theme = resolveReaderBackgroundTheme(
          setting: parse('1'), colorScheme: light);
      expect(theme.background, Colors.black);
      expect(theme.foreground, Colors.white);
      expect(theme.outline, Colors.black);
      expect(theme.isDark, isTrue);
    });

    test('跟随深色：浅色主题纯白、深色主题纯黑（不是 surface）', () {
      final lightTheme = resolveReaderBackgroundTheme(
          setting: parse('2'), colorScheme: light);
      expect(lightTheme.background, Colors.white);
      expect(lightTheme.foreground, Colors.black);
      expect(lightTheme.outline, Colors.white);
      expect(lightTheme.isDark, isFalse);
      expect(lightTheme.background, isNot(light.surface));

      final darkTheme = resolveReaderBackgroundTheme(
          setting: parse('2'), colorScheme: dark);
      expect(darkTheme.background, Colors.black);
      expect(darkTheme.foreground, Colors.white);
      expect(darkTheme.outline, Colors.black);
      expect(darkTheme.isDark, isTrue);
      expect(darkTheme.background, isNot(dark.surface));
    });

    test('主题色：浅色 primaryContainer + onPrimaryContainer；深色纯黑', () {
      final lightTheme = resolveReaderBackgroundTheme(
          setting: parse('3'), colorScheme: light);
      expect(lightTheme.background, light.primaryContainer);
      expect(lightTheme.foreground, light.onPrimaryContainer);
      expect(lightTheme.isDark, isFalse);
      expect(lightTheme.background, isNot(light.primary));

      final darkTheme = resolveReaderBackgroundTheme(
          setting: parse('3'), colorScheme: dark);
      expect(darkTheme.background, Colors.black,
          reason: '用户裁决：主题色在深色主题下必须纯黑，不得继续用 primaryContainer');
      expect(darkTheme.foreground, Colors.white);
      expect(darkTheme.outline, Colors.black);
      expect(darkTheme.isDark, isTrue);
      expect(darkTheme.background, isNot(dark.primaryContainer));
    });

    test('主题色：浅色 ColorScheme + 深色 primaryContainer 时 isDark 按实际背景估算',
        () {
      // ColorScheme.brightness 是 light，但 primaryContainer 可以被主题/动态色
      // 定义成深色。系统栏/WindowFrame 依赖 isDark，不能硬编码 false。
      final lightWithDarkContainer = light.copyWith(
        primaryContainer: const Color(0xFF101820),
        onPrimaryContainer: Colors.white,
      );
      final theme = resolveReaderBackgroundTheme(
          setting: parse('3'), colorScheme: lightWithDarkContainer);
      expect(theme.background, const Color(0xFF101820));
      expect(theme.foreground, Colors.white);
      expect(theme.isDark, isTrue);
    });

    test('自定义：颜色/默认色 + 自动黑或白前景', () {
      final darkCustom = resolveReaderBackgroundTheme(
          setting: parse('4:#112233'), colorScheme: light);
      expect(darkCustom.background, const Color(0xFF112233));
      expect(darkCustom.foreground, Colors.white);
      expect(darkCustom.outline, Colors.black);
      expect(darkCustom.isDark, isTrue);

      final lightCustom = resolveReaderBackgroundTheme(
          setting: parse('4:#F5F5F5'), colorScheme: dark);
      expect(lightCustom.background, const Color(0xFFF5F5F5));
      expect(lightCustom.foreground, Colors.black);
      expect(lightCustom.outline, Colors.white);
      expect(lightCustom.isDark, isFalse);

      final noColor = resolveReaderBackgroundTheme(
          setting: parse('4'), colorScheme: light);
      expect(noColor.background, kDefaultCustomReaderBackground);
    });

    test('白档带颜色后缀时背景仍是白（后缀只是记忆）', () {
      final theme = resolveReaderBackgroundTheme(
          setting: parse('0:#AABBCC'), colorScheme: light);
      expect(theme.background, Colors.white);
      expect(theme.foreground, Colors.black);
    });

    test('版本通知器自增', () {
      final before = readerBackgroundVersion.value;
      notifyReaderBackgroundChanged();
      expect(readerBackgroundVersion.value, before + 1);
    });
  });
}
