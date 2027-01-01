/// 分享清单广场 · 编辑器接入点。
///
/// 编辑器只从「我的清单」与新建清单流程进入；广场里的清单详情是浏览页，
/// 不提供编辑入口。
/// * [editRoute] —— 从「我的清单」的草稿 / 已发布卡片编辑自己的清单
///   （载入传入 [ShareList] 的一份可编辑副本）；
/// * [createRoute] —— 新建清单（预置 3 条全年龄样目；当前档位作为默认分级）。
///
/// 真实编辑器是 `pages/share_list_editor_page.dart` 的 `ShareListEditorPage`；
/// 「我的清单」与路由骨架都不需要感知它内部结构。函数签名保持不变：
/// 调用方仍然只传 `list + shelf`（编辑）或 `shelf`（新建）。
library;

import 'package:flutter/material.dart';

import 'models.dart';
import 'pages/share_list_editor_page.dart';

abstract final class SharePlazaEditorEntry {
  /// 编辑清单入口。当前档位一并传入（编辑模式沿用清单自身的分级，档位只作
  /// 接口兼容；新建时才会用作默认分级）。
  static Route<void> editRoute({
    required ShareList list,
    required ShareShelf shelf,
    bool? isOwner,
  }) =>
      MaterialPageRoute<void>(
        builder: (BuildContext context) => ShareListEditorPage.edit(
          list: list,
          shelf: shelf,
          isOwner: isOwner,
        ),
      );

  /// 新建清单入口。当前档位作为默认发布档位传给编辑器。
  static Route<void> createRoute({required ShareShelf shelf}) =>
      MaterialPageRoute<void>(
        builder: (BuildContext context) =>
            ShareListEditorPage.create(shelf: shelf),
      );
}
