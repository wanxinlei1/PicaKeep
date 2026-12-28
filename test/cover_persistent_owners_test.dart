import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/cover_explore_owners.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_network_favorite_owners.dart';
import 'package:picakeep/foundation/explore/explore_snapshot_store.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:sqlite3/open.dart';

void main() {
  late Directory root;
  late CoverLifecycleStore ledger;
  late ExploreSnapshotStore snapshots;
  final jm = CoverIdentity.fromSource('jm', '123')!;
  final pixiv = CoverIdentity.fromSource('pixiv', '456')!;
  const comic = JmComicBrief(
      id: '123',
      title: '漫画',
      author: '',
      tags: [],
      coverUrl: 'https://example.invalid/cover');
  const other = JmComicBrief(
      id: '789', title: '另一作品', author: '', tags: [], coverUrl: '');
  const illust = PixivComicBrief(
      id: '456',
      title: '插画',
      cover: '',
      author: '',
      tags: [],
      illustType: 0,
      pageCount: 1);

  NetworkFavoriteCoverScope scope(String account, [String folder = 'all']) =>
      NetworkFavoriteCoverScope(
          sourceKey: 'jm', accountFingerprint: account, folderId: folder);

  setUpAll(() {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cover-persistent-');
    ledger = await CoverLifecycleStore.open(root.path, sessionId: 'first');
    snapshots = ExploreSnapshotStore.forTesting(
        p.join(root.path, 'explore_snapshots'),
        coverStore: ledger);
  });

  tearDown(() async {
    await ledger.close();
    await root.delete(recursive: true);
  });

  test('探索快照按物理文件多属主登记，漫画和插画分类独立且替换删除可解除', () async {
    await snapshots.save('jm|first|none|account', {
      'items': [comic.toJson()]
    });
    await snapshots.save('jm|second|none|account', {
      'items': [comic.toJson()]
    });
    await snapshots.save('pixiv|first|none|account', {
      'items': [illust.toJson()]
    });
    expect((await ledger.inspect(jm))!.references, hasLength(2));
    expect((await ledger.inspect(pixiv))!.references.single.kind,
        CoverOwnerKind.illustrationExplore);
    await snapshots.save('jm|first|none|account', {
      'items': [other.toJson()]
    });
    expect((await ledger.inspect(jm))!.references, hasLength(1));
    await snapshots.clearForSource('jm');
    expect((await ledger.inspect(jm))!.references, isEmpty);
    expect((await ledger.inspect(pixiv))!.references, hasLength(1));
    await snapshots.clearAll();
    expect((await ledger.inspect(pixiv))!.references, isEmpty);
  });

  test('探索真实重开恢复全部文件，坏文件和未知条目不会清空旧引用', () async {
    await snapshots.save('jm|first|none|account', {
      'items': [comic.toJson()]
    });
    await ledger.close();
    ledger = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    await ledger.beginOwnerRecoveryInventory(
        [CoverOwnerKind.comicExplore, CoverOwnerKind.illustrationExplore]);
    await synchronizeExploreCoverOwners(
        directory: p.join(root.path, 'explore_snapshots'),
        store: ledger,
        enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
    final file = (await Directory(p.join(root.path, 'explore_snapshots', 'jm'))
            .list()
            .toList())
        .whereType<File>()
        .single;
    await file.writeAsString('{broken');
    await synchronizeExploreCoverOwners(
        directory: p.join(root.path, 'explore_snapshots'),
        store: ledger,
        enumerate: true);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
    expect(await ledger.isRecoveryComplete(), isFalse);
    snapshots = ExploreSnapshotStore.forTesting(
        p.join(root.path, 'explore_snapshots'),
        coverStore: ledger);
    await snapshots.save('jm|first|none|account', {
      'items': [
        {'kind': 'unknown', 'id': '123'}
      ]
    });
    expect((await ledger.inspect(jm))!.references, hasLength(1));
    expect((await ledger.recoveryStates()).single.state,
        CoverRecoveryState.partial);
    await snapshots.clear('jm|first|none|account');
    expect((await ledger.inspect(jm))!.references, isEmpty);
    expect(await ledger.isRecoveryComplete(), isTrue);
  });

  test('网络收藏分页合并不把第一页当全量，多账号和文件夹分别保留', () async {
    final first = scope('account-a', 'folder-a');
    await rememberNetworkFavoriteCovers(first, [comic], store: ledger);
    await rememberNetworkFavoriteCovers(first, [other], store: ledger);
    await rememberNetworkFavoriteCovers(first, [comic], store: ledger);
    await rememberNetworkFavoriteCovers(scope('account-a', 'folder-b'), [comic],
        store: ledger);
    await rememberNetworkFavoriteCovers(scope('account-b'), [comic],
        store: ledger);
    expect((await ledger.inspect(jm))!.references, hasLength(3));
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '789')!))!
            .references,
        hasLength(1));
    await forgetNetworkFavoriteCover(first, '123', store: ledger);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
    final directory =
        Directory(p.join(root.path, 'cover_lifecycle', 'network_favorites'));
    final contents = (await Future.wait((await directory.list().toList())
            .whereType<File>()
            .map((file) => file.readAsString())))
        .join();
    expect(contents, isNot(contains('password')));
  });

  test('网络收藏清单坏文件不当空，修复后的完整枚举才打开恢复屏障', () async {
    final owner = scope('account-a');
    await rememberNetworkFavoriteCovers(owner, [comic], store: ledger);
    await ledger.close();
    ledger = await CoverLifecycleStore.open(root.path, sessionId: 'second');
    await ledger.beginOwnerRecoveryInventory([CoverOwnerKind.networkFavorite]);
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
    final file = File(p.join(root.path, 'cover_lifecycle', 'network_favorites',
        '${owner.key}.json'));
    final valid = await file.readAsString();
    await file.writeAsString('broken');
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
    expect(await ledger.isRecoveryComplete(), isFalse);
    await file.writeAsString(valid);
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
  });

  test('网络收藏账号范围使用已核实UID，刷新token不分裂且换账号不混用', () {
    final source = ComicSource.named(
        key: 'jm',
        name: 'JM',
        sourceDataPath: p.join(root.path, 'jm.data'),
        data: {
          'uid': 'account-a',
          'token': {'value': 'secret'}
        });
    final first = networkFavoriteCoverScopeFor(source);
    source.data['token'] = {'value': 'refreshed'};
    expect(networkFavoriteCoverScopeFor(source).key, first.key);
    source.data['uid'] = 'account-b';
    expect(networkFavoriteCoverScopeFor(source).key, isNot(first.key));
    expect(first.accountFingerprint, isNot(contains('secret')));
  });

  test('探索根被文件占位不能当空目录，普通扫描也关闭恢复屏障，恢复目录后可重试', () async {
    await snapshots.save('jm|first|none|account', {
      'items': [comic.toJson()]
    });
    await ledger.beginOwnerRecoveryInventory(
        [CoverOwnerKind.comicExplore, CoverOwnerKind.illustrationExplore]);
    final directory = Directory(p.join(root.path, 'explore_snapshots'));
    await synchronizeExploreCoverOwners(
        directory: directory.path, store: ledger, enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
    final saved = await directory.rename('${directory.path}.saved');
    final obstruction = await File(directory.path).writeAsString('unknown');
    await synchronizeExploreCoverOwners(
        directory: directory.path, store: ledger);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
    expect(await ledger.isRecoveryComplete(), isFalse);
    await obstruction.delete();
    await saved.rename(directory.path);
    await synchronizeExploreCoverOwners(
        directory: directory.path, store: ledger, enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
  });

  test('网络收藏目录被文件占位保留旧引用，核实真实目录后才完成恢复', () async {
    await rememberNetworkFavoriteCovers(scope('account-a'), [comic],
        store: ledger);
    await ledger.beginOwnerRecoveryInventory([CoverOwnerKind.networkFavorite]);
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
    final directory =
        Directory(p.join(root.path, 'cover_lifecycle', 'network_favorites'));
    final saved = await directory.rename('${directory.path}.saved');
    final obstruction = await File(directory.path).writeAsString('unknown');
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
    expect(await ledger.isRecoveryComplete(), isFalse);
    await obstruction.delete();
    await saved.rename(directory.path);
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
  });

  test('已知非空网络收藏清单丢失不是取消收藏，恢复文件后才重新打开屏障', () async {
    final owner = scope('account-a');
    await rememberNetworkFavoriteCovers(owner, [comic], store: ledger);
    await ledger.beginOwnerRecoveryInventory([CoverOwnerKind.networkFavorite]);
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
    final file = File(p.join(root.path, 'cover_lifecycle', 'network_favorites',
        '${owner.key}.json'));
    final saved = await file.readAsString();
    await file.delete();
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
    expect(await ledger.isRecoveryComplete(), isFalse);
    await file.writeAsString(saved);
    await synchronizeNetworkFavoriteCoverOwners(store: ledger, enumerate: true);
    expect(await ledger.isRecoveryComplete(), isTrue);
    expect((await ledger.inspect(jm))!.references, hasLength(1));
  });
}
