/// 080 P2-2：APP →「存储位置」的「允许系统相册索引下载内容」开关。
///
/// 三条必须覆盖的行为：
/// 1. 默认关（`SharedPreferences` 键 `download_root_media_visible`，**不新增
///    settings 索引**）；
/// 2. 关 → 下载根有 `.nomedia`；开 → 删标记 + 批量 `scanFile`；
/// 3. 应用失败要弹 SnackBar，不能静默。
///
/// 挂载方式照 `app_settings_migration_panel_test.dart`：mock PathProvider +
/// `App.init(dataPathOverride:)` + `SettingsPage(initialPage: 4)`。
/// 根解析走 `debugDownloadMediaRootsResolver`（生产路径会开 sqlite + 真实目录
/// 遍历，widget 测试里会把 `pumpAndSettle` 卡死）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_directory_migration.dart'
    show kNoMediaFileName;
import 'package:picakeep/foundation/download_media_visibility.dart';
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

Future<PackageInfo> _packageInfo() async => PackageInfo(
      appName: 'PicaKeep',
      packageName: 'shiki.picakeep',
      version: 'test',
      buildNumber: '0',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;
  final calls = <MethodCall>[];

  Widget page() => const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: Size(400, 1200)),
          child: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 400,
                child: SettingsPage(
                  initialPage: 4,
                  packageInfoLoader: _packageInfo,
                ),
              ),
            ),
          ),
        ),
      );

  Directory downloadRoot() =>
      Directory(p.join(workspace.path, 'support', 'download'));

  Finder tileFinder() => find.widgetWithText(
        SwitchListTile,
        '允许系统相册索引下载内容',
      );

  /// 点开关并驱动 `_toggle` 里的真实文件 IO。
  ///
  /// `_toggle` 是 async 链：每个 `await File.exists/delete/Directory.list` 的续体
  /// 都排在 fake async 区的微任务队列里 —— 只 `runAsync` 不 `pump` 不会继续，
  /// 只 `pump` 不 `runAsync` 又拿不到真实 IO 结果。两者交替若干轮才能跑完。
  Future<void> tapToggle(WidgetTester tester) async {
    await tester.tap(tileFinder());
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
  }

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List.of(appdata.settings);
    workspace = await Directory.systemTemp.createTemp('pk80_media_tile_');
    PathProviderPlatform.instance = _Paths(workspace);
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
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

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    debugResetDownloadMediaVisibility();
    calls.clear();
    messenger.setMockMethodCallHandler(kMigrationMediaChannel, (call) async {
      calls.add(call);
      return 0;
    });
    debugDownloadMediaRootsResolver =
        () async => <String>[downloadRoot().path];
  });

  tearDown(() {
    debugDownloadMediaRootsResolver = null;
    messenger.setMockMethodCallHandler(kMigrationMediaChannel, null);
    debugResetDownloadMediaVisibility();
  });

  testWidgets('开关存在、默认关、不新增 settings 索引', (tester) async {
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    expect(tileFinder(), findsOneWidget);
    expect(tester.widget<SwitchListTile>(tileFinder()).value, isFalse);
    expect(DownloadMediaVisibility.instance.visible, isFalse);
    // 落点是 SharedPreferences，不是 settings 数组。
    //
    // 断言"这次挂载没有往 settings 里追加拿下标"，因此与**当前默认长度**比较：
    // 写死历史总长（曾为 180）只会让每次追加新槽都被迫回来改这一行，
    // 而它真正要防的是本开关自己占一个索引。
    expect(appdata.settings.length, Appdata().settings.length,
        reason: '本开关不得新增 settings 索引、不得复用 177');
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开：删除 .nomedia、落盘 true、批量 scanFile', (tester) async {
    final root = downloadRoot()..createSync(recursive: true);
    // 测试体内**只用同步 IO**：testWidgets 的 fake async 区里 `await File.create`
    // 这类真实 IO 不会完成，会把用例挂死。
    File(p.join(root.path, 'work', '1.jpg'))
      ..createSync(recursive: true)
      ..writeAsStringSync('IMG');
    File(p.join(root.path, kNoMediaFileName)).writeAsStringSync('');

    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await tapToggle(tester);

    expect(DownloadMediaVisibility.instance.visible, isTrue);
    expect(File(p.join(root.path, kNoMediaFileName)).existsSync(), isFalse,
        reason: '开启后必须删掉隔离标记');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(kDownloadRootMediaVisiblePrefsKey), isTrue);

    final scan = calls.where((call) => call.method == 'scanFiles').toList();
    expect(scan, isNotEmpty, reason: '开启时要批量通知 MediaStore');
    final paths =
        ((scan.last.arguments as Map)['paths'] as List).cast<String>();
    expect(paths.any((path) => path.endsWith('1.jpg')), isTrue);
  });

  testWidgets('关闭：写回 .nomedia、落盘 false', (tester) async {
    final root = downloadRoot()..createSync(recursive: true);
    await DownloadMediaVisibility.instance.setVisible(true);

    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await tapToggle(tester);

    expect(DownloadMediaVisibility.instance.visible, isFalse);
    expect(File(p.join(root.path, kNoMediaFileName)).existsSync(), isTrue,
        reason: '关闭后下载根必须对系统相册不可见');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(kDownloadRootMediaVisiblePrefsKey), isFalse);
  });

  testWidgets('应用失败：SnackBar 提示，不静默', (tester) async {
    downloadRoot().createSync(recursive: true);

    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    debugForceApplyRootFailure = true;
    await tapToggle(tester);

    expect(find.textContaining('相册索引开关未完全生效'), findsOneWidget);
    // 让 SnackBar 的 2 秒计时器走完，避免 testWidgets 报 pending timer。
    await tester.pump(const Duration(seconds: 3));
  });
}
