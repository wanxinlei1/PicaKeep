import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/online_comic/platform_favorite_panel.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

/// 四源平台收藏弹窗的形态与提交语义（对齐原项目 `FavoriteComicWidget`）。
///
/// 这些用例只驱动 `PlatformFavoritePanel` 本身：各源页面只负责把网络调用包成
/// 回调，形态与"何时可以提交"由面板统一保证，因此在这里集中验证最划算。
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
    workspace = await Directory.systemTemp.createTemp('picakeep_panel_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    oldMode = managedDataSourceMode;
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  // 面板的「本地」页会读 `LocalFavoritesManager`，必须先把存储初始化出来。
  setUp(() async {
    final root = await Directory(
            '${workspace.path}/${DateTime.now().microsecondsSinceEpoch}')
        .create();
    setManagedDataRootOverride(root.path);
    // 只为跨用例复位：把上一例（可能在 tearDown 中途失败）留下的 `_disposed` /
    // `_store` 残留清掉，免得本例的本地页写入口看到"服务已关闭"。
    await LocalFavoriteGroupService.instance.debugReset();
    await manager.init();
    for (final folder in manager.folderNames) {
      await manager.deleteFolder(folder);
    }
  });

  tearDown(() async {
    // 顺序是硬约束：本地页的提交经组服务写库，必须先让它 settle 在飞操作并关
    // sidecar，再关 legacy 句柄，最后复位单例（`dispose()` 之后 `init()` 会直接
    // 以"收藏分组服务已关闭"失败，而下一例的 setUp 还要再 init）。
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
  });

  final localItem = FavoriteItem(
    target: '123',
    name: 'Fixture',
    coverPath: '',
    author: '',
    type: FavoriteType.jm,
    tags: const [],
  );

  const folders = <FavoriteFolderOption>[
    FavoriteFolderOption(id: '', name: '默认收藏夹'),
    FavoriteFolderOption(id: '7', name: '同人'),
  ];

  /// 有界等待真实写库/收尾。
  ///
  /// 本地页提交是真实 IO + 串行队列（队列还跑在 `Zone.root`）：`testWidgets` 的假
  /// 时钟不会推进真实 IO，裸 await 或只 `pumpAndSettle` 都等不到写库完成。这里每
  /// 轮借 `runAsync` 让真实事件循环跑一次，再有界 pump；上限只防挂死，条件每轮都
  /// 检查，不达成即判失败。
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

  /// 挂一个按钮打开面板，避免在测试里铺完整详情页。
  Future<void> openPanel(
    WidgetTester tester, {
    required Future<PlatformFavoriteSubmitResult> Function({
      String? folderId,
      required bool favorite,
    }) onSubmit,
    bool isFavorite = false,
    bool canFavorite = true,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showPlatformFavoritePanel(
              context,
              sourceTitle: '禁漫',
              localItem: localItem,
              isFavorite: isFavorite,
              canFavorite: canFavorite,
              folders: folders,
              onSubmitPlatform: onSubmit,
            ),
            child: const Text('打开面板'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开面板'));
    await tester.pumpAndSettle();
  }

  group('P01 面板形态', () {
    testWidgets('打开后是「网络 / 本地」两个页签，网络页列出收藏夹', (tester) async {
      await openPanel(tester, onSubmit: ({folderId, required favorite}) async {
        return const PlatformFavoriteSubmitResult.ok();
      });

      expect(find.text('网络'), findsOneWidget);
      expect(find.text('本地'), findsOneWidget);
      // 网络页默认展示夹列表。
      expect(find.text('默认收藏夹'), findsOneWidget);
      expect(find.text('同人'), findsOneWidget);
      // 未选中任何夹 → 提交按钮禁用（不制造"无变化提交"）。
      final button = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(button.onPressed, isNull);
    });

    testWidgets('选中夹后出现打勾；再选另一个是单选（旧的取消）', (tester) async {
      await openPanel(tester, onSubmit: ({folderId, required favorite}) async {
        return const PlatformFavoriteSubmitResult.ok();
      });

      await tester.tap(find.byKey(const ValueKey('folder-7')));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.check), findsOneWidget, reason: '选中项应有打勾');
      expect(find.byIcon(Icons.folder), findsOneWidget, reason: '选中项文件夹图标应为实心');

      await tester.tap(find.byKey(const ValueKey('folder-')));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.check), findsOneWidget, reason: '网络页是单选，仍只有一颗勾');
      final selectedIcon = tester.widget<Icon>(find.byIcon(Icons.folder));
      expect(selectedIcon.key, isNull);
    });
  });

  group('P02 提交语义', () {
    testWidgets('选中非默认夹提交 → 回调拿到该夹 id 且 favorite=true', (tester) async {
      String? gotFolderId;
      bool? gotFavorite;
      await openPanel(tester, onSubmit: ({folderId, required favorite}) async {
        gotFolderId = folderId;
        gotFavorite = favorite;
        return const PlatformFavoriteSubmitResult.ok();
      });

      await tester.tap(find.byKey(const ValueKey('folder-7')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('收藏'));
      await tester.pumpAndSettle();

      expect(gotFolderId, '7');
      expect(gotFavorite, isTrue);
      // 提交成功后面板关闭。
      expect(find.text('网络'), findsNothing);
    });

    testWidgets('已收藏时点「取消收藏」→ favorite=false（无需先取消勾选）', (tester) async {
      bool? gotFavorite;
      await openPanel(
        tester,
        isFavorite: true,
        onSubmit: ({folderId, required favorite}) async {
          gotFavorite = favorite;
          return const PlatformFavoriteSubmitResult.ok();
        },
      );

      // 已收藏：按钮直接是「取消收藏」且可点 —— 与原项目一致。
      expect(find.text('取消收藏'), findsOneWidget);
      await tester.tap(find.text('取消收藏'));
      await tester.pumpAndSettle();
      expect(gotFavorite, isFalse);
    });

    testWidgets('已收藏时选中一个新夹 → 按钮变「收藏」并提交 favorite=true（换夹）', (tester) async {
      bool? gotFavorite;
      String? gotFolderId;
      await openPanel(
        tester,
        isFavorite: true,
        onSubmit: ({folderId, required favorite}) async {
          gotFavorite = favorite;
          gotFolderId = folderId;
          return const PlatformFavoriteSubmitResult.ok();
        },
      );

      await tester.tap(find.byKey(const ValueKey('folder-7')));
      await tester.pumpAndSettle();
      expect(find.text('取消收藏'), findsNothing, reason: '选中新夹后是「收藏」而不是「取消收藏」');
      await tester.tap(find.text('收藏'));
      await tester.pumpAndSettle();
      expect(gotFavorite, isTrue);
      expect(gotFolderId, '7');
    });

    testWidgets('提交失败 → 面板不关闭、弹错误提示', (tester) async {
      await openPanel(tester, onSubmit: ({folderId, required favorite}) async {
        return const PlatformFavoriteSubmitResult.failed('平台收藏失败');
      });

      await tester.tap(find.byKey(const ValueKey('folder-7')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('收藏'));
      await tester.pumpAndSettle();

      expect(find.text('平台收藏失败'), findsOneWidget);
      expect(find.text('网络'), findsOneWidget, reason: '失败时面板应留在原地');
    });
  });

  group('P05 单夹源（Picacg / NH 形态）', () {
    testWidgets('已收藏 → 底部直接是「取消收藏」且可点；点它调接口并传 favorite=false', (tester) async {
      bool? gotFavorite;
      var calls = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showPlatformFavoritePanel(
                context,
                sourceTitle: 'Picacg',
                localItem: localItem,
                isFavorite: true,
                canFavorite: true,
                folders: const [
                  FavoriteFolderOption(id: 'picacg', name: 'Picacg 收藏'),
                ],
                onSubmitPlatform: ({folderId, required favorite}) async {
                  calls++;
                  gotFavorite = favorite;
                  return const PlatformFavoriteSubmitResult.ok();
                },
              ),
              child: const Text('打开面板'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开面板'));
      await tester.pumpAndSettle();

      // 已收藏：按钮是「取消收藏」，且**不能**是禁用态（点它即取消）。
      expect(find.text('取消收藏'), findsOneWidget);
      final button = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(button.onPressed, isNotNull);

      await tester.tap(find.text('取消收藏'));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(gotFavorite, isFalse, reason: '已收藏时点「取消收藏」应传 favorite=false');
    });

    testWidgets('未收藏 → 按钮是禁用的「收藏」，不会调用接口', (tester) async {
      var calls = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showPlatformFavoritePanel(
                context,
                sourceTitle: 'Picacg',
                localItem: localItem,
                isFavorite: false,
                canFavorite: true,
                folders: const [
                  FavoriteFolderOption(id: 'picacg', name: 'Picacg 收藏'),
                ],
                onSubmitPlatform: ({folderId, required favorite}) async {
                  calls++;
                  return const PlatformFavoriteSubmitResult.ok();
                },
              ),
              child: const Text('打开面板'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开面板'));
      await tester.pumpAndSettle();

      final button = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(button.onPressed, isNull);
      expect(calls, 0, reason: 'toggle 源在"保持收藏"时绝不能调用接口，否则会翻转成取消');
    });
  });

  group('P06 本地页：预选已收藏的夹 + 暂存差异提交', () {
    /// 把 [localItem] 加入 [folder]，返回后打开面板并切到本地页。
    Future<void> openLocalTabWithFavorite(
      WidgetTester tester, {
      required String folder,
    }) async {
      // 建夹与加条目都是持久完成 Future：`testWidgets` 的假时钟不会推进真实 IO，
      // 裸 await 会永远等不到（旧写法直接 10 分钟超时）。必须借 `runAsync`。
      await tester.runAsync(() async {
        await manager.createFolder(folder);
        await manager.addComicsToFolders([folder], [localItem]);
      });
      await openPanel(
        tester,
        onSubmit: ({folderId, required favorite}) async {
          return const PlatformFavoriteSubmitResult.ok();
        },
      );
      await tester.tap(find.text('本地'));
      await tester.pumpAndSettle();
    }

    testWidgets('已收藏在该夹 → 复选框自动勾选（能看出本地收藏状态）', (tester) async {
      await openLocalTabWithFavorite(tester, folder: 'AI图但涩');

      final tiles = tester
          .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
          .toList();
      expect(tiles, isNotEmpty);
      expect(tiles.first.value, isTrue, reason: '这本已在「AI图但涩」里，复选框必须是勾选态');
    });

    testWidgets('取消勾选后点「完成」→ 从该夹移除（暂存差异语义）', (tester) async {
      await openLocalTabWithFavorite(tester, folder: 'AI图但涩');
      expect(manager.comicExists('AI图但涩', '123', FavoriteType.jm.key), isTrue);

      await tester.tap(find.byType(CheckboxListTile).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('完成'));
      // 提交是真实写库：等面板随提交结果关闭后再断言库内状态。
      await until(tester, () => find.text('网络').evaluate().isEmpty,
          reason: '点「完成」后必须真正提交并关闭面板');

      expect(manager.comicExists('AI图但涩', '123', FavoriteType.jm.key), isFalse,
          reason: '取消勾选 + 完成 = 取消该收藏夹的该漫画');
      expect(find.text('网络'), findsNothing, reason: '提交后面板应关闭');
    });

    testWidgets('不动任何东西 → 统一提交按钮禁用，不写库、面板不关', (tester) async {
      await openLocalTabWithFavorite(tester, folder: 'AI图但涩');

      // 两侧都无变更 → 常驻提交按钮是禁用态（不再发空请求）。
      final button = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(button.onPressed, isNull, reason: '两侧都无变更时提交按钮必须禁用');
      await tester.tap(find.byType(FilledButton), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(manager.comicExists('AI图但涩', '123', FavoriteType.jm.key), isTrue,
          reason: '无差异时不应误删');
      expect(find.text('网络'), findsOneWidget,
          reason: '禁用态点击无副作用，面板留在原地（不再静默关闭）');
    });
  });

  group('P08 一次提交同时落地网络与本地', () {
    /// 打开面板 → 网络页勾夹 → 切本地页 → 勾本地夹。
    Future<void> prepareBothSides(
      WidgetTester tester, {
      required Future<PlatformFavoriteSubmitResult> Function({
        String? folderId,
        required bool favorite,
      }) onSubmit,
      bool isFavorite = false,
    }) async {
      await tester.runAsync(() => manager.createFolder('AI图但涩'));
      await openPanel(tester, isFavorite: isFavorite, onSubmit: onSubmit);
      await tester.tap(find.byKey(const ValueKey('folder-7')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('本地'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CheckboxListTile).first);
      await tester.pumpAndSettle();
    }

    testWidgets('两侧各勾一个夹 → 点一次提交 → 两侧各收到一次写调用，返回值同时含两侧结果', (tester) async {
      var platformCalls = 0;
      String? gotFolderId;
      await prepareBothSides(tester,
          onSubmit: ({folderId, required favorite}) async {
        platformCalls++;
        gotFolderId = folderId;
        return const PlatformFavoriteSubmitResult.ok();
      });

      // 切到本地页后按钮仍在且可用（不再随页签二选一）。
      final button = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(button.onPressed, isNotNull);
      expect(find.text('完成'), findsOneWidget,
          reason: '两侧都有变更时用中性文案，不能只写「收藏」（可能同时含取消）');

      await tester.tap(find.text('完成'));
      // 两侧都要真正落地后才会关闭：同一处有界等待，不猜时长。
      await until(tester, () => find.text('网络').evaluate().isEmpty,
          reason: '两侧都成功后必须真正落盘并关闭面板');

      expect(platformCalls, 1, reason: '网络侧应恰好写一次');
      expect(gotFolderId, '7');
      expect(manager.comicExists('AI图但涩', '123', FavoriteType.jm.key), isTrue,
          reason: '本地侧应真进该夹');
      expect(find.text('网络'), findsNothing, reason: '两侧都成功后面板关闭');
    });

    testWidgets('只动网络侧、本地不动 → 只写网络，本地零调用', (tester) async {
      var platformCalls = 0;
      await tester.runAsync(() => manager.createFolder('AI图但涩'));
      await openPanel(tester, onSubmit: ({folderId, required favorite}) async {
        platformCalls++;
        return const PlatformFavoriteSubmitResult.ok();
      });

      await tester.tap(find.byKey(const ValueKey('folder-7')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('收藏'));
      await tester.pumpAndSettle();

      expect(platformCalls, 1);
      expect(manager.comicExists('AI图但涩', '123', FavoriteType.jm.key), isFalse,
          reason: '本地没动过，绝不能顺手写本地');
      expect(find.text('网络'), findsNothing);
    });

    testWidgets('网络成功 + 本地失败 → 面板不关；再次提交只重跑本地（网络调用次数仍为 1）', (tester) async {
      var platformCalls = 0;
      await prepareBothSides(tester,
          onSubmit: ({folderId, required favorite}) async {
        platformCalls++;
        return const PlatformFavoriteSubmitResult.ok();
      });

      // 制造本地失败：把待写入的夹从库里删掉，写库时找不到表必然失败。
      await tester.runAsync(() => manager.deleteFolder('AI图但涩'));
      await tester.tap(find.text('完成'));
      // 本地失败是持久完成后才暴露：等错误文案真正上屏再断言。
      await until(tester,
          () => find.textContaining('本地收藏失败').evaluate().isNotEmpty,
          reason: '本地写库失败必须在上屏后暴露，且面板要留下');

      expect(platformCalls, 1);
      expect(find.text('网络'), findsOneWidget, reason: '本地失败时面板必须留下');
      expect(find.textContaining('本地收藏失败'), findsWidgets,
          reason: '失败文案要能归属到本地侧');

      // 恢复环境后重试：只应重跑本地，不得重复写网络。
      await tester.runAsync(() => manager.createFolder('AI图但涩'));
      // 按文案定位，不用 `find.byType(FilledButton)`：删夹之后当前组为空，
      // 面板会渲染空态 `FavoriteGroupEmptyState`，它自带「新建收藏夹」按钮
      // （同样是 `FilledButton`）⇒ 类型定位会同时命中两个而报
      // "ambiguously found multiple matching widgets"。
      await tester.tap(find.widgetWithText(FilledButton, '完成'));
      await until(tester, () => find.text('网络').evaluate().isEmpty,
          reason: '本地补齐后必须真正提交并关闭面板');

      expect(platformCalls, 1, reason: '重试不得重复写已成功的网络侧');
      expect(manager.comicExists('AI图但涩', '123', FavoriteType.jm.key), isTrue);
      expect(find.text('网络'), findsNothing, reason: '本地补齐后面板关闭');
    });

    testWidgets('已收藏时网络取消 + 本地取消 → 一次提交两侧都落地，图标依据返回值重算', (tester) async {
      await tester.runAsync(() async {
        await manager.createFolder('AI图但涩');
        await manager.addComicsToFolders(['AI图但涩'], [localItem]);
      });
      var platformCalls = 0;
      bool? gotFavorite;
      await openPanel(
        tester,
        isFavorite: true,
        onSubmit: ({folderId, required favorite}) async {
          platformCalls++;
          gotFavorite = favorite;
          return const PlatformFavoriteSubmitResult.ok();
        },
      );
      // 网络侧：先勾选该夹，再点一次取消勾选 = 表达"取消网络收藏"。
      await tester.tap(find.byKey(const ValueKey('folder-')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('folder-')));
      await tester.pumpAndSettle();
      // 本地侧：取消勾选已在的夹。
      await tester.tap(find.text('本地'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CheckboxListTile).first);
      await tester.pumpAndSettle();

      await tester.tap(find.byType(FilledButton));
      await until(tester, () => find.text('网络').evaluate().isEmpty,
          reason: '两侧取消都必须真正落盘后关闭面板');

      expect(platformCalls, 1);
      expect(gotFavorite, isFalse, reason: '网络侧应传取消');
      expect(manager.comicExists('AI图但涩', '123', FavoriteType.jm.key), isFalse,
          reason: '本地侧应真移除');
      expect(find.text('网络'), findsNothing);
    });
  });

  group('P07 无平台能力时', () {
    testWidgets('未登录：网络页给提示且提交禁用，本地页仍可用', (tester) async {
      await openPanel(
        tester,
        canFavorite: false,
        onSubmit: ({folderId, required favorite}) async {
          return const PlatformFavoriteSubmitResult.ok();
        },
      );

      expect(find.text('登录 禁漫 后可使用平台收藏'), findsOneWidget);
      final button = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(button.onPressed, isNull);

      // 本地页仍然是复选框形态，且有「新建并选中」。
      await tester.tap(find.text('本地'));
      await tester.pumpAndSettle();
      expect(find.text('新建并选中'), findsOneWidget);
      expect(find.byType(CheckboxListTile), findsNothing,
          reason: '测试环境没有本地收藏夹，故列表为空');
    });
  });
}
