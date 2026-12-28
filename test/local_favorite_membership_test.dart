import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

FavoriteItem _item(String target,
        [FavoriteType type = const FavoriteType(2)]) =>
    FavoriteItem(
      target: target,
      name: 'A title unrelated to its ID',
      coverPath: '',
      author: '',
      type: type,
      tags: [],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));
  final manager = LocalFavoritesManager();
  late Directory root;
  late List<String> settings;

  /// 换受管根时让组服务与 manager 指向同一份根清单。
  ///
  /// 只换 manager 会让组服务按 ambient 根重开 sidecar（`_reopenForRoots` 不带
  /// groupRootPath），组库位置就漂到注入目录之外；这里显式按同一临时
  /// groupRoot/contextIndex 重开，保证每例的组库都在本用例目录内。
  Future<void> openRoots(List<String> roots) async {
    await LocalFavoriteGroupService.instance.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: roots,
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: roots);
  }

  setUp(() async {
    settings = List.of(appdata.settings);
    root = await Directory.systemTemp.createTemp('pk_membership_');
    // 本文件从不调用 `App.init`（`App.dataPath` 是 static late final，不能在这里
    // 补赋值），所以组库与 pending 索引都必须显式给到本用例的真实临时目录：
    // 走 ambient 默认值会读到未初始化的 `App.dataPath` 而失败。
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('A');
    await manager.createFolder('B');
  });
  tearDown(() async {
    // 先关组服务（settle 在飞 journal 并关 sidecar），再关 legacy 句柄，最后复位
    // 单例，下一个用例才能重新 init。
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    appdata.settings
      ..clear()
      ..addAll(settings);
    await root.delete(recursive: true);
  });

  test('source identity isolates equal IDs and preserves legacy aliases',
      () async {
    await manager.addComic('A', _item('123'));
    await manager.addComic('A', _item('45', FavoriteType.copyManga));
    await manager.addComic(
        'A', _item('https://e-hentai.org/g/8/token/', FavoriteType.ehentai));
    expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
    expect(manager.isComicFavorited('jm123', FavoriteType.jm), isTrue);
    expect(manager.isComicFavorited('123', FavoriteType.nhentai), isFalse);
    expect(manager.isComicFavorited('123', FavoriteType.picacg), isFalse);
    expect(manager.isComicFavorited('45', FavoriteType('copy_manga'.hashCode)),
        isTrue);
    expect(
        manager.isComicFavorited(
            'https://exhentai.org/g/8/token/', FavoriteType.ehentai),
        isTrue);
    expect(manager.isExist('local_download::current_download::jm123'), isTrue);
    expect(manager.existsMany(['jm123', 'absent']),
        {'jm123': true, 'absent': false});
  });

  test('Pixiv uses stable type 9 and recognizes only its legacy source hash',
      () async {
    await manager.addComic(
        'A', _item('150378023', FavoriteType('pixiv'.hashCode)));
    expect(manager.isComicFavorited('150378023', FavoriteType.pixiv), isTrue);
    expect(manager.isComicFavorited('150378023', FavoriteType.jm), isFalse);
    await manager.deleteComicWithTarget('A', '150378023', FavoriteType.pixiv);
    expect(manager.isComicFavorited('150378023', FavoriteType.pixiv), isFalse);
  });

  test('mutations invalidate one shared snapshot across folders', () async {
    expect(manager.isComicFavorited('123', FavoriteType.jm), isFalse);
    await manager.addComic('A', _item('123'));
    expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
    await manager.addComic('B', _item('123'));
    await manager.deleteComic('A', _item('123'));
    expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
    await manager.rename('B', 'Renamed');
    expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
    await manager.reorder([_item('456')], 'Renamed');
    expect(manager.isComicFavorited('123', FavoriteType.jm), isFalse);
    expect(manager.isComicFavorited('456', FavoriteType.jm), isTrue);
    await manager.deleteFolder('Renamed');
    expect(manager.isComicFavorited('456', FavoriteType.jm), isFalse);
    expect(manager.isExist('jm456'), isFalse);
  });

  test('batch yield exposes committed membership before its final notification',
      () async {
    final observed = <bool>[];
    // `onProgress` 由 manager 的串行队列触发，而该队列跑在 `Zone.root`
    // （见 `LocalFavoritesManager.runExclusive`）：测试的 `Invoker` 不在那个 zone，
    // 回调里 `expect` 会抛 `OutsideTestException` 而非给出断言结论。所以回调只
    // 采样，断言全部留到批次 Future 完成之后，断的内容与强度不变。
    final aheadOfCommitSeen = <bool>[];
    await manager.addComicsToFolders(
      ['A'],
      [for (var i = 0; i < 70; i++) _item('$i')],
      onProgress: (done, total) {
        observed.add(manager.isComicFavorited('${done - 1}', FavoriteType.jm));
        if (done < total) {
          aheadOfCommitSeen
              .add(manager.isComicFavorited('$done', FavoriteType.jm));
        }
      },
    );
    expect(observed, [true, true, true]);
    expect(aheadOfCommitSeen, isNotEmpty,
        reason: '批次必须真的让出事件循环并回报进度');
    expect(aheadOfCommitSeen, everyElement(isFalse),
        reason: '尚未提交的下一项在让出时不得提前可见');
    expect(manager.isComicFavorited('69', FavoriteType.jm), isTrue);
  });

  test('warm lookups use memory until external writers notify', () async {
    await manager.addComic('A', _item('123'));
    expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
    final writer = sqlite3.open('${root.path}/local_favorite.db');
    try {
      writer.execute('delete from "A";');
      writer.execute('begin exclusive;');
      // Any new schema/row read through the manager connection would now fail
      // with SQLITE_BUSY. Repeated positive and negative lookups must be memory.
      for (var i = 0; i < 200; i++) {
        expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
        expect(manager.isComicFavorited('absent', FavoriteType.jm), isFalse);
      }
      writer.execute('commit;');
      manager.notifyFoldersChanged();
      expect(manager.isComicFavorited('123', FavoriteType.jm), isFalse);
      expect(manager.isExist('jm123'), isFalse);
    } finally {
      writer.dispose();
    }
  });

  test('switching or reopening stores clears previous membership', () async {
    await manager.addComic('A', _item('123'));
    expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
    final other = await Directory('${root.path}/other').create();
    await openRoots([other.path]);
    expect(manager.isComicFavorited('123', FavoriteType.jm), isFalse);
    await manager.createFolder('Other');
    await manager.addComic('Other', _item('456'));
    await openRoots([root.path, other.path]);
    expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
    expect(manager.isComicFavorited('456', FavoriteType.jm), isTrue);
    await manager.dispose();
    expect(manager.isComicFavorited('123', FavoriteType.jm), isFalse);
    expect(manager.isExist('jm123'), isFalse);
    await openRoots([root.path]);
    expect(manager.isComicFavorited('123', FavoriteType.jm), isTrue);
    expect(manager.isComicFavorited('456', FavoriteType.jm), isFalse);
  });

  testWidgets('kept online cards use their ID and update badges on mutations',
      (tester) async {
    appdata.settings[44] = '0';
    appdata.settings[72] = '1';
    appdata.settings[73] = '0';
    final source = ComicSource.named(key: 'jm', name: 'JM');
    const comic =
        CustomComic('A title unrelated to its ID', '', '', '123', [], '', 'jm');
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: OnlineComicListItem(source: source, comic: comic)),
    ));
    await tester.pumpAndSettle();
    final card =
        tester.widget<DownloadedComicTile>(find.byType(DownloadedComicTile));
    expect(card.favoriteTarget, '123');
    expect(card.favoriteType, FavoriteType.jm);
    expect(find.byIcon(Icons.bookmark_rounded), findsNothing);
    // 写库是真实 IO + 串行队列：必须借 runAsync 让真实事件循环推进，再有界 pump。
    await tester.runAsync(
        () => manager.addComic('A', _item('123', FavoriteType.nhentai)));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.bookmark_rounded), findsNothing);
    await tester.runAsync(() => manager.addComic('A', _item('123')));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.bookmark_rounded), findsOneWidget);
    expect(tester.widget<DownloadedComicTile>(find.byType(DownloadedComicTile)),
        same(card));
    await tester.runAsync(
        () => manager.deleteComicWithTarget('A', '123', FavoriteType.jm));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.bookmark_rounded), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
