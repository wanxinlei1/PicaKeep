/// 分享清单广场 · 发现筛选（来源 / 热门 / Comiket / 作者 / 分类）与固定标签词表。
///
/// 本轮口径（用户确认）：
/// * 筛选对象是**清单**：来源 = 清单内至少一条当前档位可见条目来自该来源；
///   Comiket / 分类 = 清单的固定词表标签命中；热门不改变「清单」这个单位。
/// * 清单标签初始来自 [kPlazaTagVocabulary]；编辑器的标签面板还可以搜索
///   标签库建议，把词表外的标签补进对应分组（完成时登记到词表，参与筛选）。
///   最多 [kPlazaListTagLimit] 个、主题最多 [kPlazaThemeTagLimit] 个；真实后端
///   仍须校验词表与上限。
/// * 条目自定义标签（ShareItem.labels）与来源原始标签暂不参与发现筛选；它们是
///   条目详情里的展示信息，避免把未规范化的来源标签直接当筛选值。
/// * 「热门」在预览里有三种演示范围：最新（按更新文案）/ 月（演示月榜顺序）/
///   随机推荐（按种子洗牌）；真实热度仍由服务端按收藏 / 浏览 / 时间衰减计算。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'mock_data.dart';
import 'moderation_store.dart';
import 'models.dart';

/// 一份清单最多可选的固定词表标签数（用户确认：12）。
const int kPlazaListTagLimit = 12;

/// 12 个清单标签里，主题标签最多占 5 个（也计入 12 个总名额）。
const int kPlazaThemeTagLimit = 5;

enum PlazaTagGroup { xp, theme, mood, format, scene, event, custom, author }

extension PlazaTagGroupLabel on PlazaTagGroup {
  String get label => switch (this) {
        PlazaTagGroup.xp => 'XP 向',
        PlazaTagGroup.theme => '题材',
        PlazaTagGroup.mood => '氛围与节奏',
        PlazaTagGroup.format => '形式',
        PlazaTagGroup.scene => '场景 / 其他',
        PlazaTagGroup.event => 'Comiket 场次',
        PlazaTagGroup.custom => '我觉得吧 · 自定义',
        PlazaTagGroup.author => '作者',
      };

  /// 主题标签：XP 向 / 自定义 / 作者 / 题材 / 形式 / Comiket 场次；用于筛选与匹配。
  bool get isThemeGroup =>
      this == PlazaTagGroup.xp ||
      this == PlazaTagGroup.custom ||
      this == PlazaTagGroup.author ||
      this == PlazaTagGroup.theme ||
      this == PlazaTagGroup.format ||
      this == PlazaTagGroup.event;

  /// 描述标签：氛围与节奏 / 场景；只作展示，不参与筛选。
  bool get isDescriptiveGroup => !isThemeGroup;

  /// 分类面板只列主题标签里可作分类的值（Comiket 场次由独立 Comiket 分区承担）。
  bool get inCategorySheet =>
      this == PlazaTagGroup.xp ||
      this == PlazaTagGroup.theme ||
      this == PlazaTagGroup.format;
}

/// 编辑器里的问题式引导：帮助发布者判断“该往哪一组里选”。
String plazaTagGroupPrompt(PlazaTagGroup group) => switch (group) {
      PlazaTagGroup.xp => 'XP 方向 · 戳中哪种偏好？ 如 纯爱 / 后宫 / 年上',
      PlazaTagGroup.theme => '主题是什么 · 主要写什么？ 如 悬疑 / 奇幻 / 职场',
      PlazaTagGroup.format => '形式 · 短篇集 / 画集 / 同人？',
      PlazaTagGroup.event => 'Comiket 场次 · 含 Comiket 本时选 C110 / C109 / C108',
      PlazaTagGroup.custom => '没找到合适的？搜标签库，自己加一个',
      PlazaTagGroup.author => '心仪作者要推？',
      PlazaTagGroup.mood => '特点 / 气质 · 读起来什么感觉？ 如 深夜 / 治愈 / 慢阅读',
      PlazaTagGroup.scene => '场景 / 其他 · 发生在哪、还有什么？',
    };

@immutable
class PlazaTag {
  const PlazaTag(this.name, this.group);

  final String name;
  final PlazaTagGroup group;
}

/// 广场固定词表（2026-12-31 初版）。顺序即分类面板的展示顺序。
///
/// 包含现有广场清单标签 + 本轮补充的规范分类；编辑器的搜索添加会把选中的
/// 标签库建议登记到本表末尾（预览进程内），清洗 / 分类 / 展示共用同一份词表。
/// Comiket 是动态场次，后续按场次增删。
final List<PlazaTag> kPlazaTagVocabulary = <PlazaTag>[
  // XP 向
  const PlazaTag('暧昧', PlazaTagGroup.xp),
  const PlazaTag('纯爱', PlazaTagGroup.xp),
  const PlazaTag('后宫', PlazaTagGroup.xp),
  const PlazaTag('人外', PlazaTagGroup.xp),
  const PlazaTag('年上', PlazaTagGroup.xp),
  const PlazaTag('年下', PlazaTagGroup.xp),
  const PlazaTag('日常甜宠', PlazaTagGroup.xp),
  // 题材
  const PlazaTag('城市', PlazaTagGroup.theme),
  const PlazaTag('都市', PlazaTagGroup.theme),
  const PlazaTag('日常', PlazaTagGroup.theme),
  const PlazaTag('旅途', PlazaTagGroup.theme),
  const PlazaTag('悬疑', PlazaTagGroup.theme),
  const PlazaTag('奇幻', PlazaTagGroup.theme),
  const PlazaTag('科幻', PlazaTagGroup.theme),
  const PlazaTag('校园', PlazaTagGroup.theme),
  const PlazaTag('职场', PlazaTagGroup.theme),
  const PlazaTag('运动', PlazaTagGroup.theme),
  // 氛围与节奏
  const PlazaTag('告别', PlazaTagGroup.mood),
  const PlazaTag('慢慢逛', PlazaTagGroup.mood),
  const PlazaTag('慢慢释怀', PlazaTagGroup.mood),
  const PlazaTag('慢阅读', PlazaTagGroup.mood),
  const PlazaTag('情绪浓度高', PlazaTagGroup.mood),
  const PlazaTag('深夜', PlazaTagGroup.mood),
  const PlazaTag('失眠', PlazaTagGroup.mood),
  const PlazaTag('午夜', PlazaTagGroup.mood),
  const PlazaTag('下班后', PlazaTagGroup.mood),
  const PlazaTag('夜色', PlazaTagGroup.mood),
  const PlazaTag('雨天', PlazaTagGroup.mood),
  const PlazaTag('治愈', PlazaTagGroup.mood),
  const PlazaTag('周末', PlazaTagGroup.mood),
  const PlazaTag('安静', PlazaTagGroup.mood),
  const PlazaTag('轻松', PlazaTagGroup.mood),
  // 形式
  const PlazaTag('短篇', PlazaTagGroup.format),
  const PlazaTag('短篇集', PlazaTagGroup.format),
  const PlazaTag('慎入', PlazaTagGroup.format),
  const PlazaTag('限定', PlazaTagGroup.format),
  const PlazaTag('画集', PlazaTagGroup.format),
  const PlazaTag('连载', PlazaTagGroup.format),
  const PlazaTag('同人', PlazaTagGroup.format),
  const PlazaTag('cosplay', PlazaTagGroup.format),
  const PlazaTag('动图', PlazaTagGroup.format),
  const PlazaTag('视频', PlazaTagGroup.format),
  const PlazaTag('插画', PlazaTagGroup.format),
  const PlazaTag('全彩', PlazaTagGroup.format),
  const PlazaTag('黑白', PlazaTagGroup.format),
  // 场景 / 其他
  const PlazaTag('观察', PlazaTagGroup.scene),
  const PlazaTag('旧书摊', PlazaTagGroup.scene),
  const PlazaTag('慢车', PlazaTagGroup.scene),
  const PlazaTag('书展', PlazaTagGroup.scene),
  // Comiket 场次（动态维护）
  const PlazaTag('C110', PlazaTagGroup.event),
  const PlazaTag('C109', PlazaTagGroup.event),
  const PlazaTag('C108', PlazaTagGroup.event),
];

final Set<String> kPlazaTagNames = <String>{
  for (final PlazaTag tag in kPlazaTagVocabulary) tag.name,
};

/// 把搜索添加的自定义标签登记到词表：后续 [isPlazaThemeTag]、清洗、分类面板
/// 与列表标签展示都会按同一份词表处理（预览进程内生效）。
void registerPlazaTag(PlazaTag tag) {
  if (kPlazaTagNames.contains(tag.name)) return;
  kPlazaTagVocabulary.add(tag);
  kPlazaTagNames.add(tag.name);
}

/// 是否为固定词表里的主题标签（未知值按非主题处理）。
bool isPlazaThemeTag(String name) {
  for (final PlazaTag tag in kPlazaTagVocabulary) {
    if (tag.name == name) return tag.group.isThemeGroup;
  }
  return false;
}

int plazaThemeTagCount(Iterable<String> tags) =>
    tags.where(isPlazaThemeTag).length;

/// 规范化清单标签：去未知值/重复，主题最多 5 个，总数最多 12 个，保持原顺序。
///
/// 编辑器选词面板与外部传入都走这一套校验；真实后端仍须再校验一次。
List<String> sanitizePlazaListTags(Iterable<String> tags) {
  final List<String> result = <String>[];
  int themeCount = 0;
  for (final String raw in tags) {
    if (!kPlazaTagNames.contains(raw) || result.contains(raw)) continue;
    if (isPlazaThemeTag(raw)) {
      if (themeCount >= kPlazaThemeTagLimit) continue;
      themeCount++;
    }
    if (result.length >= kPlazaListTagLimit) break;
    result.add(raw);
  }
  return result;
}

/// 某个分组的固定词表标签（保持词表顺序）。
List<String> plazaTagNamesInGroup(PlazaTagGroup group) => <String>[
      for (final PlazaTag tag in kPlazaTagVocabulary)
        if (tag.group == group) tag.name,
    ];

List<PlazaTag> plazaCategoryGroups() => <PlazaTag>[
      for (final PlazaTag tag in kPlazaTagVocabulary)
        if (tag.group.inCategorySheet) tag,
    ];

// ───────────────────────────── 来源 tabs ─────────────────────────────

@immutable
class PlazaSourceOption {
  const PlazaSourceOption({
    required this.key,
    required this.label,
    this.sourceName,
  });

  final String key;
  final String label;

  /// null = 全部（不做来源过滤）。其它值对应 [ShareItem.sourceName]。
  final String? sourceName;
}

const List<PlazaSourceOption> kPlazaSourceOptions = <PlazaSourceOption>[
  PlazaSourceOption(key: 'all', label: '全部'),
  PlazaSourceOption(key: 'jm', label: '禁漫', sourceName: '禁漫'),
  PlazaSourceOption(key: 'picacg', label: 'Picacg', sourceName: 'Picacg'),
  PlazaSourceOption(key: 'eh', label: 'E-Hentai', sourceName: 'E-Hentai'),
  PlazaSourceOption(key: 'nh', label: 'Nhentai', sourceName: 'NHentai'),
  PlazaSourceOption(key: 'komiic', label: 'Komiic', sourceName: 'Komiic'),
];

PlazaSourceOption plazaSourceOption(String key) =>
    kPlazaSourceOptions.firstWhere(
      (PlazaSourceOption option) => option.key == key,
      orElse: () => kPlazaSourceOptions.first,
    );

// ───────────────────────────── 分区与筛选状态 ─────────────────────────────

enum PlazaSection { hot, cxx, author, category, public }

/// 热门右侧下拉的三种范围：最新、月、随机推荐。
enum PlazaHotRange { latest, month, random }

extension PlazaHotRangeLabel on PlazaHotRange {
  String get label => switch (this) {
        PlazaHotRange.latest => '最新',
        PlazaHotRange.month => '月',
        PlazaHotRange.random => '随机推荐',
      };
}

extension PlazaSectionLabel on PlazaSection {
  String get label => switch (this) {
        PlazaSection.hot => '热门',
        PlazaSection.cxx => 'Comiket',
        PlazaSection.author => '画师',
        PlazaSection.category => '分类',
        PlazaSection.public => '公共',
      };
}

const Object _keepCategoryTag = Object();

@immutable
class PlazaDiscoveryFilter {
  const PlazaDiscoveryFilter({
    this.sourceKey = 'all',
    this.section = PlazaSection.hot,
    this.hotRange = PlazaHotRange.latest,
    this.hotRandomSeed = 0,
    this.eventTag = 'C109',
    this.authorAction = PlazaAuthorAction.hot,
    this.authorRandomSeed = 0,
    this.authorName,
    this.categoryTag,
  });

  final String sourceKey;
  final PlazaSection section;
  final PlazaHotRange hotRange;
  final int hotRandomSeed;
  final String? eventTag;

  /// 作者分区的四种方式：热门 / 随机推荐 / 最新 / 输入（具体作者）。
  final PlazaAuthorAction authorAction;
  final int authorRandomSeed;
  final String? authorName;
  final String? categoryTag;

  /// 当前是否真的施加了筛选（用于决定空结果时显示「清除筛选」空态）。
  bool get isActive => sourceKey != 'all' || section != PlazaSection.hot;

  PlazaDiscoveryFilter copyWith({
    String? sourceKey,
    PlazaSection? section,
    PlazaHotRange? hotRange,
    int? hotRandomSeed,
    String? eventTag,
    PlazaAuthorAction? authorAction,
    int? authorRandomSeed,
    Object? authorName = _keepCategoryTag,
    Object? categoryTag = _keepCategoryTag,
  }) =>
      PlazaDiscoveryFilter(
        sourceKey: sourceKey ?? this.sourceKey,
        section: section ?? this.section,
        hotRange: hotRange ?? this.hotRange,
        hotRandomSeed: hotRandomSeed ?? this.hotRandomSeed,
        eventTag: eventTag ?? this.eventTag,
        authorAction: authorAction ?? this.authorAction,
        authorRandomSeed: authorRandomSeed ?? this.authorRandomSeed,
        authorName: identical(authorName, _keepCategoryTag)
            ? this.authorName
            : authorName as String?,
        categoryTag: identical(categoryTag, _keepCategoryTag)
            ? this.categoryTag
            : categoryTag as String?,
      );
}

/// 当前档位 + 管理状态 + 发现筛选后的清单列表。
///
/// * 来源：按当前档位可见条目的 sourceName 是否包含所选来源；
/// * Comiket / 分类：按清单固定词表标签；
/// * 热门：沿用 [SharePlazaMock.visibleOn] 的模拟热度顺序。
List<ShareList> plazaListsForDiscovery(
  ShareShelf shelf,
  PlazaDiscoveryFilter filter,
) {
  final String? sourceName = plazaSourceOption(filter.sourceKey).sourceName;
  final List<ShareList> filtered = SharePlazaMock.visibleOn(shelf)
      .where(ModerationStore.instance.isListPubliclyVisible)
      .where((ShareList list) {
    if (sourceName != null &&
        !list.visibleItems(shelf).any(
              (ShareItem item) => item.sourceName == sourceName,
            )) {
      return false;
    }
    switch (filter.section) {
      case PlazaSection.hot:
        return true;
      case PlazaSection.cxx:
        final String? tag = filter.eventTag;
        return tag != null && list.tags.contains(tag);
      case PlazaSection.author:
        switch (filter.authorAction) {
          case PlazaAuthorAction.hot:
          case PlazaAuthorAction.latest:
            return true;
          case PlazaAuthorAction.random:
          case PlazaAuthorAction.input:
            final String? author = filter.authorName;
            if (author == null) return true;
            return list.visibleItems(shelf).any(
                  (ShareItem item) => resolvePlazaAuthor(item.author) == author,
                );
        }
      case PlazaSection.category:
        final String? tag = filter.categoryTag;
        return tag != null && isPlazaThemeTag(tag) && list.tags.contains(tag);
      case PlazaSection.public:
        // 公共分区只收公共 / 半公共清单；仅自己（以及未知权限）不出现。
        return list.permission.isCollaborative;
    }
  }).toList();
  if (filter.section == PlazaSection.hot) {
    switch (filter.hotRange) {
      case PlazaHotRange.latest:
        final Map<String, int> baseIndex = <String, int>{
          for (int i = 0; i < filtered.length; i++) filtered[i].id: i,
        };
        filtered.sort((ShareList a, ShareList b) {
          final int rankA = _plazaUpdatedRank(a.updatedLabel);
          final int rankB = _plazaUpdatedRank(b.updatedLabel);
          if (rankA != rankB) return rankA.compareTo(rankB);
          return (baseIndex[a.id] ?? 0).compareTo(baseIndex[b.id] ?? 0);
        });
      case PlazaHotRange.month:
        final Map<String, int> ranks = <String, int>{
          for (int i = 0; i < _monthHotOrder.length; i++) _monthHotOrder[i]: i,
        };
        filtered.sort(
          (ShareList a, ShareList b) =>
              (ranks[a.id] ?? 999).compareTo(ranks[b.id] ?? 999),
        );
      case PlazaHotRange.random:
        filtered.shuffle(math.Random(filter.hotRandomSeed));
    }
  }
  if (filter.section == PlazaSection.author &&
      filter.authorAction == PlazaAuthorAction.random) {
    // 随机推荐：任意画师混合，整批清单随机洗牌；不选中某一位画师。
    filtered.shuffle(math.Random(filter.authorRandomSeed));
  }
  if (filter.section == PlazaSection.author &&
      (filter.authorAction == PlazaAuthorAction.hot ||
          filter.authorAction == PlazaAuthorAction.latest)) {
    // 任意作者模式：不挑具体作者，按作者热度 / 最新活跃排序清单。
    final List<PlazaAuthorChoice> choices = plazaAuthorChoices(
      shelf,
      sourceKey: filter.sourceKey,
      sort: filter.authorAction == PlazaAuthorAction.hot
          ? PlazaAuthorSort.hot
          : PlazaAuthorSort.latest,
    );
    final Map<String, int> authorRanks = <String, int>{
      for (int i = 0; i < choices.length; i++) choices[i].name: i,
    };
    final Map<String, int> baseIndex = <String, int>{
      for (int i = 0; i < filtered.length; i++) filtered[i].id: i,
    };
    int bestAuthorRank(ShareList list) {
      int best = 9999;
      for (final ShareItem item in list.visibleItems(shelf)) {
        final int rank = authorRanks[resolvePlazaAuthor(item.author)] ?? 9999;
        if (rank < best) best = rank;
      }
      return best;
    }

    filtered.sort((ShareList a, ShareList b) {
      final int byRank = bestAuthorRank(a).compareTo(bestAuthorRank(b));
      if (byRank != 0) return byRank;
      return (baseIndex[a.id] ?? 0).compareTo(baseIndex[b.id] ?? 0);
    });
  }
  // 管理员置顶 / 推荐：置顶排最前、其次推荐，其余保持当前排序结果。
  if (filtered.any(
    (ShareList list) =>
        ModerationStore.instance.isListPinned(list.id) ||
        ModerationStore.instance.isListRecommended(list.id),
  )) {
    final List<ShareList> pinned = <ShareList>[];
    final List<ShareList> recommended = <ShareList>[];
    final List<ShareList> others = <ShareList>[];
    for (final ShareList list in filtered) {
      if (ModerationStore.instance.isListPinned(list.id)) {
        pinned.add(list);
      } else if (ModerationStore.instance.isListRecommended(list.id)) {
        recommended.add(list);
      } else {
        others.add(list);
      }
    }
    return List<ShareList>.unmodifiable(
      <ShareList>[...pinned, ...recommended, ...others],
    );
  }
  return List<ShareList>.unmodifiable(filtered);
}

/// 设计稿演示用「月」热门顺序；真实热度由服务端按收藏、浏览与时间衰减算分，
/// 不在预览里假装实现。顺序覆盖全部 10 份清单（再按档位过滤）。
const List<String> _monthHotOrder = <String>[
  'book-fair-eight',
  'late-night-pages',
  'goodbye-letters',
  'rainy-rereads',
  'after-work-light',
  'midnight-screening',
  'train-stories',
  'city-corners',
  'last-car',
  'insomnia-eight',
];

/// 把 mock 的「昨天更新 / N 天前更新 / 上周更新」转成排序权重（越小越新）。
int _plazaUpdatedRank(String label) {
  if (label.contains('昨天')) return 0;
  final RegExpMatch? match = RegExp(r'(\d+)\s*天前').firstMatch(label);
  if (match != null) return int.parse(match.group(1)!);
  if (label.contains('上周')) return 7;
  return 99;
}

/// 当前档位与来源下，每个清单标签可命中的清单数（分类面板只展示 >0 的项）。
Map<String, int> plazaTagCounts(
  ShareShelf shelf, {
  String sourceKey = 'all',
}) {
  final List<ShareList> lists = plazaListsForDiscovery(
    shelf,
    PlazaDiscoveryFilter(sourceKey: sourceKey),
  );
  final Map<String, int> counts = <String, int>{};
  for (final ShareList list in lists) {
    for (final String tag in list.tags) {
      counts[tag] = (counts[tag] ?? 0) + 1;
    }
  }
  return counts;
}

// ───────────────────────────── 作者实体 / 别名 ─────────────────────────────
//
// 真实接入时，这里对应「作者实体表 + 来源别名映射」：
// * 来源给出的作者字符串先按别名表解析到规范作者（title creator / artist）；
// * 片假名、平假名、罗马音、中文译名、全半角、大小写差异都靠别名匹配；
// * 不在别名表里的未知写法只按原字符串成组，不自动做危险的模糊合并；
// * 同一作者跨来源的多个写法在后台维护别名，免得把两个人误并在一起。
//
// 下面是设计稿的 8 位示例作者（均为 mock 虚构作者），给每位附一组罗马音 /
// 片假名 / 繁体写法，用于演示作者面板的别名搜索与匹配。

const Map<String, List<String>> kPlazaAuthorAliases = <String, List<String>>{
  '林见鹿': <String>['Lin Jianlu', 'リン・ジェンルー', '林見鹿'],
  '南屿': <String>['Nan Yu', 'ナン・ユー', '南嶼'],
  '阿澄': <String>['A Cheng', 'ア・チェン', '阿澄'],
  '迟夏': <String>['Chi Xia', 'チー・シャ', '遲夏'],
  '半糖': <String>['Ban Tang', 'バン・タン', '半糖'],
  '白川': <String>['Bai Chuan', 'バイ・チュアン', '白川'],
  '米盐': <String>['Mi Yan', 'ミー・イェン', '米鹽'],
  '顾青': <String>['Gu Qing', 'グー・チン', '顧青'],
};

/// 作者名匹配用的归一化：去首尾空白、忽略大小写、去掉分隔符 / 空隙。
///
/// 真实实现还应做 Unicode NFKC、片假名/平假名转换与罗马音别名表；这里用最
/// 小规则演示“同一作者的多种写法不会被空格/大小写/中点拆开”。
String normalizePlazaAuthorName(String raw) =>
    raw.trim().toLowerCase().replaceAll(RegExp(r'[\s・·\-_.]'), '');

/// 把来源给出的作者字符串解析到规范作者；未知写法保持原样成组。
String resolvePlazaAuthor(String raw) {
  final String normalized = normalizePlazaAuthorName(raw);
  if (normalized.isEmpty) return raw.trim();
  for (final MapEntry<String, List<String>> entry
      in kPlazaAuthorAliases.entries) {
    if (normalizePlazaAuthorName(entry.key) == normalized) return entry.key;
    for (final String alias in entry.value) {
      if (normalizePlazaAuthorName(alias) == normalized) return entry.key;
    }
  }
  return raw.trim();
}

bool plazaAuthorMatchesQuery(PlazaAuthorChoice choice, String query) {
  final String normalized = normalizePlazaAuthorName(query);
  if (normalized.isEmpty) return true;
  return normalizePlazaAuthorName(choice.name).contains(normalized) ||
      choice.aliases.any(
        (String alias) => normalizePlazaAuthorName(alias).contains(normalized),
      );
}

/// 作者分区可选的作者：当前档位 + 来源下，至少有一份清单含其可见作品。
@immutable
class PlazaAuthorChoice {
  const PlazaAuthorChoice({
    required this.name,
    required this.aliases,
    required this.listCount,
    this.latestRank = 99,
  });

  final String name;
  final List<String> aliases;
  final int listCount;
  final int latestRank;
}

enum PlazaAuthorSort { name, hot, latest }

/// 画师分区右侧下拉的四种方式（用户指定）。
enum PlazaAuthorAction { hot, random, latest, input }

extension PlazaAuthorActionLabel on PlazaAuthorAction {
  String get label => switch (this) {
        PlazaAuthorAction.hot => '热门',
        PlazaAuthorAction.random => '随机推荐',
        PlazaAuthorAction.latest => '最新',
        PlazaAuthorAction.input => '输入画师…',
      };
}

List<PlazaAuthorChoice> plazaAuthorChoices(
  ShareShelf shelf, {
  String sourceKey = 'all',
  PlazaAuthorSort sort = PlazaAuthorSort.name,
}) {
  final List<ShareList> lists = plazaListsForDiscovery(
    shelf,
    PlazaDiscoveryFilter(sourceKey: sourceKey),
  );
  final Map<String, Set<String>> listIdsByAuthor = <String, Set<String>>{};
  final Map<String, int> latestRankByAuthor = <String, int>{};
  for (final ShareList list in lists) {
    final int listRank = _plazaUpdatedRank(list.updatedLabel);
    for (final ShareItem item in list.visibleItems(shelf)) {
      final String author = resolvePlazaAuthor(item.author);
      listIdsByAuthor.putIfAbsent(author, () => <String>{}).add(list.id);
      final int? current = latestRankByAuthor[author];
      if (current == null || listRank < current) {
        latestRankByAuthor[author] = listRank;
      }
    }
  }
  final List<String> names = listIdsByAuthor.keys.toList()..sort();
  final List<PlazaAuthorChoice> choices = <PlazaAuthorChoice>[
    for (final String name in names)
      PlazaAuthorChoice(
        name: name,
        aliases: List<String>.unmodifiable(
          kPlazaAuthorAliases[name] ?? const <String>[],
        ),
        listCount: listIdsByAuthor[name]!.length,
        latestRank: latestRankByAuthor[name] ?? 99,
      ),
  ];
  switch (sort) {
    case PlazaAuthorSort.name:
      break;
    case PlazaAuthorSort.hot:
      choices.sort((PlazaAuthorChoice a, PlazaAuthorChoice b) {
        final int byCount = b.listCount.compareTo(a.listCount);
        return byCount != 0 ? byCount : a.name.compareTo(b.name);
      });
    case PlazaAuthorSort.latest:
      choices.sort((PlazaAuthorChoice a, PlazaAuthorChoice b) {
        final int byRank = a.latestRank.compareTo(b.latestRank);
        if (byRank != 0) return byRank;
        final int byCount = b.listCount.compareTo(a.listCount);
        return byCount != 0 ? byCount : a.name.compareTo(b.name);
      });
  }
  return List<PlazaAuthorChoice>.unmodifiable(choices);
}
