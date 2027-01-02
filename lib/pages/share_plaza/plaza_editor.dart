import 'package:flutter/material.dart';
import 'plaza_api.dart';
import 'plaza_entry.dart';
import 'plaza_store.dart';
import 'plaza_discovery.dart';
import 'plaza_picker.dart';
import 'plaza_publish.dart';
import 'plaza_tag_suggestions.dart';
import 'widgets/plaza_list_tag_picker_sheet.dart';
import 'widgets/plaza_segmented_tabs.dart';
import 'plaza_shared.dart';

Future<void> openPlazaEditor(BuildContext context,
    {String? localId,
    List<PlazaJson> additions = const [],
    PlazaJson? published}) async {
  final store = PlazaStore.instance;
  try {
    final draft = localId == null ? emptyDraft() : store.read(localId);
    if (draft == null) throw const FormatException('所选草稿已删除');
    if (published != null) {
      draft.addAll(plazaSnapshot(published, local: true));
      draft['remoteListId'] = published['id'];
      draft['remoteVersion'] = published['version'];
      draft['ownerId'] = published['author']['id'];
      draft['remoteEndpoint'] = PlazaApi.instance.endpoint;
      draft['lastPublishedHash'] = snapshotHash(plazaSnapshot(draft));
    }
    if (additions.isNotEmpty) {
      addPlazaEntries(draft, additions);
      store.save(draft);
    }
    final rules = await PlazaRules.load();
    if (!context.mounted) return;
    await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => PlazaEditor(draft, rules)));
  } catch (e) {
    if (context.mounted) {
      plazaMessage(context, e is FormatException ? e.message : '无法打开清单，请检查草稿库');
    }
  }
}

class PlazaEditor extends StatefulWidget {
  const PlazaEditor(this.draft, this.rules, {super.key});
  final PlazaJson draft;
  final PlazaRules rules;
  @override
  State<PlazaEditor> createState() => _PlazaEditorState();
}

class _PlazaEditorState extends State<PlazaEditor> {
  PlazaJson get draft => widget.draft;
  List<PlazaJson> get items => plazaRows(draft['items']);
  bool get owner =>
      draft['ownerId'] == null ||
      PlazaApi.instance.user?['id'] == draft['ownerId'];
  bool dirty = false, busy = false, enriching = false;
  void edit(VoidCallback fn) => setState(() {
        fn();
        dirty = true;
      });
  void save() {
    PlazaStore.instance.save(draft);
    setState(() => dirty = false);
  }

  Future<void> enrichMissing() async {
    if (enriching || busy) return;
    final candidates = items
        .asMap()
        .entries
        .where((e) => plazaEntryNeedsOnlineEnrichment(e.value))
        .toList();
    if (candidates.isEmpty) {
      plazaMessage(context, '当前作品信息已完整');
      return;
    }
    setState(() => enriching = true);
    var updatedCount = 0;
    try {
      for (final entry in candidates) {
        final enriched = await enrichPlazaEntryFromOnlineDetail(entry.value);
        if (!mounted) return;
        if (enriched != null &&
            entry.key < items.length &&
            items[entry.key]['sourceKey'] == entry.value['sourceKey'] &&
            items[entry.key]['sourceComicId'] == entry.value['sourceComicId']) {
          items[entry.key] = enriched;
          updatedCount++;
        }
      }
      if (mounted && updatedCount > 0) {
        setState(() => dirty = true);
        plazaMessage(context, '已补全 $updatedCount 部作品的在线信息');
      } else if (mounted) {
        plazaMessage(context, '未获取到新的在线信息，请检查网络或来源设置');
      }
    } finally {
      if (mounted) setState(() => enriching = false);
    }
  }

  Future<void> leave() async {
    if (busy) return;
    final choice = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(title: const Text('有未保存的修改'), actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: const Text('放弃修改')),
              FilledButton(
                  onPressed: () => Navigator.pop(c, true),
                  child: const Text('保存草稿')),
            ]));
    if (!mounted || choice == null) return;
    if (choice) save();
    Navigator.pop(context);
  }

  Future<void> submit() async {
    setState(() => busy = true);
    try {
      if (await publishPlaza(context, [draft]) && mounted) {
        setState(() => dirty = false);
      }
    } catch (e) {
      if (mounted) plazaMessage(context, plazaFailure(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> tags() async {
    final themes = plazaStrings(draft['themeTags']);
    final descriptions = plazaStrings(draft['descriptionTags']);
    for (final t in [...themes, ...descriptions]) {
      registerPlazaTag(PlazaTag(
          t, themes.contains(t) ? PlazaTagGroup.custom : PlazaTagGroup.mood));
    }
    final selected = await showPlazaListTagPickerSheet(context,
        selected: [...themes, ...descriptions]);
    if (selected != null && mounted) {
      edit(() {
        draft['themeTags'] = selected.where(isPlazaThemeTag).toList();
        draft['descriptionTags'] =
            selected.where((t) => !isPlazaThemeTag(t)).toList();
      });
    }
  }

  Future<void> addLabel(PlazaJson item) async {
    final labels = plazaStrings(item['userTags']);
    if (labels.length >= 3) {
      plazaMessage(context, '自定义标签已满 3 个，先移除一个吧');
      return;
    }
    String text = '';
    final label = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        builder: (c) => Padding(
            padding: EdgeInsets.fromLTRB(
                16, 16, 16, MediaQuery.viewInsetsOf(c).bottom + 20),
            child: StatefulBuilder(
                builder: (context, refresh) => SingleChildScrollView(
                        child:
                            Column(mainAxisSize: MainAxisSize.min, children: [
                      TextField(
                          autofocus: true,
                          maxLength: 24,
                          decoration: InputDecoration(
                              labelText: '自定义标签',
                              suffixIcon: IconButton(
                                  icon: const Icon(Icons.add),
                                  onPressed: () => Navigator.pop(c, text))),
                          onChanged: (s) => refresh(() => text = s),
                          onSubmitted: (s) => Navigator.pop(c, s)),
                      Wrap(spacing: 6, children: [
                        for (final tag in {
                          ...kPlazaTagNames.where((s) => s.contains(text)),
                          ...searchPlazaTagSuggestions(text).map((s) => s.name)
                        }.take(10))
                          ActionChip(
                              label: Text(tag),
                              onPressed: () => Navigator.pop(c, tag)),
                      ]),
                    ])))));
    if (!mounted || label == null) return;
    final v = label.trim();
    if (v.isEmpty ||
        v.runes.length > 24 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(label) ||
        labels.any(
            (s) => widget.rules.normalize(s) == widget.rules.normalize(v))) {
      plazaMessage(context, '请输入不重复的标签，最多 24 字');
      return;
    }
    edit(() => item['userTags'] = [...labels, v]);
  }

  Future<void> add() async {
    final selected = await pickPlazaItems(context, existing: items);
    if (!mounted || selected == null || selected.isEmpty) return;
    try {
      edit(() => addPlazaEntries(draft, selected));
    } on FormatException catch (e) {
      plazaMessage(context, e.message);
    }
  }

  Widget itemTile(int index) {
    final item = items[index];
    final labels = plazaStrings(item['userTags']);
    return PlazaEntryTile(item,
        key: ObjectKey(item),
        badge: !hasOnlineIdentity(item)
            ? '仅本地'
            : widget.rules.eligible(item)
                ? '全年龄'
                : 'R18',
        handle: ReorderableDragStartListener(
            index: index,
            child: const Padding(
                padding: EdgeInsets.only(right: 6),
                child: Icon(Icons.drag_indicator))),
        actions:
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text('自定义标签 ${labels.length} / 3'),
            IconButton(
                tooltip: '添加标签',
                onPressed: () => addLabel(item),
                icon: const Icon(Icons.add_circle_outline)),
            for (final tag in labels)
              InputChip(
                  label: Text(tag),
                  onDeleted: () => edit(() => labels.remove(tag))),
          ]),
          Row(children: [
            TextButton.icon(
                icon: const Icon(Icons.edit_note),
                label: const Text('编辑备注'),
                onPressed: () async {
                  final v = await plazaInput(context, '作品备注',
                      initial: item['userNote'] ?? '', limit: 500);
                  if (v != null && mounted) edit(() => item['userNote'] = v);
                }),
            const Spacer(),
            IconButton(
                tooltip: '移除作品',
                onPressed: () => edit(() => items.remove(item)),
                icon: const Icon(Icons.delete_outline)),
          ]),
        ]));
  }

  @override
  Widget build(BuildContext context) {
    final safe = items.where(widget.rules.eligible).length;
    final selected = [
      ...plazaStrings(draft['themeTags']),
      ...plazaStrings(draft['descriptionTags'])
    ];
    return PopScope(
        canPop: !dirty && !busy,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) leave();
        },
        child: Scaffold(
          appBar: AppBar(title: const Text('编辑清单')),
          bottomNavigationBar: SafeArea(
              child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(children: [
                    Expanded(
                        child: OutlinedButton(
                            onPressed: busy
                                ? null
                                : () {
                                    save();
                                    plazaMessage(context, '已保存到本机');
                                  },
                            child: const Text('保存草稿'))),
                    const SizedBox(width: 10),
                    Expanded(
                        child: FilledButton(
                            onPressed: busy ? null : submit,
                            child: Text(busy
                                ? '提交中…'
                                : draft['remoteListId'] == null
                                    ? '发布到广场'
                                    : '提交更新'))),
                  ]))),
          body: AbsorbPointer(
              absorbing: busy,
              child: ReorderableListView.builder(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
                buildDefaultDragHandles: false,
                itemCount: items.length,
                itemBuilder: (_, i) => itemTile(i),
                onReorder: (from, to) => edit(() {
                  final list = items;
                  list.insert(to > from ? to - 1 : to, list.removeAt(from));
                }),
                header: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.devices),
                          title: Text('本地草稿'),
                          subtitle: Text('仅确认发布后才会更新广场内容')),
                      TextFormField(
                          initialValue: draft['title'],
                          maxLength: 40,
                          onChanged: (v) => edit(() => draft['title'] = v),
                          decoration: const InputDecoration(
                              labelText: '清单标题', border: OutlineInputBorder())),
                      TextFormField(
                          initialValue: draft['description'],
                          maxLength: 120,
                          maxLines: 2,
                          onChanged: (v) =>
                              edit(() => draft['description'] = v),
                          decoration: const InputDecoration(
                              labelText: '简介', border: OutlineInputBorder())),
                      ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('清单标签'),
                          subtitle: Text(selected.isEmpty
                              ? '选择主题、描述与展会'
                              : selected.join(' · ')),
                          trailing: const Icon(Icons.add_circle_outline),
                          onTap: tags),
                      ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Comiket 场次'),
                          trailing: Text(draft['comiket']?.toString() ?? '未设置'),
                          onTap: () async {
                            final v = await plazaInput(
                                context, '场次（1–300，留空移除）',
                                initial: draft['comiket']?.toString() ?? '',
                                limit: 3);
                            if (!context.mounted || v == null) return;
                            final n = int.tryParse(v);
                            if (v.isNotEmpty &&
                                (n == null || n < 1 || n > 300)) {
                              plazaMessage(context, '场次应为 1 至 300');
                              return;
                            }
                            edit(() => draft['comiket'] = n);
                          }),
                      const Divider(),
                      const Text('内容分级'),
                      PlazaTier(
                          draft['publisherMode'],
                          owner
                              ? (v) => edit(() => draft['publisherMode'] = v)
                              : null),
                      Text(draft['publisherMode'] == 'r18'
                          ? '整份清单仅在 R18 档显示'
                          : '全年龄 $safe 部 · 其他 ${items.length - safe} 部，按来源信息过滤'),
                      if (owner) ...[
                        const SizedBox(height: 18),
                        const Text('协作权限'),
                        PlazaSegmentedTabs<String>(
                            segments: const [
                              PlazaSegment(value: 'private', label: '仅自己'),
                              PlazaSegment(value: 'semiPublic', label: '半公共'),
                              PlazaSegment(value: 'public', label: '公共'),
                            ],
                            selected: draft['permission'],
                            onChanged: (v) =>
                                edit(() => draft['permission'] = v)),
                        Text(switch (draft['permission']) {
                          'public' => '登录用户可以直接编辑',
                          'semiPublic' => '协作修改须经你确认',
                          _ => '只有你能编辑。发布后其他人仍可浏览。'
                        }),
                      ],
                      SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('公开自定义标签与备注'),
                          value: draft['publishUserTags'] == true,
                          onChanged: owner
                              ? (v) => edit(() => draft['publishUserTags'] = v)
                              : null),
                      const Divider(),
                      ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('作品 ${items.length} / 100'),
                          trailing: TextButton.icon(
                              onPressed: items.length >= 100 ? null : add,
                              icon: const Icon(Icons.add),
                              label: const Text('添加作品'))),
                      if (items.any((i) => !hasOnlineIdentity(i)))
                        const Text('仅本地作品没有在线来源。保留时只能保存草稿，移除后方可发布。'),
                      if (items.any(plazaEntryNeedsOnlineEnrichment))
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: OutlinedButton.icon(
                              onPressed:
                                  enriching || busy ? null : enrichMissing,
                              icon: enriching
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2),
                                    )
                                  : const Icon(Icons.sync_rounded, size: 16),
                              label: Text(enriching ? '正在补全…' : '补全在线信息'),
                            ),
                          ),
                        ),
                    ]),
              )),
        ));
  }
}
