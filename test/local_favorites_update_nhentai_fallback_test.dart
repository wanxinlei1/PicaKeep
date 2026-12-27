// 124 §124.12：NHentai 收藏「更新信息 / 自动更新」的「内置 NH 失败 → 同站 JS
// 源 nhentai」降级。
//
// 用户 2026-12-26 真机：内置 NH 未登录 → `nhentai.net/g/<id>/` 被 Cloudflare
// challenge 拦下（403）；同一时间已登录的 JS 源 nhentai 的 API 200。
//
// 走真实 `updateLocalFavoritesCardInfo`（每源网络取数用注入的 fake 替换）：
// - 内置 NH 成功 → 仍走内置（不调用 JS 源）；
// - 内置 NH 失败 + JS 源已装启用 → 改走 `custom_js_nhentai` 并用其详情写回；
//   target 归一为纯数字（JS 源要作品 id，不是 `nhentai<id>`）；
// - 内置 NH 失败 + JS 源未装 / 停用 / 也失败 → 按原失败处理（不改写、不崩）；
// - 非 NH 源（JM）失败 → 即使同站 JS 源存在也不降级（只改「内置 NH」）。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_update.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';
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

const String _jsSourceKey = 'custom_js_nhentai';
const String _nhTarget = 'nhentai672089';

FavoriteItem _nhItem({String target = _nhTarget}) => FavoriteItem(
      target: target,
      name: '旧标题',
      coverPath: 'https://x.invalid/old-cover.jpg',
      author: '旧作者',
      type: FavoriteType.nhentai,
      tags: const <String>['原标签'],
    );

OnlineDetailInfo _info(
  String sourceKey, {
  required String target,
  required String title,
  String? author,
  String? coverPath,
  List<String> tags = const <String>[],
}) =>
    OnlineDetailInfo(
      sourceKey: sourceKey,
      target: target,
      title: title,
      author: author,
      coverPath: coverPath,
      tags: tags,
      fetchedAt: DateTime.utc(2026, 12, 26),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(clearOnlineDetailInfoCache);
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
    );
  }

  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  final savedRecording = LogManager.recordingEnabled;
  late Directory workspace;
  late Directory root;
  late List<ComicSource> savedSources;
  late List<String> savedSettings;
  var serial = 0;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('pk124_nh_fallback_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    LogManager.recordingEnabled = false;
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    LogManager.recordingEnabled = savedRecording;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用；不影响结论。
    }
  });

  setUp(() async {
    savedSources = List<ComicSource>.of(ComicSource.sources);
    savedSettings = List<String>.of(appdata.settings);
    // 内置 6 源是 `updateLocalFavoritesCardInfo` 识别「支持更新」的前提
    // （`comicSource.dart` 的 `favoriteData.loadComicInfo`），测试环境要显式注册。
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    root = await Directory('${workspace.path}/case-${serial++}').create();
    setManagedDataRootOverride(root.path);
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('A');
  });

  tearDown(() async {
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
        .exists()) {
      await closeCoverLifecycleFixture();
    }
  });

  /// 注册一个假 JS 源 nhentai（不建引擎；本文件只用到它的「已装 + 启用」身份）。
  void installJsNhentai() {
    ComicSource.sources.add(ComicSource.named(
      key: _jsSourceKey,
      name: 'nhentai',
      requiresLogin: false,
    ));
  }

  FavoriteItem? only() {
    final all = manager.getAllComics('A');
    return all.isEmpty ? null : all.single;
  }

  test('降级源判定：只认已安装且启用的同站 JS 源 custom_js_nhentai', () {
    expect(nhentaiBuiltInUpdateFallbackSourceKey(), isNull, reason: '未安装');
    installJsNhentai();
    expect(nhentaiBuiltInUpdateFallbackSourceKey(), _jsSourceKey);
    appdata.settings[comicSourceSettingsIndex] = ComicSourceSettings(
      enabled: const <String, bool>{_jsSourceKey: false},
    ).encode();
    expect(nhentaiBuiltInUpdateFallbackSourceKey(), isNull, reason: '已停用');
  });

  group('updateLocalFavoritesCardInfo · 内置 NH 失败 → 同站 JS nhentai', () {
    test('内置 NH 详情成功 → 仍走内置，不调用 JS 源', () async {
      await manager.addComic('A', _nhItem());
      installJsNhentai();
      final calls = <(String, String)>[];

      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls.add((sourceKey, target));
        if (sourceKey == 'nhentai') {
          return _info(
            'nhentai',
            target: '672089',
            title: '内置新标题',
            author: '内置新作者',
            coverPath: 'https://x.invalid/built-in.jpg',
            tags: const <String>['内置标签'],
          );
        }
        return _info(
          _jsSourceKey,
          target: 'js:custom_js_nhentai:672089',
          title: 'JS 新标题',
          author: 'JS 新作者',
          tags: const <String>['JS标签'],
        );
      }

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: <FavoriteItem>[only()!],
        onlineDetailInfoFetcher: fetcher,
      );

      expect(report.total, 1);
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      expect(calls, <(String, String)>[('nhentai', _nhTarget)],
          reason: '内置成功不得改道 JS 源');
      final after = only()!;
      expect(after.name, '内置新标题');
      expect(after.author, '内置新作者');
      expect(after.tags, <String>['内置标签']);
      expect(after.coverPath, 'https://x.invalid/built-in.jpg');
      expect(after.type.key, 6);
      expect(after.target, _nhTarget);
    });

    test('内置 NH 失败（未登录 → CF 403 challenge）→ 改走 JS 源并写回 JS 详情',
        () async {
      await manager.addComic('A', _nhItem());
      installJsNhentai();
      final calls = <(String, String)>[];

      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls.add((sourceKey, target));
        if (sourceKey == 'nhentai') {
          // 真机：内置 NH 未登录 → /g/<id>/ 被 Cloudflare challenge 403。
          return null;
        }
        expect(sourceKey, _jsSourceKey);
        expect(target, '672089',
            reason: 'JS 源要纯数字作品 id，不能把 nhentai 前缀塞给 JS 源');
        return _info(
          _jsSourceKey,
          target: 'js:custom_js_nhentai:672089',
          title: 'JS 新标题',
          author: 'JS 新作者',
          coverPath: 'https://x.invalid/js-cover.jpg',
          tags: const <String>['同人誌', '漢化'],
        );
      }

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: <FavoriteItem>[only()!],
        onlineDetailInfoFetcher: fetcher,
      );

      expect(report.total, 1);
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      expect(report.unsupported, 0);
      expect(calls, <(String, String)>[
        ('nhentai', _nhTarget),
        (_jsSourceKey, '672089'),
      ]);
      final after = only()!;
      expect(after.name, 'JS 新标题');
      expect(after.author, 'JS 新作者');
      expect(after.tags, <String>['同人誌', '漢化']);
      expect(after.coverPath, 'https://x.invalid/js-cover.jpg');
      expect(after.type.key, 6, reason: '收藏来源身份不变（仍是内置 NH 收藏）');
      expect(after.target, _nhTarget, reason: 'target 不得被降级改写');
    });

    test('裸数字 target（旧收藏形态）同样归一后交给 JS 源', () async {
      await manager.addComic('A', _nhItem(target: '672089'));
      installJsNhentai();
      final calls = <(String, String)>[];

      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls.add((sourceKey, target));
        if (sourceKey == 'nhentai') return null;
        return _info(_jsSourceKey, target: target, title: 'JS 新标题');
      }

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: <FavoriteItem>[only()!],
        onlineDetailInfoFetcher: fetcher,
      );

      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(calls, <(String, String)>[
        ('nhentai', '672089'),
        (_jsSourceKey, '672089'),
      ]);
      expect(only()!.name, 'JS 新标题');
    });

    test('内置 NH 失败 + JS nhentai 未安装 → 不降级，按失败处理且不改写', () async {
      await manager.addComic('A', _nhItem());
      // 不注册 JS 源。
      final calls = <(String, String)>[];

      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls.add((sourceKey, target));
        return null;
      }

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: <FavoriteItem>[only()!],
        onlineDetailInfoFetcher: fetcher,
      );

      expect(report.total, 1);
      expect(report.updated, 0);
      expect(report.failed, 1);
      expect(report.firstErrorMessage, '作品详情获取失败');
      expect(calls, <(String, String)>[('nhentai', _nhTarget)]);
      expect(only()!.name, '旧标题');
    });

    test('内置 NH 失败 + JS nhentai 已停用 → 不降级', () async {
      await manager.addComic('A', _nhItem());
      installJsNhentai();
      appdata.settings[comicSourceSettingsIndex] = ComicSourceSettings(
        enabled: const <String, bool>{_jsSourceKey: false},
      ).encode();
      final calls = <(String, String)>[];

      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls.add((sourceKey, target));
        return null;
      }

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: <FavoriteItem>[only()!],
        onlineDetailInfoFetcher: fetcher,
      );

      expect(report.failed, 1);
      expect(report.updated, 0);
      expect(calls, <(String, String)>[('nhentai', _nhTarget)]);
      expect(only()!.name, '旧标题');
    });

    test('内置 NH 与 JS nhentai 都失败 → 计入失败，不改写', () async {
      await manager.addComic('A', _nhItem());
      installJsNhentai();
      final calls = <(String, String)>[];

      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls.add((sourceKey, target));
        return null;
      }

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: <FavoriteItem>[only()!],
        onlineDetailInfoFetcher: fetcher,
      );

      expect(report.failed, 1);
      expect(report.updated, 0);
      expect(report.firstErrorMessage, '作品详情获取失败');
      expect(calls, <(String, String)>[
        ('nhentai', _nhTarget),
        (_jsSourceKey, '672089'),
      ]);
      expect(only()!.name, '旧标题');
    });

    test('非 NH 源（JM）失败不降级：即使 JS nhentai 可用也只请求内置 JM 一次', () async {
      await manager.addComic(
        'A',
        FavoriteItem(
          target: 'jm123',
          name: 'JM旧标题',
          coverPath: '',
          author: 'JM旧作者',
          type: FavoriteType.jm,
          tags: const <String>['原标签'],
        ),
      );
      installJsNhentai();
      final calls = <(String, String)>[];

      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls.add((sourceKey, target));
        return null;
      }

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: <FavoriteItem>[only()!],
        onlineDetailInfoFetcher: fetcher,
      );

      expect(report.failed, 1);
      expect(report.updated, 0);
      expect(calls, <(String, String)>[('jm', 'jm123')],
          reason: '只改内置 NH 站点，别把其它源导向 JS nhentai');
      expect(only()!.name, 'JM旧标题');
    });
  });
}
