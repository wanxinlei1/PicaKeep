import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/archive/archive_password_store.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/pages/download_page.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';

import 'support/cover_lifecycle_fixture.dart';

/// 模拟扫描结果。未加密的压缩包也会被标记为密码匹配。
class _Archive extends LocalLibraryComicItem {
  _Archive(String path, {required this.archiveEncrypted})
      : super(
          itemId: 'local_archive::$path',
          originalId: path,
          type: DownloadType.favorite,
          name: '测试图集',
          subTitle: '',
          tags: const [],
          sourceDisplayName: archiveEncrypted ? '加密压缩包' : '压缩包',
          fileSystemPath: path,
          episodeFiles: const {},
          downloadedEps: const [0],
          eps: const ['第 1 章'],
          localCoverPath: null,
          localStorageExists: true,
          canDelete: false,
          aliases: const [],
        );

  @override
  final bool archiveEncrypted;

  @override
  bool get archivePasswordMatched =>
      !archiveEncrypted || super.archivePasswordMatched;
}

Future<void> _showDetail(WidgetTester tester, _Archive item) async {
  await tester.pumpWidget(MaterialApp(
    home: LocalComicDetailPage(
      comic: item,
      debugLocalItems: const [],
      debugFavoriteTagsLoader: (_) async => const [],
    ),
  ));
  await tester.pump();
  expect(find.text('从头开始'), findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = ArchivePasswordStore.instance;
  late Directory workspace;
  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('archive-action-');
    await App.init(
      dataPathOverride: workspace.path,
      cachePathOverride: workspace.path,
    );
  });
  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    await workspace.delete(recursive: true);
  });

  testWidgets('未加密包可直接打开，详情页不显示忘记密码', (tester) async {
    final item = _Archive('plain.zip', archiveEncrypted: false);
    expect(item.archivePasswordMatched, isTrue);
    await _showDetail(tester, item);
    expect(find.text('忘记密码'), findsNothing);
  });

  testWidgets('详情页仅在确认后忘记密码并锁定压缩包', (tester) async {
    final item = _Archive('protected.cbz', archiveEncrypted: true);
    expect(item.canForgetArchivePassword, isFalse);
    item.markArchiveUnlocked('test');
    addTearDown(() => store.forget(item.originalId));
    await _showDetail(tester, item);
    await tester.tap(find.text('忘记密码'));
    await tester.pumpAndSettle();
    expect(find.text('确定忘记密码吗？'), findsOneWidget);
    expect(find.textContaining('压缩包会重新锁定'), findsOneWidget);
    expect(find.textContaining('重新输入密码'), findsOneWidget);
    expect(item.archivePasswordMatched, isTrue);
    expect(store.getSessionPassword(item.originalId), 'test');

    await tester.tap(find.text('确认忘记'));
    await tester.pumpAndSettle();
    expect(store.getSessionPassword(item.originalId), isNull);
    expect(item.archivePasswordMatched, isFalse);
    expect(find.text('忘记密码'), findsNothing);
  });

  testWidgets('详情页取消或点击弹窗外部时保留解锁状态', (tester) async {
    final item = _Archive('cancel.zip', archiveEncrypted: true)
      ..markArchiveUnlocked('test');
    addTearDown(() => store.forget(item.originalId));
    await _showDetail(tester, item);
    for (final tapOutside in [false, true]) {
      await tester.tap(find.text('忘记密码'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      if (tapOutside) {
        await tester.tapAt(const Offset(10, 10));
      } else {
        await tester.tap(find.text('取消'));
      }
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('忘记密码'), findsOneWidget);
      expect(store.getSessionPassword(item.originalId), 'test');
      expect(item.archivePasswordMatched, isTrue);
    }
  });

  testWidgets('同路径曾记住密码时，未加密包的下载信息仍隐藏按钮', (tester) async {
    final item = _Archive('replaced.zip', archiveEncrypted: false);
    store.setSessionPassword(item.originalId, 'test');
    addTearDown(() => store.forget(item.originalId));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: DownloadedComicInfoView(item, null)),
    ));
    await tester.pump();
    expect(find.text(item.name), findsOneWidget);
    expect(find.byIcon(Icons.lock_reset), findsNothing);
  });

  testWidgets('下载信息弹窗按返回保留密码，再次打开并确认后才锁定', (tester) async {
    final item = _Archive('remembered.zip', archiveEncrypted: true)
      ..markArchiveUnlocked('test');
    addTearDown(() => store.forget(item.originalId));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: DownloadedComicInfoView(item, null)),
    ));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.lock_reset));
    await tester.pumpAndSettle();
    expect(find.textContaining('重新输入密码'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byIcon(Icons.lock_reset), findsOneWidget);
    expect(store.getSessionPassword(item.originalId), 'test');
    expect(item.archivePasswordMatched, isTrue);

    await tester.tap(find.byIcon(Icons.lock_reset));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认忘记'));
    await tester.pumpAndSettle();
    expect(store.getSessionPassword(item.originalId), isNull);
    expect(item.archivePasswordMatched, isFalse);
  });

  test('其他入口已忘记密码时，旧详情记录也不再提供操作', () {
    final item = _Archive('expired.zip', archiveEncrypted: true)
      ..markArchiveUnlocked('test');
    expect(item.canForgetArchivePassword, isTrue);
    store.forget(item.originalId);
    expect(item.archivePasswordMatched, isTrue);
    expect(item.canForgetArchivePassword, isFalse);
  });
}
