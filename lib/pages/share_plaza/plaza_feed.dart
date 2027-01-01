import 'package:flutter/material.dart';
import 'plaza_api.dart';
import 'plaza_discovery.dart';
import 'plaza_shared.dart';
import 'plaza_store.dart';

/// 每档各持有一份。离开档位后释放组件，不在后台构建另一档封面。
class PlazaShelfState {
  List<PlazaJson> lists = [];
  String section = 'hot', sort = 'latest';
  String? cursor, tag, event, artist;
  double offset = 0;
  int loadedAt = 0;
  int revision = -1;
}

/// 查询条件、分页与滚动位置按档位隔离。用户主动换档时只构建当前档。
class PlazaFeed extends StatefulWidget {
  const PlazaFeed(
      {super.key,
      required this.tier,
      required this.onOpen,
      this.shelf,
      this.kind,
      this.authorId,
      this.query = ''});
  final PlazaShelfState? shelf;
  final String tier, query;
  final String? kind, authorId;
  final ValueChanged<String> onOpen;

  @override
  State<PlazaFeed> createState() => _PlazaFeedState();
}

class _PlazaFeedState extends State<PlazaFeed> with WidgetsBindingObserver {
  final api = PlazaApi.instance;
  List<PlazaJson> lists = [];
  String section = 'hot', sort = 'latest';
  String? cursor, tag, event, artist, error;
  int request = 0;
  int _seenRevision = 0;
  Object? _seenAccount;
  bool loading = false;
  late final ScrollController scroll;
  static const sections = {
    'hot': '热门',
    'comiket': 'Comiket',
    'artist': '画师',
    'category': '分类',
    'public': '公共'
  };
  static const sorts = {
    'latest': '最新',
    'hot': '热门',
    'month': '月榜',
    'random': '随机'
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _seenRevision = api.revision;
    _seenAccount = api.user?['id'];
    api.addListener(reload);
    final shelf = widget.shelf;
    scroll = ScrollController(
        initialScrollOffset: shelf?.offset ?? 0, keepScrollOffset: false);
    if (shelf != null) {
      section = shelf.section;
      sort = shelf.sort;
      event = shelf.event;
      tag = shelf.tag;
      artist = shelf.artist;
      if (shelf.revision == api.revision && shelf.lists.isNotEmpty) {
        lists = shelf.lists;
        cursor = shelf.cursor;
        if (DateTime.now().millisecondsSinceEpoch - shelf.loadedAt < 300000) {
          return;
        }
      }
    }
    load();
  }

  @override
  void deactivate() {
    final shelf = widget.shelf;
    if (shelf != null) {
      if (scroll.hasClients) shelf.offset = scroll.offset;
      shelf.section = section;
      shelf.sort = sort;
      shelf.event = event;
      shelf.artist = artist;
      shelf.tag = tag;
      shelf.cursor = cursor;
      shelf.lists = lists;
    }
    super.deactivate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    api.removeListener(reload);
    scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        ModalRoute.of(context)?.isCurrent == true &&
        TickerMode.valuesOf(context).enabled &&
        !loading &&
        lists.length <= 20) {
      load();
    }
  }

  void reload() {
    if (!mounted || (widget.tier == "r18" && !plazaAdultEnabled)) return;
    final account = api.user?['id'];
    final revisionChanged = api.revision != _seenRevision;
    final accountChanged = widget.kind != null && account != _seenAccount;
    if (!revisionChanged && !accountChanged) return;
    _seenRevision = api.revision;
    _seenAccount = account;
    lists = [];
    cursor = null;
    load(refresh: true);
  }

  void reset() {
    if (scroll.hasClients) scroll.jumpTo(0);
    lists = [];
    cursor = null;
    load();
  }

  Future<void> load({bool more = false, bool refresh = false}) async {
    final token = ++request;
    setState(() {
      loading = true;
      error = null;
    });
    final query = <String, String>{
      'tier': widget.tier,
      'section': section,
      'sort': sort,
      if (widget.query.isNotEmpty) 'q': widget.query,
      if (widget.kind != null) 'kind': widget.kind!,
      if (widget.authorId != null) 'authorId': widget.authorId!,
      if (more && cursor != null) 'cursor': cursor!,
      if (tag != null) 'tag': tag!,
      if (event != null) 'comiket': event!,
      if (artist != null) 'artist': artist!,
    };
    final before = more ? lists : <PlazaJson>[];
    void show(PlazaJson response) {
      if (!mounted || token != request) return;
      widget.shelf?.revision = api.revision;
      widget.shelf?.loadedAt = DateTime.now().millisecondsSinceEpoch;
      final rows = plazaRows(response['lists']);
      setState(() {
        lists = {
          for (final d in [...before, ...rows]) d['id']: d
        }.values.toList();
        cursor = response['nextCursor'];
      });
    }

    try {
      show(widget.kind == null
          ? await api.public('/lists', query, cached: show, refresh: refresh)
          : await api.request('/me/lists', query: query));
    } catch (e) {
      if (mounted && token == request) setState(() => error = plazaFailure(e));
    } finally {
      if (mounted && token == request) setState(() => loading = false);
    }
  }

  Future<void> filter() async {
    String? value;
    if (section == 'category') {
      final options = {
        ...plazaCategoryGroups().map((t) => t.name),
        for (final d in lists) ...plazaStrings(d['themeTags'])
      };
      value = await showModalBottomSheet<String>(
          context: context,
          showDragHandle: true,
          builder: (c) => SafeArea(
              child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
                  child: Wrap(spacing: 6, children: [
                    ActionChip(
                        label: const Text('全部主题'),
                        onPressed: () => Navigator.pop(c, '')),
                    for (final s in options)
                      ChoiceChip(
                          label: Text(s),
                          selected: tag == s,
                          onSelected: (_) => Navigator.pop(c, s)),
                  ]))));
    } else {
      value = await plazaInput(
          context, section == 'artist' ? '画师名（留空清除）' : '场次 1–300（留空清除）',
          initial: artist ?? event ?? '');
    }
    if (value == null || !mounted) return;
    final selected = value.isEmpty ? null : value;
    switch (section) {
      case 'category':
        tag = selected;
      case 'artist':
        artist = selected;
      case 'comiket':
        final n = int.tryParse(value);
        if (selected != null && (n == null || n < 1 || n > 300)) {
          plazaMessage(context, '请输入 1 至 300 的场次编号');
          return;
        }
        event = selected;
    }
    reset();
  }

  Widget discovery(BuildContext context) {
    return Column(children: [
      SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final pair in sections.entries)
              Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                      label: Text(pair.value),
                      selected: section == pair.key,
                      showCheckmark: false,
                      onSelected: (_) {
                        section = pair.key;
                        tag = null;
                        event = null;
                        artist = null;
                        reset();
                      })),
          ])),
      Row(children: [
        if (section == 'public')
          const Flexible(child: Text('公共 + 半公共'))
        else if (section != 'hot')
          Expanded(
              child: Align(
                  alignment: Alignment.centerLeft,
                  child: ActionChip(
                      label: Text(
                          tag ??
                              event ??
                              artist ??
                              switch (section) {
                                'category' => '主题标签',
                                'artist' => '输入画师名',
                                _ => '场次'
                              },
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                      avatar: const Icon(Icons.tune),
                      onPressed: filter)))
        else
          Expanded(
              child:
                  Text('发现清单', style: Theme.of(context).textTheme.titleMedium)),
        if (section == 'public') const Spacer(),
        DropdownButton<String>(
            value: sort,
            underline: const SizedBox.shrink(),
            items: [
              for (final pair in sorts.entries)
                DropdownMenuItem(value: pair.key, child: Text(pair.value))
            ],
            onChanged: (v) {
              if (v != null) {
                sort = v;
                reset();
              }
            }),
      ]),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return RefreshIndicator(
        onRefresh: () => load(refresh: true),
        child: CustomScrollView(
            key: PageStorageKey(
                (widget.tier, widget.query, widget.kind, widget.authorId)),
            controller: scroll,
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              if (widget.kind == null && widget.authorId == null)
                SliverFloatingHeader(
                    animationStyle: MediaQuery.disableAnimationsOf(context)
                        ? AnimationStyle.noAnimation
                        : const AnimationStyle(
                            duration: Duration(milliseconds: 180),
                            reverseDuration: Duration(milliseconds: 180),
                            curve: Curves.easeOutCubic,
                            reverseCurve: Curves.easeOutCubic),
                    child: ColoredBox(
                        color: Theme.of(context).scaffoldBackgroundColor,
                        child: Padding(
                            padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
                            child: discovery(context)))),
              SliverPadding(
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 106),
                  sliver: SliverList.builder(
                      itemCount: lists.length + 2,
                      itemBuilder: (context, i) {
                        if (i == 0) {
                          return Column(children: [
                            if (error != null)
                              ListTile(
                                  leading: const Icon(Icons.cloud_off_outlined),
                                  title: Text(error!),
                                  subtitle: lists.isEmpty
                                      ? null
                                      : const Text('正在显示本地缓存，内容可能已过期'),
                                  trailing: TextButton(
                                      onPressed: () => load(refresh: true),
                                      child: const Text('重试'))),
                          ]);
                        }
                        if (i == lists.length + 1) {
                          return Center(
                              child: Padding(
                                  padding: const EdgeInsets.all(20),
                                  child: loading
                                      ? const CircularProgressIndicator()
                                      : cursor != null
                                          ? TextButton(
                                              onPressed: () => load(more: true),
                                              child: const Text('加载更多'))
                                          : Text(lists.isEmpty && error == null
                                              ? '暂无符合条件的清单'
                                              : '')));
                        }
                        final d = lists[i - 1];
                        final author = d['author'] as PlazaJson;
                        return Card(
                            elevation: 0,
                            clipBehavior: Clip.antiAlias,
                            color: colors.surfaceContainerLow,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(18)),
                            margin: const EdgeInsets.only(bottom: 12),
                            child: InkWell(
                                onTap: () => widget.onOpen(d['id']),
                                child: Padding(
                                    padding: const EdgeInsets.all(14),
                                    child: Row(children: [
                                      PlazaCover(d['coverRef'], width: 76),
                                      const SizedBox(width: 14),
                                      Expanded(
                                          child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                            Text(
                                                [
                                                  if (d['status'] == 'hidden')
                                                    '不显示',
                                                  if (d['pinned'] == true) '置顶',
                                                  if (d['recommended'] == true)
                                                    '推荐',
                                                  author['displayName'] ??
                                                      author['login']
                                                ].join(' · '),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                    color: colors.primary,
                                                    fontSize: 12)),
                                            const SizedBox(height: 4),
                                            Text(d['title'],
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .titleMedium,
                                                maxLines: 2,
                                                overflow:
                                                    TextOverflow.ellipsis),
                                            if ((d['description'] ?? '')
                                                .isNotEmpty)
                                              Text(d['description'],
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis),
                                            const SizedBox(height: 8),
                                            Text(
                                                [
                                                  '${d['totalCount']} 部',
                                                  '♡ ${d['likes']}',
                                                  ...plazaStrings(
                                                          d['themeTags'])
                                                      .take(3)
                                                ].join('  ·  '),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .bodySmall),
                                          ])),
                                    ]))));
                      })),
            ]));
  }
}
