/// 下载目录保存链路的 `.nomedia` 写入（71 号计划 §6.5 / §6.7 N 组）。
///
/// 覆盖点：
/// - N1：保存一个**不存在的目录**时，既有可写探针负责建目录，且保存后
///   `.nomedia` 被写入、`settings[22]` 已更新；
/// - N1b：`DownloadMediaVisibility.ensureRoot` 的「不存在则递归创建」语义
///   （它不再是本计划的建目录路径，只保留为工具函数）；
/// - N2：默认关闭时 `applyRoot` 写出 `.nomedia`；
/// - N3：目标目录已有 `.nomedia` 时不重复写、不报错；
/// - N4：可写校验失败时 `applyDownloadRootFromGuide`（公开包装，内部就是
///   `_activateDownloadRoot`）返回 false、`settings[22]` 不变、目录与标记都不产生；
/// - N5：`download_root_media_visible = true` 时 `applyRoot` 走 `showRoot`，
///   不写 `.nomedia`。
///
/// 说明：宿主 Windows 测试里 `ensureWritableDownloadDestination` 对非 Android
/// 直接放行（不建目录），所以 N1 通过 `debugPersistDownloadRootForTest` 的
/// `isAndroid: true` 覆盖真实 Android 门禁 / 建目录分支；它跑的是
/// `_activateDownloadRoot` 抽出的持久化阶段（校验 → `.nomedia` → 写设置在
/// 同一个函数里），只是跳过「重开活动库」—— 宿主测试不需要 sqlite，也避免把
/// 全局下载库拖进单测。N4 的失败发生在进入平台门禁之前，因此可以直接走公开
/// 包装函数验证 `_activateDownloadRoot` 的返回值。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;
  late String savedDownloadDir;

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List.of(appdata.settings);
    workspace = await Directory.systemTemp.createTemp('pk71_nomedia_');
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
    debugResetDownloadMediaVisibility();
    debugForceDownloadRootUnwritable = false;
    savedDownloadDir = appdata.settings[22];
    appdata.settings[22] = '';
  });

  tearDown(() {
    debugForceDownloadRootUnwritable = false;
    debugResetDownloadMediaVisibility();
    appdata.settings[22] = savedDownloadDir;
  });

  File marker(String root) => File(p.join(root, kNoMediaFileName));

  /// 挂一个最小页面拿到真实 `BuildContext`（持久化失败提示会查 Scaffold）。
  Future<BuildContext> pumpContext(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (scaffoldContext) {
              context = scaffoldContext;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    return context;
  }

  testWidgets('N1 保存不存在的目录：目录被创建 + .nomedia 写入 + settings[22] 已写',
      (tester) async {
    final context = await pumpContext(tester);
    final target = p.join(workspace.path, 'n1', 'download');
    expect(Directory(target).existsSync(), isFalse, reason: '前置：目录还不存在');

    final previous = await tester.runAsync(
      () => debugPersistDownloadRootForTest(
        context,
        target,
        isAndroid: true,
      ),
    );

    expect(previous, '');
    expect(Directory(target).existsSync(), isTrue,
        reason: '既有可写探针的 create(recursive: true) 负责建目录');
    expect(marker(target).existsSync(), isTrue,
        reason: '保存下载目录后必须补写 .nomedia（相册隔离）');
    expect(appdata.settings[22], target, reason: '设置槽 22 应指向新目录');
  });

  test('N1b ensureRoot：目录不存在时递归创建，存在时也返回 true', () async {
    final root = p.join(workspace.path, 'n1b', 'nested', 'download');
    expect(Directory(root).existsSync(), isFalse);

    expect(await DownloadMediaVisibility.instance.ensureRoot(root), isTrue);
    expect(Directory(root).existsSync(), isTrue);

    // 已存在再调一次：幂等。
    expect(await DownloadMediaVisibility.instance.ensureRoot(root), isTrue);
  });

  test('N2 默认关闭：applyRoot 写出 .nomedia', () async {
    final root = Directory(p.join(workspace.path, 'n2'))
      ..createSync(recursive: true);

    await DownloadMediaVisibility.instance.load();
    expect(DownloadMediaVisibility.instance.visible, isFalse,
        reason: 'download_root_media_visible 默认 false');
    expect(await DownloadMediaVisibility.instance.applyRoot(root.path), isTrue);
    expect(marker(root.path).existsSync(), isTrue);
  });

  test('N3 已有 .nomedia：不重复写、不报错', () async {
    final root = Directory(p.join(workspace.path, 'n3'))
      ..createSync(recursive: true);
    // 写入哨兵内容：如果被重写，内容会变成空串（hideRoot 写的是空文件）。
    final sentinel = marker(root.path)..writeAsStringSync('keep');

    await DownloadMediaVisibility.instance.load();
    expect(await DownloadMediaVisibility.instance.applyRoot(root.path), isTrue);
    expect(sentinel.existsSync(), isTrue);
    expect(sentinel.readAsStringSync(), 'keep',
        reason: '已存在标记时应直接跳过，不得重写（重写会清空内容）');
  });

  testWidgets('N4 可写校验失败：applyDownloadRootFromGuide 返回 false，settings 与 .nomedia 都不变',
      (tester) async {
    final context = await pumpContext(tester);
    final previousRoot = p.join(workspace.path, 'n4_previous');
    appdata.settings[22] = previousRoot;
    final target = p.join(workspace.path, 'n4', 'blocked');

    debugForceDownloadRootUnwritable = true;
    final applied = await tester.runAsync(
      () => applyDownloadRootFromGuide(context, target),
    );

    expect(applied, isFalse,
        reason: '_activateDownloadRoot 必须把可写校验失败上抛为 false');
    expect(appdata.settings[22], previousRoot);
    expect(Directory(target).existsSync(), isFalse,
        reason: '校验未通过不得创建目录');
    expect(marker(target).existsSync(), isFalse,
        reason: '校验未通过不得写 .nomedia');
  });

  test('N5 允许相册可见：applyRoot 走 showRoot，不写 .nomedia', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      kDownloadRootMediaVisiblePrefsKey: true,
    });
    debugResetDownloadMediaVisibility();
    final root = Directory(p.join(workspace.path, 'n5'))
      ..createSync(recursive: true);

    await DownloadMediaVisibility.instance.load();
    expect(DownloadMediaVisibility.instance.visible, isTrue);

    expect(await DownloadMediaVisibility.instance.applyRoot(root.path), isTrue);
    expect(marker(root.path).existsSync(), isFalse,
        reason: '允许相册可见时不应留下隔离标记');
  });
}
