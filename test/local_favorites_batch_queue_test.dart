/// 53 号计划 C1/D3 本地收藏页接入「操作任务队列」的页面级验收。
///
/// 覆盖：
/// 1. 准备失败 → 常驻通知，胶囊内无按钮；
/// 2. 准备完成 → 完成通知出现、2s + 240ms 后自动消失；
/// 3. 点击通知 → 轻提示 + 定位到屏外条目 + 呼吸闪烁（GlobalKey 真挂进 item）；
/// 4. 取消选中清理通知、重新选中重新获取；
/// 5. 宿主位置：胶囊底边与底部导航栏顶边间距 ≥12dp（无底栏页 = 安全区 + 24）；
/// 6. 导出清单前置：等待→完成（进入导出字段页）。
///
/// 说明：本地收藏页没有 Scaffold（宿主是收藏 tab 里的内容区），本文件给页面包
/// 一个带 `bottomNavigationBar` 的 Scaffold 模拟真实宿主；页面自身多选栏在顶部。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/download_export/download_export_page.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// Picacg 受控详情：让本地收藏的「获取作品信息」准备成功（两个章节）。
class _PicacgAdapter implements HttpClientAdapter {
  _PicacgAdapter(this.comicId);

  final String comicId;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    final path = options.uri.path;
    late final Object body;
    late final int status;
    if (path == '/comics/$comicId') {
      status = 200;
      body = {
        'data': {
          'comic': {
            '_id': comicId,
            'title': '批量选章作品',
            'epsCount': 2,
            'pagesCount': 0,
            'thumb': <String, String>{},
          },
        },
      };
    } else if (path == '/comics/$comicId/eps') {
      status = 200;
      body = {
        'data': {
          'eps': {
            'pages': 1,
            'docs': [
              {'title': '第一章'},
              {'title': '第二章'},
            ],
          },
        },
      };
    } else if (path == '/comics/$comicId/recommendation') {
      status = 200;
      body = {
        'data': {'comics': <Object>[]},
      };
    } else {
      status = 404;
      body = {'error': 'fixture endpoint not found'};
    }
    return ResponseBody.fromString(jsonEncode(body), status, headers: {
      'content-type': ['application/json'],
    });
  }

  @override
  void close({bool force = false}) {}
}

FavoriteItem _item(String target, {FavoriteType? type}) => FavoriteItem(
      target: target,
      name: '收藏条目 $target',
      coverPath: '',
      author: '',
      type: type ?? const FavoriteType(9999),
      tags: const <String>[],
    );

Future<void> _flush(WidgetTester tester, [int count = 1]) async {
  for (var i = 0; i < count; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _until(
    WidgetTester tester, bool Function() ready, String reason) async {
  for (var i = 0; i < 350 && !ready(); i++) {
    await _flush(tester);
  }
  expect(ready(), isTrue, reason: reason);
}

/// 当前队列模型（页面持有，测试通过胶囊快照读取）。
List<OperationQueueTask> _queueTasks(WidgetTester tester) {
  final capsules = find.byType(OperationQueueCapsule);
  if (capsules.evaluate().isEmpty) return const <OperationQueueTask>[];
  return tester.widget<OperationQueueCapsule>(capsules.first).tasks;
}

bool _hasTask(WidgetTester tester, OperationQueueStatus status) =>
    _queueTasks(tester).any((task) => task.status == status);

Finder _highlightSurface() =>
    find.byKey(const ValueKey('operation-queue-highlight-surface'));

Future<void> _pumpPage(
  WidgetTester tester,
  List<FavoriteItem> selected, {
  double width = 430,
  double height = 900,
}) async {
  tester.view.physicalSize = ui.Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: ComicsPageView(folder: 't', selectedComics: selected),
      bottomNavigationBar: const SizedBox(
        key: ValueKey('fixture-bottom-navigation-bar'),
        height: 56,
        child: ColoredBox(color: Colors.black12),
      ),
    ),
  ));
  await tester.pump();
}

Future<void> _drainPage(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 4));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
    );
  }

  final manager = LocalFavoritesManager();
  final oldPaths = PathProviderPlatform.instance;
  late Directory workspace;
  late Directory root;
  late Directory downloadRoot;
  late List<String> settings;

  setUpAll(() async {
    workspace =
        await Directory.systemTemp.createTemp('pk_local_queue_workspace_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    await ComicSource.init();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = oldPaths;
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } on FileSystemException {
      // ignore: avoid_print
      print('[local-queue] workspace 仍被 App 单例占用，跳过删除：${workspace.path}');
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    settings = List<String>.of(appdata.settings);
    // 57 计划：页面测试显式打开计数行 / 单条文案（出厂默认关），保持既有文案断言。
    appdata.settings[227] = '1';
    appdata.settings[228] = '1';
    // 固定英文，避免标签翻译的额外异步与文本差异。
    appdata.settings[50] = 'en';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '{}';
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    // 本文件用 picacg 收藏做批量下载投影；R18 可见性开关默认关闭时，内置
    // picacg 会被判为「R18 开关未打开」而不可用（候选链会改试 JS 源），
    // 与「操作队列投影」这个被测对象无关。显式打开可见性保持用例语义。
    appdata.settings[comicSourceSettingsIndex] =
        (ComicSourceSettings.fromSettings(appdata.settings)
              ..r18SourcesVisible = true)
            .encode();
    root = await Directory(p.join(
            workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    downloadRoot = await Directory(p.join(workspace.path, 'dl')).create();
    appdata.settings[22] = downloadRoot.path;
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    await LocalFavoriteGroupService.instance.debugReset();
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('t');
  });

  tearDown(() async {
    PicacgNetwork().dioFactoryOverride = null;
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
        .exists()) {
      await closeCoverLifecycleFixture();
    }
    setManagedDataRootOverride(null);
    appdata.settings
      ..clear()
      ..addAll(settings);
    if (await root.exists()) await root.delete(recursive: true);
  });

  testWidgets('准备失败：通知常驻，胶囊内无按钮', (tester) async {
    await tester.runAsync(() => manager.addComic('t', _item('bad-1')));
    final selected = <FavoriteItem>[];
    await _pumpPage(tester, selected);
    await _until(tester, () => find.text('收藏条目 bad-1').evaluate().isNotEmpty,
        '本地收藏应显示条目');

    await tester.longPress(find.text('收藏条目 bad-1'));
    await tester.pump();
    await _until(tester, () => _hasTask(tester, OperationQueueStatus.failed),
        '准备失败应投影为常驻失败通知');

    expect(find.byType(OperationQueueCapsule), findsOneWidget);
    for (final buttonType in <Type>[
      TextButton,
      IconButton,
      FilledButton,
      ElevatedButton,
    ]) {
      expect(
        find.descendant(
          of: find.byType(OperationQueueCapsule),
          matching: find.byType(buttonType),
        ),
        findsNothing,
        reason: '失败项没有重试/关闭按钮（重试 = 取消选中再重选）',
      );
    }
    await tester.pump(const Duration(seconds: 30));
    expect(find.byType(OperationQueueCapsule), findsOneWidget,
        reason: '失败项不自动消失');
    await _drainPage(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('准备完成：完成通知出现，2s 后自动消失', (tester) async {
    const comicId = 'local-queue-ready-fixture';
    final comic = _item(comicId, type: FavoriteType.picacg);
    await tester.runAsync(() => manager.addComic('t', comic));

    final source = ComicSource.require('picacg');
    final oldToken = source.data['token'];
    final oldSettings = List<String>.of(appdata.settings);
    final sourceSettings = ComicSourceSettings.fromSettings(appdata.settings)
      ..enabled['picacg'] = true;
    sourceSettings.writeTo(appdata.settings);
    source.data['token'] = 'fixture-token';
    PicacgNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = _PicacgAdapter(comicId);

    try {
      final selected = <FavoriteItem>[];
      await _pumpPage(tester, selected);
      await _until(
          tester,
          () => find.text('收藏条目 $comicId').evaluate().isNotEmpty,
          'Picacg 收藏应显示在本地列表');

      await tester.longPress(find.text('收藏条目 $comicId'));
      await tester.pump();
      await _until(tester, () => _hasTask(tester, OperationQueueStatus.completed),
          '准备成功应投影为完成通知');

      expect(find.byKey(const ValueKey('operation-queue-single-text')),
          findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1600));
      expect(find.byType(OperationQueueCapsule), findsOneWidget,
          reason: '完成项在 2s 保留期内仍可见');
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(OperationQueueCapsule), findsNothing,
          reason: '完成项 2s + 240ms 退场后自动消失');
      await _drainPage(tester);
    } finally {
      source.data.remove('token');
      if (oldToken != null) source.data['token'] = oldToken;
      appdata.settings
        ..clear()
        ..addAll(oldSettings);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击失败通知：轻提示 + 定位屏外条目 + 呼吸闪烁', (tester) async {
    final items = [for (var i = 0; i < 24; i++) _item('item-$i')];
    await tester.runAsync(() => manager.addComicsToFolders(['t'], items));
    final selected = <FavoriteItem>[];
    await _pumpPage(tester, selected);
    await _until(tester,
        () => find.text('收藏条目 item-0').evaluate().isNotEmpty, '本地收藏列表应渲染');

    final scrollable = tester.state<ScrollableState>(find.descendant(
      of: find.byType(GridView),
      matching: find.byType(Scrollable),
    ));
    // 滚到第 21 项附近并选中（模拟多选时翻到很远的位置）。
    scrollable.position.jumpTo(20 * 164.0);
    await tester.pump();
    await _until(tester,
        () => find.text('收藏条目 item-20').evaluate().isNotEmpty, '第 21 项应已构建');
    await tester.longPress(find.text('收藏条目 item-20'));
    await tester.pump();
    await _until(tester, () => _hasTask(tester, OperationQueueStatus.failed),
        '第 21 项准备失败应出现常驻通知');

    // 回到顶部，目标变回屏外；点击通知应定位回去并闪烁。
    scrollable.position.jumpTo(0);
    await tester.pump();
    expect(find.byKey(const ValueKey('9999_item-20')), findsNothing,
        reason: '回到顶部后目标应在懒加载窗口之外');
    await tester.tap(find.byType(OperationQueueCapsule));
    await tester.pump();
    expect(find.byKey(const ValueKey('operation-queue-light-toast-text')),
        findsOneWidget, reason: '点击通知先弹轻提示');

    var sawFlash = false;
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (_highlightSurface().evaluate().isNotEmpty) sawFlash = true;
    }
    expect(sawFlash, isTrue, reason: '定位完成后目标必须呼吸闪烁两下');

    final target = find.byWidgetPredicate((widget) =>
        widget is OperationQueueItemHighlight &&
        widget.targetKey == '9999:item-20');
    expect(target, findsOneWidget,
        reason: 'GlobalKey 必须真正挂进 item 树（M3），target 应已构建');
    expect(tester.element(target), isNotNull);
    final itemRect = tester.getRect(find.byKey(const ValueKey('9999_item-20')));
    final viewportRect = tester.getRect(find.byType(GridView));
    expect(itemRect.top, greaterThanOrEqualTo(viewportRect.top));
    expect(itemRect.bottom, lessThanOrEqualTo(viewportRect.bottom),
        reason: '目标条目必须落在视口内');
    await _drainPage(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消选中清理通知，重新选中重新获取', (tester) async {
    await tester.runAsync(() => manager.addComic('t', _item('retry-1')));
    final selected = <FavoriteItem>[];
    await _pumpPage(tester, selected);
    await _until(
        tester,
        () => find.text('收藏条目 retry-1').evaluate().isNotEmpty,
        '本地收藏应显示条目');

    await tester.longPress(find.text('收藏条目 retry-1'));
    await tester.pump();
    await _until(tester, () => _hasTask(tester, OperationQueueStatus.failed),
        '首次选中应出现失败通知');

    // 反选：通知随 key 从会话消失而退场。
    await tester.tap(find.byKey(const ValueKey('9999_retry-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OperationQueueCapsule), findsNothing,
        reason: '取消选中后对应通知必须清理（含失败项）');

    // 重新选中 = 重试：同一 key 重新走 select()，出现新的失败通知。
    await tester.longPress(find.text('收藏条目 retry-1'));
    await tester.pump();
    await _until(tester, () => _hasTask(tester, OperationQueueStatus.failed),
        '重新选中应重新获取并再次出现失败通知');
    await _drainPage(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('胶囊底边与底部导航栏顶边间距 ≥12dp', (tester) async {
    await tester.runAsync(() => manager.addComic('t', _item('gap-1')));
    final selected = <FavoriteItem>[];
    await _pumpPage(tester, selected);
    await _until(tester, () => find.text('收藏条目 gap-1').evaluate().isNotEmpty,
        '本地收藏应显示条目');

    await tester.longPress(find.text('收藏条目 gap-1'));
    await tester.pump();
    await _until(tester, () => _hasTask(tester, OperationQueueStatus.failed),
        '失败通知应出现');

    final capsuleRect = tester
        .getRect(find.byKey(const ValueKey('operation-queue-capsule-surface')));
    final barRect = tester
        .getRect(find.byKey(const ValueKey('fixture-bottom-navigation-bar')));
    final gap = barRect.top - capsuleRect.bottom;
    expect(gap, greaterThanOrEqualTo(12),
        reason: '通知不得遮挡页面底部栏（位置规则：安全区 + 24dp）');
    expect(gap, lessThanOrEqualTo(32),
        reason: '无底栏页按安全区 + 24dp 定位，不应被推到半屏高');
    await _drainPage(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导出清单前置：完成通知后进入字段配置页', (tester) async {
    const comicId = 'local-queue-export-fixture';
    final comic = _item(comicId, type: FavoriteType.picacg);
    await tester.runAsync(() => manager.addComic('t', comic));

    final source = ComicSource.require('picacg');
    final oldToken = source.data['token'];
    final oldSettings = List<String>.of(appdata.settings);
    final sourceSettings = ComicSourceSettings.fromSettings(appdata.settings)
      ..enabled['picacg'] = true;
    sourceSettings.writeTo(appdata.settings);
    source.data['token'] = 'fixture-token';
    PicacgNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = _PicacgAdapter(comicId);

    try {
      final selected = <FavoriteItem>[];
      await _pumpPage(tester, selected);
      await _until(
          tester,
          () => find.text('收藏条目 $comicId').evaluate().isNotEmpty,
          'Picacg 收藏应显示在本地列表');
      await tester.longPress(find.text('收藏条目 $comicId'));
      await tester.pump();
      await _until(tester, () => _hasTask(tester, OperationQueueStatus.completed),
          '准备完成后导出入口才可用');
      // 等准备阶段完成通知退场，避免与导出完成通知混在一起。
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(OperationQueueCapsule), findsNothing);

      // 「更多操作」→「导出清单」。
      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();
      await tester.tap(find.text('导出清单'));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 20));
        if (find
            .byType(DownloadExportFieldConfigPage, skipOffstage: false)
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
      expect(
        find.text('导出清单已准备', skipOffstage: false),
        findsOneWidget,
        reason: '进入导出字段页前必须先完成「导出清单已准备」通知',
      );
      expect(
        find.byType(DownloadExportFieldConfigPage, skipOffstage: false),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('导出清单已准备', skipOffstage: false), findsNothing,
          reason: '完成通知 2s + 240ms 后退场');
      await _drainPage(tester);
    } finally {
      source.data.remove('token');
      if (oldToken != null) source.data['token'] = oldToken;
      appdata.settings
        ..clear()
        ..addAll(oldSettings);
    }
    expect(tester.takeException(), isNull);
  });
}
