/// 「已下载 → 收藏到本地」的收藏身份（type / target）回归。
///
/// 真机 bug（2026-12-22）：JS 源（绅士漫画）已下载的条目收藏到本地后显示成
/// **Picacg**；点进本地详情页还能看到真实来源「绅士漫画」。根因：托管下载的
/// 条目是 [LocalLibraryComicItem] 包装层，`toJson()` 不含 `sourceKey` / `comicId`
/// （在 `sourceRowJson` 里），而 `FavoriteItem.fromDownloadedItem` 的
/// `_customFavoriteType` 只认 `comic is CustomDownloadedItem` → 包装层落到 0。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

LocalLibraryComicItem _wrapped({
  required String sourceKey,
  required String comicId,
  String? sourceRowJson,
}) {
  final rowJson = sourceRowJson ??
      jsonEncode(<String, Object?>{
        'sourceKey': sourceKey,
        'id': 'js_x',
        'name': 'x',
        'comicId': comicId,
      });
  return LocalLibraryComicItem(
    itemId: 'local_download::current_download::js_x',
    originalId: 'js_x',
    type: DownloadType.other,
    name: 'x',
    subTitle: '',
    tags: const <String>[],
    sourceDisplayName: '绅士漫画',
    fileSystemPath: '/tmp/x',
    episodeFiles: const <int, List<String>>{},
    downloadedEps: const <int>[0],
    eps: const <String>['全部'],
    localCoverPath: null,
    localStorageExists: false,
    canDelete: false,
    aliases: const <String>[],
    sourceRowJson: rowJson,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }
  late Directory workspace;
  final originalPaths = PathProviderPlatform.instance;
  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_fav_identity_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {}
  });

  test('包装层（JS 源已下载）→ 按真实源识别，不再是 Picacg', () {
    final favorite = FavoriteItem.fromDownloadedItem(
      _wrapped(sourceKey: 'custom_js_wnacg', comicId: '226885'),
      coverPath: '',
    );
    expect(favorite.type.key, 'custom_js_wnacg'.hashCode);
    expect(favorite.type.key, isNot(FavoriteType.picacg.key));
    expect(favorite.target, '226885');
  });

  test('venera 写回的 ehentai 行 → 归回内置 E-Hentai 枚举', () {
    final favorite = FavoriteItem.fromDownloadedItem(
      _wrapped(sourceKey: 'ehentai', comicId: 'https://e-hentai.org/g/1/abc/'),
      coverPath: '',
    );
    expect(favorite.type.key, FavoriteType.ehentai.key);
    expect(favorite.target, 'https://e-hentai.org/g/1/abc/');
  });

  test('无 sourceRowJson 的包装层保持旧行为（Picacg）', () {
    final favorite = FavoriteItem.fromDownloadedItem(
      _wrapped(sourceKey: '', comicId: ''),
      coverPath: '',
    );
    expect(favorite.type.key, FavoriteType.picacg.key);
  });

  test('CustomDownloadedItem（JS 源）行为不变', () {
    final item = CustomDownloadedItem(
      id: 'js_x',
      name: 'x',
      subTitle: '',
      tags: const <String>[],
      sourceKey: 'custom_js_wnacg',
      sourceName: '绅士漫画',
      cover: '',
      comicId: '226885',
      chapters: const <String, String>{'1': '全部'},
      downloadedEps: const <int>[0],
    );
    final favorite = FavoriteItem.fromDownloadedItem(item, coverPath: '');
    expect(favorite.type.key, 'custom_js_wnacg'.hashCode);
    expect(favorite.target, '226885');
  });
}
