// V1：`translatePrefixedTagLabel` 公共函数与旧私有实现逐字等价对拍。
//
// 旧实现曾私有于 `lib/pages/download_page.dart`（HEAD `:148-169`）与
// `lib/pages/lost_downloads_page.dart`（HEAD `:1235-1258`）。本次把它提升为
// `lib/tools/tags_translation.dart` 的公共函数，两条调用链收敛到同一份规则。
//
// 这里保存的旧实现**逐字取自 `git show HEAD:lib/pages/download_page.dart`
// 的 `:148-169` 原文**（只改了函数名，函数体零编辑），用来证明提升后行为
// 没有漂移；`download_page.dart` / `lost_downloads_page.dart` 里若再出现私有
// 副本，这个文件的对拍就失去意义。

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/tools/tags_translation.dart';

/// 取自 `git show HEAD:lib/pages/download_page.dart:148-169`，函数体零编辑。
///
/// ignore: unused_element
String _legacyTranslatePrefixedTag(String tag) {
  try {
    var value = tag.trim();
    final separator = value.indexOf(':');
    final namespace = separator > 0 ? value.substring(0, separator) : 'tags';
    if (separator > 0) value = value.substring(separator + 1).trim();
    var suffix = '';
    if (value.endsWith(' ♀')) {
      suffix = '♀';
      value = value.substring(0, value.length - 2).trim();
    } else if (value.endsWith(' ♂')) {
      suffix = '♂';
      value = value.substring(0, value.length - 2).trim();
    }
    final result = lookupTagTranslation(value, namespace);
    if (result.found) {
      return '${result.displayText}$suffix';
    }
    return '$value$suffix';
  } catch (_) {}
  return tag;
}

/// 对拍用固定表：只用来覆盖「命中 / 未命中 / namespace 归一 / 全表兜底」分支，
/// 值本身与真实表无关（真实表加载太慢且不稳定，见计划 V1/V2 的约定）。
const _fixtureTables = <String, Map<String, String>>{
  'parody': {'chobits': '人形电脑天使心', 'azur lane': '碧蓝航线'},
  'cosplayer': {'ai lei jiang': '少女映画'},
  'female': {'fox girl': '狐女', 'catgirl': '猫女'},
  'male': {'nakadashi': '中出'},
  'language': {'chinese': '汉语'},
  'tags': {'plain tag': '普通标签'},
};

List<String> _v1Inputs() {
  const namespaces = <String>[
    'parody',
    'parodies',
    'cosplayer',
    'female',
    'male',
    'language',
    'unknown',
    'tags',
    '',
  ];
  const values = <String>[
    'chobits',
    'azur lane',
    'ai lei jiang',
    'fox girl',
    'catgirl',
    'nakadashi',
    'chinese',
    'plain tag',
    'unmapped',
    'value:with:colon',
    '  spaced  ',
    '',
  ];
  const suffixes = <String>['', ' ♀', ' ♂', ' ♀ extra', '♀', '♂'];

  final inputs = <String>[
    // 显式边界：空串 / 纯空白 / 只有冒号 / 空 namespace / 空 value。
    '',
    ' ',
    '   ',
    ':',
    ':leading colon',
    'unknown:',
    'unknown:   ',
    'parody:',
    'parody:  chobits  ',
    ' female:fox girl ',
    'female:fox girl ♀',
    'male:nakadashi ♂',
    'female:unmapped ♀',
    'female:unmapped ♂',
    'unknown:value:with:colon',
    'female:chobits ♀ extra',
  ];

  // 确定性生成 200 组：ns × value × suffix 的循环组合（无随机、可复跑）。
  for (var i = 0; i < 200; i++) {
    final namespace = namespaces[i % namespaces.length];
    final value = values[(i * 7 + 3) % values.length];
    final suffix = suffixes[(i * 11 + 1) % suffixes.length];
    final separator = i % 4 == 0 ? '' : ':';
    inputs.add('$namespace$separator$value$suffix');
  }
  return inputs;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    resetTagTranslationsForTesting();
    setTagTranslationsForTesting(_fixtureTables);
  });

  tearDown(resetTagTranslationsForTesting);

  test('V1 公共函数与 HEAD 私有实现逐字等价（200+ 组输入）', () {
    final inputs = _v1Inputs();
    expect(inputs.length, greaterThanOrEqualTo(200),
        reason: '对拍输入不得少于计划要求的 200 组');
    for (final input in inputs) {
      expect(
        translatePrefixedTagLabel(input),
        _legacyTranslatePrefixedTag(input),
        reason: '输入 ${input.codeUnits}（$input）新旧实现输出必须完全一致',
      );
    }
  });

  test('V1 命中分支：译名与性别后缀保留，未命中剥前缀回 value', () {
    // 命中：namespace 拆出、译名替换、♀/♂ 后缀回填。
    expect(translatePrefixedTagLabel('parody:chobits'), '人形电脑天使心');
    expect(translatePrefixedTagLabel('parodies:chobits'), '人形电脑天使心');
    expect(translatePrefixedTagLabel('female:fox girl'), '狐女');
    expect(translatePrefixedTagLabel('female:fox girl ♀'), '狐女♀');
    expect(translatePrefixedTagLabel('male:nakadashi ♂'), '中出♂');
    // 未命中：与旧实现一致——剥掉 namespace、保留 value（+后缀），不回原串。
    expect(translatePrefixedTagLabel('unknown:unmapped'), 'unmapped');
    expect(translatePrefixedTagLabel('unknown:value:with:colon'),
        'value:with:colon');
    // 无冒号：按 `tags` namespace 全表兜底。
    expect(translatePrefixedTagLabel('plain tag'), '普通标签');
  });
}
