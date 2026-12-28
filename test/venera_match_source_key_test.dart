/// venera 覆盖档 sourceKey 归一（89 §14.4.2 / R1）的单测。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/foundation/venera_match_source_key.dart';

void main() {
  bool Function(String) installed(Iterable<String> prefixedKeys) {
    final set = prefixedKeys.toSet();
    return (String key) => set.contains(key);
  }

  group('resolveVeneraDetailSourceKey', () {
    test('内置 6 源：大小写不敏感 → 小写常量', () {
      expect(resolveVeneraDetailSourceKey('jm'), 'jm');
      expect(resolveVeneraDetailSourceKey('JM'), 'jm');
      expect(resolveVeneraDetailSourceKey(' picacg '), 'picacg');
      expect(resolveVeneraDetailSourceKey('ehentai'), 'ehentai');
      expect(resolveVeneraDetailSourceKey('nhentai'), 'nhentai');
      expect(resolveVeneraDetailSourceKey('komiic'), 'komiic');
      expect(resolveVeneraDetailSourceKey('pixiv'), 'pixiv');
    });

    test('JS 统一口径 custom_js_<key>：已装 → 原样（保留大小写）；未装 → null', () {
      expect(
        resolveVeneraDetailSourceKey(
          'custom_js_Hitomi',
          jsSourceInstalled: installed(<String>['custom_js_Hitomi']),
        ),
        'custom_js_Hitomi',
      );
      expect(
        resolveVeneraDetailSourceKey(
          'custom_js_Hitomi',
          jsSourceInstalled: installed(<String>[]),
        ),
        isNull,
      );
    });

    test('venera 旧口径 custom_<key>：已装 → custom_js_<key>；未装 → null', () {
      expect(
        resolveVeneraDetailSourceKey(
          'custom_hitomi',
          jsSourceInstalled: installed(<String>['custom_js_hitomi']),
        ),
        'custom_js_hitomi',
      );
      expect(
        resolveVeneraDetailSourceKey(
          'custom_hitomi',
          jsSourceInstalled: installed(<String>[]),
        ),
        isNull,
      );
    });

    test('碰撞回退 custom_<key>_2：先试原串（key 本身以 _2 结尾），再剥 _2 试一次', () {
      // 原串能装上 → 用原串。
      expect(
        resolveVeneraDetailSourceKey(
          'custom_foo_2',
          jsSourceInstalled: installed(<String>['custom_js_foo_2']),
        ),
        'custom_js_foo_2',
      );
      // 原串没装、剥 _2 后能装上 → 用剥后的。
      expect(
        resolveVeneraDetailSourceKey(
          'custom_foo_2',
          jsSourceInstalled: installed(<String>['custom_js_foo']),
        ),
        'custom_js_foo',
      );
      // 两者都没装 → null。
      expect(
        resolveVeneraDetailSourceKey(
          'custom_foo_2',
          jsSourceInstalled: installed(<String>[]),
        ),
        isNull,
      );
    });

    test('未知串 / 声明式源 / 空 → null', () {
      expect(resolveVeneraDetailSourceKey(''), isNull);
      expect(resolveVeneraDetailSourceKey('   '), isNull);
      expect(resolveVeneraDetailSourceKey(null), isNull);
      expect(resolveVeneraDetailSourceKey('hitomi'), isNull);
      expect(resolveVeneraDetailSourceKey('declarative_xyz'), isNull);
      expect(resolveVeneraDetailSourceKey('custom_'), isNull);
    });

    test('内置 6 源集合与统一详情入口口径一致', () {
      expect(veneraMatchBuiltInDetailSourceKeys,
          <String>{'picacg', 'jm', 'ehentai', 'nhentai', 'komiic', 'pixiv'});
    });
  });
}
