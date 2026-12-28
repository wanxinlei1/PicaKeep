// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// JS 源的能力调用。放在 extension 里是为了不动 sources.dart 的生命周期类：
// sources.dart 管「建引擎 / 接存储 / 释放」，本文件管「调源的能力方法」。

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep_image_engine/picakeep_image_engine.dart' as native;

import 'dispatch.dart';
import 'host/host_image.dart';
import 'models.dart';
import 'sources.dart';

/// 一次搜索的结果页。
class JsSearchPage {
  const JsSearchPage({required this.comics, this.maxPage});

  final List<BaseComic> comics;
  final int? maxPage;
}

/// JS 源的能力方法。
extension JsSourceRuntimeOps on JsSourceRuntime {
  /// 每次「用户操作」开始前重置宿主预算。
  ///
  /// ⚠️ 必须调用：HostBudget 的 60s 计时从首次 tick 起算且只在建引擎时 reset 过，
  /// 不重置的话引擎建好 60 秒后第一次宿主调用就会误报「超预算」。
  void beginOperation() => budgetFor(jsKey).reset();

  /// 搜索。返回 null 表示该源没有 search 能力或调用失败。
  ///
  /// ## 第二个实参（venera `search.load(keyword, options, page)`）
  ///
  /// venera 传的是**按 `optionList` 声明顺序对齐的 `string[]`**，元素可以是
  /// `null`（源侧证据整理在 `search_option_list.dart` 顶部）。这里只做「拿来就
  /// 发」：实参由调用方按源声明构造好（见 `buildJsSearchArguments`），本层不再
  /// 编码，避免同一个值被转两次（历史上有过 `'["mr"]'` 再被包一层的风险）。
  ///
  /// 放在这一层而不是 `comic_source.dart` 的 `loadPage` 里的是「实参原样透传」这
  /// 个决定：`search` 是「调用源能力」的唯一出口，任何调用方（搜索页 / 结果页 /
  /// 详情页直跳）只要给了同样的 [jsOptions]，源侧拿到的就一模一样。
  Future<JsSearchPage?> search(
    String keyword, {
    List<Object?> jsOptions = const <Object?>[],
    int page = 1,
  }) async {
    beginOperation();
    if (!host.hasPath('__jsSource', 'search.load')) return null;
    try {
      final raw = await _call(
        () => host.callPath('__jsSource', 'search.load', [
          keyword,
          jsOptions,
          page,
        ]),
      );
      final map = _asMap(raw);
      if (map == null) return null;
      return JsSearchPage(
        comics: _comicsOf(map['comics'], prefixedSourceKey),
        maxPage: _asInt(map['maxPage']),
      );
    } catch (error, stack) {
      Log.error('JS源', '$jsKey 搜索失败：$error\n$stack');
      return null;
    }
  }

  /// 只有源没有实现 `comic.loadInfo` 时返回 null。网络和脚本异常交给
  /// 详情页分类、脱敏并记录，避免原始请求信息直接进入内存日志。
  Future<JsComicDetail?> detail(String comicId) async {
    beginOperation();
    if (!host.hasPath('__jsSource', 'comic.loadInfo')) return null;
    final raw = await _call(
      () => host.callPath('__jsSource', 'comic.loadInfo', [comicId]),
    );
    final map = _asMap(raw);
    if (map == null) {
      throw StateError('源返回的详情不是对象（comic.loadInfo 返回 ${raw.runtimeType}）');
    }
    return jsDetailFromMap(map, fallbackId: comicId);
  }

  /// 章节图片 URL 列表。返回空列表表示失败或没有 comic.loadEp。
  Future<List<String>> chapterImages(String comicId, String chapterId) async {
    beginOperation();
    if (!host.hasPath('__jsSource', 'comic.loadEp')) return const [];
    try {
      final raw = await _call(
        () => host.callPath('__jsSource', 'comic.loadEp', [comicId, chapterId]),
      );
      final map = _asMap(raw);
      final images = map?['images'];
      return images is List ? [for (final i in images) '$i'] : const [];
    } catch (error, stack) {
      Log.error('JS源', '$jsKey 章节图片失败：$error\n$stack');
      return const [];
    }
  }

  /// 取某张图片的加载配置（`comic.onImageLoad`）。
  ///
  /// 防盗链站点（如 manhuagui 的 hamreus）裸 URL 会 403，必须带上源给的
  /// headers（通常是 Referer）。返回 null 表示源没实现该方法（不需要特殊头）。
  ///
  /// ⚠️ 必须**按 URL 懒调用**，不要在 `chapterImages` 里一次性算完：
  /// 一章可能 200+ 张图，逐张调 `onImageLoad` 会给源造成无谓开销。
  Future<JsImageLoadingConfig?> imageConfig(
    String url, {
    required String comicId,
    required String chapterId,
  }) async {
    beginOperation();
    if (!host.hasPath('__jsSource', 'comic.onImageLoad')) return null;
    try {
      final raw = await _call(() => host.callPath(
          '__jsSource', 'comic.onImageLoad', [url, comicId, chapterId]));
      return jsImageConfigFromMap(raw);
    } catch (error, stack) {
      // 拿不到配置不能让图片加载整个失败：退回裸 URL（可能 403，但至少有日志）。
      Log.warning('JS源', '$jsKey 的 onImageLoad 失败（$url）：$error\n$stack');
      return null;
    }
  }

  /// 取一批页面预览缩略图（`comic.loadThumbnails(id, next)`）。
  ///
  /// 对应 venera `parser.dart:1096` 的：
  /// ```js
  /// ComicSource.sources[key].comic.loadThumbnails(id, next)
  ///   → { thumbnails: string[], next?: string }
  /// ```
  ///
  /// ## 与 `detail()` 里的 `thumbnails` 的关系
  ///
  /// `comic.loadInfo` 可能自带一批 `thumbnails`（见 [JsComicDetail.thumbnails]），
  /// 通常只是首屏那几张；剩下的靠本方法带 `next` 游标续取，直到 `next == null`。
  /// 源没实现本方法时返回 null（而不是空页）——调用方据此判断「源不支持分页」，
  /// 与「这一页确实没有更多」（`next == null` 的空页）区分开。
  ///
  /// ## 返回 null 的两种含义（调用方要分清）
  ///
  /// 1. 源没实现 `comic.loadThumbnails` → **能力不存在**。调用方应先用
  ///    `host.hasPath` 探测，根本不该走到这里；
  /// 2. 实现了但调用/解析失败 → **真实失败**。
  ///
  /// 对第 2 种，调用方**不能**当成「到底了」：预览区会停在一屏空白上，用户既
  /// 看不到错误也没有重试入口，只能看到一个「加载完成了但没内容」的假象。
  /// 所以这里失败**抛错**（保留 warning 日志），由 `BoundedComicPreview` 显示
  /// 错误 + 重试。
  Future<JsThumbnailsPage?> thumbnails(
    String comicId, {
    String? next,
  }) async {
    beginOperation();
    if (!host.hasPath('__jsSource', 'comic.loadThumbnails')) return null;
    try {
      final raw = await _call(() => host.callPath(
          '__jsSource', 'comic.loadThumbnails', [comicId, next]));
      // venera 侧必然返回 `{thumbnails: [...], next?}`。不是 Map、没有数组本体
      // 都说明源返回值不符合 `loadThumbnails` 契约 → 真实失败，抛。
      final map = _asMap(raw);
      if (map == null || map['thumbnails'] is! List) {
        Log.warning('JS源', '$jsKey 的 loadThumbnails 返回形态无效（next=$next）');
        throw StateError('预览分页返回形态无效');
      }
      // venera 的 Res 形态：数组本体在 `thumbnails`，游标在 `next`。
      final list = map['thumbnails'] as List;
      return JsThumbnailsPage(
        thumbnails: [for (final item in list) '$item'],
        next: _nonEmptyString(map['next']),
      );
    } catch (error, stack) {
      Log.warning('JS源', '$jsKey 取预览缩略图失败（next=$next）：$error\n$stack');
      if (error is StateError) rethrow;
      throw StateError('预览分页加载失败');
    }
  }

  /// 加载一张图片的原始字节。防盗链站点（实测 manhuagui 的 hamreus 图床）裸 URL
  /// 返回 403，必须带上源 `comic.onImageLoad` 声明的 headers（通常是 Referer）；
  /// 补头后实测 200 / 195210 字节 / 真实 WebP。走宿主 Network 而非图片库 HTTP：
  /// 宿主按源隔离 CookieJar，且 `timeout` 管不到宿主异步，超时由 network 层自设。
  Future<Uint8List> loadImageBytes(
    String url, {
    required String comicId,
    required String chapterId,
  }) async {
    final config = await imageConfig(url, comicId: comicId, chapterId: chapterId);
    // 源可以用 ImageLoadingConfig.url 把地址改写成另一个（如加签名参数）。
    final rewritten = config?.url;
    final target = (rewritten != null && rewritten.isNotEmpty) ? rewritten : url;
    final headers = config?.headers;
    final raw = await _call(() => dispatchMessage(
          {
            'method': 'http',
            'action': 'fetchBytes',
            'url': target,
            if (headers != null && headers.isNotEmpty) 'headers': headers,
          },
          sourceKey: jsKey,
        ));

    if (raw is! Map) {
      throw StateError('$jsKey 取图失败：宿主返回的不是响应对象');
    }
    final status = raw['status'];
    final body = raw['body'];
    if (body is! Uint8List) {
      throw StateError('$jsKey 取图失败：响应体不是二进制（status=$status）');
    }
    if (status is int && (status < 200 || status >= 300)) {
      throw StateError('$jsKey 取图失败：HTTP $status（$target）');
    }
    return _applyModifyImage(body, config?.modifyImage);
  }

  /// 执行源的 `modifyImage` 脚本还原图片。
  ///
  /// 三件事必须分开做（各有硬理由）：
  /// 1. **解码在主 isolate**：`ui.instantiateImageCodec` 需要 Flutter engine
  ///    binding，不能进 isolate（见 foundation/ai/ai_attachments.dart 的铁律）；
  ///    项目也禁止用 `package:image` 解 WebP（VP8 lossy 解码器系统性越界）。
  /// 2. **像素操作在主 isolate 但只是 memcpy**：host_image 用 `setRange` 搬行，
  ///    实测 jm 六条横带 26ms，不会卡 UI。
  /// 3. **编码走原生引擎的 worker**：`encodePixels` 内部是 `Isolate.run`，
  ///    纯 Dart 编 6MP 图要 4 秒以上，原生编码器快一个数量级。
  /// 任何一步失败都退回原图——用户至少能看到东西，比空白强。
  ///
  /// 排队逻辑不走 extension 成员：闸门必须是文件级的（见 `_modifyChain`）。
  Future<Uint8List> _applyModifyImage(Uint8List body, String? script) async {
    // 先排队：等上一张处理完再开始，避免两张 26MB 同时驻留。
    final previous = _modifyChain;
    final gate = Completer<void>();
    _modifyChain = gate.future;
    try {
      await previous;
      return await _runModifyImage(body, script);
    } finally {
      // 无条件放行：异常路径也必须让后续调用继续，否则链会卡死。
      gate.complete();
    }
  }

  Future<Uint8List> _runModifyImage(Uint8List body, String? script) async {
    if (script == null || script.trim().isEmpty) return body;
    final decoded = await _decodeToRgba(body);
    if (decoded == null) return body;
    final handle = registerImage(decoded);
    String? outKey;
    var result = body;
    try {
      // jsonEncode 而非字符串拼接：脚本含换行 / 引号，直接嵌进 JS 会破语法。
      final returned = host.eval(
          '__runModifyImage(${jsonEncode(script)}, ${jsonEncode(handle)})',
          name: '<modifyImage>');
      if (returned is String) {
        outKey = returned;
        final modified = imageByKey(returned);
        if (modified != null) {
          final encoded = await _encodeRgbaInWorker(modified);
          if (encoded != null && encoded.isNotEmpty) result = encoded;
        }
      }
    } catch (error, stack) {
      Log.warning('JS源', '$jsKey 的 modifyImage 执行失败，使用原图：$error\n$stack');
    } finally {
      releaseImage(outKey);
      releaseImage(handle);
    }
    return result;
  }

  /// 用 Flutter 原生解码器解出裸 RGBA：项目铁律禁止 `package:image` 解 WebP
  /// （VP8 lossy 解码器系统性越界）；`ui.instantiateImageCodec` 要 engine
  /// binding，只能在主 isolate 调。
  Future<JsRawImage?> _decodeToRgba(Uint8List bytes) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(bytes);
      image = (await codec.getNextFrame()).image;
      final data =
          await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      if (data == null) return null;
      // 只取视图不拷贝；buffer 常带 offset，编码侧必须传 bytesOffset（见下）。
      return JsRawImage(
        rgba: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        width: image.width,
        height: image.height,
      );
    } catch (error, stack) {
      Log.warning(
          'JS源', '$jsKey 图片解码失败（${bytes.length} 字节）：$error\n$stack');
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  /// 在 worker isolate 里把 RGBA 编码成图片字节；失败返回 null（调用方退回原图）。
  ///
  /// 用项目原生引擎（FFI）而不是 `package:image`：实测纯 Dart 编 6MP WebP
  /// 要 4.2~4.6 秒（jm 26 张 = 2 分钟）；原生编码器快一个数量级。
  /// `encodePixels` 内部已经是 `Isolate.run`，不必再包一层。
  Future<Uint8List?> _encodeRgbaInWorker(JsRawImage image) async {
    if (!native.PicakeepImageEngine.isAvailable) {
      // 原生库不可用（如 Linux）时退回原图：宁可慢一点/花一点，也不能白屏。
      Log.warning('JS源', '$jsKey 原生图像引擎不可用，modifyImage 结果被丢弃');
      return null;
    }
    try {
      final encoded = await const native.PicakeepImageEngine().encodePixels(
        image.rgba,
        width: image.width,
        height: image.height,
        // JPEG q100：与原项目 PicaComic（`image.encodeJpg`）和本项目内置 jm
        // 下载（`JmDownloadImageEncoding.legacyJpeg`）一致。
        // 之前用 WebP 无损是本路独有做法：体积 6.9MB、耗时 2~3.5s；
        // JPEG q100 约 2-4MB 且编码快数倍。对漫画内页肉眼无差。
        format: native.NativeImageEncoding.jpeg,
        quality: 100,
        lossless: false,
        //
        // ⚠️ 必须显式给内存预算：编码器的工作区 + 输出缓冲都从这份预算里出，
        // 默认 128MB 对 6.5MP（2116×3072）不够——会抛
        // ImageEngineException(3, ...)，然后被下面的 catch 吞掉退回原图，
        // 表现为「悄悄花屏 + 假装变快」（实测比值 13.10x，而非正确的 1.36x）。
        // 估算：RGBA 字节数 × 10，下限 512MB。实测 512MB 下 JPEG q100
        // 约 386ms/张、体积 5.5~7.2MB、条带比值 1.36x。
        memoryBudgetBytes: math.max(512 << 20, image.rgba.length * 10),
      );
      // 先取 bytes 再 dispose：dispose 只置空内部引用，已取出的视图仍然有效。
      final bytes = encoded.bytes;
      encoded.dispose();
      return bytes;
    } catch (error, stack) {
      Log.warning('JS源', '$jsKey 原生编码失败：$error\n$stack');
      return null;
    }
  }
}

// ---- 私有工具 ----

// ---------------------------------------------------------------------------
// modifyImage 串行闸门。
//
// 每张图处理时内存里要驻留约 26MB RGBA（jm 单图 2116×3072）。阅读器预取相邻
// 页时会并发调用，不限制就可能同时起多个 —— 低端机有 OOM 风险。
// 内置 jm 的 JmRecombine 用 ImageWorkScheduler(maxConcurrent: 1) 也是这个目的；
// 这里用最轻的串行链达到同样的并发上限（1），不必接优先级/lane/预算。
// 必须是文件级：放在 extension 里会变成每个实例一条链，闸门就失效了。
// ---------------------------------------------------------------------------
Future<void>? _modifyChain;

/// `callPath` 的返回类型是 `Object?`：JS 的 async 能力方法返回 Promise 时，
/// flutter_qjs 会把它转成 Dart `Future`，必须解包后才能拿到真正的结果。
Future<Object?> _call(Object? Function() invoke) =>
    Future<Object?>.sync(invoke);

Map<dynamic, dynamic>? _asMap(Object? v) => v is Map ? v : null;

/// 归一成「非空字符串或 null」：源把游标写成 `''` / `0` / `null` 都表示没有下一页。
String? _nonEmptyString(Object? v) {
  final text = v?.toString() ?? '';
  return text.isEmpty ? null : text;
}

int? _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v);
  return null;
}

List<BaseComic> _comicsOf(Object? v, String prefixedSourceKey) {
  if (v is! List) return const [];
  final out = <BaseComic>[];
  for (final item in v) {
    final map = _asMap(item);
    if (map == null) continue;
    try {
      out.add(jsComicToBaseComic(map, prefixedSourceKey));
    } catch (error) {
      Log.warning('JS源', '跳过一条无法映射的漫画：$error');
    }
  }
  return out;
}
