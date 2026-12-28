/// 导入类测试用例共用的「数据根句柄收敛」。
///
/// 为什么需要它：`.picadata` 导入会打开 `App.dataPath` 下的多个 SQLite 句柄
/// （F2 收藏组 store、收藏库、封面账本、历史库）与后台发布尾部任务。Windows 上
/// 只要留一个活句柄，`Directory.delete(recursive: true)` 就撞 `errno 32`，
/// 于是**下一例的 setUp 崩溃**、真正的原因再也看不到。
///
/// 收敛顺序不能乱（与 `test/user_data_transfer_test.dart` 的
/// `closeAllDataPathHandles` 同一考虑）：
/// 1. 先排空封面相关尾部任务：它们是后台链，先 close 再等会让它们重新打开 store；
/// 2. F2 组服务 `debugReset()` 关掉自己的 store（不用 `dispose()`：`dispose()`
///    会把 `_disposed` 置真，后续用例再也 init 不起来）；
/// 3. 关闭收藏库 manager 的主库/次库句柄；
/// 4. 关闭历史库句柄并把缓存置空；
/// 5. 再排一次封面尾部（manager close 内部的同步动作可能又起一次账本发布）；
/// 6. 最后关封面账本：它按 `App.dataPath` 缓存，必须在前面都清完之后关；
///    只在账本文件确实存在时才取（`forCurrentRoot()` 本身会打开/创建账本）。
///
/// 每步独立捕获并**全部**收集，最后统一抛出（带阶段名）：吞掉只会把「这一例
/// 删目录失败」变成「下一例 setUp 崩溃」，根因就丢了。
library;

import 'dart:io';

import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';

/// 关闭本进程打开的、落在 `App.dataPath` 下的数据句柄，供下一例安全删目录。
Future<void> closeSettingsTestDataPathHandles() async {
  final failures = <String>[];

  Future<void> step(String stage, Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      failures.add('$stage：$error');
    }
  }

  await step('flushWorkCoverPreparation', flushWorkCoverPreparation);
  await step(
      'flushLocalCoverOwnerPublications', flushLocalCoverOwnerPublications);
  await step('coverOwnerBindingsSettledForTesting',
      coverOwnerBindingsSettledForTesting);

  await step('LocalFavoriteGroupService.debugReset',
      () => LocalFavoriteGroupService.instance.debugReset());

  final manager = LocalFavoritesManager.cache;
  if (manager != null && manager.hasOpenHandles) {
    await step('LocalFavoritesManager.dispose', manager.dispose);
  }

  final historyManager = HistoryManager.cache;
  if (historyManager != null) {
    await step('HistoryManager.dispose', () async {
      historyManager.dispose();
      HistoryManager.cache = null;
    });
  }

  await step('coverOwnerBindingsSettledForTesting（dispose 后补排）',
      coverOwnerBindingsSettledForTesting);

  final ledgerPath = '${App.dataPath}/cover_lifecycle/ledger.db';
  if (await File(ledgerPath).exists()) {
    await step('CoverLifecycleStore.close', () async {
      await (await CoverLifecycleStore.forCurrentRoot()).close();
    });
  }

  if (failures.isNotEmpty) {
    throw StateError('数据根句柄收敛失败，下一例删除数据目录会撞 errno 32：'
        '${failures.join('；')}');
  }
}