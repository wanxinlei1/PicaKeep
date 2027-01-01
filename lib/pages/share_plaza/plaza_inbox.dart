import 'package:flutter/material.dart';

import 'plaza_account.dart';
import 'plaza_api.dart';
import 'plaza_shared.dart';
import 'plaza_store.dart';

/// 服务端核验管理员身份并记审计。提交失败时保留理由，避免用户重新输入。
Future<void> moderatePlazaList(BuildContext context, PlazaJson list) =>
    _moderate(context, PlazaApi.instance, list);

@visibleForTesting
Future<void> moderatePlazaListWithApi(
        BuildContext context, PlazaApi api, PlazaJson list,
        {String? reportId}) =>
    _moderate(context, api, list, reportId: reportId);

Future<void> _moderate(BuildContext context, PlazaApi api, PlazaJson list,
    {String? reportId}) async {
  if (api.user?['isAdmin'] != true) {
    plazaMessage(context, '没有管理员权限');
    return;
  }
  final account = api.user?['id'];
  final origin = api.endpoint;
  final hidden = list['status'] == 'hidden';
  var action = hidden ? 'restore' : 'notice';
  bool pinned = list['pinned'] == true;
  bool recommended = list['recommended'] == true;
  var reason = '';
  var busy = false;
  String? error;

  final saved = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialog) => StatefulBuilder(builder: (c, setState) {
      final dismiss = action == 'dismiss';
      Future<void> submit() async {
        if (busy) return;
        if (reason.trim().isEmpty) {
          setState(() => error = '请填写处理理由');
          return;
        }
        if (api.endpoint != origin || account != api.user?['id']) {
          setState(() => error = '账号或服务已更改，请重新进入');
          return;
        }
        setState(() => busy = true);
        try {
          await api.request('/admin/lists/${plazaPath(list['id'])}',
              method: 'POST',
              body: {
                'reason': reason.trim(), 'action': action,
                if (dismiss) 'reportId': reportId,
                // 从举报记录打开时，保留服务端已有的置顶和推荐设置。
                if (!dismiss && reportId == null) ...{
                  'pinned': pinned,
                  'recommended': recommended
                },
              });
          api.changed();
          if (dialog.mounted) Navigator.pop(dialog, true);
        } catch (e) {
          if (c.mounted) {
            setState(() {
              busy = false;
              error = plazaFailure(e);
            });
          }
        }
      }

      return PopScope(
          canPop: !busy,
          child: AlertDialog(
            title: Text(reportId == null ? '清单整改' : '处理举报'),
            scrollable: true,
            content: SizedBox(
                width: 380,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(list['title'] ?? '',
                        style: Theme.of(c).textTheme.titleMedium),
                    const SizedBox(height: 12),
                    Wrap(spacing: 8, runSpacing: 4, children: [
                      for (final option in (hidden
                              ? const {'restore': '恢复显示'}
                              : {
                                  'notice': '要求整改',
                                  'hide': '不显示',
                                  if (reportId == null) 'feature': '置顶/推荐',
                                  if (reportId != null) 'dismiss': '忽略举报'
                                })
                          .entries)
                        ChoiceChip(
                            label: Text(option.value),
                            selected: action == option.key,
                            onSelected: busy
                                ? null
                                : (_) => setState(() => action = option.key)),
                    ]),
                    if (reportId == null) ...[
                      SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('置顶'),
                          value: pinned,
                          onChanged:
                              busy ? null : (v) => setState(() => pinned = v)),
                      SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('推荐'),
                          value: recommended,
                          onChanged: busy
                              ? null
                              : (v) => setState(() => recommended = v)),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                        enabled: !busy,
                        minLines: 2,
                        maxLines: 5,
                        maxLength: 500,
                        decoration: const InputDecoration(
                            labelText: '处理理由', border: OutlineInputBorder()),
                        onChanged: (s) => reason = s),
                    if (error != null)
                      Text(error!,
                          style:
                              TextStyle(color: Theme.of(c).colorScheme.error)),
                  ],
                )),
            actions: [
              TextButton(
                  onPressed: busy ? null : () => Navigator.pop(dialog),
                  child: const Text('取消')),
              FilledButton(
                  onPressed: busy ? null : submit,
                  child: Text(busy
                      ? '提交中'
                      : switch (action) {
                          'restore' => '确认恢复显示',
                          'hide' => '确认设为不显示',
                          'dismiss' => '确认忽略',
                          'feature' => '保存置顶/推荐',
                          _ => '发出整改通知',
                        })),
            ],
          ));
    }),
  );
  if (saved == true && context.mounted) plazaMessage(context, '处理结果已保存');
}

/// 仅展示服务端按账号和档位返回的数据，切换账号时不复用之前的收件箱。
class PlazaInbox extends StatefulWidget {
  const PlazaInbox(
      {super.key,
      required this.tier,
      required this.section,
      required this.onOpen,
      this.api})
      : assert(section == 'admin' ||
            section == 'notifications' ||
            section == 'proposals');
  final String tier, section;
  final ValueChanged<String> onOpen;
  final PlazaApi? api;
  @override
  State<PlazaInbox> createState() => _PlazaInboxState();
}

class _PlazaInboxState extends State<PlazaInbox> {
  PlazaApi get api => widget.api ?? PlazaApi.instance;
  late Future<PlazaJson> content;
  late (String, Object?) identity;
  bool busy = false;
  (String, Object?) get current => (api.endpoint, api.user?['id']);

  @override
  void initState() {
    super.initState();
    identity = current;
    content = load();
    api.addListener(onSession);
  }

  @override
  void didUpdateWidget(covariant PlazaInbox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api) {
      (oldWidget.api ?? PlazaApi.instance).removeListener(onSession);
      api.addListener(onSession);
    }
    if (oldWidget.tier != widget.tier ||
        oldWidget.section != widget.section ||
        oldWidget.api != widget.api) {
      identity = current;
      content = load();
    }
  }

  @override
  void dispose() {
    api.removeListener(onSession);
    super.dispose();
  }

  void onSession() {
    if (identity == current) return;
    identity = current;
    setState(() {
      content = load();
    });
  }

  Future<PlazaJson> load() {
    if (!api.signedIn ||
        (widget.section == 'admin' && api.user?['isAdmin'] != true)) {
      return Future.value(<String, dynamic>{});
    }
    return api.request(
        switch (widget.section) {
          'admin' => '/admin/reports',
          'proposals' => '/me/proposals',
          _ => '/me/notifications',
        },
        query: {'tier': widget.tier});
  }

  Future<void> refresh() async {
    if (!mounted) return;
    setState(() {
      content = load();
    });
    try {
      await content;
    } catch (_) {/* FutureBuilder 显示可重试的错误。 */}
  }

  Future<void> run(Future<void> Function() operation) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await operation();
    } catch (e) {
      if (mounted) plazaMessage(context, plazaFailure(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> read([PlazaJson? note]) async {
    if (note == null || note['read'] != true) {
      await api.request('/me/notifications/read',
          method: 'POST', body: {if (note != null) 'id': note['id']});
      await refresh();
    }
    if (!mounted || note == null) return;
    if (note['kind'] == 'approval' && note['proposalId'] != null) {
      await Navigator.push(
          context,
          MaterialPageRoute<void>(
              builder: (_) => PlazaInbox(
                  section: 'proposals',
                  tier: widget.tier,
                  onOpen: widget.onOpen,
                  api: api)));
      await refresh();
    } else if (note['listId'] != null) {
      widget.onOpen(note['listId']);
    }
  }

  Future<void> decide(PlazaJson proposal, String action, String label) async {
    final previous = current;
    final confirmed = await plazaConfirm(context, '$label这次修改？',
        action == 'approve' ? '确认后将替换线上清单，扣除提交者一次发布额度。' : '清单内容保持不变，不扣发布额度。',
        confirm: label);
    if (!confirmed || !mounted || previous != current) return;
    await api.request('/proposals/${plazaPath(proposal['id'])}/$action',
        method: 'POST');
    if (action == 'approve') api.changed();
    await refresh();
  }

  String timestamp(PlazaJson data) {
    final time = DateTime.fromMillisecondsSinceEpoch(data['createdAt'] as int);
    return time.toLocal().toString().substring(0, 16);
  }

  Widget notification(PlazaJson note) {
    final unread = note['read'] != true;
    return ListTile(
      leading: Badge(
          isLabelVisible: unread,
          child: Icon(switch (note['kind']) {
            'approval' => Icons.pending_actions_outlined,
            'moderation' => Icons.policy_outlined,
            'update' => Icons.edit_note_outlined,
            _ => Icons.notifications_outlined,
          })),
      title: Text(note['message'],
          style: TextStyle(fontWeight: unread ? FontWeight.w600 : null)),
      subtitle: Text(timestamp(note)),
      trailing: note['listId'] == null ? null : const Icon(Icons.chevron_right),
      onTap: busy ? null : () => run(() => read(note)),
    );
  }

  Widget proposal(PlazaJson item) {
    final list = item['list'] as PlazaJson;
    final owner = item['authorId'] == api.user?['id'];
    final entries = plazaRows(list['items']);
    final partial = list['listType'] == 2 && widget.tier != 'r18';
    final labels = [
      ...plazaStrings(list['themeTags']),
      ...plazaStrings(list['descriptionTags'])
    ];
    Widget action(String name, String label,
            {bool disabled = false}) =>
        TextButton(
            onPressed: busy || disabled
                ? null
                : () => run(() => decide(item, name, label)),
            child: Text(label));
    return Card(
      child: ExpansionTile(
        title: Text(list['title']),
        subtitle: Text('${owner ? "待你确认" : "等待作者确认"} · ${timestamp(item)}'),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        children: [
          Text(
              '基础版本 ${item['expectedVersion']} · 提交者 ID ${item['submitterId']}'),
          if ((list['description'] ?? '').isNotEmpty) Text(list['description']),
          if (labels.isNotEmpty) Text(labels.join(' · ')),
          if (list['comiket'] != null) Text('Comiket C${list['comiket']}'),
          if (partial) const Text('当前只展示全年龄作品。请切换到 R18 查看完整修改后再通过。'),
          for (final entry in entries)
            ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(entry['title']),
                subtitle: Text([
                  entry['author'],
                  entry['sourceKey'],
                  ...plazaStrings(entry['userTags']),
                  entry['userNote']
                ].whereType<String>().where((v) => v.isNotEmpty).join(' · '))),
          Wrap(alignment: WrapAlignment.end, children: [
            TextButton(
                onPressed: () => widget.onOpen(item['listId']),
                child: const Text('查看线上清单')),
            if (owner) ...[
              action('reject', '拒绝'),
              action('approve', '通过', disabled: partial)
            ] else
              action('withdraw', '撤回'),
          ]),
        ],
      ),
    );
  }

  Widget manage(PlazaJson item, {required bool hidden}) {
    final listId = hidden ? item['id'] : item['listId'];
    return Card(
        child: ListTile(
      leading:
          Icon(hidden ? Icons.visibility_off_outlined : Icons.flag_outlined),
      title: Text(item['title']),
      subtitle: Text(hidden ? '不显示' : '${item['reason']}\n${timestamp(item)}'),
      onTap: () => widget.onOpen(listId),
      trailing: TextButton(
          onPressed: busy
              ? null
              : () => run(() async {
                    await _moderate(context, api, {...item, 'id': listId},
                        reportId: hidden ? null : item['id']);
                    await refresh();
                  }),
          child: Text(hidden ? '恢复' : '处理')),
    ));
  }

  Widget body(PlazaJson data) {
    final admin = widget.section == 'admin';
    final hidden = plazaRows(data['hidden']);
    final rows = plazaRows(data[admin ? 'reports' : widget.section]);
    final empty = rows.isEmpty && hidden.isEmpty;
    return RefreshIndicator(
        onRefresh: refresh,
        child: ListView.builder(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
          physics: const AlwaysScrollableScrollPhysics(),
          itemCount: empty ? 1 : rows.length + hidden.length,
          itemBuilder: (_, i) {
            if (empty) {
              return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 96),
                  child: Center(
                      child: Text(switch (widget.section) {
                    'admin' => '暂无待处理举报或已隐藏清单',
                    'proposals' => '暂无待确认的协作修改',
                    _ => '暂无通知',
                  })));
            }
            if (i >= rows.length) {
              return manage(hidden[i - rows.length], hidden: true);
            }
            return switch (widget.section) {
              'admin' => manage(rows[i], hidden: false),
              'proposals' => proposal(rows[i]),
              _ => notification(rows[i]),
            };
          },
        ));
  }

  @override
  Widget build(BuildContext context) {
    final label = switch (widget.section) {
      'admin' => '广场管理',
      'proposals' => '协作审批',
      _ => '通知',
    };
    return FutureBuilder<PlazaJson>(
        future: content,
        builder: (context, snapshot) {
          final loading = snapshot.connectionState != ConnectionState.done;
          final data = loading ? null : snapshot.data;
          return Scaffold(
            appBar: AppBar(title: Text(label), actions: [
              if (widget.section == 'notifications' &&
                  (data?['unread'] ?? 0) > 0)
                TextButton(
                    onPressed: busy ? null : () => run(read),
                    child: const Text('全部已读')),
              IconButton(
                  tooltip: '刷新',
                  icon: const Icon(Icons.refresh),
                  onPressed: busy || loading ? null : refresh),
            ]),
            body: SafeArea(
                child: !api.signedIn
                    ? Center(
                        child: FilledButton(
                            onPressed: () => showPlazaAccount(context),
                            child: const Text('登录 GitHub')))
                    : widget.section == 'admin' && api.user?['isAdmin'] != true
                        ? const Center(child: Text('没有管理员权限'))
                        : loading
                            ? const Center(child: CircularProgressIndicator())
                            : snapshot.hasError
                                ? Center(
                                    child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                        Text(plazaFailure(snapshot.error!)),
                                        TextButton(
                                            onPressed: refresh,
                                            child: const Text('重试')),
                                      ]))
                                : body(data!)),
          );
        });
  }
}
