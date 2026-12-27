/// venera 匹配写回器（89 §14.4.5 / §14.6 T7.1）的单测。
///
/// 覆盖：
/// - download 行 json 只改白名单键（id / name / title 列 / 其它 json 键不变）；
/// - tags 为空 / 空字段不覆盖原值；重复写回幂等；
/// - 找不到记录 / 根不存在 → 失败；
/// - EH 的 `comicId` 写完整画廊链接（§14.13 M3），其它源写 `detail.id`；
/// - 回放参数从 matched 行重建（§14.13 M1），缺字段 → null；
/// - 收藏夹 4 字段：无线索 skipped / 找不到 missing / 无变化 unchanged /
///   更新 updated / 异常 failed。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/local_favorites.dart'
    show FavoriteItem, FavoriteType;
import 'package:picakeep/foundation/online_comic_detail.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';

OnlineComicDetail _detail({
  String sourceKey = 'jm',
  String target = '350234',
  String id = '350234',
  String? title = '作品甲',
  String? author = '作者A',
  String? coverUrl = 'https://example.com/cover.jpg',
  List<String> tags = const <String>['标签A', '1', '标签A', ' 标签B '],
  String? uploader,
  String? subTitle,
  int? pageCount,
}) {
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: target,
    id: id,
    title: title,
    author: author,
    coverUrl: coverUrl,
    tags: tags,
    uploader: uploader,
    subTitle: subTitle,
    pageCount: pageCount,
    fetchedAt: DateTime.fromMillisecondsSinceEpoch(0),
  );
}

VeneraMatchEntry _matchedEntry({
  String rootPath = r'D:\root',
  String entryId = 'venera_x',
  String directoryName = '作品甲',
  String? matchedSourceKey,
  String? matchedTarget,
  String? matchedComicId,
  String? matchedMetaJson,
  VeneraMatchVia? matchVia = VeneraMatchVia.covered,
}) {
  return VeneraMatchEntry(
    rootPath: rootPath,
    entryId: entryId,
    directoryName: directoryName,
    baselineCovered: true,
    state: VeneraMatchState.matched,
    matchedSourceKey: matchedSourceKey,
    matchedTarget: matchedTarget,
    matchedComicId: matchedComicId,
    matchVia: matchVia,
    matchedMetaJson: matchedMetaJson,
    matchedAt: 1,
    updatedAt: 1,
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
  late String root;
  late String entryId;
  late String initialJson;
  late VeneraMatchWriter writer;

  Map<String, Object?> readDownloadRow() {
    final db = sqlite3.open(p.join(root, 'download.db'), mode: OpenMode.readOnly);
    try {
      final rows = db.select('SELECT * FROM download');
      expect(rows, hasLength(1));
      final row = rows.first;
      final json = jsonDecode(row['json']!.toString()) as Map<String, dynamic>;
      return <String, Object?>{
        'id': row['id'],
        'title': row['title'],
        'subtitle': row['subtitle'],
        'time': row['time'],
        'directory': row['directory'],
        'size': row['size'],
        'json': json,
      };
    } finally {
      db.dispose();
    }
  }

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_venera_match_writer_');
    root = p.join(workspace.path, 'venera_root');
    await Directory(p.join(root, '作品甲')).create(recursive: true);
    await File(p.join(root, '作品甲', '1.jpg')).writeAsBytes(<int>[1, 2, 3]);
    final built = await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: const <String, VeneraCoveredItem>{},
    );
    expect(built.total, 1);

    final db =
        sqlite3.open(p.join(root, 'download.db'), mode: OpenMode.readOnly);
    try {
      entryId = db.select('SELECT id FROM download').first['id'] as String;
    } finally {
      db.dispose();
    }
    final rawDb =
        sqlite3.open(p.join(root, 'download.db'), mode: OpenMode.readOnly);
    try {
      initialJson = rawDb.select('SELECT json FROM download').first['json'] as String;
    } finally {
      rawDb.dispose();
    }
    writer = VeneraMatchWriter();
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 句柄延迟释放；残留交给系统临时目录清理。
    }
  });

  group('download 行 json 写回', () {
    test('只改白名单键：存在覆盖、不存在新增；id / name / title 列 / 其它键不变', () {
      final before = jsonDecode(initialJson) as Map<String, dynamic>;
      expect(before['sourceKey'], 'venera_import');
      expect(before['comicId'], '');
      expect(before['tags'], isEmpty);

      final result = writer.writeDownload(
        rootPath: root,
        entryId: entryId,
        writeback: const VeneraMatchDownloadWriteback(
          sourceKey: 'jm',
          comicId: '350234',
          sourceName: '禁漫天堂',
          cover: 'https://example.com/cover.jpg',
          tags: <String>['标签A', '1', '标签A', ' 标签B '],
          uploader: '上传者',
          subTitle: '副标题',
          pageCount: 24,
        ),
      );
      expect(result.ok, isTrue, reason: result.errorMessage);

      final row = readDownloadRow();
      expect(row['id'], entryId);
      expect(row['title'], '作品甲', reason: 'title 列不能改');
      expect(row['directory'], '作品甲');
      expect(row['subtitle'], '');
      expect(row['time'], isNotNull);

      final json = row['json']! as Map<String, dynamic>;
      expect(json['sourceKey'], 'jm');
      expect(json['comicId'], '350234');
      expect(json['sourceName'], '禁漫天堂');
      expect(json['cover'], 'https://example.com/cover.jpg');
      expect(json['tags'], <String>['标签A', '标签B'], reason: 'sanitize：去纯数字/去重/trim');
      expect(json['uploader'], '上传者');
      expect(json['subTitle'], '副标题');
      expect(json['pageCount'], 24);

      // 不许动的键。
      expect(json['id'], entryId);
      expect(json['name'], '作品甲');
      expect(json['downloadedEps'], before['downloadedEps']);
      expect(json['chapters'], before['chapters']);
      expect(json['comicSize'], before['comicSize']);
    });

    test('tags 为空 / 空字段不覆盖原值；再次写同等值幂等', () {
      final first = writer.writeDownload(
        rootPath: root,
        entryId: entryId,
        writeback: const VeneraMatchDownloadWriteback(
          sourceKey: 'jm',
          comicId: '350234',
          sourceName: '禁漫天堂',
          cover: 'https://example.com/cover.jpg',
          tags: <String>['标签A'],
          uploader: '上传者',
          subTitle: '副标题',
          pageCount: 24,
        ),
      );
      expect(first.ok, isTrue);
      final afterFirst = readDownloadRow()['json']! as Map<String, dynamic>;

      final second = writer.writeDownload(
        rootPath: root,
        entryId: entryId,
        writeback: const VeneraMatchDownloadWriteback(
          sourceKey: 'jm',
          comicId: '350234',
          tags: <String>[],
        ),
      );
      expect(second.ok, isTrue);
      final afterSecond = readDownloadRow()['json']! as Map<String, dynamic>;

      expect(afterSecond['tags'], <String>['标签A'], reason: '空 tags 保留原值');
      expect(afterSecond['cover'], 'https://example.com/cover.jpg');
      expect(afterSecond['uploader'], '上传者');
      expect(afterSecond['subTitle'], '副标题');
      expect(afterSecond['pageCount'], 24);
      expect(afterSecond['sourceName'], '禁漫天堂');
      expect(afterSecond, afterFirst, reason: '重复写回幂等');

      final third = writer.writeDownload(
        rootPath: root,
        entryId: entryId,
        writeback: const VeneraMatchDownloadWriteback(
          sourceKey: 'jm',
          comicId: '350234',
          sourceName: '禁漫天堂',
          cover: 'https://example.com/cover.jpg',
          tags: <String>['标签A'],
          uploader: '上传者',
          subTitle: '副标题',
          pageCount: 24,
        ),
      );
      expect(third.ok, isTrue);
      expect(readDownloadRow()['json'], afterFirst);
    });

    test('找不到下载记录 → 失败且不重试；根目录不存在 → 失败不崩', () {
      final missing = writer.writeDownload(
        rootPath: root,
        entryId: 'venera_missing',
        writeback: const VeneraMatchDownloadWriteback(
          sourceKey: 'jm',
          comicId: '1',
        ),
      );
      expect(missing.ok, isFalse);
      expect(missing.errorMessage, isNotNull);

      final noRoot = writer.writeDownload(
        rootPath: p.join(workspace.path, 'no_such_root'),
        entryId: entryId,
        writeback: const VeneraMatchDownloadWriteback(
          sourceKey: 'jm',
          comicId: '1',
        ),
      );
      expect(noRoot.ok, isFalse);
      expect(noRoot.errorMessage, isNotNull);

      expect(readDownloadRow()['json'], jsonDecode(initialJson));
    });
  });

  group('详情 → 写回参数', () {
    test('EH：comicId 写完整画廊链接（detail.target）；其它源写 detail.id', () {
      const galleryLink = 'https://e-hentai.org/g/12345/abcdef1234/';
      final ehWriteback = veneraMatchWritebackForDetail(
        _detail(
          sourceKey: 'ehentai',
          target: galleryLink,
          id: '12345',
          tags: const <String>['artist:作者A', 'elf'],
        ),
        sourceName: 'E-Hentai',
      );
      expect(ehWriteback.comicId, galleryLink);
      expect(ehWriteback.sourceKey, 'ehentai');
      expect(ehWriteback.sourceName, 'E-Hentai');
      expect(ehWriteback.tags, <String>['artist:作者A', 'elf']);

      // 写进真实 download 行后，读回确实是完整链接。
      final result = writer.writeDownload(
        rootPath: root,
        entryId: entryId,
        writeback: ehWriteback,
      );
      expect(result.ok, isTrue);
      final json = readDownloadRow()['json']! as Map<String, dynamic>;
      expect(json['comicId'], galleryLink);

      final jmWriteback = veneraMatchWritebackForDetail(
        _detail(sourceKey: 'jm', target: '350234', id: '350234'),
        sourceName: '禁漫天堂',
      );
      expect(jmWriteback.comicId, '350234');
    });

    test('sourceKey 换算：内置小写、JS → custom_<key>', () {
      expect(veneraDownloadSourceKeyForDetailSource('jm'), 'jm');
      expect(veneraDownloadSourceKeyForDetailSource(' JM '), 'jm');
      expect(veneraDownloadSourceKeyForDetailSource('custom_js_hitomi'),
          'custom_hitomi');
      expect(veneraDownloadSourceKeyForDetailSource('custom_js_MySource'),
          'custom_MySource');
      expect(veneraDownloadSourceKeyForDetailSource('   '), isEmpty);
    });

    test('元数据快照：tags sanitize、空标题 → null、sourceName 回退 sourceKey', () {
      final meta = veneraMatchMetaFromDetail(
        _detail(
          title: '   ',
          author: '  ',
          coverUrl: '',
          tags: const <String>['1', ' a ', 'a', '', 'b'],
          pageCount: 8,
        ),
        sourceName: '  ',
      );
      expect(meta.title, isNull);
      expect(meta.author, isNull);
      expect(meta.cover, isNull);
      expect(meta.tags, <String>['a', 'b']);
      expect(meta.pageCount, 8);
      expect(meta.sourceName, 'jm', reason: '源显示名缺省回退 sourceKey');

      final named = veneraMatchMetaFromDetail(
        _detail(title: '作品甲', author: '作者A'),
        sourceName: '禁漫天堂',
      );
      expect(named.title, '作品甲');
      expect(named.author, '作者A');
      expect(named.sourceName, '禁漫天堂');
    });
  });

  group('回放参数（§14.13 M1）', () {
    test('EH 回放：comicId 用 matched_target（完整链接），sourceKey 用下载口径', () {
      const link = 'https://e-hentai.org/g/12345/abcdef1234/';
      const meta = VeneraMatchMeta(
        title: '回放作品',
        author: '作者A',
        cover: 'https://example.com/c.jpg',
        tags: <String>['T1', 'T2'],
        uploader: '上传者',
        subTitle: '副标题',
        pageCount: 20,
        sourceName: 'E-Hentai',
      );
      final entry = _matchedEntry(
        matchedSourceKey: 'ehentai',
        matchedTarget: link,
        matchedComicId: '12345',
        matchedMetaJson: meta.encode(),
      );
      final writeback = veneraMatchWritebackForReplay(entry);
      expect(writeback, isNotNull);
      expect(writeback!.sourceKey, 'ehentai');
      expect(writeback.comicId, link);
      expect(writeback.sourceName, 'E-Hentai');
      expect(writeback.cover, 'https://example.com/c.jpg');
      expect(writeback.tags, <String>['T1', 'T2']);
      expect(writeback.uploader, '上传者');
      expect(writeback.subTitle, '副标题');
      expect(writeback.pageCount, 20);
    });

    test('普通源 / JS 源回放：comicId 用 matched_comic_id，JS sourceKey 换算 custom_<key>', () {
      final meta = const VeneraMatchMeta(title: '回放作品').encode();
      final jm = veneraMatchWritebackForReplay(_matchedEntry(
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchedMetaJson: meta,
      ));
      expect(jm, isNotNull);
      expect(jm!.comicId, '350234');
      expect(jm.sourceKey, 'jm');

      final js = veneraMatchWritebackForReplay(_matchedEntry(
        matchedSourceKey: 'custom_js_hitomi',
        matchedTarget: 'js:custom_js_hitomi:h-1',
        matchedComicId: 'h-1',
        matchedMetaJson: meta,
      ));
      expect(js, isNotNull);
      expect(js!.sourceKey, 'custom_hitomi');
      expect(js.comicId, 'h-1');
      expect(js.sourceName, 'custom_js_hitomi', reason: 'meta 无 sourceName 时回退');
    });

    test('输入不完整 → null（旧数据无可回放，由同步重置到基线档）', () {
      final meta = const VeneraMatchMeta(title: '标题').encode();
      expect(
        veneraMatchWritebackForReplay(_matchedEntry(
          matchedSourceKey: 'jm',
          matchedTarget: '1',
          matchedComicId: '1',
          matchedMetaJson: null,
        )),
        isNull,
        reason: '缺 meta',
      );
      expect(
        veneraMatchWritebackForReplay(_matchedEntry(
          matchedSourceKey: 'jm',
          matchedTarget: '1',
          matchedComicId: null,
          matchedMetaJson: meta,
        )),
        isNull,
        reason: '缺 matched_comic_id',
      );
      expect(
        veneraMatchWritebackForReplay(_matchedEntry(
          matchedSourceKey: null,
          matchedTarget: '1',
          matchedComicId: '1',
          matchedMetaJson: meta,
        )),
        isNull,
        reason: '缺 matched_source_key',
      );
      expect(
        veneraMatchWritebackForReplay(_matchedEntry(
          matchedSourceKey: 'jm',
          matchedTarget: null,
          matchedComicId: '1',
          matchedMetaJson: meta,
        )),
        isNull,
        reason: '缺 matched_target',
      );
      expect(
        veneraMatchWritebackForReplay(_matchedEntry(
          matchedSourceKey: 'jm',
          matchedTarget: '1',
          matchedComicId: '1',
          matchedMetaJson: 'not-json',
        )),
        isNull,
        reason: 'meta 坏 JSON',
      );
    });

    test('回放写回：staging 重建把 json 洗回初始值后，快照恢复且幂等', () {
      const link = 'https://e-hentai.org/g/12345/abcdef1234/';
      const meta = VeneraMatchMeta(
        title: '回放作品',
        author: '作者A',
        cover: 'https://example.com/c.jpg',
        tags: <String>['T1', 'T2'],
        uploader: '上传者',
        subTitle: '副标题',
        pageCount: 20,
        sourceName: 'E-Hentai',
      );
      final writeback = veneraMatchWritebackForReplay(_matchedEntry(
        matchedSourceKey: 'ehentai',
        matchedTarget: link,
        matchedComicId: '12345',
        matchedMetaJson: meta.encode(),
      ))!;
      expect(writeback.comicId, link);

      final first = writer.writeDownload(
        rootPath: root,
        entryId: entryId,
        writeback: writeback,
      );
      expect(first.ok, isTrue, reason: first.errorMessage);
      final afterFirst = readDownloadRow()['json']! as Map<String, dynamic>;
      expect(afterFirst['sourceKey'], 'ehentai');
      expect(afterFirst['comicId'], link);
      expect(afterFirst['cover'], 'https://example.com/c.jpg');
      expect(afterFirst['tags'], <String>['T1', 'T2']);
      expect(afterFirst['uploader'], '上传者');
      expect(afterFirst['subTitle'], '副标题');
      expect(afterFirst['pageCount'], 20);
      expect(afterFirst['name'], '作品甲');

      final second = writer.writeDownload(
        rootPath: root,
        entryId: entryId,
        writeback: writeback,
      );
      expect(second.ok, isTrue);
      expect(readDownloadRow()['json'], afterFirst, reason: '回放幂等');
    });
  });

  group('收藏夹 4 字段写回', () {
    late List<FavoriteItem> lookupResult;
    late Object? lookupError;
    late Object? updaterError;
    late bool updaterReturn;
    late Map<String, Object?>? lastUpdateArgs;
    late int lookupCalls;
    late int updateCalls;

    FavoriteItem favorite({
      String target = '350234',
      int typeKey = 2,
      String name = '旧名字',
      String author = '旧作者',
      List<String> tags = const <String>['旧标签'],
      String coverPath = 'https://old.example.com/o.jpg',
    }) {
      return FavoriteItem(
        target: target,
        name: name,
        coverPath: coverPath,
        author: author,
        type: FavoriteType(typeKey),
        tags: tags,
      );
    }

    setUp(() {
      lookupResult = <FavoriteItem>[];
      lookupError = null;
      updaterError = null;
      updaterReturn = true;
      lastUpdateArgs = null;
      lookupCalls = 0;
      updateCalls = 0;
      writer = VeneraMatchWriter(
        favoriteLookup: (folder) async {
          lookupCalls++;
          if (lookupError != null) throw lookupError!;
          return lookupResult;
        },
        favoriteUpdater: ({
          required String folder,
          required String target,
          required int typeKey,
          String? name,
          String? author,
          List<String>? tags,
          String? coverPath,
        }) async {
          updateCalls++;
          lastUpdateArgs = <String, Object?>{
            'folder': folder,
            'target': target,
            'typeKey': typeKey,
            'name': name,
            'author': author,
            'tags': tags,
            'coverPath': coverPath,
          };
          if (updaterError != null) throw updaterError!;
          return updaterReturn;
        },
      );
    });

    test('无线索 → skipped（不查收藏夹、不更新）', () async {
      final state = await writer.writeFavorite(folder: '  ', target: '', typeKey: 2);
      expect(state, VeneraFavoriteWriteState.skipped);
      expect(lookupCalls, 0);
      expect(updateCalls, 0);

      final entryState = await writer.writeFavoriteForEntry(
        entry: _matchedEntry(matchedSourceKey: 'jm'),
        detail: _detail(),
      );
      expect(entryState, VeneraFavoriteWriteState.skipped);
      expect(lookupCalls, 0);
    });

    test('收藏夹里找不到 → missing（不算失败）', () async {
      lookupResult = <FavoriteItem>[
        favorite(target: 'other-target'),
        favorite(target: '350234', typeKey: 0), // 同 target 不同源
      ];
      final state = await writer.writeFavorite(
        folder: '我的收藏',
        target: '350234',
        typeKey: 2,
        name: '新名字',
      );
      expect(state, VeneraFavoriteWriteState.missing);
      expect(lookupCalls, 1);
      expect(updateCalls, 0, reason: '没找到就不调更新');
    });

    test('找到且更新成功 → updated；参数按 4 字段口径（tags sanitize、空值传 null）', () async {
      lookupResult = <FavoriteItem>[favorite()];
      final state = await writer.writeFavorite(
        folder: '我的收藏',
        target: '350234',
        typeKey: 2,
        name: ' 新名字 ',
        author: ' 作者A ',
        tags: const <String>['标签A', '1', '标签A', ' 标签B '],
        coverPath: ' https://example.com/cover.jpg ',
      );
      expect(state, VeneraFavoriteWriteState.updated);
      expect(updateCalls, 1);
      expect(lastUpdateArgs, <String, Object?>{
        'folder': '我的收藏',
        'target': '350234',
        'typeKey': 2,
        'name': '新名字',
        'author': '作者A',
        'tags': <String>['标签A', '标签B'],
        'coverPath': 'https://example.com/cover.jpg',
      });
    });

    test('空字段传 null（保留原值）：空 title / 空 tags / 空封面', () async {
      lookupResult = <FavoriteItem>[favorite()];
      final state = await writer.writeFavorite(
        folder: '我的收藏',
        target: '350234',
        typeKey: 2,
        name: '   ',
        author: '',
        tags: const <String>['1', '', '  '],
        coverPath: '  ',
      );
      expect(state, VeneraFavoriteWriteState.updated);
      expect(lastUpdateArgs!['name'], isNull);
      expect(lastUpdateArgs!['author'], isNull);
      expect(lastUpdateArgs!['tags'], isNull);
      expect(lastUpdateArgs!['coverPath'], isNull);
    });

    test('存在但无变化（updateComicInfo 返回 false）→ unchanged 而非失败', () async {
      lookupResult = <FavoriteItem>[favorite()];
      updaterReturn = false;
      final state = await writer.writeFavorite(
        folder: '我的收藏',
        target: '350234',
        typeKey: 2,
        name: '旧名字',
      );
      expect(state, VeneraFavoriteWriteState.unchanged);
      expect(updateCalls, 1);
    });

    test('查询 / 更新抛异常 → failed（不阻塞 matched）', () async {
      lookupResult = <FavoriteItem>[favorite()];
      lookupError = StateError('库锁住了');
      expect(
        await writer.writeFavorite(folder: '我的收藏', target: '350234', typeKey: 2),
        VeneraFavoriteWriteState.failed,
      );
      expect(updateCalls, 0);

      lookupError = null;
      updaterError = StateError('写入失败');
      expect(
        await writer.writeFavorite(folder: '我的收藏', target: '350234', typeKey: 2),
        VeneraFavoriteWriteState.failed,
      );
    });

    test('等价 type 视为同一条收藏（pixiv 9 ↔ pixiv hashCode）', () async {
      lookupResult = <FavoriteItem>[
        favorite(typeKey: 'pixiv'.hashCode, target: '12345'),
      ];
      final state = await writer.writeFavorite(
        folder: '我的收藏',
        target: '12345',
        typeKey: 9,
        name: 'Pixiv 作品',
      );
      expect(state, VeneraFavoriteWriteState.updated);
      expect(lastUpdateArgs!['typeKey'], 9);
    });

    test('writeFavoriteForEntry：按 entry 的线索与 detail 字段写回', () async {
      lookupResult = <FavoriteItem>[favorite(target: 'f-1', typeKey: 2)];
      const entry = VeneraMatchEntry(
        rootPath: r'D:\root',
        entryId: 'venera_x',
        directoryName: '作品甲',
        baselineCovered: true,
        favoriteFolder: '我的收藏',
        favoriteTarget: 'f-1',
        favoriteType: 2,
        state: VeneraMatchState.covered,
        baselineSourceKey: 'jm',
        baselineComicId: '350234',
        updatedAt: 0,
      );
      final state = await writer.writeFavoriteForEntry(
        entry: entry,
        detail: _detail(author: '作者A', uploader: '上传者', subTitle: '副标题'),
      );
      expect(state, VeneraFavoriteWriteState.updated);
      expect(lastUpdateArgs, <String, Object?>{
        'folder': '我的收藏',
        'target': 'f-1',
        'typeKey': 2,
        'name': '作品甲',
        'author': '作者A',
        'tags': <String>['标签A', '标签B'],
        'coverPath': 'https://example.com/cover.jpg',
      });
    });
  });
}
