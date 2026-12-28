import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'download_export_models.dart';

/// 导出清单偏好的 SharedPreferences 键。
///
/// 单键原子存储（默认勾选字段集合 + 清单样式一次写入），保证读到的永远是同一代
/// 配置，不存在「字段写成功、样式写失败」的半更新状态。该偏好**不占** settings
/// 的 227 槽，因此也不随 `.picadata` 导出包迁移（用户 2026-11-28 已接受）。
const String kDownloadExportPreferencesPrefsKey = 'download_export_preferences';

/// 当前存储格式版本。
///
/// 读到其它版本一律回落到 [DownloadExportPreferences.defaults]，不猜测未来格式
/// —— 用错的字段集合/样式导出清单会静默产出错误产物，宁可回到出厂默认。
const int kDownloadExportPreferencesVersion = 1;

/// 应用层「导出清单」偏好：进入导出页时默认勾选的字段 + 清单样式。
///
/// ## 为什么这里默认样式二，而纯函数默认样式一
///
/// 两个默认值各有归属、不要互相覆盖：
/// - formatter / `buildManifestText` / `exportAndDeliver` 是**纯函数层**，
///   不传 style 时必须保持历史输出（样式一），否则既有测试、既有调用点以及
///   「不传 style」的语义全部被破坏；
/// - 用户可见的**应用层默认**走这里的 [DownloadExportPreferences.defaults]
///   ——字段 title/author/id + **样式二**（用户 2026-11-28 确认）。设置页什么
///   都没改时，导出页读到的就是它。
class DownloadExportPreferences {
  const DownloadExportPreferences({
    required this.defaultFields,
    required this.style,
  });

  /// 应用层出厂默认：字段 title/author/id + 样式二。
  ///
  /// 归一化回落、设置侧「恢复默认」都以本值为准；导出页内的「恢复默认」只
  /// 重置字段（title/author/id），不改变样式，作用域不同、不要混。
  factory DownloadExportPreferences.defaults() {
    return DownloadExportPreferences(
      defaultFields: DownloadExportFieldConfiguration.defaults(),
      style: DownloadExportStyle.style2,
    );
  }

  final DownloadExportFieldConfiguration defaultFields;
  final DownloadExportStyle style;

  /// 设置侧只改一个维度（改默认字段 / 改样式）时使用：另一维原样带过。
  DownloadExportPreferences copyWith({
    DownloadExportFieldConfiguration? defaultFields,
    DownloadExportStyle? style,
  }) {
    return DownloadExportPreferences(
      defaultFields: defaultFields ?? this.defaultFields,
      style: style ?? this.style,
    );
  }

  /// 值对象语义：两个偏好对象「字段序列完全相同且样式相同」即视为相等。
  ///
  /// 便于设置页判断是否有实际改动、也便于归一化/roundtrip 测试直接比较对象。
  @override
  bool operator ==(Object other) =>
      other is DownloadExportPreferences &&
      other.style == style &&
      _sameFields(other.defaultFields.fields, defaultFields.fields);

  @override
  int get hashCode =>
      Object.hash(style, Object.hashAll(defaultFields.fields));
}

/// 解析 prefs 里存的原始 JSON；任何脏值都回落到
/// [DownloadExportPreferences.defaults]。
///
/// 归一化规则（实现顺序即规则顺序，全部必须保持）：
/// 1. `raw == null` / 空串 → defaults；
/// 2. 非法 JSON、顶层不是 Map → defaults；
/// 3. `v` 缺失或 != [kDownloadExportPreferencesVersion] → defaults（未来版本不猜）；
/// 4. `fields` 不是 List → defaults；元素不是已知枚举名就丢弃；去重；
///    **结果为空 → defaults**（导出页要求至少选中一项）；
/// 5. 字段顺序按 [DownloadExportField.values] 枚举顺序规范化（与导出页的
///    `_configuration` 行为一致，用户勾选顺序不影响清单输出顺序）；
/// 6. `style` 缺失 / 非法 → **defaults 的样式（样式二）**，即把
///    `defaults().style` 作为 `DownloadExportStyle.parse` 的 `fallback` 传入，
///    **不要**沿用 parse 的纯函数兜底（样式一）；
/// 7. 未知 key 忽略，不抛错。
DownloadExportPreferences parseDownloadExportPreferences(String? raw) {
  final fallback = DownloadExportPreferences.defaults();
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return fallback;

  Object? decoded;
  try {
    decoded = jsonDecode(text);
  } catch (_) {
    return fallback;
  }
  if (decoded is! Map<String, dynamic>) return fallback;

  if (decoded['v'] != kDownloadExportPreferencesVersion) return fallback;

  final rawFields = decoded['fields'];
  if (rawFields is! List) return fallback;
  final selected = <DownloadExportField>{};
  for (final entry in rawFields) {
    if (entry is! String) continue;
    final field = _fieldByName(entry);
    if (field != null) selected.add(field);
  }
  if (selected.isEmpty) return fallback;

  final rawStyle = decoded['style'];
  final style = DownloadExportStyle.parse(
    rawStyle is String ? rawStyle : null,
    fallback: fallback.style,
  );

  return DownloadExportPreferences(
    defaultFields: DownloadExportFieldConfiguration(
      DownloadExportField.values.where(selected.contains),
    ),
    style: style,
  );
}

/// 把偏好编码成单键 JSON：`{"v":1,"fields":["title","author","id"],"style":"2"}`。
///
/// `fields` 按 [DownloadExportField.values] 枚举顺序写出，而不是
/// [DownloadExportPreferences.defaultFields] 的传入顺序：磁盘上只保留一种合法
/// 顺序，写入与读取（归一化规则 5）使用同一口径，因此 `parse(encode(p))` 与
/// 「按枚举顺序构造的 p」相等；即使设置侧从用户勾选顺序构造配置，落盘后也
/// 不会出现「同一集合两种 JSON」。
String encodeDownloadExportPreferences(
  DownloadExportPreferences preferences,
) {
  final selected = preferences.defaultFields.fields;
  return jsonEncode(<String, Object>{
    'v': kDownloadExportPreferencesVersion,
    'fields': <String>[
      for (final field in DownloadExportField.values)
        if (selected.contains(field)) field.name,
    ],
    'style': preferences.style.value,
  });
}

/// 读取应用层导出偏好。**任何异常都不向上抛**，一律回落 defaults。
///
/// 为什么 catch 一切：部分设置页 widget 测试没有 mock SharedPreferences 插件，
/// `SharedPreferences.getInstance()` 会抛 `MissingPluginException`；让读取点各自
/// 处理异常会把失败泄漏到页面初始化、污染既有测试基线。偏好缺失/损坏不是致命
/// 错误，回落到出厂默认后导出功能仍完整可用。
Future<DownloadExportPreferences> readDownloadExportPreferences() async {
  try {
    final store = await SharedPreferences.getInstance();
    return parseDownloadExportPreferences(
      store.getString(kDownloadExportPreferencesPrefsKey),
    );
  } catch (_) {
    return DownloadExportPreferences.defaults();
  }
}

/// 写入应用层导出偏好。
///
/// `setString` 返回 false 视为保存失败并抛 [StateError]，由调用方（设置页）
/// await 后捕获并提示；读取侧永远有 defaults 兜底，所以写失败不会让功能不可用。
Future<void> writeDownloadExportPreferences(
  DownloadExportPreferences preferences,
) async {
  final store = await SharedPreferences.getInstance();
  final saved = await store.setString(
    kDownloadExportPreferencesPrefsKey,
    encodeDownloadExportPreferences(preferences),
  );
  if (!saved) {
    throw StateError('保存导出清单默认设置失败');
  }
}

DownloadExportField? _fieldByName(String name) {
  for (final field in DownloadExportField.values) {
    if (field.name == name) return field;
  }
  return null;
}

bool _sameFields(
  List<DownloadExportField> left,
  List<DownloadExportField> right,
) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}