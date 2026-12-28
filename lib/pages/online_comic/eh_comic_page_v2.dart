// ignore_for_file: use_build_context_synchronously
// loadData() 内使用 App.globalContext 弹 Content Warning 对话框，
// 这是全局引用（不依赖 widget 生命周期），suppression 是合理的。
import 'package:flutter/material.dart';
import 'dart:async';
import 'package:dio/dio.dart' show CancelToken;
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'local_favorite_actions.dart';
import 'platform_favorite_panel.dart';
import 'download_feedback.dart';
import 'eh_magnet_seed_sheet.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/eh_network/eh_torrent_models.dart';
import 'package:picakeep/network/eh_network/eh_torrent_network.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/base_online_comic_page.dart';
import 'package:picakeep/pages/online_comic/eh_comments_page.dart';
import 'package:picakeep/pages/online_comic/eh_content_warning.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_components.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';

/// `EhentaiComicPageV2` 下载弹窗的测试注入点（84）。
///
/// 只给离线 widget 测试用：每个入口默认 `null`，`null` 时生产路径原样执行
/// （真实网络 / 真实可用性探测 / 真实入队）。这样测试既不需要假 Dio、也不需要
/// 构造 `OnlineDownloadManager`，更不会把真实 BT 引擎拉进 widget 测试。
@visibleForTesting
class EhDownloadTestHooks {
  const EhDownloadTestHooks({
    this.loadTorrents,
    this.loadArchiveInfo,
    this.enqueueDownload,
    this.enqueueMagnet,
    this.checkAvailable,
  });

  /// 代替 `EhTorrentNetwork().getGalleryTorrents(gid, token, galleryLink:)`。
  final Future<Res<List<EhTorrentInfo>>> Function(
    String gid,
    String token, {
    String? galleryLink,
  })? loadTorrents;

  /// 代替 `EhNetwork().getArchiveDownloadInfo(url)`。
  final Future<Res<ArchiveDownloadInfo>> Function(String url)? loadArchiveInfo;

  /// 代替 `OnlineDownloadManager.instance.enqueueEhentai(gallery, type)`。
  final Future<Res<bool>> Function(Gallery gallery, int type)? enqueueDownload;

  /// 代替 `OnlineDownloadManager.instance.enqueueEhentaiMagnet(gallery, torrent)`。
  final Future<Res<bool>> Function(Gallery gallery, EhTorrentInfo torrent)?
      enqueueMagnet;

  /// 代替 `OnlineDownloadManager.instance.magnetDownloadSupported()`。
  final Future<bool> Function()? checkAvailable;
}

/// E-Hentai / ExHentai 画廊详情页 V2。
///
/// 继承 [BaseOnlineComicPage]<[Gallery]>，对接 PicaKeep 通用详情页基类的所有槽位：
/// 封面（带鉴权三件套 header）/ 标签分组（按 namespace）/ 页数 / 星级评分区 /
/// 平台+本地双层收藏 / 评论入口 / 阅读入口 / 下载入口（07 占位）/ Content Warning 拦截。
class EhentaiComicPageV2 extends BaseOnlineComicPage<Gallery> {
  const EhentaiComicPageV2(this.link, {super.key, this.debugHooks});

  final String link;

  /// 仅测试用的注入钩子（84）；生产调用点不传，全部走真实网络 / 真实入队。
  ///
  /// 选"页面级可选命名参数"而不是全局 override：没有全局状态、测试不用
  /// tearDown 复位、也不必给网络层/下载单例再开测试接缝。既有调用点
  /// （`EhentaiComicPageV2(link)`）一个都不用改。
  @visibleForTesting
  final EhDownloadTestHooks? debugHooks;

  // ── 基类必须实现的标识字段 ─────────────────────────────────────────────────

  @override
  String get tag => 'ehentai_$link'; // 公共契约：详情页唯一标识

  @override
  String get id => link; // 画廊完整 URL 即唯一标识

  @override
  String get sourceKey => 'ehentai';

  @override
  String get source => 'E-Hentai';

  // ── 数据加载（含 Content Warning 二次确认）───────────────────────────────────

  @override
  Future<Res<Gallery>> loadData() async {
    final context = App.globalContext;
    if (context == null) {
      return EhNetwork().getGalleryInfo(link);
    }
    return getEhGalleryInfoWithContentWarning(context: context, link: link);
  }

  // ── 数据提取方法 ──────────────────────────────────────────────────────────

  @override
  String? extractTitle(Gallery data) {
    // settings[78]=='1' 时优先显示日文原标题（subTitle）
    if (appdata.settings[78] == '1') {
      return data.subTitle?.isNotEmpty == true ? data.subTitle : data.title;
    }
    return data.title;
  }

  @override
  String? extractCover(Gallery data) {
    // 封面域名替换：s.exhentai.org → ehgt.org（公共契约）
    return data.coverPath.replaceFirst('s.exhentai.org', 'ehgt.org');
  }

  @override
  Map<String, List<String>>? extractTags(Gallery data) {
    return data.tags.isEmpty ? null : data.tags;
  }

  @override
  String? extractSubTitle(Gallery data) => data.subTitle;

  @override
  int? extractPages(Gallery data) => int.tryParse(data.maxPage);

  @override
  int? extractComments(Gallery data) => data.comments.length;

  // ehentai 无浏览量、无点赞数（星级走自定义区块）、无章节、无推荐、简介通常为空
  @override
  int? extractViews(Gallery data) => null;
  @override
  int? extractLikes(Gallery data) => null;
  @override
  List<String>? extractEpisodes(Gallery data) => null; // 无章节，铁律
  @override
  List<OnlineComicRecommendation>? extractRecommendation(Gallery data) => null;
  @override
  String? extractDescription(Gallery data) => null;

  // ── 图片鉴权三件套（封面/缩略图必须带，否则裂图）────────────────────────────

  @override
  Map<String, String>? get imageHeaders => EhNetwork().galleryHeaders(link);

  // ── 收藏状态初始化（平台 OR 本地）────────────────────────────────────────

  @override
  Future<bool> loadFavoriteState(Gallery data) async {
    if (data.favorite) return true;
    // 检查本地收藏
    return isLocalFavoriteTarget(data.link, FavoriteType.ehentai);
  }

  // ── 标签点击：还原 namespace 并跳搜索 ─────────────────────────────────────
  // category 参数由 OnlineComicTagsSection 传来，已是 namespace 键

  @override
  bool get enableTagTranslation => true;

  @override
  void onTagTap(BuildContext context, String tag, String category) {
    final source = ComicSource.find('ehentai');
    if (source == null) return;

    // 含空格的 tag value 加英文双引号；uploader namespace 特判
    final needsQuote = tag.contains(' ');
    final quotedTag = needsQuote ? '"$tag"' : tag;
    final keyword = category.isEmpty ? quotedTag : '$category:$quotedTag';

    Navigator.of(context).push(
      AppPageRoute(
        builder: (_) => OnlineSearchResultPage(
          source: source,
          keyword: keyword,
          option: source.searchPageData?.defaultOption ?? '',
        ),
      ),
    );
  }

  // ── 阅读入口（照公共契约范式）────────────────────────────────────────────

  @override
  Future<void> onRead(BuildContext context, Gallery data, {int ep = 1}) async {
    await readPreviewPage(context, data, 1);
  }

  Future<void> readPreviewPage(
      BuildContext context, Gallery data, int pageNumber) async {
    final pages = int.tryParse(data.maxPage);
    if (pageNumber < 1 || (pages != null && pageNumber > pages)) return;
    final authors = resolveEhAuthorsFromFlatTags(
      data.tags.entries.expand((entry) => entry.value.map(
            (value) => '${entry.key}:$value',
          )),
    ).join(', ');
    await History.ensureForLocalRead(
      target: data.link,
      type: HistoryType.ehentai,
      title: data.title,
      subtitle: authors,
      cover: extractCover(data) ?? data.coverPath,
    );
    if (!context.mounted) return;
    Navigator.of(context).push(
      AppPageRoute(
        builder: (_) => ComicReadingPage(
          EhReadingData(data),
          pageNumber,
          1, // Explicit one-based comic page; galleries have no chapters.
        ),
      ),
    );
  }

  String _previewScope(Gallery data) {
    final headers = EhNetwork().galleryHeaders(data.link);
    // Metadata legitimately updates nw/sp preferences in the cookie jar.
    // Their configured values already appear below; they are not an account.
    final cookies = (headers['Cookie'] ?? '')
        .split(';')
        .map((value) => value.trim())
        .where((value) =>
            value.isNotEmpty &&
            !value.startsWith('nw=') &&
            !value.startsWith('sp='))
        .toList()
      ..sort();
    return sha256
        .convert(utf8.encode(jsonEncode([
          data.link,
          cookies,
          headers['Referer'],
          headers['User-Agent'],
          appdata.settings[75],
          appdata.settings[20],
        ])))
        .toString();
  }

  // 预览跟随 venera：标题保留 16dp 对齐，网格只留单元内边距，卡片更大。
  @override
  bool get fullBleedAfterDescription => true;

  @override
  Widget? buildSectionAfterDescription(BuildContext context, Gallery data) {
    final scope = _previewScope(data);
    // 预览区是横向 PageView（一种固定的 box 形态）：基类的 `afterDescription`
    // 就是 box 插槽，这里**不能再包 `SliverToBoxAdapter`**——那会把一个普通
    // box 当成 sliver 处理，布局期直接抛「A RenderSliver expected」。
    return BoundedComicPreview(
      key: ValueKey(scope),
      document: data.previews ?? const ComicPreviewDocument([]),
      scope: scope,
      currentScope: () => _previewScope(data),
      onRead: (page) => readPreviewPage(context, data, page),
      headers: (uri) {
        final headers = EhNetwork().galleryHeaders(data.link);
        if (uri.host != 'e-hentai.org' &&
            uri.host != 'exhentai.org' &&
            !uri.host.endsWith('.exhentai.org') &&
            !uri.host.endsWith('.e-hentai.org')) {
          headers.remove('Cookie');
        }
        return headers;
      },
      loadDocumentWithAbort: (uri, abort) async {
        if (_previewScope(data) != scope) throw StateError('来源已改变');
        final cancel = CancelToken();
        unawaited(
            abort.aborted.then((_) => cancel.cancel('Preview left detail')));
        final response = await EhNetwork().requestWithUri(uri.toString(),
            setNW: appdata.settings[47] == '1', cancelToken: cancel);
        if (response.error) throw StateError('预览加载失败');
        return parseEhPreviews(
            response.data.body, Uri.parse(response.data.finalUri));
      },
    );
  }

  // ── 收藏（平台 + 本地双层）────────────────────────────────────────────────

  @override
  Future<bool?> performCancelPlatformFavorite(Gallery data) async {
    final auth = data.auth ?? {};
    final ok = await EhNetwork().unfavorite(
      auth['gid'] ?? '',
      auth['token'] ?? '',
      galleryLink: data.link,
    );
    if (!ok) return false;
    // 与 JM / Picacg / NH 同理：`loadFavoriteState` 读的是页面加载快照，
    // 取消后重读仍是旧值 —— 必须就地更新并返回"确定"。
    return true;
  }

  @override
  FavoriteItem? buildLocalFavoriteItem(Gallery data) => FavoriteItem(
        target: data.link,
        name: data.title,
        coverPath: extractCover(data) ?? data.coverPath,
        author: resolveEhAuthorsFromFlatTags(data.tags.entries.expand(
          (entry) => entry.value.map((value) => '${entry.key}:$value'),
        )).join(', '),
        type: FavoriteType.ehentai,
        tags: data.tags.values.expand((tags) => tags).toList(),
      );

  @override
  Future<void> onFavorite(BuildContext context, Gallery data) async {
    final auth = data.auth ?? {};
    final gid = auth['gid'] ?? '';
    final token = auth['token'] ?? '';

    final platformFav = data.favorite;
    final localItem = buildLocalFavoriteItem(data)!;
    if (!context.mounted) return;
    final isLogin = EhNetwork().isLogin;
    final accountSnapshot = EhNetwork().galleryIdentitySnapshot(data.link);
    final result = await showPlatformFavoritePanel(
      context,
      sourceTitle: 'E-Hentai',
      localItem: localItem,
      isFavorite: platformFav,
      canFavorite: isLogin,
      additionalIdentityIsCurrent: () =>
          EhNetwork().galleryIdentitySnapshot(data.link) == accountSnapshot,
      folders: [
        for (var i = 0; i < EhNetwork().folderNames.length; i++)
          FavoriteFolderOption(
            id: '$i',
            name: isLogin
                // 未登录时 folderNames 是占位值（Favorite 0..9），不当作真实夹名展示。
                ? EhNetwork().folderNames[i]
                : '收藏夹 $i',
          ),
      ],
      foldersErrorText: '收藏夹加载失败',
      onSubmitPlatform: ({String? folderId, required bool favorite}) async {
        // 取消：整体取消平台收藏。
        if (!favorite) {
          final ok =
              await EhNetwork().unfavorite(gid, token, galleryLink: data.link);
          if (!ok) {
            return const PlatformFavoriteSubmitResult.failed('取消平台收藏失败');
          }
          return const PlatformFavoriteSubmitResult.ok();
        }
        // 收藏：EH 的 addfav 会覆盖 favcat，换夹也用同一个方法，无需新接口。
        final ok = await EhNetwork().favorite(
          gid,
          token,
          id: folderId ?? '0',
          galleryLink: data.link,
        );
        if (!ok) {
          return const PlatformFavoriteSubmitResult.failed('平台收藏失败');
        }
        return const PlatformFavoriteSubmitResult.ok();
      },
    );

    if (!context.mounted || result == null) return;
    final platformNow = result.platformSubmitted
        ? (result.platformTarget ?? true)
        : platformFav;
    if (result.platformSubmitted) {
      showOperationFeedback(
          context, platformNow ? '已加入网络收藏' : '已取消网络收藏',
          favoriteTarget: platformNow);
    }
    final localResult = result.localResult;
    if (localResult != null) {
      showLocalFavoriteResultFeedback(context, localResult);
    }
    refreshFavorite(platformNow || isLocallyFavorited(localItem));
  }

  // ── 评论按钮（非 null → 基类显示评论图标）───────────────────────────────

  @override
  void Function(BuildContext context, Gallery data)? get onComment =>
      (context, data) =>
          showEhComments(context, link, data.uploader, data.auth ?? {});

  @override
  void Function(BuildContext context, Gallery data)? get onLike =>
      null; // 星级评分在自定义区块，不占点赞槽

  // ── 下载入口 ────────────────────────────────────────────────────────────

  @override
  Future<void> onDownload(BuildContext context, Gallery data) async {
    final hasArchive =
        data.auth != null && (data.auth!['archiveDownload'] ?? '').isNotEmpty;

    var current = 0;
    var loading = hasArchive;
    ArchiveDownloadInfo? info;

    // ── 磁力入口状态（84）──────────────────────────────────────────────────
    //
    // 磁力数与版本来自**独立的 `gdata` 请求**，只能等弹窗打开后再取 ⇒ 必然
    // 有加载中/失败/空三态。与归档懒加载的关键区别：归档那条 if 没有"已请求"
    // 标志（靠 `info == null`），本段必须自带 `magnetRequested`，否则每次
    // `setS` 重建都可能再打一次 `gdata`。
    //
    // 这里**不做** `canMagnet` 之类的身份预判：取不到 gid/token 也进失败态，
    // 否则会落到"空列表"并误显示「该画廊暂无磁力种子」（两种成因完全不同）。
    var magnetLoading = true;
    var magnetRequested = false;
    var magnetFailed = false;
    // 平台不支持与"加载失败"必须分开：前者重试也不会好，不给「重试」按钮。
    var magnetUnsupported = false;
    List<EhTorrentInfo> torrents = const [];

    Future<void> startDownload(int type, {EhTorrentInfo? torrent}) async {
      final taskId = getGalleryId(data.link);
      if (OnlineDownloadManager.instance.isDownloading(taskId)) {
        showOperationFeedback(context, '已在下载队列中',
            kind: OperationFeedbackKind.download,
            status: OperationFeedbackStatus.existing);
        return;
      }
      await enqueueDownloadWithFeedback(context, () {
        final hook = debugHooks;
        if (type == 3) {
          final magnet = torrent!;
          return hook?.enqueueMagnet?.call(data, magnet) ??
              OnlineDownloadManager.instance.enqueueEhentaiMagnet(data, magnet);
        }
        return hook?.enqueueDownload?.call(data, type) ??
            OnlineDownloadManager.instance.enqueueEhentai(data, type);
      });
    }

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) {
          // 归档信息懒加载
          if (hasArchive && loading && info == null) {
            (debugHooks?.loadArchiveInfo?.call(
                    data.auth!['archiveDownload']!) ??
                EhNetwork().getArchiveDownloadInfo(
                    data.auth!['archiveDownload']!))
                .then((res) {
              if (!ctx.mounted) return;
              setS(() {
                loading = false;
                if (!res.error) info = res.data;
              });
            });
          }

          // ── 磁力信息懒加载（只触发一次；重试走同一个函数）──────────────
          Future<void> loadTorrents() async {
            // 首次调用发生在 build 期间，此刻初始值已经是 `magnetLoading = true`
            // + 其余 false ⇒ 跳过 `setS`，避免在 build 中 markNeedsBuild。
            // 重试（加载失败 / 曾不支持后再试）才需要显式切回加载态。
            if (!magnetLoading || magnetFailed || magnetUnsupported) {
              setS(() {
                magnetLoading = true;
                magnetFailed = false;
                magnetUnsupported = false;
              });
            }
            final identity = _magnetIdentity(data);
            if (identity == null) {
              // 取不到 gid/token：直接失败态。重试仍会失败，但状态与文案必须
              // 与"请求失败"一致，绝不能落到空列表显示「暂无磁力种子」。
              Log.warning('EH磁力', '画廊身份缺失，无法查询种子：${data.link}');
              if (!ctx.mounted) return;
              setS(() {
                magnetLoading = false;
                magnetFailed = true;
                torrents = const [];
              });
              return;
            }
            // 先问平台可用性：不可用时**不发 gdata 请求**（省一次白请求，
            // 也避免无 BT 能力的平台把用户引向注定失败的操作）。
            final hook = debugHooks;
            final bool available;
            try {
              available = await (hook?.checkAvailable?.call() ??
                  OnlineDownloadManager.instance.magnetDownloadSupported());
            } catch (e) {
              // 探活抛异常按"加载失败（可重试）"处理，而不是冒充"不支持"：
              // 不支持无法重试，会把一次偶发错误永久化。
              Log.error('EH磁力', '磁力引擎可用性探测异常：$e');
              if (!ctx.mounted) return;
              setS(() {
                magnetLoading = false;
                magnetFailed = true;
                torrents = const [];
              });
              return;
            }
            if (!ctx.mounted) return;
            if (!available) {
              setS(() {
                magnetLoading = false;
                magnetUnsupported = true;
                torrents = const [];
              });
              return;
            }
            final res = await (hook?.loadTorrents != null
                    ? hook!.loadTorrents!(
                        identity.gid, identity.token,
                        galleryLink: data.link)
                    : EhTorrentNetwork().getGalleryTorrents(
                        identity.gid, identity.token,
                        galleryLink: data.link));
            if (!ctx.mounted) return;
            if (res.error) {
              Log.warning('EH磁力', '种子列表加载失败：${res.errorMessageWithoutNull}');
            }
            setS(() {
              magnetLoading = false;
              if (res.error) {
                magnetFailed = true;
                torrents = const [];
              } else {
                // 判定只用 `torrents.isEmpty`：`torrentcount` 与条目数由 80 的
                // 解析层统一裁决，UI 不再引第二个真值源。
                torrents = res.dataOrNull ?? const <EhTorrentInfo>[];
              }
            });
          }

          if (!magnetRequested) {
            magnetRequested = true;
            loadTorrents();
          }

          Future<void> cancelUnlockAndReload() async {
            if (info?.cancelUnlockUrl == null) return;
            setS(() => loading = true);
            final res = await EhNetwork().cancelAndReloadArchiveInfo(info!);
            if (!ctx.mounted) return;
            setS(() {
              loading = false;
              if (!res.error) info = res.data;
            });
          }

          return AlertDialog(
            title: const Text('下载选项'),
            // 大字号（TextScaler 2.0）+ 归档展开时，标题 + 三条 radio + 归档
            // 两组会超出弹窗可用高。`scrollable: true` 让 AlertDialog 把
            // 标题/内容/按钮包进可滚区域，而不是在内容里再嵌一层 ListView
            // （嵌套滚动会抢手势，且 `SizedBox(width: double.maxFinite)` 会失效）。
            scrollable: true,
            contentPadding: const EdgeInsets.symmetric(vertical: 8),
            content: SizedBox(
              width: double.maxFinite,
              child: RadioGroup<int>(
                groupValue: current,
                onChanged: (v) => setS(() => current = v!),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const RadioListTile<int>(
                      value: 0,
                      title: Text('普通下载'),
                      subtitle: Text('逐页下载，支持断点续传'),
                    ),
                    if (hasArchive)
                      ExpansionTile(
                        title: const Text('归档下载'),
                        children: [
                          if (loading)
                            const Padding(
                              padding: EdgeInsets.all(16),
                              child: CircularProgressIndicator(),
                            )
                          else if (info == null)
                            const ListTile(
                              title: Text('归档信息加载失败'),
                              subtitle: Text('请重试'),
                            )
                          else ...[
                            RadioListTile<int>(
                              value: 1,
                              title: const Text('Original'),
                              subtitle: Text(
                                  '${info!.originCost}  ${info!.originSize}'),
                            ),
                            RadioListTile<int>(
                              value: 2,
                              title: const Text('Resample'),
                              subtitle: Text(
                                  '${info!.resampleCost}  ${info!.resampleSize}'),
                            ),
                            if (info!.cancelUnlockUrl != null)
                              ListTile(
                                title: const Text('取消解锁'),
                                subtitle: const Text('长按执行此操作'),
                                onLongPress: cancelUnlockAndReload,
                              ),
                          ],
                        ],
                      ),
                    // ── 磁力下载（第三项）───────────────────────────────
                    //
                    // 五种状态：可用 / 加载中 / 无磁力 / 加载失败（可重试）/
                    // 平台不支持（不可重试）。不可用时一律 `enabled: false`，
                    // 保证用户既选不中也确认不出一个空选择。
                    _buildMagnetTile(
                      loading: magnetLoading,
                      failed: magnetFailed,
                      unsupported: magnetUnsupported,
                      count: torrents.length,
                      onRetry: loadTorrents,
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final type = current;
                  // pop 之前先复制：弹窗关闭后 `torrents` 所在的
                  // `StatefulBuilder` 闭包仍存活，但"已关闭的 ctx"不能再用来
                  // 打开新路由；数据副本让后续流程不依赖弹窗生命周期。
                  final picked = List<EhTorrentInfo>.of(torrents);
                  Navigator.pop(ctx);
                  if (type == 3) {
                    // 防御：禁用态 radio 理论上选不中，但 hook 异步到达时
                    // 可能出现"已选 3 而列表被清空"的窗口，此时什么都不做。
                    if (picked.isEmpty) return;
                    unawaited(_pickMagnetSeed(context, data, picked));
                  } else {
                    unawaited(startDownload(type));
                  }
                },
                child: const Text('确认'),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 从画廊链接与 `auth` 两处取 gid/token（链接优先，二者同源规则）。
  ///
  /// 任何一段不合法都返回 null：`gdata` 对非法 token 会回 `Key missing`，
  /// 提前判 null 可以让 UI 直接进失败态，而不是发一次注定失败的请求。
  static ({String gid, String token})? _magnetIdentity(Gallery data) {
    final fromLink = EhTorrentNetwork.parseGalleryIdentity(data.link);
    final String? gid;
    final String? token;
    if (fromLink != null) {
      gid = fromLink.gid;
      token = fromLink.token;
    } else {
      gid = data.auth?['gid'];
      token = data.auth?['token'];
    }
    final safeGid = (gid ?? '').trim();
    final safeToken = (token ?? '').trim();
    // 口径与 `EhTorrentNetwork.getGalleryTorrents` 的入参校验一致。
    if (!RegExp(r'^\d{1,10}$').hasMatch(safeGid)) return null;
    if (!RegExp(r'^[0-9a-zA-Z]{1,16}$').hasMatch(safeToken)) return null;
    return (gid: safeGid, token: safeToken);
  }

  /// 打开种子二级选择面板 → 选中后走与普通/归档同一条入队反馈通道。
  ///
  /// 必须在下载弹窗 **pop 之后** 用页面 `context` 打开：`StatefulBuilder` 的
  /// `ctx` 属于已销毁的弹窗路由，用它会抛 `deactivated widget`。
  Future<void> _pickMagnetSeed(
    BuildContext context,
    Gallery data,
    List<EhTorrentInfo> options,
  ) async {
    final torrent = await showEhMagnetSeedSheet(
      context,
      torrents: options,
      galleryTitle: data.title,
    );
    if (torrent == null || !context.mounted) return;
    await _enqueueMagnet(context, data, torrent);
  }

  /// 磁力入队：与普通/归档走同一条 `enqueueDownloadWithFeedback` 通道。
  ///
  /// 去重口径完全一致（同一个 `getGalleryId(taskId)`），因此提示文案会自动与
  /// 逐页/归档对齐（「已加入下载队列」/「已下载或已在下载队列中」）。
  Future<void> _enqueueMagnet(
    BuildContext context,
    Gallery data,
    EhTorrentInfo torrent,
  ) async {
    final taskId = getGalleryId(data.link);
    if (OnlineDownloadManager.instance.isDownloading(taskId)) {
      showOperationFeedback(context, '已在下载队列中',
          kind: OperationFeedbackKind.download,
          status: OperationFeedbackStatus.existing);
      return;
    }
    await enqueueDownloadWithFeedback(
      context,
      () =>
          debugHooks?.enqueueMagnet?.call(data, torrent) ??
          OnlineDownloadManager.instance.enqueueEhentaiMagnet(data, torrent),
    );
  }

  /// 磁力下载 tile 的五状态渲染。
  ///
  /// 文案是测试与无障碍共同锚点，**逐字固定**（84 §7 步骤 2.5）：
  /// 可用「N 个版本」/ 加载中「正在加载磁力信息…」/ 空「该画廊暂无磁力种子」/
  /// 失败「磁力信息加载失败」+「重试」/ 不支持「当前平台暂不支持磁力下载」（无重试）。
  Widget _buildMagnetTile({
    required bool loading,
    required bool failed,
    required bool unsupported,
    required int count,
    required Future<void> Function() onRetry,
  }) {
    if (loading) {
      return const RadioListTile<int>(
        value: 3,
        enabled: false,
        title: Text('磁力下载'),
        subtitle: Text('正在加载磁力信息…'),
        secondary: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (unsupported) {
      return const RadioListTile<int>(
        value: 3,
        enabled: false,
        title: Text('磁力下载'),
        subtitle: Text('当前平台暂不支持磁力下载'),
      );
    }
    if (failed) {
      return RadioListTile<int>(
        value: 3,
        enabled: false,
        title: const Text('磁力下载'),
        subtitle: const Text('磁力信息加载失败'),
        // 重试放在 `secondary`（卡片右侧）：禁用态 radio 自身的 onTap 不响应，
        // 但 secondary 是独立子树，按钮仍然可点。`mini` + 紧凑内边距压住高度，
        // 避免大字号下把这一行撑得比别的 radio 高出一截。
        secondary: TextButton(
          onPressed: () => onRetry(),
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 32),
          ),
          child: const Text('重试'),
        ),
      );
    }
    if (count == 0) {
      return const RadioListTile<int>(
        value: 3,
        enabled: false,
        title: Text('磁力下载'),
        subtitle: Text('该画廊暂无磁力种子'),
      );
    }
    return RadioListTile<int>(
      value: 3,
      title: const Text('磁力下载'),
      subtitle: Text('BT 下载后自动解开入库（$count 个版本）'),
    );
  }

  // ── 自定义区块：星级评分 ─────────────────────────────────────────────────

  @override
  Widget? buildCustomSection(BuildContext context, Gallery data) {
    return _EhRatingSection(
      gallery: data,
      auth: data.auth ?? {},
    );
  }

  // ── 相似搜索（优先 subTitle，否则 title）────────────────────────────────

  @override
  void Function(BuildContext context, Gallery data)? get onSearchSimilar =>
      (context, data) {
        final source = ComicSource.find(sourceKey);
        if (source == null) return;
        final raw =
            data.subTitle?.isNotEmpty == true ? data.subTitle! : data.title;
        final keyword =
            '"${raw.replaceAll(RegExp(r'\[.*?\]'), '').replaceAll(RegExp(r'\(.*?\)'), '').trim()}"';
        Navigator.of(context).push(
          AppPageRoute(
            builder: (_) => OnlineSearchResultPage(
              source: source,
              keyword: keyword,
              option: source.searchPageData?.defaultOption ?? '',
            ),
          ),
        );
      };

  // ── 已下载检测（与下载队列 taskId / 本地库 ID 一致）─────────────────────

  @override
  List<String>? downloadCandidateIds(Gallery data) => [getGalleryId(data.link)];
}

// ═══════════════════════════════════════════════════════════════════════════
//  星级评分区块
// ═══════════════════════════════════════════════════════════════════════════

class _EhRatingSection extends StatefulWidget {
  const _EhRatingSection({required this.gallery, required this.auth});

  final Gallery gallery;
  final Map<String, String> auth;

  @override
  State<_EhRatingSection> createState() => _EhRatingSectionState();
}

class _EhRatingSectionState extends State<_EhRatingSection> {
  late double _stars;
  bool _rating = false;

  @override
  void initState() {
    super.initState();
    _stars = widget.gallery.stars;
  }

  @override
  void didUpdateWidget(_EhRatingSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.gallery.stars != widget.gallery.stars) {
      _stars = widget.gallery.stars;
    }
  }

  Future<void> _rate(int score) async {
    if (_rating) return;
    setState(() => _rating = true);
    final ok = await EhNetwork().rateGallery(widget.auth, score);
    if (!mounted) return;
    if (ok) {
      setState(() => _stars = score.toDouble());
    }
    setState(() => _rating = false);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          // 5 星图标，点击评分（1-5 整星）
          for (var i = 1; i <= 5; i++)
            GestureDetector(
              onTap: _rating ? null : () => _rate(i),
              child: Icon(
                i <= _stars.round()
                    ? Icons.star_rounded
                    : (i - 0.5 <= _stars
                        ? Icons.star_half_rounded
                        : Icons.star_border_rounded),
                color: colorScheme.tertiary,
                size: 28,
              ),
            ),
          const SizedBox(width: 8),
          if (widget.gallery.rating != null)
            Text(
              widget.gallery.rating!,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          if (_rating) ...[
            const SizedBox(width: 8),
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ],
        ],
      ),
    );
  }
}
