/// JM 图片重组内存上限（056）：纯定义 + 纯函数，不碰 IO / UI / `appdata`。
///
/// 分层：
/// - 本文件只回答"设置值是什么、三档各是多少字节"；
/// - `foundation/image_loader/jm_image_recombine.dart` 负责把所选档位作为
///   本次准入上限（`ceilingBytes`），调度器预算是固定的 256 MiB；
/// - 阅读（`JmPageLoader` / `JmReadingData` / 本地补图）读取**当前**设置；
///   下载任务在入队时**快照**到 `OnlineDownloadTask.jmRecombineMemoryLimit`。
///
/// 索引：052 方案 A 曾把 177 固定为空占位、178 给历史打开方式，本项当时取旧
/// `settings[179]`。18 计划槽位重排后本项落新布局 131（旧 179）；数组长度以
/// `base.dart` 的默认设置表为唯一权威（227 项），新槽只能占用
/// `settings_layout_map.dart` 中阅读器与图像段的预留位，不得改号或私开占位。
library;

/// 设置索引（新布局 131；旧布局 179；固定号，不做条件取号）。
const int jmRecombineMemorySettingIndex = 131;

/// 默认档：128 MiB，与 053 之前的写死常量一致，升级零行为变化。
const int defaultJmRecombineMemoryBytes = 128 << 20;

/// 可配置的最大档：256 MiB。调度器的 memory budget 固定取该值，
/// 这样 192/256 档不会在 `submit` 阶段被 `ImageWorkBudgetExceeded` 拒绝。
const int maximumJmRecombineMemoryBytes = 256 << 20;

/// 三档而不是任意滑块：128 / 192 / 256 MiB。
enum JmRecombineMemoryLimit {
  mib128(128),
  mib192(192),
  mib256(256);

  const JmRecombineMemoryLimit(this.mib);

  /// 档位数值（MiB），也是落盘编码。
  final int mib;

  /// 本次准入上限（字节）。
  int get bytes => mib << 20;

  /// 设置槽 / 队列字段的字符串编码。
  String get value => '$mib';

  /// 设置页展示名。
  String get label => '$mib MiB';

  /// 设置页风险提示（不给"一定不 OOM"承诺）。
  String get warning => switch (this) {
        mib128 => '默认档，覆盖绝大多数页',
        mib192 => '给超大页留余量，低端机可能更吃紧',
        mib256 => '仅超大页需要，低端机可能闪退',
      };
}

/// 缺失 / 非法值一律回落 128，**不做模糊解析**（设置槽只由本应用写入）。
JmRecombineMemoryLimit parseJmRecombineMemoryLimit(Object? raw) {
  for (final limit in JmRecombineMemoryLimit.values) {
    if (limit.value == raw) return limit;
  }
  return JmRecombineMemoryLimit.mib128;
}

/// 读取当前设置；短数组 / 空串 / 脏值都回落 128。
JmRecombineMemoryLimit readJmRecombineMemoryLimit(List<String> settings) =>
    parseJmRecombineMemoryLimit(settings.length > jmRecombineMemorySettingIndex
        ? settings[jmRecombineMemorySettingIndex]
        : null);

String encodeJmRecombineMemoryLimit(JmRecombineMemoryLimit limit) =>
    limit.value;

/// `readSettings` / `updateSettings` / `readDataFromJson` 共用的归一化。
String normalizeJmRecombineMemoryLimit(Object? raw) =>
    encodeJmRecombineMemoryLimit(parseJmRecombineMemoryLimit(raw));
