import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_export/download_export_models.dart';
import 'package:picakeep/foundation/download_export/download_export_preferences.dart';

/// F1：导出清单偏好（prefs 层）纯函数测试。
///
/// 验收点（计划 §7 F1）：解析归一化、`defaults()` = title/author/id + **style2**、
/// style 缺失/非法 → style2（不是纯函数兜底的 style1）、编码按枚举序规范化、
/// `==`/`hashCode` 值对象语义。全部为纯函数，不需要 widget 测试。
void main() {
  final defaults = DownloadExportPreferences.defaults();

  DownloadExportPreferences parseJson(Map<String, Object?> value) =>
      parseDownloadExportPreferences(jsonEncode(value));

  void expectDefaults(
    DownloadExportPreferences actual, {
    String? reason,
  }) {
    expect(
      actual.style,
      DownloadExportStyle.style2,
      reason: reason == null ? null : '$reason：应用层出厂样式必须是样式二',
    );
    expect(
      actual.defaultFields.fields,
      const [
        DownloadExportField.title,
        DownloadExportField.author,
        DownloadExportField.id,
      ],
      reason: reason == null ? null : '$reason：出厂默认字段',
    );
    expect(actual, defaults, reason: reason);
  }

  group('DownloadExportPreferences.defaults() 出厂默认（F1）', () {
    test('默认字段 title/author/id + style2，且 style2 不是纯函数兜底的 style1', () {
      expect(defaults.defaultFields.isEmpty, isFalse);
      expect(defaults.defaultFields.fields, const [
        DownloadExportField.title,
        DownloadExportField.author,
        DownloadExportField.id,
      ]);
      expect(defaults.style, DownloadExportStyle.style2);
      expect(defaults.style, isNot(DownloadExportStyle.style1));
    });
  });

  group('parseDownloadExportPreferences 脏值归一化（F1）', () {
    test('null、空串、纯空白都回落 defaults', () {
      for (final raw in <String?>[null, '', '   ', '\n\t ']) {
        expectDefaults(
          parseDownloadExportPreferences(raw),
          reason: 'raw=$raw',
        );
      }
    });

    test('非法 JSON、顶层不是 Map 都回落 defaults', () {
      for (final raw in <String>[
        '{',
        'not-json',
        '[{"v":1}]',
        '"title"',
        '42',
        'true',
      ]) {
        expectDefaults(
          parseDownloadExportPreferences(raw),
          reason: 'raw=$raw',
        );
      }
    });

    test('v 缺失 / 版本不符 / v 类型不对 都回落 defaults（未来版本不猜）', () {
      final payloads = <Map<String, Object?>>[
        // v 缺失
        {'fields': ['title'], 'style': '1'},
        // 未来版本
        {'v': kDownloadExportPreferencesVersion + 1, 'fields': ['title']},
        {'v': 0, 'fields': ['title']},
        // v 类型不对（字符串 / null）
        {'v': '1', 'fields': ['title']},
        {'v': null, 'fields': ['title']},
      ];
      for (final payload in payloads) {
        expectDefaults(
          parseJson(payload),
          reason: 'payload=$payload',
        );
      }
    });

    test('style 缺失或非法 → style2（应用层 fallback，不是纯函数兜底的 style1）', () {
      // 缺失
      expect(
        parseJson({
          'v': kDownloadExportPreferencesVersion,
          'fields': ['title'],
        }).style,
        DownloadExportStyle.style2,
      );
      // 非法值
      for (final badStyle in <Object?>['', '0', '3', 'style2', 'Style2', 2, true, null]) {
        final parsed = parseJson({
          'v': kDownloadExportPreferencesVersion,
          'fields': ['title'],
          'style': badStyle,
        });
        expect(
          parsed.style,
          DownloadExportStyle.style2,
          reason: 'style=$badStyle 必须回落到应用层出厂默认样式二',
        );
      }
      // 合法值照常生效
      expect(
        parseJson({
          'v': kDownloadExportPreferencesVersion,
          'fields': ['title'],
          'style': DownloadExportStyle.style1.value,
        }).style,
        DownloadExportStyle.style1,
      );
      expect(
        parseJson({
          'v': kDownloadExportPreferencesVersion,
          'fields': ['title'],
          'style': DownloadExportStyle.style2.value,
        }).style,
        DownloadExportStyle.style2,
      );
    });
  });

  group('parseDownloadExportPreferences 字段归一化（F1）', () {
    test('fields 不是 List / 缺失 / 空数组 / 全部未知 都回落 defaults（导出页要求至少选中一项）', () {
      final notListPayloads = <Map<String, Object?>>[
        {'v': kDownloadExportPreferencesVersion, 'fields': 'title', 'style': '1'},
        {
          'v': kDownloadExportPreferencesVersion,
          'fields': {'title': true},
          'style': '1',
        },
        // fields 整体缺失
        {'v': kDownloadExportPreferencesVersion, 'style': '1'},
      ];
      for (final payload in notListPayloads) {
        expectDefaults(parseJson(payload), reason: 'payload=$payload');
      }

      // 空数组 / 全部未知 / 全部非字符串：即使 style 合法也必须整体回落 defaults
      for (final fields in <List<Object?>>[
        <Object?>[],
        ['bogus', 'future_field'],
        [1, true, null],
      ]) {
        expectDefaults(
          parseJson({
            'v': kDownloadExportPreferencesVersion,
            'fields': fields,
            'style': DownloadExportStyle.style1.value,
          }),
          reason: 'fields=$fields',
        );
      }
    });

    test('未知字段名丢弃、重复去重、非字符串元素丢弃，只保留已知字段', () {
      final parsed = parseJson({
        'v': kDownloadExportPreferencesVersion,
        'fields': [
          'title',
          'bogus',
          42,
          true,
          null,
          'title',
          'author',
          'future_field',
        ],
        'style': DownloadExportStyle.style1.value,
      });
      expect(parsed.defaultFields.fields, const [
        DownloadExportField.title,
        DownloadExportField.author,
      ]);
      expect(parsed.style, DownloadExportStyle.style1);
    });

    test('字段顺序按 DownloadExportField.values 枚举顺序规范化（勾选顺序不影响清单输出顺序）', () {
      final parsed = parseJson({
        'v': kDownloadExportPreferencesVersion,
        'fields': ['coverPath', 'id', 'title', 'rawTags', 'author', 'link'],
        'style': DownloadExportStyle.style2.value,
      });
      expect(parsed.defaultFields.fields, const [
        DownloadExportField.title,
        DownloadExportField.author,
        DownloadExportField.id,
        DownloadExportField.link,
        DownloadExportField.rawTags,
        DownloadExportField.coverPath,
      ]);
    });

    test('未知顶层 key 忽略、不抛错', () {
      final parsed = parseJson({
        'v': kDownloadExportPreferencesVersion,
        'fields': ['id'],
        'style': DownloadExportStyle.style2.value,
        'future': {'nested': true},
        'extra': [1, 2, 3],
      });
      expect(parsed.defaultFields.fields, const [DownloadExportField.id]);
      expect(parsed.style, DownloadExportStyle.style2);
    });
  });

  group('encodeDownloadExportPreferences 写盘编码（F1）', () {
    test('单键 JSON：v/fields/style，style 写枚举值而不是枚举 name', () {
      final decoded = jsonDecode(
        encodeDownloadExportPreferences(defaults),
      ) as Map<String, dynamic>;
      expect(decoded.keys.toSet(), {'v', 'fields', 'style'});
      expect(decoded['v'], kDownloadExportPreferencesVersion);
      expect(decoded['fields'], ['title', 'author', 'id']);
      expect(decoded['style'], DownloadExportStyle.style2.value);
      expect(decoded['style'], isNot('style2'));
    });

    test('写盘侧按枚举顺序规范化：构造顺序不同也编码成同一串 JSON（同一集合只有一种 JSON）', () {
      DownloadExportPreferences withFields(List<DownloadExportField> fields) =>
          DownloadExportPreferences(
            defaultFields: DownloadExportFieldConfiguration(fields),
            style: DownloadExportStyle.style2,
          );

      final shuffled = withFields(const [
        DownloadExportField.id,
        DownloadExportField.coverPath,
        DownloadExportField.title,
        DownloadExportField.rawTags,
      ]);
      final ordered = withFields(const [
        DownloadExportField.title,
        DownloadExportField.id,
        DownloadExportField.rawTags,
        DownloadExportField.coverPath,
      ]);
      final shuffledText = encodeDownloadExportPreferences(shuffled);
      expect(shuffledText, encodeDownloadExportPreferences(ordered));
      expect(
        (jsonDecode(shuffledText) as Map<String, dynamic>)['fields'],
        ['title', 'id', 'rawTags', 'coverPath'],
      );
    });

    test('encode → parse 合法 roundtrip：自定义字段集合与样式原样保留', () {
      final custom = DownloadExportPreferences(
        defaultFields: DownloadExportFieldConfiguration(const [
          DownloadExportField.rawTags,
          DownloadExportField.title,
          DownloadExportField.size,
        ]),
        style: DownloadExportStyle.style1,
      );
      final parsed = parseDownloadExportPreferences(
        encodeDownloadExportPreferences(custom),
      );
      expect(parsed.style, DownloadExportStyle.style1);
      // 写入侧规范化后是枚举顺序；读回时也是同一口径
      expect(parsed.defaultFields.fields, const [
        DownloadExportField.title,
        DownloadExportField.rawTags,
        DownloadExportField.size,
      ]);
      // 二次 roundtrip 稳定
      expect(
        parseDownloadExportPreferences(
          encodeDownloadExportPreferences(parsed),
        ),
        parsed,
      );
      // 出厂默认也能无损 roundtrip
      expect(
        parseDownloadExportPreferences(encodeDownloadExportPreferences(defaults)),
        defaults,
      );
    });
  });

  group('DownloadExportPreferences 值对象语义（F1）', () {
    DownloadExportPreferences build(
      List<DownloadExportField> fields, {
      DownloadExportStyle style = DownloadExportStyle.style2,
    }) =>
        DownloadExportPreferences(
          defaultFields: DownloadExportFieldConfiguration(fields),
          style: style,
        );

    test('字段序列相同 + 样式相同 → == 成立且 hashCode 相同', () {
      final left = build(const [
        DownloadExportField.title,
        DownloadExportField.author,
        DownloadExportField.id,
      ]);
      final right = build(const [
        DownloadExportField.title,
        DownloadExportField.author,
        DownloadExportField.id,
      ]);
      expect(left, right);
      expect(left.hashCode, right.hashCode);
      expect(
        parseDownloadExportPreferences(
          encodeDownloadExportPreferences(left),
        ),
        left,
      );
    });

    test('样式不同不相等', () {
      expect(
        build(const [DownloadExportField.title]),
        isNot(build(
          const [DownloadExportField.title],
          style: DownloadExportStyle.style1,
        )),
      );
    });

    test('字段序列不同 / 字段集合不同不相等（序列敏感）', () {
      final base = build(const [
        DownloadExportField.title,
        DownloadExportField.author,
        DownloadExportField.id,
      ]);
      expect(
        base,
        isNot(build(const [
          DownloadExportField.author,
          DownloadExportField.title,
          DownloadExportField.id,
        ])),
      );
      expect(
        base,
        isNot(build(const [
          DownloadExportField.title,
          DownloadExportField.author,
          DownloadExportField.id,
          DownloadExportField.link,
        ])),
      );
      expect(
        base,
        isNot(build(const [
          DownloadExportField.title,
          DownloadExportField.author,
        ])),
      );
    });

    test('copyWith 只改一个维度，另一维原样带过；不传参数等于原对象', () {
      final base = build(const [
        DownloadExportField.title,
        DownloadExportField.author,
        DownloadExportField.id,
      ]);
      final styleChanged = base.copyWith(style: DownloadExportStyle.style1);
      expect(styleChanged.style, DownloadExportStyle.style1);
      expect(styleChanged.defaultFields.fields, base.defaultFields.fields);

      final fieldsChanged = base.copyWith(
        defaultFields: DownloadExportFieldConfiguration(
          const [DownloadExportField.link],
        ),
      );
      expect(fieldsChanged.style, base.style);
      expect(
        fieldsChanged.defaultFields.fields,
        const [DownloadExportField.link],
      );

      expect(base.copyWith(), base);
    });
  });
}