import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/history_cover.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/pages/me_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

const _queuedComic = JmComicInfo(
  id: '999',
  title: '暂停的下载夹具',
  authors: ['作者'],
  description: '',
  likes: 0,
  views: 0,
  comments: 0,
  tags: [],
  works: [],
  actors: [],
  series: {1: '999'},
  epNames: ['第一章'],
  isFavourite: false,
  isLiked: false,
  coverUrl: '',
  relatedComics: [],
);

Finder get _historyCovers => find.byType(HistoryCoverBuilder);

bool _allHistoryImagesVisible() {
  final covers = _historyCovers.evaluate().toList();
  if (covers.length != 2) return false;
  return covers.every((cover) => find
      .descendant(
        of: find.byWidget(cover.widget),
        matching: find.byType(RawImage),
      )
      .evaluate()
      .any((element) => (element.widget as RawImage).image != null));
}

void _expectHistoryImages(WidgetTester tester, String reason) {
  expect(_historyCovers, findsNWidgets(2), reason: reason);
  expect(_allHistoryImagesVisible(), isTrue, reason: reason);
  expect(find.byIcon(Icons.auto_stories), findsNothing, reason: reason);
  expect(tester.takeException(), isNull, reason: reason);
}

Future<void> _waitForInitialImages(WidgetTester tester) async {
  for (var i = 0; i < 120; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    if (_allHistoryImagesVisible()) return;
  }
  fail('真实我页没有显示两条已下载历史的本地封面');
}

Future<void> _checkFollowingFrames(
  WidgetTester tester,
  String reason,
) async {
  // 第一帧覆盖通知同步重建，后续帧覆盖异步解析和图片流换接。
  await tester.pump(const Duration(milliseconds: 16));
  _expectHistoryImages(tester, '$reason：通知后的第一帧');
  for (var i = 0; i < 3; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    _expectHistoryImages(tester, '$reason：后续第 ${i + 1} 帧');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedMode = managedDataSourceMode;
  late Directory workspace;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('me_cover_stability_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(
      dataPathOverride: p.join(workspace.path, 'app'),
      cachePathOverride: p.join(workspace.path, 'cache'),
    );
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    setManagedDataRootOverride(workspace.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[appRuntimeModeSettingIndex] = appRuntimeModeServer;
    appdata.settings[22] = p.join(workspace.path, 'downloads');
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    appdata.settings[50] = 'zh';
    await Directory(appdata.settings[22]).create(recursive: true);
    final db = sqlite3.open(p.join(appdata.settings[22], 'download.db'));
    try {
      db.execute('CREATE TABLE download(id TEXT PRIMARY KEY,title TEXT,'
          'subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
      for (final id in ['123', '456']) {
        final directory = await Directory(p.join(appdata.settings[22], 'jm$id'))
            .create(recursive: true);
        await File(p.join(directory.path, 'cover.png')).writeAsBytes(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
          ),
        );
        db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
          'jm$id',
          '本地漫画$id',
          '作者',
          1710000000000,
          'jm$id',
          1.0,
          jsonEncode({
            'comicId': id,
            'name': '本地漫画$id',
            'author': '作者',
            'cover': '',
            'downloadedChapters': [0],
            'epNames': ['第一章'],
          }),
        ]);
      }
    } finally {
      db.dispose();
    }
    await LocalLibraryManager().refresh();
    await HistoryManager().init();
    for (final id in ['123', '456']) {
      await HistoryManager().addHistory(History(
        HistoryType.jmComic,
        DateTime(2026, 11, 5).add(Duration(seconds: int.parse(id))),
        '本地漫画$id',
        '作者',
        '',
        0,
        0,
        id,
      ));
    }
    // 暂停队列后通过真实入队接口添加任务，全程不启动下载网络请求。
    final manager = OnlineDownloadManager.instance;
    manager.pauseAll();
    final result = await manager.enqueueJm(_queuedComic);
    expect(result.error, isFalse);
    expect(manager.tasks.single.paused, isTrue);
  });

  tearDownAll(() async {
    final manager = OnlineDownloadManager.instance;
    manager.pauseAll();
    await manager.persistQueue();
    HistoryManager().dispose();
    downloadManager.dispose();
    await closeCoverLifecycleFixture();
    LocalTrashStore.instance.dispose();
    ImageDiskQuota.overrideForTesting = savedQuota;
    PathProviderPlatform.instance = savedPaths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    await workspace.delete(recursive: true);
  });

  testWidgets('下载进度和本地资料连续更新时我页历史封面逐帧保留，队列计数仍更新', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: MePage()),
    ));
    await _waitForInitialImages(tester);
    _expectHistoryImages(tester, '首次真实本地图片加载完成');
    expect(find.text('1 个任务进行中'), findsOneWidget);

    final manager = OnlineDownloadManager.instance;
    final task = manager.tasks.single;
    for (var i = 0; i < 24; i++) {
      task.currentPage = i;
      manager.version.value++;
      await _checkFollowingFrames(tester, '下载进度第 ${i + 1} 次更新');
    }

    task.completed = true;
    manager.version.value++;
    await _checkFollowingFrames(tester, '任务结束');
    expect(find.text('暂无下载任务'), findsOneWidget);
    expect(find.text('1 个任务进行中'), findsNothing);

    task.completed = false;
    manager.version.value++;
    await _checkFollowingFrames(tester, '重新出现待处理任务');
    expect(find.text('1 个任务进行中'), findsOneWidget);

    for (var i = 0; i < 8; i++) {
      App.notifyLocalDataChanged();
      await _checkFollowingFrames(tester, '本地资料第 ${i + 1} 次失效');
    }

    // 连续通知停止后，各延迟计数加载也会触发父级重建。
    for (var i = 0; i < 70; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      _expectHistoryImages(tester, '延迟加载第 ${i + 1} 帧');
    }
    expect(find.text('历史记录(2)'), findsOneWidget);
    expect(find.text('共 2 部漫画'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
