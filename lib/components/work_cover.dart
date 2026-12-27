import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/log.dart';

typedef _CoverGeneration = (int, int, int, int, int);

String _streamCoverKey(String sourceKey, _CoverGeneration generation) {
  // 通用卡片依此前缀保留本地封面的受限重试，版本包装不能改变来源判定。
  final prefix = sourceKey.startsWith('local_file::')
      ? 'local_file::'
      : sourceKey.startsWith('local_cover::')
          ? 'local_cover::'
          : 'work-view::';
  return prefix +
      jsonEncode([
        sourceKey,
        generation.$1,
        generation.$2,
        generation.$3,
        generation.$4,
        generation.$5,
      ]);
}

/// 在当前卡片内解析封面，资料变化时重查，旧任务不能回写新卡片。
///
/// [identity] 必须包含作品及影响解析的字段；父级重建时新建闭包不触发重查。
class WorkCoverBuilder extends StatefulWidget {
  const WorkCoverBuilder({
    super.key,
    required this.identity,
    required this.resolve,
    required this.builder,
    this.onCoverUnavailable,
  });

  final Object identity;
  final Widget Function(BuildContext context, ImageProvider<Object>? provider)
      builder;
  final Future<ImageProvider<Object>?> Function() resolve;

  /// 本次解析完成（`ConnectionState.done`）却拿不到封面时回调一次。
  ///
  /// - 加载中（`waiting`）的 null 不算；解析异常已在内部转为 null，同样算拿不到；
  /// - 同一次解析只报一次；资料版本 / [identity] 变化触发重新解析后，若仍拿不到
  ///   会再报一次；
  /// - 经 post-frame 派发，不在 build 里同步执行（回调方可能入队并触发 setState）。
  final VoidCallback? onCoverUnavailable;

  @override
  State<WorkCoverBuilder> createState() => _WorkCoverBuilderState();
}

class _WorkCoverBuilderState extends State<WorkCoverBuilder> {
  Future<ImageProvider<Object>?>? _pending;
  late Object _identity;
  late Object _displayScope;
  int _viewRevision = 0;

  /// 每次 [_load] 自增；让已排队但已过期的 post-frame 上报失效。
  int _loadSerial = 0;

  /// 当前这次解析是否已经报过「封面不可用」（同一次解析只报一次）。
  bool _unavailableReported = false;

  @override
  void initState() {
    super.initState();
    App.localDataVersion.addListener(_invalidate);
    App.serviceConfigVersion.addListener(_invalidate);
    App.serviceRuntimeVersion.addListener(_invalidate);
    ComicSource.availabilityChanges.addListener(_invalidate);
    _load();
  }

  @override
  void didUpdateWidget(covariant WorkCoverBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_identity != widget.identity ||
        _viewRevision != CoverCache.instance.viewRevision) {
      _load();
    }
  }

  void _invalidate() {
    setState(_load);
  }

  void _load() {
    _identity = widget.identity;
    _viewRevision = CoverCache.instance.viewRevision;
    _loadSerial++;
    _unavailableReported = false;
    // 在异步解析前捕获资料版本，旧任务不能借用中途变更后的新缓存身份。
    final generation = (
      App.localDataVersion.value,
      App.serviceConfigVersion.value,
      App.serviceRuntimeVersion.value,
      ComicSource.availabilityChanges.value,
      _viewRevision,
    );
    // 同作品的本地资料刷新保留等待快照；换作品、账号、服务或清理代际
    // 必须重建显示子树，不能将旧画面带进新范围。FutureBuilder 自身会
    // 撤销旧 future 的回调身份，因此保留子树不意味着接受迟到结果。
    _displayScope = (
      _identity,
      generation.$2,
      generation.$3,
      generation.$4,
      generation.$5,
    );
    _pending =
        Future.sync(widget.resolve).then<ImageProvider<Object>?>((provider) {
      if (provider is FileImage) {
        return _WorkFileCoverProvider(provider, generation);
      }
      if (provider is StreamImageProvider) {
        return _WorkStreamCoverProvider(provider, generation);
      }
      return provider;
    }).catchError((Object error, StackTrace stack) {
      // 通知可能发生在下一帧订阅 future 之前，立即接住快速失败。
      // 当前解析失败按空结果清旧图；日志不包含作品路径或网络凭据。
      LogManager.addLog(
          LogLevel.warning, 'WorkCover', '封面展示解析失败：${error.runtimeType}');
      return null;
    });
  }

  @override
  void dispose() {
    App.localDataVersion.removeListener(_invalidate);
    App.serviceConfigVersion.removeListener(_invalidate);
    App.serviceRuntimeVersion.removeListener(_invalidate);
    ComicSource.availabilityChanges.removeListener(_invalidate);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<ImageProvider<Object>?>(
        key: ValueKey(_displayScope),
        future: _pending,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.done &&
              snapshot.data == null) {
            _reportUnavailableOnce();
          }
          return widget.builder(context, snapshot.data);
        },
      );

  /// 解析完成仍拿不到封面：同一次解析只报一次，推迟到 post-frame 再回调。
  ///
  /// 不在 build 中直接调：收藏页收到后会入队自动更新（可能同步 setState）。
  /// 若回调前 [_load] 已重新解析（serial 变了），这次旧结果作废；新一轮解析完成
  /// 后仍为空会自行再报。
  void _reportUnavailableOnce() {
    if (_unavailableReported || widget.onCoverUnavailable == null) return;
    _unavailableReported = true;
    final serial = _loadSerial;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || serial != _loadSerial) return;
      widget.onCoverUnavailable?.call();
    });
  }
}

/// 代际参与 FileImage 身份，外层 CoverDecodeTarget 也会随同路径更新重新解码。
class _WorkFileCoverProvider extends FileImage {
  _WorkFileCoverProvider(this.provider, this.generation)
      : super(provider.file, scale: provider.scale);

  final FileImage provider;
  final _CoverGeneration generation;

  @override
  ImageStreamCompleter loadImage(FileImage key, ImageDecoderCallback decode) =>
      provider.loadImage(provider, decode);

  @override
  bool operator ==(Object other) =>
      other is _WorkFileCoverProvider &&
      other.file.path == file.path &&
      other.scale == scale &&
      other.generation == generation;

  @override
  int get hashCode => Object.hash(file.path, scale, generation);
}

/// 局部封面只复用解码缓存；特权读取的旧原始字节不能跨资料版本重新出现。
class _WorkStreamCoverProvider extends StreamImageProvider {
  _WorkStreamCoverProvider(
      StreamImageProvider provider, _CoverGeneration generation)
      : super.withProgress(
          () async {
            final load = provider.loadWithProgress;
            return load != null
                ? await load()
                : StreamImageLoadResult(stream: await provider.loader!());
          },
          _streamCoverKey(provider.imageKey, generation),
          abortSignal: provider.abortSignal,
        );

  @override
  bool get cacheRawBytes => false;
}
