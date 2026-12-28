/// 在线作品的**瀑布流卡片**（36 号）：与图集页插画卡片同一套视觉。
///
/// ## 为什么新建而不是复用 `IllustCard`
///
/// `IllustCard` 绑定的是**本地**条目（`IllustLibraryEntry` → `LocalLibraryComicItem`），
/// 它的信息区还支持用户自定义字段模板；而这里的数据是**在线** `BaseComic`
/// （封面走网络、没有本地路径、没有可配置字段）。硬套会为了一个"看起来一样"
/// 而把本地侧的模型渗进在线链路。
///
/// 所以这里只**复用视觉常量**（[illustCardGap]）与
/// 页数文案函数（`illustCardInfoPageText`），排版数值与插画卡片保持一致 ——
/// 用户看到的是同一个设计语言，而不是两套"长得像"的东西。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/pixiv_bookmark_button.dart';
import 'package:picakeep/components/comic_tag_wrap.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';

import 'package:picakeep/foundation/illust_card_info_config.dart'
    show illustCardInfoPageText;
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustAspectRatioForSize;
import 'package:picakeep/pages/local_library_illust_card.dart'
    show illustCardGap;

import 'online_comic_list_item.dart' show onlineCoverProvider;
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/components/comic_tile.dart' show CoverObservation;

/// 解码宽度的冗余系数（与 `IllustCard` 同口径）。
const double _decodeQualityScale = 1.35;
const double onlineWaterfallImageRadius = 8;

// 只记住成功使用的地址，不持有图片或卡片。屏外卡片重建时不必再从已失败的
// 派生地址开始；账号、候选或解码尺寸变化后仍按新条件选择。
final _readyCoverRenditions = <String, String>{};
const _readyCoverRenditionLimit = 128;

/// 测试隔离用：清除成功地址记录，不影响磁盘或解码缓存。
@visibleForTesting
void clearOnlineWaterfallCoverRenditions() => _readyCoverRenditions.clear();

String _renditionIdentity(
    List<String> urls, Map<String, String> headers, int? cacheWidth) {
  final sortedHeaders = headers.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  return sha256
      .convert(utf8.encode(jsonEncode([
        urls,
        cacheWidth,
        [
          for (final header in sortedHeaders) [header.key, header.value]
        ],
      ])))
      .toString();
}

void _rememberReadyRendition(
    Map<String, String> records, String identity, String url) {
  records.remove(identity);
  records[identity] = url;
  if (identical(records, _readyCoverRenditions) &&
      records.length > _readyCoverRenditionLimit) {
    records.remove(records.keys.first);
  }
}

/// 在线作品的瀑布流卡片：**近无边框大图 + 底部标题/作者/页数**。
///
/// [aspectRatio] 由调用方按作品的 `width/height` 算好传进来（缺失时走
/// [illustAspectRatioForSize] 的 3:4 占位）—— 这样瀑布流在图片加载完之前
/// 就能排好版，不会出现"先按占位比例渲染、图到位后再跳一下"。
class OnlineWaterfallCard extends StatelessWidget {
  const OnlineWaterfallCard({
    this.coverIdentity,
    this.requestCategory,
    super.key,
    required this.title,
    required this.cover,
    this.fallbackCover,
    this.coverCandidatesBuilder,
    this.coverRenditions,
    this.onCoverReady,
    required this.imageHeaders,
    required this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
    this.author = '',
    this.pageCount = 0,
    this.width,
    this.height,
    this.tags = const <String>[],
    this.tagConfig = WaterfallTagDisplayConfig.defaults,
    this.authorAvatarUrl = '',
    this.showAuthorAvatar = false,
    this.onAuthorTap,
    this.isFavorited = false,
    this.favoriteStateKnown = true,
    this.onToggleFavorite,
    this.favoriteEnabled = true,
    this.favoriteBusy = false,
    this.favoriteStyle = WaterfallFavoriteStyle.defaults,
    this.pixivBookmarkAnimations = false,
    this.favoriteIdentity,
    this.favoriteVisualEpoch,
    this.favoriteFeedbackCurrent = true,
    this.favoriteEvent,
  });

  final String title;
  final CoverIdentity? coverIdentity;
  final CoverOwnerKind? requestCategory;

  /// 封面 URL。**调用方应已用 `pixivProportionalThumbUrl` 换成保持比例的版本**，
  /// 否则方图会被 `contain` 缩在格子中间（四周留白）。
  final String cover;

  /// Original API thumbnail, tried once if a derived proportional URL fails.
  final String? fallbackCover;

  /// Optional rendition selection using the actual physical longest-edge budget.
  /// Non-Pixiv callers keep the original cover plus single API fallback.
  final List<String> Function(double targetLongestEdge)? coverCandidatesBuilder;

  /// 可由列表持有成功候选地址，寿命随当前已加载条目；只保存摘要与 URL。
  /// 调用方负责刷新、换账号/文件夹时替换 Map。未传入时使用全局 128 项记录。
  final Map<String, String>? coverRenditions;

  /// frameBuilder 取得帧时报告；是否上屏由渲染采样另判。
  final ValueChanged<ImageProvider<Object>>? onCoverReady;

  /// 防盗链头（Pixiv 的 `i.pximg.net` 缺 Referer 会直接 403）。
  final Map<String, String> imageHeaders;

  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final ValueChanged<Offset>? onSecondaryTap;
  final String author;

  /// 页数；`<= 1` 或 `0` 时**不显示**（与图集页卡片同一规则）。
  final int pageCount;

  /// 原图宽高；用于算真实比例（缺失时按 3:4 占位）。
  final int? width;
  final int? height;
  final List<String> tags;
  final WaterfallTagDisplayConfig tagConfig;
  final String authorAvatarUrl;
  final bool showAuthorAvatar;
  final VoidCallback? onAuthorTap;
  final bool isFavorited;
  final bool favoriteStateKnown;
  final VoidCallback? onToggleFavorite;
  final bool favoriteEnabled;
  final bool favoriteBusy;
  final WaterfallFavoriteStyle favoriteStyle;
  final bool pixivBookmarkAnimations;
  final Object? favoriteIdentity;
  final Object? favoriteVisualEpoch;
  final bool favoriteFeedbackCurrent;
  final PixivBookmarkEvent? favoriteEvent;

  /// 格子比例（恒为正有限数）。
  double get aspectRatio => illustAspectRatioForSize(width, height);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pagesText = illustCardInfoPageText(pageCount);
    final card = Padding(
      padding: const EdgeInsets.all(illustCardGap),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        onLongPress: onLongPress,
        onSecondaryTap: onSecondaryTap == null ? onLongPress : null,
        onSecondaryTapUp: onSecondaryTap == null
            ? null
            : (details) => onSecondaryTap!(details.globalPosition),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _imageArea(context),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (title.trim().isNotEmpty)
                    Text(
                      title.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                      ),
                    ),
                  // 作者与页数合并成一行（用 `_` 连接，与下载产物名的记号一致）：
                  // 在线列表的宽度只有半屏，两行文字会把卡片撑得比图还高。
                  if (showAuthorAvatar)
                    _authorRow(context, pagesText)
                  else if (author.trim().isNotEmpty || pagesText.isNotEmpty)
                    Text(
                      <String>[
                        if (author.trim().isNotEmpty) author.trim(),
                        if (pagesText.isNotEmpty) pagesText,
                      ].join('_'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.2,
                      ),
                    ),
                  if (tagConfig.showTags)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: ComicTagWrap(
                        tags: tags
                            .map((tag) => tag.trim())
                            .where((tag) => tag.isNotEmpty)
                            .toSet()
                            .toList(),
                        maxRows: tagConfig.maxTagRows,
                        reserveRows: tagConfig.maxTagRows != null,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return _withCoverMotion(context, card);
  }

  Widget _withCoverMotion(BuildContext context, Widget child) {
    final scope = CoverMotionScope.maybeOf(context);
    if (scope == null || !scope.enabled) return child;
    final style =
        scope.settings?.waterfall ?? CoverMotionStyleSettings.waterfallDefaults;
    // 回退串不要包含封面 URL：同一作品的封面会随 probe/换档变化，
    // 换档不应改变入场身份（否则已播卡会重播 V4 整卡入场）。
    final itemId = coverIdentity?.key ?? 'waterfall|$title|$author';
    return CoverMotionEntrance(
      itemId: itemId,
      variant: style.entrance.variant,
      isList: false,
      v4Tuning: style.v4Tuning,
      entranceEnabled: scope.enabled && style.entranceEnabled,
      playOnce: true,
      entranceMotionOnly: true,
      child: child,
    );
  }

  Widget _imageArea(BuildContext context) {
    final radius = BorderRadius.circular(onlineWaterfallImageRadius);
    final stack = Stack(
      fit: StackFit.expand,
      clipBehavior: pixivBookmarkAnimations ? Clip.none : Clip.hardEdge,
      children: [
        if (pixivBookmarkAnimations)
          ClipRRect(borderRadius: radius, child: _buildImage(context))
        else
          _buildImage(context),
        if (onToggleFavorite != null)
          Positioned(right: 0, bottom: 0, child: _favoriteButton(context)),
      ],
    );
    return AspectRatio(
      aspectRatio: aspectRatio,
      child: pixivBookmarkAnimations
          ? stack
          : ClipRRect(borderRadius: radius, child: stack),
    );
  }

  Widget _favoriteButton(BuildContext context) {
    if (pixivBookmarkAnimations) {
      return PixivBookmarkButton(
        key: const ValueKey('waterfall-favorite'),
        isBookmarked: isFavorited,
        stateKnown: favoriteStateKnown,
        busy: favoriteBusy,
        enabled: favoriteEnabled,
        active: favoriteFeedbackCurrent,
        identity: favoriteIdentity,
        visualEpoch: favoriteVisualEpoch,
        event: favoriteEvent,
        onPressed: onToggleFavorite,
        activeColor: favoriteStyle.favoriteColor(context),
        inactiveColor: favoriteStyle.inactiveColor,
        shadows: [
          Shadow(color: Colors.black.withValues(alpha: .6), blurRadius: 2)
        ],
      );
    }
    return _staticFavoriteButton(context);
  }

  Widget _staticFavoriteButton(BuildContext context) => Semantics(
        key: const ValueKey('waterfall-favorite'),
        container: true,
        button: true,
        enabled: favoriteEnabled && !favoriteBusy,
        toggled: favoriteStateKnown ? isFavorited : null,
        label: favoriteBusy
            ? favoriteStateKnown
                ? '正在更新收藏'
                : '正在读取收藏状态'
            : !favoriteStateKnown
                ? '切换平台收藏'
                : isFavorited
                    ? '取消平台收藏'
                    : '加入平台收藏',
        onTap: favoriteBusy || !favoriteEnabled ? null : onToggleFavorite,
        child: ExcludeSemantics(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            // A disabled heart still consumes taps so they cannot open details.
            onTap: favoriteBusy || !favoriteEnabled ? () {} : onToggleFavorite,
            child: SizedBox(
              width: 48,
              height: 48,
              child: Icon(
                favoriteBusy || isFavorited
                    ? Icons.favorite
                    : Icons.favorite_border,
                key: favoriteBusy
                    ? const ValueKey('waterfall-favorite-progress')
                    : null,
                size: 22,
                color: favoriteBusy
                    ? favoriteStyle.favoriteColor(context).withValues(alpha: .5)
                    : isFavorited
                        ? favoriteStyle.favoriteColor(context)
                        : favoriteStyle.inactiveColor,
                shadows: [
                  Shadow(
                    color:
                        Colors.black.withValues(alpha: favoriteBusy ? .3 : .6),
                    blurRadius: 2,
                  ),
                ],
              ),
            ),
          ),
        ),
      );

  Widget _authorRow(BuildContext context, String pagesText) {
    final name = author.trim().isEmpty ? '未知作者' : author.trim();
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          ExcludeSemantics(child: _avatar(context, name)),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    height: 1.2,
                  ),
            ),
          ),
          if (pagesText.isNotEmpty)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 4),
              child: Text(pagesText,
                  style: Theme.of(context).textTheme.labelSmall),
            ),
        ],
      ),
    );
    if (onAuthorTap == null) return row;
    return Semantics(
      key: const ValueKey('waterfall-author'),
      label: '查看作者 $name',
      button: true,
      onTap: onAuthorTap,
      child: ExcludeSemantics(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onAuthorTap,
          child: row,
        ),
      ),
    );
  }

  Widget _avatar(BuildContext context, String name) {
    final fallback = ColoredBox(
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: Center(
        child: Text(name.characters.first,
            style: Theme.of(context).textTheme.labelSmall),
      ),
    );
    final url = authorAvatarUrl.trim();
    final decodeSize =
        (20 * MediaQuery.devicePixelRatioOf(context)).round().clamp(20, 60);
    return SizedBox(
      key: const ValueKey('waterfall-avatar'),
      width: 20,
      height: 20,
      child: ClipOval(
        child: url.isEmpty
            ? fallback
            : Image(
                image: ResizeImage.resizeIfNeeded(
                  decodeSize,
                  decodeSize,
                  onlineCoverProvider(url: url, headers: imageHeaders),
                ),
                fit: BoxFit.cover,
                frameBuilder: (context, child, frame, synchronous) =>
                    frame != null || synchronous ? child : fallback,
                errorBuilder: (context, error, stackTrace) => fallback,
              ),
      ),
    );
  }

  Widget _buildImage(BuildContext context) {
    if (cover.trim().isEmpty) {
      return _placeholder(context);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final devicePixelRatio =
            MediaQuery.of(context).devicePixelRatio.clamp(1.0, 3.0).toDouble();
        final width = constraints.maxWidth;
        final decodeWidth = width.isFinite && width > 0
            ? width * devicePixelRatio * _decodeQualityScale
            : 0.0;
        final cacheWidth = decodeWidth > 0 ? decodeWidth.round() : null;
        final longestEdge =
            aspectRatio < 1 ? decodeWidth / aspectRatio : decodeWidth;
        final urls = (coverCandidatesBuilder?.call(longestEdge) ??
                [cover, if (fallbackCover != null) fallbackCover!])
            .map((url) => url.trim())
            .where((url) => url.isNotEmpty)
            .toSet()
            .take(3)
            .toList();
        if (urls.isEmpty) return _placeholder(context);
        final primary = urls.first;
        final records = coverRenditions ?? _readyCoverRenditions;
        final identity = _renditionIdentity(urls, imageHeaders, cacheWidth);
        // 同作品切换解码尺寸时保留当前帧；作品、账号/服务或清理范围变化
        // 则卸载旧 Image，不能让 gaplessPlayback 带入其它范围的像素。
        final displayScope = (
          coverIdentity,
          coverRenditions,
          _renditionIdentity([cover], imageHeaders, null),
          requestCategory,
          favoriteIdentity,
          App.serviceConfigVersion.value,
          App.serviceRuntimeVersion.value,
          ComicSource.availabilityChanges.value,
          CoverCache.instance.viewRevision,
        );
        final ready = records[identity];
        if (ready != null && urls.remove(ready)) urls.insert(0, ready);
        ImageProvider<Object> providerFor(String url) {
          final provider = onlineCoverProvider(
              url: url,
              headers: imageHeaders,
              identity: coverIdentity,
              requestCategory: requestCategory);
          return cacheWidth == null
              ? provider
              : ResizeImage.resizeIfNeeded(cacheWidth, null, provider);
        }

        final scope = CoverMotionScope.maybeOf(context);
        final style = scope == null || !scope.enabled
            ? null
            : scope.settings?.waterfall ??
                CoverMotionStyleSettings.waterfallDefaults;
        return _WaterfallCoverImage(
          key: ValueKey(displayScope),
          urls: urls,
          providerFor: providerFor,
          primaryUrl: primary,
          renditionIdentity: identity,
          displayScope: displayScope,
          records: records,
          observationId: CoverObservation.enabled ? coverIdentity?.key : null,
          contentIdentity: (coverIdentity?.key ?? cover, displayScope),
          presentationEpoch: scope?.presentationEpoch ?? 0,
          lateEntranceClosed: scope?.lateEntranceClosed ?? false,
          motionStyle: style,
          onReady: onCoverReady,
          onRenditionReady: (url) {
            if (url != primary) {
              _rememberReadyRendition(records, identity, url);
            }
          },
          loadingBuilder: (context) => _placeholder(context, loading: true),
          errorBuilder: _placeholder,
        );
      },
    );
  }

  Widget _placeholder(BuildContext context, {bool loading = false}) {
    final colorScheme = Theme.of(context).colorScheme;
    return Semantics(
      label: loading ? '正在加载封面' : '封面加载失败',
      child: ColoredBox(
        color: colorScheme.secondaryContainer,
        child: Icon(
          loading ? Icons.image_outlined : Icons.image_not_supported_outlined,
          size: 22,
          color: colorScheme.onSecondaryContainer,
        ),
      ),
    );
  }
}

/// 仅保留当前 Image 自己的已解码帧，不保活屏外卡片或另存像素。
class _WaterfallCoverImage extends StatefulWidget {
  const _WaterfallCoverImage({
    super.key,
    required this.urls,
    required this.providerFor,
    required this.primaryUrl,
    required this.renditionIdentity,
    required this.displayScope,
    required this.records,
    this.observationId,
    required this.contentIdentity,
    required this.presentationEpoch,
    required this.lateEntranceClosed,
    required this.motionStyle,
    required this.onReady,
    required this.onRenditionReady,
    required this.loadingBuilder,
    required this.errorBuilder,
  });

  final List<String> urls;
  final ImageProvider<Object> Function(String url) providerFor;
  final String primaryUrl;
  final String renditionIdentity;
  final Object displayScope;
  final Map<String, String> records;
  final String? observationId;
  final Object contentIdentity;
  final int presentationEpoch;

  /// 首屏入场窗口是否已关闭（用户已滚动或超时）。false 表示用户还没开始
  /// 滚动，此时首次展示的卡即使图片来自同步缓存也播封面过渡。
  final bool lateEntranceClosed;
  final CoverMotionStyleSettings? motionStyle;
  final ValueChanged<ImageProvider<Object>>? onReady;
  final ValueChanged<String> onRenditionReady;
  final WidgetBuilder loadingBuilder, errorBuilder;

  @override
  State<_WaterfallCoverImage> createState() => _WaterfallCoverImageState();
}

class _WaterfallCoverImageState extends State<_WaterfallCoverImage> {
  int _activeIndex = 0;
  bool _hasFrame = false;
  bool _allFailed = false;
  bool _failureUpdateScheduled = false;
  int _providerRevision = 0;
  int _failureCallbackToken = 0;
  Widget? _lastFrameChild;

  String get _url => widget.urls[_activeIndex];
  ImageProvider<Object> get _provider => widget.providerFor(_url);

  @override
  void didUpdateWidget(covariant _WaterfallCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.displayScope != widget.displayScope) {
      _activeIndex = 0;
      _hasFrame = false;
      _lastFrameChild = null;
      _allFailed = false;
      _failureUpdateScheduled = false;
      _providerRevision++;
      _failureCallbackToken++;
      return;
    }
    final previousIndex = _activeIndex;
    final previousUrl = previousIndex < oldWidget.urls.length
        ? oldWidget.urls[previousIndex]
        : null;
    final nextIndex =
        previousUrl == null ? -1 : widget.urls.indexOf(previousUrl);
    if (nextIndex < 0) {
      _activeIndex = 0;
    } else {
      _activeIndex = nextIndex;
    }
    if (!listEquals(oldWidget.urls, widget.urls)) {
      _allFailed = false;
    }
    final previousProvider = previousIndex < oldWidget.urls.length
        ? oldWidget.providerFor(oldWidget.urls[previousIndex])
        : null;
    if (previousProvider != _provider ||
        !listEquals(oldWidget.urls, widget.urls)) {
      _providerRevision++;
      _failureCallbackToken++;
      _failureUpdateScheduled = false;
      if (_allFailed && previousProvider != _provider) {
        _activeIndex = 0;
        _allFailed = false;
      }
    }
  }

  void _advanceAfterFailure(String failedUrl, int providerRevision) {
    if (_failureUpdateScheduled) return;
    _failureUpdateScheduled = true;
    final callbackToken = ++_failureCallbackToken;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (callbackToken != _failureCallbackToken) return;
      _failureUpdateScheduled = false;
      if (!mounted ||
          _providerRevision != providerRevision ||
          _url != failedUrl) {
        return;
      }
      if (_activeIndex + 1 < widget.urls.length) {
        if (widget.records[widget.renditionIdentity] == failedUrl) {
          widget.records.remove(widget.renditionIdentity);
        }
        setState(() => _activeIndex++);
      } else {
        setState(() => _allFailed = true);
      }
    });
  }

  Widget _buildImage(ValueChanged<bool>? onFirstFrame) {
    final imageProvider = _provider;
    final imageUrl = _url;
    final providerRevision = _providerRevision;
    return Image(
      key: ValueKey('waterfall-active-image:$imageUrl'),
      image: imageProvider,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
      frameBuilder: (context, child, frame, synchronous) {
        if (frame != null || synchronous) {
          if (CoverObservation.enabled) {
            CoverObservation.observeFrame(context, imageProvider,
                action: 'online-waterfall',
                frame: frame,
                canonicalId: widget.observationId);
          }
          onFirstFrame?.call(synchronous);
          _hasFrame = true;
          _lastFrameChild = child;
          if (imageUrl != widget.primaryUrl) widget.onRenditionReady(imageUrl);
          widget.onReady?.call(imageProvider);
        }
        // Keep the last decoded frame across same-scope provider changes.
        if (!_hasFrame) return widget.loadingBuilder(context);
        return frame != null || synchronous ? child : _lastFrameChild ?? child;
      },
      errorBuilder: (context, error, stackTrace) {
        if (CoverObservation.enabled) {
          CoverObservation.observeProvider(context, imageProvider,
              action: 'online-waterfall',
              phase: 'error',
              canonicalId: widget.observationId,
              detail: CoverObservation.digest(error.runtimeType));
        }
        _advanceAfterFailure(imageUrl, providerRevision);
        if (_activeIndex + 1 >= widget.urls.length) {
          return widget.errorBuilder(context);
        }
        return _hasFrame && _lastFrameChild != null
            ? _lastFrameChild!
            : widget.loadingBuilder(context);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_allFailed) {
      return widget.errorBuilder(context);
    }
    final style = widget.motionStyle;
    if (style == null) return _buildImage(null);
    final provider = _provider;
    return CoverMotionReadyOverlay(
      // 刷新周期变化时重建图片层，复用「首挂 epoch>0 → 重播 R1」路径；
      // 不依赖参数更新的传递顺序。
      key: ValueKey<int>(widget.presentationEpoch),
      imageProvider: provider,
      imageBuilderWithSyncInfo: (_, onFirstFrame) => _buildImage(onFirstFrame),
      contentIdentity: widget.contentIdentity,
      presentationEpoch: widget.presentationEpoch,
      placeholder: widget.loadingBuilder(context),
      variant: style.ready,
      tuning: style.readyTuning,
      radius: onlineWaterfallImageRadius,
      fit: BoxFit.contain,
      replayOnProviderChange: false,
      // 首次进入且用户还没滚动时同步热帧也播 R1（否则第一次进页面没有封面
      // 过渡）；页面刷新后（epoch>0）同样播；滚动后新出现的卡保持直接终态。
      animateSynchronousFrame: widget.presentationEpoch > 0 || !widget.lateEntranceClosed,
    );
  }
}
