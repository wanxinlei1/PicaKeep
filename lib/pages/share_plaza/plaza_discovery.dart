import 'package:flutter/foundation.dart';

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
