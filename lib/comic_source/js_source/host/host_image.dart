// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// Image 通道：源的 `ImageLoadingConfig.modifyImage` 脚本对图片做像素级操作。实测 jm
// 的图在像素层被切成 6 条横带逆序重排（WebP 本身合法、解码正常），没有它新章节
// 看起来是花屏。JS 侧只持字符串句柄（`Image.key`），像素留在本表：单图 2116×3072
// ≈ 26MB RGBA，跨语言搬运会爆带宽。
//
// 两条约束：① 不用 `package:image` 解码（项目铁律：VP8 lossy 解码器系统性越界，
// 来源 lib/foundation/image_loader/jm_image_recombine.dart），解码在 runtime_ops
// 侧走 `ui.instantiateImageCodec`，本文件只收已解码的裸 RGBA；② 操作必须是 memcpy
// 级——逐像素 blend 会卡住主 isolate，这里一律逐行 `setRange` 整块覆盖。

import 'dart:math';
import 'dart:typed_data';

/// 尺寸上限（单边 16384、总面积约 6710 万像素 ≈ RGBA 256MB）。正常图远低于此，
/// 挡的是异常数据引发的巨额分配——OOM 会直接崩进程。
const int _maxSide = 1 << 14;
const int _maxPixels = 1 << 26;

/// 裸 RGBA8888 像素缓冲（straight alpha，非预乘）。
class JsRawImage {
  /// [rgba] 必须恰好是 `width * height * 4` 字节。
  JsRawImage({required this.rgba, required this.width, required this.height})
      : assert(rgba.length == width * height * 4);

  /// 像素数据，逐行存放，每像素 4 字节（R、G、B、A）。
  final Uint8List rgba;

  final int width;

  final int height;

  int get stride => width * 4;
}

/// 句柄 → 像素。句柄是 JS 侧 `Image.key`。
final Map<String, JsRawImage> _images = {};
int _seq = 0;

/// 注册一张图，返回句柄。
String registerImage(JsRawImage image) {
  final key = 'img_${_seq++}';
  _images[key] = image;
  return key;
}

/// 按句柄取图；没有则 null。
JsRawImage? imageByKey(String? key) => key == null ? null : _images[key];

/// 释放句柄（源主动 `dispose`；不释放也行，引擎销毁时整表清掉）。
void releaseImage(String? key) => _images.remove(key);

/// 清空整表（引擎销毁时调用）。
void clearImages() {
  _images.clear();
  _seq = 0;
}

/// 分配一张全 0（透明黑）的图；尺寸非法或大到离谱时抛 [ArgumentError]。
JsRawImage _blank(int width, int height) {
  if (width <= 0 || height <= 0) {
    throw ArgumentError('图像尺寸必须为正：${width}x$height');
  }
  if (width > _maxSide || height > _maxSide || width * height > _maxPixels) {
    throw ArgumentError('图像尺寸过大：${width}x$height');
  }
  return JsRawImage(
      rgba: Uint8List(width * height * 4), width: width, height: height);
}

/// 把 src 的 (sx,sy)+w×h 整块覆盖到 dst 的 (dx,dy)；w/h 省略 = 整张 src。
///
/// 语义是整块覆盖而非 alpha 混合（源要的是搬像素，半透明像素不该与旧内容混色）。
/// 四边裁剪、越界不抛：源与目标共用一个平移量，左/上侧必须取两者越界量的较大者
/// 一次折回，分两次折会把可见区裁短。
void _blitRgba(JsRawImage dst, JsRawImage src, {required int dx, required int dy,
    int sx = 0, int sy = 0, int? w, int? h}) {
  var copyW = w ?? src.width;
  var copyH = h ?? src.height;

  final cutX = max(0, max(-sx, -dx));
  final cutY = max(0, max(-sy, -dy));
  sx += cutX; dx += cutX; copyW -= cutX;
  sy += cutY; dy += cutY; copyH -= cutY;

  if (copyW > src.width - sx) { copyW = src.width - sx; }
  if (copyW > dst.width - dx) { copyW = dst.width - dx; }
  if (copyH > src.height - sy) { copyH = src.height - sy; }
  if (copyH > dst.height - dy) { copyH = dst.height - dy; }
  if (copyW <= 0 || copyH <= 0) {
    return; // 整块都在界外：越界裁剪是源的正常语义，静默跳过，不让整次加载失败。
  }

  final rowBytes = copyW * 4;
  final dstStart = dy * dst.stride + dx * 4;
  final srcStart = sy * src.stride + sx * 4;
  // 同一块内存要按 memmove 语义搬：先读后写，别让已写的目标行盖掉还没读的源行。
  // ByteBuffer 的 == 比的是底层存储（不能用 identical：Uint8List.buffer 每次访问
  // 都返回新的包装对象），配合首字节地址判断该从前往后还是从后往前。
  final sameBuffer = dst.rgba.buffer == src.rgba.buffer;
  final scratch = sameBuffer ? Uint8List(rowBytes) : null;
  final descending = sameBuffer &&
      dst.rgba.offsetInBytes + dstStart > src.rgba.offsetInBytes + srcStart;
  for (var row = 0; row < copyH; row++) {
    final j = descending ? copyH - 1 - row : row;
    final from = srcStart + j * src.stride;
    final to = dstStart + j * dst.stride;
    if (scratch == null) {
      dst.rgba.setRange(to, to + rowBytes, src.rgba, from);
    } else {
      scratch.setRange(0, rowBytes, src.rgba, from);
      dst.rgba.setRange(to, to + rowBytes, scratch);
    }
  }
}

/// 复制并顺时针旋转 90°：新宽 = 原高，新高 = 原宽，dst(x,y) = src(y, 原高-1-x)。
/// 旋转必须跨行取源，用 Uint32 视图整词搬运，省掉逐像素取值与通道拆装的调用开销。
JsRawImage _rotate90(JsRawImage src) {
  final dst = JsRawImage(rgba: Uint8List(src.width * src.height * 4),
      width: src.height, height: src.width);
  final srcWords = Uint32List.view(
      src.rgba.buffer, src.rgba.offsetInBytes, src.width * src.height);
  final dstWords = Uint32List.view(
      dst.rgba.buffer, dst.rgba.offsetInBytes, dst.width * dst.height);
  for (var y = 0; y < dst.height; y++) {
    final rowStart = y * dst.width;
    for (var x = 0; x < dst.width; x++) {
      dstWords[rowStart + x] = srcWords[(src.height - 1 - x) * src.width + y];
    }
  }
  return dst;
}

/// 处理 image 类消息（venera `Image` 类）：emptyImage / getWidth / getHeight /
/// copyRange / copyAndRotate90 / fillImageAt / fillImageRangeAt / dispose。
Object? hostImage(Map<dynamic, dynamic> message) {
  final function = message['function'];
  int intOf(String name) {
    final value = message[name];
    if (value is num) { return value.toInt(); }
    throw ArgumentError('image.$function 的 $name 必须是数字，实际 $value');
  }

  JsRawImage imageOf(String field) {
    final key = message[field];
    final image = imageByKey(key is String ? key : null);
    if (image == null) {
      throw StateError('image.$function 收到未知句柄（$field）：$key');
    }
    return image;
  }

  switch (function) {
    case 'emptyImage':
      return registerImage(_blank(intOf('width'), intOf('height')));
    case 'getWidth' || 'getHeight':
      final image = imageOf('key');
      return function == 'getWidth' ? image.width : image.height;
    case 'copyRange':
      // 输出尺寸就是请求尺寸（界外留透明）：源的条带常按图高的固定比例算，
      // 尺寸缩水会让后续拼接错位，所以这里只裁内容、不缩画布。
      final dst = _blank(intOf('width'), intOf('height'));
      _blitRgba(dst, imageOf('key'),
          dx: 0, dy: 0, sx: intOf('x'), sy: intOf('y'),
          w: dst.width, h: dst.height);
      return registerImage(dst);
    case 'copyAndRotate90':
      return registerImage(_rotate90(imageOf('key')));
    case 'fillImageAt':
      _blitRgba(imageOf('key'), imageOf('image'),
          dx: intOf('x'), dy: intOf('y'));
      return null;
    case 'fillImageRangeAt':
      _blitRgba(imageOf('key'), imageOf('image'),
          dx: intOf('x'), dy: intOf('y'),
          sx: intOf('srcX'), sy: intOf('srcY'),
          w: intOf('width'), h: intOf('height'));
      return null;
    case 'dispose':
      final key = message['key'];
      releaseImage(key is String ? key : null);
      return null;
    default:
      throw UnsupportedError('未实现的 image 功能：$function');
  }
}