import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';

import '../ai_tool.dart';

/// 本地收藏的 AI 工具入口。
///
/// ## 写操作必须等持久完成
///
/// 收藏夹/分组/条目写入走 [LocalFavoriteGroupService]：它返回的是**持久完成**
/// Future（结构 journal + legacy 库 + 组库都落盘后才 resolve）。本工具在
/// `await` 之前不得返回 `AiToolResult.success` —— 模型会立刻把"已收藏"/"已移动"
/// 写进回复并结束工具子轮，用户重启后却看不到数据，这是静默的数据丢失。
///
/// 因此下面这些写动作统一经 [_write] 执行：先 `ensureReady()`，再 `await`
/// 真实操作，失败一律映射成 `AiToolResult.failure`（带可重试提示），不吞异常、
/// 不把"已排队"当成功；[move_folders] 额外在提交后读回归属（见 `_writeAdd`
/// 同一原则），确认真的改了归属才回成功。
///
/// ## 读操作保持既有同步快照语义
///
/// `list_folders`（不传 `group`）/ `list_comics` / `check_comic` 读的是已提交
/// 快照，同步返回，不因本轮改为等待。带 `group` 的读动作需要分组快照，才先
/// `ensureReady()`。
///
/// ## 参数协议：分组是可选扩展，旧调用语义不变
///
/// 收藏夹名在整个本地收藏里**全局唯一**（不按组唯一，见服务层 `createFolder`
/// 的全集查重），所以 `delete_folder` / `rename_folder` / `add_comic` 这类
/// "按夹名定位"的动作不需要、也不应该带分组参数。只有"新建夹的归属"和
/// "跨组移动"需要 `group`；不传 `group` 的旧调用仍然落到默认组，协议与返回
/// 结构保持原样。
class ManageFavoritesTool extends AiTool {
  const ManageFavoritesTool();

  @override
  String get name => 'manage_favorites';

  @override
  String get description =>
      '管理本地收藏夹与收藏分组：查询/创建/删除/重命名分组与收藏夹，把收藏夹移到其它分组，'
      '向收藏夹添加或移除漫画条目，检查某漫画是否已收藏。'
      '收藏夹名在整个本地收藏中唯一（不按分组重复）；删除分组只会把组内收藏夹移到默认分组，'
      '不会删除任何收藏夹。';

  @override
  Map<String, Object?> get parametersSchema => const {
        'type': 'object',
        'properties': {
          'action': {
            'type': 'string',
            'enum': [
              'list_folders',
              'create_folder',
              'delete_folder',
              'rename_folder',
              'list_comics',
              'add_comic',
              'remove_comic',
              'check_comic',
              'list_groups',
              'create_group',
              'rename_group',
              'delete_group',
              'move_folders',
            ],
            'description': '操作类型',
          },
          'folder': {
            'type': 'string',
            'description':
                '收藏夹名称（create/delete/rename/list_comics/add/remove 时使用）',
          },
          'new_folder': {
            'type': 'string',
            'description': '新收藏夹名称（rename_folder 时使用）',
          },
          'comic_id': {
            'type': 'string',
            'description': '漫画 ID（add_comic/remove_comic/check_comic 时使用）',
          },
          'source': {
            'type': 'string',
            // 与 [_toFavoriteType] 的 case 一一对应：既覆盖 AI 在线源
            // （`ai_sources.dart` 的 picacg/jm/ehentai/nhentai/pixiv/komiic），
            // 也覆盖本地收藏里真实存在的其它 FavoriteType（hitomi/htManga/
            // copyManga）。否则 `list_comics` 返回的 source 再传给 remove_comic
            // 会被判成"不支持的源"，模型无法按原样撤回收藏。
            'enum': [
              'picacg',
              'jm',
              'ehentai',
              'nhentai',
              'pixiv',
              'komiic',
              'copyManga',
              'hitomi',
              'htManga',
            ],
            'description': '漫画来源（add_comic/remove_comic/check_comic 时使用）',
          },
          'title': {
            'type': 'string',
            'description': '漫画标题（add_comic 时使用）',
          },
          'author': {
            'type': 'string',
            'description': '漫画作者（add_comic 时可选）',
          },
          'tags': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': '漫画标签（add_comic 时可选）',
          },
          'cover_url': {
            'type': 'string',
            'description': '封面图 URL（add_comic 时可选）',
          },
          'group': {
            'type': 'string',
            'description': '分组名或 "default"：list_folders/create_folder 时是'
                '可选归属（传 `default` 即默认分组）；rename_group/delete_group/'
                'move_folders 时是目标分组（必填）。分组名区分大小写外的 ASCII '
                '差异，找不到会明确报错而不是落到默认分组。',
          },
          'new_group': {
            'type': 'string',
            'description': '分组名称（create_group 时是新分组名；'
                'rename_group 时是改名后的新名称）',
          },
          'folders': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': '收藏夹名称列表（move_folders 时使用，夹名全局唯一）',
          },
        },
        'required': ['action'],
      };

  @override
  Future<AiToolResult> execute(Map<String, dynamic> args) async {
    final action = args['action']?.toString() ?? '';
    final mgr = LocalFavoritesManager();

    switch (action) {
      case 'list_folders':
        final rawGroup = _groupArgument(args);
        if (rawGroup == null) {
          // 旧路径：完全不触碰分组服务，返回结构与既往一致（`folderNames` 全集）。
          final names = mgr.folderNames;
          return AiToolResult.success({
            'folders': names,
            'count': names.length,
          });
        }
        final resolved = await _resolveGroupId(rawGroup);
        if (resolved.failure != null) return resolved.failure!;
        final groupId = resolved.groupId!;
        final folders =
            LocalFavoriteGroupService.instance.foldersOf(groupId);
        final names = [for (final folder in folders) folder.folderName];
        return AiToolResult.success({
          'folders': names,
          'count': names.length,
          'groupId': groupId,
          'groupName': resolved.groupName,
          // 每项带真实归属与条目数：模型回答“某组里有哪些夹、各有多少条”时
          // 不必再猜；`folders` 仍是字符串数组，保持与全量分支同一形状。
          'items': [
            for (final folder in folders)
              {
                'folder': folder.folderName,
                'groupId': folder.groupId,
                'count': folder.count,
                'order': folder.folderOrder,
              }
          ],
        });

      case 'create_folder':
        final folder = _require(args, 'folder');
        if (folder == null) {
          return const AiToolResult.failure('folder is required');
        }
        final rawGroup = _groupArgument(args);
        if (rawGroup == null) {
          // 旧调用原样：不传 group 时不传 groupId，服务层落默认组。
          return _write(
            (service) => service.createFolder(folder),
            data: {'created': folder},
            successMessage: '收藏夹"$folder"已创建',
            failureLabel: '创建收藏夹',
          );
        }
        final resolved = await _resolveGroupId(rawGroup);
        if (resolved.failure != null) return resolved.failure!;
        final groupId = resolved.groupId!;
        final groupName = resolved.groupName ?? groupId;
        return _write(
          (service) => service.createFolder(folder, groupId: groupId),
          data: {
            'created': folder,
            'groupId': groupId,
            'groupName': groupName,
          },
          successMessage: '收藏夹"$folder"已创建在分组"$groupName"',
          failureLabel: '创建收藏夹',
        );

      case 'delete_folder':
        final folder = _require(args, 'folder');
        if (folder == null) {
          return const AiToolResult.failure('folder is required');
        }
        return _write(
          (service) => service.deleteFolder(folder),
          data: {'deleted': folder},
          successMessage: '收藏夹"$folder"已删除',
          failureLabel: '删除收藏夹',
        );

      case 'rename_folder':
        final folder = _require(args, 'folder');
        final newFolder = _require(args, 'new_folder');
        if (folder == null || newFolder == null) {
          return const AiToolResult.failure(
              'folder and new_folder are required');
        }
        return _write(
          (service) => service.renameFolder(folder, newFolder),
          data: {'old': folder, 'new': newFolder},
          successMessage: '已重命名为"$newFolder"',
          failureLabel: '重命名收藏夹',
        );

      case 'list_comics':
        final folder = _require(args, 'folder');
        if (folder == null) {
          return const AiToolResult.failure('folder is required');
        }
        final comics = mgr.getAllComics(folder);
        return AiToolResult.success({
          'folder': folder,
          'count': comics.length,
          'comics': comics
              .map((c) => {
                    'id': c.target,
                    'title': c.name,
                    'author': c.author,
                    'source': _sourceNameOf(c.type),
                    'tags': c.tags,
                    'time': c.time,
                  })
              .toList(),
        });

      case 'add_comic':
        final folder = _require(args, 'folder');
        final comicId = _require(args, 'comic_id');
        final source = _require(args, 'source');
        final title = args['title']?.toString() ?? '';
        if (folder == null || comicId == null || source == null) {
          return const AiToolResult.failure(
              'folder, comic_id, source are required');
        }
        final favType = _toFavoriteType(source);
        if (favType == null) {
          return AiToolResult.failure('unsupported source: $source');
        }
        final tags =
            (args['tags'] as List?)?.map((e) => e.toString()).toList() ??
                const <String>[];
        final item = FavoriteItem(
          target: comicId,
          name: title,
          author: args['author']?.toString() ?? '',
          type: favType,
          tags: tags,
          coverPath: args['cover_url']?.toString() ?? '',
        );
        return _writeAdd(folder, comicId, title, item, favType);

      case 'remove_comic':
        final folder = _require(args, 'folder');
        final comicId = _require(args, 'comic_id');
        final source = _require(args, 'source');
        if (folder == null || comicId == null || source == null) {
          return const AiToolResult.failure(
              'folder, comic_id, source are required');
        }
        final favType = _toFavoriteType(source);
        if (favType == null) {
          return AiToolResult.failure('unsupported source: $source');
        }
        return _write(
          (service) =>
              service.deleteComicWithTargetAsync(folder, comicId, favType.key),
          data: {'folder': folder, 'removed': comicId},
          successMessage: '已从"$folder"移除',
          failureLabel: '移除收藏',
        );

      case 'check_comic':
        final comicId = _require(args, 'comic_id');
        if (comicId == null) {
          return const AiToolResult.failure('comic_id is required');
        }
        final favorited = mgr.isExist(comicId);
        return AiToolResult.success({
          'comic_id': comicId,
          'favorited': favorited,
        });

      case 'list_groups':
        final loaded = await _loadGroups();
        if (loaded.failure != null) return loaded.failure!;
        final groups = loaded.groups;
        return AiToolResult.success({
          'groups': [
            for (final group in groups)
              {
                'groupId': group.groupId,
                'name': group.displayName,
                'isDefault': group.isDefault,
                // 与验收口径一致：夹数取该组的真实逻辑夹列表长度。
                // 服务层发布 `LocalFavoriteGroupView.folderCount` 时就是按
                // 同一份 `foldersOf` 累加出来的（见 `_publishSnapshot`），
                // 两者等价；这里用 `foldersOf` 更直白且不依赖快照字段缓存。
                'folderCount': LocalFavoriteGroupService.instance
                    .foldersOf(group.groupId)
                    .length,
              }
          ],
          'count': groups.length,
          'defaultGroupId': LocalFavoriteGroupService.instance.defaultGroupId,
        });

      case 'create_group':
        final newGroup = _require(args, 'new_group');
        if (newGroup == null) {
          return const AiToolResult.failure(
              'new_group is required（create_group 需要新分组名）');
        }
        final data = <String, Object?>{'group': newGroup};
        return _write(
          (service) async {
            // 服务层 `createGroup` 返回新组 ID；写进同一份 data，成功时随结果
            // 一起给模型，后续动作可以直接用 ID 或名字定位该组。
            data['groupId'] = await service.createGroup(newGroup);
          },
          data: data,
          successMessage: '分组"$newGroup"已创建',
          failureLabel: '创建分组',
        );

      case 'rename_group':
        final rawGroup = _groupArgument(args);
        final newGroup = _require(args, 'new_group');
        if (rawGroup == null || newGroup == null) {
          return const AiToolResult.failure(
              'group and new_group are required（rename_group 需要目标分组与新名称）');
        }
        final resolved = await _resolveGroupId(rawGroup);
        if (resolved.failure != null) return resolved.failure!;
        final groupId = resolved.groupId!;
        return _write(
          (service) => service.renameGroup(groupId, newGroup),
          data: {
            'groupId': groupId,
            'old': resolved.groupName,
            'new': newGroup,
          },
          successMessage: '分组"${resolved.groupName ?? groupId}"已重命名为"$newGroup"',
          failureLabel: '重命名分组',
        );

      case 'delete_group':
        final rawGroup = _groupArgument(args);
        if (rawGroup == null) {
          return const AiToolResult.failure(
              'group is required（delete_group 需要目标分组）');
        }
        final resolved = await _resolveGroupId(rawGroup);
        if (resolved.failure != null) return resolved.failure!;
        final groupId = resolved.groupId!;
        // 走到这里说明 `_resolveGroupId` 已经 `ensureReady()` 过，快照可读。
        final service = LocalFavoriteGroupService.instance;
        // 删组语义是"组内收藏夹迁到默认组"，**绝不删夹、不删漫画**：这个 N 必须
        // 取删除前的真实规模，否则模型会编一个数字或干脆不提迁移。
        //
        // 服务层 `deleteGroup` 返回 `Future<void>`（不携带迁移数，实读
        // `local_favorite_group_service.dart:981`），所以只能在调用前用公开快照
        // `foldersOf` 数一次；它给出的是本地可见的逻辑夹数（跨根同名已合并），
        // 与 message 里"组内 N 个收藏夹"的口径一致。
        //
        // 字段名用 `migratedFolderCount` 而不是计划草案里的
        // `migratedBindingCount`：binding 是"某根里某夹的归属行"，休眠根上的
        // 隐藏 binding 用户根本看不到，拿它当 N 会让 message 说出一个用户数不
        // 出来的夹数。这里只承诺"用户可见的收藏夹被移动了几个"。
        final movedFolders = [
          for (final folder in service.foldersOf(groupId)) folder.folderName
        ];
        final groupName = resolved.groupName ?? groupId;
        return _write(
          (service) => service.deleteGroup(groupId),
          data: {
            'groupId': groupId,
            'groupName': groupName,
            'migratedFolderCount': movedFolders.length,
            'migratedFolders': movedFolders,
          },
          successMessage: '分组"$groupName"已删除：组内 ${movedFolders.length} 个收藏夹'
              '已移至默认分组，未删除任何收藏夹',
          failureLabel: '删除分组',
        );

      case 'move_folders':
        final folders = _foldersArgument(args);
        final rawGroup = _groupArgument(args);
        if (folders.isEmpty) {
          return const AiToolResult.failure(
              'folders is required（move_folders 需要收藏夹名数组）');
        }
        if (rawGroup == null) {
          return const AiToolResult.failure(
              'group is required（move_folders 需要目标分组）');
        }
        final resolved = await _resolveGroupId(rawGroup);
        if (resolved.failure != null) return resolved.failure!;
        final groupId = resolved.groupId!;
        final groupName = resolved.groupName ?? groupId;
        final data = <String, Object?>{
          'groupId': groupId,
          'groupName': groupName,
          'moved': folders,
          'count': folders.length,
        };
        final service = LocalFavoriteGroupService.instance;
        try {
          await service.ensureReady();
          // 服务层 `moveFolders` 走 `_runStructural`：组库事务提交 + `_emitAndSync`
          // 都结算后才 resolve，`await` 它就是"持久完成"。提前返回会让模型说
          // "已移动"，用户重启后归属却还是旧的 —— 与 `_write` 同一个契约。
          await service.moveFolders(folders: folders, targetGroupId: groupId);
        } on LocalFavoriteGroupException catch (e) {
          return AiToolResult.failure(_failureText('移动收藏夹', e), data);
        } catch (e) {
          return AiToolResult.failure('移动收藏夹失败：$e', data);
        }
        // 读回校验（与 `_writeAdd` 同一原则）：提交完成后归属必须真的变了，
        // 否则如实报失败，不把"已排队/被覆盖"当成功。
        final stranded = [
          for (final name in folders)
            if (service.groupIdOfFolder(name) != groupId) name
        ];
        if (stranded.isNotEmpty) {
          return AiToolResult.failure(
            '移动收藏夹失败：已提交但读回归属不符（${stranded.join('、')}），请重试',
            data,
          );
        }
        return AiToolResult.success(
          data,
          '已把 ${folders.length} 个收藏夹移到"$groupName"（只改归属，未搬动任何漫画）',
        );

      default:
        return AiToolResult.failure('unknown action: $action');
    }
  }

  /// 统一执行一次写操作：**await 持久完成后**才构造成功结果。
  ///
  /// 失败时只暴露业务可读原因与错误码；[LocalFavoriteGroupException] 的可重试
  /// 标记一并带给模型，让它能建议用户重试而不是断言"已经收藏"。
  Future<AiToolResult> _write(
    Future<void> Function(LocalFavoriteGroupService service) operation, {
    required Map<String, Object?> data,
    required String successMessage,
    required String failureLabel,
  }) async {
    final service = LocalFavoriteGroupService.instance;
    try {
      await service.ensureReady();
      await operation(service);
    } on LocalFavoriteGroupException catch (e) {
      return AiToolResult.failure(_failureText(failureLabel, e), data);
    } catch (e) {
      return AiToolResult.failure('$failureLabel失败：$e', data);
    }
    return AiToolResult.success(data, successMessage);
  }

  /// 添加条目：区分"新增"与"已存在"，但仍以持久完成为准。
  Future<AiToolResult> _writeAdd(
    String folder,
    String comicId,
    String title,
    FavoriteItem item,
    FavoriteType type,
  ) async {
    final data = {'folder': folder, 'added': comicId};
    final service = LocalFavoriteGroupService.instance;
    final LocalFavoriteAddStatus status;
    try {
      await service.ensureReady();
      status = await service.addComicAsync(folder, item);
    } on LocalFavoriteGroupException catch (e) {
      return AiToolResult.failure(_failureText('添加收藏', e), data);
    } catch (e) {
      return AiToolResult.failure('添加收藏失败：$e', data);
    }
    // 读回确认：服务已 resolve 即已提交，这里的快照必须已经能看到该关系。
    final stored =
        LocalFavoritesManager().comicExists(folder, comicId, type.key);
    if (!stored) {
      return AiToolResult.failure(
        '添加收藏失败：持久化完成但未读回该关系，请重试',
        data,
      );
    }
    return AiToolResult.success(
      {
        ...data,
        'alreadyPresent': status == LocalFavoriteAddStatus.alreadyPresent
      },
      status == LocalFavoriteAddStatus.alreadyPresent
          ? '"$title"已在"$folder"中'
          : '"$title"已收藏到"$folder"',
    );
  }

  String _failureText(String label, LocalFavoriteGroupException error) {
    final retryable = error.retryable ? '（可重试）' : '';
    final opId = error.opId;
    final operation = opId == null || opId.isEmpty ? '' : '，操作号 $opId';
    return '$label失败：${error.message}$retryable$operation [${error.code}]';
  }

  String? _require(Map<String, dynamic> args, String key) {
    final val = args[key]?.toString().trim();
    return (val == null || val.isEmpty) ? null : val;
  }

  /// 读 `group` 参数；null/空白统一视为"未指定"，交给调用方走旧语义。
  String? _groupArgument(Map<String, dynamic> args) {
    final raw = args['group']?.toString().trim() ?? '';
    return raw.isEmpty ? null : raw;
  }

  /// 读 `folders`（收藏夹名数组）：去空白、去重，保留调用方给出的顺序。
  List<String> _foldersArgument(Map<String, dynamic> args) {
    final raw = args['folders'];
    if (raw is! List) return const <String>[];
    final names = <String>[];
    for (final item in raw) {
      final name = item?.toString().trim() ?? '';
      if (name.isEmpty || names.contains(name)) continue;
      names.add(name);
    }
    return names;
  }

  /// 读路径的"先确保就绪"入口：分组快照只在服务就绪后才有内容。
  ///
  /// 返回 null 表示已就绪；否则返回一条可直接回给模型的 failure。这里把异常
  /// 转成 failure 而不是抛出，避免"数据源切换中"这类可重试状态让工具调用崩掉。
  Future<AiToolResult?> _ensureReadyOrFailure(String label) async {
    final service = LocalFavoriteGroupService.instance;
    try {
      await service.ensureReady();
      return null;
    } on LocalFavoriteGroupException catch (e) {
      return AiToolResult.failure(_failureText(label, e));
    } catch (e) {
      return AiToolResult.failure('$label失败：$e');
    }
  }

  Future<({List<LocalFavoriteGroupView> groups, AiToolResult? failure})>
      _loadGroups() async {
    final failure = await _ensureReadyOrFailure('读取收藏分组');
    if (failure != null) {
      return (groups: const <LocalFavoriteGroupView>[], failure: failure);
    }
    return (groups: LocalFavoriteGroupService.instance.groups, failure: null);
  }

  /// 统一解析 `group` 参数 → groupId。
  ///
  /// 三种结果必须区分开，不要合并：
  /// - `groupId == null && failure == null`：调用方没传或传了空白 ⇒ 走**旧语义**
  ///   （默认组），旧调用零回归。
  /// - `groupId != null`：解析成功。
  /// - `failure != null`：给了分组名但找不到 ⇒ 必须原样回给模型，**绝不静默落
  ///   默认组**。静默回落会让模型断言"已放进 X 组"，用户却在默认组里找它，
  ///   属于最难排查的一类静默错误。
  ///
  /// 匹配顺序：组 ID 精确命中 → 组显示名的 NOCASE 命中（与服务层组名唯一索引
  /// 同口径，只折叠 ASCII，见 `asciiLowerFavoriteGroupName`）→ `default` 别名
  /// （服务层固定默认组 ID，用户即使改了默认组名也必须能用 `default` 指到它）。
  Future<({String? groupId, String? groupName, AiToolResult? failure})>
      _resolveGroupId(String? raw) async {
    final requested = raw?.trim() ?? '';
    if (requested.isEmpty) {
      return (groupId: null, groupName: null, failure: null);
    }
    final loaded = await _loadGroups();
    if (loaded.failure != null) {
      return (groupId: null, groupName: null, failure: loaded.failure);
    }
    final groups = loaded.groups;
    final folded = asciiLowerFavoriteGroupName(requested);
    for (final group in groups) {
      // ID 优先：组显示名允许被改成与另一个组 ID 相同的文本，但 ID 才是身份。
      if (group.groupId == requested) {
        return (
          groupId: group.groupId,
          groupName: group.displayName,
          failure: null,
        );
      }
      if (asciiLowerFavoriteGroupName(group.displayName) == folded) {
        return (
          groupId: group.groupId,
          groupName: group.displayName,
          failure: null,
        );
      }
    }
    if (folded == localFavoriteDefaultGroupId) {
      // `default` 是服务层固定的默认组 ID（`localFavoriteDefaultGroupId`），
      // 用户可以把组名改成任意文本，所以必须保留这个别名。
      // 回显名优先取快照里的真实显示名，避免默认组被改名后 message 仍说"默认"。
      for (final group in groups) {
        if (group.groupId == localFavoriteDefaultGroupId) {
          return (
            groupId: group.groupId,
            groupName: group.displayName,
            failure: null,
          );
        }
      }
      return (
        groupId: localFavoriteDefaultGroupId,
        groupName: localFavoriteDefaultGroupName,
        failure: null,
      );
    }
    return (
      groupId: null,
      groupName: null,
      failure: AiToolResult.failure(
        '找不到分组「$requested」；可用分组：${_describeGroups(groups)}',
        {
          'available_groups': [
            for (final group in groups)
              {'groupId': group.groupId, 'name': group.displayName},
          ],
        },
      ),
    );
  }

  /// 把可用分组拼成一句人读文本，供"找不到分组"的 failure 直接展示。
  String _describeGroups(List<LocalFavoriteGroupView> groups) {
    if (groups.isEmpty) return '（当前没有可用的分组）';
    return groups
        .map((group) => group.isDefault
            ? '${group.displayName}（默认，也可写 default）'
            : '${group.displayName}（${group.groupId}）')
        .join('、');
  }

  /// 收藏类型编号 → 稳定的 source 文本。
  ///
  /// 编号以 `local_favorites.dart` 的 `FavoriteType` 实读为准（0 picacg /
  /// 1 ehentai / 2 jm / 3 hitomi / 4 htManga / 6 nhentai / 7 copyManga /
  /// 8 komiic / 9 pixiv）。**5 在 `FavoriteType` 里明确是空位**（没有任何写入
  /// 路径产生 key=5 的收藏），因此这里不为它编一个源名，未知值仍走 default。
  String _sourceNameOf(FavoriteType type) {
    switch (type.key) {
      case 0:
        return 'picacg';
      case 1:
        return 'ehentai';
      case 2:
        return 'jm';
      case 3:
        return 'hitomi';
      case 4:
        return 'htManga';
      case 6:
        return 'nhentai';
      case 7:
        return 'copyManga';
      case 8:
        return 'komiic';
      case 9:
        // 第十八轮新增的 Pixiv 本地收藏类型（`local_favorites.dart:220`）。
        // 不补这一条，`list_comics` 会对 Pixiv 条目返回 `unknown(9)`。
        return 'pixiv';
      default:
        return 'unknown(${type.key})';
    }
  }

  /// source 文本 → [FavoriteType]，与 [parametersSchema] 的 `source` 枚举对齐。
  ///
  /// 依据 `local_favorites.dart:202-232` 的实读：pixiv=9、komiic=8、
  /// copyManga=7、hitomi=3、htManga=4 都是真实存在的收藏类型，其中
  /// `copy_manga` 是副本自定义源键，与 `copyManga` 同义。大小写不敏感，
  /// 兼容历史调用方传 `Komiic` / `copy_manga` 这类写法。
  FavoriteType? _toFavoriteType(String source) {
    switch (source.trim().toLowerCase()) {
      case 'picacg':
        return FavoriteType.picacg;
      case 'jm':
        return FavoriteType.jm;
      case 'ehentai':
        return FavoriteType.ehentai;
      case 'nhentai':
        return FavoriteType.nhentai;
      case 'pixiv':
        return FavoriteType.pixiv;
      case 'komiic':
        return FavoriteType.komiic;
      case 'hitomi':
        return FavoriteType.hitomi;
      case 'htmanga':
        return FavoriteType.htManga;
      case 'copymanga':
      case 'copy_manga':
        return FavoriteType.copyManga;
      default:
        return null;
    }
  }
}
