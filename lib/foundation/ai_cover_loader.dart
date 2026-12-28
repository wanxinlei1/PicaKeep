import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart'
    show acquireJsRuntime;
import 'package:picakeep/comic_source/js_source/lookup.dart'
    show isJsSourceKey, jsKeyOfSourceKey;
import 'package:picakeep/comic_source/js_source/models.dart'
    show JsComicDetail;
import 'package:picakeep/comic_source/js_source/runtime_ops.dart'
    show JsSourceRuntimeOps;
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/komiic_network/komiic_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';

/// 内置 6 源的封面安全边界（127 起追加 JS 自定源，见 [AiCoverScope.capture]）。
const Set<String> _builtInCoverSources = <String>{
  'picacg',
  'jm',
  'ehentai',
  'nhentai',
  'pixiv',
  'komiic',
};

/// Capture this before the API detail read, and reject the result if an account
/// switch, source replacement or disable/re-enable happened during that read.
class AiCoverScope {
  AiCoverScope._(this._source, this._galleryLink)
      : _generation = _source.onlineGeneration,
        _identity = _accountIdentity(_source, _galleryLink);

  factory AiCoverScope.capture(String sourceKey, {String? galleryLink}) {
    // 内置 6 源 + JS 自定源（127 阶段 B）：JS 源没有 EH 的画廊链接校验，来源
    // 身份仍由 `ComicSource.requireOnline` 保证（已注册且已启用）；`isCurrent`
    // 用同一个 source 实例 + `onlineGeneration` + `_accountIdentity` 判陈旧，
    // 与内置源同口径（`_accountIdentity` 对 JS 取 `data` 里的 token/account/uid
    // 做快照，extra 为空）。
    if (!_builtInCoverSources.contains(sourceKey) &&
        !isJsSourceKey(sourceKey)) {
      throw StateError('不支持此详情来源');
    }
    if (sourceKey == 'ehentai') {
      validateAiEhGalleryLink(galleryLink ?? '');
    }
    return AiCoverScope._(ComicSource.requireOnline(sourceKey), galleryLink);
  }

  final ComicSource _source;
  final String? _galleryLink;
  final int _generation;
  final String _identity;
  bool get isCurrent {
    try {
      return identical(ComicSource.find(_source.key), _source) &&
          _source.isEnabled &&
          _source.onlineGeneration == _generation &&
          _accountIdentity(_source, _galleryLink) == _identity;
    } catch (_) {
      return false;
    }
  }
}

/// A cover may only be selected from a real, fixed built-in detail model. This
/// API deliberately has no URL/path constructor for a model tool to expose.
class AiCoverRequest {
  AiCoverRequest._(this._source, this.comicId, this.coverUrl, this.galleryLink,
      this._headers)
      : _generation = _source.onlineGeneration,
        _identity = _accountIdentity(_source, galleryLink);

  /// 按源原始详情对象构造封面请求。
  ///
  /// 内置 6 源的 raw 对象自带来源身份（`PicacgComicItem` 等）；JS 自定源的
  /// [JsComicDetail] 不自带 sourceKey（同一份详情模型不记录来源，key 还区分
  /// 大小写），**必须**由调用方传 [jsSourceKey]（已归一的 `custom_js_<key>`）。
  /// JS 封面可能要靠源 `comic.onImageLoad` 声明的 headers（Referer 等），由
  /// 调用方异步取好后经 [jsImageHeaders] 传入（生产走 [fromJsDetail]）。
  factory AiCoverRequest.fromDetail(
    Object detail, {
    String? jsSourceKey,
    Map<String, String> jsImageHeaders = const <String, String>{},
  }) {
    final String key, id, url;
    String? gallery;
    Map<String, String> headers;
    if (detail is PicacgComicItem) {
      key = 'picacg';
      id = detail.id;
      url = detail.cover;
      headers =
          ComicSource.requireOnline(key).imageHeadersBuilder?.call(detail) ??
              {};
    } else if (detail is JmComicInfo) {
      key = 'jm';
      id = detail.id;
      url = detail.coverUrl;
      headers = getJmImgHeaders();
    } else if (detail is Gallery) {
      key = 'ehentai';
      gallery = detail.link;
      validateAiEhGalleryLink(gallery);
      id = getGalleryId(gallery);
      url = detail.coverPath.replaceFirst('s.exhentai.org', 'ehgt.org');
      headers = EhNetwork().galleryHeaders(gallery);
    } else if (detail is NhentaiComic) {
      key = 'nhentai';
      id = detail.id;
      url = detail.cover;
      headers = const {'Referer': 'https://nhentai.net/'};
    } else if (detail is PixivComicInfo) {
      key = 'pixiv';
      id = detail.id;
      url = detail.coverUrl;
      headers = const {
        'Referer': 'https://www.pixiv.net/',
        'User-Agent': PixivNetwork.pixivWebUA,
      };
    } else if (detail is KomiicComicInfo) {
      key = 'komiic';
      id = detail.id;
      url = detail.coverUrl;
      headers = const {
        'Referer': 'https://komiic.com/',
        'User-Agent': KomiicNetwork.komiicUA,
      };
    } else if (detail is JsComicDetail) {
      // JS 自定源（127 阶段 B）：来源身份由工具从已归一的 source 传入，封面 URL
      // 与请求头都来自源本身；URL 仍按 `_validateCoverUrl` 只接受 https 公网
      // 地址（不放宽 AI 封面的安全边界），请求头只用于同一 URL 的图片请求
      // （`loadAiCover` 禁止重定向，头不会跟随跳到别的主机）。
      if (jsSourceKey == null || !isJsSourceKey(jsSourceKey)) {
        throw StateError('JS 详情缺少来源身份');
      }
      key = jsSourceKey;
      id = detail.id;
      url = detail.cover;
      headers = Map<String, String>.from(jsImageHeaders);
    } else {
      throw StateError('不支持此详情来源的封面');
    }
    final source = ComicSource.requireOnline(key);
    if (id.trim().isEmpty) throw StateError('详情缺少作品身份');
    _validateCoverUrl(url, key);
    return AiCoverRequest._(
        source, id, url, gallery, Map<String, String>.unmodifiable(headers));
  }

  final ComicSource _source;
  final int _generation;
  final String _identity;
  final Map<String, String> _headers;
  @visibleForTesting
  Map<String, String> get imageHeadersForTesting => _headers;
  String get sourceKey => _source.key;
  final String comicId, coverUrl;
  final String? galleryLink;

  /// The sender must also capture its detail-read identity before requesting
  /// the detail: this request captures the state after that read completed.
  bool get isCurrent {
    try {
      return identical(ComicSource.find(sourceKey), _source) &&
          _source.isEnabled &&
          _source.onlineGeneration == _generation &&
          _accountIdentity(_source, galleryLink) == _identity;
    } catch (_) {
      return false;
    }
  }

  String get _cacheIdentity => 'ai-detail-cover-v1:$sourceKey:$comicId:'
      '$_generation:$_identity:$coverUrl';

  /// JS 自定源详情的封面请求（127 阶段 B）。
  ///
  /// `JsComicDetail` 不自带 sourceKey（key 区分大小写），所以 [sourceKey] 必传
  /// （已归一的 `custom_js_<key>`）；`detail.cover` 仍按 `_validateCoverUrl` 只
  /// 接受 https 公网地址。
  ///
  /// 请求头与 JS 下载的封面预取同口径：`comic.onImageLoad(cover, comicId,
  /// chapterId)`，`chapterId` 取第一话（单本 → 空串）。取头失败 / 引擎取不到只
  /// 退回空头（没有 `onImageLoad` 的源本来就不要头；裸 URL 可能 403），不阻断
  /// 封面请求，更不阻断详情文本。真正的图片请求仍由 `loadAiCover` 走
  /// `OnlineImageManager`（禁重定向 / 8MiB / 16Mp / 缓存身份与 `isCurrent`）。
  ///
  /// 已知边界（127.5）：
  /// - 只取 headers：不应用 `comic.onImageLoad` 的 `url` 改写与 `modifyImage`
  ///   （JS 下载的封面走 `runtime.loadImageBytes`；这里为了统一的安全限额仍走
  ///   通用 HTTP 图片链路）。需要改写 / 还原才能取的封面会 `cover_status:
  ///   failed`，文本详情不受影响；
  /// - 不带 JS 源自己的 CookieJar（只带源声明的 headers）：需要登录 Cookie 才能
  ///   访问的封面同样会失败，文本可用。
  static Future<AiCoverRequest> fromJsDetail(
    String sourceKey,
    JsComicDetail detail,
  ) async {
    final key = sourceKey.trim();
    if (!isJsSourceKey(key)) throw StateError('JS 详情缺少来源身份');
    var headers = const <String, String>{};
    final jsKey = jsKeyOfSourceKey(key);
    if (jsKey != null && detail.cover.isNotEmpty) {
      try {
        final outcome = await acquireJsRuntime(jsKey);
        final runtime = outcome.runtimeOrNull;
        if (runtime != null) {
          final config = await runtime.imageConfig(
            detail.cover,
            comicId: detail.id,
            chapterId:
                detail.chapters.isEmpty ? '' : detail.chapters.keys.first,
          );
          final declared = config?.headers;
          if (declared != null && declared.isNotEmpty) {
            headers = Map<String, String>.unmodifiable(declared);
          }
        }
      } catch (_) {
        // 封面是装饰：取头失败（含引擎异常 / 运行时已释放）退回空头；`imageConfig`
        // 自己已记 warning，不能让详情文本在这一步失败。
      }
    }
    return AiCoverRequest.fromDetail(
      detail,
      jsSourceKey: key,
      jsImageHeaders: headers,
    );
  }
}

/// Validate before the EH detail request too: the existing network API accepts
/// a URL, whereas an AI tool must only accept one of the two gallery sites.
void validateAiEhGalleryLink(String link) {
  final uri = Uri.tryParse(link);
  if (uri == null ||
      uri.scheme != 'https' ||
      !const {
        'e-hentai.org',
        'www.e-hentai.org',
        'exhentai.org',
        'www.exhentai.org'
      }.contains(uri.host.toLowerCase()) ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      uri.hasQuery ||
      uri.hasFragment ||
      !RegExp(r'^/g/\d+/[a-z0-9]+/?$').hasMatch(uri.path)) {
    throw StateError('EH详情必须是有效的画廊链接');
  }
}

void _validateCoverUrl(String url, String source) {
  final uri = Uri.tryParse(url);
  final host = uri?.host.toLowerCase() ?? '';
  final publicDnsName = RegExp(
      r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      (uri.hasPort && uri.port != 443) ||
      uri.hasFragment ||
      host.length > 253 ||
      !publicDnsName.hasMatch(host) ||
      host.endsWith('.local') ||
      host.endsWith('.localhost') ||
      host.endsWith('.internal') ||
      InternetAddress.tryParse(host) != null) {
    throw StateError('详情封面地址不可用于AI');
  }
  // Only EH needs account cookies on a cover. Never send them to a host that
  // merely appeared in HTML, and never follow a credential-bearing redirect.
  if (source == 'ehentai' &&
      !const ['ehgt.org', 'e-hentai.org', 'exhentai.org']
          .any((domain) => host == domain || host.endsWith('.$domain'))) {
    throw StateError('EH封面来源不受信任');
  }
}

String _accountIdentity(ComicSource source, String? galleryLink) {
  final extra = switch (source.key) {
    'ehentai' => EhNetwork().galleryIdentitySnapshot(galleryLink!),
    'nhentai' => NhentaiNetwork().identitySnapshot,
    'pixiv' => PixivNetwork()
        .cookieJar
        .loadForRequest(Uri.parse(PixivNetwork.pixivWebBase))
        .where((cookie) => cookie.name == PixivNetwork.phpSessIdCookieName)
        .map((cookie) => cookie.value)
        .join('|'),
    _ => '',
  };
  return sha256
      .convert(utf8.encode(jsonEncode([
        source.data['token'],
        source.data['account'],
        source.data['uid'],
        extra,
      ])))
      .toString();
}

class AiCoverImage {
  const AiCoverImage(
      {required this.bytes,
      required this.width,
      required this.height,
      required this.request});
  final Uint8List bytes;
  final int width, height;
  final AiCoverRequest request;
  String get mimeType => 'image/png';
}

typedef AiCoverByteLoader = Future<StreamImageLoadResult> Function(
    AiCoverRequest request, StreamImageAbortSignal abort);

/// Maps trusted production URLs to an in-process controlled transport in tests;
/// it does not add a URL argument to the tool or weaken production admission.
@visibleForTesting
AiCoverByteLoader? aiCoverByteLoaderForTesting;
@visibleForTesting
OnlineImageManager? aiCoverImageManagerForTesting;

int _nextCoverJob = 0;

Future<AiCoverImage> loadAiCover(AiCoverRequest request,
    {StreamImageAbortSignal? abortSignal}) async {
  const maximumInput = 8 << 20, maximumPixels = 16 * 1024 * 1024;
  const maximumSide = 1024;
  final abort = StreamImageAbortSignal();
  void check() {
    if (abortSignal?.isAborted == true || abort.isAborted) {
      throw StateError('封面读取已取消');
    }
    if (!request.isCurrent) throw StateError('来源或账号已改变');
  }

  check();
  final ticket = ImageWorkScheduler.shared.submit<AiCoverImage>(
    key: 'ai-cover:${++_nextCoverJob}',
    priority: ImageWorkPriority.cover,
    lane: ImageWorkLane.network,
    estimatedBytes:
        maximumPixels * 8 + maximumInput * 2 + maximumSide * maximumSide * 8,
    run: (cancellation) async {
      check();
      unawaited(cancellation.cancelled.then((_) => abort.abort()));
      final result = await (aiCoverByteLoaderForTesting?.call(request, abort) ??
          (aiCoverImageManagerForTesting ?? OnlineImageManager.instance)
              .getImage(request.coverUrl,
                  headers: request._headers,
                  abortSignal: abort,
                  cacheIdentity: request._cacheIdentity,
                  maximumBytes: maximumInput,
                  followRedirects: false));
      ui.ImmutableBuffer? buffer;
      ui.ImageDescriptor? descriptor;
      ui.Codec? codec;
      ui.Image? image;
      try {
        check();
        if ((result.expectedTotalBytes ?? 0) > maximumInput) {
          throw StateError('封面输入超过8MiB限制');
        }
        final bytes = await _readCoverBytes(result, abort, check, maximumInput);
        check();
        buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        descriptor = await ui.ImageDescriptor.encoded(buffer);
        check();
        if (descriptor.width <= 0 ||
            descriptor.height <= 0 ||
            descriptor.width > maximumPixels ~/ descriptor.height) {
          throw StateError('封面尺寸超过16Mp限制');
        }
        final ratio = math.min(
            1.0, maximumSide / math.max(descriptor.width, descriptor.height));
        final width = math.max(1, (descriptor.width * ratio).round());
        final height = math.max(1, (descriptor.height * ratio).round());
        codec = await descriptor.instantiateCodec(
            targetWidth: width, targetHeight: height);
        check();
        image = (await codec.getNextFrame()).image;
        check();
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        check();
        if (png == null ||
            png.lengthInBytes == 0 ||
            png.lengthInBytes > maximumInput) {
          throw StateError('封面转换失败或输出过大');
        }
        return AiCoverImage(
            bytes: png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
            width: image.width,
            height: image.height,
            request: request);
      } finally {
        image?.dispose();
        codec?.dispose();
        descriptor?.dispose();
        buffer?.dispose();
        await result.cancel?.call();
      }
    },
  );
  void cancelIfInvalid() {
    if (!request.isCurrent) {
      abort.abort();
      ticket.cancel();
    }
  }

  ComicSource.availabilityChanges.addListener(cancelIfInvalid);
  if (abortSignal != null) {
    unawaited(abortSignal.aborted.then((_) {
      abort.abort();
      ticket.cancel();
    }));
  }
  try {
    final image = await ticket.future;
    check();
    return image;
  } finally {
    ComicSource.availabilityChanges.removeListener(cancelIfInvalid);
    abort.abort();
  }
}

Future<Uint8List> _readCoverBytes(StreamImageLoadResult result,
    StreamImageAbortSignal abort, void Function() check, int maximum) async {
  final builder = BytesBuilder(copy: false);
  final done = Completer<Uint8List>();
  var count = 0;
  final subscription = result.stream.listen((chunk) {
    if (done.isCompleted) return;
    try {
      check();
      if (chunk.length > maximum - count) {
        throw StateError('封面输入超过8MiB限制');
      }
      count += chunk.length;
      builder.add(chunk);
    } catch (error, stack) {
      done.completeError(error, stack);
    }
  }, onError: (Object error, StackTrace stack) {
    if (!done.isCompleted) done.completeError(error, stack);
  }, onDone: () {
    if (done.isCompleted) return;
    if (count == 0 ||
        (result.expectedTotalBytes != null &&
            count != result.expectedTotalBytes)) {
      done.completeError(StateError('封面内容为空或长度不匹配'));
    } else {
      done.complete(builder.takeBytes());
    }
  });
  unawaited(abort.aborted.then((_) {
    if (!done.isCompleted) done.completeError(StateError('封面读取已取消'));
  }));
  try {
    return await done.future;
  } finally {
    await subscription.cancel();
    builder.clear();
  }
}
