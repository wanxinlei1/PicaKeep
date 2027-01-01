import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/components/work_cover.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/declarative_identity.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import '../local_comic_detail_page.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import '../favorites/local_favorites.dart';
import 'plaza_store.dart';
import 'tokens.dart';
import 'widgets/plaza_segmented_tabs.dart';

void plazaMessage(BuildContext context, String message) =>
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));

Future<bool> plazaConfirm(BuildContext context, String title, String text,
        {String confirm = '确认'}) async =>
    await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
                title: Text(title),
                content: SingleChildScrollView(child: Text(text)),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: Text(confirm)),
                ])) ??
    false;

Future<String?> plazaInput(BuildContext context, String label,
    {String initial = '', int limit = 120}) async {
  String value = initial;
  return showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
            title: Text(label),
            content: TextFormField(
                initialValue: initial,
                autofocus: true,
                onChanged: (v) => value = v,
                maxLength: limit,
                maxLines: limit > 120 ? 4 : 1),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c), child: const Text('取消')),
              FilledButton(
                  onPressed: () => Navigator.pop(c, value.trim()),
                  child: const Text('确定')),
            ],
          ));
}

class PlazaTier extends StatelessWidget {
  const PlazaTier(this.tier, this.onChanged, {super.key});
  final String tier;
  final ValueChanged<String>? onChanged;
  @override
  Widget build(BuildContext context) {
    final colors = PlazaTierColors.of(context);
    return PlazaSegmentedTabs<String>(
        selected: tier,
        onChanged: onChanged,
        enabled: onChanged != null,
        semanticGroupLabel: '内容分级',
        segments: [
          PlazaSegment(value: 'all_age', label: '全年龄', tone: colors.allAges),
          PlazaSegment(value: 'r18', label: 'R18', tone: colors.r18),
        ]);
  }
}

String _sourceKey(PlazaJson item) {
  final key = item['sourceKey'];
  if (key is! String) return '';
  return key.trim() == 'Komiic' ? 'komiic' : key.trim();
}

String _onlineCover(String? value) {
  final url = value?.trim() ?? '';
  final uri = Uri.tryParse(url);
  return uri != null &&
          const {'http', 'https'}.contains(uri.scheme) &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? url
      : '';
}

/// 远端只提供来源和裸作品 id。声明式源安装身份必须来自当前本机，
/// JS 源保持注册时的大小写。来源停用、缺失或身份不明时不请求详情。
FavoriteItem? plazaFavorite(PlazaJson value, {String cover = ''}) {
  final key = _sourceKey(value);
  final rawId = value['sourceComicId'];
  if (key.isEmpty || rawId is! String || !hasOnlineIdentity(value)) return null;
  final id = rawId.trim();
  // 拒绝本地引用、路径、二次包装和控制字符。允许合法 EH 链接与 JS 源 URL。
  if (RegExp(
          r'^(?:local_|declarative:|js:|content:|archive:|data:|[a-z]:)|[\\\x00-\x1f\x7f]|(?:^|/)\.\.(?:/|$)',
          caseSensitive: false)
      .hasMatch(id)) {
    return null;
  }
  final source = ComicSource.find(key);
  // 全年龄档允许展示并打开 EH Non-H / Pica 無H內容 等来源；R18 源列表可见性
  // （isListed）不应阻断全年龄广场条目的封面与详情解析，只检查来源存在且已启用。
  if (source == null || !source.isEnabled) return null;
  final type =
      ComicSourceTypeRegistry.builtinTypeOf(SourceTypeDomain.favorite, key);
  final runtime = DeclarativeSources.runtimes[key];
  late final String target;
  if (runtime != null) {
    if (id.contains('/')) return null;
    target = declarativeReference(runtime.installationId, id);
  } else if (isJsSourceKey(key)) {
    if (id.contains('/') && _onlineCover(id).isEmpty) return null;
    target = JsComicIdentity(key, id).target;
  } else if (type != null) {
    final canonical = onlineDetailCanonicalTarget(key, id);
    if (canonical == null) return null;
    final spec = resolveOnlineTargetSpec(canonical, FavoriteType(type));
    if (spec == null || CoverIdentity.fromSource(key, spec.id) == null) {
      return null;
    }
    target = spec.id;
  } else {
    return null;
  }
  return FavoriteItem(
    target: target,
    name: value['title'] ?? '',
    type: FavoriteType(type ?? key.hashCode),
    tags: plazaStrings(value['sourceTags']),
    author: value['author'] ?? '',
    coverPath: _onlineCover(cover),
  );
}

/// 先读本机下载/保留封面和已有的详情缓存，缺图才请求来源。服务端传回的
/// coverPath、图片地址、installationId 以及文件名不参加任何一次查找。
Future<ImageProvider<Object>?> _resolvePlazaCover(PlazaJson item) async {
  final comic = plazaFavorite(item);
  if (comic == null) return null;
  final key = _sourceKey(item);
  final declared = parseDeclarativeReference(comic.target);
  final identity = favoriteCoverOwnerIdentity(comic.type.key, comic.target) ??
      CoverIdentity.fromSource(key, item['sourceComicId']);
  final candidates = comic.candidateDownloadIds();
  Future<ImageProvider<Object>?> resolve(String url) => resolveWorkCover(
        identity: identity,
        candidates: candidates,
        declarativeTarget: declared == null ? null : comic.target,
        fallbackCover: url,
        requestCategory: key == 'pixiv'
            ? CoverOwnerKind.illustrationExplore
            : CoverOwnerKind.comicExplore,
        headersBuilder: (url) => favoriteCoverRequestHeaders(
            declared: declared != null,
            coverIdentity: identity,
            url: url,
            name: comic.name,
            author: comic.author,
            target: comic.target,
            tags: comic.tags),
      );
  final cached = peekOnlineDetailInfo(sourceKey: key, target: comic.target);
  final provider = await resolve(_onlineCover(cached?.coverPath));
  if (provider != null) return provider;
  if (plazaFavorite(item)?.target != comic.target) return null;
  String? url;
  if (declared != null) {
    final runtime = DeclarativeSources.runtimes[key];
    if (runtime == null || runtime.installationId != declared.installationId) {
      return null;
    }
    url = (await runtime.detail(declared.comicId)).cover;
  } else {
    final detail =
        await fetchOnlineDetailInfo(sourceKey: key, target: comic.target);
    url = detail?.coverPath;
  }
  final fallback = _onlineCover(url);
  if (fallback.isEmpty || plazaFavorite(item)?.target != comic.target) {
    return null;
  }
  return resolve(fallback);
}

Future<void> _openPlazaItem(BuildContext context, PlazaJson item) async {
  final comic = plazaFavorite(item);
  if (comic == null) {
    plazaMessage(context, '来源不可用，请检查来源设置');
    return;
  }
  try {
    // Pixiv 继续走原生插画详情会话。其他来源沿用收藏页的本地优先/在线解析，
    // 失败在当前清单显示，不能把提示发到后台的收藏页。
    if (comic.type == FavoriteType.pixiv) {
      await OpenFavoriteComicHelper.open(comic);
      return;
    }
    final target = await OpenFavoriteComicHelper.resolveOpenTarget(comic);
    if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) return;
    switch (target) {
      case FavoriteOpenLocal(:final item):
        await App.pushInner(() => LocalComicDetailPage(comic: item));
      case FavoriteOpenOnline(:final page, :final notice):
        if (notice != null) plazaMessage(context, notice);
        await App.pushInner(() => page);
      case FavoriteOpenUnavailable(:final reason):
        plazaMessage(context, reason);
    }
  } catch (_) {
    if (context.mounted) plazaMessage(context, '无法打开作品，请稍后重试');
  }
}

/// 头像只接受合法 HTTPS 地址，空值或加载失败时静默退回默认图标。
class PlazaAvatar extends StatelessWidget {
  const PlazaAvatar({super.key, this.url, this.radius = 20});
  final String? url;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final safe = _onlineCover(url);
    final size = radius * 2;
    final fallback = CircleAvatar(
      radius: radius,
      child: Icon(Icons.person_outline, size: radius),
    );
    if (safe.isEmpty || !safe.startsWith('https://')) return fallback;
    return ClipOval(
      child: SizedBox(
        width: size,
        height: size,
        child: Image.network(
          safe,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => fallback,
        ),
      ),
    );
  }
}

/// 仅解析当前可见条目的来源引用，服务端不能指定网络图片地址或本地路径。
class PlazaCover extends StatelessWidget {
  const PlazaCover(this.item, {super.key, this.width = 42});
  final PlazaJson? item;
  final double width;
  @override
  Widget build(BuildContext context) {
    final e = item;
    final fallback = ColoredBox(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        child: const Center(child: Icon(Icons.auto_stories_outlined)));
    final comic = e == null ? null : plazaFavorite(e);
    return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          width: width,
          height: width * 4 / 3,
          child: comic == null
              ? fallback
              : WorkCoverBuilder(
                  identity: (e!['sourceKey'], comic.target),
                  resolve: () => _resolvePlazaCover(e),
                  builder: (context, provider) => provider == null
                      ? fallback
                      : Image(
                          image: provider,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => fallback),
                ),
        ));
  }
}

class PlazaEntryTile extends StatelessWidget {
  const PlazaEntryTile(this.item,
      {super.key, this.actions, this.handle, this.badge});
  final PlazaJson item;
  final Widget? actions, handle;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final tags = {
      ...plazaStrings(item['sourceCategories']),
      ...plazaStrings(item['sourceTags'])
    };
    final labels = plazaStrings(item['userTags']);
    final note = item['userNote'] ?? '';
    final comic = plazaFavorite(item);
    return Card(
        clipBehavior: Clip.antiAlias,
        child: ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          leading: Row(
              mainAxisSize: MainAxisSize.min,
              children: [if (handle != null) handle!, PlazaCover(item)]),
          title: Text(item['title'] ?? '',
              maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: ValueListenableBuilder<int>(
            valueListenable: App.localDataVersion,
            builder: (context, _, child) => Text(
                [
                  if (comic != null && LocalFavoriteTile.isDownloadedFor(comic))
                    '已下载',
                  item['author'],
                  item['sourceName'] ?? item['sourceKey'],
                  badge,
                ].whereType<String>().where((s) => s.isNotEmpty).join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis),
          ),
          expandedAlignment: Alignment.centerLeft,
          childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
          children: [
            const Divider(),
            Text('来源标签  ${tags.isEmpty ? "暂无" : tags.join(" · ")}'),
            if (labels.isNotEmpty && actions == null)
              Wrap(spacing: 6, children: [
                for (final label in labels) Chip(label: Text(label))
              ]),
            if (note.isNotEmpty) Text(note),
            if (actions != null) actions!,
            ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.menu_book_outlined),
                title: Text(comic == null ? '来源不可用' : '查看详情'),
                trailing: const Icon(Icons.chevron_right),
                onTap:
                    comic == null ? null : () => _openPlazaItem(context, item)),
          ],
        ));
  }
}
