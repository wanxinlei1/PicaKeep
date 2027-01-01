/// 分享清单广场 · 路由骨架。
///
/// * 清单详情路由在这里（[listDetail]）；
/// * 「我的清单」从广场顶栏进入，[openMyLists] 把 [MyListsPage] 推进 Navigator；
/// * 编辑 / 新建清单路由在 `editor_entry.dart`（编辑器接入点），本文件不重复
///   定义。
///
/// 从「我的清单」出发的完整新建流程（选择作品 → 两档去向选择器 → 编辑器）
/// 由 `MyListsPage` / `PickItemsPage` 自己接线，统一走
/// `SharePlazaEditorEntry.editRoute` / `createRoute`。
library;

import 'package:flutter/material.dart';

import 'models.dart';
import 'pages/list_detail_page.dart';
import 'pages/my_lists_page.dart';

abstract final class SharePlazaRoutes {
  /// 清单详情。带上当前档位：详情页沿用同一套可见性规则（全年龄档只展示
  /// safe 条目，R18 档展示全部），从详情返回后广场的滚动状态保留。
  ///
  /// 右上角书签是广场会话内的共享状态：进入时用 [initiallySaved] 初始化，
  /// 用户点书签切换后经 [onSavedChanged] 回调给广场页更新收藏集合（不落盘）。
  static Route<void> listDetail({
    required ShareList list,
    required ShareShelf shelf,
    bool initiallySaved = false,
    ValueChanged<bool>? onSavedChanged,
  }) =>
      MaterialPageRoute<void>(
        builder: (BuildContext context) => ListDetailPage(
          list: list,
          shelf: shelf,
          initiallySaved: initiallySaved,
          onSavedChanged: onSavedChanged,
        ),
      );

  /// 「我的清单」入口：推进 [MyListsPage]（草稿 / 已发布 + 新建清单完整流程）。
  ///
  /// 从广场顶栏点「我的清单」进来；返回后广场的滚动、展开与档位状态由底层
  /// 页面保留。
  static void openMyLists(BuildContext context) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => const MyListsPage(),
      ),
    );
  }
}
