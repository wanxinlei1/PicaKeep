/// 在线列表卡片的公共展示组件（搜索页与探索页共用）。
///
/// 只抽**展示**：封面、标题、作者、标签、来源 id、详情打开。不抽搜索查询状态，
/// 也不新增第二套"按源 if/switch 跳详情"的分支 —— 详情打开统一走
/// [ComicSource.comicPageBuilder]。
library;

import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';

import 'package:flutter/material.dart';
import 'package:picakeep/components/tag_actions.dart';
import 'blocked_comic_placeholder.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/work_cover_provider.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/pixiv_detail_preview.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/network/app_dio.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/network/pixiv_network/pixiv_parsing.dart';
import 'package:picakeep/pages/online_comic/pixiv_detail_pager.dart';
import 'online_comic_context_menu.dart';

/// 在线列表卡片的固定高度（164dp 基线，与搜索页/网络收藏页一致）。
const double onlineComicListItemHeight = 164;

/// EH metadata needs extra vertical room when accessibility text grows; every
/// other source retains its established 164dp card.
double onlineComicHeight(BuildContext context, BaseComic comic) => comic
        is EhGalleryBrief
    ? 208 + (MediaQuery.textScalerOf(context).scale(14) - 14).clamp(0, 42) * 5
    : onlineComicListItemHeight;

/// 封面 provider 实例缓存。
///
/// 复用实例减少列表构建时的小对象分配；图片是否命中由 obtainKey 的相等性决定。
/// 实例表和 StreamImageProvider 的图片键必须包含同一份 headers 摘要，避免相同
/// URL 在不同账号下误用解码结果或原始字节（磁盘层也按鉴权头隔离）。
final Map<String, ImageProvider> _coverProviderCache =
    <String, ImageProvider>{};

const int _coverProviderCacheLimit = 128;

/// 测试用：清空封面 provider 缓存。
@visibleForTesting
void clearOnlineCoverProviderCache() => _coverProviderCache.clear();

/// 偏好类 cookie：会影响站点行为/内容警告，但不改变作品身份。
///
/// EH 的 `getCookies()` 会在每次 HTML 请求前后把 `nw` 写成 0/1（`sp` 随用户
/// 内容过滤设置），若把它们算进封面身份摘要，滚动到分页边界时一次页面重建
/// 就会让所有可见封面换身份、整块重建并闪一下（2026-12-03，16 号 §39/§40）。
const Set<String> _volatileIdentityCookies = {'nw', 'sp'};

/// 身份摘要用的请求头哈希（不用于实际请求）。
///
/// 与原始头不同，这里对 `Cookie` 头做稳定化：按 `name=value` 拆分、剔除
/// [volatileIdentityCookies]、排序后再哈希；其余头按名称排序。实际发送的
/// 请求头保持原样，鉴权不受影响。
String _headersKey(Map<String, String> headers) {
  final entries = <List<String>>[];
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() != 'cookie') {
      entries.add([entry.key, entry.value]);
      continue;
    }
    final pairs = <String>[];
    for (final raw in entry.value.split(';')) {
      final part = raw.trim();
      if (part.isEmpty) continue;
      final index = part.indexOf('=');
      if (index <= 0) continue;
      final name = part.substring(0, index).trim();
      if (_volatileIdentityCookies.contains(name)) continue;
      pairs.add('$name=${part.substring(index + 1).trim()}');
    }
    pairs.sort();
    entries.add(['cookie', pairs.join('; ')]);
  }
  entries.sort((a, b) => a[0].compareTo(b[0]));
  return sha256.convert(utf8.encode(jsonEncode(entries))).toString();
}

/// 测试用：暴露身份摘要算法，验证偏好 cookie/顺序不影响结果。
@visibleForTesting
String debugOnlineCoverHeadersKey(Map<String, String> headers) =>
    _headersKey(headers);


ImageProvider _cachedCoverProvider(String key, ImageProvider Function() build) {
  final cached = _coverProviderCache[key];
  if (cached != null) return cached;
  // 上限保护：正常浏览远达不到，避免异常数据把缓存撑大。
  if (_coverProviderCache.length >= _coverProviderCacheLimit) {
    _coverProviderCache.remove(_coverProviderCache.keys.first);
  }
  final provider = build();
  _coverProviderCache[key] = provider;
  return provider;
}

/// 列表封面失败上报的有界去重集合（同一 `source|id|url` 只记一条）。
final Set<String> _reportedCoverFailures = <String>{};

/// 测试用：清空列表封面上报去重。
@visibleForTesting
void clearReportedOnlineCoverFailures() => _reportedCoverFailures.clear();

/// 记录一次网络封面失败；只写 source/id/url/type/error，不写 headers/Cookie。
///
/// 日志标题固定为 `OnlineCover`，与应用内「设置 → 日志」的过滤词一致。
void reportOnlineCoverFailure(
    ComicSource source, BaseComic comic, Object error) {
  final url = comic.cover;
  final key = '${source.key}|${comic.id}|$url';
  if (!_reportedCoverFailures.add(key)) return;
  if (_reportedCoverFailures.length > 64) {
    _reportedCoverFailures.remove(_reportedCoverFailures.first);
  }
  final detail = NetworkLogRedactor.redactText(error.toString());
  LogManager.addLog(
    LogLevel.warning,
    'OnlineCover',
    'source=${source.key} id=${comic.id} url=$url '
        'type=${error.runtimeType} error=$detail',
  );
}

/// 构造带请求头身份的图片 provider；作品身份明确时优先查找本地封面。
/// 头像和正文等无作品身份调用仍复用通用网络缓存，不登记为封面实体。
ImageProvider onlineCoverProvider({
  required String url,
  Map<String, String> headers = const <String, String>{},
  CoverIdentity? identity,
  CoverOwnerKind? requestCategory,
}) {
  // 身份和异步请求共享同一快照，调用方后续修改 Map 不能改变已创建的请求。
  final requestHeaders = Map<String, String>.unmodifiable(headers);
  final key =
      'cover|${identity?.key}|$url|${_headersKey(requestHeaders)}|${requestCategory?.name}|${CoverCache.instance.viewRevision}|${App.onlineCoverResolutionKey(identity)}|${App.serviceConfigVersion.value}|${App.serviceRuntimeVersion.value}';
  return _cachedCoverProvider(
    key,
    () => identity == null
        ? StreamImageProvider.withProgress(
            () => OnlineImageManager.instance
                .getImage(url, headers: requestHeaders),
            key)
        : WorkCoverProvider(
            key: key,
            identity: identity,
            url: url,
            requestCategory: requestCategory,
            headersBuilder: (_) => requestHeaders),
  );
}

/// 在线列表与详情共用作品入口，声明式源继续使用受限 transport。
/// 其他源的自定义 provider 保留原能力；普通源按同一份请求头快照请求和去重。
ImageProvider onlineComicCoverProvider({
  required ComicSource source,
  required BaseComic comic,
  Map<String, String>? headers,
  CoverOwnerKind? requestCategory,
  ValueChanged<String>? observeBranch,
}) {
  final url = comic.cover;
  final runtime = DeclarativeSources.runtimes[source.key];
  final builder = source.imageProviderBuilder;
  if (builder != null && runtime == null) {
    try {
      final provider = builder(url);
      if (CoverObservation.enabled) observeBranch?.call('custom-builder');
      return provider;
    } catch (error) {
      LogManager.addLog(
        LogLevel.warning,
        'OnlineCoverBuilder',
        'source=${source.key} url=$url type=${error.runtimeType}',
      );
    }
  }
  final effectiveHeaders = headers ??
      source.imageHeadersBuilder?.call(comic) ??
      const <String, String>{};
  final identity = CoverIdentity.fromSource(source.key, comic.id,
      installationId: runtime?.installationId);
  final requestHeaders = Map<String, String>.unmodifiable(effectiveHeaders);
  final key =
      'work|${identity?.key}|$url|${runtime?.scope}|${_headersKey(requestHeaders)}|${requestCategory?.name}|${CoverCache.instance.viewRevision}|${App.onlineCoverResolutionKey(identity)}|${App.serviceConfigVersion.value}|${App.serviceRuntimeVersion.value}';
  final provider = _cachedCoverProvider(
      key,
      () => WorkCoverProvider(
          key: key,
          identity: identity,
          url: url,
          candidates: [comic.id],
          requestCategory: requestCategory,
          headersBuilder: (_) => requestHeaders));
  if (CoverObservation.enabled) {
    observeBranch?.call(runtime == null ? 'shared-key' : 'declarative');
  }
  return provider;
}

/// Carries the exact first-frame provider when available; cold entries request
/// only the bounded thumbnail, not a fabricated original or work-detail URL.
/// Any API-provided raw cover is decode-bounded with fit; never upscaled.
PixivDetailPreview? onlinePixivDetailPreview(
    ComicSource source, BaseComic comic) {
  if (source.key.toLowerCase() != 'pixiv' || comic.id.isEmpty) return null;
  final urls = pixivWaterfallThumbUrls(comic.cover);
  if (urls.isEmpty) return null;
  final account = pixivDetailAccountIdentity(source);
  final headers = Map<String, String>.unmodifiable(
      source.imageHeadersBuilder?.call(comic) ?? const <String, String>{});
  final ready = PixivDetailPreviewRegistry.shared.lookup(
    workId: comic.id,
    coverUrl: comic.cover,
    headers: headers,
    accountIdentity: account,
  );
  final brief = comic is PixivComicBrief ? comic : null;
  final width = brief?.width ?? 0;
  final height = brief?.height ?? 0;
  final dimensionsKnown = width > 0 && height > 0;
  return PixivDetailPreview(
    workId: comic.id,
    provider: ready ??
        ResizeImage(
            onlineCoverProvider(
                url: urls.first,
                headers: headers,
                identity: CoverIdentity.fromSource(source.key, comic.id)),
            width: 360,
            height: 360,
            policy: ResizeImagePolicy.fit),
    fallbackProvider: urls.length > 1
        ? ResizeImage(
            onlineCoverProvider(
                url: urls.last,
                headers: headers,
                identity: CoverIdentity.fromSource(source.key, comic.id)),
            width: 360,
            height: 360,
            policy: ResizeImagePolicy.fit)
        : null,
    aspectRatio: dimensionsKnown ? width / height : .75,
    aspectRatioKnown: dimensionsKnown,
    pageCount: brief?.pageCount ?? 0,
    authorAvatarUrl: brief?.authorAvatar ?? '',
    accountIdentity: account,
    ownerIsCurrent: () => pixivDetailAccountIdentity(source) == account,
  );
}

/// 诊断沿用现有作品 canonical 身份；不可归一化时保留明确来源与原 ID 的摘要。
String onlineCoverObservationId(ComicSource source, BaseComic comic) =>
    CoverIdentity.fromSource(source.key, comic.id,
            installationId:
                DeclarativeSources.runtimes[source.key]?.installationId)
        ?.key ??
    jsonEncode([source.key, comic.id]);

/// 在线列表条目卡片。搜索页与探索页共用同一实现，保证两处观感与跳转一致。
class OnlineComicListItem extends StatelessWidget {
  const OnlineComicListItem({
    super.key,
    required this.source,
    required this.comic,
    this.onTap,
    this.onLongPress,
    this.onBatchDownload,
    this.trailing,
    this.highlighted = false,
    this.requestCategory,
  });

  final ComicSource source;
  final BaseComic comic;

  /// 自定义点击行为；为空时默认打开该源详情页。
  final void Function()? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onBatchDownload;

  /// 卡片右侧附加内容（探索页用于"已屏蔽"占位说明）。
  final Widget? trailing;

  /// 是否处于高亮态（探索页用于"已屏蔽"占位）。
  final bool highlighted;
  final CoverOwnerKind? requestCategory;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
      valueListenable: tagTranslationChanges,
      builder: (context, _, __) => _buildContent(context));
  Widget _buildContent(BuildContext context) {
    if (highlighted) {
      return BlockedComicPlaceholder(height: onlineComicHeight(context, comic));
    }
    if (needsBlockingTranslation(comic)) {
      return TagBlockingPendingPlaceholder(
          height: onlineComicHeight(context, comic));
    }
    final cardConfig = readSearchComicTileDisplayConfig(source.key);
    final authors = resolveSourceAuthors(
      source: source.key,
      flatTags: comic.tags,
      fallbackAuthor: comic.subTitle,
    ).join(', ');
    final infoLine = displaySourceInfoLine(
      source: source.key,
      comicId: comic.id,
      description: comic is EhGalleryBrief && comic.description == 'Unknown'
          ? ''
          : comic.description,
      showId: cardConfig.showId && source.key != 'nhentai',
    );

    return SizedBox(
      height: onlineComicHeight(context, comic),
      // 「已屏蔽」才套一层降低不透明度；未屏蔽时不额外产生合成层
      // （搜索页每个条目都会走到这里，无谓的 Opacity 是纯开销）。
      child: ValueListenableBuilder<int>(
          valueListenable: tagTranslationChanges,
          builder: (context, _, __) {
            final locale =
                Localizations.maybeLocaleOf(context) ?? const Locale('zh');
            if (locale.languageCode == 'zh' &&
                {'ehentai', 'nhentai'}.contains(source.key)) {
              final traditional = locale.scriptCode == 'Hant' ||
                  {'TW', 'HK', 'MO'}.contains(locale.countryCode);
              unawaited((traditional
                      ? loadTagTranslationsTW()
                      : loadTagTranslations())
                  .catchError((_) {}));
            }
            final tile = _buildTile(context, cardConfig, authors, infoLine);
            return tile;
          }),
    );
  }

  Widget? _ehMetadata(EhGalleryBrief brief) {
    final languages = brief.tags
        .where((tag) => tag.toLowerCase().startsWith('language:'))
        .map((tag) => tag.substring(tag.indexOf(':') + 1))
        .where((v) => v.isNotEmpty)
        .toSet();
    final values = [
      if (brief.starsKnown) '评分 ${brief.stars} / 5',
      if (languages.isNotEmpty) '语言 ${languages.join(', ')}'
    ];
    if (values.isEmpty) return null;
    return Semantics(
        label: values.join('，'), child: Text(values.join(' · '), maxLines: 2));
  }

  Widget _buildTile(
    BuildContext context,
    ComicTileDisplayConfig cardConfig,
    String authors,
    String infoLine,
  ) {
    final coverAccount = pixivDetailAccountIdentity(source);
    final coverId = comic.id;
    final coverUrl = comic.cover;
    final runtime = DeclarativeSources.runtimes[source.key];
    final hasCustomBuilder =
        source.imageProviderBuilder != null && runtime == null;
    // Capture headers once so provider loading and display identity use the same account scope.
    final coverHeaders = hasCustomBuilder
        ? const <String, String>{}
        : Map<String, String>.unmodifiable(
            source.imageHeadersBuilder?.call(comic) ??
                const <String, String>{});
    // 容器 key 只做「几何锚点」：用稳定作品键，不把请求头/版本等展示身份串
    // 挂到 Container 上，否则任何身份抖动都会把整个封面子树（含 gapless/动效
    // 状态）销毁重建（2026-12-03，16 号 §39/§40）。
    final coverAnchorKey =
        ValueKey<String>('online-cover-${source.key}-${comic.id}');
    String? observedBranch;
    final observationId = CoverObservation.enabled
        ? onlineCoverObservationId(source, comic)
        : null;
    final coverProvider = onlineComicCoverProvider(
      source: source,
      comic: comic,
      headers: hasCustomBuilder ? null : coverHeaders,
      requestCategory: requestCategory,
      observeBranch:
          CoverObservation.enabled ? (branch) => observedBranch = branch : null,
    );
    if (CoverObservation.enabled) {
      CoverObservation.observeProvider(context, coverProvider,
          action: 'online-list',
          phase: 'provider',
          canonicalId: observationId,
          detail: observedBranch ?? 'unknown');
    }
    final tile = DownloadedComicTile(
      coverObservationId: observationId,
      favoriteTarget: comic.id,
      favoriteType: switch (source.key) {
        'picacg' => FavoriteType.picacg,
        'jm' => FavoriteType.jm,
        'ehentai' => FavoriteType.ehentai,
        'nhentai' => FavoriteType.nhentai,
        // 第十八轮新增源：命中专属 FavoriteType，避免落到 hashCode 兜底
        // 后与本地收藏里真实写入的 key 对不上（表现为卡片永远不显示已收藏）。
        'pixiv' => FavoriteType.pixiv,
        'komiic' => FavoriteType.komiic,
        _ => FavoriteType(source.key.hashCode),
      },
      cardDisplayConfig: cardConfig,
      idColorKey: readComicTileDisplaySettings().idColor,
      name: comic.title,
      authorMaxLines: comic is EhGalleryBrief ? 2 : 1,
      coverMaxWidthFraction: comic is EhGalleryBrief ? .32 : null,
      author: comic is EhGalleryBrief
          ? [
              if ((comic as EhGalleryBrief).uploader.isNotEmpty)
                '上传者: ${(comic as EhGalleryBrief).uploader}',
              if (authors.isNotEmpty) '作者: $authors'
            ].join('\n')
          : authors,
      imagePath: File(''),
      imageProvider: coverProvider,
      // Resolution may refresh after a download while this visible work keeps its frame identity.
      coverKey: coverAnchorKey,
      gaplessCoverPlayback: true,
      onCoverError: (error, _) =>
          reportOnlineCoverFailure(source, comic, error),
      onCoverReady: source.key != 'pixiv'
          ? null
          : (provider) {
              if (!context.mounted ||
                  pixivDetailAccountIdentity(source) != coverAccount ||
                  comic.id != coverId ||
                  comic.cover != coverUrl) {
                return;
              }
              PixivDetailPreviewRegistry.shared.rememberReady(
                workId: coverId,
                coverUrl: coverUrl,
                headers: coverHeaders,
                accountIdentity: coverAccount,
                provider: provider,
              );
            },
      type: comic is EhGalleryBrief &&
              (comic as EhGalleryBrief).type.isNotEmpty &&
              (comic as EhGalleryBrief).type != 'Unknown'
          ? (comic as EhGalleryBrief).type
          : null,
      tag: comic.tags
          .map((tag) => displayOnlineTag(tag, source.key,
              Localizations.maybeLocaleOf(context) ?? const Locale('zh')))
          .toList(),
      size: infoLine,
      descriptionLeading: comic is EhGalleryBrief
          ? _ehMetadata(comic as EhGalleryBrief)
          : source.key == 'nhentai' && cardConfig.showId
              ? Text('ID: ${comic.id}')
              : null,
      onTap: onTap ?? () => openOnlineComic(context, source, comic),
      onLongTap: onLongPress ?? () => showComicBlocking(context, comic),
      onSecondaryTap: (details) => showOnlineComicContextMenu(
        context: context,
        comic: comic,
        globalPosition: details.globalPosition,
        onBatchDownload: onBatchDownload,
      ),
    );
    final trailingWidget = trailing;
    if (trailingWidget == null) return tile;
    // [trailing] 必须**真的渲染**：卡片本身没有该插槽，靠 Stack 叠一个角标。
    // 放在右上角是为了不遮标题/标签/描述/id 这些既有信息位。
    return Stack(
      children: <Widget>[
        tile,
        Positioned(
          top: 4,
          right: 6,
          child: DefaultTextStyle.merge(
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: Theme.of(context).colorScheme.error,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            child: trailingWidget,
          ),
        ),
      ],
    );
  }
}

/// 打开在线详情页：统一走源注册的 [ComicSource.comicPageBuilder]。
///
/// 探索页**不得**另写一套按源 switch 的跳详情代码；搜索页与探索页共用本函数。
///
/// 转场统一用 [AppPageRoute]（与搜索页改造前一致）：它有项目统一的滑动转场与
/// 桌面/移动端一致的边缘返回手势；换成 `MaterialPageRoute` 会静默丢掉这两项。
Future<void> openOnlineComic(
    BuildContext context, ComicSource source, BaseComic comic,
    {PixivDetailSession? detailSession}) async {
  // JS 源兜底：源注册表里没有详情构造器时（如装源后尚未刷新注册），
  // 按 jsKey 直接取 JS 源统一入口；声明式/内置源仍走 [source.comicPageBuilder]。
  final jsKey = jsKeyOfSourceKey(source.key);
  final builder = source.comicPageBuilder ??
      (jsKey == null ? null : ComicSource.jsComicPageBuilderFor(jsKey));
  if (builder == null) return;
  if (source.key == 'pixiv' && detailSession != null) {
    await openPixivDetailSession(context, detailSession, 'online:${comic.id}');
    return;
  }
  await Navigator.of(context)
      .push<void>(AppPageRoute(builder: (_) => builder(comic)));
}

PixivDetailEntry onlinePixivDetailEntry(ComicSource source, BaseComic comic) =>
    PixivDetailEntry(
      key: 'online:${comic.id}',
      comicId: comic.id,
      builder: (_) => source.comicPageBuilder!(comic),
      preview: onlinePixivDetailPreview(source, comic),
      isBlocked: () =>
          findBlockingKeyword(comic,
              keywords: readBlockingKeywords(),
              translateTag: (tag) =>
                  lookupTagTranslation(tag, 'tags').displayText) !=
          null,
    );

String pixivDetailAccountIdentity(ComicSource source) =>
    source.data['token']?.toString() ?? '';

/// 关键词屏蔽匹配（探索列表展示层用）。
///
/// 语义对照原项目 `comic_tile.dart: isBlocked`：
/// 标题 / 副标题 / 描述 contains，原标签与去 namespace 标签精确匹配，
/// 启用翻译的标签还可匹配译名。
///
/// 返回命中的第一个关键词；未命中返回 null。
String? findBlockingKeyword(
  BaseComic comic, {
  required List<String> keywords,
  String Function(String tag)? translateTag,
}) {
  if (keywords.isEmpty) return null;
  for (final word in keywords) {
    if (word.isEmpty) continue;
    if (comic.title.contains(word)) return word;
    if (comic.subTitle.contains(word)) return word;
    if (comic.description.contains(word)) return word;
    for (final rawTag in comic.tags) {
      if (rawTag == word) return word;
      final separator = rawTag.indexOf(':');
      final plain = separator > 0 ? rawTag.substring(separator + 1) : rawTag;
      if (plain == word) return word;
      if (comic.enableTagsTranslation) {
        final namespace =
            separator > 0 ? rawTag.substring(0, separator) : 'tags';
        final lookup = lookupTagTranslation(plain, namespace);
        if (lookup.translationReady &&
            lookup.found &&
            lookup.displayText == word) {
          return word;
        }
        if (translateTag != null && translateTag(rawTag) == word) return word;
      }
    }
  }
  return null;
}

/// A translated legacy blocker cannot be evaluated before the table arrives.
/// Hold only these source briefs behind a neutral, image-free placeholder.
bool needsBlockingTranslation(BaseComic comic) =>
    (comic is EhGalleryBrief || comic is NhentaiComicBrief) &&
    comic.enableTagsTranslation &&
    comic.tags.isNotEmpty &&
    !tagTranslationsReady &&
    readBlockingKeywords()
        .any((word) => RegExp(r'[\u3400-\u9fff]').hasMatch(word));

/// 读取当前屏蔽词设置。
List<String> readBlockingKeywords() =>
    List<String>.from(appdata.blockingKeyword);

/// 「完全隐藏屏蔽的作品」开关（settings[83]）。
bool readHideBlockedComics() {
  final settings = appdata.settings;
  if (83 >= settings.length) return false;
  return settings[83] == '1';
}
