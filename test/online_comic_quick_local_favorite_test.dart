// 在线详情页「长按收藏 → 收藏到本地第一个收藏夹」helper 的语义测试。
//
// 这里测的是**口径**，不是 UI：
// 1. 「第一个夹」必须是组库快照的组内顺序（`foldersOf`）——用户排序后的第一个；
//    用 legacy `folderNames`（按夹名排）会拿到错误的夹，这条是本次改动最易错处，
//    所以专门造一组「创建顺序 C、B、A」再重排来钉死。
// 2. 默认分组没有夹 → 返回 noFolder，**不建夹、不写库**（2026-12-06 用户裁决）。
// 3. 重复添加 → alreadyPresent，不产生重复条目。
// 4. 只看默认分组：别的组有夹但默认组没有，仍是 noFolder，不跨组借夹。
//
// 全部使用真实 SQLite 与真实临时根（与 `local_favorite_group_service_test.dart`
// 同一套隔离方式）：helper 的价值就在真实写库链路，mock 测不出来。

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/online_comic/online_comic_quick_local_favorite.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationCachePath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

FavoriteItem _item(String id) => FavoriteItem(
      target: id,
      name: 'Fixture $id',
      coverPath: '',
      author: 'Author',
      type: const FavoriteType(2),
      tags: const ['tag1'],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
  );

  final service = LocalFavoriteGroupService.instance;
  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;

  late Directory workspace;
  late Directory primary;
  late Directory groups;
  late Directory contexts;
  var serial = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk78_quick_local_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  setUp(() async {
    final base = '${workspace.path}/${serial++}';
    primary = await Directory('$base/primary').create(recursive: true);
    groups = await Directory('$base/groups').create(recursive: true);
    contexts = await Directory('$base/contexts').create(recursive: true);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    setManagedDataRootOverride(primary.path);
    await service.debugReset();
    // 顺序与服务契约一致：先固定 sidecar 上下文，再让 manager 打开 legacy 两库。
    await service.init(
      dataRoots: [primary.path],
      groupRootPath: groups.path,
      contextIndexDirectory: contexts.path,
    );
    await manager.init(dataRoots: [primary.path]);
  });

  tearDown(() async {
    await manager.dispose();
    await service.debugReset();
    // 封面属主账本也会在受管根下持有句柄：不关掉，临时目录在 tearDownAll
    // 删不掉（Windows 会报 errno 32「另一个程序正在使用此文件」）。
    await coverOwnerBindingsSettledForTesting();
    try {
      await (await CoverLifecycleStore.forCurrentRoot()).close();
    } catch (_) {}
  });

  tearDownAll(() async {
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    await workspace.delete(recursive: true);
  });

  test('默认分组没有夹：返回 noFolder，且不建夹、不写库', () async {
    expect(service.foldersOf(localFavoriteDefaultGroupId), isEmpty);

    final outcome = await quickAddToFirstLocalFolder(_item('a'));

    expect(outcome, QuickLocalFavoriteOutcome.noFolder);
    // 「提示没有」而不是「悄悄建一个」：夹列表必须仍然为空。
    expect(service.foldersOf(localFavoriteDefaultGroupId), isEmpty);
    expect(manager.folderNames, isEmpty);
  });

  test('有夹时加到组内第一个（创建顺序 C、B、A ⇒ C）', () async {
    for (final name in ['C', 'B', 'A']) {
      await service.createFolder(name, groupId: localFavoriteDefaultGroupId);
    }
    // 前提校验：组内顺序是创建顺序，legacy folderNames 却是按名字排。
    expect(
      service.foldersOf(localFavoriteDefaultGroupId).map((f) => f.folderName),
      ['C', 'B', 'A'],
    );
    expect(manager.folderNames, ['A', 'B', 'C']);

    final outcome = await quickAddToFirstLocalFolder(_item('a'));

    expect(outcome, QuickLocalFavoriteOutcome.added);
    expect(manager.comicExists('C', 'a', const FavoriteType(2).key), isTrue);
    expect(manager.comicExists('A', 'a', const FavoriteType(2).key), isFalse);
  });

  test('组内重排后加到新的第一个（A、C、B ⇒ A）', () async {
    for (final name in ['C', 'B', 'A']) {
      await service.createFolder(name, groupId: localFavoriteDefaultGroupId);
    }
    await service.reorderFolders(localFavoriteDefaultGroupId, ['A', 'C', 'B']);
    // 关键事实：重排只改组库顺序，legacy folderNames 仍是按名字排。
    expect(
      service.foldersOf(localFavoriteDefaultGroupId).map((f) => f.folderName),
      ['A', 'C', 'B'],
    );
    expect(manager.folderNames, ['A', 'B', 'C']);

    final outcome = await quickAddToFirstLocalFolder(_item('b'));

    expect(outcome, QuickLocalFavoriteOutcome.added);
    expect(manager.comicExists('A', 'b', const FavoriteType(2).key), isTrue);
    expect(manager.comicExists('C', 'b', const FavoriteType(2).key), isFalse);
  });

  test('重复添加：返回 alreadyPresent，不产生重复条目', () async {
    await service.createFolder('唯一夹', groupId: localFavoriteDefaultGroupId);

    expect(await quickAddToFirstLocalFolder(_item('c')),
        QuickLocalFavoriteOutcome.added);
    expect(await quickAddToFirstLocalFolder(_item('c')),
        QuickLocalFavoriteOutcome.alreadyPresent);

    final comics = manager.getAllComics('唯一夹')
        .where((comic) => comic.target == 'c')
        .toList();
    expect(comics, hasLength(1));
  });

  test('只看默认分组：别的组有夹而默认组没有 ⇒ noFolder', () async {
    final other = await service.createGroup('其它组');
    await service.createFolder('别的夹', groupId: other);

    final outcome = await quickAddToFirstLocalFolder(_item('d'));

    expect(outcome, QuickLocalFavoriteOutcome.noFolder);
    expect(
      service.foldersOf(localFavoriteDefaultGroupId),
      isEmpty,
      reason: '不得跨组借用其它分组的收藏夹',
    );
    expect(manager.folderNames, ['别的夹']);
  });

  test('写库已持久完成：重开两库后条目仍在', () async {
    await service.createFolder('持久夹', groupId: localFavoriteDefaultGroupId);
    expect(await quickAddToFirstLocalFolder(_item('e')),
        QuickLocalFavoriteOutcome.added);

    // 「重启」：同一批真实目录重新打开，盘上数据必须还在。
    await manager.dispose();
    await service.debugReset();
    await service.init(
      dataRoots: [primary.path],
      groupRootPath: groups.path,
      contextIndexDirectory: contexts.path,
    );
    await manager.init(dataRoots: [primary.path]);

    expect(manager.comicExists('持久夹', 'e', const FavoriteType(2).key), isTrue);
  });
}