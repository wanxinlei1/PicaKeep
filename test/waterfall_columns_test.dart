import 'package:flutter/foundation.dart' show ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/online_common/waterfall_columns.dart';

/// 067 §7 第 2 步：先让**纯函数**测试绿，再接页面。
///
/// 这里只测不依赖 `appdata` 的两项：
/// * [waterfallColumnsFrom] 的所有边界（缺省 3、下限 2、上限 3）；
/// * [WaterfallOrderKey] 的相等性/哈希随 ids 顺序变化 —— 这是"删中间项后
///   masonry 不留空洞"的唯一保障，写错就是静默的视觉缺陷。
void main() {
  group('waterfallColumnsFrom', () {
    test('合法取值原样返回', () {
      expect(waterfallColumnsFrom('2'), 2);
      expect(waterfallColumnsFrom('3'), 3);
    });

    test('空值/脏值落到默认 3', () {
      expect(waterfallColumnsFrom(null), 3);
      expect(waterfallColumnsFrom(''), 3);
      expect(waterfallColumnsFrom('   '), 3);
      expect(waterfallColumnsFrom('x'), 3);
      expect(waterfallColumnsFrom('2.5'), 3);
    });

    test('越界夹到 2~3', () {
      // 1 列会让瀑布流退化成列表，夹到下限 2。
      expect(waterfallColumnsFrom('1'), 2);
      expect(waterfallColumnsFrom('0'), 2);
      expect(waterfallColumnsFrom('-3'), 2);
      // 上限 3 是用户明确要求（"2~3 列"）。
      expect(waterfallColumnsFrom('4'), 3);
      expect(waterfallColumnsFrom('9'), 3);
    });

    test('容忍前后空格', () {
      expect(waterfallColumnsFrom(' 2 '), 2);
      expect(waterfallColumnsFrom('\t3\n'), 3);
    });
  });

  group('WaterfallOrderKey', () {
    test('ids 顺序相同即相等，哈希一致', () {
      const a = WaterfallOrderKey(['1', '2', '3']);
      const b = WaterfallOrderKey(['1', '2', '3']);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('顺序变化即不等（翻页拼接、取消收藏删中间项）', () {
      const a = WaterfallOrderKey(['1', '2', '3']);
      expect(a, isNot(const WaterfallOrderKey(['2', '1', '3'])));
      expect(a, isNot(const WaterfallOrderKey(['1', '2'])));
      expect(a, isNot(const WaterfallOrderKey(['1', '2', '3', '4'])));
      expect(a, isNot(const WaterfallOrderKey(['1', '2', '4'])));
    });

    test('与其它 LocalKey 类型不相等', () {
      const a = WaterfallOrderKey(['1']);
      expect(a, isNot(const ValueKey<String>('1')));
    });
  });
}
