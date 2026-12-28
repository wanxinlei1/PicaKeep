import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:picakeep/components/animated_check_icon.dart';
import 'package:picakeep/components/group_tab_bar.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/favorites/favorite_group_folder_tile.dart';

/// 平台收藏夹的一项。
///
/// [id] 由各源自己定义语义：JM 是 FID（空串 = 默认夹）、EH 是 0-9 的下标字符串、
/// Picacg / NH 无夹概念（单夹，id 自己定一个即可）。面板只负责原样回传。
class FavoriteFolderOption {
  const FavoriteFolderOption({required this.id, required this.name});

  final String id;
  final String name;
}

/// 提交结果。[ok] 为 false 时 [message] 是给用户看的错误文案。
class PlatformFavoriteSubmitResult {
  const PlatformFavoriteSubmitResult.ok()
      : ok = true,
        message = null;
  const PlatformFavoriteSubmitResult.failed(this.message) : ok = false;
  const PlatformFavoriteSubmitResult.partial(this.message) : ok = true;

  final bool ok;
  final String? message;
}

/// 单侧提交结果。
///
/// 双侧面板一次可以提交两侧，因此返回值里每一侧各带一个 outcome：
/// `null` = 该侧**未被触碰**（没有变更，或变更已在上一轮提交完成），
/// `submitted` = 该侧本轮确实提交成功。
///
/// 保留下 `PlatformFavoriteAction` 这个名字，是为了让调用点读起来仍是
/// 「这一侧怎么了」；但字段从「单值二选一」变成「每侧各一个」，语义与
/// 改造前不同 —— 改造前两侧互斥，改造后可以同时为 `submitted`。
enum PlatformFavoriteAction { platformSubmitted, localSubmitted }

/// 平台收藏面板的返回值。
///
/// 只表示**成功**的提交；提交失败时面板自己弹提示并留在原地，调用方拿不到结果。
/// 用户直接关闭面板时返回 null。
class PlatformFavoritePanelResult {
  const PlatformFavoritePanelResult({
    this.platformOutcome,
    this.platformTarget,
    this.localOutcome,
    this.localResult,
    this.message,
    this.partial = false,
  });

  /// 网络侧本轮是否提交成功；null = 本轮未触碰网络侧。
  final PlatformFavoriteAction? platformOutcome;

  /// 网络侧提交后的目标态（true = 已收藏）；未触碰时为 null。
  ///
  /// 调用方据此刷新图标，不必再猜用户是收藏还是取消。
  final bool? platformTarget;

  /// 本地侧本轮是否提交成功；null = 本轮未触碰本地侧。
  final PlatformFavoriteAction? localOutcome;

  /// 本地侧提交的明细；调用方用它生成提示文案（与本地收藏对话框同一套文案）。
  final LocalFavoriteBatchResult? localResult;
  final String? message;
  final bool partial;

  bool get platformSubmitted =>
      platformOutcome == PlatformFavoriteAction.platformSubmitted;
  bool get localSubmitted =>
      localOutcome == PlatformFavoriteAction.localSubmitted;

  /// 兼容旧调用点的写法：`favoriteTarget` 现名为 [platformTarget]。
  bool? get favoriteTarget => platformTarget;
}

/// 显示「网络 / 本地」选项卡式收藏面板（对齐原项目 `FavoriteComicWidget` 形态）。
///
/// - 网络页：夹列表 + 文件夹图标 + 选中打勾，**单选**，底部按钮提交；
/// - 本地页：复用 PicaKeep 的复选框多选语义（含新建夹），点面板底部按钮提交；
/// - 关掉面板（点外部 / 返回）零副作用。
///
/// [onSubmitPlatform] 的 `favorite` 表示目标态；面板**只在目标态与初始态不同时**
/// 调用它 —— 因为 Picacg / NH 的接口是「翻转」而非置位，无变化也调用会把
/// "保持收藏"翻成"取消收藏"。
Future<PlatformFavoritePanelResult?> showPlatformFavoritePanel(
  BuildContext context, {
  required String sourceTitle,
  required FavoriteItem localItem,
  required bool isFavorite,
  required bool canFavorite,
  List<FavoriteFolderOption>? folders,
  Future<List<FavoriteFolderOption>> Function()? foldersLoader,
  String? foldersErrorText,
  bool Function()? additionalIdentityIsCurrent,
  required Future<PlatformFavoriteSubmitResult> Function({
    String? folderId,
    required bool favorite,
  }) onSubmitPlatform,
}) {
  // type → sourceKey 一律走统一解析中心。**这是历史上唯一直接读 type 数字的地方**：
  // 靠 switch 枚举值会把 `'Komiic'.hashCode` 这类落库形态落空，收藏面板随之误判成
  // 「来源非内置源」而隐藏网络收藏入口。自定义/JS 源在这里本来就该得到空 key
  // （它们没有内置的网络收藏实现）。
  final sourceKey = ComicSourceTypeRegistry.builtinSourceKeyOf(
          SourceTypeDomain.favorite, localItem.type.key) ??
      '';
  final source = ComicSource.find(sourceKey);
  final account = source?.data['token'];
  return showModalBottomSheet<PlatformFavoritePanelResult>(
    context: context,
    // 面板内有 TabBar + 列表 + 底部按钮，必须放开高度限制。
    isScrollControlled: true,
    // ── ⑤ 顶部白色直角块的根因就在这两行 ──────────────────────────────────
    //
    // `showModalBottomSheet` 的默认圆角**只作用在 sheet 根那一层 `Material`
    // 上**；而本面板的根是 `DraggableScrollableSheet`，它自己按内容尺寸绘制，
    // 顶部把手区（`SizedBox(8) + 拖动条`）画在不带圆角的背景上 ⇒ 圆角之外
    // 露出一块直角的底色，看起来就是"面板圆角上突出一块白矩形"。
    //
    // 两件事同时做才对：把 sheet 底色设为透明（让圆角层自己决定），并在面板
    // 内部用 `ClipRRect` 裁出圆角。`clipBehavior` 让圆角真正裁掉内容。
    //
    // ⚠️ **透明必须由内部补回不透明底色**（见 `_PlatformFavoritePanelState.build`
    // 的 `ClipRRect > Material`）：这里写 `Colors.transparent` 的意思是"底色交给
    // 内层"，不是"整个面板不要底色"。早先内层只有裸 `Column`，于是面板**整体
    // 透明**、底下详情页全透上来（网络/本地页签与章节文字叠在一起）——测试当时
    // 全绿，因为它只断言控件与文案，不检查底色是否不透明。
    backgroundColor: Colors.transparent,
    // M3 的 28 是 `BottomSheet` 默认圆角；这里显式给并配合内部裁剪。
    // 内层 `ClipRRect` 用**同一个 28**，两处一旦不一致，圆角处会露出直角。
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (_) => PlatformFavoritePanel(
      sourceTitle: sourceTitle,
      localItem: localItem,
      isFavorite: isFavorite,
      canFavorite: canFavorite,
      folders: folders,
      foldersLoader: foldersLoader,
      foldersErrorText: foldersErrorText,
      onSubmitPlatform: onSubmitPlatform,
      identityIsCurrent: () =>
          identical(ComicSource.find(sourceKey), source) &&
          source?.data['token'] == account &&
          (additionalIdentityIsCurrent?.call() ?? true),
    ),
  );
}

class PlatformFavoritePanel extends StatefulWidget {
  const PlatformFavoritePanel({
    super.key,
    required this.sourceTitle,
    required this.localItem,
    required this.isFavorite,
    required this.canFavorite,
    this.folders,
    this.foldersLoader,
    this.foldersErrorText,
    required this.onSubmitPlatform,
    this.identityIsCurrent,
  });

  final String sourceTitle;
  final FavoriteItem localItem;

  /// 面板打开时的平台收藏态。已收藏时底部按钮直接是「取消收藏」。
  final bool isFavorite;
  final bool canFavorite;
  final List<FavoriteFolderOption>? folders;
  final Future<List<FavoriteFolderOption>> Function()? foldersLoader;
  final String? foldersErrorText;
  final Future<PlatformFavoriteSubmitResult> Function({
    String? folderId,
    required bool favorite,
  }) onSubmitPlatform;
  final bool Function()? identityIsCurrent;

  @override
  State<PlatformFavoritePanel> createState() => _PlatformFavoritePanelState();
}

class _PlatformFavoritePanelState extends State<PlatformFavoritePanel>
    with SingleTickerProviderStateMixin {
  late final TabController _tab = TabController(length: 2, vsync: this)
    ..addListener(() => setState(() {}));

  // ── 网络页状态 ──────────────────────────────────────────────────────────
  List<FavoriteFolderOption>? _folders;
  String? _foldersError;
  bool _loadingFolders = false;

  /// 选中的平台夹 id；null = 未选（面板打开时不预选，与原项目一致）。
  String? _selectedFolderId;

  /// 用户是否显式取消勾选（表达"取消收藏"的意图）。
  bool _platformCleared = false;

  /// 网络侧是否已在**前一轮提交**里成功落地。
  ///
  /// 一次提交同时落地两侧时，可能出现「网络成功、本地失败」——此时面板留在原地
  /// 让用户重试；置位后 [effectivePlatformTarget] 返回 null，再次点击**只重跑本地侧**，
  /// 不会把同一笔网络变更重复写第二遍。
  bool _platformCommitted = false;

  /// 网络侧失败**不**在面板内另起一行文案：它由既有的反馈条呈现
  /// （`favorite` kind），与本地侧的反馈条（`localFavorite` kind + [_localError]）
  /// 天然分开，不会把两侧失败压成一句「收藏失败」。
  ///
  /// 网络侧已落地的目标态 / 提示文案 / 是否部分成功 —— 记下来等本地侧一起回报。
  bool? _pendingPlatformTarget;
  String? _platformMessage;
  bool _platformPartial = false;

  // ── 本地页状态（与 _LocalFavoriteFolders 的语义保持一致）──────────────
  final _localName = TextEditingController();
  final _localManager = LocalFavoritesManager();
  final _localSelected = <String>{};

  /// 本次会话里**待新建**的夹 → 它要落进哪个组。
  ///
  /// 原来是 `Set<String>`（只有夹名），提交时一律 `createFolder(folder)` 进默认组
  /// —— 面板加了分组栏之后这条就不成立了：用户可以在「禁漫」组里新建夹，
  /// 提交时必须进「禁漫」。因此 value 记 groupId，`null` 表示"旧 flat 调用，
  /// 进默认组"（与 `createFolder` 不传 groupId 的语义一致）。
  final _localPending = <String, String?>{};

  /// 本地页当前选中的分组 id（`GroupTabBar` 的 `selectedId`）。
  ///
  /// **两处必须用它**，否则就是"声明了没用"：
  /// 1. 过滤列表 —— 只列当前组的夹（见 [_localFoldersInSelectedGroup]）；
  /// 2. 新建归属 —— `createFolder(name, ..., _selectedGroupId)`。
  ///
  /// 初值取默认组；组列表异步就绪后若该值不在快照里，由 [_effectiveGroupId]
  /// 回落到默认组（与收藏页「选中组失效就回默认组」同一口径）。
  String? _selectedGroupId;

  late final Set<String> _localInitial = _favoritedFoldersNow();

  /// 本次面板会话里已建成的夹。重试时不再重复下发变更，但仍要计入结果明细。
  final _localCreated = <String>{};
  String? _localError;

  /// 组服务快照（面板打开后异步读取；未就绪时先按默认组渲染）。
  LocalFavoriteGroupService get _groupService =>
      LocalFavoriteGroupService.instance;

  /// 当前真正生效的组 id：`_selectedGroupId` 在快照里不存在（首帧未就绪、
  /// 或该组刚被删）时回落到默认组。
  String get _effectiveGroupId {
    final wanted = _selectedGroupId;
    final groups = _groupService.groups;
    if (wanted != null && groups.any((g) => g.groupId == wanted)) {
      return wanted;
    }
    return _groupService.defaultGroupId;
  }

  /// 当前组的夹名（按组内顺序）。快照未就绪时回落到旧的扁平列表，
  /// 避免首帧空列表闪一下。
  List<String> _localFoldersInSelectedGroup() {
    final groups = _groupService.groups;
    if (groups.isEmpty) return _localManager.folderNames;
    return [
      for (final folder in _groupService.foldersOf(_effectiveGroupId))
        folder.folderName,
    ];
  }

  /// 当前组的显示名（「将建在 X 分组」用）。
  String _effectiveGroupName() {
    final groups = _groupService.groups;
    if (groups.isEmpty) return '默认';
    final id = _effectiveGroupId;
    for (final group in groups) {
      if (group.groupId == id) return group.displayName;
    }
    return '默认';
  }

  // ── 公共 ────────────────────────────────────────────────────────────────
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // 预选"这本当前已在哪些本地夹"：否则用户看不出本地收藏状态，
    // 也无法通过取消勾选来表达"从该夹移除"（提交是暂存差异语义）。
    _localSelected.addAll(_localInitial);
    _folders = widget.folders;
    if (_folders == null && widget.foldersLoader != null) {
      _loadFolders();
    }
  }

  @override
  void dispose() {
    _tab.dispose();
    _localName.dispose();
    super.dispose();
  }

  Set<String> _favoritedFoldersNow() {
    final item = widget.localItem;
    return _localManager.folderNames
        .where((folder) =>
            _localManager.comicExists(folder, item.target, item.type.key))
        .toSet();
  }

  Future<void> _loadFolders() async {
    setState(() {
      _loadingFolders = true;
      _foldersError = null;
    });
    try {
      final list = await widget.foldersLoader!.call();
      if (!mounted) return;
      setState(() {
        _folders = list;
        _loadingFolders = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingFolders = false;
        _foldersError = widget.foldersErrorText ?? '收藏夹加载失败';
      });
    }
  }

  /// 用户在网络页**表达**的目标态：勾选了夹 → true；显式取消勾选 → false；未动 → null。
  bool? get _platformTarget {
    if (_selectedFolderId != null) return true;
    if (_platformCleared) return false;
    // 已收藏且没动任何东西：底部按钮是「取消收藏」，点它即表达取消意图。
    return widget.isFavorite ? false : null;
  }

  /// 本轮**待提交**的网络目标态。
  ///
  /// - 网络侧已在前一轮落地 → null（不再重复写第二遍）；
  /// - 用户没在网络页动过、但本地页有变更 → null。
  ///   这条是防回归的关键：只勾本地夹时**不得**顺手把平台收藏取消掉
  ///   （「已收藏且没动」的隐式取消只在网络页是唯一动作时才生效）。
  bool? get effectivePlatformTarget {
    if (_platformCommitted) return null;
    if (_selectedFolderId == null && !_platformCleared && _localDiff) {
      return null;
    }
    return _platformTarget;
  }

  /// 该按什么动作提交：已收藏且没选新夹 = 取消；否则按目标态。
  bool get _submitFavoriteValue => _selectedFolderId != null;

  // ── 本地侧 diff（以「打开时状态」为基线，沿用第十七轮 11 号的语义）────────

  List<String> get _localToAdd =>
      _localSelected.where((f) => !_localInitial.contains(f)).toList();
  List<String> get _localToRemove =>
      _localInitial.where((f) => !_localSelected.contains(f)).toList();
  bool get _localDiff => _localToAdd.isNotEmpty || _localToRemove.isNotEmpty;

  bool get _canSubmit {
    if (_busy) return false;
    if (widget.canFavorite && effectivePlatformTarget != null) return true;
    return _localDiff;
  }

  void _selectFolder(String id) {
    setState(() {
      if (_selectedFolderId == id) {
        // 再点一次 = 取消勾选：表达"取消平台收藏"。
        _selectedFolderId = null;
        _platformCleared = widget.isFavorite;
      } else {
        _selectedFolderId = id;
        _platformCleared = false;
      }
    });
  }

  /// 网络侧提交。[committed] 为 true 表示已在上一轮成功落地，不再重复执行。
  ///
  /// 返回 true = 本轮网络侧已（或已是）落地；false = 失败，已弹提示并留在面板。
  Future<bool> _submitPlatformSide({required bool committed}) async {
    if (committed) return true;
    final target = _platformTarget;
    if (target == null) return true;

    final wantFavorite = _submitFavoriteValue;
    if (widget.identityIsCurrent?.call() == false) {
      showOperationFeedback(context, '账号或来源已改变，请重新确认',
          status: OperationFeedbackStatus.failed);
      return false;
    }
    setState(() => _busy = true);
    // 042：这里**不传** favoriteTarget——成功路径在 finally 里 cancel，
    // 失败路径是 failed 状态（error_outline，不走图标对），两端都到不了动效。
    // 成功提示由上层详情页负责显示。
    final ticket = beginOperationFeedback(context, '正在提交网络收藏…',
        identityIsCurrent: widget.identityIsCurrent);
    try {
      final res = await widget.onSubmitPlatform(
        folderId: _selectedFolderId,
        favorite: wantFavorite,
      );
      if (!mounted || widget.identityIsCurrent?.call() == false) {
        ticket.cancel();
        return false;
      }
      if (!res.ok) {
        if (mounted) setState(() => _busy = false);
        ticket.finish(res.message ?? '操作失败',
            status: OperationFeedbackStatus.failed);
        return false;
      }
      setState(() {
        _platformCommitted = true;
        _pendingPlatformTarget = wantFavorite;
        _platformMessage = res.message;
        _platformPartial = res.message != null;
      });
      return true;
    } catch (_) {
      if (mounted) {
        setState(() => _busy = false);
        ticket.finish('提交失败，未能确认网络收藏结果',
            status: OperationFeedbackStatus.failed);
      }
      return false;
    } finally {
      ticket.cancel();
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toggleLocal(String folder, bool selected) {
    setState(() {
      if (selected) {
        _localSelected.add(folder);
      } else {
        _localSelected.remove(folder);
      }
      _localError = null;
    });
  }

  void _createLocal() {
    final name = _localName.text.trim();
    if (name.isEmpty || name.contains('"')) {
      setState(() => _localError = name.isEmpty ? '请输入收藏夹名称' : '收藏夹名称不合法');
      return;
    }
    setState(() {
      // 记下"这个待建夹属于当前组"：提交时按它创建，不能一律进默认组。
      if (!_localManager.folderNames.contains(name)) {
        _localPending[name] = _effectiveGroupId;
      }
      _localSelected.add(name);
      _localName.clear();
      _localError = null;
    });
  }

  /// 某个待建夹记下来的归属组；`null` = 进默认组（旧 flat 语义）。
  String? _pendingGroupOf(String folder) => _localPending[folder];

  /// 本地提交：与 `_LocalFavoriteFolders._submit` 同语义（暂存差异 → 写库），
  /// 但**不**自己写 UI 框架（面板已有底部按钮），逻辑独立维护以免动到对话框。
  ///
  /// 返回值区分「全部落地」与「有失败/无差异需留下」——**失败不等于没有结果**，
  /// 部分失败时明细要能回传给调用方，同时面板必须留在原地，所以不能用
  /// `null` 表示失败。
  Future<_LocalSideOutcome> _submitLocalSide() async {
    final item = widget.localItem;

    final toAdd = _localToAdd;
    final toRemove = _localToRemove;
    if (toAdd.isEmpty && toRemove.isEmpty) {
      return const _LocalSideOutcome.idle();
    }

    setState(() {
      _busy = true;
      _localError = null;
    });

    final ticket = beginOperationFeedback(context, '正在更新本地收藏…',
        kind: OperationFeedbackKind.localFavorite);
    try {
      var removed = 0;
      final removalFailures = <String>[];
      for (final folder in toRemove) {
        try {
          // 持久完成 Future：await 之后再校验，避免读到写前状态误报成功。
          await _localManager.deleteComicWithTarget(
              folder, item.target, item.type);
          if (_localManager.comicExists(folder, item.target, item.type.key)) {
            removalFailures.add(folder);
          }
        } catch (_) {
          removalFailures.add(folder);
        }
        removed++;
      }
      assert(removed == toRemove.length, '移除计数应与待移除夹数一致');
      if (removalFailures.isNotEmpty) {
        if (!mounted) return const _LocalSideOutcome.idle();
        setState(() {
          _busy = false;
          _localError = '部分收藏取消失败，请重试';
        });
        ticket.finish('部分收藏取消失败，已取消的关系保留',
            status: OperationFeedbackStatus.partial);
        return const _LocalSideOutcome.idle();
      }

      // 已在本会话建成的夹不重复创建（也不重复计入「已创建」明细）；
      // 但**不**因此跳过写入 —— 若上一轮只是"建了夹、加书失败"，
      // 重试必须能补写这本书，否则用户会永远卡在失败态。
      final created = <String>[..._localCreated];
      final failures = <String, String>{};
      for (final folder in toAdd.where(_localPending.containsKey)) {
        if (_localCreated.contains(folder)) continue;
        try {
          if (!_localManager.folderNames.contains(folder)) {
            // 按**记录下来的组**创建（面板可以在任意组里新建夹）；值为 null
            // 时走旧 flat 语义 —— 进默认组。
            //
            // 签名（`local_favorites_folders.dart:234-244`）：
            //   createFolder(String name,
            //                [FavoriteFolderCreateTarget target = ...current,
            //                 String? groupId])
            // groupId 是**第三个位置参数**，不是命名参数，`target` 要显式占位。
            await _localManager.createFolder(
              folder,
              FavoriteFolderCreateTarget.current,
              _pendingGroupOf(folder),
            );
            created.add(folder);
          }
          _localCreated.add(folder);
        } catch (e) {
          failures[folder] = '无法创建「$folder」：$e';
        }
      }

      final result = await _localManager.addComicsToFolders(
        toAdd,
        [item],
        createdFolders: created,
        folderCreationFailures: failures,
      );
      if (!mounted) return const _LocalSideOutcome.idle();
      ticket.cancel();
      final batch = LocalFavoriteBatchResult(result.relations,
          createdFolders: result.createdFolders,
          folderCreationFailures: result.folderCreationFailures,
          removedRelations: removed);
      // 本地侧有失败 → 留在面板让用户重试（网络侧已置位，重试不会重写）。
      final hasFailure =
          batch.failedRelations > 0 || batch.folderCreationFailures.isNotEmpty;
      if (hasFailure) {
        setState(() {
          _busy = false;
          _localError = '部分本地收藏失败，请重试';
        });
      }
      return _LocalSideOutcome(batch, ok: !hasFailure);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _localError = '本地收藏保存失败，请重试';
        });
        ticket.finish('本地收藏保存失败，请重试', status: OperationFeedbackStatus.failed);
      }
      return const _LocalSideOutcome.idle();
    } finally {
      ticket.cancel();
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 统一提交：**网络侧先写、本地侧后写**（网络请求慢、失败面大，先做可使失败时本地零副作用）。
  Future<void> _submit() async {
    if (_busy) return;

    final platformTarget = effectivePlatformTarget;
    final hasPlatformWork =
        widget.canFavorite && platformTarget != null && !_platformCommitted;
    final hasLocalWork = _localDiff;
    if (!hasPlatformWork && !hasLocalWork && !_platformCommitted) return;

    // 1) 网络侧。
    if (hasPlatformWork) {
      final ok = await _submitPlatformSide(committed: false);
      if (!mounted) return;
      // 网络失败 → 本地**不执行**，留在面板（避免「网络失败但本地加进去了」的半态）。
      if (!ok) return;
    }

    // 2) 本地侧。已完成时不再触碰。
    LocalFavoriteBatchResult? localBatch;
    if (hasLocalWork) {
      final local = await _submitLocalSide();
      if (!mounted) return;
      // 本地无差异（例如全是待新建但建夹失败）：不回传本地结果，也不因此关面板。
      if (local.idle) return;
      localBatch = local.batch;
      // 本地失败（明细已写进 _localError）→ 留在面板；网络侧已置位，重试只跑本地。
      if (!local.ok) return;
    }

    // 3) 两侧都落地 → 关面板，带上完整结果。
    final platformSubmitted =
        _platformCommitted && _pendingPlatformTarget != null;
    Navigator.of(context).pop(
      PlatformFavoritePanelResult(
        platformOutcome:
            platformSubmitted ? PlatformFavoriteAction.platformSubmitted : null,
        platformTarget: platformSubmitted ? _pendingPlatformTarget : null,
        localOutcome:
            localBatch != null ? PlatformFavoriteAction.localSubmitted : null,
        localResult: localBatch,
        message: _platformMessage,
        partial: _platformPartial ||
            (localBatch != null &&
                (localBatch.failedRelations > 0 ||
                    localBatch.folderCreationFailures.isNotEmpty)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // ── 键盘遮挡（214）────────────────────────────────────────────────────
    //
    // 症状：点「新收藏夹名称」输入框，输入法弹起后输入框与框内的字被完全盖住。
    //
    // 为什么必须在这里处理：`showModalBottomSheet` 这条路**从不消费
    // `viewInsets`** —— SDK 的 `_BottomSheetLayout` 只在 `isScrollControlled`
    // 时把 `constraints.maxHeight`（整屏）原样交给子级，`_ModalBottomSheet`
    // 也只做 `MediaQuery.removePadding`，`viewInsets` 一路透传下来但**没人用**。
    // 而 `DraggableScrollableSheet` 内部是
    // `FractionallySizedBox(alignment: Alignment.bottomCenter)`，
    // 即"贴屏幕底边、高 = initialChildSize × 可用高"。于是面板底边永远压在
    // 键盘下面，固定在 `Column` 底部的输入框自然被盖住。
    //
    // 修法：在 sheet **外层**让出键盘高度。这样：
    // 1. sheet 的 `LayoutBuilder` 拿到的可用高变成 `屏高 − 键盘高`；
    // 2. `bottomCenter` 对齐让它贴在**键盘上沿**，输入框与底栏一起被顶起来；
    // 3. 初始/最低高度按这个更小的可用高折算（见下方 `initialSize` / `minSize`），
    //    所以键盘弹起时面板不会把常驻块压溢出。
    //
    // 用 `AnimatedPadding` 而不是 `Padding`：键盘升降本身是动画，硬切会让面板
    // 跳一下。`disableAnimations` 时归零（无障碍口径与全项目一致）。
    final double keyboardInset = MediaQuery.viewInsetsOf(context).bottom;

    // ── 面板高度：初始 0.6 + 有下限（216）──────────────────────────────────
    //
    // 用户要求：初始高度收回到 0.6（194 时为让常驻新建区可用临时抬到了 0.75），
    // 并限制最低高度 —— 低于"常驻块 + 列表 3 行"就收不动。
    //
    // 两个比例都按**实测的常驻块高度**折算，不再拍数字。390×844、本地页签实测
    // （220 把新建区上下空白减半之后重新量过）：
    //   常驻块 = 固定 200 + 文字撑起 56×字号 + 安全区（34）
    //     手把条 16 + 页签条 48 + 分组栏 42 + 提示行 28 + 分隔线 1
    //     + 新建输入框 48+3（`isDense: true`）+ 底栏 86（6 + 48 + 20 + 12）+ 安全区
    //   三档实测（不含安全区）：1.0→256、1.3→272.8、2.0→312，
    //   正好是 `200 + 56×scale`（误差 < 0.1dp），所以按这个式子折算。
    //   列表行高实测 44 / 50 / 64（≈ `24 + 20×scale`），列表自身上下内边距 8。
    //   ⇒ 初始 0.6 = 506dp，列表可用 506−290 = 216dp ≈ 4.9 行（可用）；
    //   ⇒ 最低 = 290+8+3×40 = 418dp = 418/844 ≈ 0.495（列表仍有 3 行可点/可拖）。
    //
    // 为什么不写死这两个比例：外层 `AnimatedPadding` 让出键盘后可用高会变小，
    // 写死的比例会把常驻块压溢出（194 那次"列表连第一行都不构建"就是这一类）。
    // 按可用高折算的表现是：可用高变小 → 初始比例自动抬到"常驻块 + 1 行"、
    // 最低比例随之等于初始（此时不允许再收），常驻块永远压不扁。
    //
    // 安全区与字号都用运行时口径：安全区取真实 `MediaQuery.padding.bottom`；
    // 大字号会撑高页签/提示行/行高，因此把常驻块里**由文字撑起来的那部分**
    // （实测 56dp / 行高 20dp）按 `textScaler` 放大，固定间距（把手、内边距、
    // 分隔线）不放大。
    final double safeBottom = MediaQuery.paddingOf(context).bottom;
    final double availableHeight =
        math.max(1.0, MediaQuery.sizeOf(context).height - keyboardInset);
    final double textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    // 实测（220 之后）：常驻块去掉安全区 = 200 + 56×字号，三档实测见上方注释。
    const double chromeFixedPart = 200;
    const double chromeTextPart = 56;
    final double persistentBlock =
        chromeFixedPart + chromeTextPart * textScale + safeBottom;
    // 行高实测 44 / 50 / 64 → 24 + 20×字号（44 / 50 / 64，误差 < 1dp）。
    final double rowHeight = 24 + 20 * textScale;
    const double listPadding = 8;
    final double rowFraction = rowHeight / availableHeight;
    // 下限原始值：常驻块 + 3 行列表（屏高的比例）。
    final double minRaw =
        (persistentBlock + 3 * rowHeight + listPadding) / availableHeight;
    // 初始原始值：用户指定的 0.6；但必须比下限**至少高一行** —— 否则
    // `minChildSize == initialChildSize` 时尺寸永远不变，`updateSize` 早退
    // 也就不会派发 `DraggableScrollableNotification`，列表下拉既缩不动、
    // 也收不起来（实测 2.0 倍字号下卡在 0.717 一步都动不了）。
    final double initialRaw = math.max(0.6, minRaw + rowFraction);
    // 夹进 [下限, 0.9]：`DraggableScrollableSheet` 的构造 assert 要求
    // min ≤ initial ≤ max，`maxChildSize` 是 0.9。
    final double initialSize = math.min(0.9, initialRaw);
    final double minSize = math.min(initialSize, minRaw);

    return AnimatedPadding(
      duration: MediaQuery.maybeDisableAnimationsOf(context) ?? false
          ? Duration.zero
          : const Duration(milliseconds: 160),
      curve: Curves.easeOut,
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: DraggableScrollableSheet(
        // 初始/最低见上方算式：0.6 / ≈0.495（390×844，1.0 倍字号实测）。
        //
        // 下限之所以必须抬到"常驻块 + 3 行"：原来的 0.3 比常驻块还矮，
        // 列表会被压成 0 高、`RenderFlex` 溢出（实测 390×844 报 overflow 4px），
        // 而且列表高 0 之后**手指按不到它**，往下拖的手势没有接收者 ⇒ 面板
        // 卡在 ≈0.36 就再也收不动。抬到 0.495 后列表始终有 3 行可命中，
        // 一路拖到下限时 `shouldCloseOnMinExtent`(默认 true) 触发
        // `BottomSheet.onClosing` ⇒ 整个弹窗跟着收回（与拖顶部把手同效）。
        initialChildSize: initialSize,
        minChildSize: minSize,
        maxChildSize: 0.9,
        expand: false,
        // ── 不透明底色（P0：面板曾经整体透明，底下详情页全透上来）────────────
        //
        // 外层 `showModalBottomSheet` 是 `backgroundColor: Colors.transparent`
        // （为了不让 sheet 根那层 Material 的直角底色盖住圆角），所以**底色必须
        // 由这里补回来**。早先这里直接返回裸 `Column`，没有任何不透明层 ⇒ 整个
        // 面板透明，网络/本地页签、提交按钮与底下的详情页文字叠成一片。
        //
        // 两层是必要的：
        // - `ClipRRect`：与外层 `shape` **同一个 28** 圆角，裁掉内部内容的直角；
        // - `Material`：给不透明底色。用 `Material` 而不是 `ColoredBox` /
        //   `DecoratedBox`，是因为 `CheckboxListTile` 的整行水波与 `InkWell` 的墨迹
        //   都画在最近一层 Material 的 ink 上 —— 没有它，行点击的水波不显示
        //   （原型 `_ProtoSheet` 也是这个理由用 `Material`）。
        //
        // 底色取 `scheme.surface`：与原型 `_ProtoSheet`（`color: scheme.surface`）
        // 一致，也是 M3 底部面板的常规底色。
        builder: (context, scrollController) => ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          child: Material(
            color: Theme.of(context).colorScheme.surface,
            child: Column(
              children: [
                // ── 手把 + 页签条：与预览原型 `_ProtoSheetTabs`（L1395-1426）逐项一致 ──
                const SizedBox(height: 8),
                Container(
                  // 原型 36 宽（不是 40）、`outlineVariant` 色、全圆角 999。
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.outlineVariant,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                // 原型把手与 TabBar 之间只留 4（不是 8）。
                const SizedBox(height: 4),
                TabBar(
                  controller: _tab,
                  onTap: (_) => setState(() {}),
                  // 原型就是 M3 默认 `TabBar`：两个页签等分、选中主色 + 下划线指示器，
                  // 不额外定制。
                  tabs: const [Tab(text: '网络'), Tab(text: '本地')],
                ),
                Expanded(
                  child: TabBarView(
                    controller: _tab,
                    children: [
                      _buildPlatformTab(scrollController),
                      _buildLocalTab(scrollController),
                    ],
                  ),
                ),
                SafeArea(
                  top: false,
                  // 原型底栏口径原为 `fromLTRB(16, 12, 16, 20)`（L1519-1521）；
                  // 220：用户要求新建区上下空白减半，输入框与按钮之间那 12 也
                  // 一并减半 ⇒ top 12 → 6。左右 16 与底部 20 仍保持原型口径。
                  // 高度由按钮自己决定（不再统一写死 56）。
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 6, 16, 20),
                    child: _buildBottomBar(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 底栏：**一行两按钮、整组左右对称居中**（用户明确要求）。
  ///
  /// ```
  /// [ + 新建并选中 ]      [ 收藏 ]
  /// ```
  ///
  /// - 左「新建并选中」只在**本地页签**出现：它建的是本地收藏夹，在网络页签上
  ///   没有意义（此时右侧提交按钮单独居中）。
  /// - 右：统一提交按钮（文案仍按「收藏 / 取消收藏 / 完成」三分支推导）。
  /// - 高度**还原历史**：不设 `minimumSize`，用 `FilledButton` / `TextButton`
  ///   默认高度（约 40；Material 的 `MaterialTapTargetSize` 仍把可点区撑到 48，
  ///   不违反 44 dp 下限）。
  /// - 两者用 `Wrap` 而不是裸 `Row`：2 倍字号 + 320 dp 下两个按钮可能放不下一行，
  ///   那时整组换行而不是溢出（`WrapCrossAlignment.center` 保证换行后仍对齐）。
  Widget _buildBottomBar() {
    final bool showCreate = _tab.index == 1;
    final children = <Widget>[
      if (showCreate)
        TextButton.icon(
          onPressed: _busy ? null : _createLocal,
          icon: const Icon(Icons.create_new_folder_outlined),
          label: const Text('新建并选中'),
        ),
      _buildSubmitButton(),
    ];
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      // 两按钮之间的固定间距（16~24 之间取 20，视觉上"左右各一个"）。
      spacing: 20,
      runSpacing: 8,
      children: children,
    );
  }

  /// 常驻的统一提交按钮 —— 不再随页签二选一。
  Widget _buildSubmitButton() {
    // 文案与「将要发生的事」同源：
    // - 只有网络侧有变更 → 沿用既有文案（「收藏」/「取消收藏」）；
    // - 本地侧也参与 → 用中性文案「完成」，因为可能同时包含取消。
    final localWork = _localDiff;
    final platformWork = widget.canFavorite && effectivePlatformTarget != null;
    final String label;
    if (localWork || (_platformCommitted && !platformWork)) {
      label = '完成';
    } else if (!widget.canFavorite) {
      label = '收藏';
    } else {
      final isDeselect = _selectedFolderId == null;
      label = (isDeselect && widget.isFavorite) ? '取消收藏' : '收藏';
    }
    // 宽度按内容（用户：按钮「不用那么大」）；高度用默认（约 40，还原历史）。
    return FilledButton(
      onPressed: _canSubmit ? _submit : null,
      child: Text(label),
    );
  }

  Widget _buildPlatformTab(ScrollController controller) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    if (!widget.canFavorite) {
      // 未登录态：给出明确原因，且**不能**在这里提供任何收藏入口
      // （提交按钮由 `_buildSubmitButton` 统一置灰）。
      //
      // 文案是既有约定（`test/platform_favorite_panel_test.dart:540` 精确断言
      // 「登录 禁漫 后可使用平台收藏」），不改措辞。
      return ListView(
        controller: controller,
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
        children: [
          const SizedBox(height: 24),
          Row(
            children: [
              Icon(Icons.info_outline,
                  size: 24, color: scheme.onSurfaceVariant),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  '登录 ${widget.sourceTitle} 后可使用平台收藏',
                  style: theme.textTheme.bodyLarge
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
        ],
      );
    }
    if (_loadingFolders) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_foldersError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            _foldersError!,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }
    final folders = _folders ?? const <FavoriteFolderOption>[];
    if (folders.isEmpty) {
      return Center(
        child: Text(
          '暂无平台收藏夹',
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView(
      controller: controller,
      // 与本地页签同一套列表内边距（原型口径 `fromLTRB(16, 4, 16, 4)`），
      // 两个页签的行左边缘才对得齐。
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      children: [
        for (final folder in folders)
          _buildFolderRow(
            key: ValueKey('folder-${folder.id}'),
            name: folder.name,
            selected: _selectedFolderId == folder.id,
            onTap: () => _selectFolder(folder.id),
          ),
      ],
    );
  }

  Widget _buildFolderRow({
    required Key key,
    required String name,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return InkWell(
      key: key,
      onTap: _busy ? null : onTap,
      child: SizedBox(
        // 行高与本地页签的夹行一致（原型 `--row-h: 44`，此处留 48 便于点击）。
        height: 48,
        width: double.infinity,
        child: Padding(
          // 行内左右各 4（外层列表已给 16），与本地行 `contentPadding` 同口径。
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            children: [
              Icon(
                // 图标随选中变化，与本地行同一规则。
                selected ? Icons.folder : Icons.folder_outlined,
                size: 24,
                color: scheme.secondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyLarge,
                ),
              ),
              if (selected) const AnimatedCheckIcon(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLocalTab(ScrollController controller) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final media = MediaQuery.of(context);
    final groups = _groupService.groups;

    // 列表 = 当前组的已有夹 + 待在**当前组**新建的夹（pending 按组归属过滤，
    // 否则在 A 组新建的夹会串到 B 组的列表里）。
    final groupId = _effectiveGroupId;
    final folders = <String>[
      ..._localFoldersInSelectedGroup(),
      for (final entry in _localPending.entries)
        if (entry.value == groupId &&
            !_localManager.folderNames.contains(entry.key))
          entry.key,
    ];

    // ── 布局：固定头 + 滚动列表 + 固定新建区 ──────────────────────────────
    //
    // 为什么新建区不能放在滚动列表里（这一条是实测出来的，不是风格偏好）：
    // `ListView` 只构建视口附近的 child。新建区排在列表末尾时会落在视口外，
    // 于是 `_createLocal` 的回调**从未被调用**（实测 pending 始终为 {}），
    // 用户看到的就是"点「新建并选中」没反应"。设计稿把 `.new-folder` 定为
    // `flex: 0 0 auto` 的常驻区正是这个道理，这里照做。
    //
    // 新建区高度必须克制：本面板初始只有 68% 高、下方还有 60 的提交按钮。
    // 之前把输入框 + 归属行 + 按钮全套常驻时列表被挤到无法点按（实测
    // `CheckboxListTile` 命中位置偏移到面板外），所以这里只常驻**按钮**，
    // 输入框与归属行收进列表末尾——点开时自然滚到，且列表仍有可点高度。
    final list = ListView(
      controller: controller,
      // 原型口径（`_ProtoPanelLocalBody` L1469）：`fromLTRB(16, 4, 16, 4)`。
      // 行自身的 `contentPadding` 只留 4，两侧视觉合计 20 与原型一致。
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      children: [
        // 空态交给真实组件 `FavoriteGroupEmptyState`（原型 `_ProtoPanelEmptyBody`
        // L1609-1615 就是直接用它）：它自带「新建收藏夹」入口与说明，比一句
        // 「暂无收藏夹，请先新建」更能指路。
        //
        // ⚠️ 用 `SizedBox` 给它一个确定高度：它内部是 `Center > SingleChildScrollView`，
        // 直接放进 `ListView`（无界高度）会抛 `BoxConstraints forces an infinite height`。
        if (folders.isEmpty)
          SizedBox(
            height: 260,
            child: FavoriteGroupEmptyState(
              // 新建收藏夹：复用面板既有的 `_createLocal`（暂存 + 勾选），
              // 与「新建并选中」是同一条路径。
              onCreateFolder: _busy ? () {} : _createLocal,
              // 空库里"从其它组移入"没有意义（`hasAnyFolderElsewhere: false`
              // 会让组件自己隐藏该入口），这里给 noop。
              onMoveFolder: () {},
              hasAnyFolderElsewhere: false,
            ),
          ),
        // ── 当前组的收藏夹行（预览原型 `_ProtoPanelLocalBody._row` 口径）──────
        //
        // 保留 `CheckboxListTile`：`checkboxShape: CircleBorder()` 给圆点勾选、
        // `visualDensity(vertical:-4)` + `contentPadding(horizontal:4)` 压到原型的
        // 行高与内边距、`controlAffinity: trailing` 把勾选框放行尾。
        // **不设 `tileColor`**（原型明确不整行换底色）。
        for (final folder in folders)
          _LocalFolderRow(
            folderName: folder,
            // 数量来自组快照（`LocalFavoriteFolderView.count`）；pending 新夹还没有。
            count: _localManager.folderNames.contains(folder)
                ? _groupService.folderCounts[folder] ?? 0
                : null,
            pending: _localPending.containsKey(folder) &&
                !_localManager.folderNames.contains(folder),
            selected: _localSelected.contains(folder),
            enabled: !_busy,
            onChanged: (value) => _toggleLocal(folder, value),
          ),
        // 给底部按钮留出空间，避免最后一项被盖住。
        SizedBox(height: math.max(16, media.padding.bottom)),
      ],
    );

    // ── 固定底栏：新建区整块常驻（②③）──────────────────────────────────
    //
    // 用户明确要求「输入框 + 归属行 + 新建并选中」**一直可见**，不能滚到列表
    // 底部才看到；因此整块移出滚动区，作为 `Column` 的固定子项，`Expanded`
    // 留给列表。
    //
    // 「常驻会挤列表」的正解不是把新建区塞回列表，而是让**列表自己滚**：
    // 列表本来就能滚，可见高度被压缩只是"一屏少看几行"，不会像固定高度的
    // 网格那样被裁掉且救不回来。
    return Column(
      children: [
        // ── 常驻头部：分组栏 + 提示行 + 错误 ────────────────────────────────
        //
        // 这三块本来就该一直可见（用户要随时能切组、随时看到失败原因），
        // 放进滚动区会被新建区一起挤下去。它们高度固定且很小，常驻后
        // 列表仍有可点高度。
        if (groups.isNotEmpty)
          GroupTabBar(
            groups: [
              for (final group in groups)
                GroupTabBarItem(id: group.groupId, label: group.displayName),
            ],
            selectedId: groupId,
            mode: GroupTabBarMode.browse,
            onSelected: (id) {
              if (id == _effectiveGroupId) return;
              setState(() => _selectedGroupId = id);
            },
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(
            // 文案按空/非空分流（原型 `_ProtoPanelEmptyBody` L1600-1607 vs
            // `_ProtoPanelLocalBody` L1458-1465）：
            // - 当前组没有任何夹 → 「新建收藏夹后会自动勾选」（此时重点是去新建）；
            // - 有夹 → 「勾选收藏夹后点「完成」生效」（重点是去勾选）。
            folders.isEmpty ? '新建收藏夹后会自动勾选' : '勾选收藏夹后点「完成」生效',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        if (_localError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Text(
              _localError!,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
        Expanded(child: list),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Divider(height: 1, color: scheme.outlineVariant),
        ),
        Padding(
          // 上边距 12 → 6 → 3（用户两次要求减半：214 "留白减少一半"，
          // 220 "上下的空白还可以再减少一半"）。左右 16 / 下 0 不动。
          padding: const EdgeInsets.fromLTRB(16, 3, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _localName,
                enabled: !_busy,
                // 与预览原型逐项一致（`_ProtoPanelLocalBody` L1481-1501）：
                // 下划线输入框（不是描边方框）、label「新收藏夹名称」、
                // 归属提示是**输入框的 suffixIcon**（贴尾部），不是独立一行。
                decoration: InputDecoration(
                  labelText: '新收藏夹名称',
                  hintText: '例如：2024 冬 新刊',
                  // 220：用户要求新建区上下空白再减一半。`isDense: true` 把
                  // 下划线输入框内部上下 `contentPadding` 从 16 收到 8，
                  // 这是视觉空白的主因（外层 padding 只占 3~6dp）。
                  // 输入框总高仍由 Material 的最小点击区撑着（实测 48dp，
                  // 不低于 44），label 与下划线的距离也仍在一行文字高度内。
                  isDense: true,
                  suffixIcon: Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Center(
                      widthFactor: 1,
                      // 归属提示贴在输入框尾部：一眼看到会建在哪个分组。
                      child: Text(
                        '将建在 ${_effectiveGroupName()} 分组',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ),
                ),
              ),
              // 「+ 新建并选中」已按用户要求**移到底栏**（与提交按钮同一行、左右
              // 对称居中，见 `_buildBottomBar`）。这里只留输入框与归属提示。
            ],
          ),
        ),
      ],
    );
  }
}

/// 面板里的一行收藏夹（预览原型 `_ProtoPanelLocalBody._row` 的权威口径）。
///
/// 逐项对齐原型（`test/preview/favorite_ops_dart_preview_test.dart` L1538-1585）：
/// - 复选框在**行尾**（`controlAffinity: trailing`）；
/// - **不设 `tileColor`**：原型明确"不整行换底色"；
/// - `visualDensity: VisualDensity(vertical: -4)`（行高约 44）；
/// - `contentPadding: horizontal 4`（外层列表已有 16，合计 20 与原型一致）；
/// - 图标 `folder` / `folder_outlined` **随选中变化**，24、`secondary`；
/// - 夹名 `bodyLarge` 单行省略；
/// - 数量是**纯文字**（`bodySmall` + `onSurfaceVariant`），不是胶囊徽章。
class _LocalFolderRow extends StatelessWidget {
  const _LocalFolderRow({
    required this.folderName,
    required this.selected,
    required this.enabled,
    required this.onChanged,
    this.count,
    this.pending = false,
  });

  final String folderName;
  final bool selected;
  final bool enabled;
  final bool pending;

  /// 该夹内的漫画数；null 时不显示（原型里恒有，真实面板按快照给）。
  final int? count;

  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return CheckboxListTile(
      value: selected,
      onChanged: enabled ? (value) => onChanged(value == true) : null,
      // 行高约 44（原型注释：设计稿 `--row-h: 44`）。
      visualDensity: const VisualDensity(vertical: -4),
      controlAffinity: ListTileControlAffinity.trailing,
      // 原型用 `CircleBorder` 的圆点勾选（这一条是你此前已认可的形态，保留）。
      checkboxShape: const CircleBorder(),
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      // 不写 `tileColor`：原型口径是"不整行换底色"。
      title: Row(
        children: [
          Icon(
            // 图标随选中变化（原型 `checked ? folder : folder_outlined`）。
            selected ? Icons.folder : Icons.folder_outlined,
            size: 24,
            color: scheme.secondary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              folderName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyLarge,
            ),
          ),
          if (count != null) ...[
            const SizedBox(width: 8),
            // 数量是纯文字，不是胶囊徽章。
            Text(
              '$count',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
      subtitle: pending
          ? Text(
              '待新建',
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            )
          : null,
    );
  }
}

/// 本地侧一轮提交的结局。
///
/// [idle] 表示**没有可回传的结果**（无差异、或未挂载时提前返回）；
/// [ok] 为 false 且 [idle] 为 false 表示明细有失败 —— 调用方应留在面板重试。
class _LocalSideOutcome {
  const _LocalSideOutcome(this.batch, {required this.ok}) : idle = false;
  const _LocalSideOutcome.idle()
      : batch = null,
        ok = false,
        idle = true;

  final LocalFavoriteBatchResult? batch;
  final bool ok;
  final bool idle;
}
