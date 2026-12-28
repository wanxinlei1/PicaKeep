/// 漫画列表的「展示模式」与「页控件位置」的**唯一**解析入口（032 · P1）。
///
/// ## 为什么要单独一个文件
///
/// `settings[25]`（连续 / 分页）与 `settings[64]`（页控件是否放侧栏）此前只有
/// 搜索结果页自己直读。把它们上收成两行解析后，后续页面（网络收藏、探索）
/// 只需调用同一个函数，判据就不会分叉——分叉的典型症状是「设置页里切了分页，
/// 有的页面听、有的页面不听」。
///
/// ## 为什么不复用 `Appdata.comicsListDisplayType`
///
/// `lib/base.dart` 的 `comicsListDisplayType` getter 用 `int.parse(settings[25])`，
/// 历史上写入过非数字坏值时会在读取处直接抛异常。列表页的展示模式不该因为一个
/// 脏设置把整页炸掉，所以这里**逐字沿用**搜索结果页原有的 `== '1'` 判据：
/// 非 `'1'`（含 `''`、`'0'`、`'2'`、`'x'`）一律按连续处理。
library;

import 'package:picakeep/base.dart';

/// `settings[25]`：0 连续 / 1 分页。
const int comicsListModeSettingIndex = 25;

/// `settings[64]`：页控件位置（0 底部 / 1 右侧），**不是**第二个模式位。
const int sidePageSelectorSettingIndex = 64;

/// 漫画列表的展示模式。
enum ComicsListMode {
  /// 连续滚动：所有已加载页拼成一条列表，触底自动续页。
  continuous,

  /// 分页：一次只展示当前页，由页控件翻页。
  paginated,
}

/// 读取当前列表展示模式。
///
/// 只读 [comicsListModeSettingIndex]；任何非 `'1'` 的值都归为
/// [ComicsListMode.continuous]，与重构前 `_paginated` 的判据逐字等价。
ComicsListMode readComicsListMode() {
  return appdata.settings[comicsListModeSettingIndex] == '1'
      ? ComicsListMode.paginated
      : ComicsListMode.continuous;
}

/// 页控件是否放在列表右侧（窄栏形态）。
///
/// 语义仍是「页控件位置」，不影响是否分页——分页与否只看
/// [readComicsListMode]。判据与重构前 `settings[64] == '1'` 逐字等价。
bool readSidePageSelectorEnabled() {
  return appdata.settings[sidePageSelectorSettingIndex] == '1';
}
