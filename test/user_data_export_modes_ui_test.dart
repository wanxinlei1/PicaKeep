/// `_UserDataTransferTiles` 的两个导出入口（Android）与导入入口文案。
///
/// 用户诉求是“导出要能选保存位置”，并明确 Android 上**两个入口并存**：
/// 应用内目录选择器（需存储权限）+ 系统「保存到…」（SAF，不需要权限），
/// 且**不保留分享入口**。这里按平台注入点渲染真实 tile 并断言按钮集合，
/// 防止以后有人把某个入口删了/把分享加回来。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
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

void main() {
  late Directory workspace;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace = await Directory.systemTemp.createTemp('picakeep_userdata_ui_');
    PathProviderPlatform.instance = _Paths(workspace);
    await App.init(
      dataPathOverride: p.join(workspace.path, 'data'),
      cachePathOverride: p.join(workspace.path, 'cache'),
    );
  });

  tearDownAll(() async {
    if (workspace.existsSync()) {
      await workspace.delete(recursive: true);
    }
  });

  setUp(() {
    UserDataTransferPlatformOverride.reset();
    UserDataImportBrowserOpenerOverride.reset();
    UserDataExportBrowserOpenerOverride.reset();
  });
  tearDown(() {
    UserDataTransferPlatformOverride.reset();
    UserDataImportBrowserOpenerOverride.reset();
    UserDataExportBrowserOpenerOverride.reset();
  });

  Future<void> pumpTiles(WidgetTester tester) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: buildUserDataTransferTilesForTest(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('Android：两个导出入口并存，且没有分享入口', (tester) async {
    UserDataTransferPlatformOverride.android = true;
    UserDataTransferPlatformOverride.desktop = false;
    await pumpTiles(tester);

    expect(find.text('选择位置导出'), findsOneWidget);
    expect(find.text('系统保存…'), findsOneWidget);
    expect(find.text('分享'), findsNothing);
  });

  testWidgets('桌面：只有一个「保存到…」', (tester) async {
    UserDataTransferPlatformOverride.android = false;
    UserDataTransferPlatformOverride.desktop = true;
    await pumpTiles(tester);

    expect(find.text('保存到…'), findsOneWidget);
    expect(find.text('选择位置导出'), findsNothing);
    expect(find.text('系统保存…'), findsNothing);
  });

  testWidgets('其它平台：保留分享兜底', (tester) async {
    UserDataTransferPlatformOverride.android = false;
    UserDataTransferPlatformOverride.desktop = false;
    await pumpTiles(tester);

    expect(find.text('分享'), findsOneWidget);
  });

  testWidgets('Android：导入入口说明走应用内 .picadata 选择', (tester) async {
    UserDataTransferPlatformOverride.android = true;
    UserDataTransferPlatformOverride.desktop = false;
    await pumpTiles(tester);

    expect(find.textContaining('.picadata'), findsWidgets);
  });

  testWidgets('导出按钮点击会先弹确认框（不会静默开始导出）', (tester) async {
    UserDataTransferPlatformOverride.android = true;
    UserDataTransferPlatformOverride.desktop = false;
    await pumpTiles(tester);

    await tester.tap(find.text('系统保存…'));
    await tester.pumpAndSettle();
    // 列表项的标题和确认框的标题都叫「导出用户数据」：用对话框专属的正文
    // 断言确认框真的出现（不静默开始导出）。
    expect(find.textContaining('不含已下载的漫画'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('导出'), findsOneWidget);
  });

  testWidgets('Android：导入选择器从存储根开始，不读上次导入目录', (tester) async {
    UserDataTransferPlatformOverride.android = true;
    UserDataTransferPlatformOverride.desktop = false;
    // 模拟旧版本已写入的 Download 记忆。**不设这条会假绿**：桌面宿主上
    // `/storage/emulated/0/Download` 不存在，旧代码也会回根。
    SharedPreferences.setMockInitialValues(<String, Object>{
      'user_data_import_directory': '/storage/emulated/0/Download',
    });

    final calls = <({
      String title,
      DirectoryBrowserPurpose purpose,
      List<String>? fileExtensions,
      String? initialPath,
    })>[];
    UserDataImportBrowserOpenerOverride.opener = (
      BuildContext context, {
      required String title,
      required DirectoryBrowserPurpose purpose,
      List<String>? fileExtensions,
      String? initialPath,
    }) async {
      calls.add((
        title: title,
        purpose: purpose,
        fileExtensions: fileExtensions,
        initialPath: initialPath,
      ));
      return null;
    };

    await pumpTiles(tester);

    await tester.tap(find.text('导入用户数据'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择文件'));
    await tester.pumpAndSettle();

    // 调用真的经过注入点（没接上时顶层函数在桌面直接返回 null，calls == 0）。
    expect(calls, hasLength(1));
    final call = calls.single;
    // 核心：导入不传初始目录 ⇒ 浏览器用自己的共享存储根（A5）。
    expect(call.initialPath, isNull,
        reason: '导入不得传上次目录/Download；空初值让浏览器落共享存储根');
    expect(call.purpose, DirectoryBrowserPurpose.pickFile);
    // 支持两种包：原项目/本应用互通的 `.picadata` 与 venera 导出的 `.venera`。
    expect(call.fileExtensions, <String>['picadata', 'venera']);
    expect(call.title, contains('.picadata'));
  });

  testWidgets('Android：首次导出（无记忆）选择器初值为 null（落共享存储根）', (tester) async {
    UserDataTransferPlatformOverride.android = true;
    UserDataTransferPlatformOverride.desktop = false;
    // 不预置 user_data_export_directory：必须验证「无记忆 → null」。
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final calls = <({
      String title,
      DirectoryBrowserPurpose purpose,
      String? initialPath,
    })>[];
    UserDataExportBrowserOpenerOverride.opener = (
      BuildContext context, {
      required String title,
      required DirectoryBrowserPurpose purpose,
      String? initialPath,
    }) async {
      calls.add((title: title, purpose: purpose, initialPath: initialPath));
      return null;
    };

    await pumpTiles(tester);

    await tester.tap(find.text('选择位置导出'));
    await tester.pumpAndSettle();
    expect(find.textContaining('不含已下载的漫画'), findsOneWidget,
        reason: '点击「选择位置导出」应先弹导出确认框');
    // 旧代码会在无记忆时探测 `<共享根>/Download` 是否存在（真实文件 IO），
    // widget 测试的 fake async 不会自动推进这类 IO；先等确认框收起，再用
    // runAsync 给真实 IO 让出事件循环，然后回来把 continuation 跑完。
    await tester.tap(find.text('导出'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();

    // 没接上注入点时桌面顶层函数直接返回 null，calls == 0。
    expect(calls, hasLength(1));
    final call = calls.single;
    // 核心：无记忆 ⇒ initialPath == null，浏览器落共享存储根（不是 Download）。
    expect(call.initialPath, isNull,
        reason: '首次导出不得回退 Download；空初值让浏览器落共享存储根');
    expect(call.purpose, DirectoryBrowserPurpose.downloadDestination);
    expect(call.title, contains('导出'));
  });

  testWidgets('Android：有导出记忆时按记忆目录打开', (tester) async {
    UserDataTransferPlatformOverride.android = true;
    UserDataTransferPlatformOverride.desktop = false;
    // 必须真正预置记忆键，否则「记忆读丢了」也会因 null 而假绿。
    SharedPreferences.setMockInitialValues(<String, Object>{
      'user_data_export_directory': '/storage/emulated/0/Download',
    });

    final calls = <({
      String title,
      DirectoryBrowserPurpose purpose,
      String? initialPath,
    })>[];
    UserDataExportBrowserOpenerOverride.opener = (
      BuildContext context, {
      required String title,
      required DirectoryBrowserPurpose purpose,
      String? initialPath,
    }) async {
      calls.add((title: title, purpose: purpose, initialPath: initialPath));
      return null;
    };

    await pumpTiles(tester);

    await tester.tap(find.text('选择位置导出'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导出'));
    await tester.pumpAndSettle();

    expect(calls, hasLength(1));
    expect(calls.single.initialPath, '/storage/emulated/0/Download',
        reason: '导出保留上次目录记忆（方案 B）');
  });
}