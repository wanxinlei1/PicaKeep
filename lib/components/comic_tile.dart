import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
// `material.dart` 已重导出 foundation 的 `@immutable` / `@visibleForTesting`，
// 不额外 import 以免触发 unnecessary_import。
import 'package:flutter/material.dart';
import 'comic_tag_wrap.dart';

export 'comic_tag_wrap.dart' show tagChipBaseFontSizeFor;
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/archive/archive_image_provider.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart';
import 'package:picakeep/foundation/image_pipeline/cover_target_provider.dart';
import 'package:picakeep/foundation/image_pipeline/cover_thumbnail_size.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/work_cover_provider.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';

/// 一条封面连续性观察事件（S0b 采证专用）。
///
/// 只保存**脱敏**资料：动作/阶段名、不透明摘要、版本与代际整数、计数和耗时。
/// 不保存 URL、文件路径、请求头、Cookie、密钥或 provider key 原文。
@immutable
class CoverObservationEvent {
  const CoverObservationEvent({
    required this.sequence,
    required this.action,
    required this.phase,
    this.subject,
    this.detail,
    this.count,
    this.micros,
    this.versions,
    this.sourceKey,
    this.displayKey,
    this.sdkKey,
    this.actionInstance,
  });

  final int sequence;

  /// 动作 ID，例如 `tile`、`download-page`。
  final String action;

  /// 阶段名，例如 `attach`、`source`、`frame`、`provider.new`。
  final String phase;

  /// 作品/卡片的 8 位摘要，用于在同一动作内配对，不保存原文。
  final String? subject;

  /// 附加的不透明摘要或短枚举（同样是摘要，不是原文）。
  final String? detail;

  final int? count;
  final int? micros;

  /// 版本/代际整数（catalog generation、localData、service 版本、revision）。
  final String? versions;
  final String? sourceKey;
  final String? displayKey;
  final String? sdkKey;
  final int? actionInstance;

  @override
  String toString() =>
      'CoverObservationEvent($sequence, $action/$phase, subject=$subject, '
      'detail=$detail, count=$count, micros=$micros, versions=$versions, '
      'source=$sourceKey, display=$displayKey, sdk=$sdkKey, '
      'actionInstance=$actionInstance)';
}

/// 封面连续性观察器：**默认关闭**、纯内存、无持久化、无关键路径 await。
///
/// 设计边界（06 计划 §4/§5.1 的仅观察例外）：
/// - 关闭时不分配任何事件，调用点只多一次静态 bool 判断；
/// - 不写入 SharedPreferences/文件/日志系统，不改变缓存身份、失效条件、
///   加载顺序或任何预算；
/// - [record] 返回 `void`，调用方无法 await，观察本身不进入时序；
/// - 只记录摘要与整数，不记录 URL/路径/headers/密钥。
///
/// 该能力只用于 S0b 采证与回归护栏，**不能**被用来绕过行为门禁：测试必须
/// 同时验证关闭态与开启态的业务事实一致。
class CoverObservation {
  CoverObservation._();

  static const int capacity = 2048;

  static bool _enabled = false;
  static int _sequence = 0;
  static int _dropped = 0;
  static int _session = 0;
  static int _actionInstance = 0;
  static int _digestCount = 0;
  static int _frameStateWrites = 0;
  static Stopwatch? _clock;
  static int? _actionStartedAt;
  static const _actionWindowMicros = 30 * 1000 * 1000;
  static Expando<(int, Object, int)> _frames = Expando();
  static final ListQueue<CoverObservationEvent> _events =
      ListQueue<CoverObservationEvent>();

  static bool get enabled => _enabled;

  static int get droppedCount => _dropped;

  @visibleForTesting
  static int get digestCount => _digestCount;

  @visibleForTesting
  static int get frameStateWrites => _frameStateWrites;

  /// 每次切换开关开启新观察会话；不复用旧 Image 的观察去重状态。
  static void setEnabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    clear();
    _clock = value ? (Stopwatch()..start()) : null;
  }

  @visibleForTesting
  static List<CoverObservationEvent> get events =>
      List<CoverObservationEvent>.unmodifiable(_events);

  @visibleForTesting
  static void clear() {
    _session++;
    _frames = Expando();
    _events.clear();
    _dropped = 0;
    _sequence = 0;
    _actionInstance = 0;
    _actionStartedAt = null;
    _digestCount = 0;
    _frameStateWrites = 0;
  }

  /// 仅在显式动作后的 30 秒内归属事件，不持有动作对象或常驻监听器。
  static void beginAction(String action) {
    if (!_enabled) return;
    _actionInstance++;
    _actionStartedAt = _clock!.elapsedMicroseconds;
    record(action, 'begin');
  }

  static int? get _currentAction {
    final start = _actionStartedAt;
    if (start == null ||
        _clock!.elapsedMicroseconds - start > _actionWindowMicros) {
      return null;
    }
    return _actionInstance;
  }

  static void record(
    String action,
    String phase, {
    String? subject,
    String? detail,
    int? count,
    int? micros,
    String? versions,
    String? sourceKey,
    String? displayKey,
    String? sdkKey,
    int? actionInstance,
  }) {
    if (!_enabled) return;
    if (_events.length >= capacity) {
      _events.removeFirst();
      _dropped++;
    }
    _events.add(CoverObservationEvent(
      sequence: _sequence++,
      action: action,
      phase: phase,
      subject: subject,
      detail: detail,
      count: count,
      micros: micros ?? _clock?.elapsedMicroseconds,
      versions: versions,
      sourceKey: sourceKey,
      displayKey: displayKey,
      sdkKey: sdkKey,
      actionInstance: actionInstance ?? _currentAction,
    ));
  }

  /// 8 位十六进制 FNV-1a 摘要。只用于会话内配对，不是密码学匿名化。
  static String digest(Object? value) {
    _digestCount++;
    if (value == null) return 'unknown';
    var hash = 0x811c9dc5;
    for (final unit in value.toString().codeUnits) {
      hash ^= unit & 0xff;
      hash = (hash * 0x01000193) & 0xffffffff;
      hash ^= (unit >> 8) & 0xff;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  /// 完整身份的摘要；版本单独解析，不能以相同版本尾段冒充相同作品。
  static String summarizeKey(String? key) =>
      key == null || key.isEmpty ? 'unknown' : digest(key);

  static ImageProvider<Object> sourceProvider(ImageProvider<Object> provider) {
    var current = provider;
    while (true) {
      if (current is ResizeImage) {
        current = current.imageProvider;
      } else if (current is CoverDecodeTarget) {
        current = current.imageProvider;
      } else {
        return current;
      }
    }
  }

  static String? sourceKeyOf(ImageProvider<Object> provider) {
    final source = sourceProvider(provider);
    return source is BaseImageProvider ? source.key : null;
  }

  /// 解包真实显示 wrapper，但不调用 resolve、loader 或读取文件。
  /// 未知 provider 不伪造类型级身份；其 SDK key 在 key 观察事件中另报。
  static String sourceDigest(ImageProvider<Object> provider) {
    final source = sourceProvider(provider);
    if (source is BaseImageProvider) return summarizeKey(source.key);
    if (source is FileImage) {
      return digest(jsonEncode([source.file.path, source.scale]));
    }
    if (source is MemoryImage) {
      return digest(jsonEncode([identityHashCode(source.bytes), source.scale]));
    }
    if (source is NetworkImage) {
      return digest(jsonEncode([source.url, source.scale]));
    }
    return 'unknown';
  }

  /// 展示配置摘要与 SDK key 摘要分开：目标 provider 可能按实际尺寸选变体。
  static String displayDigest(ImageProvider<Object> provider) {
    if (provider is CoverDecodeTarget) {
      final inner = displayDigest(provider.imageProvider);
      if (inner == 'unknown') return 'unknown';
      return digest(jsonEncode([
        'cover-target',
        inner,
        provider.frameWidth,
        provider.frameHeight,
        provider.fit.index,
        provider.maximumEdge,
        provider.maximumPixels
      ]));
    }
    if (provider is ResizeImage) {
      final inner = displayDigest(provider.imageProvider);
      if (inner == 'unknown') return 'unknown';
      return digest(jsonEncode([
        'resize',
        inner,
        provider.width,
        provider.height,
        provider.policy.index,
        provider.allowUpscaling
      ]));
    }
    return sourceDigest(provider);
  }

  /// 已知键按完整 equality 字段摘要；SDK 私有 ResizeImageKey 无公开字段，
  /// 明示 opaque，仅用于辅助关联。测试须同时比较真实 key 和逐卡像素。
  static String sdkKeyDigest(Object key) {
    if (key is CoverDecodeKey) {
      final inner = sdkKeyDigest(key.providerKey as Object);
      if (inner == 'unknown') return 'unknown';
      final summary = digest(jsonEncode([
        'cover-decode',
        inner,
        key.width,
        key.height,
        key.fit.index,
        key.maximumEdge,
        key.maximumPixels
      ]));
      return inner.startsWith('opaque:') ? 'opaque:$summary' : summary;
    }
    if (key is ImageProvider<Object>) return displayDigest(key);
    if (key is String) return digest(key);
    if (key is ResizeImageKey) {
      return 'opaque:${digest('${key.runtimeType}:${key.hashCode}')}';
    }
    return 'unknown';
  }

  static String subjectFor(
          String? canonicalId, ImageProvider<Object> provider) =>
      canonicalId == null || canonicalId.isEmpty
          ? sourceDigest(provider)
          : digest(canonicalId);

  /// frameBuilder 收到可画帧，不代表该帧已上屏；可见性由渲染采样另判。
  /// 使用 Image 自己的 context 作弱键，避免改变 widget/stream/provider 身份。
  static void observeFrame(
    BuildContext imageContext,
    ImageProvider<Object> provider, {
    required String action,
    required int? frame,
    String? canonicalId,
    int revision = 0,
  }) {
    if (!_enabled || frame == null) return;
    final display = displayDigest(provider);
    final stamp =
        (_session, display == 'unknown' ? provider : display, revision);
    if (_frames[imageContext] == stamp) return;
    _frames[imageContext] = stamp;
    _frameStateWrites++;
    observeProvider(imageContext, provider,
        action: action, phase: 'frame', canonicalId: canonicalId, count: frame);
  }

  static bool _isKnownSelfKeyed(ImageProvider<Object> provider) =>
      provider.runtimeType == StreamImageProvider ||
      provider.runtimeType == WorkCoverProvider ||
      provider.runtimeType == FileImage ||
      provider.runtimeType == MemoryImage;

  // 必须先按精确实现证明同步性，不能调用 obtainKey 后再检查 Future。
  // 子类可能重写为 IO/异步，故 is StreamImageProvider 等宽泛判断不成立。
  static bool _hasKnownSynchronousKey(ImageProvider<Object> provider) =>
      _isKnownSelfKeyed(provider) ||
      (provider.runtimeType == ResizeImage &&
          _hasKnownSynchronousKey((provider as ResizeImage).imageProvider));

  static Object? _knownDisplayKey(ImageProvider<Object> provider) {
    if (_isKnownSelfKeyed(provider)) return provider;
    if (provider.runtimeType == CoverDecodeTarget) {
      final target = provider as CoverDecodeTarget;
      // 会按目标选变体或承诺 bounded 的 provider 必须由业务实际选键；观察不触发它。
      if (target.imageProvider is CoverTargetProvider ||
          target.imageProvider is BoundedCoverProvider) {
        return null;
      }
      final inner = _knownDisplayKey(target.imageProvider);
      return inner == null
          ? null
          : CoverDecodeKey(
              inner,
              target.frameWidth,
              target.frameHeight,
              target.fit,
              target.maximumEdge,
              target.maximumPixels,
              target.imageProvider);
    }
    if (provider.runtimeType == ResizeImage &&
        _hasKnownSynchronousKey(provider)) {
      // SDK 的私有 ResizeImageKey 只能由该已核实的同步实现构造；底层仅含上面的
      // self-key / ResizeImage 精确类型，then 在本次调用栈内完成，不留下 pending。
      Object? key;
      provider.obtainKey(const ImageConfiguration()).then((value) {
        key = value;
      });
      return key;
    }
    // AssetImage/custom 可能读取 manifest 或挂起；零额外调用，诚实记录 unknown。
    return null;
  }

  /// 仅同步提取已核实实现的实际 display key，再查 SDK 缓存状态。
  /// 不对未知/custom 主动 obtainKey，也不创建异步诊断、resolve 或下载；
  /// 无法证明同步纯键时，key 与缓存状态均明确未知，不把未知当作 cache miss。
  static void observeProvider(
    BuildContext context,
    ImageProvider<Object> provider, {
    required String action,
    required String phase,
    String? canonicalId,
    String? detail,
    int? count,
  }) {
    if (!_enabled) return;
    final subject = subjectFor(canonicalId, provider);
    final source = sourceDigest(provider);
    final display = displayDigest(provider);
    final versions = providerVersions(provider)?.join(',') ?? 'unknown';
    record(action, phase,
        subject: subject,
        detail: detail,
        count: count,
        sourceKey: source,
        displayKey: display,
        versions: versions);
    final key = _knownDisplayKey(provider);
    final status = key == null
        ? null
        : PaintingBinding.instance.imageCache.statusForKey(key);
    record(action, 'sdk-key',
        subject: subject,
        detail: phase,
        sourceKey: source,
        displayKey: display,
        sdkKey: key == null ? 'unknown' : sdkKeyDigest(key),
        versions: versions,
        count: status == null
            ? null
            : (status.pending ? 1 : 0) |
                (status.keepAlive ? 2 : 0) |
                (status.live ? 4 : 0));
  }

  /// 已知在线入口：view/localData/serviceConfig/serviceRuntime；
  /// WorkCoverProvider 还在构造时追加一次 viewRevision，五项分别保留。
  static List<int>? providerVersions(ImageProvider<Object> provider) {
    final source = sourceProvider(provider);
    final key = sourceKeyOf(source);
    final managed = managedVersions(key);
    if (managed != null) return managed;
    if (key == null || !(key.startsWith('cover|') || key.startsWith('work|'))) {
      return null;
    }
    final count = source is WorkCoverProvider ? 5 : 4;
    final parts = key.split('|');
    if (parts.length <= count) return null;
    final values = parts.skip(parts.length - count).map(int.tryParse).toList();
    return values.any((v) => v == null) ? null : values.cast<int>();
  }

  /// 只解析已知 managed key 格式的末 4 段；未知类型不冒充零版本。
  static List<int>? managedVersions(String? key) {
    if (key == null || !key.startsWith('local_cover::')) return null;
    final parts = key.split('::');
    if (parts.length < 9) return null;
    final tail = parts.sublist(parts.length - 4);
    final values = <int>[];
    for (final part in tail) {
      final parsed = int.tryParse(part);
      if (parsed == null) return null;
      values.add(parsed);
    }
    return values;
  }
}

class DownloadedComicTile extends StatelessWidget {
  const DownloadedComicTile({
    super.key,
    required this.name,
    required this.author,
    required this.imagePath,
    this.imageProvider,
    this.onCoverReady,
    this.onCoverError,
    this.readingHistoryOverride,
    this.readingHistoryResolved = false,
    this.isFavoriteOverride,
    this.favoriteTarget,
    this.favoriteType,
    this.optimizeCoverDecode = false,
    this.gaplessCoverPlayback = false,
    this.maxTagRows,
    this.cardDisplayConfig,
    this.descriptionLeading,
    this.footer,
    this.coverKey,
    this.forceDetailedMode = false,
    this.authorMaxLines = 1,
    this.coverMaxWidthFraction,
    this.idColorKey = comicTileDisplayDefaultIdColor,
    this.coverObservationId,
    required this.type,
    required this.tag,
    required this.size,
    required this.onTap,
    required this.onLongTap,
    required this.onSecondaryTap,
  }) : assert(maxTagRows == null || maxTagRows > 0);

  final String size;
  final File imagePath;
  final ImageProvider<Object>? imageProvider;
  final ValueChanged<ImageProvider<Object>>? onCoverReady;

  /// 网络封面失败回调；本地封面（`FileImage` / `local_*::`）与
  /// [ArchiveImageProvider]（含被 `ResizeImage` / `CoverDecodeTarget` 包裹的
  /// 情况）不触发。调用方负责脱敏与去重。
  final void Function(Object error, StackTrace? stackTrace)? onCoverError;
  final History? readingHistoryOverride;

  /// 调用方已完成批量历史查询时设为 true。
  /// 此时 override 为 null 表示明确没有阅读记录；卡片不会再回查历史数据库。
  final bool readingHistoryResolved;
  final bool? isFavoriteOverride;

  /// Explicit online identity; titles are not stable favorite identifiers.
  final String? favoriteTarget;
  final FavoriteType? favoriteType;
  final bool optimizeCoverDecode;

  /// 保留网络封面旧帧直到替换 provider 首帧到达。默认关闭以保持其他卡片语义。
  final bool gaplessCoverPlayback;


  /// Limits the number of visual tag rows when set. Other callers keep the
  /// historical unrestricted tag layout by leaving this null.
  ///
  /// 只有 [cardDisplayConfig] 为空时才生效；配置存在时以配置为准。
  final int? maxTagRows;

  /// 「卡片信息显示」配置（本地收藏 / 在线收藏 / 搜索页-该源各一套）。
  ///
  /// 调用方按页面维度取一次配置传进来，卡片据此决定标签行数与标签区显隐。
  /// 为空表示"不使用可配置的卡片显示"，退回 [maxTagRows] 与默认显隐。
  final ComicTileDisplayConfig? cardDisplayConfig;

  /// 标签区最多渲染几行；不限行时为 null。
  int? get effectiveMaxTagRows => cardDisplayConfig?.maxTagRows ?? maxTagRows;

  /// 是否渲染标签区。
  bool get showTags => cardDisplayConfig?.showTags ?? true;

  /// 「标签显示行数」是否选了**不限**（`tagRows == 0`）。
  ///
  /// 需要与"没有配置"区分开：两者 `maxTagRows` 都是 null，但"不限"是用户主动
  /// 选了"尽量多显示"，要配小字号；而网络收藏/搜索页等"没传配置"的调用方应
  /// 保持默认字号。
  bool get unlimitedTagRows => cardDisplayConfig?.tagRows == 0;

  /// 描述区最上方的一行附加内容（如本地收藏卡片的「来源标识号」`jm<id>`）。
  ///
  /// 为空表示该卡片没有这一行；调用方负责按配置决定是否给出 Widget，卡片不做判断。
  final Widget? descriptionLeading;

  /// 描述区**底部**的附加区块（如下载管理器的进度区），排在 [descriptionLeading]
  /// 与卡片自带的 `size`/角标行**之下**。
  ///
  /// 插在 `_ComicDescription._withBottomInfo` 的 `Expanded(child: content)` 之后、
  /// `descriptionLeading` 之前：两套布局（有限行 / 不限行）都经该函数，所以
  /// 标题/标签的高度预算是**先扣掉这块**再分配的 —— 塞进 `content` 内部会让
  /// 标签区把标题挤没并溢出（R11）。
  ///
  /// 默认为空，收藏夹 / 已下载页不传时行高与现状一致。
  final Widget? footer;

  /// 详细档封面的锚点（下载管理器用）；只给测试与栅格量几何，不参与布局。
  ///
  /// 挂在详细档封面的 `Container`（圆角裁切那一层）上，而不是内部 `Image`：
  /// `Image` 会随解码状态换 key 重建，量几何不稳定。
  final Key? coverKey;

  /// 强制走详细档，忽略 `settings[44]` 的「卡片样式」设置。
  ///
  /// 下载管理器的卡片需要固定的信息层级（标题 / 章节行 / 角标 / 进度区），
  /// 简略档（封面 + 单行标题）会把这些全丢掉。收藏夹 / 已下载页保持默认
  /// `false`，仍按设置走。
  final bool forceDetailedMode;

  /// 该行颜色键（见 `comicTileDisplayIdColorOptions`），默认橙色。
  ///
  /// 传键而不是 `Color`：`black` 在深色模式下要变成纯白，必须在 build 时按
  /// 当前主题解析，预先算好的 `Color` 做不到。
  final String idColorKey;

  final int authorMaxLines;
  final double? coverMaxWidthFraction;

  /// 观察用作品身份（S0b）。宿主在开启时传稳定 id 以便逐帧配对。
  ///
  /// 观察器默认关闭；该值不影响渲染或业务缓存身份。
  final String? coverObservationId;
  final String author;
  final String name;
  final void Function() onTap;
  final void Function() onLongTap;
  final void Function(TapDownDetails details) onSecondaryTap;
  final String? type;
  final List<String> tag;

  /// 标签列表；「显示标签」关闭时直接返回 null，标签区随之不渲染。
  ///
  /// 走 null 而不是空列表，是为了复用 [tags] 既有语义（null = 该卡片没有
  /// 标签区），避免为了显隐再引入一条并行的分支。
  List<String>? get tags => showTags ? tag : null;

  String get description => size;

  String get subTitle => author;

  String get title => name;

  bool get enableLongPressed => true;

  String? get badge => type;

  String? get comicID => null;

  bool get showFavorite => appdata.settings[72] == '1';

  bool get showReadingPosition => appdata.settings[73] == '1';

  /// 阅读位置只使用宿主提供的批量快照。
  ///
  /// 列表卡片可能在滚动帧中反复 build，不能在这里回查本地数据库；
  /// [readingHistoryResolved] 保留为宿主的解析状态声明，便于调用方明确
  /// `null` 是“已知无记录”还是尚未加载。
  History? get readingHistory => readingHistoryOverride;

  @override
  Widget build(BuildContext context) {
    final typeSetting = appdata.settings[44].split(',').first;
    // `forceDetailedMode` 只对"要固定信息层级"的宿主开放（下载管理器）：
    // `settings[44]` 选简略档时，简略布局只有封面 + 单行标题，标题/章节/进度区
    // 会整体丢失。收藏夹/已下载不传，仍按设置走。
    final detailedMode =
        forceDetailedMode || typeSetting == "0" || typeSetting == "3";
    final child =
        detailedMode ? _buildDetailedMode(context) : _buildBriefMode(context);

    if (!showFavorite) return _withCoverMotion(context, child, detailedMode);
    if (isFavoriteOverride != null) {
      return _withCoverMotion(
          context,
          _withFavoriteBadge(child, detailedMode, isFavoriteOverride!),
          detailedMode);
    }
    // Keep the expensive card content intact when only membership changes.
    return StreamBuilder<List<FavGroup>>(
      stream: LocalFavoritesManager().allFoldersStream,
      builder: (context, snapshot) => _withCoverMotion(
          context,
          _withFavoriteBadge(child, detailedMode, _resolveFavoriteState()),
          detailedMode),
    );
  }

  Widget _withCoverMotion(
      BuildContext context, Widget child, bool detailedMode) {
    final scope = CoverMotionScope.maybeOf(context);
    if (scope == null || !scope.enabled) return child;
    final style = scope.settings?.list ?? CoverMotionStyleSettings.listDefaults;
    final itemId = coverObservationId ?? comicID ?? '$name|$author';
    return CoverMotionEntrance(
      itemId: itemId,
      variant: style.entrance.variant,
      isList: true,
      brief: !detailedMode,
      v4Tuning: style.v4Tuning,
      entranceEnabled: scope.enabled && style.entranceEnabled,
      playOnce: true,
      child: child,
    );
  }

  Widget _withFavoriteBadge(Widget child, bool detailedMode, bool isFavorite) {
    if (!isFavorite) {
      return child;
    }

    return Stack(
      children: [
        Positioned.fill(child: child),
        Positioned(
          left: detailedMode ? 16 : 6,
          top: 8,
          child: Container(
            height: 24,
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(4)),
            clipBehavior: Clip.antiAlias,
            child: Row(children: [
              Container(
                height: 24,
                width: 24,
                color: Colors.green,
                child: const Icon(Icons.bookmark_rounded,
                    size: 16, color: Colors.white),
              ),
            ]),
          ),
        )
      ],
    );
  }

  bool _resolveFavoriteState() {
    final override = isFavoriteOverride;
    if (override != null) {
      return override;
    }
    if (favoriteTarget != null && favoriteType != null) {
      return LocalFavoritesManager()
          .isComicFavorited(favoriteTarget!, favoriteType!);
    }
    final target = comicID;
    return target == null
        ? _checkFavorite()
        : LocalFavoritesManager().isExist(target);
  }

  bool _checkFavorite() {
    try {
      final fav = LocalFavoritesManager();
      final types = [
        FavoriteType.picacg,
        FavoriteType.ehentai,
        FavoriteType.jm,
        FavoriteType.hitomi,
        FavoriteType.htManga,
        FavoriteType.nhentai,
        FavoriteType.copyManga,
        FavoriteType.komiic,
      ];
      for (final ft in types) {
        if (fav.isComicFavorited(name, ft)) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  Widget _buildDetailedMode(BuildContext context) {
    return LayoutBuilder(builder: (context, constrains) {
      final height = constrains.maxHeight - 16;
      final coverWidth = coverMaxWidthFraction == null
          ? height * 0.68
          : math.min(
              height * 0.68, constrains.maxWidth * coverMaxWidthFraction!);
      return InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        onLongPress: enableLongPressed ? onLongTap : null,
        onSecondaryTapDown: onSecondaryTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 24, 8),
          child: Row(
            children: [
              Container(
                key: coverKey,
                width: coverWidth,
                height: double.infinity,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                clipBehavior: Clip.antiAlias,
                child: _buildImage(context),
              ),
              SizedBox.fromSize(size: const Size(16, 5)),
              Expanded(
                child: _ComicDescription(
                  title: title.replaceAll("\n", ""),
                  user: subTitle,
                  userMaxLines: authorMaxLines,
                  description: description,
                  subDescription: _buildReadingPosition(),
                  descriptionLeading: descriptionLeading,
                  footer: footer,
                  idColorKey: idColorKey,
                  compactTags: unlimitedTagRows,
                  badge: badge,
                  tags: tags,
                  maxLines: 2,
                  maxTagRows: effectiveMaxTagRows,
                ),
              ),
            ],
          ),
        ),
      );
    });
  }

  Widget _buildBriefMode(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        elevation: 1,
        child: Stack(
          children: [
            Positioned.fill(
              child: Container(
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                clipBehavior: Clip.antiAlias,
                child: _buildImage(context),
              ),
            ),
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.3),
                      Colors.black.withValues(alpha: 0.5),
                    ],
                  ),
                  borderRadius: const BorderRadius.only(
                    bottomLeft: Radius.circular(8),
                    bottomRight: Radius.circular(8),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                  child: Text(
                    title.replaceAll("\n", ""),
                    style: const TextStyle(
                      fontWeight: FontWeight.w500,
                      fontSize: 14.0,
                      color: Colors.white,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: onTap,
                  onLongPress: enableLongPressed ? onLongTap : null,
                  onSecondaryTapDown: onSecondaryTap,
                  borderRadius: BorderRadius.circular(8),
                  child: const SizedBox.expand(),
                ),
              ),
            )
          ],
        ),
      ),
    );
  }

  /// 「阅读位置」行（`E1 · P12`）；无阅读记录时返回 null。
  ///
  /// 070：早年这里在"没有内容"时返回 `SizedBox.shrink()`，于是
  /// [subDescription] 恒非空，[_hasBottomInfo] 永远判真 —— 管理器单章任务
  /// 明明没有底部信息，仍会留下 2dp 空行。改成 null 才是"这一行不存在"。
  Widget? _buildReadingPosition() {
    if (!showReadingPosition) {
      return null;
    }
    final history = readingHistory;
    if (history == null) {
      return null;
    }

    final page = history.page <= 0 ? 1 : history.page;
    final ep = history.ep <= 0 ? null : history.ep;
    final text = ep == null ? 'P$page' : 'E$ep · P$page';
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          color: Colors.orange.shade700,
          fontWeight: FontWeight.w500,
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  Widget _buildImage(BuildContext context) {
    final provider = imageProvider;
    final resolvedProvider = provider ??
        (imagePath.path.isEmpty
            ? null
            : FileImage(imagePath) as ImageProvider<Object>);
    if (resolvedProvider == null) {
      return const Center(child: Icon(Icons.image_not_supported));
    }
    if (!optimizeCoverDecode) {
      return _buildCoverImage(context, resolvedProvider, resolvedProvider,
          gaplessPlayback: gaplessCoverPlayback);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final target = constraints.maxWidth.isFinite &&
                constraints.maxHeight.isFinite &&
                constraints.maxHeight > 0
            ? coverFramePhysicalTarget(
                Size(constraints.maxWidth, constraints.maxHeight),
                MediaQuery.devicePixelRatioOf(context))
            : null;
        final displayProvider = target != null
            ? CoverDecodeTarget(resolvedProvider,
                frameWidth: target.width,
                frameHeight: target.height,
                fit: BoxFit.cover)
            : resolvedProvider;
        return _buildCoverImage(context, resolvedProvider, displayProvider,
            gaplessPlayback: true);
      },
    );
  }

  /// 解包 `ResizeImage` / `CoverDecodeTarget` 后判断是否为本地归档封面。
  /// 归档解压失败不是网络封面失败，不能上报给列表的 `onCoverError`。
  bool _isArchiveCover(ImageProvider<Object> provider) {
    var current = provider;
    while (true) {
      if (current is ResizeImage) {
        current = current.imageProvider;
        continue;
      }
      if (current is CoverDecodeTarget) {
        current = current.imageProvider;
        continue;
      }
      return current is ArchiveImageProvider;
    }
  }

  Widget _buildCoverImage(
      BuildContext context,
      ImageProvider<Object> sourceProvider,
      ImageProvider<Object> displayProvider,
      {required bool gaplessPlayback}) {
    final scope = CoverMotionScope.maybeOf(context);
    final isLocal = sourceProvider is FileImage ||
        (sourceProvider is StreamImageProvider &&
            (sourceProvider.imageKey.startsWith('local_cover::') ||
                sourceProvider.imageKey.startsWith('local_file::')));
    Widget buildImage(ValueChanged<bool>? onFirstFrame) {
      if (isLocal) {
        return _RecoverableLocalComicCover(
            sourceProvider: sourceProvider,
            displayProvider: displayProvider,
            gaplessPlayback: gaplessPlayback,
            onCoverReady: onCoverReady,
            onFirstFrame: onFirstFrame,
            observationId: coverObservationId);
      }
      final reportable = !_isArchiveCover(sourceProvider);
      // 未开观察、未接入 ready 动效且调用方不需要回调时保持原样，避免给所有卡片
      // 无条件新增 frameBuilder。
      final needsFrameBuilder = onCoverReady != null ||
          CoverObservation.enabled ||
          onFirstFrame != null;
      return Image(
        image: displayProvider,
        frameBuilder: !needsFrameBuilder
            ? null
            : (imageContext, child, frame, synchronous) {
                if (frame != null || synchronous) {
                  onFirstFrame?.call(synchronous);
                }
                if (onCoverReady != null && (frame != null || synchronous)) {
                  onCoverReady!(displayProvider);
                }
                if (CoverObservation.enabled) {
                  CoverObservation.observeFrame(imageContext, displayProvider,
                      action: 'tile',
                      frame: frame,
                      canonicalId: coverObservationId);
                }
                return child;
              },
        fit: BoxFit.cover,
        height: double.infinity,
        gaplessPlayback: gaplessPlayback,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, error, stackTrace) {
          if (reportable) onCoverError?.call(error, stackTrace);
          if (CoverObservation.enabled) {
            CoverObservation.record(
              'tile',
              'error',
              subject:
                  _observationSubjectFor(coverObservationId, sourceProvider),
              detail: CoverObservation.digest(error.runtimeType),
            );
          }
          return const Center(child: Icon(Icons.image_not_supported));
        },
      );
    }

    if (scope == null || !scope.enabled) return buildImage(null);
    final style = scope.settings?.list ?? CoverMotionStyleSettings.listDefaults;
    final itemId = coverObservationId ?? comicID ?? '$name|$author';
    return CoverMotionReadyOverlay(
      imageProvider: displayProvider,
      imageBuilderWithSyncInfo: (_, onFirstFrame) => buildImage(onFirstFrame),
      previouslySeen: scope.playedIds.contains(itemId),
      itemScopeKey: scope.itemScopeKey,
      contentIdentity: coverKey ?? coverObservationId ?? "$name|$author",
      placeholder: const Center(child: Icon(Icons.image_not_supported)),
      variant: style.ready,
      tuning: style.readyTuning,
      radius: 8,
      fit: BoxFit.cover,
      // gapless 在线 provider 刷新解析结果时，作品显示身份保持不变，沿用旧帧即可。
      replayOnProviderChange: !gaplessPlayback,
      // 首次进入且用户还没滚动时，同步热缓存帧也播 R1（第一次进页面有封面
      // 过渡）；滚动后新出现的卡保持直接终态，避免回挂时重复淡入。
      animateSynchronousFrame: !scope.lateEntranceClosed,
    );
  }

  /// 观察用摘要：优先稳定 id，否则取已知 provider 身份；未知明确标记。
  ///
  /// 只在真正记录事件时调用，关闭态不产生任何摘要计算。
  static String _observationSubjectFor(
      String? observationId, ImageProvider<Object> provider) {
    return CoverObservation.subjectFor(observationId, provider);
  }
}

/// Evicting an error from ImageCache does not detach an already failed Image.
/// A local storage read may recover after the provider's transient-cache TTL,
/// so remount that Image once, without retrying network covers or every rebuild.
class _RecoverableLocalComicCover extends StatefulWidget {
  const _RecoverableLocalComicCover({
    required this.sourceProvider,
    required this.displayProvider,
    required this.gaplessPlayback,
    this.onCoverReady,
    this.onFirstFrame,
    this.observationId,
  });

  final ImageProvider<Object> sourceProvider, displayProvider;
  final bool gaplessPlayback;
  final ValueChanged<ImageProvider<Object>>? onCoverReady;
  final ValueChanged<bool>? onFirstFrame;
  final String? observationId;

  @override
  State<_RecoverableLocalComicCover> createState() =>
      _RecoverableLocalComicCoverState();
}

class _RecoverableLocalComicCoverState
    extends State<_RecoverableLocalComicCover> with WidgetsBindingObserver {
  static const _retryDelay = Duration(seconds: 5);
  Timer? _retryTimer;
  bool _failed = false, _retryUsed = false, _retrying = false;
  bool _routeActive = true, _appActive = true;
  int _revision = 0, _sourceGeneration = 0;

  /// 只用于「错误重试」时强制重建 `Image` 元素重新 resolve。
  ///
  /// 不能把它绑到 [revision]（每次源/显示 provider 变化都 +1）：那会让下载完成
  /// 等本地数据变化引起的 provider 重建把 `Image` 元素整个换掉，`gaplessPlayback`
  /// 失去旧帧可保持，封面在异步读盘期间露出占位 → 实机表现为成片闪烁
  /// （2026-11-30 16 号 §37）。
  int _resolveRevision = 0;
  late ImageProvider<Object> _displayProvider;

  bool get _canRetry => mounted && _routeActive && _appActive;

  /// 观察器用的作品摘要：优先用调用方给的稳定 id，否则用 provider key 摘要。
  String get _observationSubject =>
      CoverObservation.subjectFor(widget.observationId, widget.sourceProvider);

  void _observe(String phase, {String? detail, int? count}) {
    if (!CoverObservation.enabled) return;
    final source = widget.sourceProvider;
    CoverObservation.record(
      'tile',
      phase,
      subject: _observationSubject,
      detail: detail,
      count: count,
      sourceKey: CoverObservation.sourceDigest(source),
      displayKey: CoverObservation.displayDigest(_displayProvider),
      versions:
          CoverObservation.managedVersions(CoverObservation.sourceKeyOf(source))
                  ?.join(',') ??
              'unknown',
    );
  }

  @override
  void initState() {
    super.initState();
    _displayProvider = widget.displayProvider;
    _appActive = WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _observe('attach', count: _revision);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasRouteActive = _routeActive;
    _routeActive = TickerMode.valuesOf(context).enabled;
    if (wasRouteActive != _routeActive) {
      _observe('route', detail: _routeActive ? 'active' : 'inactive');
    }
    if (!_routeActive) {
      _cancelRetry();
    } else {
      _queueRetry();
    }
  }

  @override
  void didUpdateWidget(covariant _RecoverableLocalComicCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sourceProvider != widget.sourceProvider) {
      _cancelRetry();
      _sourceGeneration++;
      _revision++;
      _failed = _retryUsed = _retrying = false;
      _observe('source', count: _revision);
    }
    if (!_sameDisplayTarget(_displayProvider, widget.displayProvider)) {
      _displayProvider = widget.displayProvider;
      _observe('display', count: _revision);
    }
  }

  bool _sameDisplayTarget(
      ImageProvider<Object> before, ImageProvider<Object> after) {
    if (before is CoverDecodeTarget && after is CoverDecodeTarget) {
      return before.imageProvider == after.imageProvider &&
          before.frameWidth == after.frameWidth &&
          before.frameHeight == after.frameHeight &&
          before.fit == after.fit &&
          before.maximumEdge == after.maximumEdge &&
          before.maximumPixels == after.maximumPixels;
    }
    return before == after;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasActive = _appActive;
    _appActive = state == AppLifecycleState.resumed;
    if (!_appActive) {
      _cancelRetry();
    } else if (!wasActive && _failed) {
      // Permission helpers can recover while the application is backgrounded.
      // Only failed cards get one new opportunity in this foreground session.
      _retryUsed = false;
      _queueRetry();
    }
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _queueRetry() {
    if (!_canRetry ||
        !_failed ||
        _retryUsed ||
        _retrying ||
        _retryTimer != null) {
      return;
    }
    _retryTimer = Timer(_retryDelay, () {
      _retryTimer = null;
      unawaited(_retry());
    });
  }

  Future<void> _retry() async {
    if (!_canRetry || !_failed || _retryUsed || _retrying) return;
    final generation = _sourceGeneration;
    final source = widget.sourceProvider;
    final display = widget.displayProvider;
    _retrying = true;
    if (source is BaseImageProvider) {
      // A codec failure may have cached malformed bytes before decoding failed.
      BaseImageProvider.evictKey(source.key);
    }
    try {
      await display.evict(
          configuration: createLocalImageConfiguration(context));
    } catch (_) {
      // A provider that cannot obtain its key still receives only one retry.
    }
    if (!mounted || generation != _sourceGeneration) return;
    _retrying = false;
    if (!_canRetry) return;
    setState(() {
      _retryUsed = true;
      _failed = false;
      _displayProvider = widget.displayProvider;
      _revision++;
      _resolveRevision++;
    });
  }

  @override
  void dispose() {
    _cancelRetry();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Image(
        key: ValueKey(_resolveRevision),
        image: _displayProvider,
        fit: BoxFit.cover,
        height: double.infinity,
        gaplessPlayback: widget.gaplessPlayback,
        filterQuality: FilterQuality.medium,
        frameBuilder: (imageContext, child, frame, synchronous) {
          if (frame != null || synchronous) {
            widget.onFirstFrame?.call(synchronous);
          }
          if (frame != null || synchronous) {
            widget.onCoverReady?.call(_displayProvider);
          }
          if (frame != null) {
            _failed = false;
            _cancelRetry();
            if (CoverObservation.enabled) {
              CoverObservation.observeFrame(imageContext, _displayProvider,
                  action: 'tile',
                  frame: frame,
                  canonicalId: widget.observationId,
                  revision: _revision);
            }
          }
          return child;
        },
        errorBuilder: (_, __, ___) {
          _failed = true;
          _queueRetry();
          _observe('error', count: _revision);
          return const Center(child: Icon(Icons.image_not_supported));
        },
      );
}

class _ComicDescription extends StatelessWidget {
  const _ComicDescription({
    required this.title,
    required this.user,
    this.userMaxLines = 1,
    required this.description,
    this.subDescription,
    this.descriptionLeading,
    this.footer,
    this.idColorKey = comicTileDisplayDefaultIdColor,
    this.compactTags = false,
    this.badge,
    this.maxLines = 2,
    this.maxTagRows,
    this.tags,
  });

  final String title;
  final String user;
  final int userMaxLines;
  final String description;
  final Widget? subDescription;

  /// 描述区最上方的附加行（来源标识号等）；为空不占任何高度。
  ///
  /// 传入的 Widget 不要自带颜色/字号：本组件会用 `idColorKey` 与 12pt 包一层
  /// [DefaultTextStyle]，自带样式会把它盖掉。
  final Widget? descriptionLeading;

  /// 描述区底部的附加区块（进度区等），插在内容 `Expanded` 之后、
  /// [descriptionLeading] 之前；为空不占任何高度。
  final Widget? footer;

  /// [descriptionLeading] 的颜色键。
  final String idColorKey;

  /// 标签区是否用"紧凑字号"（「标签显示行数」选了不限时）。
  final bool compactTags;
  final String? badge;
  final List<String>? tags;
  final int maxLines;
  final int? maxTagRows;

  @override
  Widget build(BuildContext context) {
    final visibleTags = tags
        ?.map((element) => element.trim())
        .where((element) => element.isNotEmpty)
        .toList(growable: false);
    if (maxTagRows != null) {
      return _buildLimitedLayout(context, visibleTags);
    }
    return _withBottomInfo(
        context,
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style:
                  const TextStyle(fontWeight: FontWeight.w500, fontSize: 14.0),
              maxLines: maxLines,
              overflow: TextOverflow.ellipsis,
            ),
            if (user.isNotEmpty)
              Text(user,
                  style: const TextStyle(fontSize: 10.0),
                  maxLines: userMaxLines,
                  overflow: TextOverflow.ellipsis),
            const SizedBox(height: 4),
            if (visibleTags != null)
              // 外面套 Align(heightFactor: 1)：Flexible 给的是 loose 约束，但 Wrap
              // 在**有界高度**下会被拉满（实测每个标签之间被撑到 90+dp，表现为标签
              // 之间出现巨大空隙、卡片内容整体溢出）。heightFactor: 1 让 Wrap 贴内容
              // 高度收缩；项目里 `_buildLimitedLayout` 踩过同一个坑（那里选了"不套
              // Align"，因为它需要被 maxHeight 裁剪，这里不需要）。
              Flexible(
                child: Align(
                  alignment: Alignment.topLeft,
                  heightFactor: 1,
                  child: Wrap(
                    runAlignment: WrapAlignment.start,
                    clipBehavior: Clip.antiAlias,
                    crossAxisAlignment: WrapCrossAlignment.end,
                    children: [
                      for (var s in visibleTags)
                        ComicTagChip(
                          tag: s,
                          maxWidth: 1e6,
                          // 用户选了"不限"就配小字号（想多看点标签）；其余调用方
                          // （网络收藏 / 搜索页）保持默认字号。
                          fontSize: compactTags
                              ? tagChipBaseFontSizeFor(null)
                              : tagChipBaseFontSizeFor(2),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        limited: false);
  }

  Widget _buildLimitedLayout(
    BuildContext context,
    List<String>? visibleTags,
  ) {
    final hasTags = visibleTags != null && visibleTags.isNotEmpty;
    return _withBottomInfo(
        context,
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // flex 2 : 3 —— 高度不够时**标题先让位**，标签区拿大头。
            // 定高卡片里"标签实际显示几行"由可用高度决定（不是只看 tagRows 配置），
            // 标题多占一行就等于标签少显示一行；实测用户样本：标题 2 行 + id 行会把
            // 标签区压到只剩 1 行，于是"设 2 行/3 行都只显示 1 行"。
            Flexible(
              flex: 2,
              fit: FlexFit.loose,
              child: Text(
                title,
                style: const TextStyle(
                    fontWeight: FontWeight.w500, fontSize: 14.0),
                maxLines: maxLines,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (user.isNotEmpty)
              Text(
                user,
                style: const TextStyle(fontSize: 10.0),
                maxLines: userMaxLines,
                overflow: TextOverflow.ellipsis,
              ),
            if (hasTags) ...[
              const SizedBox(height: 4),
              // Keep the existing title/tag flex budget and row fitting inside the
              // upper area. The footer has already reserved its own height.
              Flexible(
                flex: 3,
                child: ComicTagWrap.fitted(
                  tags: visibleTags,
                  maxRows: maxTagRows!,
                  baseFontSize: tagChipBaseFontSizeFor(maxTagRows),
                ),
              ),
            ],
          ],
        ),
        limited: true);
  }

  /// 底部行有没有内容可画。
  ///
  /// 070：下载管理器单章任务把 `size` 传空串、`type` 传 null，底部整行必须
  /// **完全不占高度**；否则空 `Text` + 外面那圈 2dp 间隔仍会挤掉标签区，
  /// 视觉上就是一条莫名空白。
  bool get _hasBottomInfo =>
      subDescription != null ||
      description.isNotEmpty ||
      (badge != null && badge!.isNotEmpty);

  /// Reserve the footer's height first. The remaining space belongs to the
  /// title/author/tags, so empty or hidden tags never pull the footer upward.
  Widget _withBottomInfo(BuildContext context, Widget content,
      {required bool limited}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: content),
        if (footer != null) ...[
          const SizedBox(height: 2),
          footer!,
        ],
        if (descriptionLeading != null) ...[
          const SizedBox(height: 2),
          DefaultTextStyle.merge(
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: resolveComicTileIdColor(context, idColorKey),
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            child: descriptionLeading!,
          ),
        ],
        // 070：没有底部信息时连 2dp 间隔一起省掉，避免"空行"。
        if (_hasBottomInfo) ...[
          const SizedBox(height: 2),
          _buildFooter(limited: limited),
        ],
      ],
    );
  }

  Widget _buildFooter({required bool limited}) {
    // 走到这里时 [_hasBottomInfo] 已为真；仍然在无内容时收缩成 0，作为二道防线。
    if (!_hasBottomInfo) return const SizedBox.shrink();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (subDescription != null) subDescription!,
              // 空 `description`（管理器单章）不再画一个 12pt 空 Text。
              if (description.isNotEmpty)
                Text(
                  description,
                  style: const TextStyle(fontSize: 12.0),
                  maxLines: limited ? 1 : null,
                  overflow: limited ? TextOverflow.ellipsis : null,
                ),
            ],
          ),
        ),
        if (badge != null && badge!.isNotEmpty) _ComicBadge(text: badge!),
      ],
    );
  }
}

/// 卡片上的角标（「已下载」等）。
///
/// **两条布局分支（有限/无限）必须共用这一个实现**：它们原先各写一份，改小
/// 时只改了一处，于是「不限」档的卡片角标仍是旧的大尺寸（用户实测发现）。
class _ComicBadge extends StatelessWidget {
  const _ComicBadge({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      // 紧凑角标：原来的 6/4 padding + 12pt 文字高约 23dp，是 footer 中最高的
      // 元素，而 footer 与标签区在**抢同一段高度**（定高卡片）。压到约 15dp
      // 把行高还给标签区。
      padding: const EdgeInsets.fromLTRB(5, 1, 5, 2),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.tertiaryContainer,
        borderRadius: const BorderRadius.all(Radius.circular(8)),
      ),
      child: Text(text, style: const TextStyle(fontSize: 10)),
    );
  }
}
