import 'package:flutter/material.dart';
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart';

/// 在 WorkCoverBuilder 的显示范围内保留已解码帧，首次加载仍显示占位。
///
/// 作品或账号切换由外层重建子树隔离；这里只保留 Image 自身的当前帧，
/// 不另存图片字节。解析为空时调用方应显示占位并卸载本组件。
class WorkCoverImage extends StatefulWidget {
  const WorkCoverImage({
    super.key,
    required this.provider,
    required this.width,
    required this.height,
    required this.placeholderBuilder,
    this.fit = BoxFit.cover,
    this.filterQuality = FilterQuality.medium,
  });

  final ImageProvider<Object> provider;
  final double width;
  final double height;
  final WidgetBuilder placeholderBuilder;
  final BoxFit fit;
  final FilterQuality filterQuality;

  @override
  State<WorkCoverImage> createState() => _WorkCoverImageState();
}

class _WorkCoverImageState extends State<WorkCoverImage> {
  bool _hasFrame = false;

  @override
  Widget build(BuildContext context) {
    final ratio = MediaQuery.devicePixelRatioOf(context);
    return Image(
      image: CoverDecodeTarget(widget.provider,
          frameWidth: (widget.width * ratio).ceil(),
          frameHeight: (widget.height * ratio).ceil(),
          fit: widget.fit),
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
      filterQuality: widget.filterQuality,
      gaplessPlayback: true,
      frameBuilder: (context, child, frame, synchronouslyLoaded) {
        if (synchronouslyLoaded || frame != null) _hasFrame = true;
        // 换 stream 时 frame 会暂时归零，但 gaplessPlayback 仍持有旧帧。
        // 只有从未显示过图片时才用占位覆盖 child。
        return _hasFrame ? child : widget.placeholderBuilder(context);
      },
      errorBuilder: (context, error, stack) {
        _hasFrame = false;
        return widget.placeholderBuilder(context);
      },
    );
  }
}
