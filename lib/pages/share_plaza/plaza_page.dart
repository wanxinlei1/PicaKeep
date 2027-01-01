import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'plaza_account.dart';
import 'plaza_api.dart';
import 'plaza_detail.dart';
import 'plaza_drafts.dart';
import 'plaza_editor.dart';
import 'plaza_feed.dart';
import 'plaza_inbox.dart';
import 'plaza_preferences.dart';
import 'plaza_shared.dart';
import 'plaza_store.dart';

class PlazaPage extends StatefulWidget {
  const PlazaPage({super.key});
  @override
  State<PlazaPage> createState() => _PlazaState();
}

class _PlazaState extends State<PlazaPage> {
  final api = PlazaApi.instance;
  String tier = 'all_age';
  final _shelves = <String, PlazaShelfState>{};
  String get activeTier => plazaAdultEnabled ? tier : 'all_age';
  final _scaffold = GlobalKey<ScaffoldState>();
  int unread = 0, pendingReports = 0;
  String? account;

  @override
  void initState() {
    super.initState();
    ComicSource.availabilityChanges.addListener(_sources);
    api.addListener(_changed);
    PlazaPreferences.instance.load();
    _changed();
  }

  @override
  void dispose() {
    ComicSource.availabilityChanges.removeListener(_sources);
    api.removeListener(_changed);
    super.dispose();
  }

  void _sources() {
    if (mounted) {
      setState(() {
        tier = activeTier;
      });
    }
  }

  void _changed() {
    if (!mounted) return;
    setState(() {
      account = api.user?['id'];
      if (account == null) {
        unread = 0;
        pendingReports = 0;
      }
    });
    if (account != null) _checkUnread();
  }

  Future<void> _checkUnread() async {
    final signed = account;
    try {
      final shelf = activeTier;
      final me = await api.request('/me', query: {'tier': shelf});
      if (!mounted || shelf != activeTier) return;
      if (mounted && api.user?['id'] == signed) {
        setState(() {
          unread = me['unread'] ?? 0;
          pendingReports = me['pendingReports'] ?? 0;
        });
      }
    } catch (_) {/* 断网仍可浏览已有缓存，账号页单独提示登录状态。 */}
  }

  Future<void> _open(String kind, String title) async {
    _scaffold.currentState?.closeDrawer();
    if (kind == 'account') {
      await showPlazaAccount(context);
      return;
    }
    if (kind == 'new') {
      await openPlazaEditor(context);
      return;
    }
    if (kind == 'drafts') {
      await Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => const PlazaDrafts()));
      return;
    }
    String? query;
    if (kind == 'search') {
      query = await plazaInput(context, '搜索清单、作者、标签或清单编号');
      if (!mounted || query == null || query.isEmpty) return;
      title = query;
    } else if (!api.signedIn) {
      await showPlazaAccount(context);
      if (!mounted || !api.signedIn) return;
    }
    final shelf = activeTier;
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (c) {
      final usePrivate = const {'mine', 'admin', 'notifications'}.contains(kind);
      void detail(String id) =>
          openPlazaDetail(c, id, shelf, privateDetail: usePrivate);
      if (['admin', 'notifications', 'proposals'].contains(kind)) {
        return PlazaInbox(tier: shelf, section: kind, onOpen: detail);
      }
      return Scaffold(
          appBar: AppBar(title: Text(title)),
          body: PlazaFeed(
              tier: shelf,
              kind: query == null ? kind : null,
              query: query ?? '',
              onOpen: detail));
    }));
    if (mounted && api.signedIn) _checkUnread();
  }

  Widget _menu() {
    final PlazaJson? user = api.user;
    Widget link(String id, IconData icon, String title) => ListTile(
        leading: Icon(icon),
        title: Text(title),
        onTap: () => _open(id, title),
        trailing: id == 'notifications' && unread > 0
            ? Badge.count(count: unread)
            : id == 'admin' && pendingReports > 0
                ? Badge.count(count: pendingReports)
                : null);
    return Drawer(
        child: SafeArea(
            child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 12),
                children: [
          ListTile(
              title:
                  Text('广场', style: Theme.of(context).textTheme.headlineSmall),
              trailing: IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => _scaffold.currentState?.closeDrawer())),
          ListTile(
              leading: PlazaAvatar(url: user?['avatarUrl'] as String?),
              title:
                  Text(user?['displayName'] ?? user?['login'] ?? '登录 GitHub'),
              subtitle: Text(user == null
                  ? '登录后可发布与协作'
                  : 'GitHub ID · ${user['id']}${user['isAdmin'] == true ? " · 管理员" : ""}'),
              onTap: () => _open('account', '广场账号')),
          if (user != null)
            Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text('今日还可提交 ${api.remaining ?? "—"} 份')),
          const Divider(),
          link('new', Icons.add, '新建清单'),
          link('drafts', Icons.edit_note, '本地草稿'),
          link('mine', Icons.collections_bookmark_outlined, '我的清单'),
          link('saved', Icons.bookmark_outline, '收藏的清单'),
          link('recent', Icons.history, '最近看过'),
          const Divider(),
          link('notifications', Icons.notifications_outlined, '通知'),
          link('proposals', Icons.people_outline, '协作审批'),
          if (user?['isAdmin'] == true)
            link('admin', Icons.shield_outlined, '管理与整改'),
        ])));
  }

  @override
  Widget build(BuildContext context) {
    final shelf = activeTier;
    return Scaffold(
        key: _scaffold,
        drawer: _menu(),
        appBar: AppBar(
          leading: IconButton(
              tooltip: '广场菜单',
              onPressed: () => _scaffold.currentState?.openDrawer(),
              icon: Badge(
                  isLabelVisible: unread > 0, child: const Icon(Icons.menu))),
          centerTitle: true,
          title: plazaAdultEnabled
              ? ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 300),
                  child: PlazaTier(shelf, (v) {
                    setState(() {
                      tier = v;
                      pendingReports = 0;
                    });
                    if (api.signedIn) _checkUnread();
                  }))
              : const Text('全年龄'),
          actions: [
            IconButton(
                tooltip: '搜索广场',
                onPressed: () => _open('search', '搜索'),
                icon: const Icon(Icons.search))
          ],
        ),
        body: PlazaFeed(
            key: ValueKey((api.endpoint, shelf)),
            tier: shelf,
            shelf: _shelves.putIfAbsent(shelf, PlazaShelfState.new),
            onOpen: (id) => openPlazaDetail(context, id, shelf)),
        floatingActionButton: FloatingActionButton(
            heroTag: null,
            tooltip: '本地草稿',
            onPressed: () => _open('drafts', '本地草稿'),
            child: const Icon(Icons.edit_note)));
  }
}
