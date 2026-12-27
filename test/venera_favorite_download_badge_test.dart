/// 89 §14.16：venera 匹配写回后收藏条目的「已下载」命中 + 收藏封面请求头。
///
/// 两个真机反馈的回归防线：
/// 1. 暂存行主键 `venera_<sha1>` 与收藏候选（`nhentai123` 一类真实下载 id 形态）
///    对不上 → 用「写回身份键」把两侧接上；
/// 2. 内置 nhentai 停用、JS nhentai 源启用时，收藏封面不应因「源停用」被直接拒绝。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// 可注入 `isEnabled` 的假源（生产源从全局设置读，测试不方便逐个改设置）。
class _FakeSource extends ComicSource {
  _FakeSource({
    required String key,
    required String name,
    required this.enabled,
    Map<String, String>? headers,
  }) : super.named(
          key: key,
          name: name,
          imageHeadersBuilder: headers == null
              ? null
              : (BaseComic comic) => Map<String, String>.from(headers),
        );

  final bool enabled;

  @override
  bool get isEnabled => enabled;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')));

  // ── 问题 1：候选与本地库命中 ──────────────────────────────────────────────
  group('问题 1：写回身份键（候选 + 本地库别名）', () {
    test('nhentai 收藏候选包含写回键（type=6 内置）', () {
      final item = FavoriteItem(
        target: '687575',
        name: 'n',
        coverPath: '',
        author: '',
        type: FavoriteType.nhentai,
        tags: const [],
      );
      final candidates = item.candidateDownloadIds();
      expect(candidates, contains('nhentai687575'));
      expect(candidates, contains(favoriteDownloadWritebackKey('nhentai', '687575')));
      // 不破坏「first 是旧口径」的既有权重：写回键只能在末尾。
      expect(candidates.first, '687575');
    });

    test('带前缀的 nhentai target 归一后也生成同一写回键', () {
      final item = FavoriteItem(
        target: 'nhentai687575',
        name: 'n',
        coverPath: '',
        author: '',
        type: FavoriteType.nhentai,
        tags: const [],
      );
      expect(
        item.candidateDownloadIds(),
        contains(favoriteDownloadWritebackKey('nhentai', '687575')),
      );
    });

    test('写回行 sourceKey 为 JS 旧口径（custom_nhentai）时键归一后一致', () {
      // 写回侧：详情源 custom_js_nhentai → veneraDownloadSourceKeyForDetailSource
      // 落 `custom_nhentai`；normalizeSourceKey 剥前缀 → nhentai。
      expect(
        favoriteDownloadWritebackKey('custom_nhentai', '687575'),
        favoriteDownloadWritebackKey('nhentai', '687575'),
      );
      expect(
        favoriteDownloadWritebackKey('custom_js_nhentai', '687575'),
        favoriteDownloadWritebackKey('nhentai', '687575'),
      );
    });

    test('EH 收藏只存 gid-token 时不生成写回键（宁缺勿错）', () {
      final item = FavoriteItem(
        target: '2009163-61926e092e',
        name: 'n',
        coverPath: '',
        author: '',
        type: FavoriteType.ehentai,
        tags: const [],
      );
      final keys = item
          .candidateDownloadIds()
          .where((id) => id.startsWith('pk-fav-wb::'));
      expect(keys, isEmpty);
    });

    test('声明式引用 / 本地引用不生成写回键', () {
      for (final target in <String>[
        'declarative://install-1/comic-9',
        'local_work::abc',
        'local_download::current_download::venera_x',
      ]) {
        final item = FavoriteItem(
          target: target,
          name: 'n',
          coverPath: '',
          author: '',
          type: FavoriteType.jm,
          tags: const [],
        );
        expect(
          item.candidateDownloadIds().where((id) => id.startsWith('pk-fav-wb::')),
          isEmpty,
          reason: 'target=$target 不应生成写回键',
        );
      }
    });

    test('不同源/不同作品不会生成相同写回键（防误报）', () {
      expect(favoriteDownloadWritebackKey('nhentai', '687575'),
          isNot(favoriteDownloadWritebackKey('jm', '687575')));
      expect(favoriteDownloadWritebackKey('nhentai', '687575'),
          isNot(favoriteDownloadWritebackKey('nhentai', '687576')));
      expect(favoriteDownloadWritebackKey('', '1'), isEmpty);
      expect(favoriteDownloadWritebackKey('nhentai', '  '), isEmpty);
    });

    test('Komiic 收藏也生成写回键（内置 8 与旧 hash 形态，大小写归一）', () {
      // 写回侧（veneraDownloadSourceKeyForDetailSource）对内置源统一小写：
      // 写回行的 sourceKey 是 'komiic'。
      expect(favoriteDownloadWritebackKey('komiic', '12345'),
          'pk-fav-wb::komiic::12345');
      final builtin = FavoriteItem(
        target: 'komiic12345',
        name: 'k',
        coverPath: '',
        author: '',
        type: FavoriteType.komiic,
        tags: const [],
      );
      expect(
        builtin.candidateDownloadIds(),
        contains(favoriteDownloadWritebackKey('komiic', '12345')),
      );
      // 旧落库形态（'Komiic'.hashCode）：历史别名回 'Komiic'（大写），
      // 与写回行的 'komiic' 不同 → 需按内置源小写归一后才对得上。
      final legacy = FavoriteItem(
        target: 'Komiic-12345',
        name: 'k',
        coverPath: '',
        author: '',
        type: FavoriteType('Komiic'.hashCode),
        tags: const [],
      );
      expect(
        legacy.candidateDownloadIds(),
        contains(favoriteDownloadWritebackKey('komiic', '12345')),
      );
    });

    group('本地库扫描：写回行被收藏候选命中', () {
      late Directory workspace;
      late Directory root;
      late List<String> savedSettings;
      late String savedMode;
      late PathProviderPlatform savedPaths;
      final manager = LocalLibraryManager();
      var fixture = 0;

      setUpAll(() async {
        savedSettings = List.of(appdata.settings);
        savedMode = managedDataSourceMode;
        savedPaths = PathProviderPlatform.instance;
        workspace = await Directory.systemTemp.createTemp('pk1416_badge_');
        PathProviderPlatform.instance = _Paths(workspace.path);
        await App.init(dataPathOverride: p.join(workspace.path, 'data'));
      });

      setUp(() async {
        root = await Directory(p.join(workspace.path, 'root_${fixture++}'))
            .create(recursive: true);
        appdata.settings[22] = root.path;
        appdata.settings[localLibraryShowAllDatabaseRecordsSettingIndex] = '0';
        setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      });

      tearDownAll(() async {
        LocalTrashStore.instance.dispose();
        appdata.settings
          ..clear()
          ..addAll(savedSettings);
        setManagedDataSourceMode(savedMode);
        PathProviderPlatform.instance = savedPaths;
        await workspace.delete(recursive: true);
      });

      Future<void> image(String dirName) async {
        final dir = Directory(p.join(root.path, dirName));
        await dir.create(recursive: true);
        await File(p.join(dir.path, '1.jpg')).writeAsBytes([1, 2, 3]);
      }

      Future<void> record(
        String directory, {
        required String id,
        required Map<String, Object?> json,
      }) async {
        final db = sqlite3.open(p.join(root.path, 'download.db'));
        try {
          db.execute(
              'CREATE TABLE IF NOT EXISTS download (id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)');
          db.execute('INSERT OR REPLACE INTO download VALUES (?,?,?,?,?,?,?)', [
            id,
            directory,
            '',
            1710000000000,
            directory,
            1.0,
            jsonEncode(json),
          ]);
        } finally {
          db.dispose();
        }
      }

      Map<String, Object?> writebackJson({
        required String id,
        required String directory,
        required String sourceKey,
        required String comicId,
      }) =>
          <String, Object?>{
            'id': id,
            'name': directory,
            'subTitle': '作者',
            'tags': <String>['tag'],
            'sourceKey': sourceKey,
            'sourceName': '来源',
            'cover': '',
            'comicId': comicId,
            'comicSize': 1.0,
            'downloadedEps': <int>[0],
            'chapters': <String, String>{'0': '全部'},
            'pageCount': 10,
          };

      test('写回后的 venera 行（id=venera_xxx、json.sourceKey=nhentai）被收藏候选命中',
          () async {
        await image('默认-测试已下载');
        await record(
          '默认-测试已下载',
          id: 'venera_0123456789abcdef',
          json: writebackJson(
            id: 'venera_0123456789abcdef',
            directory: '默认-测试已下载',
            sourceKey: 'nhentai',
            comicId: '687575',
          ),
        );

        await manager.refresh();
        final favorite = FavoriteItem(
          target: '687575',
          name: 'n',
          coverPath: '',
          author: '',
          type: FavoriteType.nhentai,
          tags: const [],
        );
        final hit =
            manager.findCachedByCandidates(favorite.candidateDownloadIds());
        expect(hit, isNotNull, reason: '写回后的 venera 行应能被收藏候选命中');
        expect(hit!.id, contains('venera_0123456789abcdef'));
        // 真实下载 id 形态依旧命中不了（正是原 bug 的形态）。
        expect(manager.findCachedById('nhentai687575'), isNull);
      });

      test('未写回的行（sourceKey=venera_import、无 comicId）不被命中，不误报', () async {
        await image('未匹配作品');
        await record(
          '未匹配作品',
          id: 'venera_ffffffffffffffff',
          json: writebackJson(
            id: 'venera_ffffffffffffffff',
            directory: '未匹配作品',
            sourceKey: 'venera_import',
            comicId: '',
          ),
        );

        await manager.refresh();
        final favorite = FavoriteItem(
          target: '687575',
          name: 'n',
          coverPath: '',
          author: '',
          type: FavoriteType.nhentai,
          tags: const [],
        );
        expect(manager.findCachedByCandidates(favorite.candidateDownloadIds()),
            isNull);
        // 编号不同也不串：另一部同源作品不应命中这部作品。
        final other = FavoriteItem(
          target: '123456',
          name: 'n',
          coverPath: '',
          author: '',
          type: FavoriteType.nhentai,
          tags: const [],
        );
        expect(manager.findCachedByCandidates(other.candidateDownloadIds()),
            isNull);
      });

      test('真实 VeneraMatchWriter 写回后（只改 json、id 仍是 venera_xxx）→ 收藏候选命中',
          () async {
        const rowId = 'venera_aaaaaaaaaaaaaaaa';
        await image('写回端到端');
        await record(
          '写回端到端',
          id: rowId,
          json: <String, Object?>{
            'id': rowId,
            'name': '写回端到端',
            'subTitle': '',
            'tags': <String>[],
            'sourceKey': 'venera_import',
            'sourceName': 'Venera 导入',
            'cover': '',
            'comicId': '',
            'comicSize': 1.0,
            'downloadedEps': <int>[0],
            'chapters': <String, String>{'0': '全部'},
          },
        );

        final writer = VeneraMatchWriter();
        final result = writer.writeDownload(
          rootPath: root.path,
          entryId: rowId,
          writeback: const VeneraMatchDownloadWriteback(
            sourceKey: 'nhentai',
            comicId: '687575',
            sourceName: 'nhentai',
            tags: <String>['tag'],
            pageCount: 10,
          ),
        );
        expect(result.ok, isTrue, reason: result.errorMessage);

        await manager.refresh();
        final favorite = FavoriteItem(
          target: '687575',
          name: 'n',
          coverPath: '',
          author: '',
          type: FavoriteType.nhentai,
          tags: const [],
        );
        final hit =
            manager.findCachedByCandidates(favorite.candidateDownloadIds());
        expect(hit, isNotNull, reason: '真实写回后收藏候选应命中 venera 行');
        expect(hit!.id, contains(rowId));
      });
    });
  });

  // ── 问题 2：收藏封面请求头 ───────────────────────────────────────────────
  group('问题 2：favoriteCoverRequestHeaders', () {
    final nhHeaders = <String, String>{'Referer': 'https://nhentai.net/'};

    Map<String, String>? call(
      ComicSource? Function(String) find, {
      bool declared = false,
      CoverIdentity? identity,
    }) =>
        favoriteCoverRequestHeaders(
          declared: declared,
          coverIdentity: identity ?? CoverIdentity.fromSource('nhentai', '687575'),
          url: 'https://t1.nhentai.net/galleries/1/cover.jpg',
          name: 'n',
          author: '',
          target: '687575',
          tags: const [],
          findSource: find,
        );

    test('声明式引用 → null（由 runtime 自己处理封面）', () {
      expect(call((_) => null, declared: true), isNull);
    });

    test('身份未知 → 空表（不阻断请求）', () {
      expect(
        favoriteCoverRequestHeaders(
          declared: false,
          coverIdentity: null,
          url: 'https://x/y.jpg',
          name: 'n',
          author: '',
          target: '',
          tags: const [],
          findSource: (_) => null,
        ),
        isEmpty,
      );
    });

    test('源启用 → 用源自己的图片头', () {
      final enabled = _FakeSource(
          key: 'nhentai', name: 'NH', enabled: true, headers: nhHeaders);
      expect(call((_) => enabled), nhHeaders);
    });

    test('内置源停用且无等价 JS 源 → null（维持停用不联网）', () {
      final disabled =
          _FakeSource(key: 'nhentai', name: 'NH', enabled: false);
      expect(call((_) => disabled), isNull);
    });

    test('内置源停用、同站点 JS 源启用 → 借用内置源常量图片头', () {
      final disabled =
          _FakeSource(key: 'nhentai', name: 'NH', enabled: false, headers: nhHeaders);
      final js = _FakeSource(key: 'custom_js_nhentai', name: 'NH(JS)', enabled: true);
      expect(call((key) => key == 'nhentai' ? disabled : js), nhHeaders);
    });

    test('内置源停用、JS 源也停用 → null', () {
      final disabled =
          _FakeSource(key: 'nhentai', name: 'NH', enabled: false, headers: nhHeaders);
      final jsDisabled =
          _FakeSource(key: 'custom_js_nhentai', name: 'NH(JS)', enabled: false);
      expect(call((key) => key == 'nhentai' ? disabled : jsDisabled), isNull);
    });

    test('JS 源自带图片头时优先用 JS 源的', () {
      final disabled =
          _FakeSource(key: 'nhentai', name: 'NH', enabled: false, headers: nhHeaders);
      final jsHeaders = <String, String>{'Referer': 'https://js.example/'};
      final js = _FakeSource(
          key: 'custom_js_nhentai', name: 'NH(JS)', enabled: true, headers: jsHeaders);
      expect(call((key) => key == 'nhentai' ? disabled : js), jsHeaders);
    });

    test('venera 旧口径 sourceKey（custom_nhentai）也能找到等价 JS 源', () {
      final disabled =
          _FakeSource(key: 'custom_nhentai', name: 'NH', enabled: false, headers: nhHeaders);
      final js = _FakeSource(key: 'custom_js_nhentai', name: 'NH(JS)', enabled: true);
      expect(
        favoriteCoverRequestHeaders(
          declared: false,
          coverIdentity: CoverIdentity.fromSource('custom_nhentai', '687575'),
          url: 'https://t1.nhentai.net/x.jpg',
          name: 'n',
          author: '',
          target: '687575',
          tags: const [],
          findSource: (key) => key == 'custom_nhentai' ? disabled : js,
        ),
        nhHeaders,
      );
    });
  });
}
