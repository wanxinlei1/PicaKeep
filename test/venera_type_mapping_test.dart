/// venera type → 本仓 type 映射（`mapVeneraFavoriteType` /
/// `mapVeneraHistoryType`）的契约测试。
///
/// 规则来源：`docs/计划/round-01/69-计划-venera包导入.md` §6.2。
/// 所有 hashCode 都在运行时用 `String.hashCode` 重算，不写死数值——
/// `String.hashCode` 跨 Dart SDK 版本不保证稳定。
///
/// 2026-12-11 起另有两条**不可回退**的契约：
/// - 识别失败也返回非 null（保留 venera 原始 type），导入层必须照常落库；
/// - 「来源未知」用 [VeneraTypeMapping.isUnknownSource] 标记，不再用 type==null。
///
/// 89 §15.13 T3 起：非内置源的 `type` 走 JS 统一口径 `custom_js_<key>` 的哈希，
/// 与 JS 自下收藏 / 归一后下载行对齐；`sourceKey` 仍返回 venera 旧口径
/// `custom_<key>`（覆盖线索 / 匹配基线 / 索引登记按旧口径消费）。两者不再满足
/// `type == sourceKey.hashCode`，见下方「统一 type 口径」分组。
///
/// 未覆盖 collision 回退分支：`String.hashCode` 的分布不可控，构造一个
/// `'custom_js_<key>'.hashCode` 恰好落在 `{0,1,2,3,4,6,7,8,9}` 的 key 极难，
/// 单测成本不可接受。TODO: 若将来需要覆盖，把 collision 判定抽成可注入 hash
/// 的内部函数后再补测，不要为了测试方便改坏生产映射。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/user_data_transfer_venera.dart';

/// 断言：映射成功且落在指定内置/自定义 type 上。
void _expectMapped(
  VeneraTypeMapping mapping, {
  required int type,
  required bool isBuiltin,
  required String sourceKey,
}) {
  expect(mapping.type, type);
  expect(mapping.isBuiltin, isBuiltin);
  expect(mapping.sourceKey, sourceKey);
  expect(mapping.isUnknownSource, isFalse);
  expect(mapping.skipReason, isNull);
}

/// 断言：来源无法识别，但**保留 venera 原始 type**（不再返回 null / 不再丢行）。
///
/// 2026-12-11 起「识别失败」不再是「跳过」：`type` 原样保留原始值并落库，
/// 只有 [VeneraTypeMapping.isUnknownSource] / `skipReason` 标记来源不可识别。
void _expectUnknownSource(
  VeneraTypeMapping mapping, {
  required int rawType,
  required String reason,
}) {
  expect(mapping.type, rawType);
  expect(mapping.isUnknownSource, isTrue);
  expect(mapping.isBuiltin, isFalse);
  expect(mapping.sourceKey, isNull);
  expect(mapping.skipReason, reason);
}

void main() {
  group('收藏侧旧版 Pica 枚举', () {
    test('M1 旧值 0 → picacg（内置 0）', () {
      _expectMapped(
        mapVeneraFavoriteType(0, const <String>[]),
        type: 0,
        isBuiltin: true,
        sourceKey: 'picacg',
      );
    });

    test('M2 旧值 1 → ehentai（内置 1）', () {
      _expectMapped(
        mapVeneraFavoriteType(1, const <String>[]),
        type: 1,
        isBuiltin: true,
        sourceKey: 'ehentai',
      );
    });

    test('M3 旧值 2 → 先还原 jm，再命中内置 jm=2', () {
      _expectMapped(
        mapVeneraFavoriteType(2, const <String>[]),
        type: 2,
        isBuiltin: true,
        sourceKey: 'jm',
      );
    });

    test('M4 旧值 3 → hitomi 不在内置表，type 落 custom_js_hitomi（sourceKey 仍旧口径）', () {
      _expectMapped(
        mapVeneraFavoriteType(3, const <String>[]),
        type: 'custom_js_hitomi'.hashCode,
        isBuiltin: false,
        sourceKey: 'custom_hitomi',
      );
    });

    test('M5 旧值 4 → wnacg 不在内置表，type 落 custom_js_wnacg', () {
      _expectMapped(
        mapVeneraFavoriteType(4, const <String>[]),
        type: 'custom_js_wnacg'.hashCode,
        isBuiltin: false,
        sourceKey: 'custom_wnacg',
      );
    });

    test('M6 旧值 6 → nhentai（收藏侧内置 6）', () {
      _expectMapped(
        mapVeneraFavoriteType(6, const <String>[]),
        type: 6,
        isBuiltin: true,
        sourceKey: 'nhentai',
      );
    });

    test('M7 旧值 5 在收藏表里不存在 → 保留原值 5（来源未知，但不丢行）', () {
      _expectUnknownSource(
        mapVeneraFavoriteType(5, const <String>['jm']),
        rawType: 5,
        reason: '未知旧 type=5（表=收藏）',
      );
    });
  });

  group('历史侧旧版 Pica 枚举', () {
    test('M8 旧值 0 → picacg（内置 0）', () {
      _expectMapped(
        mapVeneraHistoryType(0, const <String>[]),
        type: 0,
        isBuiltin: true,
        sourceKey: 'picacg',
      );
    });

    test('M9 旧值 1 → ehentai（内置 1）', () {
      _expectMapped(
        mapVeneraHistoryType(1, const <String>[]),
        type: 1,
        isBuiltin: true,
        sourceKey: 'ehentai',
      );
    });

    test('M10 旧值 2 → jm（内置 2）', () {
      _expectMapped(
        mapVeneraHistoryType(2, const <String>[]),
        type: 2,
        isBuiltin: true,
        sourceKey: 'jm',
      );
    });

    test('M11 旧值 3 → custom_js_hitomi（历史侧同样非内置，同样统一口径）', () {
      _expectMapped(
        mapVeneraHistoryType(3, const <String>[]),
        type: 'custom_js_hitomi'.hashCode,
        isBuiltin: false,
        sourceKey: 'custom_hitomi',
      );
    });

    test('M12 旧值 4 → custom_js_wnacg（历史侧同样非内置）', () {
      _expectMapped(
        mapVeneraHistoryType(4, const <String>[]),
        type: 'custom_js_wnacg'.hashCode,
        isBuiltin: false,
        sourceKey: 'custom_wnacg',
      );
    });

    test('M13 旧值 5 → nhentai（历史侧内置 5，与收藏侧 6 区分）', () {
      _expectMapped(
        mapVeneraHistoryType(5, const <String>[]),
        type: 5,
        isBuiltin: true,
        sourceKey: 'nhentai',
      );
    });

    test('M14 旧值 6 在历史表里不存在 → 保留原值 6（来源未知，但不丢行）', () {
      _expectUnknownSource(
        mapVeneraHistoryType(6, const <String>['nhentai']),
        rawType: 6,
        reason: '未知旧 type=6（表=历史）',
      );
    });
  });

  group('hashCode 反查 source key', () {
    test('M15 收藏 pixiv：type=pixiv.hashCode → 内置 9', () {
      _expectMapped(
        mapVeneraFavoriteType(
          'pixiv'.hashCode,
          const <String>['pixiv', 'jm'],
        ),
        type: 9,
        isBuiltin: true,
        sourceKey: 'pixiv',
      );
    });

    test('M16 历史 pixiv：同一个 hash → 内置 8（表间编号不同）', () {
      _expectMapped(
        mapVeneraHistoryType(
          'pixiv'.hashCode,
          const <String>['pixiv', 'jm'],
        ),
        type: 8,
        isBuiltin: true,
        sourceKey: 'pixiv',
      );
    });

    test('M17 收藏 komiic：hash 反查 → 内置 8', () {
      _expectMapped(
        mapVeneraFavoriteType(
          'komiic'.hashCode,
          const <String>['komiic'],
        ),
        type: 8,
        isBuiltin: true,
        sourceKey: 'komiic',
      );
    });

    test("M18 历史 komiic：必须落大写 'Komiic'.hashCode，不是小写、也不是 8", () {
      final mapping = mapVeneraHistoryType(
        'komiic'.hashCode,
        const <String>['komiic'],
      );
      _expectMapped(
        mapping,
        type: 'Komiic'.hashCode,
        isBuiltin: true,
        sourceKey: 'komiic',
      );
      // 本仓历史写入侧用的是大写 key；这两个断言就是防「改成小写」的回归。
      expect(mapping.type, isNot('komiic'.hashCode));
      expect(mapping.type, isNot(8));
    });

    test('M19 收藏 nhentai：hash 反查 → 内置 6', () {
      _expectMapped(
        mapVeneraFavoriteType(
          'nhentai'.hashCode,
          const <String>['nhentai'],
        ),
        type: 6,
        isBuiltin: true,
        sourceKey: 'nhentai',
      );
    });

    test('M20 历史 nhentai：同一个 hash → 内置 5', () {
      _expectMapped(
        mapVeneraHistoryType(
          'nhentai'.hashCode,
          const <String>['nhentai'],
        ),
        type: 5,
        isBuiltin: true,
        sourceKey: 'nhentai',
      );
    });

    test('M21 收藏非内置源 copy_manga → type=custom_js_copy_manga、sourceKey 仍旧口径', () {
      _expectMapped(
        mapVeneraFavoriteType(
          'copy_manga'.hashCode,
          const <String>['copy_manga'],
        ),
        type: 'custom_js_copy_manga'.hashCode,
        isBuiltin: false,
        sourceKey: 'custom_copy_manga',
      );
    });

    test('M22 历史非内置源 copy_manga → type=custom_js_copy_manga、sourceKey 仍旧口径', () {
      _expectMapped(
        mapVeneraHistoryType(
          'copy_manga'.hashCode,
          const <String>['copy_manga'],
        ),
        type: 'custom_js_copy_manga'.hashCode,
        isBuiltin: false,
        sourceKey: 'custom_copy_manga',
      );
    });

    test("M23 大写 'Komiic'（Pica 既有写法）按同一内置源识别", () {
      _expectMapped(
        mapVeneraFavoriteType(
          'Komiic'.hashCode,
          const <String>['Komiic'],
        ),
        type: 8,
        isBuiltin: true,
        sourceKey: 'Komiic',
      );
      _expectMapped(
        mapVeneraHistoryType(
          'Komiic'.hashCode,
          const <String>['Komiic'],
        ),
        type: 'Komiic'.hashCode,
        isBuiltin: true,
        sourceKey: 'Komiic',
      );
    });
  });

  group('无法识别的输入（保留原始 type，不丢行）', () {
    test('M24 收藏：hashCode 不在源 key 目录 → 原样保留大数并说明原因', () {
      _expectUnknownSource(
        mapVeneraFavoriteType(
          999999,
          const <String>['pixiv', 'jm'],
        ),
        rawType: 999999,
        reason: 'type=999999 无法匹配任何已知源 key',
      );
    });

    test('M25 历史：源 key 目录为空且不是旧枚举 → 原样保留', () {
      _expectUnknownSource(
        mapVeneraHistoryType(123456789, const <String>[]),
        rawType: 123456789,
        reason: 'type=123456789 无法匹配任何已知源 key',
      );
    });

    test('M27 真实包形态：外层哈希不匹配时原始值恰好等于裸 key 哈希', () {
      // 用户实际数据里 wnacg 的 venera type 是 `'wnacg'.hashCode`；包内没有
      // `wnacg` 的 .js（或 .data）时反查不到，必须原样保留这个数字。
      final rawType = 'wnacg'.hashCode;
      final mapping = mapVeneraFavoriteType(rawType, const <String>['nhentai']);
      _expectUnknownSource(
        mapping,
        rawType: rawType,
        reason: 'type=$rawType 无法匹配任何已知源 key',
      );
    });

    test('M26 源 key 目录不被映射函数改写', () {
      final keys = <String>['pixiv', 'jm'];
      mapVeneraFavoriteType('pixiv'.hashCode, keys);
      mapVeneraHistoryType('jm'.hashCode, keys);
      expect(keys, <String>['pixiv', 'jm']);
    });
  });
}
