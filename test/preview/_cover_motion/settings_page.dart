/// 「封面显示动效」设置子页（**用于落地**：以后可直接搬进
/// `lib/pages/settings/`）。
///
/// 结构与项目现有设置页一致：子页标题 + 分组（section header + ListTile 行）
/// + 控件（`DropdownButton` / `Slider` / `Switch`）。分组：
///
/// 1. 总开关「启用封面显示动效」；
/// 2. **列表卡片**：入场动效、加载过渡、过渡时长、浮现幅度；
/// 3. **瀑布流卡片**：同结构（默认与列表一致，标注「待定」）；
/// 4. **预览**：两张真实卡片（列表详细档 + 瀑布流）实时响应设置 + 重播；
/// 5. **恢复默认**：列表 V3 + R5 + 880ms + 0.80；
/// 6. 底部说明：影响范围 / 「减少动态效果」自动跳过 / 落地时设置项追加到
///    `settings` 尾部（位置寻址）。
///
/// 设置只通过 [CoverMotionSettings] 传递：本页是**受控组件**
/// （`settings` + `onChanged`），不持有任何设置状态，便于直接落地。
library;

import 'dart:io';

import 'package:flutter/material.dart';

import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart'
    show WaterfallTagDisplayConfig;
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart'
    show CoverDecodeTarget;
import 'package:picakeep/foundation/image_pipeline/cover_thumbnail_size.dart'
    show coverFramePhysicalTarget;
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show IllustLibraryEntry;
import 'package:picakeep/pages/local_library_illust_card.dart'
    show IllustCard, illustCardGap, illustCardImageRadius;

import 'animated_segmented_control.dart';
import 'cover_motion.dart';
import 'cover_motion_settings.dart';
import 'fixtures.dart';
import 'load_transition.dart';

/// 瀑布流预览卡在设置页里的固定宽度（390 宽下留出两侧边距）。
const double _kWaterfallPreviewWidth = 168;

/// 列表预览卡的高度：对齐已下载页详细档格子高（真实卡在 160 左右最容易看动效）。
const double _kListPreviewHeight = 160;

/// 「封面显示动效」设置子页。
class CoverMotionSettingsPage extends StatefulWidget {
  const CoverMotionSettingsPage({
    super.key,
    required this.settings,
    required this.onChanged,
    this.springFeel = SegmentedSpringFeel.defaults,
    this.onSpringFeelChanged,
  });

  /// 当前设置（受控）。
  final CoverMotionSettings settings;

  /// 任一设置项变化时回调（父层负责保存/预览重播）。
  final ValueChanged<CoverMotionSettings> onChanged;

  /// 分段控件手感（受控；与封面动效设置无关，见 [SegmentedSpringFeel]）。
  final SegmentedSpringFeel springFeel;

  /// 手感滑条变化时回调。为 null 表示这一组不显示可调（只读展示）。
  final ValueChanged<SegmentedSpringFeel>? onSpringFeelChanged;

  @override
  State<CoverMotionSettingsPage> createState() =>
      _CoverMotionSettingsPageState();
}

class _CoverMotionSettingsPageState extends State<CoverMotionSettingsPage> {
  /// 预览区「已播过」集合：设置页的预览卡每次都该重新播，所以传空集；
  /// 但仍需要比卡片长寿的对象（列表不保活，离屏会重建）。
  final Set<String> _previewPlayedIds = <String>{};

  /// 预览重播令牌：换 key 让两张预览卡整块重建重新播。
  int _previewToken = 0;

  /// 手感演示条当前档位（只影响演示本身）。
  int _feelDemoIndex = 1;

  CoverMotionSettings get _s => widget.settings;

  void _update(CoverMotionSettings next) {
    if (next == _s) return;
    widget.onChanged(next);
  }

  void _updateStyle(
    CoverMotionStyleSettings next, {
    required bool waterfall,
  }) {
    _update(waterfall
        ? _s.copyWith(waterfall: next)
        : _s.copyWith(list: next));
  }

  void _replayPreview() {
    _previewPlayedIds.clear();
    setState(() => _previewToken++);
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      // 整页可滚：内容较多（三组设置 + 两张预览卡 + 说明），390×844 一屏放不下。
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildSubPageHeader(context),
          _buildMasterSwitch(context),
          const Divider(height: 1),
          _buildStyleSection(
            context,
            title: '列表卡片',
            subtitle: '已下载 / 搜索等列表里的大卡片',
            style: _s.list,
            waterfall: false,
          ),
          const Divider(height: 1),
          _buildStyleSection(
            context,
            title: '瀑布流卡片',
            subtitle: '插画瀑布流里的小卡片',
            style: _s.waterfall,
            waterfall: true,
          ),
          const Divider(height: 1),
          _buildPreviewSection(context),
          const Divider(height: 1),
          _buildSegmentedFeelSection(context),
          const Divider(height: 1),
          _buildRestoreDefaults(context),
          _buildFooterNotes(context),
        ],
      ),
    );
  }

  // ── 子页标题 ──────────────────────────────────────────────────────────────

  Widget _buildSubPageHeader(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 16, 4),
      child: Row(
        children: <Widget>[
          // 子页返回箭头「外观」：预览里没有上一级设置页，点它不导航，
          // 只用于让这一屏看起来就是落地后的样子（真实落地时换成 BackButton）。
          IconButton(
            tooltip: '返回（预览外观，不导航）',
            onPressed: () {
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(
                  content: Text('这是预览页：返回箭头只用于还原落地后的外观'),
                  duration: Duration(seconds: 2),
                ),
              );
            },
            icon: const Icon(Icons.arrow_back),
          ),
          Expanded(
            child: Text(
              '封面显示动效',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  // ── 总开关 ────────────────────────────────────────────────────────────────

  Widget _buildMasterSwitch(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return SwitchListTile.adaptive(
      value: _s.enabled,
      onChanged: (bool value) => _update(_s.copyWith(enabled: value)),
      title: const Text('启用封面显示动效'),
      subtitle: Text(
        _s.enabled ? '卡片出现时播放入场与加载过渡' : '关闭后直接显示终态（等同「减少动态效果」）',
        style: theme.textTheme.bodySmall,
      ),
      secondary: const Icon(Icons.animation),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      dense: true,
    );
  }

  // ── 一个「卡片形态」分组 ──────────────────────────────────────────────────

  Widget _buildStyleSection(
    BuildContext context, {
    required String title,
    required String subtitle,
    required CoverMotionStyleSettings style,
    required bool waterfall,
  }) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    // 关闭总开关时整组控件置灰（但保留可见，便于看清当前配置）。
    final bool enabled = _s.enabled;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _SectionHeader(title: title, subtitle: subtitle),
        // 入场动效：6 档（V1–V4/V6 + 「关闭」）→ 圆角方形分段控件，一行放得下。
        _ControlRow(
          label: '入场动效',
          hint: waterfall
              ? '默认与列表一致；V4 = 600ms/24dp/120ms 步长（瀑布流只位移）'
              : '整卡：从更小/更靠下浮现到位；V4 = 600ms/24dp/120ms 步长',
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: AnimatedSegmentedControl<CoverMotionEntranceChoice>(
            segments: <AnimatedSegment<CoverMotionEntranceChoice>>[
              for (final CoverMotionEntranceChoice choice
                  in CoverMotionEntranceChoice.values)
                AnimatedSegment<CoverMotionEntranceChoice>(
                  value: choice,
                  // 6 档在 390 宽下每档约 59dp：用「V4 交错」这种短名，字号 11。
                  label: choice.label,
                ),
            ],
            selected: style.entrance,
            onChanged: enabled
                ? (CoverMotionEntranceChoice value) => _updateStyle(
                      style.copyWith(entrance: value),
                      waterfall: waterfall,
                    )
                : null,
            // 6 档 + 中文：字号降到 11，390 宽仍可读（375 也不会溢）。
            fontSize: 11,
            height: 34,
            padding: 2,
          ),
        ),
        const _ControlRow(
          label: '加载过渡',
          hint: '只作用于封面图区域，标题文字不动',
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: AnimatedSegmentedControl<LoadTransitionVariant>(
            segments: <AnimatedSegment<LoadTransitionVariant>>[
              for (final LoadTransitionVariant variant
                  in LoadTransitionVariant.values)
                AnimatedSegment<LoadTransitionVariant>(
                  value: variant,
                  label: variant.label.split(' ').first,
                ),
            ],
            selected: style.ready,
            onChanged: enabled
                ? (LoadTransitionVariant value) => _updateStyle(
                      style.copyWith(ready: value),
                      waterfall: waterfall,
                    )
                : null,
            fontSize: 11,
            height: 34,
            padding: 2,
          ),
        ),
        // 过渡时长：R4 是硬切（恒 0ms），滑条仍显示数字但注明不生效。
        _SliderRow(
          label: '过渡时长',
          valueText: style.ready == LoadTransitionVariant.r4HardCut
              ? '${style.durationMs}ms（R4 硬切恒 0）'
              : '${style.durationMs}ms',
          value: style.durationMs
              .clamp(LoadTransitionSpec.minTransitionMs,
                  LoadTransitionSpec.maxTransitionMs)
              .toDouble(),
          min: LoadTransitionSpec.minTransitionMs.toDouble(),
          max: LoadTransitionSpec.maxTransitionMs.toDouble(),
          divisions: (LoadTransitionSpec.maxTransitionMs -
                  LoadTransitionSpec.minTransitionMs) ~/
              LoadTransitionSpec.transitionStepMs,
          enabled: enabled,
          onChanged: (double value) => _updateStyle(
            style.copyWith(durationMs: value.round()),
            waterfall: waterfall,
          ),
        ),
        _SliderRow(
          label: '浮现幅度',
          valueText: '起点 ${style.scaleFrom.toStringAsFixed(2)}',
          value: style.scaleFrom,
          min: LoadTransitionSpec.r5ScaleMin,
          max: LoadTransitionSpec.r5ScaleMax,
          divisions: ((LoadTransitionSpec.r5ScaleMax -
                      LoadTransitionSpec.r5ScaleMin) *
                  100)
              .round(),
          enabled: enabled,
          // R1/R2/R4 不使用幅度：控件保持可调（用户可能先调再换版本），
          // 但 hint 里说明只有 R3/R5 生效。
          hint: style.ready == LoadTransitionVariant.r3ScaleFade ||
                  style.ready == LoadTransitionVariant.r5RiseUp
              ? null
              : '当前版本不使用幅度',
          onChanged: (double value) => _updateStyle(
            style.copyWith(scaleFrom: (value * 100).roundToDouble() / 100),
            waterfall: waterfall,
          ),
        ),
        _SliderRow(
          label: 'V4 时长',
          valueText: '${style.v4DurationMs}ms',
          value: style.v4DurationMs
              .clamp(CoverMotionV4Tuning.minDurationMs,
                  CoverMotionV4Tuning.maxDurationMs)
              .toDouble(),
          min: CoverMotionV4Tuning.minDurationMs.toDouble(),
          max: CoverMotionV4Tuning.maxDurationMs.toDouble(),
          divisions: (CoverMotionV4Tuning.maxDurationMs -
                  CoverMotionV4Tuning.minDurationMs) ~/
              CoverMotionV4Tuning.durationStepMs,
          enabled: enabled,
          // 与「入场动效」正交：只有选中 V4 才生效，先调好再切 V4 也算数。
          hint: style.entrance == CoverMotionEntranceChoice.v4
              ? null
              : '仅入场=V4 生效',
          onChanged: (double value) => _updateStyle(
            style.copyWith(v4DurationMs: value.round()),
            waterfall: waterfall,
          ),
        ),
        _SliderRow(
          label: 'V4 步长',
          valueText: '${style.v4StaggerStepMs}ms',
          value: style.v4StaggerStepMs
              .clamp(CoverMotionV4Tuning.minStaggerStepMs,
                  CoverMotionV4Tuning.maxStaggerStepMs)
              .toDouble(),
          min: CoverMotionV4Tuning.minStaggerStepMs.toDouble(),
          max: CoverMotionV4Tuning.maxStaggerStepMs.toDouble(),
          divisions: (CoverMotionV4Tuning.maxStaggerStepMs -
                  CoverMotionV4Tuning.minStaggerStepMs) ~/
              CoverMotionV4Tuning.staggerStepMsStep,
          enabled: enabled,
          hint: style.entrance == CoverMotionEntranceChoice.v4
              ? null
              : '仅入场=V4 生效',
          onChanged: (double value) => _updateStyle(
            style.copyWith(v4StaggerStepMs: value.round()),
            waterfall: waterfall,
          ),
        ),
        _SliderRow(
          label: 'V4 位移',
          valueText: '${style.v4RiseDp.toStringAsFixed(0)}dp',
          value: style.v4RiseDp.clamp(
              CoverMotionV4Tuning.minRiseDp, CoverMotionV4Tuning.maxRiseDp),
          min: CoverMotionV4Tuning.minRiseDp,
          max: CoverMotionV4Tuning.maxRiseDp,
          divisions: (CoverMotionV4Tuning.maxRiseDp -
                  CoverMotionV4Tuning.minRiseDp)
              .round(),
          enabled: enabled,
          hint: style.entrance == CoverMotionEntranceChoice.v4
              ? null
              : '仅入场=V4 生效',
          onChanged: (double value) => _updateStyle(
            style.copyWith(v4RiseDp: value.roundToDouble()),
            waterfall: waterfall,
          ),
        ),
        if (waterfall)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              '瀑布流默认待定，可独立配置（当前与列表同款）',
              style: theme.textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontSize: 10,
              ),
              maxLines: 2,
            ),
          ),
      ],
    );
  }

  // ── 预览分组 ──────────────────────────────────────────────────────────────

  Widget _buildPreviewSection(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final bool enabled = _s.enabled;
    final String listEntranceLabel = _s.list.entrance.label;
    final String waterfallEntranceLabel = _s.waterfall.entrance.label;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const _SectionHeader(
          title: '预览',
          subtitle: '两张真实卡片实时响应上面的设置',
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
          child: Row(
            children: <Widget>[
              Icon(
                enabled ? Icons.play_circle_outline : Icons.pause_circle_outline,
                size: 16,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  enabled
                      ? '列表 $listEntranceLabel + 瀑布流 $waterfallEntranceLabel'
                      : '已关闭：两张卡直接显示终态',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontSize: 10,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton.icon(
                onPressed: _replayPreview,
                icon: const Icon(Icons.replay, size: 16),
                label: const Text('重播'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
        ),
        // 两张预览卡：列表（详细档）+ 瀑布流。
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Text(
            '列表卡片（详细档）',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 10,
            ),
          ),
        ),
        SizedBox(
          height: _kListPreviewHeight,
          child: _buildListPreviewCard(context),
        ),
        const SizedBox(height: 10),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Text(
            '瀑布流卡片',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 10,
            ),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.only(left: 16),
            child: SizedBox(
              width: _kWaterfallPreviewWidth,
              child: _buildWaterfallPreviewCard(context),
            ),
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _buildListPreviewCard(BuildContext context) {
    final CoverMotionStyleSettings style = _s.list;
    final ListCardFixture fixture = listCardFixtures.first;
    final bool enabled = _s.enabled;
    final CoverMotionVariant variant =
        style.entrance.variant ?? CoverMotionVariant.v1FadeOnly;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: CoverMotionEntrance(
        // key 含设置指纹 + 重播令牌：任一变化都重建，从首帧重新走一遍动效。
        key: ValueKey<String>(
          'settings-list-${style.entrance.name}-${style.ready.name}'
          '-${style.durationMs}-${style.scaleFrom}-$enabled-$_previewToken'
          '-${style.v4Tuning}',
        ),
        variant: variant,
        flavor: CoverMotionFlavor.listDetailed,
        itemId: 'settings-preview-list',
        playedIds: _previewPlayedIds,
        playOnce: false,
        entranceEnabled: enabled && style.entranceEnabled,
        readyEnabled: enabled,
        readyVariant: style.ready,
        readyTuning: style.tuning,
        readyCoverMode: ReadyCoverMode.detailed,
        imageProvider: CoverFixtures.instance.coverAt(fixture.coverIndex),
        // 预览固定给一点慢加载，保证「占位 → 真图」这一段的过渡看得见。
        slowLoadDelay: const Duration(milliseconds: 260),
        v4Tuning: style.v4Tuning,
        builder: (BuildContext context, CoverMotionSlot slot) {
          return ComicSelectionFrame(
            selected: false,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(kComicSelectionFrameRadius),
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  DownloadedComicTile(
                    name: fixture.name,
                    author: fixture.author,
                    imagePath: File(''),
                    imageProvider: slot.imageProvider,
                    onCoverReady: (ImageProvider<Object> _) =>
                        slot.onCoverReady(),
                    type: fixture.type,
                    tag: fixture.tags,
                    size: fixture.size,
                    optimizeCoverDecode: true,
                    maxTagRows: 2,
                    isFavoriteOverride: false,
                    readingHistoryOverride: null,
                    onTap: () {},
                    onLongTap: () {},
                    onSecondaryTap: (TapDownDetails _) {},
                  ),
                  if (slot.overlayBuilder != null)
                    LayoutBuilder(builder: slot.overlayBuilder!),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildWaterfallPreviewCard(BuildContext context) {
    final CoverMotionStyleSettings style = _s.waterfall;
    final IllustLibraryEntry entry = illustFixtureEntries.first;
    final bool enabled = _s.enabled;
    final CoverMotionVariant variant =
        style.entrance.variant ?? CoverMotionVariant.v1FadeOnly;
    final ImageProvider<Object> provider =
        CoverFixtures.instance.coverAt(0);

    return CoverMotionEntrance(
      key: ValueKey<String>(
        'settings-waterfall-${style.entrance.name}-${style.ready.name}'
        '-${style.durationMs}-${style.scaleFrom}-$enabled-$_previewToken'
        '-${style.v4Tuning}',
      ),
      variant: variant,
      flavor: CoverMotionFlavor.waterfall,
      itemId: 'settings-preview-waterfall',
      playedIds: _previewPlayedIds,
      playOnce: false,
      entranceEnabled: enabled && style.entranceEnabled,
      readyEnabled: enabled,
      readyVariant: style.ready,
      readyTuning: style.tuning,
      imageProvider: provider,
      slowLoadDelay: const Duration(milliseconds: 260),
      v4Tuning: style.v4Tuning,
      // 瀑布流没有「只淡入图片层」的钩子，用「不透明占位底 + 同图动效层」覆盖。
      // 这里与场景 B 同一个语义：**入场不等图**（可见即播，占位一起动），
      // 只有封面过渡等图。单卡预览没有场景的波协调器 → 卡片自己起播；
      // 透明度恒为 1（`_waitsForImageMotionOnly`），只做位移/缩放，避免
      // 「卡片先消失一帧再淡入」；真实瀑布流的同步由场景协调器负责。
      entranceMotionOnly: true,
      veilBuilder: (BuildContext context, double imageOpacity, double imageScale,
          double imageTranslateY, BoxConstraints constraints,
          ImageProvider<Object> imageProvider, VoidCallback onImageFrame) {
        // 与 `IllustCard` 内部**值相等**的 CoverDecodeTarget（同几何、同 fit）
        // → 同一 ImageCache 条目，撤层瞬间同一帧位图。
        ImageProvider<Object> shared = imageProvider;
        const double g = illustCardGap;
        final double w = constraints.maxWidth - g * 2;
        if (w > 0) {
          final double h = w / entry.aspectRatio;
          final ({int width, int height}) target = coverFramePhysicalTarget(
            Size(w, h),
            MediaQuery.devicePixelRatioOf(context),
          );
          shared = CoverDecodeTarget(
            shared,
            frameWidth: target.width,
            frameHeight: target.height,
            fit: BoxFit.contain,
          );
        }
        return _WaterfallPreviewVeil(
          imageOpacity: imageOpacity,
          imageScale: imageScale,
          imageTranslateY: imageTranslateY,
          constraints: constraints,
          aspectRatio: entry.aspectRatio,
          overlayProvider: shared,
          onImageFrame: onImageFrame,
        );
      },
      builder: (BuildContext context, CoverMotionSlot slot) {
        return IllustCard(
          entry: entry,
          imageProvider: slot.imageProvider,
          onTap: () {},
          onLongPress: () {},
          tagConfig: const WaterfallTagDisplayConfig(
            showTags: true,
            tagRows: 1,
          ),
        );
      },
    );
  }

  // ── 分段控件手感（界面动效，与封面动效无关）──────────────────────────────

  /// 「切换手感」分组：一条 0–100 的滑条 + 一条当场可点的演示。
  ///
  /// 为什么单独一组而不是塞进「列表卡片 / 瀑布流卡片」：它影响的是**所有**
  /// 多档切换条（模式条、入场版本条、本页两组），与封面动效完全无关；
  /// 混进去会让人以为它是某个卡片形态的参数。
  Widget _buildSegmentedFeelSection(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final SegmentedSpringFeel feel = widget.springFeel;
    final ValueChanged<SegmentedSpringFeel>? onChange =
        widget.onSpringFeelChanged;
    final String flavor = feel.value < 25
        ? '很弹（明显回弹）'
        : feel.value < 55
            ? '轻微 Q 弹'
            : feel.value < 80
                ? '偏干脆'
                : '几乎不弹';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const _SectionHeader(
          title: '界面动效 · 分段控件',
          subtitle: '只影响多档切换条的指示器弹簧，不影响封面动效',
        ),
        _SliderRow(
          label: '切换手感',
          valueText: '${feel.value.toStringAsFixed(0)} / 100 · $flavor',
          value: feel.value,
          min: SegmentedSpringFeel.min,
          max: SegmentedSpringFeel.max,
          divisions: 20,
          enabled: onChange != null,
          hint: 'k≈${feel.stiffness.toStringAsFixed(0)}、'
              'c≈${feel.damping.toStringAsFixed(0)}、'
              '收敛≈${feel.settleUpperBound.inMilliseconds}ms'
              '（默认 ${SegmentedSpringFeel.defaults.value.toStringAsFixed(0)}，'
              '越右越紧越脆）',
          onChanged: (double value) => onChange?.call(
            feel.copyWith(value: value),
          ),
        ),
        // 当场可点的演示：改完滑条可以直接在这里试手感。
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
          child: AnimatedSegmentedControl<int>(
            segments: const <AnimatedSegment<int>>[
              AnimatedSegment<int>(value: 0, label: '一档'),
              AnimatedSegment<int>(value: 1, label: '二档'),
              AnimatedSegment<int>(value: 2, label: '三档'),
              AnimatedSegment<int>(value: 3, label: '四档'),
            ],
            selected: _feelDemoIndex,
            onChanged: (int value) => setState(() => _feelDemoIndex = value),
            fontSize: 11,
            height: 32,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            '弹簧：mass 1 · k ${feel.stiffness.toStringAsFixed(0)} · '
            'c ${feel.damping.toStringAsFixed(1)} · '
            'ζ ${feel.dampingRatio.toStringAsFixed(2)}（点上面的条子试）',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 10,
            ),
            maxLines: 2,
          ),
        ),
      ],
    );
  }

  // ── 恢复默认 ───────────────────────────────────────────────────────────────

  Widget _buildRestoreDefaults(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('恢复默认', style: theme.textTheme.bodyMedium),
                Text(
                  '列表 V3 + R5 + 880ms + 幅度 0.80',
                  style: theme.textTheme.labelSmall?.copyWith(fontSize: 10),
                ),
              ],
            ),
          ),
          OutlinedButton.icon(
            onPressed: () => _update(_s.restored()),
            icon: const Icon(Icons.restore, size: 16),
            label: const Text('恢复'),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
    );
  }

  // ── 底部说明 ──────────────────────────────────────────────────────────────

  Widget _buildFooterNotes(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    const List<String> notes = <String>[
      '影响范围：已下载 / 搜索等列表卡片与插画瀑布流卡片的「封面出现」动效。',
      '系统「减少动态效果」开启时自动跳过全部动效，直接显示终态。',
      '落地时新增设置项需追加到 settings 尾部（按位置寻址），不要插到中间。',
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (final String note in notes)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Padding(
                    padding: EdgeInsets.only(top: 4, right: 6),
                    child: Icon(Icons.circle, size: 4),
                  ),
                  Expanded(
                    child: Text(
                      note,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontSize: 10,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 6),
          Text(
            // 预览专有的说明：真实落地时这张预览卡可以由设置页直接复用它。
            '本页是落地用的预览：设置只存在内存里，退出预览不会保存。',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.primary,
              fontSize: 10,
            ),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────────── 共用小组件 ─────────────────────────────

/// 分组标题（项目设置页风格）。
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            title,
            style: theme.textTheme.labelLarge?.copyWith(
              color: colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
          Text(
            subtitle,
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 10,
            ),
            maxLines: 2,
          ),
        ],
      ),
    );
  }
}

/// 「一行标签 + 一句说明」（分组控件上方的说明行）。
///
/// 换成圆角方形分段控件后，控件要占满整行宽度，所以说明文字单独成行、
/// 控件放到下一行 —— 这也是设置页「标签在左、控件在下」常见排版。
class _ControlRow extends StatelessWidget {
  const _ControlRow({required this.label, required this.hint});

  final String label;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          Text(label, style: theme.textTheme.bodyMedium),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              hint,
              style: theme.textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontSize: 10,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }
}

/// 「标签 + 当前值 + 滑条」一行（滑条独占一行，390 宽下才够拖）。
class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.label,
    required this.valueText,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.enabled,
    required this.onChanged,
    this.hint,
  });

  final String label;
  final String valueText;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final bool enabled;
  final ValueChanged<double> onChanged;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
          child: Row(
            children: <Widget>[
              Text(
                label,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: enabled
                      ? colorScheme.onSurface
                      : colorScheme.onSurface.withValues(alpha: 0.5),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  hint ?? '',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontSize: 10,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                valueText,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: enabled ? colorScheme.primary : colorScheme.outline,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 2,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          ),
          child: Slider(
            value: value,
            min: min,
            max: max,
            divisions: divisions,
            onChanged: enabled ? onChanged : null,
          ),
        ),
      ],
    );
  }
}

/// 瀑布流预览卡的「图片区覆盖层」：**不透明占位底 + 真图动效层**。
///
/// 与 `waterfall_scene.dart` 的 `_CoverReadyVeil` 同一个设计（设置页预览卡要
/// 和场景页看到完全一样的交接效果，否则设置页这边的预览又会「闪一下」）：
/// - 占位底复刻 `IllustCard` 的破图占位（`secondaryContainer` +
///   `Icons.image_not_supported_outlined` size 22 + 圆角 4），且不参与缩放；
/// - 真图层按 R 版不透明度/缩放/位移绘制，并在「本帧有可画帧」时回调
///   [onImageFrame]（= 卡片图已上屏，可以撤层）。
class _WaterfallPreviewVeil extends StatelessWidget {
  const _WaterfallPreviewVeil({
    required this.imageOpacity,
    required this.imageScale,
    required this.imageTranslateY,
    required this.constraints,
    required this.aspectRatio,
    required this.overlayProvider,
    required this.onImageFrame,
  });

  /// 当前真图的不透明度（R 版曲线算出的值；关过渡/硬切时为 1）。
  final double imageOpacity;

  /// 当前真图的缩放（R3/R5；其它情况为 1）。
  final double imageScale;

  /// 当前真图的位移（R5；其它情况为 0）。
  final double imageTranslateY;

  final BoxConstraints constraints;
  final double aspectRatio;

  /// 与底层 `IllustCard` **同一个** provider（ImageCache 命中同一帧）。
  final ImageProvider<Object> overlayProvider;

  /// 真图层「本帧有可画帧」时回调（= 卡片图已上屏的信号）。
  final VoidCallback onImageFrame;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    const double gap = illustCardGap;
    final double width = constraints.maxWidth - gap * 2;
    if (width <= 0) return const SizedBox.shrink();
    final double height = width / aspectRatio;
    final BorderRadius radius =
        BorderRadius.circular(illustCardImageRadius);

    final Widget placeholder = ClipRRect(
      borderRadius: radius,
      child: ColoredBox(
        color: colorScheme.secondaryContainer,
        child: Center(
          child: Icon(
            Icons.image_not_supported_outlined,
            size: 22,
            color: colorScheme.onSecondaryContainer,
          ),
        ),
      ),
    );

    Widget imageLayer = ClipRRect(
      borderRadius: radius,
      child: Image(
        image: overlayProvider,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        frameBuilder: (BuildContext context, Widget child, int? frame,
            bool synchronous) {
          if (frame != null || synchronous) onImageFrame();
          return child;
        },
      ),
    );
    if (imageTranslateY != 0) {
      imageLayer = Transform.translate(
        offset: Offset(0, imageTranslateY),
        child: imageLayer,
      );
    }
    if (imageScale != 1) {
      imageLayer = Transform.scale(scale: imageScale, child: imageLayer);
    }

    return Align(
      alignment: Alignment.topLeft,
      child: Padding(
        padding: const EdgeInsets.only(left: gap, top: gap),
        child: SizedBox(
          width: width,
          height: height,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              placeholder,
              Opacity(
                opacity: imageOpacity.clamp(0.0, 1.0),
                child: imageLayer,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

