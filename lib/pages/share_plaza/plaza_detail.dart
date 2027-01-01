import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'plaza_api.dart';
import 'plaza_account.dart';
import 'plaza_editor.dart';
import 'plaza_inbox.dart';
import 'plaza_shared.dart';
import 'plaza_store.dart';
import 'plaza_feed.dart';

void openPlazaDetail(BuildContext context, String id, String tier,
    {bool privateDetail = false}) {
  Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) =>
          PlazaDetail(id: id, tier: tier, privateDetail: privateDetail)));
}

class PlazaDetail extends StatefulWidget {
  const PlazaDetail(
      {required this.id,
      required this.tier,
      this.privateDetail = false,
      super.key});
  final String id, tier;
  final bool privateDetail;
  @override
  State<PlazaDetail> createState() => _DetailState();
}

class _DetailState extends State<PlazaDetail> {
  final api = PlazaApi.instance;
  PlazaJson? data;
  String? error;
  bool busy = false, liked = false, saved = false;
  int request = 0;
  String get path => '/lists/${plazaPath(widget.id)}';
  Map<String, String> get tier => {'tier': widget.tier};
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load({bool refresh = false}) async {
    final ticket = ++request;
    void display(PlazaJson d) {
      if (mounted && ticket == request) {
        setState(() {
          data = d;
          error = null;
        });
      }
    }

    try {
      final detail = widget.privateDetail && api.signedIn
          ? await api.request('/me$path', query: tier)
          : await api.public(path, tier, refresh: refresh, cached: display);
      display(detail);
      if (!mounted || ticket != request || !api.signedIn) return;
      if (detail['status'] == 'hidden') return;
      final state = await api.request('/me$path/state', query: tier);
      if (!mounted || ticket != request) return;
      setState(() {
        liked = state['liked'] == true;
        saved = state['saved'] == true;
      });
      if (!refresh) {
        await api.request('$path/recent',
            method: 'PUT', query: tier, body: {'value': true});
      }
    } catch (e) {
      if (mounted && ticket == request) {
        setState(() {
          if (e is PlazaError && e.status == 404) data = null;
          error = plazaFailure(e);
        });
      }
    }
  }

  Future<void> act(String action) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      if (!api.signedIn) {
        await showPlazaAccount(context);
        if (!mounted || !api.signedIn) return;
        await load();
      }
      if (!mounted || data == null) return;
      switch (action) {
        case 'like':
        case 'save':
          final isLike = action == 'like';
          final next = !(isLike ? liked : saved);
          await api.request('$path/$action',
              method: 'PUT', query: tier, body: {'value': next});
          if (!mounted) return;
          setState(() {
            if (isLike) {
              liked = next;
              data = {...data!, 'likes': data!['likes'] + (next ? 1 : -1)};
            } else {
              saved = next;
            }
          });
          api.changed();
        case 'edit':
          if (widget.tier != 'r18' && data!['listType'] == 2) {
            plazaMessage(context, '当前仅显示部分作品，请切换到完整档位后再编辑');
            return;
          }
          await openPlazaEditor(context, published: data!);
          if (mounted) await load(refresh: true);
        case 'report':
          final reason = await plazaInput(context, '举报理由', limit: 500);
          if (reason == null || reason.isEmpty) return;
          await api.request('$path/report',
              method: 'POST', query: tier, body: {'reason': reason});
          if (mounted) plazaMessage(context, '已提交举报');
        case 'admin':
          await moderatePlazaList(context, data!);
          if (mounted) await load(refresh: true);
        case 'delete':
          if (!await plazaConfirm(context, '删除线上清单？', '不会删除本机草稿。',
              confirm: '删除')) {
            return;
          }
          await api.request(path, method: 'DELETE');
          api.changed();
          if (mounted) Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) plazaMessage(context, plazaFailure(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void author(PlazaJson user) {
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (c) => Scaffold(
            appBar: AppBar(title: Text(user['displayName'] ?? user['login'])),
            body: PlazaFeed(
                tier: widget.tier,
                authorId: user['id'],
                onOpen: (id) => openPlazaDetail(c, id, widget.tier)))));
  }

  @override
  Widget build(BuildContext context) {
    final d = data;
    final owner = api.user?['id'] == d?['author']?['id'];
    final admin = api.user?['isAdmin'] == true;
    final hidden = d?['status'] == 'hidden';
    final entries = plazaRows(d?['items']);
    return Scaffold(
        appBar: AppBar(title: const Text('清单详情'), actions: [
          IconButton(
              tooltip: '复制清单编号',
              onPressed: () {
                Clipboard.setData(ClipboardData(text: widget.id));
                plazaMessage(context, '已复制清单编号，可在广场搜索');
              },
              icon: const Icon(Icons.share_outlined)),
          if (d != null && (!hidden || admin || owner))
            PopupMenuButton<String>(
                enabled: !busy,
                onSelected: act,
                itemBuilder: (_) => [
                      if (!owner && !hidden)
                        const PopupMenuItem(value: 'report', child: Text('举报')),
                      if (admin)
                        const PopupMenuItem(
                            value: 'admin', child: Text('管理与整改')),
                      if (owner)
                        const PopupMenuItem(
                            value: 'delete', child: Text('删除线上清单')),
                    ]),
        ]),
        body: RefreshIndicator(
            onRefresh: () => load(refresh: true),
            child: ListView.builder(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 64),
                itemCount: entries.length + 1,
                itemBuilder: (c, i) {
                  if (i > 0) return PlazaEntryTile(entries[i - 1]);
                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (error != null)
                          ListTile(
                              title: Text(error!),
                              subtitle:
                                  d == null ? null : const Text('缓存内容可能已过期'),
                              trailing: TextButton(
                                  onPressed: () => load(refresh: true),
                                  child: const Text('重试'))),
                        if (d == null && error == null)
                          const Center(child: CircularProgressIndicator()),
                        if (d != null) ...[
                          if (hidden)
                            Card(
                              color:
                                  Theme.of(context).colorScheme.errorContainer,
                              margin: const EdgeInsets.only(bottom: 10),
                              child: const ListTile(
                                leading: Icon(Icons.visibility_off_outlined),
                                title: Text('此清单当前处于隐藏状态'),
                                subtitle: Text('仅作者与管理员可见，修改完成后可由管理员恢复显示'),
                              ),
                            ),
                          Text(d['title'],
                              style: Theme.of(context).textTheme.headlineSmall),
                          if (d['pinned'] == true ||
                              d['recommended'] == true ||
                              d['comiket'] != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: Wrap(spacing: 6, runSpacing: 4, children: [
                                if (d['pinned'] == true)
                                  const Chip(
                                    label: Text('置顶'),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                if (d['recommended'] == true)
                                  const Chip(
                                    label: Text('推荐'),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                if (d['comiket'] != null)
                                  Chip(
                                    label: Text('Comiket C${d['comiket']}'),
                                    visualDensity: VisualDensity.compact,
                                  ),
                              ]),
                            ),
                          ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: PlazaAvatar(
                                  url: d['author']['avatarUrl'] as String?),
                              title: Text(d['author']['displayName'] ??
                                  d['author']['login']),
                              subtitle: Text('@${d['author']['login']}'),
                              trailing: const Icon(Icons.chevron_right),
                              onTap: () => author(d['author'])),
                          if (d['description'] != '')
                            Text(d['description'] ?? ''),
                          Wrap(spacing: 6, children: [
                            for (final tag in [
                              ...plazaStrings(d['themeTags']),
                              ...plazaStrings(d['descriptionTags'])
                            ])
                              Chip(label: Text(tag))
                          ]),
                          if (owner || (!hidden && d['permission'] != 'private'))
                            ListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(switch (d['permission']) {
                                  'public' => '公共 · 登录后可协作',
                                  'semiPublic' => '半公共 · 修改须经作者确认',
                                  _ => '仅自己可编辑'
                                }),
                                trailing: TextButton(
                                    onPressed: busy ? null : () => act('edit'),
                                    child: const Text('编辑'))),
                          Row(children: [
                            Text('${entries.length} 部作品'),
                            const Spacer(),
                            if (!hidden) ...[
                              TextButton.icon(
                                  onPressed: busy ? null : () => act('like'),
                                  icon: Icon(liked
                                      ? Icons.favorite
                                      : Icons.favorite_border),
                                  label: Text('${d['likes']}')),
                              IconButton(
                                  tooltip: saved ? '取消收藏' : '收藏清单',
                                  onPressed: busy ? null : () => act('save'),
                                  icon: Icon(saved
                                      ? Icons.bookmark
                                      : Icons.bookmark_border)),
                            ],
                          ]),
                          if (busy) const LinearProgressIndicator(),
                        ],
                      ]);
                })));
  }
}
