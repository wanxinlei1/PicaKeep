/// 分享清单编辑/草稿页 · 纯数据模型与可见性折算。
///
/// 只做本地计算，不认识 Widget、不联网、不读写磁盘。页面、条目卡、统计条与
/// 发布确认 sheet 共用这里的口径，保证「内容分级 + 条目安全态 → 发布类型与
/// 两档可见条数」在编辑区、统计条、发布确认里始终一致。
library;

import 'package:flutter/foundation.dart';

import '../mock_data.dart';
import '../models.dart';

/// 每本作品最多可加的自定义标签数。
const int editorMaxLabelsPerItem = 3;

/// 单个自定义标签的最大字数（按 Unicode 码点计，中文一字算一）。
const int editorMaxLabelLength = 24;

/// 清单标题上限（与输入框的 `maxLength` 共用）。
const int editorMaxTitleLength = 40;

/// 清单简介上限。
const int editorMaxDescriptionLength = 120;

/// 备注上限。
const int editorMaxNotesLength = 500;

/// 每日发布额度：发布与更新共用；本地草稿不占额度。
const int editorDailyPublishQuota = 10;

/// 发布提交的模拟耗时（纯本地延迟，不联网）。
const Duration editorPublishDelay = Duration(milliseconds: 700);

/// 卡片展开 / 收起时长（与主稿清单卡片的 240ms 一致）。
const Duration editorExpandDuration = Duration(milliseconds: 240);

/// 按 Unicode 码点计的字数。中文一字算一，不会把代理对算成两个字。
int editorTextLength(String value) => value.runes.length;

/// 截到最多 [max] 个字（按码点）；用于展示层兜底，不改变原文数据。
String editorTakeChars(String value, int max) {
  final List<int> runes = value.runes.toList(growable: false);
  if (runes.length <= max) return value;
  return String.fromCharCodes(runes.take(max));
}

/// 清洗自定义标签：去首尾空白、去空、去重、单条截到 24 字、最多 3 个。
///
/// 载入已有清单时用它兜底，保证任何来源的数据进编辑器后都不破坏「3 个 ×
/// 24 字」的边界；用户输入走 [editorLabelError] 的显式校验，不静默截断。
List<String> editorSanitizeLabels(Iterable<String> labels) {
  final List<String> result = <String>[];
  for (final String raw in labels) {
    String label = raw.trim();
    if (label.isEmpty) continue;
    if (editorTextLength(label) > editorMaxLabelLength) {
      label = editorTakeChars(label, editorMaxLabelLength);
    }
    if (result.contains(label)) continue;
    result.add(label);
    if (result.length >= editorMaxLabelsPerItem) break;
  }
  return result;
}

/// 校验一条待添加的自定义标签。返回 null 表示可以添加。
///
/// 与 [editorSanitizeLabels] 不同：这里**不**静默截断超长标签，而是明确告诉
/// 用户「每个标签最多 24 个字」，避免悄悄改掉她写的词。
String? editorLabelError({
  required String raw,
  required List<String> existing,
}) {
  final String label = raw.trim();
  if (label.isEmpty) return '标签不能为空';
  if (editorTextLength(label) > editorMaxLabelLength) return '每个标签最多 24 个字';
  if (existing.contains(label)) return '这个标签已经加过了';
  if (existing.length >= editorMaxLabelsPerItem) return '每本最多 3 个自定义标签';
  return null;
}

/// 编辑中的一条作品。
///
/// [ShareItem] 本身不可变，标签又需要在编辑区增删；这里用稳定 [uid] 作为
/// 重排 key / 展开状态 key / 测试 key 的身份，不拿标题当身份（同题作品可能
/// 存在，重排时标题也会跟着移动）。[labels] 是这条作品的可编辑自定义标签，
/// 不再直接读 [ShareItem.labels]。
@immutable
class EditorItem {
  EditorItem({
    required this.uid,
    required this.item,
    List<String>? labels,
  }) : labels = List<String>.unmodifiable(
          editorSanitizeLabels(labels ?? item.labels),
        );

  /// 编辑器内的稳定身份（纯本地，不参与发布数据）。
  final String uid;

  /// 作品本身（标题 / 作者 / 来源 / 类别 / 安全态 / 封面纹样）。
  final ShareItem item;

  /// 当前的自定义标签（≤3 个，每个 ≤24 字）。
  final List<String> labels;

  String get title => item.title;
  bool get safe => item.safe;

  EditorItem copyWith({List<String>? labels}) => EditorItem(
        uid: uid,
        item: item,
        labels: labels ?? this.labels,
      );

  /// 详情预览用的作品：其余字段沿用原条目，只把自定义标签换成当前编辑值。
  ShareItem toShareItem() => ShareItem(
        title: item.title,
        author: item.author,
        source: item.source,
        tag: item.tag,
        safe: item.safe,
        motif: item.motif,
        sourceName: item.sourceName,
        sourceId: item.sourceId,
        sizeLabel: item.sizeLabel,
        sourceTags: item.sourceTags,
        labels: labels,
        note: item.note,
      );
}

/// 新建草稿的预置样目：从全年龄样例清单里取前 3 条安全条目。
///
/// 只用于新建入口的起步演示；真实产品里会换成「从收藏里挑选」。全部取自
/// `mock_data.dart` 的虚构样例，不额外造作品，也不改动共享 mock。
List<ShareItem> editorCreatePresetItems() {
  final ShareList? seed = SharePlazaMock.byId('rainy-rereads');
  final List<ShareItem> picked = <ShareItem>[
    for (final ShareItem item in seed?.items ?? const <ShareItem>[])
      if (item.safe) item,
  ].take(3).toList(growable: false);
  if (picked.isNotEmpty) return picked;
  return SharePlazaMock.lists
      .expand((ShareList list) => list.items)
      .take(3)
      .toList(growable: false);
}

/// 「添加作品」本地样例候选：把 mock 里出现过的作品去重后按「先全年龄、后
/// 仅 R18」排列（组内保持 mock 原始顺序）。不联网，也不改动收藏数据。
List<ShareItem> editorSampleCandidates() {
  final List<ShareItem> safe = <ShareItem>[];
  final List<ShareItem> mature = <ShareItem>[];
  final Set<String> seen = <String>{};
  for (final ShareList list in SharePlazaMock.lists) {
    for (final ShareItem item in list.items) {
      if (!seen.add(item.title)) continue;
      if (item.safe) {
        safe.add(item);
      } else {
        mature.add(item);
      }
    }
  }
  return List<ShareItem>.unmodifiable(<ShareItem>[...safe, ...mature]);
}

/// 编辑区 / 统计条 / 发布确认共用的可见性折算。
///
/// 规则（与 `models.dart` 的档位语义一致）：
/// * 选了「R18」→ 整份清单只进 R18 档（[ShareListType.matureOnly]），全年龄
///   档看不到，包括其中的全年龄条目；
/// * 选了「全年龄」→ 只展示安全条目：全安全 → 全年龄清单；安全与 R18 混合
///   → 部分可见；过滤后 0 条 → 整份只能落 R18 档（[ShareListType.matureOnly]）。
@immutable
class EditorVisibility {
  const EditorVisibility({
    required this.rating,
    required this.totalCount,
    required this.safeCount,
  });

  /// 编辑器里选中的内容分级。
  final ShareShelf rating;

  /// 条目总数。
  final int totalCount;

  /// 安全（全年龄可展示）条目数。
  final int safeCount;

  /// 仅 R18 档可见的条目数。
  int get r18OnlyCount {
    final int value = totalCount - safeCount;
    return value < 0 ? 0 : value;
  }

  bool get hasItems => totalCount > 0;

  /// 全年龄模式过滤后 0 条：发布类型会实际落到 R18 档，需要就地明确提示。
  bool get allAgesZeroWarning =>
      rating == ShareShelf.allAges && hasItems && safeCount == 0;

  /// 折算后的发布类型（中文文案见 [editorTypeTitle]）。
  ShareListType get resolvedType {
    if (rating == ShareShelf.r18) return ShareListType.matureOnly;
    if (hasItems && safeCount == 0) return ShareListType.matureOnly;
    if (safeCount >= totalCount) return ShareListType.allAges;
    return ShareListType.mixed;
  }

  /// 全年龄档实际可见的条数（仅 R18 清单为 0）。
  int get allAgesVisibleCount =>
      resolvedType == ShareListType.matureOnly ? 0 : safeCount;

  /// R18 档可见的条数（任何类型在 R18 档都能看到全部条目）。
  int get r18VisibleCount => totalCount;

  String get typeTitle => editorTypeTitle(resolvedType);

  String get typeDescription => editorTypeDescription(resolvedType);

  /// 统计条主文案，例如「全年龄可见 3 条 · 仅 R18 档 3 条」或
  /// 「仅 R18 档可见 · 6 条」。
  String get statsLine {
    if (rating == ShareShelf.r18) {
      return '仅 R18 档可见 · $totalCount 条';
    }
    if (!hasItems) {
      return '全年龄可见 0 条 · 还没有条目';
    }
    if (safeCount == 0) {
      return '全年龄可见 0 条 · 仅 R18 档可见 $totalCount 条';
    }
    return '全年龄可见 $safeCount 条 · 仅 R18 档 $r18OnlyCount 条';
  }

  /// 统计条辅助说明（把「为什么是这个数」说清楚，不说教）。
  String get statsNote {
    if (rating == ShareShelf.r18) {
      return '整份清单只进 R18 档，全年龄档不会出现。';
    }
    if (!hasItems) {
      return '添加作品后，这里会实时显示两档的可见条数。';
    }
    if (safeCount == 0) {
      return '全年龄档过滤后 0 条，整份清单只会落在 R18 档。';
    }
    if (r18OnlyCount == 0) {
      return '全部条目两档都可见。';
    }
    return '全年龄档只展示全年龄条目，其余自动过滤。';
  }

  /// 发布成功后横幅里的一句可见范围说明。
  String get publishedLine {
    switch (resolvedType) {
      case ShareListType.allAges:
        return '全年龄档与 R18 档都可见 · $totalCount 条';
      case ShareListType.mixed:
        return '全年龄档可见 $safeCount 条 · 仅 R18 档 $r18OnlyCount 条';
      case ShareListType.matureOnly:
        return '仅 R18 档可见 · $totalCount 条';
      case ShareListType.hidden:
        return '不显示 · 不会在广场公开展示';
    }
  }
}

/// 发布类型的界面名称（不用工程编号；「R18-only」统一说成「仅 R18 档可见」）。
String editorTypeTitle(ShareListType type) {
  switch (type) {
    case ShareListType.allAges:
      return '全年龄';
    case ShareListType.mixed:
      return '部分可见';
    case ShareListType.matureOnly:
      return '仅 R18 档可见';
    case ShareListType.hidden:
      return '不显示';
  }
}

/// 发布类型预告里的一句话说明。
String editorTypeDescription(ShareListType type) {
  switch (type) {
    case ShareListType.allAges:
      return '全年龄档与 R18 档都能看到全部条目，所有访客都可以阅读。';
    case ShareListType.mixed:
      return '全年龄档只展示全年龄条目（自动筛选）；其余条目只在 R18 档可见，'
          '全年龄档不显示被隐藏条目的封面与数量。';
    case ShareListType.matureOnly:
      return '整份清单只出现在 R18 档，全年龄档不会展示。';
    case ShareListType.hidden:
      return '这份清单被设为不显示，不会在广场公开展示。';
  }
}

/// 发布确认里的公开范围提醒（逐条短句）。
List<String> editorScopeReminders(ShareListType type) {
  switch (type) {
    case ShareListType.allAges:
      return const <String>[
        '全年龄档：所有访客可见',
        'R18 档：仅开启 R18 开关后可见',
      ];
    case ShareListType.mixed:
      return const <String>[
        '全年龄档：仅展示全年龄条目（自动筛选）',
        'R18 档：仅开启 R18 开关后可见',
        '仅 R18 条目不会出现在全年龄档，也不展示隐藏条数',
      ];
    case ShareListType.matureOnly:
      return const <String>[
        '全年龄档：不会展示这份清单',
        'R18 档：仅开启 R18 开关后可见',
      ];
    case ShareListType.hidden:
      return const <String>['不显示：不会在广场公开展示'];
  }
}

/// 把时间格式化成「HH:mm」（保存状态里显示上次保存时间）。
String editorFormatClock(DateTime time) {
  final String hour = time.hour.toString().padLeft(2, '0');
  final String minute = time.minute.toString().padLeft(2, '0');
  return '$hour:$minute';
}
