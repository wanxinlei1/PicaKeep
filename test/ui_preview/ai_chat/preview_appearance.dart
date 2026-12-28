import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path/path.dart' as path;

/// 只读正式版冻结前缀里的外观槽位，不启动主应用或触发设置迁移。
class PreviewAppearance {
  const PreviewAppearance({
    this.mode = ThemeMode.system,
    this.seed = Colors.blue,
    this.pureBlack = false,
  });

  factory PreviewAppearance.fromSettings(Object? settings) {
    String? slot(int index) => settings is List && settings.length > index
        ? settings[index]?.toString()
        : null;

    // 与 lib/main.dart 的桌面主题色表一致；这些槽位不参与设置布局重排。
    const seeds = [
      Colors.blue,
      Colors.red,
      Colors.pink,
      Colors.purple,
      Colors.indigo,
      Colors.blue,
      Colors.cyan,
      Colors.teal,
      Colors.green,
      Colors.lime,
      Colors.yellow,
      Colors.amber,
      Colors.orange,
    ];
    final index = int.tryParse(slot(27) ?? '') ?? 0;
    return PreviewAppearance(
      mode: switch (slot(32)) {
        '1' => ThemeMode.light,
        '2' => ThemeMode.dark,
        _ => ThemeMode.system,
      },
      seed: index >= 0 && index < seeds.length ? seeds[index] : Colors.blue,
      pureBlack: slot(84) == '1',
    );
  }

  final ThemeMode mode;
  final Color seed;
  final bool pureBlack;

  static Future<PreviewAppearance> read({Directory? settingsDirectory}) async {
    final roaming = Platform.isWindows ? Platform.environment['APPDATA'] : null;
    // Runner.rc 的 CompanyName / ProductName。直接定位，不创建用户目录。
    final directory = settingsDirectory?.path ??
        (roaming == null
            ? null
            : path.join(roaming, 'cliallo-shiki', 'Pica Keep'));
    if (directory == null) return const PreviewAppearance();

    try {
      final file = File(path.join(directory, 'settings'));
      if (await file.exists()) {
        return PreviewAppearance.fromSettings(
            jsonDecode(await file.readAsString()));
      }
      final legacy = File(path.join(directory, 'shared_preferences.json'));
      if (await legacy.exists()) {
        final data = jsonDecode(await legacy.readAsString());
        return PreviewAppearance.fromSettings(
            data is Map ? data['flutter.settings'] : null);
      }
    } on FileSystemException {
      // 可能正被正式应用替换；回到预览窗口时再读。
    } on FormatException {
      // 不修复或写回用户文件。
    }
    return const PreviewAppearance();
  }

  ThemeData theme(Brightness brightness, ThemeMode effectiveMode) {
    final black = pureBlack &&
        effectiveMode == ThemeMode.dark &&
        brightness == Brightness.dark;
    final scheme =
        ColorScheme.fromSeed(seedColor: seed, brightness: brightness);
    return ThemeData(
      colorScheme: black
          ? scheme.copyWith(
              surface: Colors.black,
              surfaceContainerHighest: const Color(0xFF121212),
            )
          : scheme,
      scaffoldBackgroundColor: black ? Colors.black : null,
      useMaterial3: true,
    );
  }
}

enum _AppearanceChoice {
  app(null, '跟随 PicaKeep 设置', Icons.settings_outlined),
  light(ThemeMode.light, '浅色', Icons.light_mode_outlined),
  dark(ThemeMode.dark, '深色', Icons.dark_mode_outlined),
  system(ThemeMode.system, '跟随系统', Icons.desktop_windows_outlined);

  const _AppearanceChoice(this.mode, this.label, this.icon);

  final ThemeMode? mode;
  final String label;
  final IconData icon;
}

/// 将正式主题与试看的临时覆盖分离；临时选项不会持久化。
class AiChatPreviewShell extends StatefulWidget {
  const AiChatPreviewShell(
      {super.key,
      required this.appearance,
      required this.pageBuilder,
      this.readAppearance});

  final PreviewAppearance appearance;
  final Widget Function(VoidCallback onAppearance) pageBuilder;
  final Future<PreviewAppearance> Function()? readAppearance;

  @override
  State<AiChatPreviewShell> createState() => _AiChatPreviewShellState();
}

class _AiChatPreviewShellState extends State<AiChatPreviewShell>
    with WidgetsBindingObserver {
  final _navigatorKey = GlobalKey<NavigatorState>();
  late PreviewAppearance _appearance = widget.appearance;
  var _choice = _AppearanceChoice.app;
  var _loadRevision = 0;
  var _dialogOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refreshAppearance());
  }

  Future<void> _refreshAppearance() async {
    final read = widget.readAppearance;
    if (read == null) return;
    final revision = ++_loadRevision;
    final appearance = await read();
    if (!mounted || revision != _loadRevision) return;
    setState(() => _appearance = appearance);
  }

  Future<void> _showAppearance() async {
    if (_dialogOpen) return;
    _dialogOpen = true;
    try {
      await _refreshAppearance();
      final context = _navigatorKey.currentContext;
      if (!mounted || context == null) return;
      final choice = await showDialog<_AppearanceChoice>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('预览外观'),
          children: [
            for (final option in _AppearanceChoice.values)
              ListTile(
                leading: Icon(option.icon),
                title: Text(option.label),
                selected: option == _choice,
                trailing: option == _choice ? const Icon(Icons.check) : null,
                onTap: () => Navigator.pop(context, option),
              ),
          ],
        ),
      );
      if (mounted && choice != null) setState(() => _choice = choice);
    } finally {
      _dialogOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final mode = _choice.mode ?? _appearance.mode;
    return MaterialApp(
      navigatorKey: _navigatorKey,
      debugShowCheckedModeBanner: false,
      title: 'PicaKeep · AI 界面预览',
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: _appearance.theme(Brightness.light, mode),
      darkTheme: _appearance.theme(Brightness.dark, mode),
      themeMode: mode,
      home: widget.pageBuilder(_showAppearance),
    );
  }
}
