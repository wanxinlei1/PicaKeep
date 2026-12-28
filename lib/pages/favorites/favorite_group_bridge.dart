import 'dart:async';

import 'package:picakeep/foundation/local_favorite_group_service.dart';

/// 收藏分组数据层与收藏 UI 之间的**防腐层**。
///
/// ## 为什么要有这一层
///
/// 1. 数据层快照带 `restricted`（pending 未恢复／sidecar 打不开／根切换中）
///    这类界面必须区分处理的状态；页面若直接读字段，很容易"没看到就当成默认"。
///    这里把它显式化：受限就抛 [FavoriteGroupUiUnavailable]，界面显示可重试。
/// 2. 界面需要的"每格数量""按组列夹""夹属于哪个组"都由**快照**给出；改用任何
///    其它来源都会退化成全表扫描。
/// 3. 结构操作全部是**持久完成 Future**；本层绝不 fire-and-forget，也绝不
///    在失败时静默补默认组——冲突必须如实抛给界面。
///
/// ## 不要在这里做的事
///
/// - 不缓存快照（缓存会让"删除当前组后回到默认组"读到旧组）；
/// - 不自己算夹归属、不猜默认组 ID；
/// - 不生成"副本"名字（`原名（副本2）` 由数据层在唯一性校验下生成）；
/// - 不把 `deleteComic` 之类的条目写操作包装成同步——它们是持久完成 Future。
class FavoriteGroupUiSnapshot {
  const FavoriteGroupUiSnapshot({
    required this.revision,
    required this.defaultGroupId,
    required this.groups,
    required this.folders,
    required this.folderCounts,
    required this.restricted,
  });

  /// 提交版本号；变化即代表结构或归属变了。
  final int revision;

  /// 默认组 ID（固定，不可删除）。
  final String defaultGroupId;

  /// 已按 `groupOrder` 排序的组。
  final List<FavoriteGroupUiGroup> groups;

  /// 全库夹（跨根同名已合并）。
  final List<FavoriteGroupUiFolder> folders;

  /// 夹 → 条目数（数据层预计算）。
  final Map<String, int> folderCounts;

  /// 上下文受限：结构操作会被拒绝，界面必须显示原因与重试，不能展示成空库。
  final bool restricted;

  FavoriteGroupUiGroup? groupById(String? groupId) {
    if (groupId == null) return null;
    for (final group in groups) {
      if (group.groupId == groupId) return group;
    }
    return null;
  }

  FavoriteGroupUiGroup? get defaultGroup => groupById(defaultGroupId);

  /// 某组的夹，按组内顺序（同序时按名称，保证稳定）。
  List<FavoriteGroupUiFolder> foldersOf(String groupId) {
    final result = [
      for (final folder in folders)
        if (folder.groupId == groupId) folder,
    ]..sort((a, b) {
        final byOrder = a.folderOrder.compareTo(b.folderOrder);
        if (byOrder != 0) return byOrder;
        return a.folderName.toLowerCase().compareTo(b.folderName.toLowerCase());
      });
    return List.unmodifiable(result);
  }

  int countOf(String folderName) => folderCounts[folderName] ?? 0;

  /// 夹属于哪个组；找不到按默认组解释（与数据层一致）。
  String groupIdOfFolder(String folderName) {
    for (final folder in folders) {
      if (folder.folderName == folderName) return folder.groupId;
    }
    return defaultGroupId;
  }
}

class FavoriteGroupUiGroup {
  const FavoriteGroupUiGroup({
    required this.groupId,
    required this.displayName,
    required this.groupOrder,
    required this.isDefault,
    required this.folderCount,
  });

  final String groupId;
  final String displayName;
  final int groupOrder;
  final bool isDefault;
  final int folderCount;
}

class FavoriteGroupUiFolder {
  const FavoriteGroupUiFolder({
    required this.folderName,
    required this.groupId,
    required this.folderOrder,
    required this.isPrimaryRoot,
    required this.count,
  });

  final String folderName;
  final String groupId;
  final int folderOrder;

  /// 该夹是否出现在主根（主库优先合并时以它为准）。
  final bool isPrimaryRoot;

  /// 该夹条目数。
  final int count;
}

/// 复制一个收藏夹的结果（数据层保证重试同 opId 不造第二副本）。
class FavoriteGroupUiCopyResult {
  const FavoriteGroupUiCopyResult({
    required this.opId,
    required this.folderName,
    required this.reusedExisting,
    required this.insertedRows,
  });

  final String opId;
  final String folderName;

  /// true = 这个 op 之前已提交过，本次是幂等复用（没有新副本）。
  final bool reusedExisting;
  final int insertedRows;
}

/// 可取消令牌（prepare 前可取消，之后继续完成）。
typedef FavoriteGroupUiToken = LocalFavoriteOperationToken;

/// 分组上下文不可用（受限/未就绪）。
///
/// **不是**数据层异常：它是"界面现在读不到可写的分组上下文"，语义是"明确
/// 失败 + 可重试"，而不是"当成空库"。
class FavoriteGroupUiUnavailable implements Exception {
  const FavoriteGroupUiUnavailable(this.message);
  final String message;
  @override
  String toString() => 'FavoriteGroupUiUnavailable: $message';
}

/// 分组结构操作的统一入口。
///
/// 所有方法直接转发到 [LocalFavoriteGroupService]；本类**不是**第二个数据层，
/// 只做类型收敛、受限判定与命名统一。
class FavoriteGroupUiBridge {
  FavoriteGroupUiBridge._();

  static LocalFavoriteGroupService get _service =>
      LocalFavoriteGroupService.instance;

  /// 就绪（幂等；已就绪不会重新 init，也不会重开两库）。
  static Future<void> ensureReady() => _service.ensureReady();

  /// 显式重试当前受限上下文的 journal 恢复，不以 ensureReady 代替。
  static Future<void> retryRecovery() => _service.retryRecovery();

  /// 受限原因（未受限为 null）。界面应原样展示并给重试。
  static String? get restrictionReason => _service.restrictionReason;

  /// 已提交快照；未就绪为 null。
  ///
  /// 注意：`null` 与"受限快照"是两种不同情况——前者还没读到，后者读到了但
  /// 不允许写。界面必须分开显示。
  static FavoriteGroupUiSnapshot? get snapshot {
    if (!_service.isReady) return null;
    return _adapt(_service.snapshot);
  }

  /// 结构提交事件。
  static Stream<FavoriteGroupUiSnapshot> get snapshots =>
      _service.snapshots.map(_adapt);

  static FavoriteGroupUiSnapshot _adapt(LocalFavoriteGroupSnapshot raw) {
    return FavoriteGroupUiSnapshot(
      revision: raw.revision,
      defaultGroupId: raw.defaultGroupId,
      restricted: raw.restricted,
      groups: [
        for (final group in raw.groups)
          FavoriteGroupUiGroup(
            groupId: group.groupId,
            displayName: group.displayName,
            groupOrder: group.groupOrder,
            isDefault: group.isDefault,
            folderCount: group.folderCount,
          ),
      ],
      folders: [
        for (final folder in raw.folders)
          FavoriteGroupUiFolder(
            folderName: folder.folderName,
            groupId: folder.groupId,
            folderOrder: folder.folderOrder,
            isPrimaryRoot: folder.isPrimaryRoot,
            count: folder.count,
          ),
      ],
      folderCounts: Map.unmodifiable(raw.folderCounts),
    );
  }

  // ── 组 ────────────────────────────────────────────────────────────────────

  static Future<String> createGroup(String name) => _service.createGroup(name);

  static Future<void> renameGroup(String groupId, String name) =>
      _service.renameGroup(groupId, name);

  /// 删除组。数据层会把**全部** binding（含休眠根）迁默认组并拒绝删默认组。
  static Future<void> deleteGroup(String groupId) =>
      _service.deleteGroup(groupId);

  static Future<void> reorderGroups(List<String> orderedGroupIds) =>
      _service.reorderGroups(orderedGroupIds);

  // ── 夹归属 / 复制 ─────────────────────────────────────────────────────────

  /// 移动夹归属（单条与批量同一入口）。只改归属，不搬物理库、不复制漫画。
  static Future<void> moveFolders({
    required Iterable<String> folders,
    required String targetGroupId,
  }) =>
      _service.moveFolders(folders: folders, targetGroupId: targetGroupId);

  /// 复制单个夹到目标组；[opId] 固定后重试复用，不造第二副本。
  static Future<FavoriteGroupUiCopyResult> copyFolder(
    String source, {
    required String targetGroupId,
    String? opId,
    FavoriteGroupUiToken? token,
    void Function(int completed, int total)? onProgress,
  }) async {
    final result = await _service.copyFolder(
      source,
      targetGroupId: targetGroupId,
      opId: opId,
      token: token,
      onProgress: onProgress,
    );
    return FavoriteGroupUiCopyResult(
      opId: result.opId,
      folderName: result.folderName,
      reusedExisting: result.reusedExisting,
      insertedRows: result.insertedRows,
    );
  }

  // ── 夹本身 ────────────────────────────────────────────────────────────────
  //
  // 新建/改名/删除夹**不在这里转发**：`LocalFavoritesManager` 的同名方法已经
  // 直接转发到组服务（见 `local_favorites_folders.dart`），再包一层就是第二个
  // 入口，容易出现"一处改了另一处没改"。界面统一调 manager 的旧名即可。
  //
  // 组内**排序**保留在这里：manager 没有按组排序的等价方法（旧 `updateOrder`
  // 是扁平的夹序表，语义不同）。

  /// 组内夹排序（仅当前组的夹名，按显示顺序）。
  static Future<void> reorderFolders(String groupId, List<String> names) =>
      _service.reorderFolders(groupId, names);
}
