import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/comic_source/declarative/adapter.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_parsing.dart';
import 'package:picakeep/pages/share_plaza/plaza_entry.dart';
import 'package:picakeep/pages/share_plaza/plaza_store.dart';
import 'package:picakeep/pages/share_plaza/plaza_shared.dart';
import 'declarative_source_workflow_test.dart' show fixture;

void main() {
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
}
