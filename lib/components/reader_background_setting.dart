/// 059 · 阅读器背景色设置项（全局五档 / 阅读器面板三档，同一个 `settings[81]`）。
///
/// 两处入口共用本文件的解析/编码/持久化，禁止各写一套：
/// * 全局「设置 → 阅读设置」：[ReaderBackgroundSettingTile] 默认五档；
/// * 阅读器内面板：`readerPanel: true`，只列跟随深色/黑/白三档，
///   当前是主题色/自定义时提示去全局设置修改（不偷偷改写 81）。
///
/// `'0:#AABBCC'` 这类带颜色后缀的白/黑档，**显示的是解析后的白/黑**，
/// 颜色后缀只是切回自定义时的记忆；只有 `'4:#AABBCC'` 才显示该颜色。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/reader_background.dart';
import 'package:picakeep/pages/settings/settings_common_widgets.dart';
import 'package:picakeep/tools/translations.dart';

const List<ReaderBackgroundMode> _globalModes = <ReaderBackgroundMode>[
  ReaderBackgroundMode.white,
  ReaderBackgroundMode.black,
  ReaderBackgroundMode.followDark,
  ReaderBackgroundMode.theme,
  ReaderBackgroundMode.custom,
];

/// 阅读器面板只放三档（用户裁决）：跟随深色 / 黑 / 白。
const List<ReaderBackgroundMode> _readerPanelModes = <ReaderBackgroundMode>[
  ReaderBackgroundMode.followDark,
  ReaderBackgroundMode.black,
  ReaderBackgroundMode.white,
];

const List<Color> _presetColors = <Color>[
  Color(0xFF202124),
  Color(0xFF2B2B2B),
  Color(0xFF3C3C3C),
  Color(0xFFF5F5F5),
  Color(0xFFF2E8D5),
  Color(0xFF1B2A3A),
  Color(0xFF2E1F27),
  Color(0xFF0F3D2E),
  Color(0xFF112233),
];

String _modeLabel(ReaderBackgroundMode mode) => switch (mode) {
      ReaderBackgroundMode.white => '白色'.tl,
      ReaderBackgroundMode.black => '黑色'.tl,
      ReaderBackgroundMode.followDark => '跟随深色'.tl,
      ReaderBackgroundMode.theme => '主题色'.tl,
      ReaderBackgroundMode.custom => '自定义…'.tl,
    };

String _hex(Color color) =>
    (color.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase();

/// 全局五档 / 阅读器三档背景设置行。
class ReaderBackgroundSettingTile extends StatefulWidget {
  const ReaderBackgroundSettingTile({
    super.key,
    this.readerPanel = false,
    this.onChanged,
  });

  /// `true` = 阅读器内面板（只三档）；`false` = 全局设置页（五档）。
  final bool readerPanel;

  /// 阅读器面板传 `logic.update`；全局页不需要。
  final VoidCallback? onChanged;

  @override
  State<ReaderBackgroundSettingTile> createState() =>
      _ReaderBackgroundSettingTileState();
}

class _ReaderBackgroundSettingTileState
    extends State<ReaderBackgroundSettingTile> {
  final GlobalKey<PopupMenuButtonState<ReaderBackgroundMode>> _menuKey =
      GlobalKey<PopupMenuButtonState<ReaderBackgroundMode>>();

  ReaderBackgroundSetting get _setting => ReaderBackgroundSetting.parse(
      appdata.settings[readerBackgroundSettingIndex]);

  /// 防止旧写入的失败回滚覆盖更新的一次选择。
  int _persistGeneration = 0;

  /// 两处入口唯一写入点：保持 `:#RRGGBB` 后缀、立即落盘并广播。
  void _persist(ReaderBackgroundSetting value) {
    final previous = normalizeReaderBackgroundSetting(
        appdata.settings[readerBackgroundSettingIndex]);
    final generation = ++_persistGeneration;
    appdata.settings[readerBackgroundSettingIndex] = value.encode();
    notifyReaderBackgroundChanged();
    setState(() {});
    widget.onChanged?.call();
    unawaited(appdata.updateSettings().catchError((Object error,
        StackTrace stackTrace) {
      // 落盘失败时回滚内存并广播，避免 UI 显示的值与盘上值长期分叉；
      // 若期间又有新的选择，则由更新的写入负责最终状态。
      if (generation != _persistGeneration) return;
      appdata.settings[readerBackgroundSettingIndex] = previous;
      notifyReaderBackgroundChanged();
      if (mounted) setState(() {});
      widget.onChanged?.call();
      LogManager.addLog(LogLevel.warning, 'ReaderBackground',
          '保存阅读器背景失败，已回滚: $error\n$stackTrace');
    }));
  }

  Future<void> _selectMode(
      ReaderBackgroundMode mode, ReaderBackgroundSetting setting) async {
    if (mode != ReaderBackgroundMode.custom) {
      _persist(setting.withMode(mode));
      return;
    }
    final color = await showReaderBackgroundColorPicker(
      context,
      setting.customColor ?? kDefaultCustomReaderBackground,
    );
    if (color == null || !mounted) return;
    _persist(ReaderBackgroundSetting(
      mode: ReaderBackgroundMode.custom,
      customColor: color,
    ));
  }

  String _subtitle(
      ReaderBackgroundSetting setting, ReaderBackgroundTheme background) {
    if (widget.readerPanel &&
        (setting.mode == ReaderBackgroundMode.theme ||
            setting.mode == ReaderBackgroundMode.custom)) {
      return setting.mode == ReaderBackgroundMode.theme
          ? '当前：主题色（在全局设置中修改）'.tl
          : '当前：自定义（在全局设置中修改）'.tl;
    }
    final label = _modeLabel(setting.mode);
    if (setting.mode == ReaderBackgroundMode.custom) {
      return '${'自定义'.tl}（#${_hex(background.background)}）';
    }
    return label;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // 桌面端阅读器与设置页可能同时挂载：必须监听广播，否则一处改 81，
    // 另一处的副标题/色块会停留在旧值（P0 双入口同步验收）。
    return ValueListenableBuilder<int>(
      valueListenable: readerBackgroundVersion,
      builder: (context, _, __) {
        final setting = _setting;
        // 色块/副标题显示**解析后的实际背景**，不是原始 token：
        // '0:#AABBCC' 是白档、深色主题下 '3' 是黑。
        final background = resolveReaderBackgroundTheme(
          setting: setting,
          colorScheme: colorScheme,
        );
        final modes = widget.readerPanel ? _readerPanelModes : _globalModes;
        return buildResponsiveSettingTile(
          leading: const Icon(Icons.format_color_fill),
          title: Text('阅读器背景色'.tl),
          subtitle: Text(_subtitle(setting, background)),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                key: const ValueKey('reader-background-swatch'),
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: background.background,
                  shape: BoxShape.circle,
                  border: Border.all(color: colorScheme.outlineVariant),
                ),
              ),
              PopupMenuButton<ReaderBackgroundMode>(
                key: _menuKey,
                tooltip: '',
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.arrow_drop_down),
                onSelected: (mode) => _selectMode(mode, setting),
                itemBuilder: (_) => [
                  for (final mode in modes)
                    PopupMenuItem<ReaderBackgroundMode>(
                      key: ValueKey(
                          'reader-background-option-${ReaderBackgroundSetting(mode: mode).encode()}'),
                      value: mode,
                      child: Row(
                        children: [
                          Expanded(child: Text(_modeLabel(mode))),
                          if (mode == setting.mode)
                            const Icon(Icons.check, size: 18),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ),
          onTap: () {
            // 已选中自定义时点整行 = 重新打开选色器（计划要求）；阅读器面板
            // 不提供自定义入口，仍只开三档菜单。
            if (!widget.readerPanel &&
                _setting.mode == ReaderBackgroundMode.custom) {
              unawaited(
                  _selectMode(ReaderBackgroundMode.custom, _setting));
              return;
            }
            _menuKey.currentState?.showButtonMenu();
          },
        );
      },
    );
  }
}

/// HSV 纯色选择器；返回不透明纯色，取消返回 null。
Future<Color?> showReaderBackgroundColorPicker(
    BuildContext context, Color initial) {
  return showDialog<Color>(
    context: context,
    builder: (_) => _ReaderBackgroundColorPicker(initial: initial),
  );
}

class _ReaderBackgroundColorPicker extends StatefulWidget {
  const _ReaderBackgroundColorPicker({required this.initial});
  final Color initial;

  @override
  State<_ReaderBackgroundColorPicker> createState() =>
      _ReaderBackgroundColorPickerState();
}

class _ReaderBackgroundColorPickerState
    extends State<_ReaderBackgroundColorPicker> {
  late HSVColor _hsv = HSVColor.fromColor(widget.initial);

  void _update({double? hue, double? saturation, double? value}) {
    setState(() {
      _hsv = HSVColor.fromAHSV(
        1,
        (hue ?? _hsv.hue).clamp(0, 360),
        (saturation ?? _hsv.saturation).clamp(0, 1),
        (value ?? _hsv.value).clamp(0, 1),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final preview = _hsv.toColor().withValues(alpha: 1);
    return AlertDialog(
      title: Text('自定义阅读器背景色'.tl),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              key: const ValueKey('reader-background-preview'),
              height: 56,
              decoration: BoxDecoration(
                color: preview,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant),
              ),
              alignment: Alignment.center,
              child: Text(
                '#${_hex(preview)}',
                style: TextStyle(
                  color: ThemeData.estimateBrightnessForColor(preview) ==
                          Brightness.dark
                      ? Colors.white
                      : Colors.black,
                ),
              ),
            ),
            const SizedBox(height: 12),
            _buildSlider('色相'.tl, _hsv.hue, 360,
                (v) => _update(hue: v)),
            _buildSlider('饱和度'.tl, _hsv.saturation, 1,
                (v) => _update(saturation: v)),
            _buildSlider('明度'.tl, _hsv.value, 1, (v) => _update(value: v)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final color in _presetColors)
                  InkWell(
                    key: ValueKey(
                        'reader-background-preset-${_hex(color).toLowerCase()}'),
                    onTap: () =>
                        setState(() => _hsv = HSVColor.fromColor(color)),
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                        border: Border.all(
                            color: Theme.of(context).colorScheme.outlineVariant),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('reader-background-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消'.tl),
        ),
        FilledButton(
          key: const ValueKey('reader-background-confirm'),
          onPressed: () => Navigator.of(context)
              .pop(_hsv.toColor().withValues(alpha: 1)),
          child: Text('确定'.tl),
        ),
      ],
    );
  }

  Widget _buildSlider(
      String label, double value, double max, ValueChanged<double> onChanged) {
    return Row(
      children: [
        SizedBox(width: 48, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(0, max).toDouble(),
            max: max,
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }
}
