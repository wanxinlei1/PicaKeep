import 'package:flutter/material.dart';

import 'package:picakeep/components/animated_check_icon.dart';
import 'package:picakeep/components/group_tab_bar.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/share_plaza/plaza_destination.dart';
import 'package:picakeep/pages/share_plaza/widgets/plaza_segmented_tabs.dart';

/// 「放进目标夹」/「选择目标收藏夹」面板的结果。
///
/// 面板一共有三种用途，结果都收敛到本类，调用方按用途取字段：
///
/// 1. **单目标写入**（复制 / 移动，`multiSelect: false`）：[targets] 只有一个
///    元素，写入结果在 [results]（键 = 目标夹名）里，[comics] 是本次写入涉及的
///    漫画。`_placeSelectedTo` 的既有解构（`target` / `result` / `comics`）继续
///    可用 —— 那是只给这条历史路径用的便捷访问器。
/// 2. **多目标写入**（复制，`multiSelect: true`）：用户一次勾多个目标夹，面板
///    逐夹串行写入；[targets] 按候选顺序给出全部目标，[results] 逐夹给出**真实
///    逐关系结果**。某个目标夹整体写入抛异常时它不在 [results] 里，而在
///    [targetFailures] 里 —— 其余目标夹的结果照常保留（失败隔离，见面板提交逻辑）。
/// 3. **只选目标**（更新信息，`selectionOnly: true`）：不写库，[results] /
///    [targetFailures] / [comics] 为空，只有 [targets]。
/// 4. **无来源夹写入**（收藏到本地，`selectionOnly: false` + `sourceFolder: null`
///    + 非空 `comics`）：结果口径同多目标写入（[targets] 全部目标、[results]
///    逐夹真实结果、[targetFailures] 整夹异常）。
class LocalFolderCopyOutcome {
  /// 单目标写入（复制 / 移动的既有路径）。
  LocalFolderCopyOutcome.single({
    required String target,
    required LocalFavoriteBatchResult result,
    required List<FavoriteItem> comics,
  })  : targets = List<String>.unmodifiable(<String>[target]),
        results = Map<String, LocalFavoriteBatchResult>.unmodifiable(
          <String, LocalFavoriteBatchResult>{target: result},
        ),
        targetFailures = const <String, String>{},
        comics = List<FavoriteItem>.unmodifiable(comics),
        selectedOnly = false;

  /// 多目标写入 / 只选目标。
  LocalFolderCopyOutcome.multi({
    required this.selectedOnly,
    required List<String> targets,
    Map<String, LocalFavoriteBatchResult> results =
        const <String, LocalFavoriteBatchResult>{},
    Map<String, String> targetFailures = const <String, String>{},
    List<FavoriteItem> comics = const <FavoriteItem>[],
  })  : targets = List<String>.unmodifiable(targets),
        results = Map<String, LocalFavoriteBatchResult>.unmodifiable(results),
        targetFailures = Map<String, String>.unmodifiable(targetFailures),
        comics = List<FavoriteItem>.unmodifiable(comics);

  /// 用户选中的**全部**目标（候选顺序；只选模式下这就是全部返回值语义）。
  ///
  /// 单目标模式恒为单元素列表；写入结果按夹名索引在 [results] / [targetFailures]。
  final List<String> targets;

  /// 逐目标夹的真实逐关系结果（单目标模式同样有这一份）。
  ///
  /// 判据是数据层 `addComicsToFolders` 的 `LocalFavoriteRelationResult.status`
  /// （added / alreadyPresent / failed），不是"发出去就算成功"。
  final Map<String, LocalFavoriteBatchResult> results;

  /// 整个目标夹写入抛异常时的原因（键 = 目标夹名）。
  ///
  /// 只在多目标写入里可能出现：单个夹把 `addComicsToFolders` 抛起来时，面板
  /// **记下原因继续下一个夹**，不吞掉已经成功的夹；这些夹的条目数由调用方用
  /// [comics] 折算失败数。
  final Map<String, String> targetFailures;

  /// 本次提交涉及的漫画（整夹 = 全集；多选 = 选中的那几本）。只选模式为空。
  final List<FavoriteItem> comics;

  /// 只选目标、没有写库。调用方据此区分"选择结果"和"写入结果"。
  final bool selectedOnly;

  /// 跨目标夹累加的**新增关系数**（与 [buildLocalFolderCopySummary] 同口径）。
  int get addedRelations =>
      results.values.fold<int>(0, (sum, r) => sum + r.addedRelations);

  /// 跨目标夹累加的**已存在关系数**。
  int get alreadyPresentRelations =>
      results.values.fold<int>(0, (sum, r) => sum + r.alreadyPresentRelations);

  /// 跨目标夹累加的**失败关系数**；整夹写入抛异常时该夹涉及的 [comics] 条
  /// 都算失败（与 [buildLocalFolderCopySummary] 同一口径）。
  int get failedRelations =>
      results.values.fold<int>(0, (sum, r) => sum + r.failedRelations) +
      targetFailures.length * comics.length;

  /// 是否全部完成（含「全部已存在」）：每个目标夹都有写入结果、没有逐关系
  /// 失败、也没有整夹写入异常。只选模式恒为 false（没有写库）。
  ///
  /// 「收藏到本地」据此决定是否退出选择态（沿用 `LocalFavoriteBatchResult`
  /// 的 `allCompleted` 语义）；部分失败 / 整夹异常保留选择态可重试。
  bool get allCompleted =>
      !selectedOnly &&
      targets.isNotEmpty &&
      results.length == targets.length &&
      targetFailures.isEmpty &&
      results.values.every((r) => r.failedRelations == 0);

  /// 旧调用方兼容：单目标写入模式下的唯一目标。
  ///
  /// **不要**在多选 / 只选模式用它 —— 那只等于第一个目标，不是全部。
  String get target => targets.first;

  /// 旧调用方兼容：单目标写入模式下的唯一写入结果。
  ///
  /// 只选模式没有写入结果，误用会抛 [StateError]（而不是静默给一份空结果）。
  LocalFavoriteBatchResult get result {
    final value = results[targets.first];
    if (value == null) {
      throw StateError('LocalFolderCopyOutcome.result 只适用于单目标写入模式');
    }
    return value;
  }
}

/// 只选模式下的一个候选分组（顺序即页面上的页签顺序）。
///
/// 只描述显示需要的信息、不认识数据层类型：收藏页把组快照映射成它，面板因此
/// 可以在没有数据库、没有组服务的环境里单独测量与测试。
@immutable
class LocalFolderTargetGroup {
  const LocalFolderTargetGroup({required this.id, required this.label});

  /// 稳定身份（选择与高亮一律以它为准，不是下标、不是名字）。
  final String id;

  /// 用户可见的组名。
  final String label;
}

/// 只选模式下的一个候选收藏夹。
@immutable
class LocalFolderTargetFolder {
  const LocalFolderTargetFolder({
    required this.folderName,
    required this.groupId,
    this.count = 0,
  });

  final String folderName;
  final String groupId;

  /// 夹内条目数（只作说明用；面板不拿它做写入判断）。
  final int count;
}

/// 弹出「放进收藏夹」底部面板。
///
/// 形态对齐网络收藏面板的**本地页签**（手把 + 标题 + 分组栏 + 列表 + 底栏主
/// 按钮）。三种用法共用这**一份实现**，只靠参数区分：
///
/// - 复制 / 移动：`multiSelect: false`（移动**只能**单选，见下），选一个目标夹，
///   确认后把漫画写进去；
/// - 复制（多目标）：`multiSelect: true`，勾多个目标夹，确认后**逐夹串行**写入；
/// - 更新信息（只选目标）：`multiSelect: true, selectionOnly: true`，勾选出的
///   收藏夹即时回传，**不写库** —— 更新流程要逐个夹开进度框，写入时机在调用方。
/// - 无来源夹写入（收藏到本地，2026-12-19 起）：`sourceFolder: null` +
///   非空 `comics` + `multiSelect: true`。在线条目不是从某个本地夹来的，没有
///   「来源」夹可排除/标注；候选夹仍取组快照，行尾出 Checkbox、底栏按钮实时报
///   勾选数，确认后由本面板逐夹串行写完再返回（与复制多目标同一套写入与失败
///   隔离）。[verb] 传「添加」时文案读作「添加到 N 个收藏夹」。
///
/// [allowCreateFolder] 为 true 时面板列表末尾多一块「新收藏夹名称 + 新建并选中」
/// （默认 false，既有复制 / 移动 / 更新信息调用零变化）；「收藏到本地」4 处传
/// true。新建夹同在线详情页「本地」页签的口径：名字先记为「待新建」并自动勾选，
/// 提交时才 `createFolder`（取消面板不会留下空夹）；已有同名夹直接切到它所在组
/// 并选中，不重复创建。
///
/// [comics] 为 null ⇒ **整夹**模式：写入 [sourceFolder] 的**全部**漫画；
/// 传入列表 ⇒ 只写这一批（漫画多选栏的「移动 / 复制」用它）。
///
/// [verb] 只影响写入模式的文案（底栏「复制到…」/「移动到…」/「添加到…」）。
///
/// [titleTrailing] 可选：标题行右侧的紧凑附加控件（124 §124.10 F3：「更新卡片
/// 信息」弹窗把自动更新开关移到标题行，不再占底栏）。默认 null，标题行与既有
/// 调用零变化；标题过长时自己省略，trailing 不被压缩。
///
/// [sourceFolder] 只有写入模式需要（只选模式没有"来源"）；为 null 时按只选模式
/// 处理（`selectionOnly` 必须为 true），**或**在写入模式下配合非空 [comics]
/// 作为「无来源夹的外部写入」。两者都不满足时断言失败。
///
/// 返回 null = 用户取消（点遮罩 / 返回键 / 下拖关闭，零副作用）；否则返回
/// [LocalFolderCopyOutcome]。写入模式返回时**写入已经完成** —— 本函数不会在
/// 落库完成前 pop（"先关再写会让失败无处提示"）。
///
/// 只有四个「收藏到本地」入口显式提供 [plaza]。选择分享时等面板退出后
/// 才调用编辑器，向原调用方返回 null，避免触发本地写入反馈或后台补全。
Future<LocalFolderCopyOutcome?> showLocalFolderCopySheet(
  BuildContext context, {
  String? sourceFolder,
  List<FavoriteItem>? comics,
  String verb = '复制',
  bool multiSelect = false,
  bool selectionOnly = false,
  String? title,
  String? hint,
  Widget? titleTrailing,
  String Function(int selectedCount)? confirmLabelBuilder,
  List<LocalFolderTargetGroup> targetGroups = const <LocalFolderTargetGroup>[],
  List<LocalFolderTargetFolder> targetFolders =
      const <LocalFolderTargetFolder>[],
  bool allowCreateFolder = false,
  Widget? footer,
  PlazaDestination? plaza,
  bool initialSharing = false,
}) async {
  assert(
    selectionOnly || sourceFolder != null || comics != null,
    '写入模式必须给出来源收藏夹（sourceFolder）或要写入的漫画（comics）',
  );
  assert(
    !selectionOnly || sourceFolder == null,
    '只选模式没有来源收藏夹，不该传 sourceFolder',
  );
  assert(
    selectionOnly || targetFolders.isEmpty,
    '只选模式的候选夹只在 selectionOnly 下使用',
  );
  assert(
    !(selectionOnly && allowCreateFolder),
    '只选模式不写库，不能开新建收藏夹（待建夹要到提交写入时才创建）',
  );
  assert(plaza == null || !selectionOnly);
  final result = await showModalBottomSheet<Object>(
    context: context,
    // 面板 = 常驻头 + 可滚列表 + 常驻底栏，必须放开高度限制，
    // 否则 `DraggableScrollableSheet` 拿不到可用高度（列表被压到不可点）。
    isScrollControlled: true,
    builder: (sheetContext) => Padding(
      padding:
          EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(sheetContext).bottom),
      child: _LocalFolderCopySheet(
        sourceFolder: sourceFolder,
        comics: comics,
        verb: verb,
        multiSelect: multiSelect,
        selectionOnly: selectionOnly,
        title: title,
        hint: hint,
        titleTrailing: titleTrailing,
        confirmLabelBuilder: confirmLabelBuilder,
        targetGroups: targetGroups,
        targetFolders: targetFolders,
        allowCreateFolder: allowCreateFolder,
        footer: footer,
        plaza: plaza,
        initialSharing: initialSharing,
      ),
    ),
  );
  if (result is PlazaDraftChoice && plaza != null && context.mounted) {
    await plaza.edit(context, result);
  }
  return result is LocalFolderCopyOutcome ? result : null;
}

/// 把复制的写入结果汇总成**一条**提示（多目标时按夹汇总，不逐夹连弹）。
///
/// 口径：
/// - `新增 / 已存在 / 失败` 都是**逐关系**计数，跨目标夹累加（一个夹 × 一本 = 一条关系）；
/// - 某个目标夹整体写入抛异常（见 [LocalFolderCopyOutcome.targetFailures]）时，
///   那个夹的 [LocalFolderCopyOutcome.comics] 本全部计入失败数，并取第一条原因；
/// - **单目标**时逐字保持改版前的四条文案（`_placeSelectedTo` 的复制分支一直用
///   这套话术，用户已经熟悉），多目标才换"复制到 N 个收藏夹"的汇总口径。
///
/// [verb] 是文案里的写入动词；**默认「复制」逐字保持既有调用（复制 / 移动）的
/// 文案不回归**，只有动词不同的调用才传（「收藏到本地」传「添加」→「已添加 N 本
/// 到 N 个收藏夹」）。只改动词位置，不改计数口径。
String buildLocalFolderCopySummary(
  LocalFolderCopyOutcome outcome, {
  String verb = '复制',
}) {
  final targets = outcome.targets;
  if (targets.isEmpty) return '没有可$verb的目标收藏夹';

  var added = 0;
  var already = 0;
  var failed = 0;
  String? firstError;
  for (final entry in outcome.results.entries) {
    final result = entry.value;
    added += result.addedRelations;
    already += result.alreadyPresentRelations;
    failed += result.failedRelations;
    // 取第一条有内容的逐关系错误：不逐条罗列，避免提示过长。
    if (firstError == null) {
      for (final relation in result.relations) {
        if (relation.status != LocalFavoriteAddStatus.failed) continue;
        final error = relation.error?.trim();
        if (error != null && error.isNotEmpty) {
          firstError = error;
          break;
        }
      }
    }
  }
  for (final error in outcome.targetFailures.values) {
    // 整个夹没写成：这个夹涉及的每本都算失败（否则"失败 0 本"会误导）。
    failed += outcome.comics.length;
    final reason = error.trim();
    if (firstError == null && reason.isNotEmpty) firstError = reason;
  }

  // ── 单目标：与改版前逐字一致 ──────────────────────────────────────────────
  if (targets.length == 1) {
    final target = targets.first;
    if (failed > 0) return '有 $failed 本$verb到「$target」失败，请重试';
    if (already > 0 && added == 0) return '「$target」中已有这 $already 本';
    if (added == 0) return '没有需要$verb的新漫画';
    return '已$verb $added 本到「$target」';
  }

  // ── 多目标：先说是哪几个夹，再报新增 / 已存在 / 失败 ─────────────────────
  if (failed > 0) {
    final summary = '$verb完成：新增 $added 本到 ${targets.length} 个收藏夹，'
        '已存在 $already 本，失败 $failed 本';
    return firstError == null ? summary : '$summary。原因示例：$firstError';
  }
  if (added == 0 && already > 0) {
    return '选中的 ${targets.length} 个收藏夹里都已有这 $already 本';
  }
  if (already > 0) {
    return '已$verb $added 本到 ${targets.length} 个收藏夹（另有 $already 本已存在）';
  }
  return '已$verb $added 本到 ${targets.length} 个收藏夹';
}

/// 把写入模式的 [LocalFolderCopyOutcome] 汇总成**一条**操作反馈（不写库、
/// 不改选择态，调用方在面板关闭后调用）。
///
/// 状态口径与 `showLocalFavoriteResultFeedback(batch: true)` 一致：有失败 →
/// 有新增为 `partial`、否则 `failed`；全部已存在 → `existing`；其它 →
/// `success`。`favoriteTarget` 只在确有新增关系时置 true（播填充动效）。
///
/// 只用于写入完成的结果（`outcome.selectedOnly` 为 false）；跳过条目的说明由
/// 调用方另拼进同一条提示（避免同一 route 的 feedback host 叠两条）。
///
/// 「有跳过条目」时调用方仍用 [localFolderCopyOutcomeStatus] 取同一状态，别手工
/// 另写一份分支（否则「全部已存在 + 有跳过」会被误报成 `partial`）。
void showLocalFolderCopyFeedback(
  BuildContext context,
  LocalFolderCopyOutcome outcome, {
  String verb = '复制',
}) {
  assert(!outcome.selectedOnly, '只选模式没有写入结果，不该按写入结果提示');
  final added = outcome.addedRelations;
  showOperationFeedback(
    context,
    buildLocalFolderCopySummary(outcome, verb: verb),
    kind: OperationFeedbackKind.localFavorite,
    status: localFolderCopyOutcomeStatus(outcome),
    favoriteTarget: added > 0 ? true : null,
  );
}

/// 写入结果的反馈**状态**口径（与 [showLocalFolderCopyFeedback] 同一判定）。
///
/// - 有失败：有新增为 [OperationFeedbackStatus.partial]，否则 `failed`；
/// - 没有新增、但已有已存在项：`existing`（全部已存在）；
/// - 其它：`success`。
///
/// 「有跳过条目」的调用方把跳过原因并入同一条提示时，**状态也走本函数**：
/// 全部已存在仍是 `existing`，不能因为「有跳过」就退化成 `partial`。
OperationFeedbackStatus localFolderCopyOutcomeStatus(
    LocalFolderCopyOutcome outcome) {
  final added = outcome.addedRelations;
  final failed = outcome.failedRelations;
  if (failed > 0) {
    return added > 0
        ? OperationFeedbackStatus.partial
        : OperationFeedbackStatus.failed;
  }
  if (added == 0 && outcome.alreadyPresentRelations > 0) {
    return OperationFeedbackStatus.existing;
  }
  return OperationFeedbackStatus.success;
}

class _LocalFolderCopySheet extends StatefulWidget {
  const _LocalFolderCopySheet({
    this.sourceFolder,
    this.comics,
    this.verb = '复制',
    this.multiSelect = false,
    this.selectionOnly = false,
    this.title,
    this.hint,
    this.titleTrailing,
    this.confirmLabelBuilder,
    this.targetGroups = const <LocalFolderTargetGroup>[],
    this.targetFolders = const <LocalFolderTargetFolder>[],
    this.allowCreateFolder = false,
    this.footer,
    this.plaza,
    this.initialSharing = false,
  });

  /// 来源夹名：既用于读全集，也用于在列表里**禁用并标注「来源」**。
  ///
  /// 只选模式为 null；写入模式也可以为 null（无来源夹的外部写入，例如在线条目
  /// 收藏到本地）——此时必须传非空 [comics]。
  final String? sourceFolder;

  /// 要写入目标夹的漫画；null = 整夹（读 [sourceFolder] 的全集）。
  final List<FavoriteItem>? comics;

  /// 底栏按钮 / 标题里的动词（「复制」或「移动」）。
  final String verb;

  /// 多选目标（列表行尾出复选态、点击切换勾选、底栏按钮报选中数）。
  ///
  /// **移动不开放多选**：一本漫画同时"移"到多个夹语义矛盾（复制的语义才是
  /// 一份内容进多个目的地）。因此 `_placeSelectedTo(move: true)` 传 false。
  final bool multiSelect;

  /// 只选目标、不写库（更新信息用）。
  ///
  /// 语义与复制不同：复制是"选目标 → 立即写入 → 开进度"，更新信息是"选目标 →
  /// 调用方逐个夹开进度框"。面板只负责挑，不越权决定写入时机。
  final bool selectionOnly;

  /// 面板标题（只选模式必须给；写入模式默认「复制到收藏夹」/「移动到收藏夹」）。
  final String? title;

  /// 标题下方说明文案；为空时按模式给默认文案。
  final String? hint;

  /// 标题行右侧的附加控件（124 §124.10 F3）：与标题同一行、靠右；默认 null。
  ///
  /// 用 [Expanded] 包标题 + 尾随控件，标题过长时自己省略而不是把控件顶出屏；
  /// 360dp 下「更新卡片信息」+「自动更新信息 [开关] ⓘ」实测能同行走完。
  final Widget? titleTrailing;

  /// 多选 / 只选模式下底栏按钮文案生成器（入参 = 当前勾选数）。
  ///
  /// 例如更新信息传 `(n) => '更新选中的 $n 个'`；为空时用通用文案。
  final String Function(int selectedCount)? confirmLabelBuilder;

  /// 只选模式的候选分组（顺序 = 页签顺序）。
  final List<LocalFolderTargetGroup> targetGroups;

  /// 只选模式的候选夹；分组为空时平铺显示。
  final List<LocalFolderTargetFolder> targetFolders;

  /// 是否在列表末尾提供「新收藏夹名称 + 新建并选中」（默认 false，既有调用零变化）。
  final bool allowCreateFolder;

  /// 可选底栏插槽（放在提交按钮上方、与底栏同宽同边距）。
  ///
  /// 保留为通用槽位。124 §124.2 曾用它放「更新卡片信息」弹窗底部的自动更新
  /// 开关；§124.10 F3 按用户反馈把开关移到标题行（`titleTrailing`），更新信息
  /// 弹窗不再使用它。其它调用方（复制 / 移动 / 添加到收藏）仍默认 null、布局
  /// 零变化。
  final Widget? footer;
  final PlazaDestination? plaza;
  final bool initialSharing;

  @override
  State<_LocalFolderCopySheet> createState() => _LocalFolderCopySheetState();
}

/// 面板列表里的一行：只描述显示需要的信息。
class _FolderEntry {
  const _FolderEntry({
    required this.name,
    required this.count,
    this.isSource = false,
    this.pending = false,
  });

  final String name;
  final int count;
  final bool isSource;

  /// 本次会话里「待新建」的夹（提交时才真正 createFolder）。
  final bool pending;
}

class _LocalFolderCopySheetState extends State<_LocalFolderCopySheet> {
  final LocalFavoritesManager _manager = LocalFavoritesManager();

  /// 「新收藏夹名称」输入框（仅 [widget.allowCreateFolder] 时渲染）。
  final TextEditingController _folderNameController = TextEditingController();

  LocalFavoriteGroupService get _groupService =>
      LocalFavoriteGroupService.instance;

  /// 当前分组栏选中的组 id。写入模式的初值 = **来源夹所属组**（默认就落在
  /// "同一个组里找另一个夹"这个最常见的场景）；只选模式的初值 = 第一个候选组。
  String? _selectedGroupId;

  /// 用户是否自己切过组。
  ///
  /// 组快照比面板晚就绪时，[initState] 那次 `groupIdOfFolder` 会读不到来源夹的
  /// 归属、退回默认组；快照一到就要把初值补正回来 —— 但只在用户还没自己切过组
  /// 时补，否则会把用户的选择抢掉。
  bool _userPickedGroup = false;

  /// 勾选的目标夹名（多选 = 集合；单选 = 至多一个）。
  ///
  /// 用**夹名**而不是夹对象：面板的候选来自不同来源（组服务 / 调用方快照），
  /// 夹名是与数据层一致的稳定身份（夹在组间移动后名字不变）。
  final Set<String> _selectedTargets = <String>{};

  /// 本次会话「待新建」的夹 → 它要落进的组 id。
  ///
  /// 与在线详情页「本地」页签的 `_localPending` 同一模式：新建只暂存（列表里出
  /// 「待新建」行并自动勾选），提交时才真正 `createFolder`；取消面板不建空夹。
  /// value 为 `null` 表示旧 flat 语义（进默认组）。
  final Map<String, String?> _pendingFolderGroups = <String, String?>{};

  /// 来源夹里的漫画总数（异步读一次，用于说明与按钮文案）。
  int? _sourceCount;

  bool _sharing = false;
  late final PlazaDraftPickerController _draftPickerController =
      PlazaDraftPickerController();

  bool _busy = false;
  String? _error;

  /// 批量写入进度：null = 还没开始；`(已完成, 总数)` 来自
  /// `addComicsToFolders` 的 `onProgress`（它每 32 条让出一次事件循环，
  /// 大夹复制时按钮上的数字是真进度，不是假转圈）。
  ///
  /// 多目标写入时按**关系数**累加（每夹都重算一次分母，见 `_submitMultiWrite`）。
  (int, int)? _progress;

  bool get _selectionMode => widget.selectionOnly;

  bool get _multiSelection => widget.multiSelect;

  @override
  void dispose() {
    _folderNameController.dispose();
    _draftPickerController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _sharing = widget.plaza != null && widget.initialSharing;
    if (_selectionMode) {
      // 只选模式的候选由调用方给，没有异步读取；直接落在第一个组。
      _selectedGroupId =
          widget.targetGroups.isEmpty ? null : widget.targetGroups.first.id;
      return;
    }
    // 初值用来源夹自己的组：默认就落在"同一个组里找另一个夹"这个最常见的场景。
    final source = widget.sourceFolder;
    _selectedGroupId = source == null
        ? _groupService.defaultGroupId
        : (_groupService.groupIdOfFolder(source) ??
            _groupService.defaultGroupId);
    _loadGroups();
    _loadSourceComics();
  }

  /// 组快照可能还没就绪（本面板也能从搜索页的 `LocalFavoritesFolder` 打开，
  /// 那条路径不经过收藏页的 `FavoriteGroupUiBridge.ensureReady`）。先就绪再刷新，
  /// 失败也不抛给用户：列表按"分组暂不可用"如实说明，而不是伪装成空组。
  Future<void> _loadGroups() async {
    if (_selectionMode) return;
    try {
      await _groupService.ensureReady();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    setState(() {
      if (!_userPickedGroup) {
        final source = widget.sourceFolder;
        _selectedGroupId = source == null
            ? _groupService.defaultGroupId
            : (_groupService.groupIdOfFolder(source) ??
                _groupService.defaultGroupId);
      }
    });
  }

  /// 当前真正生效的组 id：选中的组在候选里不存在（首帧未就绪 / 该组被删）时
  /// 回落到默认口径，与收藏页、收藏面板同一套写法。
  String? get _effectiveGroupId {
    final wanted = _selectedGroupId;
    if (_selectionMode) {
      final groups = widget.targetGroups;
      if (groups.isEmpty) return null;
      for (final group in groups) {
        if (group.id == wanted) return wanted;
      }
      return groups.first.id;
    }
    for (final group in _groupService.groups) {
      if (group.groupId == wanted) return wanted;
    }
    return _groupService.defaultGroupId;
  }

  List<GroupTabBarItem> get _groupTabItems {
    if (_selectionMode) {
      return <GroupTabBarItem>[
        for (final group in widget.targetGroups)
          GroupTabBarItem(id: group.id, label: group.label),
      ];
    }
    return <GroupTabBarItem>[
      for (final group in _groupService.groups)
        GroupTabBarItem(id: group.groupId, label: group.displayName),
    ];
  }

  /// 某个组里的候选夹。
  ///
  /// 只选模式在分组为空时**平铺全部候选**（快照还没到时调用方给的是旧版夹名，
  /// 没有归属信息）；写入模式的分组为空会在列表处如实说明"分组暂不可用"。
  List<_FolderEntry> _foldersForGroupId(String? groupId) {
    if (_selectionMode) {
      return <_FolderEntry>[
        for (final folder in widget.targetFolders)
          if (groupId == null || folder.groupId == groupId)
            _FolderEntry(name: folder.folderName, count: folder.count),
      ];
    }
    final source = widget.sourceFolder;
    final entries = <_FolderEntry>[
      for (final folder in _groupService.foldersOf(groupId ?? ''))
        _FolderEntry(
          name: folder.folderName,
          count: folder.count,
          isSource: source != null && folder.folderName == source,
        ),
    ];
    // 待新建的夹按记下的归属组显示（组快照还没认识它，但用户得看得见自己
    // 刚输入的名字并看到勾选态）；已经建好的同名夹不再重复列。
    for (final entry in _pendingFolderGroups.entries) {
      if (entry.value != groupId) continue;
      if (entries.any((folder) => folder.name == entry.key)) continue;
      entries.add(_FolderEntry(name: entry.key, count: 0, pending: true));
    }
    return entries;
  }

  List<_FolderEntry> get _visibleFolders =>
      _foldersForGroupId(_effectiveGroupId);

  /// 按候选顺序把勾选结果排好（分组栏切换只改浏览范围，不改勾选集合）。
  ///
  /// 顺序取候选顺序而不是 `Set` 的插入顺序：用户看到列表是什么顺序，回传的
  /// 结果就该是什么顺序（调用方按这个顺序逐个更新，提示里的数字才稳定）。
  List<String> get _orderedSelected {
    final ordered = <String>[];
    final seen = <String>{};
    void take(String name) {
      if (_selectedTargets.contains(name) && seen.add(name)) ordered.add(name);
    }

    if (_selectionMode) {
      final groups = widget.targetGroups;
      if (groups.isEmpty) {
        for (final folder in widget.targetFolders) {
          take(folder.folderName);
        }
      } else {
        for (final group in groups) {
          for (final folder in widget.targetFolders) {
            if (folder.groupId == group.id) take(folder.folderName);
          }
        }
      }
    } else {
      for (final group in _groupService.groups) {
        for (final folder in _groupService.foldersOf(group.groupId)) {
          take(folder.folderName);
        }
      }
    }
    // 兜底：候选里找不到的勾选项也带上，绝不静默丢掉用户的选择。
    for (final name in _selectedTargets) {
      take(name);
    }
    return ordered;
  }

  /// 面板要写入的漫画：传了 [widget.comics] 就只这批，否则读来源夹全集。
  ///
  /// 每次现读（而不是把结果缓存到字段）：提交瞬间以库为准，避免用户在面板里
  /// 停留期间库被别处改动后写进过期数据。`getAllComics` 是**同步**整表查询。
  List<FavoriteItem> _resolveComics() =>
      widget.comics ?? _manager.getAllComics(widget.sourceFolder ?? '');

  /// 来源夹里的**全部**漫画（整夹模式）或本次要写的那批（多选模式）。
  ///
  /// `LocalFavoritesManager.getAllComics` 是同步读已提交状态的整表查询
  /// （`select * from "夹名" ORDER BY display_order`，主/次库合并），**没有分页**，
  /// 因此整夹模式下拿到的是全集，不是"界面上已加载的那一屏"。
  Future<void> _loadSourceComics() async {
    if (_selectionMode) return;
    try {
      await _manager.ensureReady();
      final comics = _resolveComics();
      if (!mounted) return;
      setState(() => _sourceCount = comics.length);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '读取收藏夹失败：$e');
    }
  }

  /// 点击一行：多选切换勾选；单选是"选中该目标"（再点一次取消，与复制面板一致）。
  void _toggleFolder(String folder) {
    if (_busy || folder == widget.sourceFolder) return;
    setState(() {
      _error = null;
      if (_multiSelection) {
        if (!_selectedTargets.remove(folder)) _selectedTargets.add(folder);
        return;
      }
      final wasOnlySelected =
          _selectedTargets.length == 1 && _selectedTargets.contains(folder);
      _selectedTargets.clear();
      if (!wasOnlySelected) _selectedTargets.add(folder);
    });
  }

  /// 当前组显示名（「将建在「X」分组」用）。
  String get _effectiveGroupName {
    final id = _effectiveGroupId;
    for (final group in _groupService.groups) {
      if (group.groupId == id) return group.displayName;
    }
    return '默认';
  }

  /// 「新建并选中」：输入的新收藏夹名记为待新建（归属当前组）并立即选中。
  ///
  /// 口径与在线详情页「本地」页签 / 旧批量选夹对话框一致：
  /// - 空名 / 含英文双引号 → 就地报错（`_error`），不建夹；
  /// - 已有同名夹 → 不重复建，切到它所在组并选中（多选追加；单选成为唯一目标）；
  /// - 新名字 → 暂存 `_pendingFolderGroups`，行尾出「待新建」标签并自动勾选；
  ///   提交前取消勾选则不建。
  void _createFolderDraft() {
    if (_busy) return;
    final name = _folderNameController.text.trim();
    if (name.isEmpty || name.contains('"')) {
      setState(() => _error = name.isEmpty ? '请输入收藏夹名称' : '收藏夹名称不合法');
      return;
    }
    setState(() {
      _error = null;
      final existingGroup = _groupService.groupIdOfFolder(name);
      if (existingGroup != null) {
        // 已经存在（可能在另一个组）：切过去，保证用户看得见选中态。
        _userPickedGroup = true;
        _selectedGroupId = existingGroup;
      } else {
        _pendingFolderGroups[name] = _effectiveGroupId;
      }
      if (_multiSelection) {
        _selectedTargets.add(name);
      } else {
        _selectedTargets
          ..clear()
          ..add(name);
      }
      _folderNameController.clear();
    });
  }

  /// 提交时把「待新建」的目标夹真正建出来（逐夹 await，创建失败记原因不抛）。
  ///
  /// 返回 `夹名 → 失败原因`；创建成功的从 `_pendingFolderGroups` 移除（之后重试
  /// 不再重复创建，`foldersOf` 已是真实夹行），已存在同名夹直接当成功。
  Future<Map<String, String>> _ensurePendingFolders(
      List<String> targets) async {
    final failures = <String, String>{};
    var changed = false;
    for (final target in targets) {
      if (!_pendingFolderGroups.containsKey(target)) continue;
      if (_manager.folderNames.contains(target)) {
        _pendingFolderGroups.remove(target);
        changed = true;
        continue;
      }
      try {
        await _manager.createFolder(
          target,
          FavoriteFolderCreateTarget.current,
          _pendingFolderGroups[target],
        );
        _pendingFolderGroups.remove(target);
        changed = true;
      } catch (e) {
        failures[target] = '无法创建「$target」：$e';
      }
    }
    if (changed && mounted) setState(() {});
    return failures;
  }

  void _selectGroup(String groupId) {
    if (_busy || groupId == _effectiveGroupId) return;
    setState(() {
      _userPickedGroup = true;
      _selectedGroupId = groupId;
      // 单选：切组后旧目标已不在列表里，清掉避免"看不见的目标"还能提交。
      // 多选：**保留**勾选 —— 多选是一组目标，切组只是浏览过滤；底栏的
      //       "N 个"始终告诉用户勾了几个，不会被藏起来。
      if (!_multiSelection) {
        final names = <String>{
          for (final folder in _foldersForGroupId(groupId)) folder.name,
        };
        _selectedTargets.removeWhere((name) => !names.contains(name));
      }
      _error = null;
    });
  }

  /// 只表达"目标是否可提交"，**不含** `_busy`：忙碌时按钮仍按下的样子显示转圈
  /// （禁用态的底色会让 `onPrimary` 的进度环看不清），重复点击由 [_submit] 的
  /// 首个判断拦住。
  ///
  /// 条数**未知**（还在读 / 读取失败）时同样不可提交：按钮上的「复制 N 本」是
  /// 用户按下前的确认信息，给不出这个数就不该让人按。只选模式不写库、不需要条数。
  bool get _canSubmit {
    if (_selectedTargets.isEmpty) return false;
    if (_selectionMode) return true;
    return (_sourceCount ?? 0) > 0;
  }

  /// 提交：只选模式直接回传勾选；写入模式取漫画 → **等真实结果** → 带结果关面板。
  Future<void> _submit() async {
    if (_busy || !_canSubmit) return;
    if (_selectionMode) {
      Navigator.of(context).pop(
        LocalFolderCopyOutcome.multi(
          selectedOnly: true,
          targets: _orderedSelected,
        ),
      );
      return;
    }
    if (_multiSelection) {
      await _submitMultiWrite();
      return;
    }
    await _submitSingleWrite();
  }

  /// 单目标写入（移动 / 默认复制）：与改版前逐字一致。
  Future<void> _submitSingleWrite() async {
    final target = _selectedTargets.first;
    setState(() {
      _busy = true;
      _error = null;
      _progress = null;
    });
    try {
      await _manager.ensureReady();
      final comics = _resolveComics();
      if (comics.isEmpty) {
        if (!mounted) return;
        // 文案由 [_issue] 从 `_sourceCount == 0` 派生，这里只同步状态。
        setState(() {
          _busy = false;
          _sourceCount = 0;
        });
        return;
      }
      // 新建夹：提交时先落库（创建失败留在面板显示原因，重试可再建）。
      final creationFailures = await _ensurePendingFolders(<String>[target]);
      if (creationFailures.isNotEmpty) {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _error = creationFailures[target];
        });
        return;
      }
      final result = await _manager.addComicsToFolders(
        <String>[target],
        comics,
        onProgress: (completed, total) {
          if (!mounted || !_busy) return;
          setState(() => _progress = (completed, total));
        },
      );
      if (!mounted) return;
      // `addComicsToFolders` 是**持久完成 Future**（`_runStructural` 里已 await
      // 队列与属主同步）：走到这里写入真的落库了，才允许关面板。
      Navigator.of(context).pop(
        LocalFolderCopyOutcome.single(
          target: target,
          result: result,
          comics: comics,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '${widget.verb}失败，请重试：$e';
      });
    }
  }

  /// 多目标写入：**逐夹串行**一次 `addComicsToFolders`，避免并发写库。
  ///
  /// 失败隔离：某个夹整体抛异常时只记下原因、继续下一个夹 —— 用户勾了 3 个夹，
  /// 第 2 个存储异常不能把第 1、3 个的结果一起丢掉。逐夹失败的**逐关系**结果
  /// 由数据层随 `LocalFavoriteBatchResult` 返回，不抛异常，因此照常参与汇总。
  ///
  /// 进度按关系数累加：每夹的回调分母 = 该夹的关系数（可能小于漫画数：同夹内
  /// 同身份条目会被去重），所以第一次回调时把分母记下来，后续各夹按同一分母累加。
  Future<void> _submitMultiWrite() async {
    final targets = _orderedSelected;
    if (targets.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
      _progress = null;
    });
    try {
      await _manager.ensureReady();
      final comics = _resolveComics();
      if (comics.isEmpty) {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _sourceCount = 0;
        });
        return;
      }
      final results = <String, LocalFavoriteBatchResult>{};
      final failures = <String, String>{};
      // 新建夹先落库；创建失败的夹计入 targetFailures、不再调 addComicsToFolders
      // （夹不存在只会再抛一次），其余夹照常写入（失败隔离）。
      final creationFailures = await _ensurePendingFolders(targets);
      var perTargetTotal = comics.length;
      var completedBase = 0;
      for (final target in targets) {
        final creationError = creationFailures[target];
        if (creationError != null) {
          failures[target] = creationError;
          completedBase += perTargetTotal;
          if (mounted) {
            setState(() {
              _progress = (completedBase, perTargetTotal * targets.length);
            });
          }
          continue;
        }
        try {
          final result = await _manager.addComicsToFolders(
            <String>[target],
            comics,
            onProgress: (completed, total) {
              if (!mounted || !_busy) return;
              perTargetTotal = total;
              setState(() {
                _progress =
                    (completedBase + completed, perTargetTotal * targets.length);
              });
            },
          );
          results[target] = result;
        } catch (e) {
          failures[target] = e.toString();
        }
        completedBase += perTargetTotal;
        if (!mounted) return;
        setState(() {
          _progress = (completedBase, perTargetTotal * targets.length);
        });
      }
      if (!mounted) return;
      Navigator.of(context).pop(
        LocalFolderCopyOutcome.multi(
          selectedOnly: false,
          targets: targets,
          results: results,
          targetFailures: failures,
          comics: comics,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '${widget.verb}失败，请重试：$e';
      });
    }
  }

  /// 面板底栏上方的说明文案（失败原因优先，其次是"没有可写的漫画"）。
  ///
  /// 空说明**由状态派生**而不是写进 [_error]：`_error` 会在切组 / 选夹时被
  /// 清空（那些动作本来就该消掉"上一次失败"），而"没有可写的漫画"是客观事实，
  /// 不该因为点了一下列表就消失。
  ///
  /// 返回值第二项是"是否是错误"——错误用 `error` 色，事实说明用次要字色，
  /// 免得把"这个夹是空的"渲染成报警。
  (String, bool)? get _issue {
    if (_selectionMode) return null;
    final error = _error;
    if (error != null) return (error, true);
    if (_sourceCount == 0) {
      return (widget.comics == null
          ? '这个收藏夹里没有可复制的漫画'
          : '没有选中的漫画', false);
    }
    return null;
  }

  String get _title {
    final custom = widget.title;
    if (custom != null) return custom;
    return widget.verb == '移动' ? '移动到收藏夹' : '复制到收藏夹';
  }

  String get _headerHint {
    final custom = widget.hint;
    if (custom != null) return custom;
    if (_selectionMode) {
      return _multiSelection ? '可多选目标收藏夹' : '选择一个目标收藏夹';
    }
    final count = _sourceCount;
    final verb = widget.verb;
    final source = widget.sourceFolder ?? '';
    if (_multiSelection) {
      if (widget.comics case final List<FavoriteItem> selected) {
        return '把选中的 ${selected.length} 本$verb到选中的收藏夹';
      }
      return count == null
          ? '把「$source」里的全部漫画$verb到选中的收藏夹'
          : '把「$source」里的全部漫画$verb到选中的收藏夹（$count 本）';
    }
    return switch ((widget.comics, count)) {
      // 多选模式：标题写"选中的 N 本"，而不是夹名 —— 用户点的是那几本，不是整个夹。
      (final List<FavoriteItem> selected, _) =>
        '把选中的 ${selected.length} 本$verb到目标收藏夹',
      (_, final int n) => '把「$source」里的全部漫画$verb到目标收藏夹（$n 本）',
      _ => '把「$source」里的全部漫画$verb到目标收藏夹',
    };
  }

  /// 底栏主按钮文案。
  String get _submitLabel {
    final selectedCount = _selectedTargets.length;
    if (_selectionMode) {
      final builder = widget.confirmLabelBuilder;
      if (builder != null) return builder(selectedCount);
      return selectedCount == 0 ? '选择目标收藏夹' : '确认选择 $selectedCount 个';
    }
    if (_multiSelection) {
      // 多选写入：N=0 时文案照常给 0，按钮本身禁用（用户能看到"还差几个"）。
      return '${widget.verb}到 $selectedCount 个收藏夹';
    }
    final target = selectedCount == 0 ? null : _selectedTargets.first;
    final count = _sourceCount;
    final verb = widget.verb;
    return target == null
        ? '选择目标收藏夹'
        : count == null
            ? '$verb到「$target」'
            : '$verb $count 本到「$target」';
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final groups = _groupTabItems;
    final issue = _issue;

    return DraggableScrollableSheet(
      // 与收藏面板同档：常驻头 + 列表 + 底栏，0.62 给列表留够可点高度。
      initialChildSize: 0.62,
      minChildSize: 0.3,
      maxChildSize: 0.9,
      expand: false,
      // `backgroundColor` / `shape` 一律不写：让 sheet 自带的主题 `Material`
      // 决定底色与圆角（写 `Colors.transparent` + 自绘圆角是网络收藏面板为绕开
      // `DraggableScrollableSheet` 直角把手块才做的，本面板没必要，而且会引入
      // 颜色字面量）。
      builder: (BuildContext context, ScrollController scrollController) =>
          Column(
        children: [
          // ── 手把（与收藏面板同口径：36 × 4、全圆角、outlineVariant）──────
          const SizedBox(height: 8),
          Container(
            width: 36,
            height: 4,
            decoration: BoxDecoration(
              color: scheme.outlineVariant,
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          const SizedBox(height: 4),
          if (widget.plaza != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: PlazaSegmentedTabs<bool>(
                segments: const [
                  PlazaSegment(value: false, label: '收藏到本地', key: ValueKey('destination-local')),
                  PlazaSegment(value: true, label: '分享到广场', key: ValueKey('destination-plaza')),
                ],
                semanticGroupLabel: '选择去向',
                selected: _sharing,
                enabled: !_busy,
                onChanged: (sharing) {
                  if (_busy) return;
                  FocusScope.of(context).unfocus();
                  setState(() => _sharing = sharing);
                },
              ),
            )
          else
            Padding(
              // 标题行：标题占剩余宽度（放不下就省略），可选 trailing 靠右、不参与
              // 压缩（124 §124.10 F3）。无 trailing 时与原「左对齐标题」完全一致。
              padding: EdgeInsets.fromLTRB(
                  20, 8, widget.titleTrailing == null ? 20 : 8, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (widget.titleTrailing != null) widget.titleTrailing!,
                ],
              ),
            ),
          if (_sharing)
            Expanded(
              child: PlazaDraftPicker(
                destination: widget.plaza!,
                controller: scrollController,
                pickerController: _draftPickerController,
              ),
            )
          else if (widget.plaza != null && widget.comics?.isEmpty == true)
            Expanded(
              child: ListView(
                controller: scrollController,
                padding: const EdgeInsets.all(20),
                children: const [
                  Text('无法收藏到本地：该来源暂不支持收藏到本地。可切换至「分享到广场」保存本地清单草稿。'),
                ],
              ),
            )
          else ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _headerHint,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            ),
            // ── 分组栏：直接复用定稿组件，不另画一套 ─────────────────────────
            //
            // 用 `browse`（下划线指示条、点击即切组）：这里页签表达的是"看哪个组"，
            // 选目标发生在下面的列表里，不用 `pick` 态（那会带永续呼吸动画）。
            if (groups.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: GroupTabBar(
                  groups: groups,
                  selectedId: _effectiveGroupId,
                  mode: GroupTabBarMode.browse,
                  onSelected: _selectGroup,
                ),
              ),
            Expanded(child: _buildList(scrollController, theme, scheme)),
            if (issue != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    issue.$1,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: issue.$2 ? scheme.error : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Divider(height: 1, color: scheme.outlineVariant),
            ),
            if (widget.footer != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: widget.footer!,
              ),
            SafeArea(
              top: false,
              // 底栏口径与收藏面板一致：左右 16、上 12、下 20，按钮自己 56 高。
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                child: _buildSubmitButton(scheme),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildList(
    ScrollController scrollController,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    final groupUnavailable = !_selectionMode && _groupService.groups.isEmpty;
    final folders = _visibleFolders;
    final noCandidate = _selectionMode &&
        widget.targetGroups.isEmpty &&
        widget.targetFolders.isEmpty;
    if (!widget.allowCreateFolder) {
      // 既有调用（复制 / 移动 / 更新信息）：保持原样（Center 空态），零视觉回归。
      if (groupUnavailable) {
        // 组快照还没就绪（或上下文受限）：不能伪装成"这个组一个夹都没有"。
        return Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              '收藏分组暂不可用，请稍后重试',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        );
      }
      if (folders.isEmpty) {
        return Center(
          child: Text(
            noCandidate ? '还没有收藏夹' : '这个分组还没有收藏夹',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        );
      }
      return ListView(
        controller: scrollController,
        // 与收藏面板本地页签同一套列表内边距，行左边缘对齐。
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
        children: [
          for (final folder in folders)
            _buildFolderRow(folder: folder, theme: theme, scheme: scheme),
        ],
      );
    }
    // 允许新建收藏夹：空态 / 待新建行 / 新建区都放进同一个可滚动列表 —— 键盘
    // 弹出、夹多或字号大时整块可滚，不会把固定列挤出 RenderFlex overflow（旧
    // 批量选夹对话框也是把新建区放进 SingleChildScrollView 的同一考虑）。
    return ListView(
      controller: scrollController,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      children: [
        if (groupUnavailable)
          _buildListHint('收藏分组暂不可用，请稍后重试', theme, scheme)
        else if (folders.isEmpty)
          _buildListHint(
              noCandidate ? '还没有收藏夹' : '这个分组还没有收藏夹', theme, scheme)
        else
          for (final folder in folders)
            _buildFolderRow(folder: folder, theme: theme, scheme: scheme),
        _buildCreateFolderSection(theme, scheme),
      ],
    );
  }

  /// 列表里的空态/提示文案（仅 [widget.allowCreateFolder] 的列表用；既有调用保持
  /// 原来的 Center 空态）。
  Widget _buildListHint(String text, ThemeData theme, ColorScheme scheme) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );

  /// 「新收藏夹名称 + 新建并选中」区（仅 [widget.allowCreateFolder] 时出现）。
  ///
  /// 与在线详情页「本地」页签同一套文案与口径；名字先暂存并自动勾选，提交时
  /// 才真正建夹（[_ensurePendingFolders]）—— 取消面板不会留下空夹。
  Widget _buildCreateFolderSection(ThemeData theme, ColorScheme scheme) {
    final busy = _busy;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Divider(height: 1, color: scheme.outlineVariant),
          const SizedBox(height: 10),
          Text(
            '新收藏夹名称',
            style: theme.textTheme.labelMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _folderNameController,
            enabled: !busy,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _createFolderDraft(),
            decoration: InputDecoration(
              hintText: '例如：2024 冬 新刊',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  '将建在「$_effectiveGroupName」分组',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              TextButton.icon(
                onPressed: busy ? null : _createFolderDraft,
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('新建并选中'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 一行收藏夹。
  ///
  /// - 单选取向（复制 / 移动，`multiSelect` 关）：选中行尾出勾，来源夹禁用并标「来源」；
  /// - 多选取向（复制多目标 / 更新信息）：行尾固定一颗 `Checkbox`，未勾时也看得见
  ///   "这里能勾"，与复制面板"行尾扫出的勾"不冲突（那是单选的选中反馈）。
  Widget _buildFolderRow({
    required _FolderEntry folder,
    required ThemeData theme,
    required ColorScheme scheme,
  }) {
    final String name = folder.name;
    final bool selected = _selectedTargets.contains(name);
    final bool disabled = folder.isSource || _busy;
    return InkWell(
      key: ValueKey<String>('copy-target-$name'),
      onTap: disabled ? null : () => _toggleFolder(name),
      child: SizedBox(
        // 行高与收藏面板夹行一致（48，便于点击）。
        height: 48,
        width: double.infinity,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            children: [
              Icon(
                selected ? Icons.folder : Icons.folder_outlined,
                size: 24,
                // 来源夹降级成 outline，读起来就是"这一条不可选"。
                color: folder.isSource ? scheme.outline : scheme.secondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: folder.isSource ? scheme.onSurfaceVariant : null,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${folder.count}',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
              if (folder.pending) ...[
                const SizedBox(width: 8),
                Text(
                  '待新建',
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
              if (folder.isSource) ...[
                const SizedBox(width: 8),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '来源',
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ] else if (_multiSelection)
                Checkbox(
                  value: selected,
                  onChanged: disabled ? null : (_) => _toggleFolder(name),
                  // 行本身可点，勾选框不额外撑大触控区，保持 48 dp 行高。
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.compact,
                )
              else if (selected)
                const AnimatedCheckIcon(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSubmitButton(ColorScheme scheme) {
    return SizedBox(
      width: double.infinity,
      child: FilledButton(
        // 忙碌时**不**禁用（`_canSubmit` 不含 `_busy`）：按钮保持 primary 底色，
        // 进度环的 `onPrimary` 才看得清；重复点击由 `_submit` 的首个判断拦住。
        onPressed: _canSubmit ? _submit : null,
        style: FilledButton.styleFrom(
          minimumSize: const Size.fromHeight(56),
        ),
        child: _busy
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      // 按钮底色是 primary，进度环要用 onPrimary 才看得见。
                      color: scheme.onPrimary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(_progress == null
                      ? '正在${widget.verb}…'
                      : '正在${widget.verb} ${_progress!.$1}/${_progress!.$2}…'),
                ],
              )
            : Text(_submitLabel),
      ),
    );
  }
}
