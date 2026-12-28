// 非内置源的「声明式设置」存取接口。
//
// ## 为什么需要这层接口
//
// 设置面板（`components/source_settings_list.dart`）要同时服务两类非内置源：
//
//   - **JS 源**（`custom_js_<key>`）：设置存在 `js_sources/<key>.data` 的
//     `settings` 键里，而且用户改完必须让**源自己的实例**也知道（否则源之后再
//     `saveData()` 会用旧快照覆盖回去）；
//   - **声明式源**（`custom_<key>`）：配置是纯数据的 JSON 定义，当前**没有**
//     声明式设置的数据模型，面板只会显示"这个源没有提供可调整的设置"。
//
// 面板不关心这些差异，只认本文件的五个成员：`declaredSettings`（渲染什么）、
// `savedSettings`（当前值）、`writeSetting`（怎么保存）、`invokeCallback`
// （怎么执行 callback 项）、`sourceLabel`（日志用）。
// 具体实现分派在 `pages/settings/comic_sources_settings.dart` 的
// `nonBuiltInSettingsHostFor` 里，**按前缀硬判 JS 源、不做猜测**——`custom_` 前缀
// 被两类源共用，凭前缀猜会串源。
//
// ## 为什么把它放在 foundation
//
// 与 `source_setting_declaration.dart` 同理：解析与回退口径需要被 UI 与运行期
// （`loadSetting`）共用，放 foundation 才不会让 `comic_source` 反过来依赖 pages。

import 'package:picakeep/foundation/source_setting_declaration.dart';
import 'package:picakeep/network/res.dart';

/// 一个非内置源的设置存取入口。
///
/// 实现方保证：
/// - [declaredSettings] 与运行期 `loadSetting` 读到的声明**是同一份**；
/// - [writeSetting] 返回的 Future 完成时，用户看到的值已经落盘（失败则抛错）。
abstract class SourceSettingsHost {
  const SourceSettingsHost({required this.sourceLabel});

  /// 日志与提示用的源标识（`custom_js_jm` / `custom_xxx`）。
  final String sourceLabel;

  /// 源声明的设置：`{ 键: { type, title, default, options, validator, ... } }`。
  ///
  /// 为空表示该源没有可调整的设置项（面板显示"没有设置"而不是空白）。
  Map<String, Map<String, dynamic>> get declaredSettings;

  /// 用户保存过的值：`{ 键: 值 }`；没存过则缺少该键。
  Map<String, dynamic> get savedSettings;

  /// 保存一项设置。值为 null 表示清除（回到源码的默认值）。
  Future<void> writeSetting(String key, Object? value);

  /// 执行一个 `callback` 类型的设置项（venera 的"按钮 + 源函数"）。
  ///
  /// 默认实现返回「不支持」：声明式源在协议层还没有设置，更谈不上执行；只有
  /// 能拿到源实例的宿主（如 `JsSourceSettingsHost`）才覆盖它。放在基类而不是
  /// 让面板判断宿主类型：面板只认接口，新增宿主时不用改面板。
  Future<Res<bool>> invokeCallback(String settingKey) async =>
      const Res.error('该宿主不支持执行回调');

  /// 声明项的解析结果（按声明顺序）。
  ///
  /// 放在基类里而不是让每个实现各写一遍：解析口径只有一份
  /// （[parseSourceSettings]），面板与测试都从这里拿。
  List<SourceSettingDeclaration> get declarations =>
      parseSourceSettings(declaredSettings, sourceLabel: sourceLabel);

  /// 某项设置的当前生效值（含默认值回退链）。
  Object? valueOf(SourceSettingDeclaration declaration) =>
      resolveSourceSettingValue(declaration, savedSettings[declaration.key]);
}
