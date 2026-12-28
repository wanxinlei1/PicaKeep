/// Download storage only. Reader/cache restoration keeps its lossless default.
/// 18 计划 §6.3 步骤 2.3：新布局索引 108（原旧 172）。
const jmDownloadImageEncodingSettingIndex = 108;

/// Settings-slot default: the original project's JPEG q100 behavior. Only
/// users who never persisted this slot follow it; saved values are preserved.
const defaultJmDownloadImageEncoding = JmDownloadImageEncoding.legacyJpeg;

/// Queue/task fallback for entries persisted before the per-task field. Those
/// tasks always used PNG, so changing the settings default must not rewrite them.
const legacyJmQueueImageEncoding = JmDownloadImageEncoding.losslessPng;

enum JmDownloadImageEncoding {
  losslessPng('png-lossless'),
  legacyJpeg('jpeg-original100');

  const JmDownloadImageEncoding(this.value);
  final String value;

  static JmDownloadImageEncoding? tryParse(Object? value) {
    if (value == losslessPng.value) return losslessPng;
    if (value == legacyJpeg.value) return legacyJpeg;
    return null;
  }

  /// Queue/task snapshot parser: missing or unknown values predate the
  /// per-task field and always used PNG. Do not change this to the new
  /// settings default.
  static JmDownloadImageEncoding parse(Object? value) =>
      tryParse(value) ?? legacyJmQueueImageEncoding;

  /// Settings parser: missing or invalid values follow the new settings
  /// default, without affecting legacy queue entries.
  static JmDownloadImageEncoding parseSetting(Object? value) =>
      tryParse(value) ?? defaultJmDownloadImageEncoding;
}

// The settings slot follows the product default (original JPEG q100), while
// `parse` above keeps the legacy queue fallback (PNG).
String normalizeJmDownloadImageEncoding(Object? value) =>
    JmDownloadImageEncoding.parseSetting(value).value;

JmDownloadImageEncoding readJmDownloadImageEncoding(List<String> settings) =>
    JmDownloadImageEncoding.parseSetting(
        settings.length > jmDownloadImageEncodingSettingIndex
            ? settings[jmDownloadImageEncodingSettingIndex]
            : null);
