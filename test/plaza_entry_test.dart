import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/open.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/comic_source/declarative/adapter.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_parsing.dart';
import 'package:picakeep/pages/share_plaza/plaza_entry.dart';
import 'package:picakeep/pages/share_plaza/plaza_store.dart';
import 'package:picakeep/pages/share_plaza/plaza_shared.dart';
import 'declarative_source_workflow_test.dart' show fixture;

void main() {
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
  );
  tearDown(clearOnlineDetailInfoCache);
  final rules = PlazaRules({
    'pica': ['無h內容'],
    'cn': ['重口'],
    'en': ['r-18'],
  });
  ComicSource source(String key) => ComicSource.named(key: key, name: key);
  FavoriteItem favorite(String target, {int type = 0}) => FavoriteItem(
        target: target,
        name: '作品名',
        author: '作者',
        coverPath: 'D:/private/cover.jpg',
        tags: const ['原始标签'],
        type: FavoriteType(type),
      );

  test('收藏条目的稳定身份不会混淆内置/JS，纯本地、未知源及安装号不发布', () {
    expect(plazaEntryFromFavorite(favorite('42'))['sourceKey'], 'picacg');
    final js = plazaEntryFromFavorite(
        favorite('js:custom_js_Src:page:123', type: 'custom_js_Src'.hashCode));
    expect(js['sourceKey'], 'custom_js_Src');
    expect(js['sourceComicId'], 'page:123');
    for (final item in [
      favorite('local_work::D:/private/comic'),
      favorite('local_download::path::42'),
      favorite('declarative:private_installation:42', type: 9876),
      favorite('unrecognized', type: 777777),
      favorite('file:///D:/private'),
    ]) {
      final entry = plazaEntryFromFavorite(item);
      expect(entry['sourceKey'], isEmpty);
      expect(entry['sourceComicId'], isEmpty);
      expect(entry['localId'], isNotEmpty);
      expect(jsonEncode(entry), isNot(contains('private')));
      final draft = emptyDraft()..['title'] = '测试';
      addPlazaEntries(draft, [entry]);
      expect(plazaSnapshot(draft, local: true)['items'], hasLength(1));
      expect(() => plazaSnapshot(draft), throwsFormatException);
    }
  });

  test('下载记录的空来源不回落到 Pica，有明确声明式身份时不携带安装号', () {
    CustomDownloadedItem downloaded(String key) => CustomDownloadedItem(
          id: 'legacy42',
          comicId: '42',
          name: '标题',
          subTitle: '作者',
          tags: const ['标签'],
          downloadedEps: const [1],
          sourceKey: key,
          sourceName: '测试源',
          cover: 'D:/private/cover.jpg',
          installationId: 'private_installation',
        );
    expect(hasOnlineIdentity(plazaEntryFromDownload(downloaded(''))), isFalse);
    final declared = plazaEntryFromDownload(downloaded('custom_decl'));
    expect(declared['sourceKey'], 'custom_decl');
    expect(declared['sourceComicId'], '42');
    expect(jsonEncode(declared), isNot(contains('private')));
  });

  test('保留 Pica 分类与标签和 EH 来源类型，不保存封面地址', () {
    final pica = PicacgComicItemBrief.fromApi({
      '_id': '42',
      'title': '作品',
      'tags': ['原始'],
      'categories': ['一般向'],
    });
    final entry = plazaEntryFromOnline(
        source('picacg'), PicacgComicItemBrief.fromJson(pica.toJson()));
    expect(entry['sourceTags'], ['原始', '一般向']);
    expect(entry['sourceCategories'], ['一般向']);
    final gallery = EhGalleryBrief('作品', 'Non-H', '时间', '作者', 'private/path', 2,
        'https://example.org/g/42/abc/', ['原始']);
    final eh = plazaEntryFromOnline(source('ehentai'), gallery);
    expect(eh['sourceCategories'], ['Non-H']);
    expect(jsonEncode(eh), isNot(contains('private')));
  });

  test('Pixiv 原始分级字段经解析、复制与缓存还原后不丢失，缺值不猜', () {
    final items = parsePixivSearchItems({
      'illustManga': {
        'data': [
          {
            'id': '12',
            'title': 'A',
            'xRestrict': '0',
            'isMasked': false,
            'tags': ['風景']
          },
          {'id': '13', 'title': 'B', 'xRestrict': 1, 'isMasked': true},
          {'id': '14', 'title': 'C'},
        ]
      },
    });
    final entries = [
      for (final item in items)
        plazaEntryFromOnline(
            source('pixiv'),
            PixivComicBrief.fromJson(
                item.copyWith(isBookmarked: true).toJson())),
    ];
    expect(entries.first['xRestrict'], 0);
    expect(entries.first['isMasked'], isFalse);
    expect(entries.first['sourceTags'], ['風景']);
    expect(entries[1]['xRestrict'], 1);
    expect(entries[1]['isMasked'], isTrue);
    expect(entries.last['xRestrict'], isNull);
    expect(entries.last['isMasked'], isNull);
  });

  test('Pica 详情分类可经列表快照、同作品详情缓存复用，过期不再采用', () {
    final comic = PicacgComicItem.fromApi(json: {
      '_id': '42',
      'tags': ['作者提供'],
      'categories': ['無H內容'],
    }, eps: [], recommendation: []);
    expect(
        rules.eligible(plazaEntryFromOnline(source('picacg'), comic.toBrief())),
        isTrue);
    final info = onlineComicDetailFromPicacg(comic);
    expect(putOnlineComicDetail(info), isTrue);
    final entry = plazaEntryFromFavorite(favorite('42'));
    expect(entry['sourceCategories'], ['無H內容']);
    expect(entry['sourceTags'], ['原始标签', '作者提供', '無H內容']);
    expect(rules.eligible(entry), isTrue);
    expect(rules.eligible(plazaEntryFromFavorite(favorite('43'))), isFalse);
    expect(
        putOnlineComicDetail(info,
            now: DateTime.now().subtract(onlineDetailInfoCacheTtl)),
        isTrue);
    expect(rules.eligible(plazaEntryFromFavorite(favorite('42'))), isFalse);
  });

  test('EH 收藏和下载仅从同作品详情读取 type，标签里出现 Non-H 不能当分类', () {
    const link = 'https://e-hentai.org/g/220980/abc123def/';
    final downloaded =
        DownloadedGallery(galleryTitle: '测试', link: link, tagList: ['Non-H']);
    expect(rules.eligible(plazaEntryFromDownload(downloaded)), isFalse);
    final gallery = Gallery(
        '测试',
        'Non-H',
        '',
        '',
        4,
        null,
        'private.jpg',
        {
          'artist': ['画师']
        },
        const [],
        null,
        false,
        link,
        '10',
        10,
        const [],
        'jpg',
        100,
        null);
    expect(putOnlineComicDetail(onlineComicDetailFromEh(gallery)), isTrue);
    for (final entry in [
      plazaEntryFromFavorite(favorite(link, type: FavoriteType.ehentai.key)),
      plazaEntryFromDownload(downloaded),
    ]) {
      expect(entry['sourceCategories'], ['Non-H']);
      expect(entry['sourceTags'], contains('画师'));
      expect(rules.eligible(entry), isTrue);
      expect(jsonEncode(entry), isNot(contains('private')));
    }
  });

  test('Pixiv 收藏用详情原文而非译名，冲突、仅有译名或缺分级均不按全年龄处理', () {
    final item = favorite('pixiv42', type: FavoriteType.pixiv.key);
    expect(rules.eligible(plazaEntryFromFavorite(item)), isFalse);
    void cache(String? tag, {bool? masked}) {
      final comic = parsePixivComicInfo({
        'id': '42',
        'xRestrict': '0',
        if (masked != null) 'isMasked': masked,
        'tags': {
          'tags': [
            {
              if (tag != null) 'tag': tag,
              'translation': {'zh': '展示名'}
            }
          ]
        },
      }).copyWith(isBookmarked: true);
      expect(comic.tags, ['展示名']);
      expect(putOnlineComicDetail(onlineComicDetailFromPixiv(comic)), isTrue);
    }

    cache('風景', masked: false);
    final allowed = plazaEntryFromFavorite(item);
    expect(allowed['sourceTags'], ['風景']);
    expect(allowed['xRestrict'], 0);
    expect(allowed['isMasked'], isFalse);
    expect(rules.eligible(allowed), isTrue);
    cache('R-18', masked: false);
    expect(rules.eligible(plazaEntryFromFavorite(item)), isFalse);
    cache(null, masked: false);
    expect(rules.eligible(plazaEntryFromFavorite(item)), isFalse);
    cache('風景');
    expect(rules.eligible(plazaEntryFromFavorite(item)), isFalse);
    cache('風景', masked: true);
    final online = parsePixivSearchItems({
      'illustManga': {
        'data': [
          {
            'id': '42',
            'title': '标题',
            'xRestrict': 0,
            'isMasked': false,
            'tags': [
              {
                'tag': '雲',
                'translation': {'zh': '展示名'}
              }
            ]
          }
        ]
      }
    }).single;
    final conflict = plazaEntryFromOnline(source('pixiv'), online);
    expect(conflict['sourceTags'], ['雲', '風景']);
    expect(rules.eligible(conflict), isFalse);
  });

  test('广场条目只使用本机来源与安装身份，JS、Pixiv、Komiic 保留原生 target', () {
    final saved = [...ComicSource.sources];
    final definition = SourceDefinition.parse(jsonEncode(fixture()));
    final runtime = DeclarativeRuntime(definition, 'device-installation');
    DeclarativeSources.runtimes[definition.key] = runtime;
    ComicSource.sources
      ..clear()
      ..addAll([
        declarativeComicSource(runtime, 'test-source-data'),
        source('custom_js_Source'),
        source('komiic'),
        source('pixiv')
      ]);
    addTearDown(() {
      ComicSource.sources
        ..clear()
        ..addAll(saved);
      DeclarativeSources.runtimes.remove(definition.key);
      runtime.transport.close();
    });
    FavoriteItem? restore(String key, String id) => plazaFavorite({
          'sourceKey': key,
          'sourceComicId': id,
          'installationId': 'ignored',
          'coverPath': 'C:/private/cover.png',
        }, cover: 'file:///C:/private/cover.png');
    final declared = restore(definition.key, '42')!;
    expect(declared.target, 'declarative:device-installation:42');
    expect(plazaEntryFromFavorite(declared)['sourceKey'], definition.key);
    expect(declared.coverPath, isEmpty);
    final js = restore('custom_js_Source', 'work:42')!;
    expect(js.target, 'js:custom_js_Source:work:42');
    expect(js.type.key, 'custom_js_Source'.hashCode);
    expect(restore('Komiic', 'Komiic-42')!.target, '42');
    expect(restore('pixiv', 'pixiv42')!.target, '42');
    expect(restore('pixiv', 'broken'), isNull);
    expect(restore('custom_unknown', '42'), isNull);
    for (final id in [
      'local_album::42',
      'file:///private',
      'C:/private',
      '../private',
      'js:custom_js_Other:42',
      'declarative:client:42'
    ]) {
      expect(restore('custom_js_Source', id), isNull, reason: id);
    }
  });

  test('128 P0：关闭 R18 源可见性开关时，已启用的全年龄来源仍可解析封面与详情', () {
    final savedSources = [...ComicSource.sources];
    final savedSettings = [...appdata.settings];
    appdata.settings[comicSourceSettingsIndex] =
        jsonEncode({'version': 1, 'r18SourcesVisible': false});
    final eh = source('ehentai');
    final pica = source('picacg');
    ComicSource.sources
      ..clear()
      ..addAll([eh, pica]);
    addTearDown(() {
      ComicSource.sources
        ..clear()
        ..addAll(savedSources);
      appdata.settings
        ..clear()
        ..addAll(savedSettings);
    });
    expect(eh.isListed, isFalse);
    expect(pica.isListed, isFalse);
    expect(eh.isEnabled, isTrue);
    expect(pica.isEnabled, isTrue);
    final ehFav = plazaFavorite({
      'sourceKey': 'ehentai',
      'sourceComicId': 'https://e-hentai.org/g/220980/abc123def/',
      'title': 'EH Non-H',
    });
    final picaFav = plazaFavorite({
      'sourceKey': 'picacg',
      'sourceComicId': '5822a6e3ad7ede654696e482',
      'title': 'Pica 無H內容',
    });
    expect(ehFav, isNotNull);
    expect(picaFav, isNotNull);

    // 显式停用后应拒绝解析。
    appdata.settings[comicSourceSettingsIndex] = jsonEncode({
      'version': 1,
      'r18SourcesVisible': false,
      'enabled': {'ehentai': false},
    });
    expect(eh.isEnabled, isFalse);
    expect(
        plazaFavorite({
          'sourceKey': 'ehentai',
          'sourceComicId': 'https://e-hentai.org/g/220980/abc123def/',
          'title': 'EH Non-H',
        }),
        isNull);
  });

  test('128：legacy Komiic/Pixiv hash 正确映射，且只读来源字段清洗控制符与长度', () {
    final komiic = plazaEntryFromFavorite(
        favorite('Komiic-42', type: 'Komiic'.hashCode));
    expect(komiic['sourceKey'], 'komiic');
    final pixiv = plazaEntryFromFavorite(
        favorite('pixiv42', type: 'pixiv'.hashCode));
    expect(pixiv['sourceKey'], 'pixiv');

    final dirty = plazaEntryFromOnline(
      source('picacg'),
      PicacgComicItemBrief.fromApi({
        '_id': '99',
        'title': '标题\n带\t控制符${'x' * 600}',
        'author': '作者\r\n名',
        'tags': ['  ', '正常\n标签', '正常 标签'],
        'categories': ['無H內容\t'],
      }),
    );
    expect((dirty['title'] as String).contains('\n'), isFalse);
    expect((dirty['title'] as String).runes.length, lessThanOrEqualTo(512));
    expect((dirty['author'] as String).contains('\r'), isFalse);
    expect(dirty['sourceTags'], ['正常 标签', '無H內容']);
    expect(dirty['sourceCategories'], ['無H內容']);
  });

  test('128：托管下载 LocalLibraryComicItem 解包后保留在线来源，纯本地仍拒绝发布', () {
    final jsSource = ComicSource.named(key: 'custom_js_wnacg', name: '紳士漫畫');
    ComicSource.sources.add(jsSource);
    addTearDown(() => ComicSource.sources.remove(jsSource));

    LocalLibraryComicItem wrap({
      required String itemId,
      required String originalId,
      required DownloadType type,
      required String name,
      required String sourceDisplayName,
      String subTitle = '',
      List<String> tags = const [],
      String? sourceRowJson,
    }) =>
        LocalLibraryComicItem(
          itemId: itemId,
          originalId: originalId,
          type: type,
          name: name,
          subTitle: subTitle,
          tags: tags,
          sourceDisplayName: sourceDisplayName,
          fileSystemPath: 'D:/private/dl/$originalId',
          episodeFiles: const {},
          downloadedEps: const [1],
          eps: const ['1'],
          localCoverPath: null,
          localStorageExists: true,
          canDelete: true,
          aliases: const [],
          sourceRowJson: sourceRowJson,
        );

    // URL 式 comicId 会让 FavoriteItem.fromDownloadedItem 回退成 local_work::，
    // 但解包 sourceRowJson 后仍必须识别为在线 JS 源作品。
    final rawWnacg = CustomDownloadedItem(
      id: 'js_deadbeef1234',
      comicId: 'https://www.wnacg.com/photos-index-aid-123456.html',
      name: '测试紳士漫畫',
      subTitle: '作者甲',
      tags: const ['純愛'],
      downloadedEps: const [1],
      sourceKey: 'custom_js_wnacg',
      sourceName: 'custom_js_wnacg',
      cover: 'D:/private/cover.jpg',
    );
    final wrappedWnacg = wrap(
      itemId: 'local_download::current::js_deadbeef1234',
      originalId: 'js_deadbeef1234',
      type: DownloadType.other,
      name: '测试紳士漫畫',
      subTitle: '作者甲',
      sourceDisplayName: 'custom_js_wnacg',
      tags: const ['純愛'],
      sourceRowJson: jsonEncode(rawWnacg.toJson()),
    );
    final wnacgEntry = plazaEntryFromDownload(wrappedWnacg);
    expect(hasOnlineIdentity(wnacgEntry), isTrue);
    expect(wnacgEntry['sourceKey'], 'custom_js_wnacg');
    expect(wnacgEntry['sourceComicId'],
        'https://www.wnacg.com/photos-index-aid-123456.html');
    expect(wnacgEntry['sourceName'], '紳士漫畫');
    expect(jsonEncode(wnacgEntry), isNot(contains('private')));

    // 其他内置下载子类经 LocalLibraryComicItem 包装（含真实 24 位 hex Picacg ID）。
    final wrappedPica = wrap(
      itemId: 'local_download::current::5822a6e3ad7ede654696e482',
      originalId: '5822a6e3ad7ede654696e482',
      type: DownloadType.picacg,
      name: 'Pica 标题',
      subTitle: '作者乙',
      sourceDisplayName: 'Picacg',
      tags: const ['一般向'],
      sourceRowJson: jsonEncode(DownloadedComic(
        comicId: '5822a6e3ad7ede654696e482',
        title: 'Pica 标题',
        author: '作者乙',
        chapters: const ['1'],
        downloadedChapters: const [1],
        tagList: const ['标签'],
        categories: const ['無H內容'],
      ).toJson()),
    );
    final picaEntry = plazaEntryFromDownload(wrappedPica);
    expect(picaEntry['sourceKey'], 'picacg');
    expect(picaEntry['sourceComicId'], '5822a6e3ad7ede654696e482');
    expect(picaEntry['sourceCategories'], ['無H內容']);

    final wrappedJm = wrap(
      itemId: 'local_download::current::jm999',
      originalId: 'jm999',
      type: DownloadType.jm,
      name: 'JM 标题',
      subTitle: '作者丙',
      sourceDisplayName: 'JM',
      tags: const ['标签'],
      sourceRowJson: jsonEncode(DownloadedJmComic(
        comicId: '999',
        name: 'JM 标题',
        author: '作者丙',
        downloadedChapters: const [1],
        tagList: const ['标签'],
      ).toJson()),
    );
    final jmEntry = plazaEntryFromDownload(wrappedJm);
    expect(jmEntry['sourceKey'], 'jm');
    expect(jmEntry['sourceComicId'], '999');

    final wrappedNh = wrap(
      itemId: 'local_download::current::nhentai888',
      originalId: 'nhentai888',
      type: DownloadType.nhentai,
      name: 'NH 标题',
      sourceDisplayName: 'NHentai',
      tags: const ['tag'],
      sourceRowJson: jsonEncode(NhentaiDownloadedComic(
        comicID: '888',
        title: 'NH 标题',
        tagList: const ['tag'],
      ).toJson()),
    );
    final nhEntry = plazaEntryFromDownload(wrappedNh);
    expect(nhEntry['sourceKey'], 'nhentai');
    expect(nhEntry['sourceComicId'], '888');

    // Venera 旧 custom_<key> 归一到已安装的 custom_js_<key>。
    final veneraEntry = plazaEntryFromDownload(CustomDownloadedItem(
      id: 'venera_abc',
      comicId: '555',
      name: 'Venera 条目',
      subTitle: '',
      tags: const [],
      downloadedEps: const [1],
      sourceKey: 'custom_wnacg',
      sourceName: 'custom_wnacg',
      cover: '',
    ));
    expect(veneraEntry['sourceKey'], 'custom_js_wnacg');
    expect(veneraEntry['sourceName'], '紳士漫畫');

    // 真正纯本地项必须维持无在线身份。
    for (final local in <DownloadedItem>[
      wrap(
        itemId: 'local_album::1',
        originalId: 'album1',
        type: DownloadType.other,
        name: '图集',
        sourceDisplayName: '图集',
      ),
      wrap(
        itemId: 'local_download::current::dir1',
        originalId: 'dir1',
        type: DownloadType.other,
        name: '目录扫描',
        sourceDisplayName: '本地扫描',
      ),
      ScannedDownloadedComic(
        comicId: 'folder_name',
        title: '扫描目录',
        author: '',
        chapters: const ['1'],
        downloadedChapters: const [1],
      ),
      CustomDownloadedItem(
        id: 'venera_unmatched',
        comicId: '1',
        name: '未匹配暂存',
        subTitle: '',
        tags: const [],
        downloadedEps: const [1],
        sourceKey: 'venera_import',
        sourceName: 'Venera 导入',
        cover: '',
      ),
    ]) {
      expect(hasOnlineIdentity(plazaEntryFromDownload(local)), isFalse);
    }
  });

  test('128：异步在线详情补全更新草稿并保留并发修改与离线安全', () async {
    final store = PlazaStore(database: sqlite3.openInMemory());
    addTearDown(store.dispose);
    final draft = emptyDraft()..['title'] = '待补全草稿';
    addPlazaEntries(draft, [
      {
        'sourceKey': 'ehentai',
        'sourceComicId': 'https://e-hentai.org/g/220980/abc123def/',
        'title': 'EH 作品',
        'author': '',
        'sourceName': 'E-Hentai',
        'sourceTags': <String>[],
        'sourceCategories': <String>[],
        'userTags': <String>[],
        'userNote': '',
      },
      {
        'sourceKey': 'pixiv',
        'sourceComicId': '777',
        'title': 'Pixiv 作品',
        'author': '',
        'sourceName': 'Pixiv',
        'sourceTags': <String>[],
        'sourceCategories': <String>[],
        'userTags': <String>[],
        'userNote': '',
      },
    ]);
    store.save(draft);

    final updatedCount = await enrichSavedPlazaDraft(
      store,
      draft['localId'] as String,
      fetcher: ({required String sourceKey, required String target}) async {
        if (sourceKey == 'ehentai') {
          return OnlineComicDetailFetchResult.success(
            OnlineComicDetail(
              sourceKey: sourceKey,
              target: target,
              id: '220980',
              title: 'EH 作品',
              author: '画师E',
              coverUrl: 'D:/private/eh.jpg',
              tags: const ['non-h', 'artist:e'],
              sourceCategories: const ['Non-H'],
              fetchedAt: DateTime(2027),
            ),
          );
        }
        return OnlineComicDetailFetchResult.success(
          OnlineComicDetail(
            sourceKey: sourceKey,
            target: target,
            id: '777',
            title: 'Pixiv 作品',
            author: '画师P',
            coverUrl: 'D:/private/px.jpg',
            tags: const ['展示译名'],
            originalTags: const ['風景'],
            sourceExtras: const {'xRestrict': 0, 'isMasked': false},
            fetchedAt: DateTime(2027),
          ),
        );
      },
    );
    expect(updatedCount, 2);
    final saved = store.read(draft['localId'] as String)!;
    final items = plazaRows(saved['items']);
    expect(items[0]['sourceCategories'], ['Non-H']);
    expect(items[0]['author'], '画师E');
    expect(items[1]['sourceTags'], ['風景']);
    expect(items[1]['xRestrict'], 0);
    expect(items[1]['isMasked'], isFalse);
    expect(jsonEncode(saved), isNot(contains('D:/private')));

    // 失败场景安静返回 0，不抛错。
    final failCount = await enrichSavedPlazaDraft(
      store,
      draft['localId'] as String,
      fetcher: ({required String sourceKey, required String target}) async =>
          OnlineComicDetailFetchResult.failure(
        OnlineComicDetailFailureKind.failed,
      ),
    );
    expect(failCount, 0);
  });
}
