// 非内置源「声明式设置」的解析与回退值计算。
//
// 依据 venera 公开的 JS API 文档自行实现；未复制其源码（GPL-3.0）。
//
// ## 为什么这个文件单独存在
//
// 非内置源（声明式 / JS）的设置项是**源作者声明的**，形态直接来自 venera 的
// `settings = { key: {type, title, default, options, validator, buttonText, callback} }`。
// 本仓有两处消费者：
//
//   1. 设置面板（`lib/components/source_settings_list.dart`）：把声明渲染成
//      朴素 ListTile；
//   2. 运行期 `loadSetting`（`js_source/storage_handlers.dart`）：用户在面板上
//      改过的值要能被源读到，且"没存过"时的默认值必须与面板上显示的值一致。
//
// 两边若各写一份"默认值怎么算"，就会出现「面板显示 A、源读到 B」这种最难查的
// 偏差。所以默认值回退链、选项文本回退、JS 正则清洗都收在这里，UI 与运行期
// 共用同一份口径。
//
// ## 默认值回退链（与 venera `comic_source_page.dart:908-996` 一致）
//
//   `用户保存过的值` → `源声明的 default` → `第一个选项的 value` → `类型兜底`
//   （select 为 null / switch 为 false / input 为 ''）
//
// ⚠️ 第二、三步**不能省**。真实源的 `settings` 大量省略 `default`（`picacg.js`
// 的 `imageQuality` 只有 options），venera 靠「取第一个选项」补上；不补的话
// 面板显示空、源执行时又按自己的回退逻辑走，用户看到的状态就是错的。
// 「类型兜底」是 venera 没有的：它靠 `current as String` 强转，声明漏项时抛异常；
// 这里宁可显示一个确定的默认值也不把整页打挂。

import 'package:picakeep/foundation/log.dart';

/// 一个源声明的设置项（对应 venera `settings[key]` 的一项）。
///
/// 字段全部可空：源的声明来自不可信的外部文件，任何一项都可能缺失或类型错误，
/// 解析阶段已做容错，这里只做展示与默认值计算。
class SourceSettingDeclaration {
  const SourceSettingDeclaration({
    required this.key,
    required this.type,
    required this.title,
    this.defaultValue,
    this.options = const [],
    this.validatorPattern,
    this.buttonText,
    this.hasCallback,
  });

  /// 设置键：写入 `.data['settings'][key]`，也是源调 `loadSetting(key)` 的名字。
  final String key;

  /// 声明类型：`select` / `switch` / `input` / `callback` 或任意未知字符串。
  ///
  /// **不在这里枚举成 enum**：未知类型的处理方式是「跳过 + 记日志」，保留原始
  /// 字符串才能在日志里如实写出源到底声明了什么，便于向源作者反馈。
  final String type;

  /// 显示标题；声明缺失时回退成 [key]（与 venera `(title as String)` 不同，
  /// 那里会抛异常，这里宁可显示键名）。
  final String title;

  /// 源声明的默认值（未声明为 null）。
  final Object? defaultValue;

  /// `select` 的选项；顺序与源声明一致。
  final List<SourceSettingOption> options;

  /// `input` 的校验正则源码（venera 里是 `RegExp(item.value['validator'])`）。
  ///
  /// 原生 JS 正则与 Dart 正则语法并不完全重叠，这里只做「清洗 + 尽力编译」：
  /// 编译失败时保留源码、按「不校验」处理（见 [compiledValidator]）。
  final String? validatorPattern;

  /// `callback` 项的按钮文字（源没写时用通用「执行」）。
  final String? buttonText;

  /// 安装期探测结果：源里有没有这个设置项对应的 JS 函数。
  ///
  /// **三态，不能塌成 bool**：
  /// - `true`  = 安装时探到这个函数，按钮确定能点通；
  /// - `false` = 安装时确定没有（源改过结构 / 写了空的 callback）；
  /// - `null`  = 不知道：老版本装的源索引里没有这一位，或探测本身失败。
  ///
  /// 为什么必须区分 `false` 与 `null`：探到 `false` 还画按钮就是画一个点了
  /// 必报错的按钮；而把 `null` 当 `false` 会**永久废掉老源的功能**——函数本体
  /// 一直在磁盘的 `.js` 里，只是索引没记，用户不重装源就再也点不到。见
  /// [canInvokeCallback] 的判据。
  final bool? hasCallback;

  /// 面板是否该画这个 callback 按钮。
  ///
  /// 只有「确定没有」才不画；`null`（老源 / 探测失败）**乐观渲染**——源文件里的
  /// 函数本体还在，运行期现取现调仍然能执行；真没有时点击会拿到明确原因。
  bool get canInvokeCallback =>
      type == _SourceSettingType.callback && hasCallback != false;

  /// 在给定类型下解析出的默认值（venera 的声明项里没有 `default` 时）。
  Object? get typeFallback => switch (type) {
        _SourceSettingType.select => null,
        _SourceSettingType.isSwitch => false,
        _SourceSettingType.input => '',
        _ => null,
      };

  /// 把源码正则编译成 Dart 正则；编译不了返回 null（含义是「不做前端校验」）。
  ///
  /// 为什么不直接 `RegExp(pattern)`：真实源里有 `String.raw` 写出来的
  /// `^(?!:\/\/)...` 这类带转义斜杠的 host 名正则（`wnacg.js:793`），Dart 的正则
  /// 能接受其中大部分写法，但一旦遇到不支持的结构就会抛 `FormatException`，
  /// 那会让整个设置面板打不开——这是「源写错的校验规则」不该拥有的破坏力。
  /// 校验只是输入框的即时提示，真正的把关仍在源侧（`goda.js` 等源会自行判断）。
  RegExp? get compiledValidator {
    final source = validatorPattern;
    if (source == null || source.trim().isEmpty) return null;
    try {
      return RegExp(source);
    } catch (error) {
      Log.warning('源设置', '设置项 $key 的 validator 不是合法正则，已忽略：$error');
      return null;
    }
  }
}

/// `select` 的一个选项。
///
/// venera 的选项是 `{ value, text }`，`text` 可省（省了就直接显示 value，
/// 见 `comic_source_page.dart:934`）。这里原样保留两种形态。
class SourceSettingOption {
  const SourceSettingOption({
    required this.value,
    this.text,
    this.rawValue,
  });

  /// 去重用的字符串形态（选项值可能是数字 / 布尔，落盘时用原值）。
  final String value;

  /// 显示文本；null / 空串表示直接显示 [value]。
  final String? text;

  /// 源声明的**原始**值（可能是 int / bool）。写回时用它，保证落盘形态与
  /// 源期待的完全一致（`jm.js` 的 `default: "1"` 是字符串，其余源可能写数字）。
  final Object? rawValue;

  /// 显示文本：`text` 优先，否则用值的字符串形态。
  String get label {
    final text = this.text;
    return text == null || text.isEmpty ? value : text;
  }
}

/// 类型常量。**不使用 enum**：未知类型要能原样保留在日志里。
class _SourceSettingType {
  static const String select = 'select';
  static const String isSwitch = 'switch';
  static const String input = 'input';

  /// `callback`：venera 的"按钮 + JS 函数"设置项（如 `jm.js` 的刷新域名列表）。
  ///
  /// 函数本体在安装期被净化掉了（无法序列化进索引），但运行中的源实例上还能
  /// 取到；面板是否渲染由 [SourceSettingDeclaration.canInvokeCallback] 三态判定。
  static const String callback = 'callback';
}

/// 把源声明的 `settings` 解析成有序列表。
///
/// 顺序与源声明的键序一致（venera 也按声明顺序渲染）。任何一项解析不出
/// 「类型」或「键」都跳过并记日志——源的声明是外部文件，不能让它把整页打挂。
///
/// [sourceLabel] 只用于日志（如 `custom_js_jm` / `custom_xxx`）。
List<SourceSettingDeclaration> parseSourceSettings(
  Map<String, Map<String, dynamic>> declared, {
  String sourceLabel = '',
}) {
  final out = <SourceSettingDeclaration>[];
  for (final entry in declared.entries) {
    final key = entry.key;
    final raw = entry.value;
    if (key.isEmpty) {
      Log.warning('源设置', '$sourceLabel 有一个空的设置键，已跳过');
      continue;
    }
    final type = _asText(raw['type']);
    if (type == null || type.isEmpty) {
      // 没有类型 = 面板无法知道怎么渲染。venera 在这里会因 `String type` 的
      // 隐式转换抛异常并被 catch 吞掉（等价于整项不显示），这里直接跳过。
      Log.warning('源设置', '$sourceLabel 的设置项 $key 没有声明 type，已跳过');
      continue;
    }
    out.add(SourceSettingDeclaration(
      key: key,
      type: type,
      title: _asText(raw['title']) ?? key,
      defaultValue: raw['default'],
      options: _parseOptions(raw['options']),
      validatorPattern: _asText(raw['validator']),
      buttonText: _asText(raw['buttonText']),
      hasCallback: _asBool(raw['hasCallback']),
    ));
  }
  return out;
}

/// 计算某个设置项在当前类型下的「生效值」。
///
/// [saved] 是 `.data['settings'][key]` 里用户保存过的值。
///
/// 回退链见文件头注释。返回值语义上与源 `loadSetting` 拿到的值**一致**：
/// - `select`：返回选项的**原始值**（未命中任何选项时返回 saved 本身或 null）；
/// - `switch`：返回 bool；
/// - `input`：返回 String（saved 可能是数字，统一转成字符串显示）。
Object? resolveSourceSettingValue(
  SourceSettingDeclaration declaration,
  Object? saved,
) {
  switch (declaration.type) {
    case _SourceSettingType.select:
      // saved 命中某个选项 → 用 saved；否则用 default(命中选项) → 第一个选项。
      if (saved != null) {
        final matched = _optionRawMatching(declaration, saved);
        if (matched != null) return matched;
      }
      final declaredDefault = declaration.defaultValue;
      final defaultMatched = _optionRawMatching(declaration, declaredDefault);
      if (defaultMatched != null) return defaultMatched;
      return declaration.options.isEmpty ? null : declaration.options.first.rawValue;

    case _SourceSettingType.isSwitch:
      if (saved is bool) return saved;
      // 老数据可能是 '1' / '0'（本仓别处的布尔槽位就存这种形态），
      // 源自己写的默认值则是真 bool。两种都认。
      if (saved is String) {
        if (saved == '1' || saved.toLowerCase() == 'true') return true;
        if (saved == '0' || saved.toLowerCase() == 'false') return false;
      }
      final declaredDefault = declaration.defaultValue;
      return declaredDefault is bool ? declaredDefault : false;

    case _SourceSettingType.input:
      if (saved != null) return _asText(saved) ?? '';
      return _asText(declaration.defaultValue) ?? '';

    default:
      return saved ?? declaration.defaultValue;
  }
}

/// `select` 当前值对应的显示文本（venera `comic_source_page.dart:923-928`）。
///
/// 两种情形都回退成值的字符串形态：
/// - 当前值是某个选项的原始值 → 该选项的 text / value；
/// - 当前值在选项里找不到（源改过选项、用户存的是旧值）→ 直接显示它本身。
///   不显示空串：用户看得见"这个值源已经不认识"，比假装没选过更诚实。
String sourceSettingSelectLabel(
  SourceSettingDeclaration declaration,
  Object? current,
) {
  if (current == null) return '';
  for (final option in declaration.options) {
    if (option.rawValue == current) return option.label;
  }
  final key = _stringOf(current);
  for (final option in declaration.options) {
    if (option.value == key) return option.label;
  }
  return key;
}

/// 某个值是否命中了声明的某个选项（返回该选项的原始值，未命中返回 null）。
Object? _optionRawMatching(
  SourceSettingDeclaration declaration,
  Object? value,
) {
  if (value == null) return null;
  for (final option in declaration.options) {
    if (option.rawValue == value) return option.rawValue;
  }
  final key = _stringOf(value);
  for (final option in declaration.options) {
    if (option.value == key) return option.rawValue;
  }
  return null;
}

List<SourceSettingOption> _parseOptions(Object? raw) {
  if (raw is! List) return const [];
  final out = <SourceSettingOption>[];
  for (final item in raw) {
    if (item is Map) {
      final value = item['value'];
      if (value == null) continue;
      final text = _asText(item['text']);
      out.add(SourceSettingOption(
        value: _stringOf(value),
        text: text == null || text.isEmpty ? null : text,
        rawValue: value,
      ));
    } else if (item != null) {
      // 少见但存在：选项直接写成字符串数组（JS 侧会转成普通值）。
      out.add(SourceSettingOption(value: _stringOf(item), rawValue: item));
    }
  }
  return out;
}

/// 宽松取值：非字符串的标量转成字符串，Map / List / 函数一律视为「没有」。
///
/// 源里的 `title` / `validator` 可能是任意类型；`callback` 项还带函数（安装期已
/// 被净化掉，这里兜一层）。把 Map 转成字符串只会得到 `{a: 1}` 这种噪声。
String? _asText(Object? value) => switch (value) {
      String s => s,
      num n => '$n',
      bool b => '$b',
      _ => null,
    };

/// 严格取值：**只认真 bool**，其余（`'true'` / `1` / 缺失）一律返回 null。
///
/// 这里刻意不复用 [_asText] 的宽松转换：`hasCallback` 的三态语义决定了
/// 「不知道」与「确定没有」不能互相冒充。把源写错的 `'true'` 猜成 true 会让
/// 面板画按钮；猜成 false 会让本来能用的源被跳过。只有 JSON 里是真正的布尔
/// 才采纳，脏值一律当「不知道」，交给面板的乐观渲染兜底。
bool? _asBool(Object? value) => value is bool ? value : null;

/// 值的字符串形态（用于选项去重与显示）；标量走 [_asText]，其它退回 `toString`。
String _stringOf(Object value) => _asText(value) ?? '$value';
