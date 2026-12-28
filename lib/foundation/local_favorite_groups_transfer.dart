/// 收藏分组的**便携包格式**与**纯映射决策**。
///
/// 本文件只做三件事，且都不碰任何组库 / legacy 库连接：
///
/// 1. 定义便携 JSON（`local_favorite_groups.json`）的序列化与严格预校验。
/// 2. 把"包内组身份 → 本机组身份"的决策写成纯函数（同 ID 复用、异 ID 同名改名、
///    默认组固定映射）。
/// 3. 持久保存 durable import 的**不可变输入**（输入 DB 副本 + 组快照 + 目标 +
///    映射意图），使每个提交窗口失败后可以幂等重放。
///
/// ## 为什么不在这里开组库
///
/// 组库的 schema、根协调、pending journal、恢复与属主同步都归 F2 的组服务。
/// 本文件只产出**F2 可以直接消费的数据**：便携快照、目标组 ID、夹名→组 ID 的
/// 归属意图。任何"我偷偷改一下组库"的写法都会绕过 pending 隐藏与恢复，导致
/// 中断的导入被当成完成的导入。
///
/// ## 包内范围（§5.4.5）
///
/// - 可含**空组**（有组没有夹）。
/// - **不含** journal、绝对路径、其他受管根的归属。
/// - 只记录本次实际导出的那份 `local_favorite.db` 的夹归属与顺序。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'local_favorite_group_models.dart'
    show asciiLowerFavoriteGroupName, normalizeFavoriteGroupName;

/// 便携组格式版本。
///
/// 只在**不兼容**变更时递增；新增可选字段不递增。导入侧遇到大于
/// [kFavoriteGroupsPortableFormatVersion] 的版本必须明确失败，不能"尽力而为"地
/// 猜字段语义。
const int kFavoriteGroupsPortableFormatVersion = 1;

/// 便携 JSON 在包内的固定条目名。
const String kFavoriteGroupsPortableEntryName = 'local_favorite_groups.json';

/// 便携 JSON 的单文件上限（防御异常包把内存打爆）。
const int kFavoriteGroupsPortableMaxBytes = 4 * 1024 * 1024;

/// 预校验失败：包里的分组元数据不可用，导入必须整体拒绝。
class FavoriteGroupsPortableException implements Exception {
  FavoriteGroupsPortableException(this.message);

  final String message;

  @override
  String toString() => 'FavoriteGroupsPortableException: $message';
}

/// 一个组在便携包里的形态。
///
/// [groupId] 是**稳定身份**：来自组库第一次创建时生成的 ID，不是显示名，也不是
/// 顺序。同一个 origin 下同一个 groupId 永远指同一个逻辑组。
class FavoriteGroupPortableEntry {
  const FavoriteGroupPortableEntry({
    required this.groupId,
    required this.displayName,
    required this.groupOrder,
    required this.isDefault,
  });

  final String groupId;
  final String displayName;

  /// 组列表内的排序值（int，不是字符串）：跨包往返必须逐值相等。
  final int groupOrder;

  final bool isDefault;

  Map<String, Object?> toJson() => <String, Object?>{
        'group_id': groupId,
        'display_name': displayName,
        'group_order': groupOrder,
        'is_default': isDefault,
      };

  static FavoriteGroupPortableEntry fromJson(Map<String, dynamic> json) {
    final groupId = _readString(json, 'group_id');
    final displayName = _readString(json, 'display_name');
    final order = json['group_order'];
    if (order is! int) {
      throw FavoriteGroupsPortableException('组的 group_order 必须是整数：$groupId');
    }
    final isDefault = json['is_default'];
    if (isDefault is! bool) {
      throw FavoriteGroupsPortableException('组的 is_default 必须是布尔值：$groupId');
    }
    return FavoriteGroupPortableEntry(
      groupId: groupId,
      displayName: displayName,
      groupOrder: order,
      isDefault: isDefault,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is FavoriteGroupPortableEntry &&
      other.groupId == groupId &&
      other.displayName == displayName &&
      other.groupOrder == groupOrder &&
      other.isDefault == isDefault;

  @override
  int get hashCode => Object.hash(groupId, displayName, groupOrder, isDefault);

  @override
  String toString() => 'FavoriteGroupPortableEntry($groupId, $displayName, '
      '$groupOrder, default=$isDefault)';
}

/// 一个 legacy 夹在便携包里的形态。
///
/// [folderName] 是 legacy 库里"表即夹"的**表名**，也就是包内
/// `local_favorite.db` 的真实表名。它不是一个可长期依赖的身份（原应用可离线改名），
/// 只用于"这份包内的夹 → 目标库同名夹"的对应。
class FavoriteFolderPortableEntry {
  const FavoriteFolderPortableEntry({
    required this.folderName,
    required this.groupId,
    required this.folderOrder,
    String? entryToken,
  }) : entryToken = entryToken ?? folderName;

  final String folderName;

  /// 包内 source token：`local_favorite.db` 里这张表的稳定引用。
  ///
  /// 默认等于 [folderName]（"表即夹"下两者本就同源）。保留成独立字段是为了格式
  /// 演进时不必改 `folder_name` 的语义；**校验要求**：token 必须能在包内 legacy
  /// DB 的实际表清单里找到，否则视为包损坏（§5.4.6 "source token 完整性"）。
  final String entryToken;

  final String groupId;

  /// 组内夹序（int）。
  final int folderOrder;

  Map<String, Object?> toJson() => <String, Object?>{
        'folder_name': folderName,
        'entry_token': entryToken,
        'group_id': groupId,
        'folder_order': folderOrder,
      };

  static FavoriteFolderPortableEntry fromJson(Map<String, dynamic> json) {
    final order = json['folder_order'];
    if (order is! int) {
      throw FavoriteGroupsPortableException(
          '夹的 folder_order 必须是整数：${json['folder_name']}');
    }
    return FavoriteFolderPortableEntry(
      folderName: _readString(json, 'folder_name'),
      entryToken: _readString(json, 'entry_token'),
      groupId: _readString(json, 'group_id'),
      folderOrder: order,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is FavoriteFolderPortableEntry &&
      other.folderName == folderName &&
      other.entryToken == entryToken &&
      other.groupId == groupId &&
      other.folderOrder == folderOrder;

  @override
  int get hashCode => Object.hash(folderName, entryToken, groupId, folderOrder);
}

/// `local_favorite_groups.json` 的完整内容。
class FavoriteGroupsPortableSnapshot {
  FavoriteGroupsPortableSnapshot({
    required this.originId,
    required Iterable<FavoriteGroupPortableEntry> groups,
    required Iterable<FavoriteFolderPortableEntry> folders,
    this.formatVersion = kFavoriteGroupsPortableFormatVersion,
    this.producedAt,
  })  : groups = List<FavoriteGroupPortableEntry>.unmodifiable(groups),
        folders = List<FavoriteFolderPortableEntry>.unmodifiable(folders);

  final int formatVersion;

  /// 产出这份元数据的本机 store 身份。跨设备导入时用于区分"同一个组的旧副本"。
  final String originId;

  final List<FavoriteGroupPortableEntry> groups;
  final List<FavoriteFolderPortableEntry> folders;

  /// 产出时间（ISO 8601），仅诊断用，不参与任何决策。
  final String? producedAt;

  FavoriteGroupPortableEntry get defaultGroup {
    final matches = groups.where((group) => group.isDefault).toList();
    if (matches.length != 1) {
      throw FavoriteGroupsPortableException(
          '必须恰好有一个默认组，实际 ${matches.length} 个');
    }
    return matches.single;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'format_version': formatVersion,
        'origin_id': originId,
        if (producedAt != null) 'produced_at': producedAt,
        'groups': [for (final group in groups) group.toJson()],
        'folders': [for (final folder in folders) folder.toJson()],
      };

  Uint8List encode() => Uint8List.fromList(
        utf8.encode(jsonEncode(toJson())),
      );

  // ── 反序列化 ────────────────────────────────────────────────────────────

  /// 解析并**预校验**便携元数据。
  ///
  /// [knownLegacyFolderNames] 是包内 `local_favorite.db` 实际存在的用户表名集合。
  /// 传 null 表示不校验 token 完整性（仅供纯逻辑测试）。
  ///
  /// 会拒绝：未知高版本、JSON 结构非法、默认组缺失/多个、组 ID 为空或重复、
  /// 顺序非整数、夹引用不存在的组、token 与夹名不一致、夹名不在包内库中。
  static FavoriteGroupsPortableSnapshot decode(
    Uint8List bytes, {
    Set<String>? knownLegacyFolderNames,
  }) {
    if (bytes.length > kFavoriteGroupsPortableMaxBytes) {
      throw FavoriteGroupsPortableException('分组元数据超过上限');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException catch (error) {
      throw FavoriteGroupsPortableException('分组元数据不是合法 JSON：${error.message}');
    }
    if (decoded is! Map) {
      throw FavoriteGroupsPortableException('分组元数据顶层必须是对象');
    }
    final json = decoded.map((k, v) => MapEntry(k.toString(), v));
    final version = json['format_version'];
    if (version is! int) {
      throw FavoriteGroupsPortableException('缺少整数 format_version');
    }
    if (version < 1) {
      throw FavoriteGroupsPortableException('format_version 非法：$version');
    }
    if (version > kFavoriteGroupsPortableFormatVersion) {
      throw FavoriteGroupsPortableException('分组元数据版本 $version 高于本应用支持的 '
          '$kFavoriteGroupsPortableFormatVersion，请升级应用后再导入');
    }
    final originId = _readString(json, 'origin_id');
    final rawGroups = json['groups'];
    final rawFolders = json['folders'];
    if (rawGroups is! List || rawFolders is! List) {
      throw FavoriteGroupsPortableException('groups/folders 必须是数组');
    }

    final groups = <FavoriteGroupPortableEntry>[];
    final seenGroupIds = <String>{};
    for (final item in rawGroups) {
      if (item is! Map) {
        throw FavoriteGroupsPortableException('groups 元素必须是对象');
      }
      final group = FavoriteGroupPortableEntry.fromJson(
          item.map((k, v) => MapEntry(k.toString(), v)));
      if (!seenGroupIds.add(group.groupId)) {
        throw FavoriteGroupsPortableException('组 ID 重复：${group.groupId}');
      }
      groups.add(group);
    }
    if (groups.isEmpty) {
      throw FavoriteGroupsPortableException('分组元数据里没有任何组');
    }
    final defaultCount = groups.where((group) => group.isDefault).length;
    if (defaultCount != 1) {
      throw FavoriteGroupsPortableException('必须恰好有一个默认组，实际 $defaultCount 个');
    }
    final defaultName =
        groups.firstWhere((group) => group.isDefault).displayName;
    final seenNames = <String>{};
    for (final group in groups) {
      if (!seenNames.add(_favoriteGroupNameKey(group.displayName))) {
        throw FavoriteGroupsPortableException(
            '组显示名重复（按 NOCASE 等价）：${group.displayName}');
      }
    }
    // 默认组也要参与唯一性校验（组库侧同一条规则）。
    if (defaultName.trim().isEmpty) {
      throw FavoriteGroupsPortableException('默认组显示名为空');
    }

    final folders = <FavoriteFolderPortableEntry>[];
    final seenFolderNames = <String>{};
    final seenTokens = <String>{};
    for (final item in rawFolders) {
      if (item is! Map) {
        throw FavoriteGroupsPortableException('folders 元素必须是对象');
      }
      final folder = FavoriteFolderPortableEntry.fromJson(
          item.map((k, v) => MapEntry(k.toString(), v)));
      if (!seenGroupIds.contains(folder.groupId)) {
        throw FavoriteGroupsPortableException(
            '夹 ${folder.folderName} 引用了不存在的组 ${folder.groupId}');
      }
      if (!seenFolderNames.add(folder.folderName)) {
        throw FavoriteGroupsPortableException('夹重复出现：${folder.folderName}');
      }
      if (!seenTokens.add(folder.entryToken)) {
        throw FavoriteGroupsPortableException(
            '包内 source token 重复：${folder.entryToken}');
      }
      if (folder.entryToken != folder.folderName) {
        throw FavoriteGroupsPortableException(
            '夹 ${folder.folderName} 的 source token 与表名不一致');
      }
      if (knownLegacyFolderNames != null &&
          !knownLegacyFolderNames.contains(folder.folderName)) {
        throw FavoriteGroupsPortableException(
            '包内不存在夹表 ${folder.folderName}（source token 悬空）');
      }
      folders.add(folder);
    }

    return FavoriteGroupsPortableSnapshot(
      formatVersion: version,
      originId: originId,
      groups: groups,
      folders: folders,
      producedAt: json['produced_at']?.toString(),
    );
  }
}

/// 读一个必须非空的字符串字段；否则抛可读的格式错误。
String _readString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String || value.trim().isEmpty) {
    throw FavoriteGroupsPortableException('$key 必须是非空字符串');
  }
  return value;
}

/// 组显示名与实际 store 一致：先 trim，再按 SQLite NOCASE 只折叠 ASCII。
String _favoriteGroupNameKey(String name) =>
    asciiLowerFavoriteGroupName(normalizeFavoriteGroupName(name) ?? '');

// ── 稳定身份生成 ─────────────────────────────────────────────────────────────

/// 组 ID 前缀：区分"包内带来的一次性组"与"本机既有组"，便于诊断时一眼看出。
const String kImportedFavoriteGroupIdPrefix = 'grp-i-';

final Random _secureRandom = Random.secure();

/// 生成一个稳定的组 ID。
///
/// 用 128 bit 随机十六进制而不是自增序号：组 ID 会被写进便携包、跨设备往返，
/// 自增序号在两端都会撞车。（F2 的组库若已有自己的生成器，以 F2 为准；
/// 本函数只服务于本文件自校验与纯逻辑测试。）
String generateFavoriteGroupId({String prefix = 'grp-'}) {
  final buffer = StringBuffer(prefix);
  for (var i = 0; i < 4; i++) {
    buffer.write(
        _secureRandom.nextInt(0x10000).toRadixString(16).padLeft(4, '0'));
  }
  return buffer.toString();
}

// ── 映射决策（纯函数）──────────────────────────────────────────────────────

/// 本机目标侧已有的一组组。
class FavoriteGroupLocalEntry {
  const FavoriteGroupLocalEntry({
    required this.groupId,
    required this.displayName,
    required this.groupOrder,
    required this.isDefault,
  });

  final String groupId;
  final String displayName;
  final int groupOrder;
  final bool isDefault;
}

/// 单个包内组的映射结果。
class FavoriteGroupMapping {
  const FavoriteGroupMapping({
    required this.sourceGroupId,
    required this.targetGroupId,
    required this.targetDisplayName,
    required this.targetGroupOrder,
    required this.created,
    required this.adoptedPackageNameOrder,
    required this.reusedExistingMapping,
  });

  final String sourceGroupId;
  final String targetGroupId;
  final String targetDisplayName;
  final int targetGroupOrder;

  /// 本次需要在目标库新建这个组。
  final bool created;

  /// 采用了包内的显示名与顺序（仅默认组的"全新空目标"分支会为真）。
  final bool adoptedPackageNameOrder;

  /// 这条映射来自既有 `(origin_id, source_group_id)` 记录，而不是本次新算出。
  final bool reusedExistingMapping;

  @override
  String toString() => 'FavoriteGroupMapping($sourceGroupId → '
      '$targetGroupId "$targetDisplayName" order=$targetGroupOrder '
      'created=$created adopted=$adoptedPackageNameOrder '
      'reused=$reusedExistingMapping)';
}

/// 映射计划里"要在目标库落成的组"（已去重、按组序）。
///
/// 这是给组库 `upsertGroup` 用的最小描述，**不含**"本机原来有没有这个名字"这类
/// 需要读库才能回答的信息 —— 那些由组库的唯一性校验兜底。
class FavoriteGroupPlanTarget {
  const FavoriteGroupPlanTarget({
    required this.groupId,
    required this.displayName,
    required this.groupOrder,
  });

  final String groupId;
  final String displayName;
  final int groupOrder;

  @override
  bool operator ==(Object other) =>
      other is FavoriteGroupPlanTarget &&
      other.groupId == groupId &&
      other.displayName == displayName &&
      other.groupOrder == groupOrder;

  @override
  int get hashCode => Object.hash(groupId, displayName, groupOrder);

  @override
  String toString() =>
      'FavoriteGroupPlanTarget($groupId, $displayName, $groupOrder)';
}

/// 整包映射结果。
class FavoriteGroupsMappingPlan {
  const FavoriteGroupsMappingPlan({
    required this.mappings,
    required this.defaultGroupId,
    required this.adoptPackageDefaultNameOrder,
    required this.anomalies,
    this.folderTargetGroups = const <String, String>{},
  });

  final List<FavoriteGroupMapping> mappings;

  /// 本机默认组 ID（固定 ID 保护；包内默认组永远映射到它）。
  final String defaultGroupId;

  /// 本次是否采用了包内默认组的名字与顺序（仅"全新空目标"）。
  final bool adoptPackageDefaultNameOrder;

  /// 需要提示用户但不阻断导入的情况（例如包内组名与本机组名冲突被改名）。
  final List<String> anomalies;

  /// 夹名 → 目标组 ID。只含**包内出现过**的夹；未登记的夹如何归类由调用方决定
  /// （已有同名夹保本机组，新夹落默认组）。
  final Map<String, String> folderTargetGroups;

  FavoriteGroupMapping? mappingFor(String sourceGroupId) {
    for (final mapping in mappings) {
      if (mapping.sourceGroupId == sourceGroupId) return mapping;
    }
    return null;
  }

  /// 夹对应的目标组；包里没这个夹时返回 null（**不要**默认成默认组，
  /// 否则调用方无法区分"包内就该归默认组"与"包里没有这个夹"）。
  String? groupIdForFolder(String folderName) => folderTargetGroups[folderName];

  /// 本次要在目标库落成的组（按组序，去重）。
  List<FavoriteGroupPlanTarget> get groups {
    final byId = <String, FavoriteGroupPlanTarget>{};
    for (final mapping in mappings) {
      byId.putIfAbsent(
        mapping.targetGroupId,
        () => FavoriteGroupPlanTarget(
          groupId: mapping.targetGroupId,
          displayName: mapping.targetDisplayName,
          groupOrder: mapping.targetGroupOrder,
        ),
      );
    }
    final result = byId.values.toList()
      ..sort((a, b) {
        final diff = a.groupOrder.compareTo(b.groupOrder);
        return diff != 0 ? diff : a.groupId.compareTo(b.groupId);
      });
    return List<FavoriteGroupPlanTarget>.unmodifiable(result);
  }

  /// 需要在目标库**新建**的组 ID（复用同 ID/已有映射的不算）。
  Iterable<String> get createdGroupIds =>
      mappings.where((m) => m.created).map((m) => m.targetGroupId);

  Map<String, Object?> toJson() => <String, Object?>{
        'default_group_id': defaultGroupId,
        'adopt_package_default_name_order': adoptPackageDefaultNameOrder,
        'anomalies': anomalies,
        'folder_target_groups': folderTargetGroups,
        'mappings': [
          for (final mapping in mappings)
            <String, Object?>{
              'source_group_id': mapping.sourceGroupId,
              'target_group_id': mapping.targetGroupId,
              'target_display_name': mapping.targetDisplayName,
              'target_group_order': mapping.targetGroupOrder,
              'created': mapping.created,
              'adopted': mapping.adoptedPackageNameOrder,
              'reused': mapping.reusedExistingMapping,
            }
        ],
      };

  static FavoriteGroupsMappingPlan fromJson(Map<String, dynamic> json) {
    final rawFolders = json['folder_target_groups'];
    return FavoriteGroupsMappingPlan(
      mappings: [
        for (final item in (json['mappings'] as List? ?? const []))
          FavoriteGroupMapping(
            sourceGroupId: (item as Map)['source_group_id']?.toString() ?? '',
            targetGroupId: item['target_group_id']?.toString() ?? '',
            targetDisplayName: item['target_display_name']?.toString() ?? '',
            targetGroupOrder: item['target_group_order'] as int? ?? 0,
            created: item['created'] == true,
            adoptedPackageNameOrder: item['adopted'] == true,
            reusedExistingMapping: item['reused'] == true,
          ),
      ],
      defaultGroupId: json['default_group_id']?.toString() ?? '',
      adoptPackageDefaultNameOrder:
          json['adopt_package_default_name_order'] == true,
      anomalies: [
        for (final item in (json['anomalies'] as List? ?? const []))
          item.toString(),
      ],
      folderTargetGroups: rawFolders is Map
          ? <String, String>{
              for (final entry in rawFolders.entries)
                entry.key.toString(): entry.value.toString(),
            }
          : const <String, String>{},
    );
  }
}

/// 计算"包内组 → 本机组"的映射（纯函数，可单测）。
///
/// ## 规则（§5.4.7 / §5.4.8）
///
/// 1. **默认组**永远映射到 [localDefaultGroupId]，绝不新建第二个默认组。
/// 2. **已有映射** `(originId, sourceGroupId)` 优先复用；不因包内改名而认成新身份。
/// 3. **同 ID** 已存在于本机：视为同一组，**保本机名/序**，只登记映射。
/// 4. **不同 ID 但同名**：生成唯一名 `原名（导入）`、`原名（导入2）`…，并分配一个
///    一次性本机 ID；同一个包重复导入时复用同一映射（不会每导一次多一个组）。
/// 5. 其余：直接用包内 ID 建组、用包内名与序。
///
/// 名称唯一性按 **NOCASE 等价**判断，与组库侧的 SQLite NOCASE 校验收敛。
///
/// [existingMappings] 为 `sourceGroupId → targetGroupId`（键已按 origin 过滤）。
/// [takenGroupIds] 是本机已占用的组 ID（含默认组）。
/// [takenNames] 是本机已占用的显示名（含默认组）。
FavoriteGroupsMappingPlan planFavoriteGroupMappings({
  required FavoriteGroupsPortableSnapshot snapshot,
  required Iterable<FavoriteGroupLocalEntry> localGroups,
  required String localDefaultGroupId,
  Map<String, String> existingMappings = const <String, String>{},
  Iterable<String> takenGroupIds = const <String>[],
  Iterable<String> takenNames = const <String>[],
  bool targetIsFreshEmpty = false,
  String Function()? idGenerator,
}) {
  final locals = localGroups.toList(growable: false);
  final localById = <String, FavoriteGroupLocalEntry>{
    for (final group in locals) group.groupId: group,
  };
  final takenIds = <String>{...takenGroupIds, ...localById.keys};
  final takenLowerNames = <String>{
    ...takenNames.map(_favoriteGroupNameKey),
    ...locals.map((group) => _favoriteGroupNameKey(group.displayName)),
  };
  final defaultLocal = localById[localDefaultGroupId] ??
      FavoriteGroupLocalEntry(
        groupId: localDefaultGroupId,
        displayName: '',
        groupOrder: 0,
        isDefault: true,
      );
  // 默认组的当前名也算占用，防止导入组与默认组同名。
  if (defaultLocal.displayName.trim().isNotEmpty) {
    takenLowerNames.add(_favoriteGroupNameKey(defaultLocal.displayName));
  }

  final nextId = idGenerator ?? (() => generateFavoriteGroupId());
  final mappings = <FavoriteGroupMapping>[];
  final anomalies = <String>[];

  // 默认组优先处理：它的"采用包内名序"会影响后续组的冲突判定。
  final sourceDefault = snapshot.defaultGroup;
  var adoptDefaultNameOrder = false;
  var localDefaultName = defaultLocal.displayName;
  var localDefaultOrder = defaultLocal.groupOrder;
  if (targetIsFreshEmpty) {
    // 只有"目标 legacy 无夹、组库只有未被用户改过的默认组、且无既有导入"才走到
    // 这里：采用包内默认名/序，保证全新 roundtrip 逐字一致。
    adoptDefaultNameOrder = true;
    localDefaultName = normalizeFavoriteGroupName(sourceDefault.displayName)!;
    localDefaultOrder = sourceDefault.groupOrder;
    takenLowerNames
      ..remove(_favoriteGroupNameKey(defaultLocal.displayName))
      ..add(_favoriteGroupNameKey(sourceDefault.displayName));
  }
  mappings.add(FavoriteGroupMapping(
    sourceGroupId: sourceDefault.groupId,
    targetGroupId: localDefaultGroupId,
    targetDisplayName: localDefaultName,
    targetGroupOrder: localDefaultOrder,
    created: false,
    adoptedPackageNameOrder: adoptDefaultNameOrder,
    reusedExistingMapping: false,
  ));

  // 非默认组按包内顺序处理，保证 `（导入2）` 的编号与包内次序一致。
  final orderedSourceGroups =
      snapshot.groups.where((group) => !group.isDefault).toList()
        ..sort((a, b) {
          final diff = a.groupOrder.compareTo(b.groupOrder);
          return diff != 0 ? diff : a.groupId.compareTo(b.groupId);
        });

  var appendOrder = _nextAppendOrder(locals, localDefaultOrder);
  for (final source in orderedSourceGroups) {
    final mapped = existingMappings[source.groupId];
    if (mapped != null && mapped.trim().isNotEmpty) {
      final existing = localById[mapped];
      mappings.add(FavoriteGroupMapping(
        sourceGroupId: source.groupId,
        targetGroupId: mapped,
        targetDisplayName: existing?.displayName ?? source.displayName,
        targetGroupOrder: existing?.groupOrder ?? appendOrder++,
        created: false,
        adoptedPackageNameOrder: false,
        reusedExistingMapping: true,
      ));
      takenIds.add(mapped);
      continue;
    }

    final sameId = localById[source.groupId];
    if (sameId != null) {
      // 同 ID：保本机名/序，只登记映射（不因包内改名而改本机组名）。
      if (sameId.displayName != source.displayName) {
        anomalies.add('组「${source.displayName}」与本机组 ID 相同但名称不同，'
            '保留本机名称「${sameId.displayName}」');
      }
      mappings.add(FavoriteGroupMapping(
        sourceGroupId: source.groupId,
        targetGroupId: sameId.groupId,
        targetDisplayName: sameId.displayName,
        targetGroupOrder: sameId.groupOrder,
        created: false,
        adoptedPackageNameOrder: false,
        reusedExistingMapping: false,
      ));
      continue;
    }

    final desiredLower = _favoriteGroupNameKey(source.displayName);
    if (!takenLowerNames.contains(desiredLower) &&
        !takenIds.contains(source.groupId)) {
      // 无冲突：用包内 ID + 包内名，直接建组。
      takenIds.add(source.groupId);
      takenLowerNames.add(desiredLower);
      mappings.add(FavoriteGroupMapping(
        sourceGroupId: source.groupId,
        targetGroupId: source.groupId,
        targetDisplayName: normalizeFavoriteGroupName(source.displayName)!,
        targetGroupOrder:
            targetIsFreshEmpty ? source.groupOrder : appendOrder++,
        created: true,
        adoptedPackageNameOrder: false,
        reusedExistingMapping: false,
      ));
      continue;
    }

    // 异 ID 同名（或 ID 被占用）：生成一次性唯一名与一次性本机 ID。
    final uniqueName = _uniqueImportedName(
      base: source.displayName,
      takenLowerNames: takenLowerNames,
    );
    var id = nextId();
    while (takenIds.contains(id)) {
      id = nextId();
    }
    takenIds.add(id);
    takenLowerNames.add(_favoriteGroupNameKey(uniqueName));
    anomalies.add('组「${source.displayName}」与本机已有组同名，'
        '已作为「$uniqueName」导入');
    mappings.add(FavoriteGroupMapping(
      sourceGroupId: source.groupId,
      targetGroupId: id,
      targetDisplayName: uniqueName,
      targetGroupOrder: targetIsFreshEmpty ? source.groupOrder : appendOrder++,
      created: true,
      adoptedPackageNameOrder: false,
      reusedExistingMapping: false,
    ));
  }

  // 夹 → 目标组：按**已决策的组映射**翻译包内每个夹的归属。
  // 只登记包内真实出现过的夹；包外（本机独有）的夹不在这里出现，由调用方
  // 保本机组或落默认组。
  //
  // 夹引用的组一定在 `mappings` 里（decode 已校验每个夹的 group_id 都属于包内组，
  // 而每个包内组都产出一条 mapping）；这里的回落只防"调用方传了手工构造的
  // snapshot 且组不在 mappings 里"，此时按默认组处理，与 F2 的缺省语义一致。
  final folderTargetGroups = <String, String>{};
  for (final folder in snapshot.folders) {
    final target = mappings
        .firstWhere(
          (mapping) => mapping.sourceGroupId == folder.groupId,
          orElse: () => FavoriteGroupMapping(
            sourceGroupId: folder.groupId,
            targetGroupId: localDefaultGroupId,
            targetDisplayName: localDefaultName,
            targetGroupOrder: localDefaultOrder,
            created: false,
            adoptedPackageNameOrder: false,
            reusedExistingMapping: false,
          ),
        )
        .targetGroupId;
    folderTargetGroups[folder.folderName] = target;
  }

  return FavoriteGroupsMappingPlan(
    mappings: mappings,
    defaultGroupId: localDefaultGroupId,
    adoptPackageDefaultNameOrder: adoptDefaultNameOrder,
    anomalies: anomalies,
    folderTargetGroups: folderTargetGroups,
  );
}

/// `原名（导入）`、`原名（导入2）`… 的第一可用名。
String _uniqueImportedName({
  required String base,
  required Set<String> takenLowerNames,
}) {
  final trimmed = base.trim().isEmpty ? '导入组' : base.trim();
  String candidate = '$trimmed（导入）';
  var index = 2;
  while (takenLowerNames.contains(_favoriteGroupNameKey(candidate))) {
    candidate = '$trimmed（导入$index）';
    index++;
  }
  return candidate;
}

int _nextAppendOrder(
  List<FavoriteGroupLocalEntry> locals,
  int defaultOrder,
) {
  var maxOrder = defaultOrder;
  for (final group in locals) {
    if (group.groupOrder > maxOrder) maxOrder = group.groupOrder;
  }
  return maxOrder + 1;
}

// ── 不可变导入输入 ─────────────────────────────────────────────────────────

/// 组库固定默认组 ID。
///
/// 组库侧由 F2 拥有；这里只固定**协议常量**：包内默认组无论 ID 是什么，
/// 目标永远是本机这个默认组（永不新建第二个默认组）。F2 冻结时若采用不同字面量，
/// 只需改这一处，portable 格式不变。
const String kFavoriteGroupsBuiltInDefaultId = 'default';

/// 一次导入的**不可变输入**：输入库副本、组快照、固定目标、已决策映射。
///
/// ## 这不是 op 状态机
///
/// 阶段推进（prepare → 每个物理库 commit → metadata/committed → 属主与刷新 →
/// 终态清理）、pending 隐藏、journal 生命周期与启动恢复**全部归 F2**。
/// 本类只是"崩溃后还能拿到同一份输入"的载体：读回来交给 F2 重放，
/// 自身不带任何"现在进行到第几步"的判断。
///
/// ## 为什么映射也要持久
///
/// 映射一旦按 `(origin_id, source_group_id)` 决定，重放时就不能重新随机取名 ——
/// 否则同一份包重试两次会多出一个 `（导入2）` 组。所以输入清单里固定记录
/// [plan]；重放只读它，不再重新决策。
class FavoriteGroupsImportInputs {
  const FavoriteGroupsImportInputs({
    required this.opId,
    required this.targetRootPath,
    required this.targetLegacyDatabasePath,
    required this.snapshot,
    this.plan,
    required this.createdAtIso,
    this.groupDatabasePath,
    this.packageLegacyBytes,
    this.portableGroupsBytes,
    this.legacyDatabaseSha256,
    this.groupsSnapshotSha256,
  });

  final String opId;

  /// 导入目标物理根（规范化绝对路径）。**必须**是 `App.dataPath`，
  /// 不跟随 ambient mode/override（§5.4.4）。
  final String targetRootPath;

  final String targetLegacyDatabasePath;

  /// 与 [targetRootPath] 匹配的组库绝对路径（由 F2 的根发现填；null 表示
  /// 该目标暂无组库上下文，由 F2 按"显式创建"处理）。
  final String? groupDatabasePath;

  /// 不可变组快照（导入只读它，不再读包）。
  final FavoriteGroupsPortableSnapshot snapshot;

  /// 原始 `local_favorite_groups.json` 字节；旧调用可省略，由 snapshot 编码填充。
  final Uint8List? portableGroupsBytes;

  /// 已决策的映射。
  ///
  /// T 落盘时通常为 null（不知道本机现有组）；F2 决策后可以回写一份带 plan 的
  /// 输入清单，使**之后的重放**不再重新决策。为 null 表示"尚未决策"。
  final FavoriteGroupsMappingPlan? plan;

  final String createdAtIso;

  /// 归一化后的 legacy 库字节。何时丢弃由 F2 判定（本文件不判断）。
  final Uint8List? packageLegacyBytes;

  /// 持久副本字节的 SHA-256。旧未带摘要记录不可验证，不得用于重放。
  final String? legacyDatabaseSha256;
  final String? groupsSnapshotSha256;

  FavoriteGroupsImportInputs copyWith({
    Uint8List? packageLegacyBytes,
    Uint8List? portableGroupsBytes,
    bool clearPackageLegacyBytes = false,
    String? groupDatabasePath,
    FavoriteGroupsMappingPlan? plan,
    String? legacyDatabaseSha256,
    String? groupsSnapshotSha256,
  }) {
    return FavoriteGroupsImportInputs(
      opId: opId,
      targetRootPath: targetRootPath,
      targetLegacyDatabasePath: targetLegacyDatabasePath,
      groupDatabasePath: groupDatabasePath ?? this.groupDatabasePath,
      snapshot: snapshot,
      portableGroupsBytes: portableGroupsBytes ?? this.portableGroupsBytes,
      plan: plan ?? this.plan,
      createdAtIso: createdAtIso,
      packageLegacyBytes: clearPackageLegacyBytes
          ? null
          : (packageLegacyBytes ?? this.packageLegacyBytes),
      legacyDatabaseSha256: legacyDatabaseSha256 ?? this.legacyDatabaseSha256,
      groupsSnapshotSha256: groupsSnapshotSha256 ?? this.groupsSnapshotSha256,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'op_id': opId,
        'target_root': targetRootPath,
        'target_legacy_db': targetLegacyDatabasePath,
        'group_db': groupDatabasePath,
        'created_at': createdAtIso,
        'format_version': snapshot.formatVersion,
        'origin_id': snapshot.originId,
        if (snapshot.producedAt != null) 'produced_at': snapshot.producedAt,
        'groups': [for (final group in snapshot.groups) group.toJson()],
        'folders': [for (final folder in snapshot.folders) folder.toJson()],
        if (legacyDatabaseSha256 != null) 'legacy_sha256': legacyDatabaseSha256,
        if (groupsSnapshotSha256 != null) 'groups_sha256': groupsSnapshotSha256,
        if (plan != null) 'plan': plan!.toJson(),
      };

  static FavoriteGroupsImportInputs fromJson(Map<String, dynamic> json) {
    final snapshotJson = <String, Object?>{
      'format_version': json['format_version'],
      'origin_id': json['origin_id'],
      if (json.containsKey('produced_at')) 'produced_at': json['produced_at'],
      'groups': json['groups'],
      'folders': json['folders'],
    };
    final snapshot = FavoriteGroupsPortableSnapshot.decode(
      Uint8List.fromList(utf8.encode(jsonEncode(snapshotJson))),
    );
    final rawPlan = json['plan'];
    return FavoriteGroupsImportInputs(
      opId: json['op_id']?.toString() ?? '',
      targetRootPath: json['target_root']?.toString() ?? '',
      targetLegacyDatabasePath: json['target_legacy_db']?.toString() ?? '',
      groupDatabasePath: json['group_db']?.toString(),
      snapshot: snapshot,
      plan: rawPlan is Map
          ? FavoriteGroupsMappingPlan.fromJson(
              rawPlan.map((k, v) => MapEntry(k.toString(), v)))
          : null,
      createdAtIso: json['created_at']?.toString() ?? '',
      legacyDatabaseSha256: json['legacy_sha256']?.toString(),
      groupsSnapshotSha256: json['groups_sha256']?.toString(),
    );
  }
}

/// durable 导入输入的落盘仓库（**被动**：只存/取，不判断阶段、不做恢复）。
///
/// ## 边界
///
/// - 本类**不是** op 状态机：谁先 prepare、每个物理库何时 commit、pending 何时隐藏、
///   何时清理，全部由 F2 的导入协调决定。
/// - 本类**不**自己扫描目录做"启动恢复"：那是 F2 的 pending context index 的职责。
///   这里只提供 [read]、[listInputs] 这类被动查询，供 F2 在它自己的恢复流程里调用。
/// - 写入是**幂等**的：同一 op_id 的相同输入返回既有记录，不同输入明确冲突。
class FavoriteGroupsImportInputStore {
  FavoriteGroupsImportInputStore(this.directoryPath, {this.debugIoHook});

  /// 测试用 IO 故障点：afterOpen、beforeFlush、beforePublish、beforeDelete。
  final Future<void> Function(String path, String point)? debugIoHook;

  /// 记录目录（通常位于 `App.dataPath` 下本应用专用目录）。
  final String directoryPath;

  Future<void> ensureReady() async {
    await Directory(directoryPath).create(recursive: true);
  }

  String inputPath(String opId) => p.join(directoryPath, '$opId.json');

  String legacyCopyPath(String opId) =>
      p.join(directoryPath, '$opId.legacy.db');

  String groupsCopyPath(String opId) =>
      p.join(directoryPath, '$opId.groups.json');

  /// 仅记录未发布资源的清理所有权，不用于恢复 merge 或判断导入阶段。
  String unpublishedCleanupPath(String opId) =>
      p.join(directoryPath, '$opId.unpublished.json');

  List<String> _operationPaths(String opId) => <String>[
        legacyCopyPath(opId),
        groupsCopyPath(opId),
        inputPath(opId),
      ];

  /// 持久化不可变输入。
  ///
  /// legacy 副本与原始 groups JSON 副本先原子写入，带两项摘要和固定目标的 manifest
  /// 最后写。已有 manifest 先严格校验；同 op 的不同输入不得覆盖原副本。
  Future<FavoriteGroupsImportInputs> prepare(
    FavoriteGroupsImportInputs inputs, {
    required Uint8List legacyDatabaseBytes,
    Uint8List? portableGroupsBytes,
  }) async {
    _validateOpId(inputs.opId);
    if (inputs.createdAtIso.trim().isEmpty) {
      throw FavoriteGroupsImportException('导入输入缺少创建时间');
    }
    await ensureReady();
    final root = _canonicalPath(inputs.targetRootPath);
    final targetDatabase = _canonicalPath(inputs.targetLegacyDatabasePath);
    final groupDatabase = inputs.groupDatabasePath == null
        ? null
        : _canonicalPath(inputs.groupDatabasePath!);
    _validateTarget(root, targetDatabase);
    final legacyBytes = Uint8List.fromList(legacyDatabaseBytes);
    final groupsBytes = Uint8List.fromList(
      portableGroupsBytes ??
          inputs.portableGroupsBytes ??
          inputs.snapshot.encode(),
    );
    final decodedSnapshot = FavoriteGroupsPortableSnapshot.decode(groupsBytes);
    if (!_sameSnapshot(decodedSnapshot, inputs.snapshot)) {
      throw FavoriteGroupsImportException(
          'portable groups 字节与输入快照不一致：${inputs.opId}');
    }
    final legacyDigest = _digestBytes(legacyBytes);
    final groupsDigest = _digestBytes(groupsBytes);
    final manifest = File(inputPath(inputs.opId));
    if (await manifest.exists()) {
      final existing = await read(
        inputs.opId,
        expectedTargetRootPath: root,
        expectedTargetLegacyDatabasePath: targetDatabase,
      );
      if (existing == null ||
          existing.groupDatabasePath != groupDatabase ||
          existing.legacyDatabaseSha256 != legacyDigest ||
          existing.groupsSnapshotSha256 != groupsDigest ||
          !_sameSnapshot(existing.snapshot, inputs.snapshot)) {
        throw FavoriteGroupsImportException(
            '同一 op_id 已绑定不同导入内容或目标，拒绝覆盖：${inputs.opId}');
      }
      return existing;
    }

    // 上次清理失败留下的**自有**残留：凭据只列本 op 的固定文件名，验证通过后
    // 先回收再继续，同一 op 才能重试成功（不能因为一次 delete 故障永久卡死）。
    // 凭据本身非法时不猜、不删，交给调用方按"未验证产物"拒绝。
    await _reclaimUnpublishedResiduals(inputs.opId);
    final newOperationPaths = <String>[
      for (final path in _operationPaths(inputs.opId)) ...[
        path,
        '$path.staging'
      ],
      unpublishedCleanupPath(inputs.opId),
      '${unpublishedCleanupPath(inputs.opId)}.staging',
    ];
    for (final path in newOperationPaths) {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw FavoriteGroupsImportException(
            '导入 op_id 存在未验证产物，拒绝覆盖（${inputs.opId}）：$path');
      }
    }
    final prepared = FavoriteGroupsImportInputs(
      opId: inputs.opId,
      targetRootPath: root,
      targetLegacyDatabasePath: targetDatabase,
      groupDatabasePath: groupDatabase,
      snapshot: inputs.snapshot,
      portableGroupsBytes: groupsBytes,
      plan: inputs.plan,
      createdAtIso: inputs.createdAtIso,
      packageLegacyBytes: legacyBytes,
      legacyDatabaseSha256: legacyDigest,
      groupsSnapshotSha256: groupsDigest,
    );
    try {
      await _writeAtomic(legacyCopyPath(inputs.opId), legacyBytes);
      await _writeAtomic(groupsCopyPath(inputs.opId), groupsBytes);
      await _writeAtomic(
        inputPath(inputs.opId),
        utf8.encode(jsonEncode(prepared.toJson())),
      );
      return prepared;
    } catch (error, stack) {
      await _cleanupUnpublished(inputs.opId, error);
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// 回写已决策的映射（F2 决策后调用，使后续重放不再重新决策）。
  Future<void> writePlan(String opId, FavoriteGroupsMappingPlan plan) async {
    final inputs = await read(opId);
    if (inputs == null) {
      throw FavoriteGroupsImportException('导入输入清单不存在：$opId');
    }
    final next = inputs.copyWith(plan: plan);
    await _writeAtomic(
      inputPath(opId),
      utf8.encode(jsonEncode(next.toJson())),
    );
  }

  /// 读回指定 op 的输入；缺少清单返回 null，缺少/不匹配的证据明确失败。
  ///
  /// 目录里只有**清理凭据**（`unpublished.json`）时，说明上次 prepare 失败且
  /// finally 删除没做完：这既不是可重放输入，也不该永久挡住同一 op。调用
  /// [discard] 收尾即可（它按凭据里的固定文件名清理），随后 [prepare] 可继续。
  Future<FavoriteGroupsImportInputs?> read(
    String opId, {
    String? expectedTargetRootPath,
    String? expectedTargetLegacyDatabasePath,
  }) async {
    _validateOpId(opId);
    final manifest = File(inputPath(opId));
    if (!await manifest.exists()) {
      if (await File(unpublishedCleanupPath(opId)).exists()) {
        throw FavoriteGroupsImportException(
            '导入输入尚未发布（只有清理凭据，先 discard 同一 op 收尾）：'
            '${unpublishedCleanupPath(opId)}');
      }
      return null;
    }
    try {
      final decoded = jsonDecode(await manifest.readAsString());
      if (decoded is! Map) {
        throw FavoriteGroupsImportException('导入输入清单损坏：$opId');
      }
      for (final key in <String>[
        'op_id',
        'target_root',
        'target_legacy_db',
        'created_at',
      ]) {
        if (decoded[key] is! String || (decoded[key] as String).isEmpty) {
          throw FavoriteGroupsImportException('导入输入清单 $key 非法：$opId');
        }
      }
      if (decoded['group_db'] != null && decoded['group_db'] is! String) {
        throw FavoriteGroupsImportException('导入输入清单 group_db 非法：$opId');
      }
      if (decoded['plan'] != null && decoded['plan'] is! Map) {
        throw FavoriteGroupsImportException('导入输入清单 plan 非法：$opId');
      }
      final inputs = FavoriteGroupsImportInputs.fromJson(
          decoded.map((k, v) => MapEntry(k.toString(), v)));
      if (inputs.opId != opId) {
        throw FavoriteGroupsImportException('导入输入清单 op_id 不匹配：$opId');
      }
      final root = _canonicalPath(inputs.targetRootPath);
      final targetDatabase = _canonicalPath(inputs.targetLegacyDatabasePath);
      _validateTarget(root, targetDatabase);
      if (inputs.targetRootPath != root ||
          inputs.targetLegacyDatabasePath != targetDatabase ||
          (inputs.groupDatabasePath != null &&
              inputs.groupDatabasePath !=
                  _canonicalPath(inputs.groupDatabasePath!))) {
        throw FavoriteGroupsImportException('导入输入清单目标路径未规范化：$opId');
      }
      if (expectedTargetRootPath != null &&
          root != _canonicalPath(expectedTargetRootPath)) {
        throw FavoriteGroupsImportException('导入输入根目录与请求不匹配：$opId');
      }
      if (expectedTargetLegacyDatabasePath != null &&
          targetDatabase != _canonicalPath(expectedTargetLegacyDatabasePath)) {
        throw FavoriteGroupsImportException('导入输入目标数据库与请求不匹配：$opId');
      }
      final legacyDigest = inputs.legacyDatabaseSha256;
      final groupsDigest = inputs.groupsSnapshotSha256;
      if (!_isSha256(legacyDigest) || !_isSha256(groupsDigest)) {
        throw FavoriteGroupsImportException('导入输入缺少可验证摘要：$opId');
      }
      final legacyFile = File(legacyCopyPath(opId));
      final groupsFile = File(groupsCopyPath(opId));
      if (!await legacyFile.exists() || !await groupsFile.exists()) {
        throw FavoriteGroupsImportException('导入输入副本缺失：$opId');
      }
      final legacyBytes = await legacyFile.readAsBytes();
      final groupsBytes = await groupsFile.readAsBytes();
      if (_digestBytes(legacyBytes) != legacyDigest ||
          _digestBytes(groupsBytes) != groupsDigest) {
        throw FavoriteGroupsImportException('导入输入副本摘要不匹配：$opId');
      }
      final copiedSnapshot = FavoriteGroupsPortableSnapshot.decode(groupsBytes);
      if (!_sameSnapshot(copiedSnapshot, inputs.snapshot)) {
        throw FavoriteGroupsImportException('组快照副本与输入清单不匹配：$opId');
      }
      return inputs.copyWith(
        packageLegacyBytes: Uint8List.fromList(legacyBytes),
        portableGroupsBytes: Uint8List.fromList(groupsBytes),
      );
    } on FavoriteGroupsImportException {
      rethrow;
    } catch (error) {
      throw FavoriteGroupsImportException('导入输入清单或副本无法验证：$opId（$error）');
    }
  }

  /// 列出目录里所有可读的输入清单（**不**判断哪些还没做完）。
  ///
  /// 由 F2 决定拿这些去做什么；本类不假设"存在即未完成"。
  Future<List<FavoriteGroupsImportInputs>> listInputs() async {
    final dir = Directory(directoryPath);
    if (!await dir.exists()) return const <FavoriteGroupsImportInputs>[];
    final result = <FavoriteGroupsImportInputs>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (!name.endsWith('.json')) continue;
      // 组快照副本不是输入清单本体。
      if (name.endsWith('.groups.json') || name.endsWith('.unpublished.json')) {
        continue;
      }
      final opId = name.substring(0, name.length - '.json'.length);
      final inputs = await read(opId);
      if (inputs != null) result.add(inputs);
    }
    result.sort((a, b) => a.createdAtIso.compareTo(b.createdAtIso));
    return result;
  }

  /// 丢弃指定 op 的输入副本与清单（F2 判定该 op 已终态后调用）。
  ///
  /// 删除副本失败必须抛出，调用方才能保留恢复索引并重试清理。可重复调用：同一
  /// op 的 `manifest` 已删、只剩 `unpublished.json` 清理凭据时，按凭据里**只含
  /// basename** 的固定文件名继续收尾，不必重新导入。
  Future<void> discard(String opId) async {
    _validateOpId(opId);
    await _reclaimUnpublishedResiduals(opId);
    for (final path in _operationPaths(opId)) {
      await _deleteRequired('$path.staging');
      await _deleteRequired(path);
    }
    await _deleteRequired('${unpublishedCleanupPath(opId)}.staging');
    await _deleteRequired(unpublishedCleanupPath(opId));
  }

  /// 按未发布凭据回收本 op 的**自有**残留；凭据最后删，失败仍保留供下次重试。
  ///
  /// 只删凭据里列出的固定文件名（已在 [_validatedUnpublishedResiduals] 校验为
  /// 本 op 的 `_operationPaths` 基名），不做目录扫描，也不碰其它 op 的文件。
  /// 没有凭据时只回收本层的 `.staging` scratch，不猜任何其它文件。
  Future<void> _reclaimUnpublishedResiduals(String opId) async {
    final evidenceScratch = '${unpublishedCleanupPath(opId)}.staging';
    final names = await _validatedUnpublishedResiduals(opId);
    if (names == null) {
      await _deleteRequired(evidenceScratch);
      return;
    }
    for (final name in names) {
      await _deleteRequired(p.join(directoryPath, name));
    }
    await _deleteRequired(evidenceScratch);
    await _deleteRequired(unpublishedCleanupPath(opId));
  }

  /// 校验未发布清理凭据；没有凭据返回 null，凭据非法直接抛出且不删任何文件。
  ///
  /// 凭据只允许出现本 op 的固定文件名（含 `.staging`），不接受路径、通配或其它
  /// op 的名字：它是"这些文件由本 op 创建"的最小证据，不是目录扫描清单。
  Future<List<String>?> _validatedUnpublishedResiduals(String opId) async {
    final evidencePath = unpublishedCleanupPath(opId);
    final evidence = File(evidencePath);
    if (!await evidence.exists()) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(await evidence.readAsString());
    } catch (error) {
      throw FavoriteGroupsImportException('未发布输入的清理所有权证据无法解析：$opId（$error）');
    }
    final expectedNames = _operationPaths(opId)
        .expand(
            (path) => <String>[p.basename(path), '${p.basename(path)}.staging'])
        .toSet();
    if (decoded is! Map ||
        decoded['kind'] != 'unpublished_favorite_group_inputs' ||
        decoded['op_id'] != opId ||
        decoded['paths'] is! List ||
        (decoded['paths'] as List)
            .any((name) => name is! String || !expectedNames.contains(name))) {
      throw FavoriteGroupsImportException('未发布输入的清理所有权证据非法：$opId');
    }
    return <String>[
      for (final name in decoded['paths'] as List) name as String,
    ];
  }

  Future<void> _cleanupUnpublished(String opId, Object originalError) async {
    // manifest 一旦存在就不再由 prepare 失败出口删输入，交已有 owner 处理。
    if (await FileSystemEntity.type(inputPath(opId), followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FavoriteGroupsImportException('输入准备失败：$originalError；'
          'manifest 已发布或被占用，保留全部输入供既有 owner 验证：${inputPath(opId)}');
    }
    final failures = <String>[];
    for (final path in _operationPaths(opId)) {
      for (final candidate in <String>['$path.staging', path]) {
        try {
          await _deleteRequired(candidate);
        } catch (error) {
          failures.add('$candidate：$error');
        }
      }
    }
    if (failures.isEmpty) return;
    final evidencePath = unpublishedCleanupPath(opId);
    try {
      await _writeAtomic(
          evidencePath,
          utf8.encode(jsonEncode(<String, Object?>{
            'kind': 'unpublished_favorite_group_inputs',
            'op_id': opId,
            'paths': <String>[
              for (final path in _operationPaths(opId)) ...[
                p.basename(path),
                '${p.basename(path)}.staging',
              ],
            ],
          })));
    } catch (evidenceError) {
      throw FavoriteGroupsImportException('输入准备失败：$originalError；'
          '未发布资源清理失败：${failures.join('；')}；'
          '清理证据也未能持久化（$evidencePath）：$evidenceError');
    }
    throw FavoriteGroupsImportException('输入准备失败：$originalError；'
        '未发布资源清理待重试（$evidencePath）：${failures.join('；')}');
  }

  Future<void> _writeAtomic(String path, List<int> bytes) async {
    final target = File(path);
    await target.parent.create(recursive: true);
    final staging = File('$path.staging');
    if (await FileSystemEntity.type(staging.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FavoriteGroupsImportException(
          '原子写入 staging 已存在，拒绝覆盖：${staging.path}');
    }
    RandomAccessFile? raf;
    try {
      raf = await staging.open(mode: FileMode.writeOnly);
      await debugIoHook?.call(path, 'afterOpen');
      await raf.writeFrom(bytes);
      await debugIoHook?.call(path, 'beforeFlush');
      await raf.flush();
      await raf.close();
      raf = null;
      await debugIoHook?.call(path, 'beforePublish');
      await staging.rename(path);
    } catch (error, stack) {
      final cleanupErrors = <String>[];
      try {
        await raf?.close();
      } catch (closeError) {
        cleanupErrors.add('关闭句柄失败：$closeError');
      }
      try {
        await _deleteRequired(staging.path);
      } catch (cleanupError) {
        cleanupErrors.add('staging 清理失败：$cleanupError');
      }
      if (cleanupErrors.isNotEmpty) {
        throw FavoriteGroupsImportException('原子写入失败（$path）：$error；'
            '${cleanupErrors.join('；')}');
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _deleteRequired(String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file) {
      throw FileSystemException('导入输入清理对象不是普通文件', path);
    }
    await debugIoHook?.call(path, 'beforeDelete');
    await File(path).delete();
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException('导入输入清理后文件仍存在', path);
    }
  }

  void _validateOpId(String opId) {
    if (!RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(opId) ||
        opId == '.' ||
        opId == '..') {
      throw FavoriteGroupsImportException('导入 op_id 非法');
    }
  }

  String _canonicalPath(String path) {
    if (path.trim().isEmpty) {
      throw FavoriteGroupsImportException('导入目标路径为空');
    }
    return p.normalize(p.absolute(path));
  }

  void _validateTarget(String root, String database) {
    final expected = _canonicalPath(p.join(root, 'local_favorite.db'));
    if (database != expected) {
      throw FavoriteGroupsImportException('导入目标数据库不属于指定目标根');
    }
  }

  bool _isSha256(String? value) =>
      value != null && RegExp(r'^[a-f0-9]{64}$').hasMatch(value);

  String _digestBytes(List<int> bytes) => sha256.convert(bytes).toString();

  bool _sameSnapshot(
    FavoriteGroupsPortableSnapshot left,
    FavoriteGroupsPortableSnapshot right,
  ) {
    final a = left.encode();
    final b = right.encode();
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (a[index] != b[index]) return false;
    }
    return true;
  }
}

/// 导入记录相关的可读错误。
class FavoriteGroupsImportException implements Exception {
  FavoriteGroupsImportException(this.message);

  final String message;

  @override
  String toString() => 'FavoriteGroupsImportException: $message';
}
