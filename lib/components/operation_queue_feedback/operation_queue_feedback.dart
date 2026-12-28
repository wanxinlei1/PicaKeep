/// 通用「操作任务队列」悬浮通知组件。
///
/// 组件层不依赖任何页面或下载业务；页面只需持有
/// [OperationQueueController]/[OperationQueueToastController]，把任务快照交给
/// [OperationQueueFeedbackHost]，并在点击回调里完成页内定位。
///
/// 目录职责：
/// - `operation_queue_model.dart`：状态/任务/控制器/文案脱敏；
/// - `operation_queue_capsule.dart`：胶囊、图标位、计数行与动效；
/// - `operation_queue_host.dart`：页面级宿主、位置规则、命中与语义接线；
/// - `operation_queue_light_toast.dart`：轻提示控制器与独立小胶囊；
/// - `operation_queue_highlight.dart`：页内定位后的呼吸闪烁层；
/// - `operation_queue_reveal.dart`：sessionKey→GlobalKey 映射与懒加载定位工具。
library;

export 'operation_queue_capsule.dart';
export 'operation_queue_highlight.dart';
export 'operation_queue_host.dart';
export 'operation_queue_host_from_app.dart';
export 'operation_queue_light_toast.dart';
export 'operation_queue_model.dart';
export 'operation_queue_reveal.dart';
