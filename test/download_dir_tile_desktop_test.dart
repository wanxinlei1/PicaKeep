/// 「本应用下载目录」tile 的桌面端显示行为（计划 35 / P0+P1）。
///
/// 桌面端 `settings[22]` 为空时必须显示实际默认位置（`<AppSupport>/download`），
/// 不再显示「未设置 (应用内)」；Windows 上 POSIX 路径要出警告。整页
/// `SettingsPage` 会拉起下载库/迁移面板等重 IO，这里只挂载单个 tile。
library;

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final Directory root;

  Future<String> _dir(String name) async => p.join(root.path, name);

  @override
  Future<String?> getApplicationCachePath() => _dir('cache');

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
}

/// 平台目录选择器的测试替身：只记录「桌面回退分支有没有真的调它」。
///
/// 71 号把点按「浏览」的默认行为改成 Android 内置浏览器；桌面端必须仍走
/// `FilePicker.platform.getDirectoryPath()`（否则桌面点「浏览」完全没反应）。
class _FakeDirectoryPicker extends FilePicker {
  _FakeDirectoryPicker(this.pickedPath);

  final String pickedPath;
  int directoryCalls = 0;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) async {
    directoryCalls++;
    return pickedPath;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List.of(appdata.settings);
    workspace = await Directory.systemTemp.createTemp('picakeep_download_tile_');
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
    appdata.settings[22] = '';
  });

  Future<void> pumpTile(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: buildDownloadDirTileForTest(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('Windows 桌面空值：显示默认位置与实际默认路径，不显示「未设置 (应用内)」',
      (tester) async {
    if (!Platform.isWindows) {
      return;
    }
    await pumpTile(tester);

    final defaultRoot = p.join(workspace.path, 'support', 'download');
    expect(find.text('默认位置'), findsOneWidget);
    expect(find.text('App 数据目录：$defaultRoot'), findsOneWidget);
    expect(find.text('未设置 (应用内)'), findsNothing);
    expect(find.text('将使用应用私有目录 (文件管理器不可见)'), findsNothing);
  });

  testWidgets('Windows 桌面 POSIX 配置：显示原路径并警告实际使用默认位置',
      (tester) async {
    if (!Platform.isWindows) {
      return;
    }
    appdata.settings[22] = '/storage/emulated/0/1/pica/maga';
    await pumpTile(tester);

    final defaultRoot = p.join(workspace.path, 'support', 'download');
    expect(find.text('/storage/emulated/0/1/pica/maga'), findsOneWidget);
    expect(find.textContaining('Android 路径在 Windows 不可用'), findsOneWidget);
    expect(find.textContaining('实际使用默认位置：$defaultRoot'), findsOneWidget);
  });

  testWidgets('桌面点按「浏览」回退平台目录选择器，不走内置浏览器（71 号）',
      (tester) async {
    // 宿主跑在桌面：App.isAndroid 为 false ⇒ 必须回退平台目录选择器。
    // 内置浏览器在非 Android 直接返回 null，若被误调，桌面点「浏览」将毫无反应。
    //
    // ⚠️ 不能替换 `FilePicker.platform`：它是 `late` 字段，测试进程里从未初始化，
    // 读 getter 本身就会抛 `LateInitializationError`。改走本模块的注入点。
    final picker = _FakeDirectoryPicker(p.join(workspace.path, 'picked-dir'));
    DownloadDirectoryBrowseOverride.fallbackPicker = picker.getDirectoryPath;
    var internalBrowserCalls = 0;
    DownloadDirectoryBrowseOverride.internalBrowser = (
      BuildContext context, {
      required String title,
      required DirectoryBrowserPurpose purpose,
      String? initialPath,
    }) async {
      internalBrowserCalls++;
      return null;
    };
    addTearDown(() {
      DownloadDirectoryBrowseOverride.reset();
    });

    tester.view.physicalSize = const Size(900, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: buildOriginalDownloadDirTileForTest(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('原应用下载目录'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, '浏览'));
    await tester.pumpAndSettle();

    expect(picker.directoryCalls, 1, reason: '桌面端点按浏览必须走平台选择器');
    expect(internalBrowserCalls, 0, reason: '桌面端不得调用内置浏览器（它返回 null）');
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      p.join(workspace.path, 'picked-dir'),
      reason: '平台选择器返回的路径要填回输入框',
    );
    expect(tester.takeException(), isNull);
  });
}
