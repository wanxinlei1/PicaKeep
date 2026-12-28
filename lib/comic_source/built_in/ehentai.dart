import 'package:picakeep/comic_source/comic_source.dart';
import 'package:flutter/foundation.dart';
import 'package:picakeep/network/eh_network/eh_search_request.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'package:picakeep/foundation/favorite_source_id.dart' as source_id_rules;
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_site.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/eh_cookie_management_view.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/eh_login_page.dart';

// ═══════════════════════════════════════════════════════════════════════════
//  搜索分页游标缓存器
//
//  Each route owns its search loader. Known page URLs may be revisited without
//  treating page 1 as reset; refresh is explicit. The in-memory budgets are
//  eight raw pages and sixty-four cursor/signature entries. Unknown distant
//  pages never trigger a sequential background scan.
// ═══════════════════════════════════════════════════════════════════════════

class _EhGalleryLoader {
  _EhGalleryLoader({
    required this.firstPageLoader,
    this.bypassSiteFilters = false,
  });
  final Future<Res<Galleries>> Function() firstPageLoader;

  /// 续页是否补站点过滤旁路参数。只给搜索会话置 true：站点 `#dnext` 游标
  /// 不保证携带首页的 `f_sft/f_sfu/f_sfl`，第 2 页起必须幂等补齐；收藏夹等
  /// 其它列表保持站点原样。
  final bool bypassSiteFilters;
  final _pages = <int, List<EhGalleryBrief>>{};
  final _urls = <int, String>{};
  int? _lastPage;
  final _pageSignatures = <int, String>{};
  Future<Res<List<BaseComic>>> call(int page, {bool refresh = false}) async {
    if (refresh) {
      _pages.clear();
      _urls.clear();
      _lastPage = null;
      _pageSignatures.clear();
    }
    if (page < 1) return const Res.error('页码越界');
    if (_pages.containsKey(page)) {
      final cached = _pages.remove(page)!;
      _pages[page] = cached;
      return Res<List<BaseComic>>(cached, subData: _lastPage);
    }
    if (page > 1 && !_urls.containsKey(page)) {
      return const Res.error('该页游标尚未取得或已过期，请从已知下一页继续或刷新');
    }
    final result = page == 1
        ? await firstPageLoader()
        : await _searchRequest(bypassSiteFilters
            ? applyEhSiteFilterBypass(Uri.parse(_urls[page]!)).toString()
            : _urls[page]!);
    if (result.error) return Res.fromErrorRes(result);
    final signature = result.data.galleries.map((c) => c.id).join('|');
    if (signature.isNotEmpty &&
        _pageSignatures.entries
            .any((entry) => entry.key != page && entry.value == signature)) {
      _lastPage = page - 1;
      return const Res.error('远端返回重复页，已停止自动续页；请刷新或重新调整搜索');
    }
    _pageSignatures[page] = signature;
    while (_pageSignatures.length > 64) {
      _pageSignatures.remove(_pageSignatures.keys.first);
    }
    _pages[page] = result.data.galleries;
    final next = result.data.next;
    if (next == null || next == _urls[page]) {
      _lastPage = page;
    } else {
      _urls[page + 1] = next;
    }
    while (_pages.length > 8) {
      _pages.remove(_pages.keys.first);
    }
    while (_urls.length > 64) {
      _urls.remove(_urls.keys.first);
    }
    return Res<List<BaseComic>>(result.data.galleries, subData: _lastPage);
  }
}

/// Local fixture hook for the real search declaration/session adapter. It does
/// not alter production networking and receives the exact encoded request URI.
@visibleForTesting
Future<Res<Galleries>> Function(String uri)? ehSearchRequestForTesting;

/// 收藏链路没有可注入的公开入口：用默认构造断言确认 `_EhGalleryLoader`
/// 只在显式传 `bypassSiteFilters: true` 时才给续页加参。
@visibleForTesting
bool ehGalleryLoaderBypassesSiteFiltersByDefaultForTesting() =>
    _EhGalleryLoader(firstPageLoader: () => throw UnimplementedError())
        .bypassSiteFilters;
Future<Res<Galleries>> _searchRequest(String uri) =>
    ehSearchRequestForTesting?.call(uri) ?? EhNetwork().getGalleries(uri);

// 收藏夹 loader
_EhGalleryLoader? _favLoader;

// ═══════════════════════════════════════════════════════════════════════════
//  E-Hentai 源定义（08 计划在 04 空壳上扩充）
// ═══════════════════════════════════════════════════════════════════════════

final ComicSource ehentai = ComicSource.named(
  key: 'ehentai',
  name: 'E-Hentai',

  // ── 账号（04 计划已实现，08 补 reLogin）─────────────────────────────────
  account: AccountConfig(
    // E-Hentai 无账号页"重新登录"能力：其 reLogin 语义是校验 Cookie 而非重登，
    // 账号页不得把它显示成重新登录。内部校验闭包保留供其它链路兼容使用。
    allowReLogin: false,
    // E-Hentai 无账密登录 API，login 仅占位，正常走 onLogin 跳登录页。
    login: (account, password) async =>
        const Res.error('E-Hentai 使用 Cookie 登录，请点击"登录"按钮'),
    onLogin: (context) => context.to(() => const EhLoginPage()),
    logout: () async {
      final source = ComicSource.require('ehentai');
      final net = EhNetwork();
      // 清两域全部 cookie（含 ipb_member_id / ipb_pass_hash / igneous）
      net.cookieJar.deleteUri(Uri.parse('https://e-hentai.org'));
      net.cookieJar.deleteUri(Uri.parse('https://exhentai.org'));
      // 同时清显示快照与拼接串：退出后账号页不能残留上一个身份的三项值。
      net.cookiesStr = '';
      net.id = '';
      net.hash = '';
      net.igneous = '';
      source.data
        ..remove('token')
        ..remove('name');
      await source.saveData();
    },
    // ehentai 无 token 刷新：恢复持久 cookie + validateCookies 校验
    reLogin: () async {
      await EhNetwork().getCookies(true);
      final ok = await EhNetwork().validateCookies();
      if (!ok) return const Res.error('Cookie 已失效，请重新登录');
      return const Res(true);
    },
    infoItems: () async {
      final source = ComicSource.require('ehentai');
      final name = source.data['name']?.toString() ?? '';
      // 先刷新一次 cookie：getCookies 会重建 id/hash/igneous 显示快照
      // （重建前清空，缺键留空，不残留上一个身份的值）。
      await EhNetwork().getCookies(true);
      return Res([
        if (name.isNotEmpty) AccountInfoItem(title: '用户名', value: name),
        // cookies 管理区：三项折叠展示 + 点按复制，仅 igneous 可编辑（双域同时生效）。
        AccountInfoItem(
          title: 'cookies',
          builder: (context) => const EhCookieManagementView(),
        ),
      ]);
    },
  ),

  // ── 搜索 ─────────────────────────────────────────────────────────────────
  searchPageData: SearchPageData(
    defaultOption: '',
    enableTagsSuggestions: true,
    supportsEmptyKeyword: true,
    supportsLanguage: true,
    supportsEhFilters: true,
    supportsRandomAccess: false,
    stopsOnEmptyPage: false,
    createSession: (query) {
      final filters = query.ehFilters;
      final option = query.option;
      int? fCats = filters.fCats;
      int? minStars = filters.minStars;
      if (option == 'doujinshi') {
        fCats = EhGalleryCategory.doujinshi.singleFCats;
      }
      if (option == 'manga') fCats = EhGalleryCategory.manga.singleFCats;
      if (option == 'stars3') minStars = 3;
      if (option == 'stars4') minStars = 4;
      // 站点判定收敛到 `eh_site.dart` 的单一来源（与 EhNetwork.ehBaseUrl 同源）：
      // 搜索与详情必须落在同一个站点，否则会变成"搜索走表站、点进去走里站"。
      final siteBase = ehSelectedSiteOrigin(
          publicSite: ehPublicSiteSelected(appdata.settings[20]));
      // 首屏与续页必须用同一个开关值：续页由 loader 的 `bypassSiteFilters`
      // 决定，首屏由请求构造决定，两者都取自本次查询（默认关闭）。
      final bypass = query.bypassSiteFilters;
      final loader = _EhGalleryLoader(
        bypassSiteFilters: bypass,
        firstPageLoader: () => _searchRequest(buildEhSearchUri(
          siteBase,
          query.effectiveKeyword,
          fCats: fCats,
          startPages: filters.startPages,
          endPages: filters.endPages,
          minStars: minStars,
          expunged: filters.expunged ? 1 : null,
          bypassSiteFilters: bypass,
        ).toString()),
      );
      return (page, {bool refresh = false}) => loader(page, refresh: refresh);
    },
    searchOptions: const [
      SearchOption(label: '全部', value: ''),
      SearchOption(label: '同人', value: 'doujinshi'),
      SearchOption(label: '漫画', value: 'manga'),
      SearchOption(label: '3星以上', value: 'stars3'),
      SearchOption(label: '4星以上', value: 'stars4'),
    ],
    // Compatibility callers must use the explicit session API to paginate.
    // A stateless one-page call cannot carry another result route's cursor.
    loadPage: (keyword, page, option) async {
      if (page != 1) return const Res.error('EH 翻页需使用查询会话');
      // 兼容入口没有草稿，按持久化开关播种，避免旧调用方走一行代码的路径时
      // 开关静默失效。
      final query = SearchQuery(
          sourceKey: 'ehentai',
          inputKeyword: keyword,
          option: option,
          bypassSiteFilters: readEhSiteFilterBypass());
      return ehentai.searchPageData!.openSession(query)(page);
    },
  ),

  // ── 收藏 ─────────────────────────────────────────────────────────────────
  favoriteData: FavoriteData(
    key: 'ehentai',
    title: 'E-Hentai',
    multiFolder: true,
    loadComic: (page, [folderId]) async {
      if (page == 1 || _favLoader == null) {
        _favLoader = _EhGalleryLoader(
          firstPageLoader: () {
            final catParam = (folderId == null || folderId == '-1')
                ? ''
                : '?favcat=$folderId';
            return EhNetwork().getGalleries(
              '${EhNetwork().ehBaseUrl}/favorites.php$catParam',
              favoritePage: true,
            );
          },
        );
      }
      return _favLoader!(page);
    },
    loadFolders: () async {
      final res = await EhNetwork().getGalleries(
        '${EhNetwork().ehBaseUrl}/favorites.php',
        favoritePage: true,
      );
      if (res.error) return Res.fromErrorRes(res);
      final names = EhNetwork().folderNames;
      final map = <String, String>{'-1': '全部'};
      for (int i = 0; i < names.length; i++) {
        map[i.toString()] = names[i];
      }
      return Res(map);
    },
    addOrDelFavorite: (comic, isAdding) async {
      if (isAdding) {
        final link = comic.id;
        final m = RegExp(r'/g/(\d+)/([0-9a-f]+)').firstMatch(link);
        if (m == null) return const Res.error('无法解析 gid/token');
        final ok = await EhNetwork().favorite(m.group(1)!, m.group(2)!);
        return ok ? const Res(true) : const Res.error('收藏失败');
      } else {
        final link = comic.id;
        final m = RegExp(r'/g/(\d+)/').firstMatch(link);
        if (m == null) return const Res.error('无法解析 gid');
        final ok = await EhNetwork().unfavorite2(m.group(1)!);
        return ok ? const Res(true) : const Res.error('取消收藏失败');
      }
    },
    loadComicInfo: (target) async {
      // EH 的 target 必须是完整画廊链接；`gid-token` 形态缺域名，无法拼出可
      // 请求地址，也不去猜域名 —— 返回错误由调用方归类为"链接不可用"。
      final link = source_id_rules.normalizeEhGalleryLink(target);
      if (link == null) {
        return const Res.error('该条目的画廊链接不可用');
      }
      // 批量更新不弹内容警告确认框（无 context，且逐条弹窗会打断整批）；
      // 直接走网络层。个别需要确认的条目按失败计入统计。
      final res = await EhNetwork().getGalleryInfo(link);
      if (res.error) return Res.fromErrorRes(res);
      final data = res.data;
      final flatTags = data.toBrief().tags;
      final authors = resolveEhAuthorsFromFlatTags(flatTags).join(', ').trim();
      return Res(FavoriteInfoPatch(
        name: data.title,
        // EH 的 uploader 不是作者，作者只认 artist 命名空间（复用既有口径）。
        author: authors.isEmpty ? null : authors,
        // 标签可以直接写：EH 的"列表口径"就是 `toBrief().tags`
        // （namespace:tag 拍平，转存时写入本地收藏的就是它），
        // 详情拿到的分桶标签拍平后**正是同一份数据**，不存在口径漂移。
        tags: flatTags.isEmpty ? null : List<String>.from(flatTags),
        coverPath: data.coverPath,
      ));
    },
  ),

  // ── 详情页构造器（接 06 计划的 EhentaiComicPageV2）────────────────────────
  comicPageBuilder: (comic) => EhentaiComicPageV2(comic.id),

  // ── 封面鉴权三件套 Header 钩子（解决搜索列表裂图，接 03 计划的钩子入口）──────
  // online_search_result_page.dart 的 _coverProvider 会调用此钩子；
  // 返回非空 headers → 走 StreamImageProvider（OnlineImageManager），不再裂图。
  imageHeadersBuilder: (comic) => {
    'Cookie': EhNetwork().cookiesStr,
    'User-Agent': EhNetwork.ehUA,
    'Referer': EhNetwork().ehBaseUrl,
  },
);
