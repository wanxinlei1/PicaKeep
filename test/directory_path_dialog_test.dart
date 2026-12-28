/// 「设置本应用下载目录」路径对话框的引导入口与浏览策略（71 号计划 §6.3 / §6.4
/// / §6.7 D 组）。
///
/// 覆盖点：
/// - D1：「设置本应用下载目录」对话框左下角出现「看不懂？进入引导」，且右侧
///   按钮组仍靠右；
/// - D2：点它 → 先关对话框、再 push 引导页，并直接落在「怎么选」；
/// - D3：「Pixiv 专属下载目录」对话框**不出现**该按钮（关键回归），且点按
///   「浏览」时 purpose 是下载目的地；
/// - D3b：「原应用下载目录」对话框**不出现**该按钮（关键回归），且点按
///   「浏览」时 purpose 是只读来源；
/// - D4：`onOpenGuide == null` 时按钮行布局与改动前一致（靠右、不换行）；
/// - D5：360dp + 1.8 倍字号按钮行不溢出。
///
/// 这里刻意用**真实 tile 点开真实对话框**（而不是单独挂对话框组件）：
/// 「哪个入口传了 onOpenGuide」「点按浏览用哪个 purpose」都属于调用点接线，
/// 单独测组件会把这类回归漏掉。桌面单测上 Android 分支靠
/// `DownloadDirectoryBrowseOverride` 注入覆盖。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final Directory root;

  Future<String> _dir(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => _dir('cache');

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
}

const _guideButtonText = '看不懂？进入引导';
const _appDialogTitle = '设置本应用下载目录';
const _pixivDialogTitle = '设置 Pixiv 专属下载目录';
const _originalDialogTitle = '设置原应用下载目录';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List.of(appdata.settings);
    workspace = await Directory.systemTemp.createTemp('pk71_dialog_');
    PathProviderPlatform.instance = _Paths(workspace);
    await App.init(
      dataPathOverride: p.join(workspace.path, 'data'),
      cachePathOverride: p.join(workspace.path, 'cache'),
    );
  });

  tearDownAll(() async {
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    PathProviderPlatform.instance = savedPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DownloadDirectoryBrowseOverride.reset();
    appdata.settings[22] = '';
  });

  tearDown(DownloadDirectoryBrowseOverride.reset);

  /// 挂一个 tile（默认「本应用下载目录」）。
  Future<void> pumpTile(
    WidgetTester tester, {
    Widget? tile,
    Size size = const Size(800, 900),
    double textScale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            child: tile ?? buildDownloadDirTileForTest(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 「本应用下载目录」tile 打开对话框要跑迁移前置查询与默认根解析（真实文件
  /// IO），fake async 下需要 runAsync 与 pump 交替推进。
  Future<void> openAppDownloadDirectoryDialog(WidgetTester tester) async {
    await tester.tap(find.text('本应用下载目录'));
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
      if (find.text(_appDialogTitle).evaluate().isNotEmpty) {
        await tester.pumpAndSettle();
        return;
      }
    }
    fail('「$_appDialogTitle」对话框没有打开');
  }

  /// 挂一个 tile 并点开它的路径对话框（原应用 / Pixiv 的打开是同步的）。
  Future<void> openTileDialog(
    WidgetTester tester, {
    required Widget tile,
    required String tileTitle,
    required String dialogTitle,
  }) async {
    await pumpTile(tester, tile: tile);
    await tester.tap(find.text(tileTitle));
    await tester.pumpAndSettle();
    expect(find.text(dialogTitle), findsOneWidget);
  }

  testWidgets('D1 本应用下载目录：左下角有「看不懂？进入引导」，右侧按钮组仍靠右',
      (tester) async {
    await pumpTile(tester);
    await openAppDownloadDirectoryDialog(tester);

    final guideButton =
        find.widgetWithText(TextButton, _guideButtonText);
    expect(guideButton, findsOneWidget);

    // 「左下角」= 按钮行左端与内容左端对齐（用输入框左边缘做基准）。
    final contentLeft = tester.getRect(find.byType(TextField)).left;
    expect(
      tester.getRect(guideButton).left,
      moreOrLessEquals(contentLeft, epsilon: 0.5),
      reason: '引导按钮应贴按钮行最左侧',
    );

    // 右侧组仍靠右：确定按钮右边缘与「浏览」按钮右边缘（内容右边界）对齐。
    final contentRight =
        tester.getRect(find.widgetWithText(OutlinedButton, '浏览')).right;
    expect(
      tester.getRect(find.widgetWithText(TextButton, '确定')).right,
      moreOrLessEquals(contentRight, epsilon: 0.5),
      reason: 'onOpenGuide 非空时右侧按钮组仍必须靠右',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('D2 点「看不懂？进入引导」→ 先关对话框、再 push 引导页（落在「怎么选」）',
      (tester) async {
    await pumpTile(tester);
    await openAppDownloadDirectoryDialog(tester);

    await tester.tap(find.text(_guideButtonText));
    await tester.pumpAndSettle();

    expect(find.text(_appDialogTitle), findsNothing,
        reason: '应先关掉路径对话框，避免压在引导页上');
    expect(find.text('怎么选：三种方式'), findsOneWidget,
        reason: 'initialStep: 4 应直接落在「怎么选」这一步');

    // 收尾：退回引导页首步 → 确认退出 → 回到设置页（避免路由残留）。
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byKey(const ValueKey('guide-back')));
      await tester.pumpAndSettle();
    }
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('guide-exit-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('怎么选：三种方式'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('D3 Pixiv 专属下载目录：不出现引导按钮；点按浏览 purpose 是下载目的地',
      (tester) async {
    DownloadDirectoryBrowseOverride.isAndroid = true;
    final calls = <({String title, DirectoryBrowserPurpose purpose})>[];
    DownloadDirectoryBrowseOverride.internalBrowser = (
      BuildContext context, {
      required String title,
      required DirectoryBrowserPurpose purpose,
      String? initialPath,
    }) async {
      calls.add((title: title, purpose: purpose));
      return null;
    };

    await openTileDialog(
      tester,
      tile: const PixivDownloadDirTile(),
      tileTitle: 'Pixiv 专属下载目录',
      dialogTitle: _pixivDialogTitle,
    );

    expect(find.text(_guideButtonText), findsNothing,
        reason: 'Pixiv 目录语义不同，不得出现本应用下载目录的引导入口');
    // 文案同步：点按即内置，不再说「长按浏览可打开内置目录选择」。
    expect(find.textContaining('长按浏览'), findsNothing);
    expect(find.textContaining('点按「浏览」打开内置目录选择'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, '浏览'));
    await tester.pumpAndSettle();
    expect(calls, hasLength(1));
    expect(calls.single.purpose, DirectoryBrowserPurpose.downloadDestination);
    expect(calls.single.title, contains('Pixiv'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('D3b 原应用下载目录：不出现引导按钮；点按浏览 purpose 是只读来源',
      (tester) async {
    DownloadDirectoryBrowseOverride.isAndroid = true;
    final calls = <({String title, DirectoryBrowserPurpose purpose})>[];
    DownloadDirectoryBrowseOverride.internalBrowser = (
      BuildContext context, {
      required String title,
      required DirectoryBrowserPurpose purpose,
      String? initialPath,
    }) async {
      calls.add((title: title, purpose: purpose));
      return null;
    };

    await openTileDialog(
      tester,
      tile: buildOriginalDownloadDirTileForTest(),
      tileTitle: '原应用下载目录',
      dialogTitle: _originalDialogTitle,
    );

    expect(find.text(_guideButtonText), findsNothing,
        reason: '只读来源语义不同，不得出现本应用下载目录的引导入口');
    expect(find.textContaining('点按「浏览」打开内置文件夹浏览'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, '浏览'));
    await tester.pumpAndSettle();
    expect(calls, hasLength(1));
    expect(
      calls.single.purpose,
      DirectoryBrowserPurpose.readOnlySource,
      reason: '原应用目录是只读来源，不能用 downloadDestination（会要求真实可写）',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('D4 onOpenGuide 为空：按钮行仍靠右、不换行（布局与改动前一致）',
      (tester) async {
    await openTileDialog(
      tester,
      tile: buildOriginalDownloadDirTileForTest(),
      tileTitle: '原应用下载目录',
      dialogTitle: _originalDialogTitle,
    );

    // 按钮行仍是单个 Wrap，且 alignment: end。
    final wrapFinder = find.ancestor(
      of: find.widgetWithText(TextButton, '确定'),
      matching: find.byType(Wrap),
    );
    expect(wrapFinder, findsOneWidget);
    expect(tester.widget<Wrap>(wrapFinder).alignment, WrapAlignment.end);

    // 「取消 / 确定」在同一行（没有换行）。
    final cancelCenter = tester.getCenter(find.widgetWithText(TextButton, '取消'));
    final confirmCenter =
        tester.getCenter(find.widgetWithText(TextButton, '确定'));
    expect(cancelCenter.dy, moreOrLessEquals(confirmCenter.dy, epsilon: 0.5),
        reason: '两个按钮应在同一 Wrap run 里');

    // 靠右：确定按钮右边缘 = 内容右边界（用输入框右侧的「浏览」按钮定位）。
    final contentRight =
        tester.getRect(find.widgetWithText(OutlinedButton, '浏览')).right;
    expect(
      tester.getRect(find.widgetWithText(TextButton, '确定')).right,
      moreOrLessEquals(contentRight, epsilon: 0.5),
      reason: 'onOpenGuide 为空时等价于改动前的 Wrap(alignment: end)',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('D5 360dp + 1.8 倍字号：按钮行不溢出（引导按钮仍在）', (tester) async {
    await pumpTile(
      tester,
      size: const Size(360, 640),
      textScale: 1.8,
    );
    await openAppDownloadDirectoryDialog(tester);

    expect(tester.takeException(), isNull);
    expect(find.text(_guideButtonText), findsOneWidget);
    expect(find.widgetWithText(TextButton, '取消'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '确定'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
