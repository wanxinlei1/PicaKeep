/// 059 · 阅读器背景色（`settings[81]`）：纯定义 + 纯函数 + 变更广播。
///
/// 复用原项目 PicaComic 的「使用深色背景」槽位（`settings[81]`），把布尔
/// 语义扩展为五档，**不新增设置索引**：
/// * `'0'` 白（旧值，保留）；
/// * `'1'` 黑（旧值，保留）；
/// * `'2'` 跟随深色（新默认：应用浅色纯白 / 深色纯黑）；
/// * `'3'` 主题色（浅色 `primaryContainer` / 深色纯黑）；
/// * `'4'` 自定义纯色（无色时回落 [kDefaultCustomReaderBackground]）。
///
/// 自定义颜色以**同一键内的可选后缀** `:#RRGGBB` 保存（如 `'4:#AABBCC'`）；
/// 白/黑/跟随/主题色档也可以带后缀，切回自定义时不丢色。
///
/// 本文件刻意不 import `base.dart` / 网络 / 阅读器（避免 foundation↔base 环）：
/// 调用方传 `appdata.settings[readerBackgroundSettingIndex]`，三条归一化路径
/// （`readSettings` / `updateSettings` / `readDataFromJson`）共用
/// [normalizeReaderBackgroundSetting]。
library;

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/material.dart'
    show Brightness, Color, ColorScheme, Colors, ThemeData;

/// 阅读器背景设置在 `settings` 数组中的下标（复用原项目 81，不新增索引）。
const int readerBackgroundSettingIndex = 81;

/// 自定义档没有颜色后缀时的回落色（深灰，不是纯黑；纯黑请选「黑色」档）。
const Color kDefaultCustomReaderBackground = Color(0xFF202124);

/// 五档背景模式。枚举顺序与存储 token 无关，token 见 [_modeTokens]。
enum ReaderBackgroundMode { white, black, followDark, theme, custom }

const Map<ReaderBackgroundMode, String> _modeTokens =
    <ReaderBackgroundMode, String>{
  ReaderBackgroundMode.white: '0',
  ReaderBackgroundMode.black: '1',
  ReaderBackgroundMode.followDark: '2',
  ReaderBackgroundMode.theme: '3',
  ReaderBackgroundMode.custom: '4',
};

/// 解析后的设置值：模式 + 可选的自定义色（颜色只是"记忆"，不代表当前档）。
class ReaderBackgroundSetting {
  const ReaderBackgroundSetting({required this.mode, this.customColor});

  final ReaderBackgroundMode mode;
  final Color? customColor;

  /// 解析 `settings[81]` 的原始值。
  ///
  /// * `null` / 空串 / 未知 mode token → [ReaderBackgroundMode.followDark]，
  ///   并**丢弃**颜色后缀（脏值不保留半截状态）；
  /// * 合法 mode + 非法颜色 → 保留 mode，`customColor == null`；
  /// * 合法 mode + 合法颜色 → 保留颜色（即使 mode 不是 custom）。
  ///
  /// mode token 只接受精确的 `'0'..'4'`（不做 trim/大小写折叠）。
  static ReaderBackgroundSetting parse(String? raw) {
    if (raw == null || raw.isEmpty) {
      return const ReaderBackgroundSetting(
          mode: ReaderBackgroundMode.followDark);
    }
    final separator = raw.indexOf(':');
    final token = separator < 0 ? raw : raw.substring(0, separator);
    final mode = _modeFromToken(token);
    if (mode == null) {
      return const ReaderBackgroundSetting(
          mode: ReaderBackgroundMode.followDark);
    }
    final color = separator < 0 ? null : _parseHexColor(raw.substring(separator + 1));
    return ReaderBackgroundSetting(mode: mode, customColor: color);
  }

  /// 切换档位时保留颜色后缀（从自定义切到白/黑/跟随再切回不丢色）。
  ReaderBackgroundSetting withMode(ReaderBackgroundMode mode) =>
      ReaderBackgroundSetting(mode: mode, customColor: customColor);

  /// 规范编码：`'0'..'4'` + 可选 `:#RRGGBB`（大写、不透明、只取 RGB）。
  String encode() {
    final token = _modeTokens[mode]!;
    final color = customColor;
    if (color == null) return token;
    final rgb = color.toARGB32() & 0xFFFFFF;
    return '$token:#${rgb.toRadixString(16).toUpperCase().padLeft(6, '0')}';
  }
}

ReaderBackgroundMode? _modeFromToken(String token) {
  for (final entry in _modeTokens.entries) {
    if (entry.value == token) return entry.key;
  }
  return null;
}

/// 只接受精确的 `#RRGGBB`（6 位十六进制，大小写均可）；其它一律 null。
Color? _parseHexColor(String raw) {
  if (raw.length != 7 || !raw.startsWith('#')) return null;
  final digits = raw.substring(1);
  if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(digits)) return null;
  return Color(0xFF000000 | int.parse(digits, radix: 16));
}

/// 把任意原始值归一到规范 token；非法/缺失回落跟随深色（`'2'`）。
///
/// 旧盘上的 `'0'`/`'1'` **原样保留、不迁移**：只有缺失/空/非法值才落 `'2'`。
String normalizeReaderBackgroundSetting(String? raw) =>
    ReaderBackgroundSetting.parse(raw).encode();

/// 解析后的阅读器背景外观：背景、前景、文字描边、是否深色底。
class ReaderBackgroundTheme {
  const ReaderBackgroundTheme({
    required this.background,
    required this.foreground,
    required this.outline,
    required this.isDark,
  });

  final Color background;
  final Color foreground;
  final Color outline;
  final bool isDark;
}

/// 按背景档位与主题亮度解析实际颜色。
///
/// 用户裁决（2026-10-18）：
/// * 跟随深色跟**应用主题** `ColorScheme.brightness`（含"跟随系统"），
///   深色侧纯黑、浅色侧纯白，**不取 surface**；
/// * 主题色浅色用 `primaryContainer` + `onPrimaryContainer`，
///   深色侧**纯黑 + 白前景**，不得继续用 `primaryContainer`；
/// * 自定义按背景亮度自动取黑/白前景；
/// * 描边取与前景相反的黑/白（把文字从背景里剥出来）。
ReaderBackgroundTheme resolveReaderBackgroundTheme({
  required ReaderBackgroundSetting setting,
  required ColorScheme colorScheme,
}) {
  switch (setting.mode) {
    case ReaderBackgroundMode.white:
      return _blackOrWhiteTheme(Colors.white);
    case ReaderBackgroundMode.black:
      return _blackOrWhiteTheme(Colors.black);
    case ReaderBackgroundMode.followDark:
      return _blackOrWhiteTheme(colorScheme.brightness == Brightness.dark
          ? Colors.black
          : Colors.white);
    case ReaderBackgroundMode.theme:
      if (colorScheme.brightness == Brightness.dark) {
        return _blackOrWhiteTheme(Colors.black);
      }
      return ReaderBackgroundTheme(
        background: colorScheme.primaryContainer,
        foreground: colorScheme.onPrimaryContainer,
        outline: _outlineFor(colorScheme.onPrimaryContainer),
        // 主题色的"浅色"只由 ColorScheme.brightness 决定；primaryContainer
        // 本身可能是任意颜色。系统栏/WindowFrame 依赖 isDark，必须按实际
        // 背景估算，不能硬编码 false（否则浅色主题 + 深色容器会深底深图标）。
        isDark: ThemeData.estimateBrightnessForColor(
                colorScheme.primaryContainer) ==
            Brightness.dark,
      );
    case ReaderBackgroundMode.custom:
      return _blackOrWhiteTheme(
          setting.customColor ?? kDefaultCustomReaderBackground);
  }
}

ReaderBackgroundTheme _blackOrWhiteTheme(Color background) {
  final isDark =
      ThemeData.estimateBrightnessForColor(background) == Brightness.dark;
  return ReaderBackgroundTheme(
    background: background,
    foreground: isDark ? Colors.white : Colors.black,
    outline: isDark ? Colors.black : Colors.white,
    isDark: isDark,
  );
}

Color _outlineFor(Color foreground) =>
    ThemeData.estimateBrightnessForColor(foreground) == Brightness.dark
        ? Colors.white
        : Colors.black;

/// 背景设置变更广播：桌面端阅读器与设置页可同时挂载，改完立即重绘。
final ValueNotifier<int> readerBackgroundVersion = ValueNotifier<int>(0);

/// 设置页（全局五档 / 阅读器面板三档）写完后调用。
void notifyReaderBackgroundChanged() {
  readerBackgroundVersion.value++;
}
