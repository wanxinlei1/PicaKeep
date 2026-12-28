import 'dart:ffi';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/pages/online_comic/base_online_comic_page.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_logic.dart';
import 'package:picakeep/pages/online_comic/local_favorite_actions.dart';
import 'package:picakeep/pages/online_comic/picacg_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));
  late Directory workspace;
  late String oldMode;
  final manager = LocalFavoritesManager();
  final originalPaths = PathProviderPlatform.instance;
  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_pk04_');
    oldMode = managedDataSourceMode;
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    oldMode = managedDataSourceMode;
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });
  setUp(() async {
    final root = await Directory(
            '${workspace.path}/${DateTime.now().microsecondsSinceEpoch}')
        .create();
    setManagedDataRootOverride(root.path);
    // 只为跨用例复位：把上一例（可能在 tearDown 中途失败）留下的 `_disposed` /
    // `_store` 残留清掉，免得本例的写入口看到"服务已关闭"。
    await LocalFavoriteGroupService.instance.debugReset();
    await manager.init();
    // 清场同样是持久完成 Future：不 await 会让后续断言看到上一个用例的夹。
    for (final folder in manager.folderNames) {
      await manager.deleteFolder(folder);
    }
  });
  tearDown(() async {
    // 顺序是硬约束：本文件的提交链路经组服务写库，必须先让服务 settle 在飞操作
    // 并关 sidecar，再关 legacy 句柄，最后复位单例（`dispose()` 之后 `init()` 会
    // 直接以"收藏分组服务已关闭"失败，而下一例的 setUp 还要再 init）。
    // 三句都必须 await：`dispose()` 是 `Future<void>`，不等待会让下一个用例继承
    // 未关闭的句柄与未复位状态，Windows 上尤其明显。
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });
  tearDownAll(() {
    PathProviderPlatform.instance = originalPaths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(oldMode);
    // EH singleton owns its cookie DB until the test process exits.
  });

  Future<void> launch<T>(
      WidgetTester tester, BaseOnlineComicPage<T> page, T data) async {
    StateController.put(
        OnlineComicPageLogic<T>(loadData: () async => Res(data)),
        tag: page.tag);
    addTearDown(
        () => StateController.remove<OnlineComicPageLogic<T>>(page.tag));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
      builder: (context) => TextButton(
          onPressed: () => page.onFavorite(context, data),
          child: const Text('打开收藏')),
    ))));
    await tester.tap(find.text('打开收藏'));
    await tester.pumpAndSettle();
    // 收藏面板已改为「网络 / 本地」选项卡形态：先切到「本地」页，
    // 才能进到本地收藏夹的复选框列表（面板底部按钮即原来的「完成」）。
    await tester.tap(find.text('本地'));
    await tester.pumpAndSettle();
  }

  /// 有界等待真实落盘。
  ///
  /// 提交链路是真实 IO + 串行队列（队列还跑在 `Zone.root`）：`pumpAndSettle` 只
  /// 推进帧，不会让真实事件循环跑起来，写库 Future 永远不返回，此时读入口看到
  /// 的还是提交前的状态。必须借 `runAsync` 让真实事件循环跑一轮，再有界 pump。
  /// 上限只防挂死，不是等时长；条件每轮都检查，不达成即判失败。
  Future<void> until(WidgetTester tester, bool Function() ready,
      {int maxRounds = 300, String? reason}) async {
    for (var i = 0; i < maxRounds && !ready(); i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    await tester.pump();
  }

  void sourceTest<T>(String name, BaseOnlineComicPage<T> page, T data,
      FavoriteType type, String target, String author) {
    testWidgets('$name 新建收藏夹为暂存，点完成后才写库且重开数据库仍可读', (tester) async {
      await launch(tester, page, data);
      // 空库时提示"新建后会如何生效"。这条断言原本只是拿空态文案当
      // "面板已打开"的信号，真正守的是下面 L127-135 的暂存语义；
      // 文案随预览原型（`_ProtoPanelEmptyBody`）更新。
      expect(find.text('新建收藏夹后会自动勾选'), findsOneWidget,
          reason: '空库时提示新建后会如何生效（文案随原型更新）');

      // 新建仅进入暂存：此时未建夹、未收藏，也不应有成功提示。
      await tester.enterText(find.byType(TextField), '我的收藏');
      await tester.tap(find.text('新建并选中'));
      await tester.pumpAndSettle();
      expect(find.text('待新建'), findsOneWidget);
      expect(manager.folderNames, isEmpty);
      expect(manager.comicExists('我的收藏', target, type.key), isFalse);
      expect(find.byType(SnackBar), findsNothing);

      // 点「完成」才真正提交。
      await tester.tap(find.text('完成'));
      // 提交是持久完成 Future：必须等真实写库落地后再断言，不能只看帧。
      // 谓词必须**同时**要求夹与漫画可读：`_submit()` 里建夹（`createFolder`）与
      // 插条目（`addComicsToFolders`）是两次独立写入，前者先落库并发布，后者可能
      // 仍在飞；只等夹名出现会在插条目之前就通过，下面的 `.single` 便会因空列表
      // 抛 `Bad state: No element`。
      await until(
          tester,
          () =>
              manager.folderNames.contains('我的收藏') &&
              manager.getAllComics('我的收藏').isNotEmpty,
          reason: '点「完成」后必须夹与漫画都真正落盘');
      expect(manager.folderNames, ['我的收藏']);
      final saved = manager.getAllComics('我的收藏').single;
      expect(saved.target, target);
      expect(saved.type, type);
      expect(saved.author, author);
      expect(saved.name, 'Fixture');
      // 成功反馈在对话框关闭后才上屏：同样有界等待，不猜时长。
      await until(tester, () => find.text('已添加到本地收藏').evaluate().isNotEmpty,
          reason: '提交成功后必须给出成功反馈');
      expect(find.text('已添加到本地收藏'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      // 重开数据库仍可读。
      await tester.runAsync(() async {
        await manager.dispose();
        await manager.init();
      });
      expect(manager.comicExists('我的收藏', target, type.key), isTrue);
      expect(tester.takeException(), isNull);
    });
  }

  sourceTest(
      'Pica',
      const PicacgComicPageV2('abc'),
      PicacgComicItem.fromApi(
        json: {'_id': 'abc', 'title': 'Fixture', 'author': 'Author'},
        eps: [],
        recommendation: [],
      ),
      FavoriteType.picacg,
      'abc',
      'Author');
  sourceTest(
      'JM',
      const JmComicPageV2('123'),
      const JmComicInfo(
        id: '123',
        title: 'Fixture',
        authors: ['Author'],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {},
        epNames: [],
        isFavourite: false,
        isLiked: false,
        coverUrl: '',
        relatedComics: [],
      ),
      FavoriteType.jm,
      '123',
      'Author');
  sourceTest(
      'EH',
      const EhentaiComicPageV2('https://exhentai.org/g/123/abc/'),
      Gallery(
        'Fixture',
        '',
        '',
        'Uploader',
        0,
        null,
        '',
        {
          'artist': ['Author']
        },
        [],
        {},
        false,
        'https://exhentai.org/g/123/abc/',
        '1',
        1,
        [],
        '',
        0,
        null,
      ),
      FavoriteType.ehentai,
      'https://exhentai.org/g/123/abc/',
      'Author');
  sourceTest(
      'NH',
      const NhentaiComicPageV2('123'),
      NhentaiComic(
        '123',
        'Fixture',
        '',
        '',
        {
          'Artists': ['Author']
        },
        false,
        [],
        [],
        '',
      ),
      FavoriteType.nhentai,
      '123',
      'Author');

  testWidgets('多收藏夹取消只影响选中夹，同 ID 不同源互不影响', (tester) async {
    final item = FavoriteItem(
        target: '123',
        name: 'Fixture',
        coverPath: '',
        author: '',
        type: FavoriteType.jm,
        tags: []);
    final other = FavoriteItem(
        target: '123',
        name: 'Other',
        coverPath: '',
        author: '',
        type: FavoriteType.nhentai,
        tags: []);
    // 建夹与加条目都是持久完成 Future：`testWidgets` 的假时钟不会推进真实 IO，
    // 裸 await 会永远等不到（旧写法在 Windows 上直接 10 分钟超时）。
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.createFolder('B');
      await manager.addComic('A', item);
      await manager.addComic('A', other);
      await manager.addComic('B', item);
    });
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                      onPressed: () => showLocalFavoriteFolders(context, item),
                      child: const Text('打开'),
                    )))));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    // 取消勾选 A 只进入暂存，尚未写库。
    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(manager.comicExists('A', '123', FavoriteType.jm.key), isTrue);
    expect(manager.comicExists('B', '123', FavoriteType.jm.key), isTrue);

    // 选中已存在的 B，同样只暂存。
    await tester.enterText(find.byType(TextField), 'B');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();

    // 提交后：A 中的本项被移除，同 ID 不同源保留，B 仍保留。
    await tester.tap(find.text('完成'));
    // 只在真正落盘之后才断言（对话框会随提交结果关闭；失败会留在原地）。
    await until(tester, () => find.text('完成').evaluate().isEmpty,
        reason: '点「完成」后必须真正提交并关闭对话框');
    expect(manager.comicExists('A', '123', FavoriteType.jm.key), isFalse);
    expect(manager.comicExists('A', '123', FavoriteType.nhentai.key), isTrue);
    expect(manager.comicExists('B', '123', FavoriteType.jm.key), isTrue);
    expect(manager.getAllComics('B'), hasLength(1));
    expect(manager.folderNames, isNot(contains('local')));
  });

  testWidgets('关闭收藏选择不写入；无效新夹名反馈失败且不假成功', (tester) async {
    final item = FavoriteItem(
        target: '123',
        name: 'Fixture',
        coverPath: '',
        author: '',
        type: FavoriteType.jm,
        tags: []);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                      onPressed: () => choosePlatformFavorite(context, item),
                      child: const Text('打开'),
                    )))));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(manager.folderNames, isEmpty);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地收藏夹'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'bad"folder');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('收藏夹名称不合法'), findsOneWidget);
    expect(manager.folderNames, isEmpty);
  });
}
