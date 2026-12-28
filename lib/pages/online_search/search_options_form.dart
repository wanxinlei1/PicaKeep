import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/search_option_list.dart';
import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';

/// Shared by preparation and committed-result dialogs. All edits produce a
/// new draft, and nothing writes the global defaults.
///
/// ## 为什么这里的 chip 全部是 [OptionChip]
///
/// 在线搜索页的「目标」源 chip、本表单的排序 / 语言 / 分类 / 最低评分、以及
/// 结果页的「搜索选项」弹窗在用户眼里是**同一组控件**（都是「点一下换个选择」）。
/// 混用 Material `ChoiceChip` / `FilterChip` 与 venera 形态的 `OptionChip` 会出现
/// 同一个对话框里两种高度、两种圆角 —— 91 号计划 §2.2。
///
/// ## JS 源的多组选项（本次修复的核心）
///
/// 之前这里只画一组、标题写死「排序」，根因是 `SearchQuery` 只有一个 option
/// 槽位，多组塞进同一个扁平列表会互相覆盖，所以注册侧只取第一条声明。现在多组
/// 的值存在 `SearchQuery.jsOptions`（组下标 → 值），本表单按
/// `SearchPageData.optionGroups` 逐组渲染，三种 `type` 各按 venera 的原形态：
///
/// | type | 控件 | 对齐 venera 的依据 |
/// |---|---|---|
/// | `select` | 一排 [OptionChip]，单选 | `SearchOptionWidget` 的 `Wrap` 分支 |
/// | `multi-select` | 一排 [OptionChip]，可多选、可全不选 | 同分支，`isSelected` 按数组包含判断 |
/// | `dropdown` | 下拉框 | venera 用 `Select` 控件；ehentai 的「最少星星」「语言」就是这种 |
///
/// 组标题用源自己声明的 `label`（源没写才回落「选项」）。**不再回落成「排序」**：
/// ehentai.js 的第一组是 Category，写成「排序」会让用户以为它是排序开关。
class SearchOptionsForm extends StatelessWidget {
  const SearchOptionsForm(
      {super.key,
      required this.data,
      required this.query,
      required this.onChanged});

  final SearchPageData data;
  final SearchQuery query;
  final ValueChanged<SearchQuery> onChanged;

  @override
  Widget build(BuildContext context) {
    final eh = query.ehFilters;
    void editEh(
            {int? mask,
            int? from,
            int? to,
            int? stars,
            bool? deleted,
            bool clearFrom = false,
            bool clearTo = false,
            bool clearStars = false}) =>
        onChanged(query.copyWith(
            ehFilters: EhSearchFilters(
                categoryMask: mask ?? eh.categoryMask,
                startPages: clearFrom ? null : from ?? eh.startPages,
                endPages: clearTo ? null : to ?? eh.endPages,
                minStars: clearStars ? null : stars ?? eh.minStars,
                expunged: deleted ?? eh.expunged)));
    Widget number(String label, int? value, void Function(String) changed) =>
        SizedBox(
            width: 156,
            child: TextFormField(
                key: ValueKey('${query.sourceKey}-$label'),
                initialValue: value?.toString() ?? '',
                keyboardType: TextInputType.number,
                decoration: InputDecoration(labelText: label),
                autovalidateMode: AutovalidateMode.onUserInteraction,
                validator: (v) => v == null ||
                        v.isEmpty ||
                        (int.tryParse(v) != null && int.parse(v) >= 0)
                    ? null
                    : '请输入非负整数',
                onChanged: changed));

    /// 选项组的统一形态：标题 + 2 间距 + 内容。
    ///
    /// 标题用 12 号 `onSurfaceVariant`：与 venera 的 `ListTile.title` 同号同色，
    /// 比 Material 的 section 标题轻，在 320dp 窄屏上不与 chip 抢视觉重心。
    /// chip 行 `runSpacing: 0` 因为每个 [OptionChip] 自己占 48dp 点击区（视觉
    /// 34dp），再叠 8 的行距会拉到 56，比 venera 松得多。
    ///
    /// [content] 是 `Widget` 而不是 chip 列表：`dropdown` 要放下拉框，塞不进
    /// `Wrap`（下拉框占满一行，不能跟着 chip 换行排列）。
    Widget group(String title, Widget content, {bool top = true}) => Padding(
          padding: EdgeInsets.only(top: top ? 8 : 0),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title,
                style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
            const SizedBox(height: 2),
            content,
          ]),
        );

    Widget chipRow(List<Widget> chips) =>
        Wrap(spacing: 8, runSpacing: 0, children: chips);

    // ── JS 源的多组选项 ────────────────────────────────────────────────────
    //
    // `!data.supportsEhFilters`：内置 ehentai 的 `supportsEhFilters` 分支已经有
    // 分类 / 最低评分的等价控件，再叠一份会让同一页出现两套同名筛选。内置
    // ehentai 本身没有 optionGroups（它是单值内置源），这里只防御意外组合。
    final jsGroups =
        data.supportsEhFilters ? const <SearchOptionGroup>[] : data.optionGroups;
    final optionWidgets = <Widget>[];
    for (var index = 0; index < jsGroups.length; index++) {
      final jsGroup = jsGroups[index];
      final value = resolveJsOptionValue(jsGroup, query.jsOptions[index]);
      final title = jsGroup.label.trim().isEmpty ? '选项' : jsGroup.label;
      void select(JsOptionValue next) =>
          onChanged(withJsOption((query: query, index: index), next));
      optionWidgets.add(group(
        title,
        switch (jsGroup.type) {
          SearchOptionGroup.multiSelectType => chipRow([
              for (final entry in jsGroup.options.entries)
                OptionChip(
                    key: ValueKey(('js-option', index, entry.key)),
                    label: entry.value,
                    selected: value.contains(entry.key),
                    onTap: () {
                      final current = value.multi ?? const <String>[];
                      final next = current.contains(entry.key)
                          ? [
                              for (final key in current)
                                if (key != entry.key) key,
                            ]
                          : [...current, entry.key];
                      select(JsOptionValue.multi(next));
                    })
            ]),
          SearchOptionGroup.dropdownType => _JsDropdownGroup(
              groupKey: ValueKey(('js-option-dropdown', index)),
              group: jsGroup,
              value: value,
              onChanged: select,
            ),
          // select，以及任何未知 type（解析期已统一成 select）：单选 chip 行。
          _ => chipRow([
              for (final entry in jsGroup.options.entries)
                OptionChip(
                    key: ValueKey(('js-option', index, entry.key)),
                    label: entry.value,
                    selected: value.contains(entry.key),
                    onTap: () => select(JsOptionValue.single(entry.key)))
            ]),
        },
      ));
    }

    // ── 内置源 / 声明式源的单值选项 ─────────────────────────────────────────
    //
    // `SearchOption` 是扁平单值列表，没有组标题这一维，所以保持原来的「排序」；
    // 多组源走上面那块，两者互斥（`jsGroups.isEmpty`）。
    final hasFlatOptions = data.searchOptions.isNotEmpty &&
        !data.supportsEhFilters &&
        jsGroups.isEmpty;
    final children = <Widget>[
      if (hasFlatOptions)
        group('排序', chipRow([
          for (final o in data.searchOptions)
            OptionChip(
                key: ValueKey(('search-option', o.value)),
                label: o.label,
                selected: query.option == o.value,
                onTap: () => onChanged(query.copyWith(option: o.value)))
        ]), top: false),
      if (data.supportsLanguage)
        group('语言', chipRow([
          for (final l in SearchLanguage.values)
            OptionChip(
                key: ValueKey(('search-language', l.name)),
                label: l.label,
                selected: query.language == l,
                onTap: () => onChanged(query.copyWith(language: l)))
        ])),
      if (data.supportsEhFilters) ...[
        group('分类（选中包含）', chipRow([
          for (final c in EhGalleryCategory.values)
            OptionChip(
                key: ValueKey(('eh-category', c.name)),
                label: c.label,
                selected: eh.categoryMask & (1 << c.bit) != 0,
                onTap: () => editEh(
                    mask: eh.categoryMask & (1 << c.bit) != 0
                        ? eh.categoryMask & ~(1 << c.bit)
                        : eh.categoryMask | (1 << c.bit)))
        ])),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Wrap(spacing: 16, runSpacing: 8, children: [
            number('最少页数', eh.startPages,
                (v) => editEh(from: int.tryParse(v) ?? -1, clearFrom: v.isEmpty)),
            number('最多页数', eh.endPages,
                (v) => editEh(to: int.tryParse(v) ?? -1, clearTo: v.isEmpty))
          ]),
        ),
        group('最低评分', chipRow([
          OptionChip(
              key: const ValueKey(('eh-stars', 'any')),
              label: '不限',
              selected: eh.minStars == null,
              onTap: () => editEh(clearStars: true)),
          for (var i = 0; i <= 5; i++)
            OptionChip(
                key: ValueKey(('eh-stars', '$i')),
                label: '$i',
                selected: eh.minStars == i,
                onTap: () => editEh(stars: i))
        ])),
        CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('包含已删除画廊'),
            value: eh.expunged,
            onChanged: (v) => editEh(deleted: v)),
        // 只改草稿；持久化在提交点（结果页确认 / 首页发起搜索）统一写入，
        // 因此这里取消对话框天然回滚，不写任何全局状态。
        SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('忽略站点过滤器'),
            subtitle: const Text(ehSiteFilterBypassDescription),
            value: query.bypassSiteFilters,
            onChanged: (v) =>
                onChanged(query.copyWith(bypassSiteFilters: v))),
        if (eh.validationError != null)
          Text(eh.validationError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error))
      ],
      // JS 多组块放在**最后**：内置源的「排序 / 语言 / 分类」是用户已熟悉的固定
      // 顺序，把可变数量的源声明组插到中间会让每次切源都整块跳动。
      if (optionWidgets.isNotEmpty) ...[
        const SizedBox(height: 8),
        ...optionWidgets,
      ],
    ];
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: children);
  }
}

/// `dropdown` 类型的一组：下拉框形式的单值选择。
///
/// ## 为什么用 [DropdownButton] 而不是 chip 行
///
/// venera 对 `dropdown` 用的是它自己的 `Select` 控件（点击弹列表、`minWidth:
/// 96`），ehentai.js 的「最少星星」「语言」就是这样 —— 用户截图里的对照形态也是
/// 下拉。用 chip 行除了看起来不像，还有个实际后果：ccc.js 的发行商下拉有 40+ 项，
/// chip 行会把整个搜索页撑成几屏。
///
/// ## 为什么 value 用「空串」而不是 `null`
///
/// `options` 里可以有键为空串的项（`"-<none>"`），而 [DropdownButton] 用 `null`
/// 表示「没有任何项被选中、显示 hint」。两者不能混：空串直接当 value 既能命中
/// `<none>` 这一项，又不会触发「value 不在 items 里」的断言。
class _JsDropdownGroup extends StatelessWidget {
  const _JsDropdownGroup({
    required this.groupKey,
    required this.group,
    required this.value,
    required this.onChanged,
  });

  final Key groupKey;
  final SearchOptionGroup group;
  final JsOptionValue value;
  final ValueChanged<JsOptionValue> onChanged;

  @override
  Widget build(BuildContext context) {
    // `isNone` 与「选了空值项」在源侧等价（都发 null），因此高亮同一个项。
    final raw = value.isNone ? '' : value.single ?? '';
    final selectedKey = group.options.containsKey(raw) ? raw : _fallbackKey;
    return DropdownButton<String>(
      key: groupKey,
      isExpanded: true,
      value: selectedKey,
      items: [
        for (final entry in group.options.entries)
          DropdownMenuItem(
            value: entry.key,
            child: Text(
              // 显示文本为空（源里 `"-"` 这种）时给一个可见占位，否则那一行完全
              // 空白，用户会以为控件坏了。`"-<none>"` 本身有文本，不受影响。
              entry.value.isEmpty ? '（空）' : entry.value,
              // 发行商类下拉项很长，单行省略；完整项在展开后的列表里也能看到。
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          )
      ],
      onChanged: (key) {
        if (key == null) return;
        onChanged(
            key.isEmpty ? const JsOptionValue.none() : JsOptionValue.single(key));
      },
    );
  }

  /// `value` 不在 `options` 里时的兜底：优先空值项，否则取该组默认值。
  ///
  /// 理论上走不到（`resolveJsOptionValue` 已保证值合法），但 [DropdownButton] 在
  /// `value` 不在 `items` 里时会**直接抛断言**，而这个组每个源都要画 —— 宁可多
  /// 一行兜底，也不能让整个搜索页崩掉。
  String get _fallbackKey =>
      group.options.containsKey('') ? '' : group.effectiveDefault;
}
