// PicaKeep「封面显示动效」交互预览入口（dart_live 用 target 打开）。
//
// **零侵入**：只在 `test/preview/_cover_motion/` 下新增文件，不改 lib/、
// 不改 pubspec、不改任何已有 test；正式构建（lib/main.dart）不会引用它。
//
// 设计台 / dart_live 打开方式：
//   projectDir = <项目根>
//   mode       = interactive
//   target     = test/preview/_cover_motion/preview.dart
//   kind/size  = app / 390x844（默认）
//
// ## 零初始化（调研 03b §2.1 的 A 档）
//
// 本入口**只**做三件事：`ensureInitialized` → 抬 ImageCache → `runApp`。
//
// 明确**不做**（每一条都有理由，别「顺手补上」）：
// - 应用级初始化（`app` 模块那个 init）：不传 override 会指向真实用户数据目录
//   （`app.dart:137-159`），预览没有写盘的必要，也没有权限假设；A 档下应用根
//   暴露的数据目录是 `late final`，只要不读它就不会炸（本入口与两个场景都不读）。
// - 读用户真实设置：不用。`appdata` 全局单例在 import 时就构造好了
//   （`base.dart:997`），内置默认值足以让卡片正常渲染。
// - 加载翻译表：`.tl` 在 `settings[50]` 为空时直接返回原文
//   （`tools/translations.dart:41`），卡片里也不含 `.tl`。
// - 归档注册 / 日志服务 / 漫画源装配 / 封面生命周期 / AI 与在线下载队列：
//   纯卡片展示不读这些。
// - 桌面窗口管理器初始化：会设最小窗口 500×600 + 托盘接管控件关窗
//   （`components/window_frame.dart:637-655`），顶住设计台 390×844 画幅。
// - **不引入测试框架依赖**：那是 `dev_dependencies`，会把测试绑定带进
//   `runApp` 入口（`test/preview/_single/preview.dart:38` 是历史遗留，不学）。
//
// ## 预览里有什么
//
// - 四个模式：「列表卡片」（场景 A，真实可滚动列表）/「瀑布流卡片」（场景 B）
//   /「加载过渡」（5 版并排 + 两条滑条，专看「占位 → 真图」）/「设置页」
//   （落地用的设置子页：总开关 + 列表/瀑布流两组配置 + 两张真实预览卡）；
// - 五版入场候选：V1 微光 / V2 浮起 / V3 浮现 / V4 交错 / V6 波浪；
// - 五版加载过渡候选：R1 微光 / R2 占位保持 / R3 轻缩放 / R4 硬切 / R5 浮现；
// - 两个场景页各自带「本页设置」面板（默认收起，展开后是完整控件；收起时
//   标题行显示当前参数摘要）。面板里的控件读写**当前卡片形态那组**设置：
//   入场版本 / 加载过渡版本 / 过渡时长 / 幅度 / 入场开关 / 加载完成开关 /
//   「一次只播一次」/「慢加载 0/300/800ms」/「模拟减弱动画」，列表页另有简略档。
//   两组共享同一个 `CoverMotionSettings`，所以与「设置页」模式**双向同步**，
//   但列表改的参数不会覆盖瀑布流（反之亦然）；
// - 触发顺序（**两场景一致**，面板内也有说明）：卡片一进入视口就播整卡入场
//   （占位也一起动，**不等图**）；图就绪后再播封面加载过渡（只动封面层）。
//   瀑布流额外有「波」：第一张新卡登记时波立即起播，同波内按进入顺序错开步长
//   （V4 默认 120ms、其余 40ms，封顶 3–4 档）；
//   **已播过入场的卡保持静止**（场景级已播集合，滚动来回不重播）；
// - 深浅色切换（M3 `ColorScheme.fromSeed`，与项目同源种子）；
// - 重播（换 `ValueKey` 整批重建，清空已播集合）。
//
// ## 已知近似（不是最终落地精度，验收时别当结论）
//
// 1. **「滚动进入视口」是真实几何判定，但预构建窗口被改成 0**：真页 A 是
//    一屏高、B 是 250px（`download_page.dart:784-787`、
//    `local_library_page.dart:3268-3269`）。预览把 cacheExtent 设 0 让
//    「建卡 ≈ 可见」，所以**看不到**真页里「提前一屏就已建好」的那部分差异。
// 2. **加载过渡只在封面图区域**（已按真实几何对齐焦点）：详细档覆盖层用
//    `(left 16, top 8, (h-16)×0.68 × h-16)`，与 `comic_tile.dart:684-710`
//    一致；简略档整卡即封面，覆盖层会短暂盖住叠在封面上的文字（不缩放）。
// 3. **场景 B 用图片区覆盖层承载同一张真图**：`IllustCard` 没有出帧回调，
//    预览用「延迟给 provider + 同图覆盖层」近似；落地应给那个 `Image` 加
//    `frameBuilder`。
// 4. **慢加载是人为延迟**：真实链路里 provider 到货由封面生命周期决定，
//    预览用 300/800ms 定时器模拟，不能当作真实解码耗时。
// 5. **桌面 vs 真机**：Windows 桌面预览的帧率不代表低端 Android；
//    V2/V6 的「一屏多张同时上浮」在真机上要另测。
// 6. **设置页只在内存里**：设置值不落盘；落地时新增设置项需追加到
//    `appdata.settings` 尾部（位置寻址）。
library;


import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'package:picakeep/base.dart' show appdata;

import 'animated_segmented_control.dart';
import 'cover_motion.dart';
import 'cover_motion_settings.dart';
import 'fixtures.dart';
import 'list_scene.dart';
import 'load_transition.dart';
import 'settings_page.dart';
import 'waterfall_scene.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  _configureGlobalImageCache();
  // 夹具图在 runApp 前构好：瀑布流首屏就要同时解码 6-8 张，
  // 把 PNG 编码留在首帧里会顶掉第一帧预算。
  CoverFixtures.instance.warmUp();
  runApp(const CoverMotionPreviewApp());
}

/// 与 `lib/main.dart:267-275` 的 `_configureGlobalImageCache` 同口径。
///
/// 一屏 6-12 张封面反复解码、闪烁是老问题（`docs/架构/covers.md:72` 明确
/// 「不增加全应用图片内存上限」——抬到 192MB/180 张是既有的全局口径，
/// 不是为预览额外放宽）。
void _configureGlobalImageCache() {
  final ImageCache imageCache = PaintingBinding.instance.imageCache;
  if (imageCache.maximumSizeBytes < 192 * 1024 * 1024) {
    imageCache.maximumSizeBytes = 192 * 1024 * 1024;
  }
  if (imageCache.maximumSize < 180) {
    imageCache.maximumSize = 180;
  }
}

// ───────────────────────────── 主题 ─────────────────────────────

/// 与 `lib/main.dart:301-315` 同源的种子色（`settings[27]` 默认 `0` → 蓝）。
const Color _seedColor = Colors.blue;

ThemeData _buildPreviewTheme(Brightness brightness) {
  return ThemeData(
    colorScheme: ColorScheme.fromSeed(
      seedColor: _seedColor,
      brightness: brightness,
    ),
    useMaterial3: true,
  );
}

// ───────────────────────────── App ─────────────────────────────

/// 预览应用根：只负责主题模式与 `MaterialApp` 装配。
class CoverMotionPreviewApp extends StatefulWidget {
  const CoverMotionPreviewApp({super.key});

  @override
  State<CoverMotionPreviewApp> createState() => _CoverMotionPreviewAppState();
}

class _CoverMotionPreviewAppState extends State<CoverMotionPreviewApp> {
  ThemeMode _themeMode = ThemeMode.system;

  void _toggleThemeMode() {
    setState(() {
      // 预览要现场比深浅色：三态按 system → light → dark 循环。
      _themeMode = switch (_themeMode) {
        ThemeMode.system => ThemeMode.light,
        ThemeMode.light => ThemeMode.dark,
        ThemeMode.dark => ThemeMode.system,
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '封面出现动效预览',
      debugShowCheckedModeBanner: false,
      // 只保留最基本的本地化：没有页面依赖 `.tl` / App 的导航键，
      // 但 Material 组件的默认文案（日期、tooltip）需要 delegates 才是中文。
      supportedLocales: const <Locale>[
        Locale('zh', 'CN'),
        Locale('zh', 'TW'),
        Locale('en', 'US'),
      ],
      localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: _buildPreviewTheme(Brightness.light),
      darkTheme: _buildPreviewTheme(Brightness.dark),
      themeMode: _themeMode,
      home: CoverMotionShell(
        themeMode: _themeMode,
        onToggleThemeMode: _toggleThemeMode,
      ),
    );
  }
}

// ───────────────────────────── 预览模式 ─────────────────────────────

/// 预览的四种内容。
///
/// [loadTransition] 是**只看「占位 → 真图」过渡**的专档：它不播入场动效，
/// 页内自带「加载延迟 / 过渡时长 / 自动循环 / 重播」控件（见 `load_transition.dart`）。
enum PreviewMode {
  list('列表卡片'),
  waterfall('瀑布流卡片'),
  loadTransition('加载过渡'),
  settings('设置页');

  const PreviewMode(this.label);

  final String label;
}

/// 「慢加载」下拉的档位（模拟 provider 到货延迟）。
enum SlowLoadOption {
  none(0, '不模拟'),
  fast(300, '300ms'),
  slow(800, '800ms');

  const SlowLoadOption(this.milliseconds, this.label);

  final int milliseconds;
  final String label;

  Duration get delay => Duration(milliseconds: milliseconds);
}

// ───────────────────────────── 壳 ─────────────────────────────

/// 预览外壳：AppBar + 模式段 + 场景页「本页设置」面板 + 内容区。
class CoverMotionShell extends StatefulWidget {
  const CoverMotionShell({
    super.key,
    required this.themeMode,
    required this.onToggleThemeMode,
  });

  final ThemeMode themeMode;
  final VoidCallback onToggleThemeMode;

  @override
  State<CoverMotionShell> createState() => _CoverMotionShellState();
}

class _CoverMotionShellState extends State<CoverMotionShell> {
  PreviewMode _mode = PreviewMode.list;
  /// 当前模式对应的「卡片形态」配置组。
  ///
  /// 列表页读写 `_coverSettings.list`，瀑布流页读写 `._waterfall`，两者互不
  /// 覆盖；「设置页」模式同时改这两组。场景页的控件都通过这个 getter 取当前组，
  /// 所以**与设置页天然双向同步**（同一个 `_coverSettings`）。
  CoverMotionStyleSettings get _style => _mode == PreviewMode.waterfall
      ? _coverSettings.waterfall
      : _coverSettings.list;

  /// 最近一次「入场」选择。开关从关到开时用它恢复，避免只记住 UI 的回落值。
  ///
  /// 只在场景页这两个入口里维护：用户选版本 / 关掉入场。设置页直接改模型，
  /// 关掉时场景页的段控件会回落到这里记的上一档（显示用，不参与播放）。
  CoverMotionEntranceChoice _lastEntranceChoice = CoverMotionEntranceChoice.v3;

  /// 当前场景的入场版本（`entrance` 档里带「关闭」这一档）。
  ///
  /// 关闭入场时返回上一次选过的版本：段控件仍有「选中项」，而实际是否播由
  /// [_entranceEnabled] 决定 —— 两者分开，避免段控件出现「空选中」。
  CoverMotionVariant get _variant =>
      _style.entrance.variant ??
      _lastEntranceChoice.variant ??
      CoverMotionVariant.v1FadeOnly;

  /// 选入场版本 = 打开入场（并把该档写回当前卡片形态的分组）。
  set _variant(CoverMotionVariant variant) {
    final CoverMotionEntranceChoice choice =
        CoverMotionEntranceChoice.fromVariant(variant);
    _lastEntranceChoice = choice;
    _writeStyle(_style.copyWith(entrance: choice));
  }

  /// 当前场景的加载过渡版本。
  LoadTransitionVariant get _readyVariant => _style.ready;

  set _readyVariant(LoadTransitionVariant variant) {
    _writeStyle(_style.copyWith(ready: variant));
  }

  /// 当前场景的过渡时长 / 浮现幅度。
  LoadTransitionTuning get _tuning => _style.tuning;

  set _tuning(LoadTransitionTuning tuning) {
    _writeStyle(_style.copyWith(
      durationMs: tuning.durationMs,
      scaleFrom: tuning.riseScaleFrom,
    ));
  }

  /// 入场是否开启（组内「关闭」档 或 总开关关闭 → false）。
  bool get _entranceEnabled => _coverSettings.enabled && _style.entranceEnabled;

  /// 打开时恢复上一档并顺带打开总开关：总开关关闭时两个动效都该是关的，
  /// 若只把组内档位打开，开关会因为 getter 仍为 false 而「弹回去」。
  set _entranceEnabled(bool value) {
    final CoverMotionStyleSettings style = _style;
    if (value) {
      _writeStyle(
        style.copyWith(
          entrance: _lastEntranceChoice.isEnabled
              ? _lastEntranceChoice
              : CoverMotionEntranceChoice.v3,
        ),
        enableMaster: true,
      );
      return;
    }
    if (style.entrance.isEnabled) _lastEntranceChoice = style.entrance;
    _writeStyle(style.copyWith(entrance: CoverMotionEntranceChoice.off));
  }

  /// 加载过渡是否开启（总开关关闭 → false）。
  bool get _readyEnabled => _coverSettings.enabled;

  set _readyEnabled(bool value) {
    _coverSettings = _coverSettings.copyWith(enabled: value);
  }

  /// 把当前卡片形态的配置组写回共享设置。
  ///
  /// [enableMaster] 为 true 时顺带打开总开关（见 [_entranceEnabled] 的 setter）。
  /// 参数合法化统一走 [CoverMotionStyleSettings.sanitized]，滑条/外部输入越界
  /// 不会把非法值写进模型。
  void _writeStyle(
    CoverMotionStyleSettings next, {
    bool enableMaster = false,
  }) {
    final CoverMotionSettings updated = _mode == PreviewMode.waterfall
        ? _coverSettings.copyWith(waterfall: next.sanitized())
        : _coverSettings.copyWith(list: next.sanitized());
    _coverSettings = enableMaster ? updated.copyWith(enabled: true) : updated;
  }

  bool _playOnce = true;
  bool _briefMode = false;
  bool _simulateReduceMotion = false;
  SlowLoadOption _slowLoad = SlowLoadOption.fast;

  /// 场景页「本页设置」面板是否展开。
  ///
  /// 默认收起（需求：「默认收起或紧凑」）：预览页的主角是卡片本身，390 宽下
  /// 展开后的控件行约 250 高，在 375×667 会把内容区压到不足一屏卡片。收起时
  /// 标题行仍显示当前参数摘要，参数并非「藏起来看不见」。
  bool _scenePanelExpanded = false;

  /// 重播/切版本计数器：换 key 让整批卡片重建，从而重走「首帧 → 判定 → 播」。
  int _playToken = 0;

  /// 进入预览前 `settings[44]` 的原值；退出时还原（预览只改内存）。
  String? _previousLayoutSetting;

  // ── 共享设置模型（可直接落地）─────────────────────────────────────────────
  /// 「封面显示动效」设置：**唯一**的设置来源。
  ///
  /// 第 5 个模式「设置页」直接读写它；列表 / 瀑布流场景页的控件也不另存状态，
  /// 而是通过 [_style] 读写「当前卡片形态那组」—— 所以「改场景页控件 → 设置页
  /// 立刻反映」和反过来天然成立，不存在两份状态互相覆盖。
  ///
  /// 独立值对象：便于以后直接搬进 `lib/pages/settings/`。
  CoverMotionSettings _coverSettings = CoverMotionSettings.defaults;

  /// 分段控件的切换手感（0–100，见 [SegmentedSpringFeel]）。
  ///
  /// 与封面动效设置**完全无关**：它只影响「多档切换条」的指示器弹簧，
  /// 所以不塞进 `CoverMotionSettings`（那个模型将来要落地到封面设置里）。
  SegmentedSpringFeel _springFeel = SegmentedSpringFeel.defaults;

  @override
  void dispose() {
    // 还原进入预览前的档位：预览只改内存，不该把 `settings[44]` 留在我们
    // 顺手设的档位上（同一进程里可能还有别的入口复用这个单例）。
    final String? previous = _previousLayoutSetting;
    if (previous != null) {
      appdata.settings[44] = previous;
    }
    super.dispose();
  }

  /// 全屏场景的「重播」：换 key 整批重建 + 清空滚动位置以外的一切。
  void _replayScenes() {
    setState(() => _playToken++);
  }

  void _selectMode(PreviewMode mode) {
    setState(() => _mode = mode);
  }

  void _selectVariant(CoverMotionVariant variant) {
    setState(() {
      _variant = variant;
      _playToken++;
    });
  }

  String get _themeModeLabel => switch (widget.themeMode) {
        ThemeMode.system => '跟随系统',
        ThemeMode.light => '浅色',
        ThemeMode.dark => '深色',
      };

  IconData get _themeModeIcon => switch (widget.themeMode) {
        ThemeMode.system => Icons.brightness_auto_outlined,
        ThemeMode.light => Icons.light_mode_outlined,
        ThemeMode.dark => Icons.dark_mode_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // 分段控件手感（全局）：所有 `AnimatedSegmentedControl` 都从 scope 取，
    // 设置页滑条改这里 → 模式条 / 版本条 / 设置页两组同时生效。
    return SegmentedSpringScope(
      feel: _springFeel,
      child: Scaffold(
      appBar: AppBar(
        title: const Text('封面出现动效预览'),
        actions: <Widget>[
          IconButton(
            tooltip: '主题：$_themeModeLabel（点按切换）',
            onPressed: widget.onToggleThemeMode,
            icon: Icon(_themeModeIcon),
          ),
          IconButton(
            tooltip: '重播',
            onPressed: () {
              if (_mode == PreviewMode.loadTransition) {
                // 加载过渡页有自己的循环状态：换 key 整页重建 = 从头循环。
                setState(() => _playToken++);
              } else if (_mode == PreviewMode.settings) {
                // 设置页的预览卡由页内「重播」按钮驱动；这里换 key 让整页
                // 重建，同样是「从首帧重新走一遍」（顺带清掉页内已播记录）。
                setState(() => _playToken++);
              } else {
                _replayScenes();
              }
            },
            icon: const Icon(Icons.replay),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          _buildModeBar(theme),
          if (_mode == PreviewMode.list || _mode == PreviewMode.waterfall)
            _buildScenePanel(theme),
          // 加载过渡页与设置页的控件都在页内（各自有自己的滑条/分组），
          // 外壳不再叠一层版本/开关行 —— 避免语义打架。
          const Divider(height: 1),
          Expanded(child: _buildContent()),
        ],
      ),
      ),
    );
  }

  Widget _buildModeBar(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      child: AnimatedSegmentedControl<PreviewMode>(
        // 4 档均分整行宽度：390/375 宽都不溢出（文字 12px、单行省略）。
        segments: <AnimatedSegment<PreviewMode>>[
          for (final PreviewMode mode in PreviewMode.values)
            AnimatedSegment<PreviewMode>(value: mode, label: mode.label),
        ],
        selected: _mode,
        onChanged: _selectMode,
        fontSize: 12,
        height: 34,
      ),
    );
  }

  // ── 场景页的「本页设置」面板 ────────────────────────────────────────────────

  /// 场景页自带的设置面板（列表页 / 瀑布流页各一份，整合原来的场景控件）。
  ///
  /// 「各自」体现在数据上：面板里的控件只读写 [_style]（当前卡片形态那组），
  /// 所以列表页改的参数不会覆盖瀑布流页，反之亦然；两组又共享同一个
  /// [CoverMotionSettings]，与「设置页」模式**双向同步**。
  ///
  /// 默认收起（见 [_scenePanelExpanded]）：390 宽下展开后控件行约 250 高，
  /// 375×667 会把卡片预览区压到不足一屏；收起时标题行仍显示参数摘要。
  Widget _buildScenePanel(ThemeData theme) {
    final ColorScheme colorScheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Material(
            color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              // 整行 44 高可点：点标题 / 摘要 / 箭头任意位置都能展开收起。
              onTap: () => setState(
                () => _scenePanelExpanded = !_scenePanelExpanded,
              ),
              child: SizedBox(
                height: 44,
                child: Row(
                  children: <Widget>[
                    const SizedBox(width: 10),
                    Icon(Icons.tune, size: 18, color: colorScheme.primary),
                    const SizedBox(width: 6),
                    Text(
                      '本页设置',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _scenePanelSummary(),
                        textAlign: TextAlign.right,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                          fontSize: 10,
                        ),
                      ),
                    ),
                    Icon(
                      _scenePanelExpanded
                          ? Icons.expand_less
                          : Icons.expand_more,
                      size: 20,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                  ],
                ),
              ),
            ),
          ),
          // 展开/收起做 180ms 高度过渡，避免内容瞬间跳出来。
          AnimatedSize(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: !_scenePanelExpanded
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: _buildSceneControls(theme),
                  ),
          ),
        ],
      ),
    );
  }

  /// 收起时的单行参数摘要（当前卡片形态那组）。
  ///
  /// 只放影响观感的几个值：入场版本 / R 版 / 时长 / 幅度 / 慢加载 / 简略档。
  /// 375 宽下 10px 字号单行省略，关键值排前面，收起也不至于「参数看不见」。
  String _scenePanelSummary() {
    final String entrance =
        _entranceEnabled ? _variant.label.split(' ').first : '关闭';
    final String brief =
        _mode == PreviewMode.list && _briefMode ? ' · 简略档' : '';
    return '入场 $entrance · ${_readyVariant.label.split(' ').first}'
        ' · ${_tuning.durationMs}ms · ${_tuning.riseScaleFrom.toStringAsFixed(2)}'
        ' · 慢加载 ${_slowLoad.label}$brief';
  }

  // ── 场景模式的控件 ────────────────────────────────────────────────────────

  Widget _buildSceneControls(ThemeData theme) {
    final ColorScheme colorScheme = theme.colorScheme;
    return Padding(
      // 外层（面板）已给 8 的左右留白，这里只补 2，控件行的可用宽度最大化。
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(
            width: double.infinity,
            child: AnimatedSegmentedControl<CoverMotionVariant>(
              segments: <AnimatedSegment<CoverMotionVariant>>[
                for (final CoverMotionVariant variant
                    in CoverMotionVariant.values)
                  AnimatedSegment<CoverMotionVariant>(
                    value: variant,
                    label: variant.label.split(' ').first,
                  ),
              ],
              selected: _variant,
              onChanged: _selectVariant,
              fontSize: 12,
              height: 34,
            ),
          ),
          const SizedBox(height: 4),
          // V4 的参数是用户给的参考值（600ms / 24dp / 120ms 步长），单独写出来，
          // 否则「V4 交错」这个名字看不出它和 V6 波浪差在哪。
          if (_variant == CoverMotionVariant.v4Stagger)
            Text(
              'V4 参数：600ms · 上浮 24dp · 相邻错开 120ms（最多 4 档 = 480ms）'
              '${_mode == PreviewMode.waterfall ? ' · 瀑布流只位移不淡入' : ''}',
              style: theme.textTheme.labelSmall?.copyWith(
                color: colorScheme.primary,
                fontSize: 10,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          Text(
            '入场 ${_variant.label.split(' ').first}（整卡）'
            ' + 当前加载过渡：${_readyVariant.label.split(' ').first}'
            '（仅封面图区域）'
            ' · 时长 ${_tuning.durationMs}ms（R4 恒 0）'
            ' · 幅度 ${_tuning.riseScaleFrom.toStringAsFixed(2)}（R3/R5）',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          // 触发顺序：入场只由**可见性**驱动，封面过渡只由**图就绪**驱动。
          // 列表：整卡**进入视口就播**入场 → 图到再播封面过渡。
          // 瀑布流：**只有新显示的卡做波内交错上浮**（第一张新卡登记时波立刻
          // 起播，不等图、不攒批；同一帧登记的卡同起点，晚一两帧的按当前进度
          // 半途接上；波内按进入顺序每张错开步长 → 依次开始、错落结束，整体仍
          // 是一个连贯的波）。**已播过入场的卡不再动**（场景级已播集合，滚动
          // 来回/滚回顶部都不重播），避免「整屏一起动」。
          Text(
            _mode == PreviewMode.waterfall
                ? '顺序：卡片一露出就动（占位也动，不等图）→ 图到后播封面过渡；'
                    '同屏按顺序错开，已显示的卡保持静止。'
                : _briefMode
                    // 简略档局限：整卡即封面，覆盖层（承载同一张真图）会短暂盖住
                    // 叠在封面上的标题/标签；但**不缩放不位移**，所以文字不会跟着抖。
                    ? '顺序：卡片一露出就播整卡入场（不等图）→ 图就绪后封面过渡；'
                        '简略档整卡即封面，过渡只淡入、文字不动。'
                    : '顺序：卡片一露出就播整卡入场（不等图）→ 图就绪后封面过渡；'
                        '过渡只作用于封面图区域（标题/作者/标签不动）。',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 10,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          // V4 三条可调滑条（用户原话「你干脆放条子让我自己来拉吧」）。
          //
          // **始终显示**而不是「仅选中 V4 才出现」：面板高度稳定、切档时不跳；
          // 也让用户可以先拉好参数再切到 V4 对比。未选 V4 时滑条仍可拖（写回
          // 模型），标题行注明「仅入场=V4 生效」避免误解。
          const SizedBox(height: 6),
          Row(
            children: <Widget>[
              Text(
                'V4 参数',
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: _variant == CoverMotionVariant.v4Stagger
                      ? colorScheme.primary
                      : colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  _variant == CoverMotionVariant.v4Stagger
                      ? '时长 / 步长 / 位移（松手重播）'
                      : '仅入场=V4 生效',
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontSize: 9,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          _v4ParamRow(theme, colorScheme),
          const SizedBox(height: 4),
          _switchRow(
            theme,
            children: <Widget>[
              _compactSwitch(
                label: '入场动效',
                value: _entranceEnabled,
                onChanged: (bool value) =>
                    setState(() => _entranceEnabled = value),
              ),
              _compactSwitch(
                label: '加载完成',
                value: _readyEnabled,
                onChanged: (bool value) =>
                    setState(() => _readyEnabled = value),
              ),
              _compactSwitch(
                label: '一次只播一次',
                value: _playOnce,
                onChanged: (bool value) => setState(() => _playOnce = value),
              ),
              _compactSwitch(
                label: '减弱动画',
                value: _simulateReduceMotion,
                onChanged: (bool value) =>
                    setState(() => _simulateReduceMotion = value),
              ),
            ],
          ),
          // 模型里只有一个总开关（`CoverMotionSettings.enabled`），场景页的
          // 「加载完成」开关就是它：关掉等于「两段动效都跳过」。要点明，
          // 否则用户会以为只是关掉 R 版过渡。
          Text(
            '「加载完成」开关 = 设置页总开关（关闭即两段动效都跳过）',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 9,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          Row(
            children: <Widget>[
              Text(
                '慢加载',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 6),
              DropdownButton<SlowLoadOption>(
                value: _slowLoad,
                isDense: true,
                underline: const SizedBox.shrink(),
                style: theme.textTheme.labelSmall,
                items: <DropdownMenuItem<SlowLoadOption>>[
                  for (final SlowLoadOption option in SlowLoadOption.values)
                    DropdownMenuItem<SlowLoadOption>(
                      value: option,
                      child: Text(option.label),
                    ),
                ],
                onChanged: (SlowLoadOption? value) {
                  if (value == null) return;
                  setState(() {
                    _slowLoad = value;
                    _playToken++;
                  });
                },
              ),
              const Spacer(),
              if (_mode == PreviewMode.list)
                _compactSwitch(
                  label: '简略档',
                  value: _briefMode,
                  onChanged: (bool value) => setState(() {
                    _briefMode = value;
                    _playToken++;
                  }),
                ),
            ],
          ),
          const SizedBox(height: 2),
          // 「加载过渡」选择器单独一行：它与入场版本正交，是两个独立维度，
          // 挤在同一行会让 390 宽读不下（上一行已有慢加载 + 简略档）。
          Row(
            children: <Widget>[
              Text(
                '加载过渡',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 6),
              DropdownButton<LoadTransitionVariant>(
                value: _readyVariant,
                isDense: true,
                underline: const SizedBox.shrink(),
                style: theme.textTheme.labelSmall,
                items: <DropdownMenuItem<LoadTransitionVariant>>[
                  for (final LoadTransitionVariant variant
                      in LoadTransitionVariant.values)
                    DropdownMenuItem<LoadTransitionVariant>(
                      value: variant,
                      child: Text(variant.label.split(' ').first),
                    ),
                ],
                onChanged: (LoadTransitionVariant? value) {
                  if (value == null || value == _readyVariant) return;
                  // 与入场版本正交：只换 R 版并整批重建重播，不动 V 版。
                  setState(() {
                    _readyVariant = value;
                    _playToken++;
                  });
                },
              ),
              const Spacer(),
              Text(
                _readyEnabled ? '加载完成开启时生效' : '加载完成已关闭',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: _readyEnabled
                      ? colorScheme.onSurfaceVariant
                      : colorScheme.outline,
                  fontSize: 10,
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          // 紧凑控制行：把「加载过渡」页的两条滑条搬到场景页，写入**当前卡片
          // 形态**那组参数（列表 / 瀑布流各自独立，与设置页对应分组同步）。
          //
          // 布局取舍：场景页已有版本段 + 开关行 + 慢加载/简略档，再塞两条标准
          // 滑条（各 ~48 高）在 375×667 会把内容区压到不足一屏卡片。这里用
          // 「一行两条 `Slider` 的紧凑变体」（trackHeight 2 / thumbRadius 6，
          // 整体 ~34 高），高度不够时（≤360）降级为纯数值文本并注明来源。
          LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              if (constraints.maxWidth <= 0) return const SizedBox.shrink();
              return _buildTuningRow(theme);
            },
          ),
        ],
      ),
    );
  }

  /// 场景页的「加载过渡参数」紧凑控制行：时长 + 幅度两条小滑条。
  ///
  /// 写回的是**当前卡片形态那组**的 `durationMs` / `scaleFrom`（列表与瀑布流
  /// 互不覆盖，各自与设置页对应分组同步；列表分组同时就是「加载过渡」页展示
  /// 的那套参数）。松手后 `_playToken++` 整批重播（让新参数在当前滚动位置
  /// 立刻可见）。
  Widget _buildTuningRow(ThemeData theme) {
    final ColorScheme colorScheme = theme.colorScheme;
    final SliderThemeData compactTheme = SliderTheme.of(context).copyWith(
      trackHeight: 2,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '时长 ${_tuning.durationMs}ms',
              style: theme.textTheme.labelSmall?.copyWith(fontSize: 10),
            ),
            Expanded(
              child: SliderTheme(
                data: compactTheme,
                child: Slider(
                  value: _tuning.durationMs
                      .clamp(LoadTransitionSpec.minTransitionMs,
                          LoadTransitionSpec.maxTransitionMs)
                      .toDouble(),
                  min: LoadTransitionSpec.minTransitionMs.toDouble(),
                  max: LoadTransitionSpec.maxTransitionMs.toDouble(),
                  divisions: (LoadTransitionSpec.maxTransitionMs -
                          LoadTransitionSpec.minTransitionMs) ~/
                      LoadTransitionSpec.transitionStepMs,
                  // 拖动中实时写回（场景 key 含参数，会随参数整批重建），
                  // 松手后再整批重播一次。
                  onChanged: (double value) => setState(() {
                    _tuning = _tuning.copyWith(durationMs: value.round());
                  }),
                  onChangeEnd: _commitTuningAndReplay,
                ),
              ),
            ),
            Text(
              '幅度 ${_tuning.riseScaleFrom.toStringAsFixed(2)}',
              style: theme.textTheme.labelSmall?.copyWith(fontSize: 10),
            ),
            Expanded(
              child: SliderTheme(
                data: compactTheme,
                child: Slider(
                  value: _tuning.riseScaleFrom,
                  min: LoadTransitionSpec.r5ScaleMin,
                  max: LoadTransitionSpec.r5ScaleMax,
                  divisions: ((LoadTransitionSpec.r5ScaleMax -
                              LoadTransitionSpec.r5ScaleMin) *
                          100)
                      .round(),
                  onChanged: (double value) => setState(() {
                    _tuning = _tuning.copyWith(
                      riseScaleFrom: (value * 100).roundToDouble() / 100,
                    );
                  }),
                  onChangeEnd: _commitTuningAndReplay,
                ),
              ),
            ),
          ],
        ),
        Text(
          '写入「${_mode == PreviewMode.waterfall ? '瀑布流' : '列表'}卡片」分组'
          '（与设置页同步，列表分组即加载过渡页参数）',
          style: theme.textTheme.labelSmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
            fontSize: 9,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }

  /// 提交共享参数并整批重播。
  void _commitTuningAndReplay(double _) {
    setState(() => _playToken++);
  }

  /// V4 交错档的三条紧凑滑条（时长 / 步长 / 位移）。
  ///
  /// 拖动中实时写回模型（场景 key 含 V4 参数 → 即时生效），松手再整批重播一次，
  /// 让用户看到完整的「从头开始」节奏。
  Widget _v4ParamRow(ThemeData theme, ColorScheme colorScheme) {
    final SliderThemeData compactTheme = SliderTheme.of(context).copyWith(
      trackHeight: 2,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
    );
    final CoverMotionV4Tuning v4 = _style.v4Tuning;
    Widget slider({
      required String label,
      required double value,
      required double min,
      required double max,
      required int divisions,
      required ValueChanged<double> onChanged,
    }) =>
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                label,
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 9,
                  color: colorScheme.onSurfaceVariant,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
              ),
              SizedBox(
                height: 24,
                child: SliderTheme(
                  data: compactTheme,
                  child: Slider(
                    value: value.clamp(min, max),
                    min: min,
                    max: max,
                    divisions: divisions,
                    onChanged: onChanged,
                    onChangeEnd: (_) => _replayScenes(),
                  ),
                ),
              ),
            ],
          ),
        );
    return Row(
      children: <Widget>[
        slider(
          label: '时长 ${v4.durationMs}ms',
          value: v4.durationMs.toDouble(),
          min: CoverMotionV4Tuning.minDurationMs.toDouble(),
          max: CoverMotionV4Tuning.maxDurationMs.toDouble(),
          divisions: (CoverMotionV4Tuning.maxDurationMs -
                  CoverMotionV4Tuning.minDurationMs) ~/
              CoverMotionV4Tuning.durationStepMs,
          onChanged: (double value) => setState(() {
            _writeStyle(
              _style.copyWith(v4DurationMs: value.round()),
            );
          }),
        ),
        slider(
          label: '步长 ${v4.staggerStepMs}ms',
          value: v4.staggerStepMs.toDouble(),
          min: CoverMotionV4Tuning.minStaggerStepMs.toDouble(),
          max: CoverMotionV4Tuning.maxStaggerStepMs.toDouble(),
          divisions: (CoverMotionV4Tuning.maxStaggerStepMs -
                  CoverMotionV4Tuning.minStaggerStepMs) ~/
              CoverMotionV4Tuning.staggerStepMsStep,
          onChanged: (double value) => setState(() {
            _writeStyle(
              _style.copyWith(v4StaggerStepMs: value.round()),
            );
          }),
        ),
        slider(
          label: '位移 ${v4.riseDp.toStringAsFixed(0)}dp',
          value: v4.riseDp,
          min: CoverMotionV4Tuning.minRiseDp,
          max: CoverMotionV4Tuning.maxRiseDp,
          divisions: (CoverMotionV4Tuning.maxRiseDp -
                  CoverMotionV4Tuning.minRiseDp)
              .round(),
          onChanged: (double value) => setState(() {
            _writeStyle(
              _style.copyWith(v4RiseDp: value.roundToDouble()),
            );
          }),
        ),
      ],
    );
  }

  Widget _buildContent() {
    // 列表场景的详细/简略档必须写回全局 `settings[44]`：网格 delegate 用
    // 显式参数（可控），但 `DownloadedComicTile` 的详细/简略判定读的是
    // `appdata.settings[44]`（`comic_tile.dart:596`）——两者不一致会出现
    // 「按简略档的格子高、按详细档画的卡」，390 宽下实测右溢 40px。
    //
    // 放在 Shell 而不是 scene 里：Shell 是 `_briefMode` 的唯一持有者，且它的
    // build 严格早于 scene 树的构建，时序可控。scene 内部再写会与旧 State 的
    // dispose 还原互相覆盖（切档位时 key 变化，新 initState 先于旧 dispose）。
    _syncLayoutSetting();

    final Widget content = switch (_mode) {
      PreviewMode.list => ComicListScene(
          // key 含版本/重播/慢加载/R 版：任一变化都整批重建，让所有卡片重走
          // 「首帧 → 判定可见 → 播」（调研 03 §5.4 的做法）。R 版进 key 是为了
          // 「换加载过渡方式 → 整批重播」，与入场版本正交但同样要重来一遍。
          //
          // **不含 briefMode**：档位切换不需要重建整批卡片（那会把已播记录
          // 清空、滚动位置丢失），仅靠上面的 settings 同步 + delegate 换档
          // 即可让卡片按新档位重画。重播/切版本仍走 `_playToken`。
          key: ValueKey<String>(
            'list-${_variant.name}-${_readyVariant.name}'
            '-${_tuning.durationMs}-${_tuning.riseScaleFrom}-'
            '$_playToken-${_slowLoad.name}-${_style.v4Tuning}',
          ),
          variant: _variant,
          entranceEnabled: _entranceEnabled,
          readyEnabled: _readyEnabled,
          readyVariant: _readyVariant,
          readyTuning: _tuning,
          playOnce: _playOnce,
          slowLoadDelay: _slowLoad.delay,
          briefMode: _briefMode,
          v4Tuning: _style.v4Tuning,
        ),
      PreviewMode.waterfall => IllustWaterfallScene(
          key: ValueKey<String>(
            'waterfall-${_variant.name}-${_readyVariant.name}'
            '-${_tuning.durationMs}-${_tuning.riseScaleFrom}-'
            '$_playToken-${_slowLoad.name}-${_style.v4Tuning}',
          ),
          variant: _variant,
          entranceEnabled: _entranceEnabled,
          readyEnabled: _readyEnabled,
          readyVariant: _readyVariant,
          readyTuning: _tuning,
          playOnce: _playOnce,
          slowLoadDelay: _slowLoad.delay,
          v4Tuning: _style.v4Tuning,
        ),
      // 加载过渡专档：key 带 `_playToken`，AppBar 的重播会让整页重建并从头循环。
      PreviewMode.loadTransition => LoadTransitionScene(
          key: ValueKey<String>('load-transition-$_playToken'),
          tuning: _tuning,
          // 页内滑条松手 → 更新 Shell 共享状态 → 场景页（若已建）随之改用新值；
          // 切回本页时用 `_tuning` 重新初始化，所以两边数值一致。
          onTuningChanged: (LoadTransitionTuning next) {
            if (next == _tuning) return;
            setState(() => _tuning = next);
          },
        ),
      // 设置页（落地用）：受控组件，只读写 `_coverSettings`；改任一设置立即
      // 作用到页内两张真实预览卡（它们各自用 CoverMotionEntrance）。
      PreviewMode.settings => CoverMotionSettingsPage(
          // key 带 `_playToken`：AppBar 重播会让整页重建，预览卡从首帧重播。
          key: ValueKey<String>('settings-page-$_playToken'),
          settings: _coverSettings,
          springFeel: _springFeel,
          onSpringFeelChanged: (SegmentedSpringFeel next) {
            if (next == _springFeel) return;
            setState(() => _springFeel = next);
          },
          onChanged: (CoverMotionSettings next) {
            if (next == _coverSettings) return;
            setState(() => _coverSettings = next.sanitized());
          },
        ),
    };
    if (!_simulateReduceMotion) return content;
    // 桌面没有系统「减少动态」开关，这里人为把 disableAnimations 打开，
    // 专门用来现场验证「减弱动画 → 直接终态」这条分支（调研 04 §6.1 第 6 项）。
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: content,
    );
  }

  /// 把当前档位同步到全局 `settings[44]`（只改内存，不落盘）。
  ///
  /// 进入预览前的原值在 [initState] 记下，[dispose] 时还原 —— 这样同一个
  /// `appdata` 单例被别的入口复用时不会被我们改过的档位污染。
  void _syncLayoutSetting() {
    _previousLayoutSetting ??= appdata.settings[44];
    // 加载过渡页用真实 `DownloadedComicTile` 做载体，固定详细档（简略档是
    // 「整卡即封面」，外部无法精确对齐覆盖层，见 load_transition.dart 文件头）。
    if (_mode == PreviewMode.loadTransition) {
      appdata.settings[44] = '0,1.0';
      return;
    }
    // 其余非列表场景不改档位：瀑布流/对比页不读这一项，留着上一个值即可。
    if (_mode != PreviewMode.list) return;
    appdata.settings[44] = _briefMode ? '1,1.0' : '0,1.0';
  }

  // ── 小组件 ────────────────────────────────────────────────────────────────

  Widget _switchRow(ThemeData theme, {required List<Widget> children}) {
    return Wrap(spacing: 4, runSpacing: 0, children: children);
  }

  /// 紧凑开关行单项：整项命中区 **≥ 44×44**，`Switch` 只做视觉（FittedBox 缩小）。
  ///
  /// 为什么不直接缩 `Switch`：`Transform.scale` 在 hitTest 时会做逆变换，
  /// **命中区同样被缩**（0.72 倍 ≈ 34.6px），低于 44px 触控目标（审查 S8）。
  /// 这里改成「外层 44 高的可点区域 + 内层 FittedBox 缩小 Switch」：
  /// - 命中区由外层 `Semantics`/`GestureDetector` 提供，恒 ≥44 高、约 44 宽；
  /// - `Switch` 自身 `onChanged` 仍然保留（直接点它也能用），两处都调同一个回调；
  /// - 点文字标签同样能切换，比只点开关更好按。
  Widget _compactSwitch({
    required String label,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return Semantics(
      toggled: value,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged(!value),
        child: SizedBox(
          height: 44,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SizedBox(
                width: 40,
                height: 44,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Switch(
                    value: value,
                    onChanged: onChanged,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ),
              // 文字也补足垂直留白，让整项达标 44 高。
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Text(
                  label,
                  style: const TextStyle(fontSize: 11),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

