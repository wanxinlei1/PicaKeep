// 本地收藏「更新信息」支持 JS 源的定向测试（116 号计划 P1-1）。
//
// 走真实 `updateLocalFavoritesCardInfo` → `favoriteSourceKeyForType` → JS 分支
// `acquireJsRuntime` → `runtime.detail` → `LocalFavoritesManager.updateComicInfo`；
// JS 引擎用假宿主（不建真引擎、不联网），本地库用临时目录。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/comic_source/js_source/dispatch.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_auto_update.dart';
import 'package:picakeep/foundation/local_favorites_update.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:shared_preferences/shared_preferences.dart';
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

const String _jsKey = 'jstest';
const String _sourceKey = 'custom_js_jstest';
const String _sourceName = 'JS测试源';

class _FakeJsHost extends JsEngineHost {
  _FakeJsHost(this.jsKey) : super(sourceKey: jsKey);

  final String jsKey;
  bool hasLoadInfo = true;
  final calls = <(String, List<Object?>)>[];

  /// `comic.loadInfo` 返回的详情；默认带详情全量 tags（Map 分桶形态）。
  ///
  /// 120 号计划：JS「更新信息」现在写详情全量 tags（不再传 null），默认就给
  /// 分桶 tags 以覆盖「Map 拍平」这一路；需要空 tags 的用例自行覆盖本字段。
  Map<String, Object?> detail = <String, Object?>{
    'id': 'work-7',
    'title': '新标题',
    'subTitle': '作者甲',
    'cover': 'https://x.invalid/new-cover.jpg',
    'tags': <String, Object?>{
      '分類': ['同人誌', '漢化'],
      '頁數': ['26P'],
    },
  };

  @override
  bool hasPath(String globalName, String path) {
    if (path == 'comic.loadInfo') return hasLoadInfo;
    if (path == 'comic.loadEp') return true;
    return false;
  }

  @override
  Object? callPath(
    String globalName,
    String path, [
    List<Object?> args = const <Object?>[],
  ]) {
    calls.add((path, List<Object?>.of(args)));
    if (path == 'comic.loadInfo') {
      final map = Map<String, Object?>.of(detail);
      map['id'] = args.isEmpty ? 'work-7' : '${args.first}';
      return map;
    }
    return <String, Object?>{};
  }
}

FavoriteItem _item(
  String target, {
  String name = '旧标题',
  String author = '旧作者',
  List<String> tags = const ['原标签'],
  int? typeKey,
}) =>
    FavoriteItem(
      target: target,
      name: name,
      coverPath: 'https://x.invalid/old-cover.jpg',
      author: author,
      type: FavoriteType(typeKey ?? 'custom_js_jstest'.hashCode),
      tags: List<String>.from(tags),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 120 §13：更新信息成功会把详情写入统一详情缓存（JS 成功 / 生产内置路径），
  // 每个用例前清空，避免跨用例命中缓存串扰请求计数。
  setUp(() {
    clearOnlineDetailInfoCache();
    // 124 §124.21：更新信息成功会写自动更新记录（prefs）；每个用例从空表开始。
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });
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
  late _FakeJsHost host;
  late JsSourceRuntime runtime;
  late ComicSource jsSource;
  var serial = 0;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('pk116_js_update_');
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

  /// 真实装载一份只含 jstest 的安装索引，并注册源与假运行时。
  Future<void> installJs() async {
    final record = JsSourceRecord(
      key: _jsKey,
      name: _sourceName,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );
    final dir = Directory(p.join(App.dataPath, 'js_sources'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'installations.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'version': 1,
        'sources': <String, Object?>{_jsKey: record.toJson()},
      }),
    );
    await JsSources.load(
      dataPath: Directory(App.dataPath),
      initJs: '// 测试用 init.js',
    );
    ComicSourceTypeRegistry.invalidateCaches();
    jsSource = ComicSource.named(
      key: _sourceKey,
      name: _sourceName,
      requiresLogin: false,
    );
    ComicSource.sources.add(jsSource);
    host = _FakeJsHost(_jsKey);
    runtime = JsSourceRuntime(
      record: record,
      host: host,
      store: JsSourceStore(Directory(p.join(workspace.path, 'store-$_jsKey'))),
    );
    JsSources.runtimes[_jsKey] = runtime;
  }

  setUp(() async {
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
    await installJs();
  });

  tearDown(() async {
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    ComicSource.sources.removeWhere((s) => s.key.startsWith('custom_js_'));
    JsSources.index.remove(_jsKey);
    JsSources.runtimes.remove(_jsKey);
    JsSources.resetStoreForTesting();
    disposeBudget(_jsKey);
    ComicSourceTypeRegistry.invalidateCaches();
    if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
        .exists()) {
      await closeCoverLifecycleFixture();
    }
  });

  FavoriteItem? only() {
    final all = manager.getAllComics('A');
    return all.isEmpty ? null : all.single;
  }

  group('favoriteSourceKeyForType：JS 源映射与护栏', () {
    test('归一后的裸 jsKey 哈希与未归一 JS 哈希都能映射到 custom_js_ 前缀', () async {
      // 真实落库形态：LocalFavoritesManager 写入经 storageTypeOf 归一为裸 hash。
      expect(ComicSourceTypeRegistry.storageTypeOf(
              SourceTypeDomain.favorite, 'custom_js_jstest'.hashCode),
          'jstest'.hashCode);
      expect(favoriteSourceKeyForType('jstest'.hashCode), _sourceKey);
      expect(favoriteSourceKeyForType('custom_js_jstest'.hashCode), _sourceKey);
      expect(supportsFavoriteInfoUpdate('jstest'.hashCode), isTrue);

      // 内置源映射保持原样。
      expect(favoriteSourceKeyForType(0), 'picacg');
      expect(favoriteSourceKeyForType(2), 'jm');
      expect(favoriteSourceKeyForType(6), 'nhentai');
      expect(favoriteSourceKeyForType(8), 'komiic');
      expect(favoriteSourceKeyForType(9), 'pixiv');
      expect(favoriteSourceKeyForType('Komiic'.hashCode), 'komiic');
      expect(favoriteSourceKeyForType('pixiv'.hashCode), 'pixiv');
      // 内置 copyManga（7）与撞内置旧 hash 仍不支持。
      expect(favoriteSourceKeyForType(7), isNull);
      expect(favoriteSourceKeyForType('copy_manga'.hashCode), isNull);
    });

    test('未装 JS 源 / 未知 type → null；不崩溃', () async {
      JsSources.index.remove(_jsKey);
      ComicSource.sources.remove(jsSource);
      expect(favoriteSourceKeyForType('jstest'.hashCode), isNull);
      expect(favoriteSourceKeyForType('custom_js_jstest'.hashCode), isNull);
      expect(favoriteSourceKeyForType(9999), isNull);
      expect(supportsFavoriteInfoUpdate('jstest'.hashCode), isFalse);
    });

    test('内置 Komiic 与同名 JS 源共存：8 / 旧 hash 仍走内置，新 JS 形态走 JS 源', () async {
      // 追加一个 jsKey='Komiic' 的 JS 源（与内置 Komiic 同名）。
      final record = JsSourceRecord(
        key: 'Komiic',
        name: '同名 JS 源',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      );
      final dir = Directory(p.join(App.dataPath, 'js_sources'));
      await File(p.join(dir.path, 'installations.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'version': 1,
          'sources': <String, Object?>{
            _jsKey: JsSourceRecord(
              key: _jsKey,
              name: _sourceName,
              version: '1.0.0',
              minAppVersion: '0.0.0',
              url: '',
              installedAt: DateTime.utc(2026),
            ).toJson(),
            'Komiic': record.toJson(),
          },
        }),
      );
      await JsSources.load(
        dataPath: Directory(App.dataPath),
        initJs: '// 测试用 init.js',
      );
      ComicSourceTypeRegistry.invalidateCaches();

      expect(favoriteSourceKeyForType(8), 'komiic',
          reason: '内置 Komiic 的枚举值 8 不得被同名 JS 源抢走');
      expect(favoriteSourceKeyForType('Komiic'.hashCode), 'komiic',
          reason: '内置 Komiic 旧 hash 不得被同名 JS 源抢走');
      expect(favoriteSourceKeyForType('custom_js_Komiic'.hashCode),
          'custom_js_Komiic',
          reason: '新 JS 收藏形态（custom_js_Komiic 哈希）仍应识别为 JS 源');
    });
  });

  group('updateLocalFavoritesCardInfo：JS 收藏更新', () {
    test('js: 包装 target：写回 name/author/coverPath，tags 写详情全量', () async {
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      // 真实落库形态：type 被 storageTypeOf 归一成裸 jsKey 哈希。
      final stored = only()!;
      expect(stored.type.key, 'jstest'.hashCode,
          reason: '前提：本地收藏写入把已装 JS 源的 type 归一成裸 jsKey 哈希');
      final targetBefore = stored.target;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(report.total, 1);
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      expect(report.unsupported, 0);

      final after = only()!;
      expect(after.name, '新标题');
      expect(after.author, '作者甲');
      expect(after.coverPath, 'https://x.invalid/new-cover.jpg');
      expect(after.tags, ['同人誌', '漢化', '26P'],
          reason: '120 号计划：JS「更新信息」写详情全量 tags（不再传 null）');
      expect(after.target, targetBefore, reason: 'target/type 不得被改写');
      expect(after.type.key, 'jstest'.hashCode);
      expect(host.calls.single.$1, 'comic.loadInfo');
      expect(host.calls.single.$2, ['work-7'], reason: '传给源的是剥包装后的作品 id');
    });

    test('裸 target（已下载页加收藏形态）：同样按 type 反查并更新成功', () async {
      await manager.addComic('A', _item('work-7', name: '旧标题'));
      final stored = only()!;
      expect(stored.target, 'work-7');
      expect(stored.type.key, 'jstest'.hashCode);

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      final after = only()!;
      expect(after.name, '新标题');
      expect(after.author, '作者甲');
      expect(after.tags, ['同人誌', '漢化', '26P']);
      expect(host.calls.single.$2, ['work-7']);
    });

    test('JS 详情无 tags：保留原 tags，其余字段照常写回', () async {
      host.detail = <String, Object?>{
        'id': 'work-7',
        'title': '新标题',
        'subTitle': '作者甲',
        'cover': 'https://x.invalid/new-cover.jpg',
      };
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      final after = only()!;
      expect(after.name, '新标题');
      expect(after.tags, ['原标签'], reason: '详情 tags 为空 → null 保留原值');
    });

    test('JS 详情 tags 仍走 sanitizeFavoriteTags（去空白/纯数字/去重）', () async {
      host.detail = <String, Object?>{
        'id': 'work-7',
        'title': '新标题',
        'subTitle': '作者甲',
        'cover': 'https://x.invalid/new-cover.jpg',
        'tags': <String>['26P', '123', '26P', ' 漢化 '],
      };
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(only()!.tags, ['26P', '漢化']);
    });

    test('缺 comic.loadInfo：计 unsupported，不写库', () async {
      host.hasLoadInfo = false;
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final before = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [before],
      );
      expect(report.updated, 0);
      expect(report.failed, 0);
      expect(report.unsupported, 1);
      expect(report.firstErrorMessage, isNull);
      final after = only()!;
      expect(after.name, '旧标题', reason: '缺 loadInfo 不应改写任何字段');
      expect(after.author, '旧作者');
      expect(after.coverPath, 'https://x.invalid/old-cover.jpg');
      expect(after.tags, ['原标签']);
      expect(host.calls, isEmpty, reason: 'detail 只做 hasPath 判定，不发 loadInfo 调用');
    });

    test('runtime 不可用（无运行时、无源文件）：计 failed 并带可读原因，不写库', () async {
      JsSources.runtimes.remove(_jsKey);
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final before = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [before],
      );
      expect(report.updated, 0);
      expect(report.unsupported, 0);
      expect(report.failed, 1);
      expect(report.firstErrorMessage, isNotNull);
      expect(report.firstErrorMessage!, contains('源文件缺失'),
          reason: '原因来自 jsRuntimeFailureMessage（源文件缺失）');
      final after = only()!;
      expect(after.name, '旧标题');
      expect(after.author, '旧作者');
      expect(after.tags, ['原标签']);
    });

    test('未装源：计 unsupported、不崩溃、不写库', () async {
      JsSources.index.remove(_jsKey);
      ComicSource.sources.remove(jsSource);
      JsSources.runtimes.remove(_jsKey);
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final before = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [before],
      );
      expect(report.total, 1);
      expect(report.updated, 0);
      expect(report.unsupported, 1);
      expect(report.failed, 0);
      final after = only()!;
      expect(after.name, '旧标题');
      expect(after.tags, ['原标签']);
    });

    test('全部 unsupported 的摘要文案提到「已安装的 JS 源」', () {
      const report = LocalFavoriteUpdateReport(
        total: 2,
        updated: 0,
        unsupported: 2,
        failed: 0,
        cancelled: false,
      );
      final summary = buildLocalFavoriteUpdateSummary(report);
      expect(summary, contains('已安装的 JS 源'));
      expect(summary, isNot(contains('仅支持 Picacg')));
    });
  });

  group('updateLocalFavoritesCardInfo：内置收藏写详情全量 tags（120 号计划）', () {
    /// 注册一个带 `loadComicInfo` 的假 jm 源；测试结束自动移除。
    void installBuiltInJm(
      Future<Res<FavoriteInfoPatch>> Function(String target) loadInfo,
    ) {
      final source = ComicSource.named(
        key: 'jm',
        name: 'JM 更新测试源',
        requiresLogin: false,
        favoriteData: FavoriteData(
          key: 'jm',
          title: 'JM 收藏',
          loadComic: (page, [folder]) async => const Res<List<BaseComic>>([]),
          loadComicInfo: loadInfo,
        ),
      );
      ComicSource.sources.add(source);
      addTearDown(() => ComicSource.sources.remove(source));
    }

    FavoriteItem jmItem() => FavoriteItem(
          target: '1466163',
          name: '旧标题',
          coverPath: 'https://x.invalid/old-cover.jpg',
          author: '旧作者',
          type: FavoriteType.jm,
          tags: const ['旧标签'],
        );

    test('tags 取详情全量（不是 patch.tags 的列表口径），name/author/cover 照旧',
        () async {
      installBuiltInJm((target) async => const Res<FavoriteInfoPatch>(
            FavoriteInfoPatch(
              name: 'JM 新标题',
              author: 'JM 新作者',
              tags: ['列表分类'],
              coverPath: 'https://x.invalid/jm-new.jpg',
            ),
          ));
      await manager.addComic('A', jmItem());
      final stored = only()!;
      final detailCalls = <(String, String)>[];

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailTagsFetcher: (sourceKey, target) async {
          detailCalls.add((sourceKey, target));
          return ['JM 详情A', 'JM 详情B'];
        },
      );
      expect(report.total, 1);
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      expect(report.unsupported, 0);

      final after = only()!;
      expect(after.name, 'JM 新标题');
      expect(after.author, 'JM 新作者');
      expect(after.coverPath, 'https://x.invalid/jm-new.jpg');
      expect(after.tags, ['JM 详情A', 'JM 详情B'],
          reason: '写详情全量，不是 patch.tags 的列表口径');
      expect(after.tags, isNot(contains('列表分类')));
      expect(detailCalls, [('jm', '1466163')],
          reason: '按 sourceKey + target 调详情取数');
    });

    test('详情取不到（null）：tags 传 null 保留原值；name/author/cover 照常更新',
        () async {
      installBuiltInJm((target) async => const Res<FavoriteInfoPatch>(
            FavoriteInfoPatch(
              name: 'JM 新标题',
              author: 'JM 新作者',
              tags: ['列表分类'],
              coverPath: 'https://x.invalid/jm-new.jpg',
            ),
          ));
      await manager.addComic('A', jmItem());
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailTagsFetcher: (_, __) async => null,
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      final after = only()!;
      expect(after.name, 'JM 新标题');
      expect(after.author, 'JM 新作者');
      expect(after.coverPath, 'https://x.invalid/jm-new.jpg');
      expect(after.tags, ['旧标签'],
          reason: '详情失败不写列表口径 tags，保留原值');
    });

    test('详情 tags 经 sanitize（纯数字/重复/空白被处理）', () async {
      installBuiltInJm((target) async => const Res<FavoriteInfoPatch>(
            FavoriteInfoPatch(name: 'JM 新标题', author: 'JM 新作者'),
          ));
      await manager.addComic('A', jmItem());
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailTagsFetcher: (_, __) async =>
            ['详情A', '123', '详情A', ' 详情B '],
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(only()!.tags, ['详情A', '详情B']);
    });

    test('patch 只有列表口径 tags、详情也没拿到：没有可写字段 → unsupported，不写库',
        () async {
      installBuiltInJm((target) async => const Res<FavoriteInfoPatch>(
            FavoriteInfoPatch(tags: ['列表分类']),
          ));
      await manager.addComic('A', jmItem());
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailTagsFetcher: (_, __) async => null,
      );
      expect(report.updated, 0);
      expect(report.unsupported, 1,
          reason: '列表口径 tags 不再写 + 详情 tags 没拿到 = 无可写字段');
      final after = only()!;
      expect(after.name, '旧标题');
      expect(after.tags, ['旧标签']);
    });

    test('loadComicInfo 失败：计 failed 且不调用详情 tags 取数（既有失败语义不变）',
        () async {
      installBuiltInJm((target) async =>
          const Res<FavoriteInfoPatch>.error('元数据请求失败'));
      await manager.addComic('A', jmItem());
      final stored = only()!;
      var detailCalled = false;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailTagsFetcher: (_, __) async {
          detailCalled = true;
          return ['x'];
        },
      );
      expect(report.updated, 0);
      expect(report.failed, 1);
      expect(report.firstErrorMessage, '元数据请求失败');
      expect(detailCalled, isFalse);
      expect(only()!.tags, ['旧标签']);
    });
  });

  group('updateLocalFavoritesCardInfo：生产路径 1 次详情请求（120 §13 T4）', () {
    /// 注册假 jm 源：`loadComicInfo` 只用于判支持，生产路径不应调用它。
    var loadComicInfoCalls = 0;

    void installBuiltInJm({
      Future<Res<FavoriteInfoPatch>> Function(String target)? loadInfo,
    }) {
      loadComicInfoCalls = 0;
      final source = ComicSource.named(
        key: 'jm',
        name: 'JM 生产路径测试源',
        requiresLogin: false,
        favoriteData: FavoriteData(
          key: 'jm',
          title: 'JM 收藏',
          loadComic: (page, [folder]) async => const Res<List<BaseComic>>([]),
          loadComicInfo: (target) async {
            loadComicInfoCalls++;
            if (loadInfo != null) return loadInfo(target);
            return const Res<FavoriteInfoPatch>.error('loadComicInfo 不应被生产路径调用');
          },
        ),
      );
      ComicSource.sources.add(source);
      addTearDown(() => ComicSource.sources.remove(source));
    }

    FavoriteItem jmItem(
      String target, {
      String name = '旧标题',
      List<String> tags = const ['旧标签'],
    }) =>
        FavoriteItem(
          target: target,
          name: name,
          coverPath: 'https://x.invalid/old-cover.jpg',
          author: '旧作者',
          type: FavoriteType.jm,
          tags: List<String>.of(tags),
        );

    OnlineDetailInfo dto({
      String target = '1466163',
      String? title = 'DTO 新标题',
      String? author = 'DTO 作者A, DTO 作者B',
      String? coverPath = 'https://x.invalid/dto-cover.jpg',
      List<String> tags = const ['DTO详情A', 'DTO详情B'],
    }) =>
        OnlineDetailInfo(
          sourceKey: 'jm',
          target: target,
          title: title,
          author: author,
          coverPath: coverPath,
          tags: tags,
          fetchedAt: DateTime(2026, 12, 20),
        );

    test('生产路径 1 次请求：DTO 写回 name/author/cover/tags；loadComicInfo 0 次调用', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163'));
      final stored = only()!;

      final calls = <(String, String)>[];
      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return dto();
        },
      );

      expect(calls, [('jm', '1466163')]);
      expect(report.total, 1);
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      expect(report.unsupported, 0);

      final after = only()!;
      expect(after.name, 'DTO 新标题');
      expect(after.author, 'DTO 作者A, DTO 作者B',
          reason: 'author 来自 DTO（不再从 loadComicInfo 的 patch 取）');
      expect(after.coverPath, 'https://x.invalid/dto-cover.jpg');
      expect(after.tags, ['DTO详情A', 'DTO详情B']);
      expect(loadComicInfoCalls, 0,
          reason: '生产路径只把 loadComicInfo 当能力判定，不调用它');
      expect(onlineDetailInfoCacheSize, 1, reason: '成功 DTO 写入统一缓存');
    });

    test('缓存命中 0 次请求：先 put 统一 DTO → 更新直接命中，fetcher 0 次', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163'));
      final stored = only()!;
      final cached = dto(
        title: '缓存标题',
        author: '缓存作者',
        coverPath: 'https://x.invalid/cached.jpg',
        tags: const ['缓存详情'],
      );
      expect(putOnlineDetailInfo(cached), isTrue);

      var calls = 0;
      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: (_, __) async {
          calls++;
          return null;
        },
      );
      expect(calls, 0);
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      final after = only()!;
      expect(after.name, '缓存标题');
      expect(after.author, '缓存作者');
      expect(after.coverPath, 'https://x.invalid/cached.jpg');
      expect(after.tags, ['缓存详情']);
      expect(loadComicInfoCalls, 0);
    });

    test('同进程连续两次更新：累计 1 次请求、第 2 次 0 次并写回 DTO', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163'));
      final stored = only()!;
      var calls = 0;
      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls++;
        return dto();
      }

      final first = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: fetcher,
      );
      expect(calls, 1);
      expect(first.updated, 1, reason: 'firstError=${first.firstErrorMessage}');
      expect(onlineDetailInfoCacheSize, 1);

      // 手动改掉库中 name，使第二次更新有可写差异。
      expect(
        await manager.updateComicInfo('A', '1466163', FavoriteType.jm.key,
            name: '被手动改成别的'),
        isTrue,
      );

      final second = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [only()!],
        onlineDetailInfoFetcher: fetcher,
      );
      expect(calls, 1, reason: '第 2 次命中 TTL 缓存 → 0 次请求（累计仍 1 次）');
      expect(second.updated, 1,
          reason: 'firstError=${second.firstErrorMessage}');
      expect(only()!.name, 'DTO 新标题', reason: '命中缓存的 DTO 写回');

      // 若库内已与 DTO 完全一致 → 三态返回 unchanged：幂等成功（「已是最新」），
      // 不再算失败（89 §15 T8 修复「已更新 0 条，2 条更新失败：本地记录未找到」）。
      final third = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [only()!],
        onlineDetailInfoFetcher: fetcher,
      );
      expect(calls, 1);
      expect(third.updated, 0);
      expect(third.unchanged, 1);
      expect(third.failed, 0);
      expect(third.firstErrorMessage, isNull);
      expect(buildLocalFavoriteUpdateSummary(third), contains('已是最新'));
    });

    test('详情失败（null）→ failed=1、统一文案、库不变', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163'));
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: (_, __) async => null,
      );
      expect(report.updated, 0);
      expect(report.failed, 1);
      expect(report.unsupported, 0);
      expect(report.firstErrorMessage, '作品详情获取失败');
      final after = only()!;
      expect(after.name, '旧标题');
      expect(after.author, '旧作者');
      expect(after.tags, ['旧标签']);
      expect(loadComicInfoCalls, 0);
    });

    test('fetcher 抛异常 → failed 且不中断后续条目', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163'));
      await manager.addComic('A', jmItem('1466164'));
      final stored = manager.getAllComics('A');

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: stored,
        onlineDetailInfoFetcher: (sourceKey, target) async {
          if (target == '1466163') throw StateError('boom');
          return dto(target: target, title: '后一条标题');
        },
      );
      expect(report.total, 2);
      expect(report.failed, 1);
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(report.firstErrorMessage, '作品详情获取失败');
      final all = manager.getAllComics('A');
      final first = all.firstWhere((c) => c.target == '1466163');
      final second = all.firstWhere((c) => c.target == '1466164');
      expect(first.name, '旧标题', reason: '异常条目不写库');
      expect(second.name, '后一条标题', reason: '后续条目照常更新');
    });

    test('非法 target（jm-abc）：注册假 jm 源后仍不调 fetcher（0 次）→ failed', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('jm-abc'));
      final stored = only()!;
      var calls = 0;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: (_, __) async {
          calls++;
          return dto(target: 'jm-abc');
        },
      );
      expect(calls, 0, reason: 'canonical 非法 → 统一入口直接 null、不发请求');
      expect(report.failed, 1);
      expect(report.unsupported, 0);
      expect(report.firstErrorMessage, '作品详情获取失败');
      expect(only()!.name, '旧标题');
      expect(loadComicInfoCalls, 0);
    });

    test('空 tags 的 DTO（有 title/author/cover）→ updated、tags 保留原值、不缓存', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163', tags: const ['原标签']));
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: (_, __) async => dto(tags: const []),
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      expect(report.unsupported, 0);
      final after = only()!;
      expect(after.name, 'DTO 新标题');
      expect(after.author, 'DTO 作者A, DTO 作者B');
      expect(after.coverPath, 'https://x.invalid/dto-cover.jpg');
      expect(after.tags, ['原标签'], reason: '空 tags → 传 null 保留原值，不 failed');
      expect(onlineDetailInfoCacheSize, 0, reason: '空 tags DTO 不入缓存');
    });

    test('全字段空 + 空 tags 的 DTO → unsupported，不写库', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163'));
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: (_, __) async => dto(
          title: null,
          author: null,
          coverPath: null,
          tags: const [],
        ),
      );
      expect(report.updated, 0);
      expect(report.unsupported, 1);
      expect(report.failed, 0);
      expect(report.firstErrorMessage, isNull);
      final after = only()!;
      expect(after.name, '旧标题');
      expect(after.author, '旧作者');
      expect(after.tags, ['旧标签']);
    });

    test('详情成功但仅 tags 非空（旧 S5 边界）：新生产路径 → updated 写 tags', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163'));
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: (_, __) async => dto(
          title: null,
          author: null,
          coverPath: null,
          tags: const ['仅详情标签'],
        ),
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(report.unsupported, 0);
      expect(report.failed, 0);
      final after = only()!;
      expect(after.tags, ['仅详情标签'], reason: '仅 tags 非空也应写回（旧 S5 边界已有意修正）');
      expect(after.name, '旧标题');
      expect(after.author, '旧作者');
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('tags 经 sanitizeFavoriteTags（纯数字/重复/空白被处理）', () async {
      installBuiltInJm();
      await manager.addComic('A', jmItem('1466163'));
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailInfoFetcher: (_, __) async =>
            dto(tags: const ['详情A', '123', '详情A', ' 详情B ']),
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(only()!.tags, ['详情A', '详情B']);
    });

    test('JS 分支成功写缓存：随后 fetchOnlineDetailTags 命中、host 不再 loadInfo', () async {
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;
      expect(onlineDetailInfoCacheSize, 0);

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(onlineDetailInfoCacheSize, 1, reason: 'JS 更新成功后写统一缓存');
      final callsAfterUpdate = host.calls.length;

      final tags = await fetchOnlineDetailTags(
        sourceKey: _sourceKey,
        target: 'js:$_sourceKey:work-7',
      );
      expect(tags, ['同人誌', '漢化', '26P']);
      expect(host.calls.length, callsAfterUpdate,
          reason: '随后收藏后台补全经统一入口命中缓存 → 不再调 comic.loadInfo');

      final info = await fetchOnlineDetailInfo(
        sourceKey: _sourceKey,
        target: 'work-7',
      );
      expect(info, isNotNull);
      expect(info!.target, 'js:custom_js_jstest:work-7');
      expect(info.title, '新标题');
      expect(info.author, '作者甲', reason: 'uploader ?? subTitle');
      expect(info.tags, ['同人誌', '漢化', '26P']);
      expect(host.calls.length, callsAfterUpdate);
    });
  });

  group('updateLocalFavoritesCardInfo：JS 更新复用统一缓存（120 §13 G4-S1）', () {
    test('首次未命中 1 次 runtime.detail 并写缓存；移除运行时后第二次更新命中 0 次详情、字段与 tags 正确',
        () async {
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;
      expect(onlineDetailInfoCacheSize, 0);

      final first = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(first.updated, 1, reason: 'firstError=${first.firstErrorMessage}');
      expect(first.failed, 0);
      expect(first.unsupported, 0);
      expect(onlineDetailInfoCacheSize, 1);
      expect(host.calls.where((c) => c.$1 == 'comic.loadInfo').length, 1,
          reason: '首次未命中缓存：1 次 runtime.detail（comic.loadInfo）');

      // 手动改库制造可写差异；第二次更新应完全由缓存 DTO 写回。
      expect(
        await manager.updateComicInfo(
            'A', stored.target, stored.type.key,
            name: '被手动改成别的'),
        isTrue,
      );
      // 移除运行时：若第二次仍试图 acquire / detail，会因源文件缺失计 failed；
      // 命中缓存路径不 acquire、不调详情，仍应 updated。
      JsSources.runtimes.remove(_jsKey);

      final second = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [only()!],
      );
      expect(second.updated, 1,
          reason: 'firstError=${second.firstErrorMessage}');
      expect(second.failed, 0);
      expect(second.unsupported, 0);
      expect(host.calls.where((c) => c.$1 == 'comic.loadInfo').length, 1,
          reason: '第二次命中缓存：0 次 runtime.detail（comic.loadInfo 仍 1 次）');
      expect(onlineDetailInfoCacheSize, 1, reason: '命中直接写库，不重写缓存');
      final after = only()!;
      expect(after.name, '新标题');
      expect(after.author, '作者甲');
      expect(after.coverPath, 'https://x.invalid/new-cover.jpg');
      expect(after.tags, ['同人誌', '漢化', '26P']);
    });

    test('TTL 过期缓存不命中 → 再取 1 次并刷新；随后再次更新命中 0 次', () async {
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;
      final sixMinutesAgo = DateTime.now().subtract(const Duration(minutes: 6));
      final stale = OnlineDetailInfo(
        sourceKey: _sourceKey,
        target: 'js:$_sourceKey:work-7',
        title: '过期标题',
        author: '过期作者',
        coverPath: 'https://x.invalid/stale.jpg',
        uploader: '过期上传者',
        tags: const ['过期标签'],
        fetchedAt: sixMinutesAgo,
      );
      expect(putOnlineDetailInfo(stale, now: sixMinutesAgo), isTrue);
      expect(onlineDetailInfoCacheSize, 1);
      expect(
        peekOnlineDetailInfo(sourceKey: _sourceKey, target: stored.target),
        isNull,
        reason: '6 分钟前的缓存已过期（peek 只读 + TTL 懒淘汰）',
      );
      expect(onlineDetailInfoCacheSize, 0);

      final first = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(first.updated, 1, reason: 'firstError=${first.firstErrorMessage}');
      expect(first.failed, 0);
      expect(host.calls.where((c) => c.$1 == 'comic.loadInfo').length, 1,
          reason: '过期不命中 → 1 次 runtime.detail 重新取数');
      expect(onlineDetailInfoCacheSize, 1, reason: '重新取数成功后写缓存');
      final afterFirst = only()!;
      expect(afterFirst.name, '新标题', reason: '不写回过期 DTO');
      expect(afterFirst.author, '作者甲');
      expect(afterFirst.tags, ['同人誌', '漢化', '26P']);
      expect(
        peekOnlineDetailInfo(sourceKey: _sourceKey, target: stored.target)!
            .title,
        '新标题',
        reason: '刷新后的缓存是新详情',
      );

      expect(
        await manager.updateComicInfo(
            'A', stored.target, stored.type.key,
            name: '被手动改成别的'),
        isTrue,
      );
      final second = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [only()!],
      );
      expect(second.updated, 1,
          reason: 'firstError=${second.firstErrorMessage}');
      expect(host.calls.where((c) => c.$1 == 'comic.loadInfo').length, 1,
          reason: '刷新后的缓存在 TTL 内命中 → 0 次额外详情请求');
      expect(only()!.name, '新标题');
    });

    test('命中缓存但 sanitize 后空 tags：tags 保留原值、其它字段按旧 JS 口径更新（0 次详情）',
        () async {
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;
      // 非空 tags 才能入缓存；sanitize 后（纯数字/空白/重复）为空 → tags 传 null。
      final cached = OnlineDetailInfo(
        sourceKey: _sourceKey,
        target: 'js:$_sourceKey:work-7',
        title: '缓存标题',
        author: '缓存作者（不采用）',
        coverPath: 'https://x.invalid/cached-cover.jpg',
        uploader: null,
        subTitle: ' 缓存副标题 ',
        tags: const ['123', '  ', '123'],
        fetchedAt: DateTime.now(),
      );
      expect(putOnlineDetailInfo(cached), isTrue);

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      expect(report.unsupported, 0);
      expect(host.calls, isEmpty, reason: '命中缓存 → 0 次 acquire / runtime.detail');
      final after = only()!;
      expect(after.name, '缓存标题');
      expect(after.author, '缓存副标题',
          reason: 'author=(uploader ?? subTitle).trim()，与旧 JS 分支同口径');
      expect(after.coverPath, 'https://x.invalid/cached-cover.jpg');
      expect(after.tags, ['原标签'], reason: 'sanitize 后为空 → tags 传 null 保留原值');
    });

    test('命中缓存但 sanitize 后空 tags 且无其它可写字段 → unsupported，不写库', () async {
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;
      final cached = OnlineDetailInfo(
        sourceKey: _sourceKey,
        target: 'js:$_sourceKey:work-7',
        tags: const ['123'],
        fetchedAt: DateTime.now(),
      );
      expect(putOnlineDetailInfo(cached), isTrue);

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(report.updated, 0);
      expect(report.unsupported, 1,
          reason: 'patch 全空 → 与旧 JS 分支同口径 unsupported');
      expect(report.failed, 0);
      expect(report.firstErrorMessage, isNull);
      expect(host.calls, isEmpty);
      final after = only()!;
      expect(after.name, '旧标题');
      expect(after.author, '旧作者');
      expect(after.coverPath, 'https://x.invalid/old-cover.jpg');
      expect(after.tags, ['原标签']);
    });

    test('命中缓存口径：title/cover 空白已是 null 保留原值；author 取上传者；tags 经 sanitize',
        () async {
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;
      final cached = OnlineDetailInfo(
        sourceKey: _sourceKey,
        target: 'work-7',
        author: '不应直接采用',
        uploader: '  上传者乙 ',
        subTitle: '副标题',
        tags: const [' 26P ', '123', '26P'],
        fetchedAt: DateTime.now(),
      );
      expect(putOnlineDetailInfo(cached), isTrue);

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(host.calls, isEmpty);
      final after = only()!;
      expect(after.name, '旧标题', reason: 'DTO.title 为 null → name 传 null 保留原值');
      expect(after.author, '上传者乙',
          reason: 'author=(uploader ?? subTitle).trim()，不取 DTO.author');
      expect(after.coverPath, 'https://x.invalid/old-cover.jpg',
          reason: 'DTO.coverPath 为 null → coverPath 传 null 保留原值');
      expect(after.tags, ['26P'], reason: 'tags 仍经 sanitizeFavoriteTags');
    });
  });

  // ── 124 §124.21：更新信息成功 → 写自动更新「成功记录」 ─────────────────────
  group('124 §124.21：更新信息成功写自动更新记录', () {
    test('JS 源 updated / unchanged 都写成功记录（key 与自动队列一致）', () async {
      await manager.addComic(
          'A', _item('js:custom_js_jstest:work-7', name: '旧标题'));
      final stored = only()!;
      final key = localFavoriteAutoUpdateRecordKey('A', stored);

      final before = DateTime.now();
      final first = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
      );
      final after = DateTime.now();
      expect(first.updated, 1, reason: 'firstError=${first.firstErrorMessage}');
      expect(first.failed, 0);

      var records = await loadLocalFavoriteAutoUpdateRecords();
      expect(records[key], isNotNull, reason: 'JS updated 成功应写自动更新记录');
      expect(records[key]!.succeeded, isTrue);
      expect(records[key]!.lastAttemptAt.isBefore(before), isFalse);
      expect(records[key]!.lastAttemptAt.isAfter(after), isFalse);
      expect(
        localFavoriteNeedsAutoUpdate(only()!, record: records[key], now: after),
        isFalse,
      );

      // 清空记录后再更新一次（详情命中统一缓存 → unchanged），同样要写成功记录。
      SharedPreferences.setMockInitialValues(<String, Object>{});
      expect(await loadLocalFavoriteAutoUpdateRecords(), isEmpty);
      final second = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [only()!],
      );
      expect(second.unchanged, 1,
          reason: 'firstError=${second.firstErrorMessage}');
      expect(second.updated, 0);
      records = await loadLocalFavoriteAutoUpdateRecords();
      expect(records[key], isNotNull, reason: 'JS unchanged 成功也应写自动更新记录');
      expect(records[key]!.succeeded, isTrue);
    });

    test('旧兼容分支（注入 onlineDetailTagsFetcher）updated 成功也写成功记录', () async {
      final source = ComicSource.named(
        key: 'jm',
        name: 'JM 更新测试源',
        requiresLogin: false,
        favoriteData: FavoriteData(
          key: 'jm',
          title: 'JM 收藏',
          loadComic: (page, [folder]) async => const Res<List<BaseComic>>([]),
          loadComicInfo: (target) async => const Res<FavoriteInfoPatch>(
                FavoriteInfoPatch(
                  name: 'JM 新标题',
                  author: 'JM 新作者',
                  coverPath: 'https://x.invalid/jm-new.jpg',
                ),
              ),
        ),
      );
      ComicSource.sources.add(source);
      addTearDown(() => ComicSource.sources.remove(source));
      final comic = FavoriteItem(
        target: '1466163',
        name: '旧标题',
        coverPath: 'https://x.invalid/old-cover.jpg',
        author: '旧作者',
        type: FavoriteType.jm,
        tags: const ['旧标签'],
      );
      await manager.addComic('A', comic);
      final stored = only()!;

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [stored],
        onlineDetailTagsFetcher: (sourceKey, target) async => ['JM 详情A'],
      );
      expect(report.updated, 1,
          reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      final records = await loadLocalFavoriteAutoUpdateRecords();
      final key = localFavoriteAutoUpdateRecordKey('A', stored);
      expect(records[key], isNotNull, reason: '旧兼容分支 updated 成功也应写自动更新记录');
      expect(records[key]!.succeeded, isTrue);
      expect(
        localFavoriteNeedsAutoUpdate(only()!,
            record: records[key], now: DateTime.now()),
        isFalse,
      );
    });
  });
}
