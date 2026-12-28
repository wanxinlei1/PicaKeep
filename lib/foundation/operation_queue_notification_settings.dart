/// 「操作队列通知」（53 号组件的 4 个可配置项）的**取值唯一真相**：
/// 槽位索引常量 / 字符串归一化函数 / 只读值对象。
///
/// ## 为什么单独一个文件
///
/// 4 项是 `settings` 数组里的**正式槽位**（57 计划方案 B：追加在版本槽 226 之后
/// 的扩展段 227..230），必须随 `.picadata` 导出/导入迁移，所以不能走
/// SharedPreferences（26 号偏好），也不做单槽 JSON 打包。
///
/// **依赖边界**：本文件是纯 foundation —— 不 import `base.dart`（避免
/// `base.dart → 本文件 → base.dart` 的循环依赖）、不 import 任何 Flutter 组件。
/// 「从 `appdata.settings` 读取值对象」的入口放在组件适配层
/// （`lib/components/operation_queue_feedback/operation_queue_host_from_app.dart`），
/// 这样核心组件仍可在没有 `Appdata` 的 widget 测试里直接构造。
///
/// ## 槽位与默认值（57 计划 §3.2 拍板，不得擅自改）
///
/// | 代码索引 | 常量 | 默认值 | 值域 |
/// |---:|---|---|---|
/// | 227 | [operationQueueShowCountsSettingIndex] | `'0'`（关） | `'0'/'1'` |
/// | 228 | [operationQueueShowSingleTextSettingIndex] | `'0'`（关） | `'0'/'1'` |
/// | 229 | [operationQueueCompletedRetentionSettingIndex] | `'2000'` ms | 1000/2000/3000/5000 |
/// | 230 | [operationQueueBottomOffsetSettingIndex] | `'0'` dp | 0/4/8/12/16 |
library;

/// 计数行显示开关槽（代码 0-based 227；用户 1-based 228）。
///
/// 多条任务时是否显示「N 项等待 · N 项完成 · N 项失败」。默认关：出厂只显示
/// 图标位，用户可在「设置 → 外观 → 操作队列通知」打开。
const int operationQueueShowCountsSettingIndex = 227;

/// 单条文案显示开关槽（228；用户 1-based 229）。
///
/// 单条任务时是否显示任务文案；关闭后只显示图标位（语义 label 仍保留）。
const int operationQueueShowSingleTextSettingIndex = 228;

/// 完成停留时长槽（229；用户 1-based 230），单位毫秒。
///
/// 完成项自动消失前的停留时间，合法值 = [kOperationQueueCompletedRetentionOptions]。
const int operationQueueCompletedRetentionSettingIndex = 229;

/// 通知位置额外偏移槽（230；用户 1-based 231），单位 dp。
///
/// 悬浮胶囊在宿主 `bottomOffset` 之上**额外**上移的距离，
/// 合法值 = [kOperationQueueBottomOffsetOptions]。
const int operationQueueBottomOffsetSettingIndex = 230;

/// 完成停留时长的合法档位（毫秒字符串，`settings` 里存原值）。
const List<String> kOperationQueueCompletedRetentionOptions = <String>[
  '1000',
  '2000',
  '3000',
  '5000',
];

/// 完成停留时长的默认档位（2000ms = 2 秒，57 计划拍板）。
const String kOperationQueueCompletedRetentionDefault = '2000';

/// 通知位置偏移的合法档位（dp 字符串）。
const List<String> kOperationQueueBottomOffsetOptions = <String>[
  '0',
  '4',
  '8',
  '12',
  '16',
];

/// 通知位置偏移的默认档位（0dp：不额外上移）。
const String kOperationQueueBottomOffsetDefault = '0';

/// 开关类槽的默认值（关）。
const String kOperationQueueSwitchOffValue = '0';

/// 计数行显示：只认 `'1'`，其余（null / `''` / 脏值）一律落回 `'0'`（关）。
String normalizeOperationQueueShowCounts(String? raw) =>
    raw == '1' ? '1' : kOperationQueueSwitchOffValue;

/// 单条文案显示：只认 `'1'`，其余落回 `'0'`（关）。
String normalizeOperationQueueShowSingleText(String? raw) =>
    raw == '1' ? '1' : kOperationQueueSwitchOffValue;

/// 完成停留时长：白名单外（含 null / `''` / 脏值）一律落回 2000ms。
String normalizeOperationQueueCompletedRetention(String? raw) =>
    kOperationQueueCompletedRetentionOptions.contains(raw)
        ? raw!
        : kOperationQueueCompletedRetentionDefault;

/// 通知位置偏移：白名单外（含 null / `''` / 脏值）一律落回 0dp。
String normalizeOperationQueueBottomOffset(String? raw) =>
    kOperationQueueBottomOffsetOptions.contains(raw)
        ? raw!
        : kOperationQueueBottomOffsetDefault;

/// 4 个槽当前值的只读视图（53 号组件读取用）。
///
/// 组件（宿主/胶囊/控制器）只吃这个值对象，不直接读 `appdata.settings`：
/// * 值已经过归一化，调用方不用再判空 / 判脏值；
/// * 可以在没有 `Appdata` 的 widget 测试里直接 `const OperationQueueNotificationSettings()`。
///
/// 关键不变量：[completedRetention] 恒 > 0（白名单保证），
/// [bottomOffsetExtra] 恒 ≥ 0（白名单保证），宿主可直接参与几何计算。
class OperationQueueNotificationSettings {
  const OperationQueueNotificationSettings({
    this.showCounts = false,
    this.showSingleText = false,
    this.completedRetention = const Duration(
      milliseconds: 2000,
    ),
    this.bottomOffsetExtra = 0,
  });

  /// 多条任务时是否显示计数行（槽 227）。
  final bool showCounts;

  /// 单条任务时是否显示任务文案（槽 228）。
  final bool showSingleText;

  /// 完成项自动消失前的停留时长（槽 229；默认 2 秒）。
  final Duration completedRetention;

  /// 胶囊在宿主 `bottomOffset` 之上额外上移的 dp（槽 230；默认 0）。
  final double bottomOffsetExtra;

  /// 从 `settings` 数组读出 4 项并归一化；短数组 / 空数组 / 脏值全部回默认。
  ///
  /// 只读不写：这里**绝不**修改传入数组，也不写版本槽 226（版本槽只有迁移模块能写）。
  factory OperationQueueNotificationSettings.fromSettings(List<String> settings) {
    String slot(int index) =>
        index >= 0 && index < settings.length ? settings[index] : '';

    final retentionValue = normalizeOperationQueueCompletedRetention(
      slot(operationQueueCompletedRetentionSettingIndex),
    );
    final offsetValue = normalizeOperationQueueBottomOffset(
      slot(operationQueueBottomOffsetSettingIndex),
    );
    // 下面的 parse 不会抛：两个 normalize 的白名单保证字符串一定是合法数字。
    return OperationQueueNotificationSettings(
      showCounts: normalizeOperationQueueShowCounts(
            slot(operationQueueShowCountsSettingIndex),
          ) ==
          '1',
      showSingleText: normalizeOperationQueueShowSingleText(
            slot(operationQueueShowSingleTextSettingIndex),
          ) ==
          '1',
      completedRetention: Duration(
        milliseconds: int.parse(retentionValue),
      ),
      bottomOffsetExtra: double.parse(offsetValue),
    );
  }
}
