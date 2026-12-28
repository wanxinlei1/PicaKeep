part of 'settings_page.dart';

/// 57 计划 D2：设置 →「外观」→「操作队列通知」子页。
///
/// 只配置 53 号「操作任务队列」悬浮通知的显示与行为，四个设置项分别落在
/// settings 扩展槽 227..230（见 `foundation/operation_queue_notification_settings.dart`）：
/// - 227 计数行显示（出厂默认关）
/// - 228 单条文案显示（出厂默认关）
/// - 229 完成停留时长（出厂默认 2000ms）
/// - 230 通知位置偏移（出厂默认 0dp）
///
/// 本文件是 `settings_page.dart` 的 part：不要加 import，宿主根已提供
/// `SettingsTitle` / `SwitchSetting` / `SelectSetting` / `PopUpWidgetScaffold` / `App` 等依赖。
///
/// 每个控件的 `onChanged` 都会调用 [App.notifyDisplaySettingsChanged]，让已打开的
/// 页面级宿主（`OperationQueueFeedbackHostFromApp`）立即重读设置，不必等下次冷启动。
class OperationQueueNotificationSettingsPage extends StatelessWidget {
  const OperationQueueNotificationSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return PopUpWidgetScaffold(
      title: '操作队列通知'.tl,
      child: ListView(
        children: <Widget>[
          SettingsTitle('显示'.tl),
          SwitchSetting(
            leading: const Icon(Icons.format_list_numbered),
            title: '显示计数行'.tl,
            subTitle: '多条任务时显示「N 项等待 · N 项完成 · N 项失败」'.tl,
            settingsIndex: operationQueueShowCountsSettingIndex,
            onChanged: (_) => App.notifyDisplaySettingsChanged(),
          ),
          SwitchSetting(
            leading: const Icon(Icons.notes),
            title: '显示单条文案'.tl,
            subTitle: '单条任务时显示任务文案；关闭后单条胶囊只显示图标'.tl,
            settingsIndex: operationQueueShowSingleTextSettingIndex,
            onChanged: (_) => App.notifyDisplaySettingsChanged(),
          ),
          SettingsTitle('时长与位置'.tl),
          SelectSetting(
            leading: const Icon(Icons.timer_outlined),
            title: '完成停留时长'.tl,
            subTitle: '完成的通知自动消失前停留多久'.tl,
            settingsIndex: operationQueueCompletedRetentionSettingIndex,
            values: const <String>['1000', '2000', '3000', '5000'],
            titles: const <String>[
              '1 秒',
              '2 秒（默认）',
              '3 秒',
              '5 秒',
            ],
            controlWidth: 120,
            tailing: const Icon(Icons.arrow_drop_down),
            onChanged: (_) => App.notifyDisplaySettingsChanged(),
          ),
          SelectSetting(
            leading: const Icon(Icons.vertical_align_bottom),
            title: '通知位置偏移'.tl,
            subTitle: '在底栏上方 12~16dp 的基础上再抬高，避免遮挡内容'.tl,
            settingsIndex: operationQueueBottomOffsetSettingIndex,
            values: const <String>['0', '4', '8', '12', '16'],
            titles: const <String>[
              '默认',
              '+4dp',
              '+8dp',
              '+12dp',
              '+16dp',
            ],
            controlWidth: 120,
            tailing: const Icon(Icons.arrow_drop_down),
            onChanged: (_) => App.notifyDisplaySettingsChanged(),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}
