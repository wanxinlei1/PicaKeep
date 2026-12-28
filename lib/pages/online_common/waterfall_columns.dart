/// 瀑布流的**公共口径**：列数解析 + 顺序 Key（067）。
///
/// ## 为什么需要这一层
///
/// 067 把 `settings[156]`（2/3，默认 3）从"只管图集页插画视图"扩到四处：
/// 本地插画视图、**Pixiv 搜索结果**、**相关作品/相关推荐**、**Pixiv 网络收藏**。
/// 四个调用点各写一份 `normalizeIllustWaterfallColumns(settings[156])` 之后，
/// 必然出现"某个页面忘了归一化、脏值直接把列数变成 0"的漂移，所以统一收口到
/// [readWaterfallColumns]。
///
/// ## 为什么是"纯函数 + 薄壳"两个函数
///
/// [readWaterfallColumns] 依赖全局 `appdata`，**不可单测**；把解析拆成
/// [waterfallColumnsFrom] 后，列数的所有边界（null / 空串 / 脏值 / 越界）都能被
/// 纯 Dart 测试直接覆盖，薄壳只剩一行取码。
///
/// ## 本文件不 import material
///
/// [waterfallColumnsFrom] 与 [WaterfallOrderKey] 都只用到 `foundation` 的
/// `LocalKey`/`listEquals`，保持纯逻辑才能在 `test/waterfall_columns_test.dart`
/// 里直接引用而不拉起 widget 树。
library;

import 'package:flutter/foundation.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart';

/// 纯解析：给 `settings[156]` 的**原始字符串**，返回 2 或 3。
///
/// 归一化规则全部下沉到 `normalizeIllustWaterfallColumns`（缺省 3、下限 2、
/// 上限 3），这里只是给纯逻辑层换个"页面口径"的名字，避免页面直接依赖
/// `foundation/local_library_illust_view.dart` 的实现细节。
int waterfallColumnsFrom(String? raw) =>
    normalizeIllustWaterfallColumns(raw);

/// 薄壳：读当前 `settings[156]` 并归一化。**页面必须调这个**，不要各自
/// `normalizeIllustWaterfallColumns(appdata.settings[...])`，否则四种口径
/// （图集页 / 搜索 / 相关 / 收藏）迟早漂移。
int readWaterfallColumns() =>
    waterfallColumnsFrom(appdata.settings[illustWaterfallColumnsSettingIndex]);

/// 瀑布流的**顺序 Key**：masonry 按 child index 缓存列高，过滤、重排或删中间项时
/// 需让整组重建，否则会留空洞或截断滚动范围（见
/// `lib/pages/local_library_illust_view.dart:168-193` 的教训）。
///
/// 这是该文件里私有 `_IllustOrderKey` 的**提升版**（067 §5.1）：提升后私有类
/// 已删除，两处共用同一份实现 —— 复制一份会让"过滤后重建"的判据在两个文件里
/// 各自演化。
///
/// 相等性比较完整 `ids` 顺序。纯尾部续页保持已有 index，不应使用变化后的
/// 全量列表作为此 Key；分页页面须用重载/删除版本保留网格。集合内容不变的
/// 重建（封面到位、父级 `setState`）保持同一 Key，布局不跳。
class WaterfallOrderKey extends LocalKey {
  const WaterfallOrderKey(this.ids);

  final List<String> ids;

  @override
  bool operator ==(Object other) =>
      other is WaterfallOrderKey && listEquals(ids, other.ids);

  @override
  int get hashCode => Object.hashAll(ids);
}
