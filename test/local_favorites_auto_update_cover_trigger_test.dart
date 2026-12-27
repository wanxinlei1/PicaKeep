/// 124 §124.22 定向回归：「自动更新信息」改由「封面解析不到」触发。
///
/// 守两件事：
/// 1. [WorkCoverBuilder.onCoverUnavailable]：只在**解析完成且无封面**时回调；
///    加载中（waiting）的 null 不算；解析异常（内部转 null）也算；同一次解析只报
///    一次；身份 / 资料版本变化重新解析仍为空会再报；能解析出 provider 时不报。
/// 2. 收藏列表（`ComicsPageView`）：只有封面解析不到（占位）的条目才触发
///    `onComicVisible`（自动更新入队）；封面能解析出的条目不再因「滚到 / 构建」
///    就入队（旧触发在 itemBuilder 里同步调用）。
///
/// 环境照抄 `local_favorite_notify_page_test.dart`：真实 `LocalFavoritesManager`
/// （隔离临时根 + 真实 sqlite）+ 真实 `ComicsPageView`。⚠️ 真实 IO 用
/// `runAsync` + `pump` 交替推进，不用 `pumpAndSettle`（页面有无限转圈动画）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/work_cover.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

const _placeholderKey = ValueKey<String>('cover-trigger-placeholder');
const _providerKey = ValueKey<String>('cover-trigger-provider');

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

Uint8List _pngBytes() =>
    Uint8List.fromList(img.encodePng(img.Image(width: 2, height: 3)));

Widget _coverBuilder({
  required Object identity,
  required Future<ImageProvider<Object>?> Function() resolve,
  VoidCallback? onCoverUnavailable,
}) =>
    MaterialApp(
      home: WorkCoverBuilder(
        identity: identity,
        resolve: resolve,
        onCoverUnavailable: onCoverUnavailable,
        builder: (context, provider) =>
            SizedBox(key: provider == null ? _placeholderKey : _providerKey),
      ),
    );

Future<void> _flush(WidgetTester tester, [int count = 1]) async {
  for (var i = 0; i < count; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _until(
  WidgetTester tester,
  bool Function() ready, {
  required String reason,
  int attempts = 300,
}) async {
  for (var i = 0; i < attempts && !ready(); i++) {
    await _flush(tester);
  }
  expect(ready(), isTrue, reason: reason);
  expect(tester.takeException(), isNull);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = LocalFavoritesManager();
  final originalPaths = PathProviderPlatform.instance;
  final originalSettings = List<String>.of(appdata.settings);
  final originalMode = managedDataSourceMode;
  late Directory workspace;
  late Directory root;
  late File coverFile;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace =
        await Directory.systemTemp.createTemp('favorites-cover-trigger-');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    await ComicSource.init();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(originalMode);
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } on FileSystemException {
      // App 单例仍持有句柄时不强删。
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    appdata.settings[50] = 'en';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '{}';
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    root = await Directory(p.join(
            workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    appdata.settings[22] = p.join(root.path, 'downloads');
    coverFile = File(p.join(root.path, 'cover_ok.png'));
    await coverFile.writeAsBytes(_pngBytes());
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    await LocalFavoriteGroupService.instance.debugReset();
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('t');
  });

  tearDown(() async {
    await LocalFavoriteGroupService.instance.dispose();
    manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    OpenFavoriteComicHelper.feedbackContext = null;
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
  });

  group('WorkCoverBuilder.onCoverUnavailable', () {
    testWidgets('加载中的 null 不算；解析完成仍为空才报一次，多帧/重建不重复',
        (tester) async {
      final gate = Completer<ImageProvider<Object>?>();
      var calls = 0;
      var reads = 0;
      await tester.pumpWidget(_coverBuilder(
        identity: 'cover-a',
        resolve: () {
          reads++;
          return gate.future;
        },
        onCoverUnavailable: () => calls++,
      ));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump(const Duration(milliseconds: 80));
      expect(calls, 0,
          reason: 'future 未完成时 snapshot.data 为 null 只是加载中，不能当「获取不到」');
      expect(reads, 1);

      gate.complete(null);
      await tester.pump();
      await tester.pump();
      expect(calls, 1, reason: '解析完成（done）且没有封面 → 报一次');
      expect(find.byKey(_placeholderKey), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(calls, 1, reason: '同一次解析只报一次，多帧不重复');

      // 父级重建（identity 不变、resolve 换了新闭包）不重新解析，也不再报。
      await tester.pumpWidget(_coverBuilder(
        identity: 'cover-a',
        resolve: () => Future<ImageProvider<Object>?>.value(null),
        onCoverUnavailable: () => calls++,
      ));
      await tester.pump();
      await tester.pump();
      expect(calls, 1, reason: 'identity 不变的重建不重查也不重复报');
      expect(tester.takeException(), isNull);
    });

    testWidgets('解析出 provider → 不报', (tester) async {
      var calls = 0;
      await tester.pumpWidget(_coverBuilder(
        identity: 'cover-b',
        resolve: () async => MemoryImage(Uint8List.fromList(const [1, 2, 3])),
        onCoverUnavailable: () => calls++,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(_providerKey), findsOneWidget);
      expect(calls, 0, reason: '拿到 provider 的条目不报「封面不可用」');
      expect(tester.takeException(), isNull);
    });

    testWidgets('解析异常（内部转成 null）也算获取不到，只报一次', (tester) async {
      var calls = 0;
      await tester.pumpWidget(_coverBuilder(
        identity: 'cover-c',
        resolve: () async => throw StateError('封面不可用'),
        onCoverUnavailable: () => calls++,
      ));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(_placeholderKey), findsOneWidget);
      expect(calls, 1, reason: 'catch 返回 null，同样是「实在获取不到」');
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls, 1);
      expect(tester.takeException(), isNull, reason: '异常由 WorkCoverBuilder 内部吞掉');
    });

    testWidgets('身份/资料变化重新解析：仍为空再报一次；能解析后不再报', (tester) async {
      var calls = 0;
      var reads = 0;
      ImageProvider<Object>? next;
      Future<ImageProvider<Object>?> resolve() async {
        reads++;
        return next;
      }

      await tester.pumpWidget(_coverBuilder(
        identity: 'cover-d1',
        resolve: resolve,
        onCoverUnavailable: () => calls++,
      ));
      await tester.pump();
      await tester.pump();
      expect(calls, 1);
      expect(reads, 1);

      // identity 变化 → 重新解析（仍为空）→ 新一轮再报一次。
      await tester.pumpWidget(_coverBuilder(
        identity: 'cover-d2',
        resolve: resolve,
        onCoverUnavailable: () => calls++,
      ));
      await tester.pump();
      await tester.pump();
      expect(reads, 2, reason: '身份变化必须重查');
      expect(calls, 2, reason: '重新解析仍为空 → 再报一次');

      // 资料版本变化 → 重新解析出封面 → 不再报。
      next = MemoryImage(Uint8List.fromList(const [1, 2, 3]));
      App.localDataVersion.value++;
      await tester.pump();
      await tester.pump();
      expect(reads, 3, reason: '资料版本变化必须重查');
      expect(find.byKey(_providerKey), findsOneWidget);
      expect(calls, 2, reason: '拿到封面后不会再报「获取不到」');

      // 再次资料变化仍为空 → 新一轮再报一次。
      next = null;
      App.localDataVersion.value++;
      await tester.pump();
      await tester.pump();
      expect(reads, 4);
      expect(calls, 3, reason: '新一轮解析仍为空 → 再报一次');
      expect(find.byKey(_placeholderKey), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('收藏列表：封面解析不到才触发自动更新入队', () {
    FavoriteItem item(String target, {String coverPath = ''}) => FavoriteItem(
          target: target,
          name: '条目 $target',
          coverPath: coverPath,
          author: '',
          type: const FavoriteType(9999),
          tags: const <String>[],
        );

    bool tileHasProvider(String target) => find
        .byWidgetPredicate((widget) =>
            widget is DownloadedComicTile &&
            widget.name == '条目 $target' &&
            widget.imageProvider != null)
        .evaluate()
        .isNotEmpty;

    Future<void> pumpPage(WidgetTester tester, List<String> called) async {
      // 不能用 const 空列表：`_loadComics` 会对其 `removeWhere`。
      final selected = <FavoriteItem>[];
      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        theme: ThemeData(colorSchemeSeed: Colors.purple, useMaterial3: true),
        home: Material(
          child: ComicsPageView(
            folder: 't',
            selectedComics: selected,
            onComicVisible: (comic) => called.add(comic.target),
          ),
        ),
      ));
    }

    testWidgets('封面解析不到（占位）→ onComicVisible 被调，同一条只调一次',
        (tester) async {
      // 测试体在 fakeAsync 里：真实 sqlite 写入必须放进 runAsync，否则永不返回。
      await tester.runAsync(() => manager.addComic('t', item('bad')));
      final called = <String>[];
      await pumpPage(tester, called);
      await _until(tester, () => called.contains('bad'),
          reason: '封面解析不到应触发自动更新入队回调');
      await _flush(tester, 15);
      expect(find.text('条目 bad'), findsOneWidget);
      expect(called.where((target) => target == 'bad').length, 1,
          reason: '一次解析只报一次，不因重建重复入队');
      expect(called.toSet(), <String>{'bad'});
      expect(tester.takeException(), isNull);
    });

    testWidgets('封面能正常解析的条目：构建/滚到不再调 onComicVisible', (tester) async {
      await tester.runAsync(() =>
          manager.addComic('t', item('good', coverPath: coverFile.path)));
      final called = <String>[];
      await pumpPage(tester, called);
      await _until(tester, () => tileHasProvider('good'),
          reason: '封面应解析出 provider 并交给卡片（旧触发在这一步之前就已同步入队）');
      expect(called, isEmpty,
          reason: '封面能解析 → 不再因 itemBuilder 构建/滚入视口就自动更新');
      await _flush(tester, 15);
      expect(called, isEmpty, reason: '解析完成且拿到封面后也不报「获取不到」');
      expect(tester.takeException(), isNull);
    });

    testWidgets('同屏混合：只报封面解析不到的条目，可解析条目不报', (tester) async {
      await tester.runAsync(() =>
          manager.addComic('t', item('good', coverPath: coverFile.path)));
      await tester.runAsync(() => manager.addComic('t', item('bad')));
      final called = <String>[];
      await pumpPage(tester, called);
      await _until(tester, () => called.contains('bad') && tileHasProvider('good'),
          reason: '不可解析条目应触发入队；可解析条目应拿到 provider');
      await _flush(tester, 10);
      expect(called, <String>['bad'],
          reason: '只有封面实在获取不到的条目入队；封面可解析的不再自动拉详情');
      expect(tester.takeException(), isNull);
    });
  });
}
