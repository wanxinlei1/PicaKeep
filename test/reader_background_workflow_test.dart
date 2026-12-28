/// 059 · 阅读器背景色的 Widget / 入口工作流测试。
///
/// 覆盖：
/// * single / double / continuous 的背景层实际颜色（过滤 `color == null`）；
/// * 五档（白/黑/跟随深色/主题色/自定义）在浅色与深色主题下的背景；
/// * 默认 `'2'` 的深浅主题、旧 `'0'` 在深色主题下仍白（不迁移的代价）；
/// * 全局设置页五档 / 阅读器面板三档 / 自定义选色与取消 / `'0:#AABBCC'` 组合；
/// * 整页 `Scaffold.backgroundColor`、`DefaultTextStyle.of`、`Text.style.color`
///   与 `readerBackgroundVersion` 立即生效。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/scrollable_list/src/scrollable_positioned_list.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/pair.dart';
import 'package:picakeep/foundation/reader_background.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:picakeep/pages/reader/reader_photo_view_owner.dart';
import 'package:picakeep/pages/settings/settings_page.dart' as settings;
import 'package:photo_view/photo_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// 设置写入的闸门：让测试精确控制每一次 `settings` 落盘的完成顺序，
/// 用来复现“旧写入失败回滚覆盖更新的一次选择”的竞态。
class _GatedSettingsStore extends InMemorySharedPreferencesStore {
  _GatedSettingsStore() : super.empty();

  final List<Completer<bool>> settingsWrites = <Completer<bool>>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (key == 'flutter.settings') {
      final gate = Completer<bool>();
      settingsWrites.add(gate);
      return gate.future;
    }
    return super.setValue(valueType, key, value);
  }
}

/// 页面源固定失败：图片加载停在失败态，但 single/double/continuous 的
/// 背景层（`DecoratedBox` / `PhotoView.backgroundDecoration`）都已构建。
/// `FileSystemException` 不在图片重试白名单里，因此不会留下重试 Timer。
class _BackgroundReadingData extends reader.ReadingData {
  final urls = const ['first', 'second', 'third'];

  @override
  String get sourceKey => 'jm';
  @override
  String get id => 'reader-background-fixture';
  @override
  String get downloadId => 'reader-background-fixture';
  @override
  String get title => 'Reader background fixture';
  @override
  ComicType get comicType => ComicType.jm;
  @override
  FavoriteType get favoriteType => FavoriteType.jm;
  @override
  bool get hasEp => false;
  @override
  Map<String, String>? get eps => null;
  @override
  bool get downloaded => false;
  @override
  Future<List<String>> loadEpNetwork(int ep) async => urls;
  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) =>
      Stream.value(const <int>[]);
  @override
  Future<ReaderPageSource> resolvePageSource(
          int ep, int page, String url) async =>
      throw const FileSystemException('fixture source failure');
}

/// 空页列表：整页落到错误态，用于断言 Scaffold / 错误文案的前景。
class _EmptyReadingData extends reader.ReadingData {  @override
  String get sourceKey => 'jm';
  @override
  String get id => 'jm-1';
  @override
  String get downloadId => 'jm1';
  @override
  String get title => '背景色空页';
  @override
  ComicType get comicType => ComicType.jm;
  @override
  FavoriteType get favoriteType => FavoriteType.jm;
  @override
  bool get hasEp => false;
  @override
  Map<String, String>? get eps => null;
  @override
  Future<List<String>> loadEpNetwork(int ep) async => const <String>[];
  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) async* {}
}

/// 章节页列表永不返回：整页停在 `isLoading` 的加载指示上。
class _PendingReadingData extends _BackgroundReadingData {
  @override
  Future<List<String>> loadEpNetwork(int ep) =>
      Completer<List<String>>().future;
}

ColorScheme _scheme(Brightness brightness) => ColorScheme.fromSeed(
    seedColor: Colors.blue, brightness: brightness);

ThemeData _theme(Brightness brightness) =>
    ThemeData(colorScheme: _scheme(brightness));

ReaderBackgroundTheme _expected(String raw, Brightness brightness) =>
    resolveReaderBackgroundTheme(
      setting: ReaderBackgroundSetting.parse(raw),
      colorScheme: _scheme(brightness),
    );

Future<void> _pumpUntil(WidgetTester tester, bool Function() condition,
    {int limit = 200}) async {
  for (var i = 0; i < limit; i++) {
    if (condition()) return;
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(condition(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> savedSettings;
  late bool savedLogging;

  setUpAll(() async {
    root = Directory.systemTemp.createTempSync('reader_background_059_');
    App.dataPath = root.path;
    App.cachePath = '${root.path}${Platform.pathSeparator}cache';
    await Directory(App.cachePath).create(recursive: true);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    savedSettings = List.of(appdata.settings);
    // 18 计划：live 的版本章必须与当前布局一致；否则设置页普通保存把 226 的
    // 空串写回盘（「227 + 空章」阻断态）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    savedLogging = LogManager.recordingEnabled;
    LogManager.recordingEnabled = false;
    reader.TapController.reset();
    reader.TapController.lastScrollTime = DateTime(2023);
  });

  tearDown(() {
    appdata.settings = savedSettings;
    LogManager.recordingEnabled = savedLogging;
    reader.TapController.reset();
  });

  tearDownAll(() {
    try {
      if (root.existsSync()) root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 上图片解码/日志句柄可能晚一拍释放；临时目录残留不影响断言。
    }
  });

  /// 构建 reader 的 body（不进入整页），与 051 的
  /// `reader_display_mode_settings_workflow_test.dart` 同一套轻量夹具。
  Future<reader.ComicReadingPageLogic> pumpComicView(
    WidgetTester tester, {
    required String setting,
    String layout = '1',
    Brightness brightness = Brightness.light,
  }) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    appdata.settings[9] = layout;
    appdata.settings[81] = setting;
    final data = _BackgroundReadingData();
    final page = reader.ComicReadingPage(data, 1, 1);
    final logic = StateController.find<reader.ComicReadingPageLogic>();
    logic.urls = data.urls;
    logic.isLoading = false;
    logic.scrollManager = reader.ScrollManager(logic);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      logic.clearPhotoViewControllers();
      logic.pageController.dispose();
      logic.scrollController.dispose();
      logic.focusNode.dispose();
      logic.dispose();
      StateController.remove<reader.ComicReadingPageLogic>();
    });
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: _theme(brightness),
      home: Scaffold(
        body: Builder(builder: (context) {
          return StateBuilder<reader.ComicReadingPageLogic>(builder: (logic) {
            return Stack(children: [
              page.buildComicView(logic, context, 'background-fixture'),
            ]);
          });
        }),
      ),
    ));
    await tester.pump();
    return logic;
  }

  /// 只收集"有颜色"的背景层：`DecoratedBox` 先过滤掉 null / 非
  /// BoxDecoration，避免把 Scaffold / Material 的默认 decoration 误判。
  Set<Color> collectedBackgroundColors(WidgetTester tester) {
    final colors = <Color>{};
    for (final element in find.byType(DecoratedBox).evaluate()) {
      final decoration = (element.widget as DecoratedBox).decoration;
      if (decoration is BoxDecoration && decoration.color != null) {
        colors.add(decoration.color!);
      }
    }
    for (final element in find.byType(PhotoView).evaluate()) {
      final color =
          (element.widget as PhotoView).backgroundDecoration?.color;
      if (color != null) colors.add(color);
    }
    for (final element
        in find.byType(reader.ReaderOriginalPageImage).evaluate()) {
      final original = element.widget as reader.ReaderOriginalPageImage;
      expect(original.backgroundDecoration, isNotNull,
          reason: '每页 ReaderOriginalPageImage 必须接到背景 decoration');
      final color = original.backgroundDecoration?.color;
      if (color != null) colors.add(color);
    }
    return colors;
  }

  Future<reader.ComicReadingPageLogic> pumpReaderPanel(
    WidgetTester tester, {
    required String setting,
    String layout = '1',
  }) async {
    final logic = await pumpComicView(
      tester,
      setting: setting,
      layout: layout,
    );
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: _theme(Brightness.light),
      home: const Scaffold(
        body: SingleChildScrollView(child: reader.ReadingSettings()),
      ),
    ));
    await tester.pump();
    return logic;
  }

  Future<void> pumpGlobalSettings(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: _theme(Brightness.light),
      home: const Scaffold(
        body: SingleChildScrollView(
          child: settings.ReadingSettings(width: 400),
        ),
      ),
    ));
    await tester.pump();
  }

  /// 桌面端形态：全局设置页与阅读器面板同时挂载（两个 tile 各一份）。
  Future<reader.ComicReadingPageLogic> pumpDualEntries(
    WidgetTester tester, {
    String setting = '2',
  }) async {
    final logic = await pumpComicView(tester, setting: setting);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: _theme(Brightness.light),
      home: const Scaffold(
        body: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                child: settings.ReadingSettings(width: 320),
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                child: reader.ReadingSettings(),
              ),
            ),
          ],
        ),
      ),
    ));
    await tester.pump();
    return logic;
  }

  Finder settingRow(String title) =>
      find.ancestor(of: find.text(title), matching: find.byType(ListTile));

  // ---- 背景层：single 五档 ----

  const singleCases = <(String, String)>[
    ('0', '白'),
    ('1', '黑'),
    ('2', '跟随深色（浅色主题）'),
    ('3', '主题色（浅色主题）'),
    ('4:#112233', '自定义'),
  ];

  for (final (raw, label) in singleCases) {
    testWidgets('single 背景层：$label 全部背景层同色', (tester) async {
      await pumpComicView(tester, setting: raw);
      final expected = _expected(raw, Brightness.light);
      final colors = collectedBackgroundColors(tester);
      expect(colors, isNotEmpty,
          reason: 'single 模式必须收集到背景层（含每页 backgroundDecoration）');
      expect(colors, {expected.background},
          reason: '$label 的所有背景层都必须是 ${expected.background}');
    });
  }

  testWidgets('single 背景层：默认 2 深色主题为纯黑（不是 surface）', (tester) async {
    appdata.settings[81] = Appdata().settings[81]; // 默认 '2'
    await pumpComicView(
      tester,
      setting: appdata.settings[81],
      brightness: Brightness.dark,
    );
    final expected = _expected('2', Brightness.dark);
    expect(expected.background, Colors.black);
    expect(collectedBackgroundColors(tester), {Colors.black});
  });

  testWidgets('single 背景层：旧值 0 在深色主题下仍为纯白（不迁移）',
      (tester) async {
    await pumpComicView(
      tester,
      setting: '0',
      brightness: Brightness.dark,
    );
    expect(collectedBackgroundColors(tester), {Colors.white},
        reason: '旧 0 用户的代价：深色主题下仍是白底');
  });

  testWidgets('single 背景层：主题色在深色主题下为纯黑，不是 primaryContainer',
      (tester) async {
    await pumpComicView(
      tester,
      setting: '3',
      brightness: Brightness.dark,
    );
    final colors = collectedBackgroundColors(tester);
    expect(colors, {Colors.black});
    expect(colors, isNot(contains(_scheme(Brightness.dark).primaryContainer)));
  });

  // ---- 背景层：continuous / double ----

  testWidgets('continuous 背景层：自定义色 + 连续列表仍在', (tester) async {
    appdata.settings[43] = '0';
    final logic = await pumpComicView(
      tester,
      setting: '4:#112233',
      layout: '4',
    );
    expect(logic.readingMethod,
        reader.ReadingMethod.topToBottomContinuously);
    expect(find.byType(ScrollablePositionedList), findsOneWidget,
        reason: '背景改造不得回归连续模式');
    expect(collectedBackgroundColors(tester), {const Color(0xFF112233)});
  });

  testWidgets('double 背景层：跟随深色（深色主题）+ 双页 gallery 仍在',
      (tester) async {
    appdata.settings[9] = '5';
    await pumpComicView(
      tester,
      setting: '2',
      layout: '5',
      brightness: Brightness.dark,
    );
    expect(find.byType(ReaderPhotoViewGallery), findsOneWidget);
    expect(collectedBackgroundColors(tester), {Colors.black});
  });

  testWidgets('double 背景层：白档 + 每页背景同色', (tester) async {
    await pumpComicView(tester, setting: '0', layout: '6');
    expect(collectedBackgroundColors(tester), {Colors.white});
  });

  // ---- 全局设置页：五档 ----

  testWidgets('全局设置页：阅读器背景色入口有五个档位，选黑写入 81 并通知',
      (tester) async {
    await pumpGlobalSettings(tester);
    final row = settingRow('阅读器背景色');
    await tester.ensureVisible(row);
    expect(row, findsOneWidget);
    final versionBefore = readerBackgroundVersion.value;
    await tester.tap(row);
    await tester.pumpAndSettle();

    for (final token in ['0', '1', '2', '3', '4']) {
      expect(
          find.byKey(ValueKey('reader-background-option-$token')),
          findsOneWidget,
          reason: '全局设置页必须提供五档（token $token）');
    }
    await tester.tap(find.byKey(const ValueKey('reader-background-option-1')));
    await tester.pumpAndSettle();
    expect(appdata.settings[81], '1');
    expect(readerBackgroundVersion.value, greaterThan(versionBefore));

    // UI 选择必须真的落盘（不是只改内存）。updateSettings 是异步写文件，
    // 写入过程中可能读到空串，因此轮询时忽略 FormatException；真实 IO 与
    // fake-async 需要交替推进（只 runAsync 不 pump，写文件后续不会执行）。
    var persisted = false;
    final settingsFile = File('${App.dataPath}/settings');
    for (var i = 0; i < 100 && !persisted; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      try {
        if (settingsFile.existsSync()) {
          final decoded = jsonDecode(settingsFile.readAsStringSync());
          persisted = decoded is List &&
              decoded.length > readerBackgroundSettingIndex &&
              decoded[readerBackgroundSettingIndex] == '1';
        }
      } on FormatException {
        // 文件正在被 writeAsString 截断/重写，下一轮再读。
      }
    }
    expect(persisted, isTrue,
        reason: '设置页切换必须经 updateSettings 落盘');
  });

  testWidgets('全局设置页：选自定义 → 预设 → 确定写入 4:#，取消不写值',
      (tester) async {
    await pumpGlobalSettings(tester);
    await tester.ensureVisible(settingRow('阅读器背景色'));
    await tester.tap(settingRow('阅读器背景色'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reader-background-option-4')));
    await tester.pumpAndSettle();

    // 预设色块：点 #112233 再确定。
    await tester
        .tap(find.byKey(const ValueKey('reader-background-preset-112233')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('reader-background-confirm')));
    await tester.pumpAndSettle();
    expect(appdata.settings[81], startsWith('4:#'));
    final written = appdata.settings[81];

    // 已选中自定义时点击整行 = 重新打开选色器（而不是只弹菜单）；
    // 取消不改值。
    await tester.tap(settingRow('阅读器背景色'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reader-background-preview')),
        findsOneWidget,
        reason: '自定义已选中时点整行必须重开颜色选择器');
    await tester.tap(find.byKey(const ValueKey('reader-background-cancel')));
    await tester.pumpAndSettle();
    expect(appdata.settings[81], written);
  });

  testWidgets('全局设置页：0:#AABBCC 显示白档，切自定义保留 AABBCC',
      (tester) async {
    appdata.settings[81] = '0:#AABBCC';
    await pumpGlobalSettings(tester);
    final row = settingRow('阅读器背景色');
    await tester.ensureVisible(row);
    expect(
        find.descendant(of: row, matching: find.text('白色')), findsOneWidget);
    final swatch = tester.widget<Container>(
        find.byKey(const ValueKey('reader-background-swatch')));
    final decoration = swatch.decoration! as BoxDecoration;
    expect(decoration.color, Colors.white,
        reason: "0:#AABBCC 的当前档是白，色块不能显示 AABBCC");

    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reader-background-option-4')));
    await tester.pumpAndSettle();
    // 不点预设，直接确定：应保留解析到的 AABBCC。
    await tester.tap(find.byKey(const ValueKey('reader-background-confirm')));
    await tester.pumpAndSettle();
    expect(appdata.settings[81], '4:#AABBCC');
  });

  testWidgets('双入口同挂：全局页切换，阅读器面板同步（无需重进）',
      (tester) async {
    await pumpDualEntries(tester, setting: '2');
    final globalTile = find.descendant(
        of: find.byType(settings.ReadingSettings),
        matching: find.ancestor(
            of: find.text('阅读器背景色'), matching: find.byType(ListTile)));
    final readerTile = find.descendant(
        of: find.byType(reader.ReadingSettings),
        matching: find.ancestor(
            of: find.text('阅读器背景色'), matching: find.byType(ListTile)));
    expect(globalTile, findsOneWidget);
    expect(readerTile, findsOneWidget);
    expect(find.descendant(of: globalTile, matching: find.text('跟随深色')),
        findsOneWidget);
    expect(find.descendant(of: readerTile, matching: find.text('跟随深色')),
        findsOneWidget);

    await tester.ensureVisible(globalTile);
    await tester.tap(globalTile);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reader-background-option-1')));
    await tester.pumpAndSettle();
    expect(appdata.settings[81], '1');

    // 没有 M1 修复时阅读器 tile 不会重建，这里会停在“跟随深色”。
    expect(find.descendant(of: readerTile, matching: find.text('黑色')),
        findsOneWidget,
        reason: '一处改 81，另一处副标题必须经 readerBackgroundVersion 同步');
    final readerSwatch = tester.widget<Container>(find.descendant(
        of: readerTile,
        matching: find.byKey(const ValueKey('reader-background-swatch'))));
    expect((readerSwatch.decoration! as BoxDecoration).color, Colors.black);
  });

  // ---- 阅读器面板：三档 ----

  testWidgets('阅读器面板：只列跟随深色/黑/白三档，选黑写回 81', (tester) async {
    final logic = await pumpReaderPanel(tester, setting: '2');
    var logicUpdated = false;
    logic.stateUpdaters
        .add(Pair<Object?, void Function()>(null, () => logicUpdated = true));
    final row = find.descendant(
        of: find.byType(reader.ReadingSettings),
        matching: settingRow('阅读器背景色'));
    await tester.ensureVisible(row);
    expect(row, findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();
    for (final token in ['2', '1', '0']) {
      expect(find.byKey(ValueKey('reader-background-option-$token')),
          findsOneWidget);
    }
    expect(find.byKey(const ValueKey('reader-background-option-3')),
        findsNothing,
        reason: 'P0 阅读器面板不得出现主题色');
    expect(find.byKey(const ValueKey('reader-background-option-4')),
        findsNothing,
        reason: 'P0 阅读器面板不得出现自定义入口');
    await tester.tap(find.byKey(const ValueKey('reader-background-option-1')));
    await tester.pumpAndSettle();
    expect(appdata.settings[81], '1');
    expect(logicUpdated, isTrue,
        reason: '阅读器面板 onChanged 必须调用 logic.update');
  });

  for (final raw in ['3', '4:#112233']) {
    testWidgets('阅读器面板：当前 $raw 提示到全局设置修改，三档仍可写回',
        (tester) async {
      await pumpReaderPanel(tester, setting: raw);
      final row = find.descendant(
          of: find.byType(reader.ReadingSettings),
          matching: settingRow('阅读器背景色'));
      await tester.ensureVisible(row);
      expect(find.textContaining('在全局设置中修改'), findsOneWidget);
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('reader-background-option-2')));
      await tester.pumpAndSettle();
      // withMode 保留自定义色后缀：从 4:#112233 切到跟随深色应为 2:#112233。
      expect(appdata.settings[81], startsWith('2'));
    });
  }

  // ---- 整页 chrome / 立即生效 ----

  Future<void> pumpErrorPage(WidgetTester tester,
      {required String setting, required Brightness brightness}) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    appdata.settings[81] = setting;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: _theme(brightness),
      home: reader.ComicReadingPage(_EmptyReadingData(), 1, 1),
    ));
    final logic = StateController.find<reader.ComicReadingPageLogic>();
    await _pumpUntil(tester, () => !logic.isLoading);
    await tester.pump();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  testWidgets('整页错误态：默认 2 浅色白底黑字，改黑档立即切黑底白字',
      (tester) async {
    await pumpErrorPage(tester, setting: '2', brightness: Brightness.light);
    final errorFinder = find.textContaining('在线页面可能已下架或不可用');
    expect(errorFinder, findsOneWidget);
    Scaffold scaffold() => tester.widget<Scaffold>(find.byType(Scaffold).first);
    Text errorText() => tester.widget<Text>(errorFinder);

    expect(scaffold().backgroundColor, Colors.white);
    expect(errorText().style?.color, Colors.black);
    expect(
        DefaultTextStyle.of(tester.element(errorFinder)).style.color,
        Colors.black,
        reason: 'DefaultTextStyle 必须在 Scaffold.body 内，才能压过 Material 的 bodyMedium');

    appdata.settings[81] = '1';
    notifyReaderBackgroundChanged();
    await tester.pump();
    expect(scaffold().backgroundColor, Colors.black);
    expect(errorText().style?.color, Colors.white);
    expect(DefaultTextStyle.of(tester.element(errorFinder)).style.color,
        Colors.white);
  });

  testWidgets('整页错误态：默认 2 深色主题纯黑底白字', (tester) async {
    await pumpErrorPage(tester, setting: '2', brightness: Brightness.dark);
    expect(tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
        Colors.black);
    final errorFinder = find.textContaining('在线页面可能已下架或不可用');
    expect(tester.widget<Text>(errorFinder).style?.color, Colors.white);
  });

  testWidgets('整页错误态：旧 0 在深色主题下仍白底黑字', (tester) async {
    await pumpErrorPage(tester, setting: '0', brightness: Brightness.dark);
    expect(tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
        Colors.white);
    final errorFinder = find.textContaining('在线页面可能已下架或不可用');
    expect(tester.widget<Text>(errorFinder).style?.color, Colors.black);
  });

  // ---- 059 复查补测：系统栏 / 宽屏按钮 / 加载 / 页内失败 ----
  //
  // P1-8 真机仍未做（不构建/不安装）；以下只补 widget 层能稳定断言的接线，
  // 不把真机对比度、透明图、系统栏图标实际观感写成已验。

  Future<reader.ComicReadingPageLogic> pumpFullReader(
    WidgetTester tester, {
    required String setting,
    required reader.ReadingData data,
    Size size = const Size(400, 800),
    Brightness brightness = Brightness.light,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    appdata.settings[81] = setting;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: _theme(brightness),
      home: reader.ComicReadingPage(data, 1, 1),
    ));
    final logic = StateController.find<reader.ComicReadingPageLogic>();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
    return logic;
  }

  testWidgets('整页系统栏：AnnotatedRegion 的导航栏颜色/图标亮度跟随背景档',
      (tester) async {
    await pumpErrorPage(tester, setting: '2', brightness: Brightness.light);
    SystemUiOverlayStyle style() => tester
        .widget<AnnotatedRegion<SystemUiOverlayStyle>>(
            find.byType(AnnotatedRegion<SystemUiOverlayStyle>))
        .value;

    // 跟随深色 + 浅色主题 = 纯白背景，深色图标。
    expect(style().statusBarColor, Colors.transparent);
    expect(style().systemNavigationBarColor, Colors.white);
    expect(style().statusBarIconBrightness, Brightness.dark);
    expect(style().systemNavigationBarIconBrightness, Brightness.dark);
    expect(style().systemNavigationBarDividerColor, Colors.transparent);

    // 黑档立即切黑底 + 浅色图标。
    appdata.settings[81] = '1';
    notifyReaderBackgroundChanged();
    await tester.pump();
    expect(style().systemNavigationBarColor, Colors.black);
    expect(style().statusBarIconBrightness, Brightness.light);
    expect(style().systemNavigationBarIconBrightness, Brightness.light);

    // 主题色浅色：导航栏必须是解析后的 primaryContainer，不是写死白/黑。
    final themeMode = _expected('3', Brightness.light);
    appdata.settings[81] = '3';
    notifyReaderBackgroundChanged();
    await tester.pump();
    expect(style().systemNavigationBarColor, themeMode.background);
    expect(style().statusBarIconBrightness,
        themeMode.isDark ? Brightness.light : Brightness.dark);
  });

  testWidgets('宽屏悬浮左右箭头/关闭按钮显式使用当前背景前景色', (tester) async {
    final logic = await pumpFullReader(
      tester,
      setting: '0',
      data: _BackgroundReadingData(),
      size: const Size(800, 400),
    );
    await _pumpUntil(tester, () => !logic.isLoading);
    await tester.pump();

    Color? iconButtonColor(IconData icon) => tester
        .widget<IconButton>(find.ancestor(
            of: find.byIcon(icon), matching: find.byType(IconButton)))
        .color;
    expect(find.byIcon(Icons.keyboard_arrow_left), findsOneWidget);
    expect(find.byIcon(Icons.keyboard_arrow_right), findsOneWidget);
    expect(find.byIcon(Icons.close), findsOneWidget);
    expect(iconButtonColor(Icons.keyboard_arrow_left), Colors.black,
        reason: '白底不能靠 Material 默认 onSurfaceVariant 兜底');
    expect(iconButtonColor(Icons.keyboard_arrow_right), Colors.black);
    expect(iconButtonColor(Icons.close), Colors.black);

    appdata.settings[81] = '1';
    notifyReaderBackgroundChanged();
    await tester.pump();
    expect(iconButtonColor(Icons.keyboard_arrow_left), Colors.white);
    expect(iconButtonColor(Icons.keyboard_arrow_right), Colors.white);
    expect(iconButtonColor(Icons.close), Colors.white);
  });

  testWidgets('整页加载指示：spinner 颜色跟随背景前景，切换档位立即更新',
      (tester) async {
    final logic = await pumpFullReader(
      tester,
      setting: '0',
      data: _PendingReadingData(),
    );
    await tester.pump();
    expect(logic.isLoading, isTrue,
        reason: 'loadEpNetwork 永不返回，必须停在加载态');
    CircularProgressIndicator spinner() => tester
        .widget<CircularProgressIndicator>(find.byType(CircularProgressIndicator));
    expect(spinner().color, Colors.black);

    appdata.settings[81] = '1';
    notifyReaderBackgroundChanged();
    await tester.pump();
    expect(spinner().color, Colors.white);
  });

  for (final (raw, foreground) in [('0', Colors.black), ('1', Colors.white)]) {
    testWidgets('页内失败文案使用 $raw 档前景（不依赖继承的 DefaultTextStyle）',
        (tester) async {
      await pumpComicView(tester, setting: raw);
      final failure = find.text('图片暂时无法打开，请重试');
      await _pumpUntil(tester, () => failure.evaluate().isNotEmpty);
      final texts = failure.evaluate().toList();
      expect(texts, isNotEmpty);
      for (final element in texts) {
        expect((element.widget as Text).style?.color, foreground,
            reason: '$raw 档页内失败文案必须显式上色');
      }
    });
  }

  testWidgets('旧写入失败不覆盖更新的一次选择（_persistGeneration 护栏）',
      (tester) async {
    final previousStore = SharedPreferencesStorePlatform.instance;
    final store = _GatedSettingsStore();
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = store;
    addTearDown(() {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = previousStore;
    });

    appdata.settings[81] = '2';
    await pumpGlobalSettings(tester);
    final row = settingRow('阅读器背景色');
    await tester.ensureVisible(row);

    Future<void> pick(String token) async {
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('reader-background-option-$token')));
      await tester.pumpAndSettle();
    }

    Future<void> waitForWrite(int count) async {
      for (var i = 0; i < 200 && store.settingsWrites.length < count; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(store.settingsWrites.length, greaterThanOrEqualTo(count),
          reason: '等待第 $count 次 settings 写入进入闸门');
    }

    await pick('1');
    expect(appdata.settings[81], '1');
    await waitForWrite(1);

    // 第一次写入还挂在闸门上时，用户又选了白色。
    await pick('0');
    expect(appdata.settings[81], '0');
    await waitForWrite(2);

    // 旧写入失败：没有 generation 护栏时会把 81 回滚成更早的 '2'。
    store.settingsWrites[0].complete(false);
    await tester.pump();
    await tester.pump();
    expect(appdata.settings[81], '0',
        reason: '旧写入的失败回滚不得覆盖更新的一次选择');

    store.settingsWrites[1].complete(true);
    await tester.pump();
    await tester.pump();
    expect(appdata.settings[81], '0');
  });
}
