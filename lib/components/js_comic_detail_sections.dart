import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:picakeep/tools/tags_translation.dart'
    show tagTranslateCategory, tagTranslateWithNs;

/// JS 源详情页的可复用区块（纯展示，不认识 `JsComicDetail`）。
///
/// 为什么单独成文件而不是塞进 `pages/online_comic/js_comic_page.dart`：
///
/// 1. 页面文件还要承载适配器（`BaseOnlineComicPage` 的若干钩子实现）与阅读数据
///    （`JsReadingData`），再塞进七八个区块会重新长成一个 900 行的 `build()`；
/// 2. 这些区块的输入全是**普通值**（`List<String>` / `int?` / 回调），没有一处
///    引用 JS 源的模型，将来内置源切到通用页时可以直接复用——
///    「通用优先」不是靠目录位置保证的，是靠「不 import 具体模型」保证的；
/// 3. 纯展示组件可以被 widget 测试直接实例化，不必起一个 JS 引擎。
///
/// 这里所有组件都遵守同一条降级约定：**输入为空就整块返回 `SizedBox.shrink()`**，
/// 不渲染空容器、不显示「未知」「暂无」。调用方因此可以无条件把它们放进树里，
/// 只在真的「什么都不显示」时才需要判断——避免「字段为 null 时留一个空行」这类
/// 常见缺陷。

// ============================================================
// 数字格式化
// ============================================================

/// 把统计数字缩写成「万」制显示（12345 → 1.2万），一万以下原样输出。
///
/// 与 `BaseOnlineComicPage._formatNumber` 保持同一口径：两处如果不一致，
/// 同一个点赞数在信息行和操作栏会显示成两个样子。
///
/// 注意这里**不做**四舍五入到整数：1.2万 比 12345 更易读，但用户要看精确值。
/// 调用方应把精确值放进 [JsInfoStat.tooltip]，长按/悬停可查。
String formatJsCount(int value) {
  if (value < 0) return '0';
  if (value < 10000) return '$value';
  final wan = value / 10000;
  // 100万以上只保留整数位（123.4万 太长，且这个量级精确到 0.1 万也无意义）。
  if (wan >= 100) return '${wan.round()}万';
  return '${wan.toStringAsFixed(1)}万';
}

// ============================================================
// 信息统计行
// ============================================================

/// 信息区里的一项统计（图标 + 显示文字 + 精确值）。
///
/// 名字带 `Js` 前缀是因为它是 JS 源页面这一层的数据载体；字段本身与源无关，
/// 真正通用的排版由 `OnlineComicStat`（在 `online_comic_page_components.dart`）
/// 承担。这里保留一层是因为页面需要 `hasTooltip`（显示值被缩写时才有精确值），
/// 而那个判断放在页面里会散落。
class JsInfoStat {
  const JsInfoStat({
    required this.icon,
    required this.value,
    this.displayText,
    this.unit,
  });

  final IconData icon;

  /// 精确数值；< 0 或调用方判断为「没有」时不应构造本对象。
  final int value;

  /// 覆盖默认的 `formatJsCount(value)` 显示（如页数显示成「12 页」）。
  final String? displayText;

  /// 单位后缀（如「页」）：拼在缩写数字之后。
  final String? unit;

  String get text {
    final base = displayText ?? formatJsCount(value);
    final suffix = unit;
    return suffix == null || suffix.isEmpty ? base : '$base $suffix';
  }

  /// 显示值是否被缩写过——只有被缩写时才值得展示精确值。
  bool get abbreviated => displayText == null && value >= 10000;

  /// 精确值字符串（供 Tooltip）；没有被缩写时返回 null。
  String? get exactText => abbreviated ? '$value' : null;
}

// ============================================================
// 作者 / 更新时间行
// ============================================================

/// 「作者」「上传者」「上传时间」「更新于」这几行元信息。
///
/// 布局决策（为什么这样排）：
/// - **一行两个 `Flexible`**，而不是 `Row` 里塞定宽：作者名可能很长（日文原名 +
///   罗马音），更新时间短。用 `flex` 比例 3:2 让作者占更多宽度，超长时省略号；
/// - **图标 14dp + `bodySmall`**：这是「次要识别信息」，比标题弱、比统计行强，
///   字号跟统计行走同一档，避免页面上出现四五种字号；
/// - **上传时间独占第二行**：它与更新时间在语义上是一对（venera 信息区就是
///   上下一行展示的），挤进同一个 Row 会让两个时间都短到只剩省略号；只有
///   上传时间、没有更新时间时也照样占那一行；
/// - **上传者做成末行的底色 chip**（venera 信息区末行同款）：上传者是「谁把这本
///   传上来的」，与作者/时间同属元信息但语义不同（作者是作品归属，上传者是站点
///   行为），用底色把它和上面几行分开，扫读时不会串行。
///
/// ## [author] 与 [uploader] 的关系（与 venera 逐项对齐）
///
/// venera 的详情页把「作者」与「上传者」当两个**独立**字段、各占一处：
/// - 作者（`ComicDetails.subtitle`，`✍` 图标）在**标题正下方第 1 行**；
/// - 上传者（`ComicDetails.uploader`）在信息区**末行**，做成带底色的 chip。
///
/// 排列规则（三种真实源数据都要正确）：
/// - **作者 + 上传者**：作者占第一行、上传者进末行 chip。两者同名时**两处都
///   显示**（venera 就是如此，用户给的截图里 `✍ 飞鸟` 与 `上传者 飞鸟` 并存）；
/// - **只有上传者**（源没给 `subtitle`）：上传者占第一行，**不画 chip** ——
///   否则同一个值会在同一个区块里出现两次，那才是真正的重复渲染；
/// - **只有作者**：不画上传者行。
///
/// 三项都为 null/空串时整块不渲染（返回 `SizedBox.shrink()`），调用方不必判断。
class JsUploaderRow extends StatelessWidget {
  const JsUploaderRow({
    super.key,
    this.author,
    this.uploader,
    this.updateTime,
    this.uploadTime,
  });

  /// 作者（`JsComicDetail.subTitle`：venera 的 `ComicDetails.subtitle`，
  /// 各 JS 源普遍用它装作者名，与内置源 `extractSubTitle` 同一口径）。
  ///
  /// ## 为什么它是**唯一**的作者渲染入口
  ///
  /// 基类 `BaseOnlineComicPage.extractSubTitle` 目前**没有任何调用点**（它只有
  /// 定义与本页的 override，`_buildInfoSection` 里从不读它），所以 `subTitle`
  /// 想显示出来只能走 `buildInfoDetails` 这个插槽。本插槽的落点正好是
  /// 「标题 → extraDetails → 来源行」，即**标题正下方第 1 行**，与 venera 的
  /// `✍ 作者` 位置一致。删掉这里的 author 不会「换个地方显示」，而是作者彻底消失。
  final String? author;

  /// 上传者（venera `ComicDetails.uploader`），在信息区**末行**做成底色 chip。
  ///
  /// 空串与 null 都视为「没有」。与 [author] 同名时**照样显示**（见类注释）。
  final String? uploader;

  /// 更新时间。源里的原文（可能是 `2024-01-02` 也可能是 `3 天前`），
  /// 这里不做解析——解析错的日期比不解析更糟。
  final String? updateTime;

  /// 上传时间（venera `ComicDetails.uploadTime`）。同样按原文串展示。
  ///
  /// 与 [updateTime] 是两个独立字段：源可能只给其中一个（ehentai 只给
  /// `uploadTime`），两行都非空时**两行都显示**，不做「有其一就掩盖另一个」。
  final String? uploadTime;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final authorName = author?.trim() ?? '';
    final uploaderName = uploader?.trim() ?? '';
    final update = updateTime?.trim() ?? '';
    final upload = uploadTime?.trim() ?? '';

    // 第一行的「人」：**只放作者**（`JsComicDetail.subTitle`）。
    //
    // ## 为什么不让 uploader 顶替（2026-12-12 用户定，对齐 venera）
    //
    // 旧实现是「作者为空时用 uploader 顶替第一行」，理由是「真实 JS 源里有相当
    // 一部分只给 uploader、不给 subtitle，第一行留空信息量低」。但真机实测（绅士
    // 漫畫 `wnacg`，它只填 `uploader` 不填 `subtitle`）暴露了两个问题：
    //
    // 1. **位置错了**：`buildInfoDetails` 是「标题正下方」的插槽，uploader 顶到
    //    这里就成了「标题下的作者名」。而 venera 的标题区只渲染
    //    `ComicDetails.subtitle`（`comic_page.dart:340`），uploader **不在标题下**；
    // 2. **信息区反而没有上传者**：下面的 chip 条件依赖「有作者」，author 为空时
    //    整块 chip 被跳过，导致「上传者」这个 venera 明确有的信息彻底消失。
    //
    // 用户原话：「但它应该是显示在信息区才对」。所以现在：
    // - 第一行：**只有** author（源没给就不画这一行）；
    // - 末行 chip：**只要有 uploader 就画**，与 author 是否存在无关。
    final personOnFirstRow = authorName;
    // 末行上传者 chip：**只要有上传者就画**，不再依赖「作者已占第一行」。
    //
    // 有 author + 有 uploader → 第一行作者 + 末行 chip（venera 同款，同名也画）；
    // 只有 uploader → 第一行不画 + 末行 chip 画（wnacg 就是这一态）。
    //
    // 同名是否重复？不重复：两处语义不同（作者 vs 上传者），venera 在同名时
    // 也是两处都显示。
    final uploaderChipText = uploaderName;

    if (personOnFirstRow.isEmpty &&
        update.isEmpty &&
        upload.isEmpty &&
        uploaderChipText.isEmpty) {
      return const SizedBox.shrink();
    }
    final style =
        textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant);

    Widget timeLine(IconData icon, String time, {required int flex}) => Row(
          children: [
            Icon(icon, size: 14, color: colorScheme.onSurfaceVariant),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                time,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
          ],
        );

    final firstRow = Row(
      children: [
        if (personOnFirstRow.isNotEmpty)
          Expanded(
            flex: 3,
            child: Row(
              children: [
                Icon(Icons.person_outline,
                    size: 14, color: colorScheme.onSurfaceVariant),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    personOnFirstRow,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: style,
                  ),
                ),
              ],
            ),
          ),
        if (personOnFirstRow.isNotEmpty && update.isNotEmpty)
          const SizedBox(width: 12),
        if (update.isNotEmpty)
          Expanded(flex: 2, child: timeLine(Icons.update, update, flex: 2)),
      ],
    );

    final hasFirstRow = personOnFirstRow.isNotEmpty || update.isNotEmpty;
    final children = <Widget>[
      if (hasFirstRow) firstRow,
      if (hasFirstRow && upload.isNotEmpty) const SizedBox(height: 4),
      if (upload.isNotEmpty) timeLine(Icons.schedule, upload, flex: 1),
      if (uploaderChipText.isNotEmpty) ...[
        if (hasFirstRow || upload.isNotEmpty) const SizedBox(height: 6),
        // 上传者：带底色的紧凑 chip。用 `tertiaryContainer`（项目里「上传者」这类
        // 站点元信息与星级同用 tertiary 档），比正文多一层底色即可，
        // 不做成按钮——上传者名不可点，画成可点却无反应比不可点更糟。
        Align(
          alignment: Alignment.centerLeft,
          child: Container(
            key: const ValueKey('js-uploader-chip'),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: colorScheme.tertiaryContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.cloud_upload_outlined,
                    size: 13, color: colorScheme.onTertiaryContainer),
                const SizedBox(width: 4),
                ConstrainedBox(
                  // 上传者名可能很长：给一个上限让它在窄屏也换行而不是溢出。
                  constraints: const BoxConstraints(maxWidth: 240),
                  child: Text(
                    '上传者 $uploaderChipText',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelSmall
                        ?.copyWith(color: colorScheme.onTertiaryContainer),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    ];
    if (children.length == 1) return children.single;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }
}

// ============================================================
// 星级评分行（只展示）
// ============================================================

/// 星级评分行：5 个星图标 + 两位小数的数值（venera 信息区同款）。
///
/// ## 只展示，不点击评分
///
/// venera 的星星可以点击评分，但那要求源实现 `comic.rateComic`（还有登录态与
/// 权限），`ComicDetails` 本身并不带这个能力位。本轮只对齐**展示**：给一个
/// 可点却没反应的星星比不给更糟。等将来接入评分回调时，把 `onRate` 加回来即可，
/// [_starIcon] 的画法不用动。
///
/// ## 半星规则
///
/// 与 venera 的 `StarRating` 一致：第 i 颗星在 `stars >= i` 时实心、`stars >= i-0.5`
/// 时半星，否则空心；颜色用 `colorScheme.tertiary`（与内置源星标同一档）。
/// 刻意**没有**照抄内置源 `_EhRatingSection` 的 `i <= stars.round()`：那会让
/// 4.79 显示成 5 颗全亮，与旁边写着的 `4.79` 自相矛盾（见 [_starIcon] 的注释）。
///
/// [stars] 为空时整行返回 `SizedBox.shrink()`，调用方无需判断。
class JsRatingRow extends StatelessWidget {
  const JsRatingRow({super.key, required this.stars});

  /// 0–5 星的评分；null / NaN 时整行不渲染。
  final double? stars;

  /// 单个星位的图标：第 [index] 颗星（1-based）。
  ///
  /// 规则与 venera 的 `StarRating` 一致：每颗星代表 1 分，
  /// - 评分 ≥ index → 实心；
  /// - 评分 ≥ index - 0.5 → 半星；
  /// - 否则空心。
  ///
  /// 与内置源 `_EhRatingSection` 的差异：那边用 `i <= stars.round()`，
  /// 4.79 会被四舍五入成 5 颗全亮，与旁边 `toStringAsFixed(2)` 写着的 4.79
  /// 自相矛盾；本组件以「实际得分覆盖到哪」为准，4.79 → 4 实心 + 1 半星。
  static IconData _starIcon(double stars, int index) {
    if (stars >= index) return Icons.star_rounded;
    if (stars >= index - 0.5) return Icons.star_half_rounded;
    return Icons.star_border_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final value = stars;
    if (value == null || value.isNaN) return const SizedBox.shrink();
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 1; i <= 5; i++)
          Icon(
            _starIcon(value, i),
            color: colorScheme.tertiary,
            size: 20,
          ),
        const SizedBox(width: 6),
        Text(
          value.toStringAsFixed(2),
          style: textTheme.bodySmall
              ?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

// ============================================================
// 标签分组区（分组标签 + 平铺标签兜底）
// ============================================================

/// 分组标签区：每个分类一行（分类名 chip + 该类的标签 chip）。
///
/// 与 `OnlineComicTagsSection` 的区别只有两处，都是 JS 源的真实需要：
///
/// 1. **分类名为空时不渲染分类 chip**。venera 的平铺形态
///    （`tags: ['a','b']`）被 `jsDetailFromMap` 归一到「分组名为空串」的一条，
///    照抄通用组件会在标签前面出现一个空白 chip；
/// 2. **分类 chip 可以自己也是可点的**（`categoryIsTag`）——部分源把 categories
///    塞进 tags 的第一个分组，此时那串「分类名」其实就是标签值。
///
/// 除此之外视觉规格与通用组件一致（同一套调色板轮换、同一套 chip 尺寸）。
///
/// 点击标签 → [onTagTap]（页面决定是否跳搜索）；长按 → 复制显示值。
/// 「搜索不可用」由页面回调决定（JS 源可能没实现 `search.load`），
/// 本组件不判断能力，只看回调是否为空。
class JsTagsSection extends StatelessWidget {
  const JsTagsSection({
    super.key,
    required this.tags,
    required this.onTagTap,
    this.categoryIsTag = false,
    this.enableTranslation = false,
    this.stars,
    this.uploader,
  });

  /// 星级（可选）。挂点见 `buildTagsSectionOverride`。
  final double? stars;

  /// 上传者（`JsComicDetail.uploader`）。为空/空串时不画。
  ///
  /// ## 为什么挂在这里（2026-12-12 用户定）
  ///
  /// 一开始它挂在 `buildInfoDetails` 上，但那个插槽的实际落点是**标题正下方**
  /// （基类 `_buildInfoSection` 里紧跟 `SelectableText(title)` 之后），渲染出来
  /// 是「标题 → 👤 上传者 飞鸟 → 源名」，用户当场指出「它应该显示在信息区才对」。
  ///
  /// 而 venera 的形态是：标题下只有 `subtitle`（作者），**上传者在信息区、与
  /// 页数/分类/标签同属一块**（`comic_page.dart:663` 的 `buildTag(text: 'Uploader')`）。
  /// 本仓「信息」区的唯一插槽就是 [JsTagsSection]（由 `buildTagsSectionOverride`
  /// 整体替换基类的标签区），所以上传者 chip 必须画在这里。
  final String? uploader;

  /// 是否把标签/分类名换成中文译名。只在源声明 `comic.enableTagsTranslate`
  /// 时为 true（见 `ComicSource.jsTagsTranslateEnabledFor`）。
  ///
  /// 选了「给 [JsTagsSection] 加参数」而不是让 JS 详情页改用
  /// `OnlineComicTagsSection`：后者能少写一个组件，但会把 `pages/` 下的通用标签
  /// 区拽进 `pages/` → `pages/` 的依赖，而且会丢掉本组件的两个 JS 源特性
  /// （空分类名不画 chip、`categoryIsTag`）。
  ///
  /// ## 翻译时回调给页面的是什么
  ///
  /// [onTagTap] 传的始终是**原文**（标签值 / 原始分类名）：搜索请求、收藏标签
  /// 都要用源站认识的原文，翻译只作用于显示。分类名换译名后，回调仍然回传原始
  /// 分类名——与 `OnlineComicTagsSection` 的口径一致（那边也是 `onTagTap(v, e.key)`）。
  final bool enableTranslation;

  /// 分类名 → 标签列表。空 Map / 组全空 → 整块不渲染。
  final Map<String, List<String>> tags;

  /// 标签点击回调；null 表示该源没有搜索能力（此时标签只可长按复制）。
  final void Function(String tag, String category)? onTagTap;

  /// 分类名本身是否是一个可搜的标签值（见类注释第 2 条）。
  final bool categoryIsTag;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final entries = <MapEntry<String, List<String>>>[
      for (final entry in tags.entries)
        if (entry.value.isNotEmpty) entry,
    ];
    final rating = JsRatingRow(stars: stars);
    final uploaderName = uploader?.trim() ?? '';
    if (entries.isEmpty && stars == null && uploaderName.isEmpty) {
      return const SizedBox.shrink();
    }
    if (entries.isEmpty) {
      // 没有标签但有评分/上传者：别把它们一起吞掉（都不依赖标签）。
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (stars != null) ...[
            rating,
            if (uploaderName.isNotEmpty) const SizedBox(height: 8),
          ],
          if (uploaderName.isNotEmpty) _uploaderChip(context, uploaderName),
        ],
      );
    }

    // 分类标题的轮换配色：与通用标签区同一套色板，颜色只用来「区分分组」，
    // 不承载语义（所以不按内容挑色，避免用户误以为颜色有含义）。
    final palette = <Color>[
      colorScheme.primaryContainer,
      colorScheme.tertiaryContainer,
      colorScheme.secondaryContainer,
      colorScheme.errorContainer,
      colorScheme.surfaceContainerHighest,
    ];
    final onPalette = <Color>[
      colorScheme.onPrimaryContainer,
      colorScheme.onTertiaryContainer,
      colorScheme.onSecondaryContainer,
      colorScheme.onErrorContainer,
      colorScheme.onSurfaceVariant,
    ];

    // 显示文案：开启翻译时分类名与标签值都换成中文译名。
    //
    // namespace 这里直接传原始分类名：`tagTranslateCategory` 内部已
    // `toLowerCase()`，`tagTranslateWithNs` 内部走 `normalizeTagNamespace` 也做
    // 了 trim+lower，所以不需要调用方再套一层（venera 传 `e.key.toLowerCase()`
    // 是因为它自己的表查找区分大小写）。空分类名（平铺标签）传空串，
    // `normalizeTagNamespace('')` 归一成 `tags`，与通用标签区口径一致。
    String displayCategory(String raw) =>
        enableTranslation ? tagTranslateCategory(raw) : raw;
    String displayTag(String raw, String category) =>
        enableTranslation ? tagTranslateWithNs(raw, category) : raw;

    Widget chip(String label, {required bool isCategory, required int index}) =>
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: isCategory
                ? palette[index % palette.length]
                : colorScheme.primary.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            label,
            style: textTheme.labelSmall?.copyWith(
              color: isCategory
                  ? onPalette[index % onPalette.length]
                  : colorScheme.primary,
            ),
          ),
        );

    Future<void> copy(BuildContext context, String text) async {
      await Clipboard.setData(ClipboardData(text: text));
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已复制'), duration: Duration(seconds: 1)),
      );
    }


    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (stars != null) ...[
          rating,
          const SizedBox(height: 8),
        ],
        for (final (index, entry) in entries.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                // 分类名：只有非空才画。空分类名是「平铺标签」的容器，
                // 画出来就是一个没有任何信息的空色块。
                if (entry.key.trim().isNotEmpty)
                  categoryIsTag
                      ? InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: onTagTap == null
                              ? null
                              // 回调回传原始分类名（请求值），显示用译名。
                              : () => onTagTap!(entry.key, entry.key),
                          child: chip(displayCategory(entry.key),
                              isCategory: true, index: index),
                        )
                      : chip(displayCategory(entry.key),
                          isCategory: true, index: index),
                for (final tag in entry.value)
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    // 回调回传原始标签值：搜索/收藏都按源站原文工作。
                    onTap: onTagTap == null
                        ? null
                        : () => onTagTap!(tag, entry.key),
                    onLongPress: () => copy(context, tag),
                    child: chip(displayTag(tag, entry.key),
                        isCategory: false, index: index),
                  ),
              ],
            ),
          ),
        // 上传者：信息区最后一行（venera 的 `buildTag(text: 'Uploader')` 位置）。
        if (uploaderName.isNotEmpty) ...[
          const SizedBox(height: 4),
          _uploaderChip(context, uploaderName),
        ],
      ],
    );
  }

  /// 上传者 chip：`☁ 上传者 X`，tertiaryContainer 底色。
  ///
  /// 与分类 chip 同一套调色板档位（`tertiaryContainer` 是「站点元信息」那档），
  /// 不画成按钮——上传者名不可点，画成可点却无反应比不可点更糟。
  Widget _uploaderChip(BuildContext context, String name) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        key: const ValueKey('js-uploader-chip'),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: colorScheme.tertiaryContainer,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_upload_outlined,
                size: 13, color: colorScheme.onTertiaryContainer),
            const SizedBox(width: 4),
            ConstrainedBox(
              // 上传者名可能很长：给一个上限让它在窄屏也换行而不是溢出。
              constraints: const BoxConstraints(maxWidth: 240),
              child: Text(
                '上传者 $name',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall
                    ?.copyWith(color: colorScheme.onTertiaryContainer),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================
// 继续阅读
// ============================================================

/// 「继续阅读第 N 话」快捷条。
///
/// 为什么单独做一条横幅而不是把「阅读」按钮改成「继续阅读」：底部主按钮的语义
/// 必须是稳定的（用户肌肉记忆点它 = 从头开始），而「上次读到哪」是**附加信息**。
/// 把它做成标题行下方的一条窄横幅，既能少点一次进入阅读器，又不会让主按钮
/// 的含义随进度漂移。
class JsContinueReadingBar extends StatelessWidget {
  const JsContinueReadingBar({
    super.key,
    required this.episodeNumber,
    required this.episodeName,
    required this.onTap,
  });

  /// 1-based 章节序号（与阅读器一致）。
  final int episodeNumber;

  /// 该章节的显示名；空 → 只显示「第 N 话」。
  final String episodeName;

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final name = episodeName.trim();
    final label = name.isEmpty ? '第 $episodeNumber 话' : name;
    return Material(
      color: colorScheme.secondaryContainer,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.play_arrow_rounded,
                  size: 20, color: colorScheme.onSecondaryContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '继续阅读：$label',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelLarge
                      ?.copyWith(color: colorScheme.onSecondaryContainer),
                ),
              ),
              Icon(Icons.chevron_right,
                  size: 20, color: colorScheme.onSecondaryContainer),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================
// 空区块占位（调试安全网）
// ============================================================

/// 区块分隔线 + 标题的组合，供页面拼装时复用（视觉顺序：空行 → 线 → 标题）。
///
/// 抽出来是为了「各个区块之间的留白与分隔线完全一致」——这是详情页观感统一
/// 的主要来源，各区块自己加 `SizedBox(height: 16)` 迟早会参差。
class JsSectionHeader extends StatelessWidget {
  const JsSectionHeader({super.key, required this.title, this.trailing});

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Expanded(child: Text(title, style: textTheme.titleSmall)),
          if (trailing != null) trailing!,
        ],
      ),
    );
  }
}
