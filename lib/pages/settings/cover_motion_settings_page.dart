part of 'settings_page.dart';

/// 封面动效设置页。
///
/// 设置页直接复用生产侧的 [CoverMotionEntrance] 与
/// [CoverMotionReadyOverlay] 做小型预览，因此预览和未来卡片接入共享同一组
/// 参数模型与终态判定。预览图片使用应用内资源，不依赖网络或用户库。
class CoverMotionSettingsPage extends StatefulWidget {
  const CoverMotionSettingsPage({super.key});

  @override
  State<CoverMotionSettingsPage> createState() =>
      _CoverMotionSettingsPageState();
}

class _CoverMotionSettingsPageState extends State<CoverMotionSettingsPage> {
  static const ImageProvider<Object> _previewImage =
      AssetImage('assets/app_icon.png');

  late CoverMotionSettings _settings;
  late SegmentedSpringFeel _springFeel;
  final Set<String> _previewPlayedIds = <String>{};
  Timer? _slowLoadTimer;
  bool _previewImageReady = true;
  bool _slowLoad = false;
  bool _reduceMotion = false;
  bool _saving = false;
  int _previewToken = 0;
  int _springFeelDemoIndex = 0;

  @override
  void initState() {
    super.initState();
    _settings = readCoverMotionSettings();
    _springFeel = readSegmentedSpringFeel();
  }

  @override
  void dispose() {
    _slowLoadTimer?.cancel();
    super.dispose();
  }

  Future<void> _saveCoverMotion(CoverMotionSettings next) async {
    if (_saving) return;
    final previous = _settings;
    final updated = next.sanitized();
    setState(() {
      _saving = true;
      _settings = updated;
    });
    try {
      await saveCoverMotionSettings(updated);
      if (!mounted) return;
      setState(() => _saving = false);
      App.updater?.call();
      _replayPreview();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _settings = previous;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('动效设置保存失败，请重试')),
      );
    }
  }

  Future<void> _saveSpringFeel(SegmentedSpringFeel next) async {
    if (_saving) return;
    // 拖动时预览已经更新，保存失败后应恢复上次提交的值。
    final previous = readSegmentedSpringFeel();
    final updated = next.sanitized();
    setState(() {
      _saving = true;
      _springFeel = updated;
    });
    try {
      await saveSegmentedSpringFeel(updated);
      if (!mounted) return;
      setState(() => _saving = false);
      App.updater?.call();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _springFeel = previous;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('切换手感保存失败，请重试')),
      );
    }
  }

  Future<void> _restoreDefaults() async {
    if (_saving) return;
    final previousSettings = _settings;
    final previousSpringFeel = _springFeel;
    setState(() => _saving = true);
    try {
      await restoreDefaultCoverMotionPreferences();
      if (!mounted) return;
      setState(() {
        _settings = CoverMotionSettings.defaults;
        _springFeel = SegmentedSpringFeel.defaults;
        _saving = false;
      });
      App.updater?.call();
      _replayPreview();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _settings = previousSettings;
        _springFeel = previousSpringFeel;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('恢复默认失败，请重试')),
      );
    }
  }

  void _replayPreview() {
    _slowLoadTimer?.cancel();
    _previewPlayedIds.clear();
    setState(() {
      _previewToken++;
      _previewImageReady = !_slowLoad;
    });
    if (_slowLoad) {
      _slowLoadTimer = Timer(const Duration(milliseconds: 700), () {
        if (mounted) setState(() => _previewImageReady = true);
      });
    }
  }

  void _setSlowLoad(bool value) {
    setState(() => _slowLoad = value);
    _replayPreview();
  }

  @override
  Widget build(BuildContext context) {
    return PopUpWidgetScaffold(
      title: '动效设置',
      child: SegmentedSpringScope(
        feel: _springFeel,
        child: MediaQuery(
          data:
              MediaQuery.of(context).copyWith(disableAnimations: _reduceMotion),
          child: ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              const SettingsTitle('封面显示动效'),
              SwitchListTile.adaptive(
                title: const Text('启用封面显示动效'),
                subtitle: Text(
                  _settings.enabled ? '卡片出现时播放入场与加载过渡' : '关闭后直接显示终态',
                ),
                value: _settings.enabled,
                onChanged: _saving
                    ? null
                    : (value) => _saveCoverMotion(
                          _settings.copyWith(enabled: value),
                        ),
              ),
              const SettingsTitle('列表卡片'),
              _buildStyleSection(
                context,
                style: _settings.list,
                waterfall: false,
                subtitle: '已下载、搜索等列表里的大卡片',
              ),
              const SettingsTitle('瀑布流卡片'),
              _buildStyleSection(
                context,
                style: _settings.waterfall,
                waterfall: true,
                subtitle: '插画瀑布流里的卡片；默认 V4 + R1',
              ),
              const SettingsTitle('预览 / 调试'),
              _buildDebugSection(context),
              _buildPreviewSection(context),
              const SettingsTitle('界面动效'),
              _buildSpringFeelSection(context),
              const SettingsTitle('恢复默认'),
              ListTile(
                title: const Text('恢复定稿默认值'),
                subtitle: const Text(
                  '列表 V3 + R5；瀑布流 V4 + R1；过渡 880ms；幅度 0.80；手感 25',
                ),
                trailing: _saving
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.restore),
                onTap: _saving ? null : _restoreDefaults,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStyleSection(
    BuildContext context, {
    required CoverMotionStyleSettings style,
    required bool waterfall,
    required String subtitle,
  }) {
    final enabled = _settings.enabled && !_saving;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          dense: true,
          title: Text(subtitle),
          subtitle: Text(waterfall ? 'V4 参数可单独调整，入场只做位移' : 'V3 默认缩放、上浮并淡入'),
        ),
        _buildChoiceRow<CoverMotionEntranceChoice>(
          title: '入场动效',
          value: style.entrance,
          values: CoverMotionEntranceChoice.values,
          label: (item) => item.label,
          enabled: enabled,
          onChanged: (value) => _updateStyle(
            style.copyWith(entrance: value),
            waterfall: waterfall,
          ),
        ),
        _buildChoiceRow<LoadTransitionVariant>(
          title: '加载过渡',
          value: style.ready,
          values: LoadTransitionVariant.values,
          label: (item) => item.label.split(' ').first,
          enabled: enabled,
          onChanged: (value) => _updateStyle(
            style.copyWith(ready: value),
            waterfall: waterfall,
          ),
        ),
        _buildSliderRow(
          title: '过渡时长',
          value: style.durationMs.toDouble(),
          min: CoverMotionStyleSettings.minTransitionMs.toDouble(),
          max: CoverMotionStyleSettings.maxTransitionMs.toDouble(),
          divisions: (CoverMotionStyleSettings.maxTransitionMs -
                  CoverMotionStyleSettings.minTransitionMs) ~/
              20,
          valueText: style.ready == LoadTransitionVariant.r4HardCut
              ? '${style.durationMs}ms（R4 硬切不使用）'
              : '${style.durationMs}ms',
          enabled: enabled,
          onChanged: (value) => _updateStyle(
            style.copyWith(durationMs: value.round()),
            waterfall: waterfall,
          ),
        ),
        _buildSliderRow(
          title: '浮现幅度',
          value: style.scaleFrom,
          min: CoverMotionStyleSettings.minScaleFrom,
          max: CoverMotionStyleSettings.maxScaleFrom,
          divisions: 25,
          valueText: style.scaleFrom.toStringAsFixed(2),
          enabled: enabled,
          onChanged: (value) => _updateStyle(
            style.copyWith(scaleFrom: (value * 100).roundToDouble() / 100),
            waterfall: waterfall,
          ),
        ),
        _buildSliderRow(
          title: 'V4 单项时长',
          value: style.v4DurationMs.toDouble(),
          min: CoverMotionStyleSettings.minV4DurationMs.toDouble(),
          max: CoverMotionStyleSettings.maxV4DurationMs.toDouble(),
          divisions: 50,
          valueText: '${style.v4DurationMs}ms',
          enabled: enabled,
          onChanged: (value) => _updateStyle(
            style.copyWith(v4DurationMs: value.round()),
            waterfall: waterfall,
          ),
        ),
        _buildSliderRow(
          title: 'V4 错峰步长',
          value: style.v4StaggerStepMs.toDouble(),
          min: CoverMotionStyleSettings.minV4StaggerStepMs.toDouble(),
          max: CoverMotionStyleSettings.maxV4StaggerStepMs.toDouble(),
          divisions: 11,
          valueText: '${style.v4StaggerStepMs}ms',
          enabled: enabled,
          onChanged: (value) => _updateStyle(
            style.copyWith(v4StaggerStepMs: value.round()),
            waterfall: waterfall,
          ),
        ),
        _buildSliderRow(
          title: 'V4 上浮位移',
          value: style.v4RiseDp,
          min: CoverMotionStyleSettings.minV4RiseDp,
          max: CoverMotionStyleSettings.maxV4RiseDp,
          divisions: 16,
          valueText: '${style.v4RiseDp.toStringAsFixed(0)}dp',
          enabled: enabled,
          onChanged: (value) => _updateStyle(
            style.copyWith(v4RiseDp: value.roundToDouble()),
            waterfall: waterfall,
          ),
        ),
      ],
    );
  }

  Widget _buildChoiceRow<T>({
    required String title,
    required T value,
    required List<T> values,
    required String Function(T value) label,
    required bool enabled,
    required ValueChanged<T> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          AnimatedSegmentedControl<T>(
            segments: [
              for (final item in values)
                AnimatedSegment<T>(value: item, label: label(item)),
            ],
            selected: value,
            onChanged: enabled ? onChanged : null,
            fontSize: values.length > 5 ? 11 : 12,
          ),
        ],
      ),
    );
  }

  Widget _buildSliderRow({
    required String title,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String valueText,
    required bool enabled,
    required ValueChanged<double> onChanged,
  }) {
    return ListTile(
      title: Text(title),
      subtitle: Slider(
        value: value.clamp(min, max),
        min: min,
        max: max,
        divisions: divisions,
        onChanged: enabled ? onChanged : null,
      ),
      trailing: Text(valueText),
    );
  }

  void _updateStyle(
    CoverMotionStyleSettings next, {
    required bool waterfall,
  }) {
    final updated = waterfall
        ? _settings.copyWith(waterfall: next)
        : _settings.copyWith(list: next);
    _saveCoverMotion(updated);
  }

  Widget _buildDebugSection(BuildContext context) {
    return Column(
      children: [
        SwitchListTile.adaptive(
          title: const Text('慢加载模拟'),
          subtitle: const Text('让预览图延迟约 700ms 出现，观察占位到真图的交接'),
          value: _slowLoad,
          onChanged: _saving ? null : _setSlowLoad,
        ),
        SwitchListTile.adaptive(
          title: const Text('减弱动画模拟'),
          subtitle: const Text('模拟系统“减少动态效果”，预览直接进入终态'),
          value: _reduceMotion,
          onChanged:
              _saving ? null : (value) => setState(() => _reduceMotion = value),
        ),
        ListTile(
          title: const Text('重播预览'),
          subtitle: const Text('清空预览已播状态并从头播放'),
          trailing: const Icon(Icons.replay),
          onTap: _saving ? null : _replayPreview,
        ),
      ],
    );
  }

  Widget _buildPreviewSection(BuildContext context) {
    return CoverMotionScope(
      key: ValueKey<int>(_previewToken),
      enabled: _settings.enabled,
      initialFrame: false,
      playedIds: _previewPlayedIds,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _buildPreviewCard(
                title: '列表卡片',
                style: _settings.list,
                itemId: 'settings-preview-list-$_previewToken',
                isList: true,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _buildPreviewCard(
                title: '瀑布流卡片',
                style: _settings.waterfall,
                itemId: 'settings-preview-waterfall-$_previewToken',
                isList: false,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPreviewCard({
    required String title,
    required CoverMotionStyleSettings style,
    required String itemId,
    required bool isList,
  }) {
    final variant = style.entrance.variant ?? CoverMotionVariant.v1FadeOnly;
    final placeholder = Container(
      height: 132,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Center(
        child: Icon(
          Icons.image_not_supported_outlined,
          color: Theme.of(context).colorScheme.onSecondaryContainer,
        ),
      ),
    );
    final card = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 6),
        SizedBox(
          height: 132,
          child: _previewImageReady
              ? CoverMotionReadyOverlay(
                  key: ValueKey<String>('ready-$itemId-${style.ready.name}'),
                  placeholder: placeholder,
                  imageProvider: _previewImage,
                  variant: style.ready,
                  tuning: style.readyTuning,
                  fit: BoxFit.cover,
                )
              : placeholder,
        ),
        const SizedBox(height: 4),
        Text(
          '${style.entrance.label} · ${style.ready.label.split(' ').first}',
          style: Theme.of(context).textTheme.labelSmall,
          textAlign: TextAlign.center,
        ),
      ],
    );
    return CoverMotionEntrance(
      key: ValueKey<String>('entrance-$itemId-${style.entrance.name}'),
      itemId: itemId,
      variant: variant,
      isList: isList,
      v4Tuning: style.v4Tuning,
      entranceEnabled: _settings.enabled && style.entranceEnabled,
      playOnce: false,
      child: card,
    );
  }

  Widget _buildSpringFeelSection(BuildContext context) {
    final feel = _springFeel;
    final description = feel.value < 25
        ? '明显回弹'
        : feel.value < 55
            ? '轻微 Q 弹'
            : feel.value < 80
                ? '偏干脆'
                : '几乎不弹';
    return Column(
      children: [
        ListTile(
          title: const Text('分段控件切换手感'),
          subtitle: Text(
            '${feel.value.toStringAsFixed(0)} / 100 · $description · '
            'k=${feel.stiffness.toStringAsFixed(0)}，c=${feel.damping.toStringAsFixed(1)}',
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Slider(
            value: feel.value,
            min: SegmentedSpringFeel.min,
            max: SegmentedSpringFeel.max,
            divisions: 20,
            onChanged: _saving
                ? null
                : (value) => setState(() {
                      _springFeel = feel.copyWith(value: value);
                    }),
            onChangeEnd: _saving
                ? null
                : (value) => _saveSpringFeel(feel.copyWith(value: value)),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
          child: AnimatedSegmentedControl<int>(
            segments: const [
              AnimatedSegment<int>(value: 0, label: '一档'),
              AnimatedSegment<int>(value: 1, label: '二档'),
              AnimatedSegment<int>(value: 2, label: '三档'),
              AnimatedSegment<int>(value: 3, label: '四档'),
            ],
            selected: _springFeelDemoIndex,
            onChanged: _saving
                ? null
                : (value) => setState(() => _springFeelDemoIndex = value),
          ),
        ),
      ],
    );
  }
}
