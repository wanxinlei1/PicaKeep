// JS 自定义源接入「网络收藏」：声明解析、FavoriteData 组装、游标保活、收藏动作。
//
// ## 为什么用假引擎
//
// `flutter_qjs` 的原生库在 `flutter test` 环境不可用
// （`Failed to load dynamic library 'flutter_qjs_plugin.dll'`），而本功能的本质是
// 「把 JS 源的 `favorites` 能力包装成 `FavoriteData`」——包装逻辑（参数顺序、
// 游标回传、返回值解析、错误归类）全都与引擎无关。所以这里把 `JsEngineHost`
// 子类化成记录型假宿主，只覆盖 `eval` / `hasPath` / `callPath` 三个入口
// （与 `test/js_cookie_login_test.dart` 的 `FakeJsEngineHost` 同一做法），
// 起不了引擎也能把调用次序与实参逐条断言。
//
// ## 覆盖的判据（对应计划文档 §4）
//
// 1. 源声明 `favorites` → 组装出 `FavoriteData`；没声明 / 明确没有 → null；
// 2. `loadComic(1)` 传 null 游标、`loadComic(2)` 传回第 1 页返回的游标；
// 3. 页码式源（loadComics）走页码，不碰游标；
// 4. `multiFolder: false` 不给 `loadFolders`，`multiFolder: true` 才给；
// 5. 收藏动作的实参顺序 `(comicId, folderId, isAdding, favoriteId)`；
// 6. 返回结构解析（`{comics, next}` / `{comics, maxPage}`）与错误归类。
// 7. 「全部收藏」的 folder id：ehentai/jm 用源里写死的常量（`-1` / `0`）；
//    komiic/wnacg 静态不可知 → `allFavoritesId` 为 null（= 源没有「全部」这一档，
//    与 venera 对齐），`loadComic` 在「全部」这一级不再拿空串去请求，而是明确
//    报错让用户先选夹；`loadFolders` 读到的真实值仍覆盖静态表（第二层）。
// 8. 多夹源的收藏动作不猜夹（与内置 komiic 同口径），单夹源照常透传 null。
// 9. `loadNext` 已知到底后不再发请求（ehentai 的 `next ?? url` 会回落到第 1 页）。
// 10. 网络收藏入口的登录前提：不能登录的 JS 源不挂 FavoriteData。判据是三态
//     （观测到的元信息 → 精确判据；老索引 → 按能力位乐观；能力位没有 account →
//     隐藏），且必须把 Cookie 登录算进去——只算账密+网页的 `supportsLogin` 会把
//     主要靠 Cookie 的源误杀。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';

const String _jsKey = 'favdemo';

/// 一次 `callPath` 的记录。
class _Call {
  _Call(this.path, this.args);

  final String path;
  final List<Object?> args;

  @override
  String toString() => '$path($args)';
}

/// 记录型假引擎：按方法路径返回预置结果，并把每次调用的实参照抄下来。
class _FakeFavoritesHost extends JsEngineHost {
  _FakeFavoritesHost({String sourceKey = _jsKey}) : super(sourceKey: sourceKey);

  /// 声明存在的方法（`favorites.loadNext` 之类），`hasPath` 按它回答。
  final Set<String> methods = <String>{
    'favorites.loadNext',
    'favorites.loadFolders',
    'favorites.addOrDelFavorite',
  };

  /// path → 依次返回的结果队列；空则抛错。
  final Map<String, List<Object? Function()>> results =
      <String, List<Object? Function()>>{};

  final List<_Call> calls = <_Call>[];

  @override
  bool hasPath(String globalName, String path) => methods.contains(path);

  @override
  Object? callPath(String globalName, String path,
      [List<Object?> args = const []]) {
    calls.add(_Call(path, args));
    final queue = results[path];
    if (queue == null || queue.isEmpty) {
      throw JsSourceError('源里没有 $path 的预置返回值');
    }
    return queue.removeAt(0)();
  }

  @override
  Object? eval(String code, {String name = '<eval>'}) {
    throw StateError('假引擎不执行 eval：$name');
  }
}

/// 各家真实源的 Comic 形状（id/title/cover 足够断言映射结果）。
Map<String, Object?> _comic(String id, String title) => <String, Object?>{
      'id': id,
      'title': title,
      'subTitle': '作者$id',
      'cover': 'https://img/$id.jpg',
      'tags': <String>['tag'],
      'description': '说明',
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final originalIndex = Map<String, JsSourceRecord>.from(JsSources.index);
  final originalRuntimes = Map<String, JsSourceRuntime>.from(JsSources.runtimes);

  setUp(() {
    JsSources.index = <String, JsSourceRecord>{};
    JsSources.runtimes.clear();
    resetJsFavoriteState();
  });

  tearDown(() {
    JsSources.index = originalIndex;
    JsSources.runtimes
      ..clear()
      ..addAll(originalRuntimes);
    resetJsFavoriteState();
  });

  /// 把假引擎挂成「已建好引擎的运行时」：`JsSources.runtimeFor` 对已存在的运行时
  /// 不会去建真引擎，也就不会碰原生库。[jsKey] 用于按源 key 模拟 ehentai / jm
  /// 这类表里有静态「全部」id 的源（运行时的 jsKey 读自 record.key）。
  void installRuntime(_FakeFavoritesHost host, {String jsKey = _jsKey}) {
    JsSources.runtimes[jsKey] = JsSourceRuntime(
      record: JsSourceRecord(
        key: jsKey,
        name: '收藏测试源',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      ),
      host: host,
      store: JsSourceStore(Directory.systemTemp),
    );
  }

  // ── 1. 声明解析 ──────────────────────────────────────────────────────────

  group('JsFavoritesDeclaration 探针解析', () {
    test('完整声明 → 各方法位与 multiFolder 都读对', () {
      final parsed = jsFavoritesDeclarationFromProbe(<String, Object?>{
        'multiFolder': true,
        'loadComics': false,
        'loadNext': true,
        'loadFolders': true,
        'addOrDelFavorite': true,
        'addFolder': false,
        'deleteFolder': false,
      })!;
      expect(parsed.multiFolder, isTrue);
      expect(parsed.hasLoadNext, isTrue);
      expect(parsed.hasLoadComics, isFalse);
      expect(parsed.hasLoadFolders, isTrue);
      expect(parsed.hasAddOrDelFavorite, isTrue);
      expect(parsed.hasAddFolder, isFalse);
      expect(parsed.canList, isTrue);
    });

    test('源没有 favorites（探针返回 null）→ null', () {
      expect(jsFavoritesDeclarationFromProbe(null), isNull);
      expect(jsFavoritesDeclarationFromProbe('nope'), isNull);
    });

    test('探针脚本只读布尔，不把函数读回来', () {
      final script = buildJsFavoritesProbeScript();
      // 只取 typeof 结果与 multiFolder：任何 `return fav` 整包返回都会带上函数。
      expect(script.contains('typeof fav.loadNext === "function"'), isTrue);
      expect(script.contains('fav.multiFolder === true'), isTrue);
      expect(script.contains('_JSFunction'), isFalse);
    });

    test('索引往返：toJson → tryParse 字段不丢', () {
      const source = JsFavoritesDeclaration(
          multiFolder: true, hasLoadNext: true, hasLoadFolders: true);
      final parsed =
          JsFavoritesDeclaration.tryParse(jsonDecode(jsonEncode(source.toJson())));
      expect(parsed, source);
    });
  });

  group('老索引静态解析 parseFavoritesDeclarationFromSource', () {
    test('ehentai 形态：multiFolder + loadNext + loadFolders + addOrDelFavorite', () {
      final parsed = parseFavoritesDeclarationFromSource('''
class Eh extends ComicSource {
  favorites = {
    multiFolder: true,
    singleFolderForSingleComic: true,
    addOrDelFavorite: async (comicId, folderId, isAdding, favoriteId) => {
      // loadNext 出现在注释里不该算数
    },
    loadFolders: async (comicId) => ({ folders: {}, favorited: [] }),
    loadNext: async (next, folder) => this.getGalleries(next ?? url, false),
  }
}
''')!;
      expect(parsed.multiFolder, isTrue);
      expect(parsed.hasLoadNext, isTrue);
      expect(parsed.hasLoadComics, isFalse);
      expect(parsed.hasLoadFolders, isTrue);
      expect(parsed.hasAddOrDelFavorite, isTrue);
    });

    test('komiic 形态：multiFolder + loadComics + loadFolders', () {
      final parsed = parseFavoritesDeclarationFromSource('''
  favorites = {
    multiFolder: true,
    addOrDelFavorite: async (comicId, folderId, isAdding) => {},
    loadFolders: async (comicId) => ({ folders: {} }),
    loadComics: async (page, folder) => ({ comics: [], maxPage: 1 }),
  }
''')!;
      expect(parsed.multiFolder, isTrue);
      expect(parsed.hasLoadComics, isTrue);
      expect(parsed.hasLoadNext, isFalse);
    });

    test('完全没有 favorites → null（与「有对象但没 load 方法」区分）', () {
      expect(parseFavoritesDeclarationFromSource('class X { comic = {} }'),
          isNull);
      final empty = parseFavoritesDeclarationFromSource(
          '  favorites = { multiFolder: false }')!;
      expect(empty.canList, isFalse);
    });

    test('对象方法简写（loadComics(page) {}）也能认出来', () {
      final parsed = parseFavoritesDeclarationFromSource('''
  favorites = {
    multiFolder: false,
    loadComics(page, folder) {
      return this.query(page)
    },
  }
''')!;
      expect(parsed.hasLoadComics, isTrue);
    });

    test('wnacg 1.0.6 真实形态：multiFolder + loadComics + loadFolders（含模板串 / 注释 / 正则字符串）',
        () {
      // 逐段照 `build/venera_pack_probe/comic_source/wnacg.js` L503-620 的 favorites
      // 对象（省略纯解析细节，保留嵌套花括号、模板串、注释与 `(?<=-aid-)` 字符串），
      // 用来钉住老索引升级对 wnacg 这种写法的识别：认得出来才挂 loadFolders，
      // 否则收藏页只会走「该源未提供收藏夹列表」而不是真实夹表。
      // 用 raw string：源里有 `${this.baseUrl}`，普通字符串会被 Dart 当插值。
      final parsed = parseFavoritesDeclarationFromSource(r'''
class Wnacg extends ComicSource {
    // favorite related
    favorites = {
        // whether support multi folders
        multiFolder: true,
        isOldToNewSort: true,
        addOrDelFavorite: async (comicId, folderId, isAdding, favoriteId) => {
            if (!isAdding) {
                let res = await Network.get(`${this.baseUrl}/users-fav_del-id-${favoriteId}.html?ajax=true&_t=${randomDouble(0, 1)}`, {})
                if (res.status !== 200) {
                    throw 'Delete failed'
                }
            } else {
                let res = await Network.post(`${this.baseUrl}/users-save_fav-id-${comicId}.html`, {
                    'content-type': 'application/x-www-form-urlencoded'
                }, `favc_id=${folderId}`)
                if (res.status !== 200) {
                    throw 'Delete failed'
                }
            }
            return 'ok'
        },
        loadFolders: async (comicId) => {
            let res = await Network.get(`${this.baseUrl}/users-addfav-id-210814.html`, {})
            if (res.status !== 200) {
                throw 'Load failed'
            }
            let document = new HtmlDocument(res.body)
            let data = {}
            document.querySelectorAll("option").forEach((option => {
                if (option.attributes["value"] === "") return
                data[option.attributes["value"]] = option.text
            }))
            return {
                folders: data,
                favorited: []
            }
        },
        addFolder: async (name) => {
            let res = await Network.post(`${this.baseUrl}/users-favc_save-id.html`, {
                'content-type': 'application/x-www-form-urlencoded'
            }, `favc_name=${encodeURIComponent(name)}`)
            if (res.status !== 200) {
                throw 'Add failed'
            }
            return 'ok'
        },
        deleteFolder: async (folderId) => {
            let res = await Network.get(`${this.baseUrl}/users-favclass_del-id-${folderId}.html?ajax=true&_t=${randomDouble()}`, {})
            if (res.status !== 200) {
                throw 'Delete failed'
            }
            return 'ok'
        },
        loadComics: async (page, folder) => {
            let url = `${this.baseUrl}/users-users_fav-page-${page}-c-${folder}.html.html`
            let res = await Network.get(url, {})
            if (res.status !== 200) {
                throw `Invalid Status Code ${res.status}`
            }
            let document = new HtmlDocument(res.body)
            let comicBlocks = document.querySelectorAll("div.asTB")
            let comics = comicBlocks.map((comic) => {
                let link = comic.querySelector("div.box_cel.u_listcon > p.l_title > a").attributes["href"];
                let id = RegExp("(?<=-aid-)[0-9]+").exec(link)[0];
                return new Comic({ id: id, title: link });
            })
            return { comics: comics, maxPage: 1 }
        }
    }
}
''')!;
      expect(parsed.multiFolder, isTrue);
      expect(parsed.hasLoadComics, isTrue);
      expect(parsed.hasLoadFolders, isTrue,
          reason: 'wnacg 的 loadFolders 必须被认出来，否则收藏夹列表永远空转');
      expect(parsed.hasAddOrDelFavorite, isTrue);
      expect(parsed.hasAddFolder, isTrue);
      expect(parsed.hasDeleteFolder, isTrue);
      expect(parsed.hasLoadNext, isFalse);
      expect(parsed.canList, isTrue);
    });
  });

  // ── 2. 组装：声明 → FavoriteData ────────────────────────────────────────

  group('buildJsFavoriteData 组装', () {
    JsFavoriteDataSpec spec({
      JsFavoritesDeclaration declaration = const JsFavoritesDeclaration(
          multiFolder: false, hasLoadComics: true, hasAddOrDelFavorite: true),
      bool Function()? enabled,
    }) =>
        JsFavoriteDataSpec(
          jsKey: _jsKey,
          title: '收藏测试源',
          declaration: declaration,
          enabled: enabled,
        );

    test('key 带 custom_js_ 前缀、title 用源显示名', () {
      final data = buildJsFavoriteData(spec())!;
      expect(data.key, 'custom_js_$_jsKey');
      expect(data.title, '收藏测试源');
      expect(data.multiFolder, isFalse);
    });

    test('没有可用的加载方法 → null（不挂一个点开就报错的入口）', () {
      expect(
          buildJsFavoriteData(spec(
              declaration: const JsFavoritesDeclaration(
                  hasAddOrDelFavorite: true))),
          isNull);
    });

    test('multiFolder: false → 不提供 loadFolders / addFolder / deleteFolder', () {
      final data = buildJsFavoriteData(spec())!;
      expect(data.loadFolders, isNull);
      expect(data.addFolder, isNull);
      expect(data.deleteFolder, isNull);
      expect(data.allFavoritesId, isNull);
    });

    test('multiFolder: true + loadFolders → 提供 loadFolders；表里没有的源 allFavoritesId 为 null', () {
      final data = buildJsFavoriteData(spec(
        declaration: const JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
      ))!;
      expect(data.multiFolder, isTrue);
      expect(data.loadFolders, isNotNull);
      // 表里没有这个源 → 源没有「全部」这一档（venera 语义）；不再拿空串造假，
      // 否则网络收藏页会插一条点开必然 404 的假「全部」。
      expect(data.allFavoritesId, isNull);
    });

    test('multiFolder: true 但源没声明 loadFolders → 不给 loadFolders', () {
      final data = buildJsFavoriteData(spec(
        declaration: const JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true),
      ))!;
      expect(data.multiFolder, isTrue);
      expect(data.loadFolders, isNull);
      // 既列不出夹、也没有「全部」：allFavoritesId 只能是 null（页面据此给
      // 「该源未提供收藏夹列表」，而不是拿空串去请求）。
      expect(data.allFavoritesId, isNull);
    });

    test('enabled 为 false → 调用直接返回错误，不碰引擎', () async {
      installRuntime(_FakeFavoritesHost());
      final data =
          buildJsFavoriteData(spec(enabled: () => false))!;
      final res = await data.loadComic(1);
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.unsupported);
    });
  });

  // ── 3. 续页游标（最大风险点）────────────────────────────────────────────

  group('loadNext 的游标保活', () {
    // 用 `ehentai` 这个 jsKey：它是真实源里唯一 `multiFolder + loadNext` 的源，
    // 静态表里有「全部」id `-1`。游标测试要调 `loadComic(1)`（「全部」这一级，
    // folder 传 null），只有静态表命中的源才会把它换成 `-1` 去请求；否则会走
    // 「源没有『全部收藏』档」的明确报错，测不到游标。
    FavoriteData data() => buildJsFavoriteData(const JsFavoriteDataSpec(
          jsKey: 'ehentai',
          title: '收藏测试源',
          declaration: JsFavoritesDeclaration(
            multiFolder: true,
            hasLoadNext: true,
            hasLoadFolders: true,
          ),
        ))!;

    test('page 1 传 null 游标，page 2 原样传回第 1 页返回的 next', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host, jsKey: 'ehentai');
      host.results['favorites.loadNext'] = <Object? Function()>[
        () => <String, Object?>{
              'comics': <Object?>[_comic('a', 'A')],
              'next': 'https://e-hentai.org/favorites.php?next=2',
            },
        () => <String, Object?>{
              'comics': <Object?>[_comic('b', 'B')],
              'next': null,
            },
      ];
      final favorite = data();

      final first = await favorite.loadComic(1);
      expect(first.error, isFalse);
      expect(first.data.map((c) => c.id), <String>['a']);

      final second = await favorite.loadComic(2);
      expect(second.error, isFalse);
      expect(second.data.map((c) => c.id), <String>['b']);

      expect(host.calls.map((c) => c.path),
          <String>['favorites.loadNext', 'favorites.loadNext']);
      // ⚠️ 核心断言：第 1 页首传 null 游标（folder 是静态表的 '-1'），第 2 页
      // 拿到的正是第 1 页返回的那串游标。
      expect(host.calls[0].args[0], isNull);
      expect(host.calls[1].args[0], 'https://e-hentai.org/favorites.php?next=2');
    });

    test('page 1 重新拉取 → 清空游标，又回到 null 起步', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host, jsKey: 'ehentai');
      host.results['favorites.loadNext'] = <Object? Function()>[
        () => <String, Object?>{'comics': <Object?>[], 'next': 'cur1'},
        () => <String, Object?>{'comics': <Object?>[], 'next': 'cur2'},
        () => <String, Object?>{'comics': <Object?>[], 'next': 'cur1'},
      ];
      final favorite = data();
      await favorite.loadComic(1);
      await favorite.loadComic(2);
      await favorite.loadComic(1); // 下拉刷新
      expect(host.calls[2].args[0], isNull);
    });

    test('游标是对象（无法跨次原样回传）→ 明确报错，不静默传坏值', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host, jsKey: 'ehentai');
      host.results['favorites.loadNext'] = <Object? Function()>[
        () => <String, Object?>{
              'comics': <Object?>[_comic('a', 'A')],
              'next': <String, Object?>{'url': 'x', 'offset': 20},
            },
      ];
      final favorite = data();
      final first = await favorite.loadComic(1);
      // 首页本身能显示；但已经知道下一页没法翻。
      expect(first.error, isFalse);
      expect(first.data, hasLength(1));

      final second = await favorite.loadComic(2);
      expect(second.error, isTrue);
      expect(second.errorCode, ResErrorCode.unsupported);
      expect(second.errorMessage, contains('对象'));
      // 没有真的把坏游标发给源。
      expect(host.calls, hasLength(1));
    });

    test('不同 folder 的游标互不串台', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host, jsKey: 'ehentai');
      host.results['favorites.loadNext'] = <Object? Function()>[
        () => <String, Object?>{'comics': <Object?>[], 'next': 'all-next'},
        () => <String, Object?>{'comics': <Object?>[], 'next': 'cat-next'},
        () => <String, Object?>{'comics': <Object?>[], 'next': 'all-next2'},
        () => <String, Object?>{'comics': <Object?>[], 'next': 'cat-next2'},
      ];
      final favorite = data();
      await favorite.loadComic(1, '-1');
      await favorite.loadComic(1, '3');
      await favorite.loadComic(2, '-1');
      await favorite.loadComic(2, '3');
      // folder 也必须原样传回去（源靠它决定取哪个收藏夹）。
      expect(host.calls.map((c) => c.args[1]), <Object?>['-1', '3', '-1', '3']);
      expect(host.calls[2].args[0], 'all-next');
      expect(host.calls[3].args[0], 'cat-next');
    });

    test('JsFavoriteCursorQueue：页码与游标严格对齐', () {
      final queue = JsFavoriteCursorQueue();
      expect(queue.cursorFor(1, null), isNull);
      queue.record(1, null, 'c1');
      expect(queue.cursorFor(1, null), isNull);
      expect(queue.cursorFor(2, null), 'c1');
      queue.record(2, null, 'c2');
      expect(queue.cursorFor(3, null), 'c2');
      // 没记录过的页：null（首屏语义），不会错位到别的页的游标。
      expect(queue.cursorFor(9, null), isNull);
    });
  });

  // ── 4. 页码式源（loadComics）────────────────────────────────────────────

  group('loadComics 页码式', () {
    test('实参是 (page, folder)，返回值 maxPage 进 subData', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host);
      host.methods
        ..remove('favorites.loadNext')
        ..add('favorites.loadComics');
      host.results['favorites.loadComics'] = <Object? Function()>[
        () => <String, Object?>{
              'comics': <Object?>[_comic('1', '一'), _comic('2', '二')],
              'maxPage': 7,
            },
      ];
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(multiFolder: false, hasLoadComics: true),
      ))!;

      final res = await favorite.loadComic(1);
      expect(res.error, isFalse);
      expect(res.data.map((c) => c.title), <String>['一', '二']);
      expect(res.subData, 7);
      expect(host.calls.single.path, 'favorites.loadComics');
      expect(host.calls.single.args, <Object?>[1, null]);
      // 转成 BaseComic 时必须带 `custom_js_` 前缀（详情/下载/收藏都按它归档）。
      expect((res.data.first as CustomComic).sourceKey, 'custom_js_$_jsKey');
    });

    test('多文件夹 + loadComics：真实 folder 透传；「全部」未知时不拿空串请求', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host);
      host.methods
        ..remove('favorites.loadNext')
        ..add('favorites.loadComics');
      host.results['favorites.loadComics'] = <Object? Function()>[
        () => <String, Object?>{'comics': <Object?>[], 'maxPage': 2},
      ];
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(multiFolder: true, hasLoadComics: true),
      ))!;

      // 真实夹 id 原样透传。
      await favorite.loadComic(1, 'folder-9');
      expect(host.calls.single.args, <Object?>[1, 'folder-9']);

      // 「全部」这一级：源没有静态 id、也没读过夹表 → 明确报错且**不调 JS**。
      // 空串会拼出 `...-c-.html.html` 这类必然 404 的地址（wnacg），或用空串当
      // GraphQL `folderId: ID!`（komiic）。
      final all = await favorite.loadComic(1, '');
      expect(all.error, isTrue);
      expect(all.errorCode, ResErrorCode.unsupported);
      expect(host.calls, hasLength(1), reason: '不能在「全部」这一级多出一次 JS 调用');
    });
  });

  // ── 5. 收藏动作 ─────────────────────────────────────────────────────────

  group('addOrDelFavorite 实参顺序', () {
    test('(comicId, folderId, isAdding, favoriteId)，缺失值传 null 不传空串', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host);
      host.results['favorites.addOrDelFavorite'] = <Object? Function()>[
        () => 'ok',
        () => 'ok',
      ];
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(
            multiFolder: false, hasLoadComics: true, hasAddOrDelFavorite: true),
      ))!;
      const comic = CustomComic('封面', '标题', 'https://c', 'gid-1234',
          <String>[], '', 'custom_js_$_jsKey');

      final added = await favorite.addOrDelFavorite!(comic, true);
      final removed = await favorite.addOrDelFavorite!(comic, false);
      expect(added.success, isTrue);
      expect(removed.success, isTrue);

      expect(host.calls[0].args, <Object?>['gid-1234', null, true, null]);
      expect(host.calls[1].args, <Object?>['gid-1234', null, false, null]);
      // 空串会让 wnacg 拼出必然 404 的地址，必须保持 null。
      expect(host.calls[0].args[1], isNull);
    });

    test('源没声明 addOrDelFavorite → FavoriteData 里就是 null', () {
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(multiFolder: false, hasLoadComics: true),
      ))!;
      expect(favorite.addOrDelFavorite, isNull);
    });
  });

  // ── 6. loadFolders / 错误归类 ───────────────────────────────────────────

  group('loadFolders 与错误归类', () {
    test('folders 表：键转字符串、空名回落 id，并记下「全部」id', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host);
      host.methods
        ..remove('favorites.loadNext')
        ..add('favorites.loadComics');
      host.results['favorites.loadFolders'] = <Object? Function()>[
        () => <String, Object?>{
              'folders': <Object?, Object?>{'-1': 'All (12)', 3: '收藏夹 3', 4: ''},
              'favorited': <Object?>[],
            },
      ];
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
      ))!;
      final res = await favorite.loadFolders!();
      expect(res.error, isFalse);
      expect(res.data.keys, <String>['-1', '3', '4']);
      expect(res.data['3'], '收藏夹 3');
      expect(res.data['4'], '4');
      expect(
        detectAllFavoritesFolderId(res.data),
        '-1',
        reason: '名称含 All 的那项就是源声明的「全部」',
      );
    });

    test('loadFolders 成功 / 空表都落日志：空表 WARNING 带 jsKey，区分「没请求」与「没选项」',
        () async {
      // 2026-12-15 真机排查：loadFolders 成功返回 0 个夹时此前一条日志都没有，
      // 与「根本没调 loadFolders」不可区分。这里钉住两条日志口径。
      LogManager.clear();
      final host = _FakeFavoritesHost(sourceKey: 'wnacg');
      installRuntime(host, jsKey: 'wnacg');
      host.methods
        ..remove('favorites.loadNext')
        ..add('favorites.loadComics');
      host.results['favorites.loadFolders'] = <Object? Function()>[
        () => <String, Object?>{
              'folders': <Object?, Object?>{'7': '收藏架', '8': 'cos'},
              'favorited': <Object?>[],
            },
        () => <String, Object?>{
              'folders': <Object?, Object?>{},
              'favorited': <Object?>[],
            },
      ];
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: 'wnacg',
        title: '绅士漫画',
        declaration: JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
      ))!;

      final ok = await favorite.loadFolders!();
      expect(ok.error, isFalse);
      expect(ok.data.length, 2);
      expect(
        LogManager.logs.any((log) =>
            log.title == 'JS源' &&
            log.level == LogLevel.info &&
            log.content.contains('wnacg 的 favorites.loadFolders 返回 2 个收藏夹')),
        isTrue,
        reason: '成功也要留一条，日志才能证明 loadFolders 真的被调过',
      );

      LogManager.clear();
      final empty = await favorite.loadFolders!();
      expect(empty.error, isFalse);
      expect(empty.data, isEmpty);
      expect(
        LogManager.logs.any((log) =>
            log.title == 'JS源' &&
            log.level == LogLevel.warning &&
            log.content.contains('wnacg 的 favorites.loadFolders 返回 0 个收藏夹')),
        isTrue,
        reason: '空表是用户看到「暂无收藏夹」的直接原因，必须 WARNING',
      );
    });

    test('未登录文案 → ResErrorCode.loginRequired（网络收藏页会给「去登录」）',
        () async {
      final host = _FakeFavoritesHost();
      installRuntime(host);
      host.methods
        ..remove('favorites.loadNext')
        ..add('favorites.loadComics');
      host.results['favorites.loadComics'] = <Object? Function()>[
        () => throw JsSourceError('Login expired'),
        () => throw JsSourceError('Invalid status code: 500'),
      ];
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(multiFolder: false, hasLoadComics: true),
      ))!;
      final login = await favorite.loadComic(1);
      expect(login.error, isTrue);
      expect(login.errorCode, ResErrorCode.loginRequired);
      expect(login.errorMessage, contains('Login expired'));

      final broken = await favorite.loadComic(1);
      expect(broken.error, isTrue);
      expect(broken.errorCode, ResErrorCode.network);
    });

    test('loadFolders 未登录（源侧 throw Login expired）→ loginRequired，allFavoritesId 仍为 null',
        () async {
      // 回归用户的真实入口：多夹源打开网络收藏的第一件事就是 loadFolders。
      // 未登录时源普遍 `throw 'Login expired'`，这一条必须归成 loginRequired，
      // 页面才会给「需要登录」+「去登录」（`networkFavoriteLoginFailure`）。
      final host = _FakeFavoritesHost(sourceKey: 'wnacg');
      installRuntime(host, jsKey: 'wnacg');
      host.methods
        ..remove('favorites.loadNext')
        ..add('favorites.loadComics');
      host.results['favorites.loadFolders'] = <Object? Function()>[
        () => throw JsSourceError('Login expired'),
      ];
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: 'wnacg',
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
      ))!;
      expect(favorite.allFavoritesId, isNull,
          reason: 'wnacg 没有静态「全部」id：不登录也不该凭空造一个');

      final res = await favorite.loadFolders!();
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.loginRequired);
      expect(res.errorMessage, contains('Login expired'));
    });

    test('源没实现该方法是 unsupported，不是 network（便于区分「源不支持」）',
        () async {
      final host = _FakeFavoritesHost();
      installRuntime(host);
      host.methods.clear();
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(multiFolder: false, hasLoadComics: true),
      ))!;
      final res = await favorite.loadComic(1);
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.unsupported);
    });
  });

  // ── 8. 老索引升级：JsSources.load 从 .js 文本补出结构 ──────────────────

  group('JsSources.load 补出 favorites 结构', () {
    late Directory temp;
    late Map<String, JsSourceRecord> savedIndex;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('js_fav_upgrade_');
      savedIndex = Map<String, JsSourceRecord>.from(JsSources.index);
      JsSources.index = <String, JsSourceRecord>{};
      JsSources.resetStoreForTesting();
    });

    tearDown(() async {
      JsSources.resetStoreForTesting();
      JsSources.index = savedIndex;
      try {
        await temp.delete(recursive: true);
      } catch (_) {
        // Windows 偶发占用；临时目录残留不影响结论。
      }
    });

    String storeDir() => '${temp.path}${Platform.pathSeparator}js_sources';

    Future<void> writeIndex(List<JsSourceRecord> records) async {
      final dir = Directory(storeDir());
      await dir.create(recursive: true);
      await File('${dir.path}${Platform.pathSeparator}installations.json')
          .writeAsString(jsonEncode(<String, Object?>{
        'version': 1,
        'sources': {for (final r in records) r.key: r.toJson()},
      }));
    }

    Future<void> writeSource(String key, String text) async {
      final dir = Directory(storeDir());
      await dir.create(recursive: true);
      await File('${dir.path}${Platform.pathSeparator}$key.js')
          .writeAsString(text);
    }

    Future<Map<String, dynamic>> readIndex() async =>
        jsonDecode(await File(
                '${storeDir()}${Platform.pathSeparator}installations.json')
            .readAsString()) as Map<String, dynamic>;

    JsSourceRecord legacyRecord(String key) => JsSourceRecord(
          key: key,
          name: '老源 $key',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          declaredCapabilities: const <String>['comic', 'favorites'],
          // 老索引：三个声明字段都没有。
        );

    test('老索引 + 源码有 favorites → 补出结构并写回磁盘', () async {
      await writeIndex(<JsSourceRecord>[legacyRecord('eh')]);
      await writeSource('eh', '''
class Eh extends ComicSource {
  favorites = {
    multiFolder: true,
    loadFolders: async (comicId) => ({ folders: {} }),
    loadNext: async (next, folder) => this.getGalleries(next ?? url, false),
  }
}
''');
      await JsSources.load(dataPath: temp, initJs: '// test');

      final parsed = JsSources.index['eh']!.favorites!;
      expect(parsed.multiFolder, isTrue);
      expect(parsed.hasLoadNext, isTrue);
      expect(parsed.hasLoadFolders, isTrue);

      final persisted = (await readIndex())['sources']['eh'] as Map;
      expect(persisted['favorites'], isA<Map>());
      expect((persisted['favorites'] as Map)['loadNext'], isTrue);
    });

    test('能力位声明了 favorites 但源码里没有 → 写空声明（不凭空给入口）', () async {
      await writeIndex(<JsSourceRecord>[legacyRecord('odd')]);
      await writeSource('odd', 'class Odd extends ComicSource { }');
      await JsSources.load(dataPath: temp, initJs: '// test');

      final parsed = JsSources.index['odd']!.favorites!;
      expect(parsed.canList, isFalse);
      expect(
        buildJsFavoriteData(const JsFavoriteDataSpec(
          jsKey: 'odd',
          title: 'x',
          declaration: JsFavoritesDeclaration(),
        )),
        isNull,
      );
    });

    test('能力位没有 favorites 的源不被升级、也不写字段', () async {
      await writeIndex(<JsSourceRecord>[
        JsSourceRecord(
          key: 'plain',
          name: '普通源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          declaredCapabilities: const <String>['search'],
        ),
      ]);
      await writeSource('plain', '''
class Plain extends ComicSource {
  favorites = { multiFolder: false, loadComics: async (p, f) => ({ comics: [] }) }
}
''');
      await JsSources.load(dataPath: temp, initJs: '// test');
      // 能力位没声明 → 保持 null（未知），不因为源码里有对象就替用户打开入口。
      expect(JsSources.index['plain']!.favorites, isNull);
    });
  });

  // ── 9. 「全部收藏」的 folder id：静态核实表 ─────────────────────────────
  //
  // 判据依据（build/venera_pack_probe/comic_source/，逐个核过，只读）：
  // - ehentai.js L614/L626：`folders.set("-1", "All")`；loadNext L642
  //   `if (folder !== '-1')` 才拼 `?favcat=` ⇒ 「全部」= '-1'（写死的常量）；
  // - jm.js L710：`let folders = { "0": this.translate("All") }`；loadComics
  //   L746 `folder_id=${folder}` ⇒ 「全部」= '0'（写死的常量）；
  // - komiic.js L325-328：loadFolders 只把 GraphQL `folders` 里的真实夹塞进表，
  //   没有任何「全部」常量；loadComics L350 把 folder 直接当 `folderId: ID!`；
  // - wnacg.js L546-549：folder 表从站点 HTML `<option>` 取值并显式跳过
  //   `value === ""` 那一项，同样没有静态常量；loadComics L589 直接拼
  //   `...-c-${folder}.html.html`。
  // ⇒ komiic / wnacg **不进表**、`allFavoritesId` 为 null：源没有「全部」这一档
  //   （venera 语义），网络收藏页因此不插假「全部」、首屏就是收藏夹列表。
  //   此前兜底空串会让页面插一条点开必然 404 的假条目——用户报的「网络收藏，
  //   绅士的没能加载出收藏」正是出在这里。
  group('「全部收藏」folder id 静态表', () {
    FavoriteData build(
      String jsKey,
      JsFavoritesDeclaration declaration, {
      String title = '收藏测试源',
    }) =>
        buildJsFavoriteData(JsFavoriteDataSpec(
          jsKey: jsKey,
          title: title,
          declaration: declaration,
        ))!;

    test('ehentai / jm 的「全部」id 用源里写死的常量', () {
      final eh = build(
        'ehentai',
        const JsFavoritesDeclaration(
            multiFolder: true, hasLoadNext: true, hasLoadFolders: true),
      );
      expect(eh.allFavoritesId, '-1');

      final jm = build(
        'jm',
        const JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
      );
      expect(jm.allFavoritesId, '0');
    });

    test('komiic / wnacg 没有静态常量 → allFavoritesId 为 null（不造假「全部」）', () {
      for (final key in const <String>['komiic', 'wnacg']) {
        final data = build(
          key,
          const JsFavoritesDeclaration(
              multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
        );
        expect(data.allFavoritesId, isNull,
            reason: '$key 没有「全部」这一档：null 让页面停在收藏夹列表，'
                '空串会让页面插一条点开必然 404 的假「全部」');
      }
    });

    test('表里没有的源 → null（表只认 key，不认名字相似的源）', () {
      final data = build(
        'ehentai_mirror',
        const JsFavoritesDeclaration(multiFolder: true, hasLoadNext: true),
      );
      expect(data.allFavoritesId, isNull);
    });

    test('单文件夹源：allFavoritesId 恒为 null（folder 对整条路径不进）', () {
      final data = build(
        'nhentai',
        const JsFavoritesDeclaration(multiFolder: false, hasLoadComics: true),
      );
      expect(data.allFavoritesId, isNull);
    });

    test('loadComic 在「全部」这一级直接传静态 id（ehentai -1），不是空串', () async {
      final host = _FakeFavoritesHost(sourceKey: 'ehentai');
      installRuntime(host, jsKey: 'ehentai');
      host.results['favorites.loadNext'] = <Object? Function()>[
        () => <String, Object?>{'comics': <Object?>[], 'next': null},
      ];
      final favorite = build(
        'ehentai',
        const JsFavoritesDeclaration(multiFolder: true, hasLoadNext: true),
      );

      await favorite.loadComic(1);
      // 关键断言：folder 位是源里写死的 '-1'，而不是空串。
      // ehentai 的 `if (folder !== '-1') url += '?favcat='` 只有 '-1' 才不加参数，
      // 传空串会拼出 `?favcat=`（站点按非法分类处理）。
      expect(host.calls.single.args[1], '-1');
    });

    test('jm 的「全部」= 0：loadComic(1) 传给源的是 0，不是空串', () async {
      final host = _FakeFavoritesHost(sourceKey: 'jm');
      installRuntime(host, jsKey: 'jm');
      host.methods
        ..remove('favorites.loadNext')
        ..add('favorites.loadComics');
      host.results['favorites.loadComics'] = <Object? Function()>[
        () => <String, Object?>{'comics': <Object?>[], 'maxPage': 1},
      ];
      final favorite = build(
        'jm',
        const JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
      );

      await favorite.loadComic(1);
      // jm 的 `loadComics` 拼 `folder_id=${folder}`：'0' 才是站点认的「全部」伪夹。
      expect(host.calls.single.args, <Object?>[1, '0']);
    });

    test('komiic / wnacg 形态：「全部」这一级不调 JS，明确让用户先选夹', () async {
      for (final key in const <String>['komiic', 'wnacg']) {
        final host = _FakeFavoritesHost(sourceKey: key);
        installRuntime(host, jsKey: key);
        host.methods
          ..remove('favorites.loadNext')
          ..add('favorites.loadComics');
        host.results['favorites.loadComics'] = <Object? Function()>[
          () => <String, Object?>{'comics': <Object?>[], 'maxPage': 1},
        ];
        final favorite = build(
          key,
          const JsFavoritesDeclaration(
              multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
        );

        // 「全部」这一级：不拿空串请求、不发网络、不建引擎（错误发生在
        // runtime() 之前）。
        final all = await favorite.loadComic(1);
        expect(all.error, isTrue);
        expect(all.errorCode, ResErrorCode.unsupported);
        expect(host.calls, isEmpty,
            reason: '$key 不能在「全部」这一级拿空串去请求');

        // 用户从夹列表点进真实夹 → 原样透传，正常走 JS。
        final inFolder = await favorite.loadComic(1, '17');
        expect(inFolder.error, isFalse);
        expect(host.calls.single.args, <Object?>[1, '17']);
      }
    });

    test('loadFolders 读到的真实 id 覆盖静态表（源作者改了 id 也能纠正）', () async {
      final host = _FakeFavoritesHost(sourceKey: 'ehentai');
      installRuntime(host, jsKey: 'ehentai');
      host.results['favorites.loadFolders'] = <Object? Function()>[
        () => <String, Object?>{
              // 源改版后的「全部」id：-2
              'folders': <Object?, Object?>{'-2': 'All (9)'},
              'favorited': <Object?>[],
            },
      ];
      host.results['favorites.loadNext'] = <Object? Function()>[
        () => <String, Object?>{'comics': <Object?>[], 'next': null},
      ];
      final favorite = build(
        'ehentai',
        const JsFavoritesDeclaration(
            multiFolder: true, hasLoadNext: true, hasLoadFolders: true),
      );

      // 静态表还写着 '-1'，但 loadFolders 说现在是 '-2'。
      await favorite.loadFolders!();
      await favorite.loadComic(1);
      expect(host.calls[1].args[1], '-2');
    });

    test('表里没有的源：loadFolders 真返回 All 时，null folder 用运行期 id', () async {
      final host = _FakeFavoritesHost(sourceKey: 'wnacg');
      installRuntime(host, jsKey: 'wnacg');
      host.methods
        ..remove('favorites.loadNext')
        ..add('favorites.loadComics');
      host.results['favorites.loadFolders'] = <Object? Function()>[
        () => <String, Object?>{
              'folders': <Object?, Object?>{'-2': 'All (9)'},
              'favorited': <Object?>[],
            },
      ];
      host.results['favorites.loadComics'] = <Object? Function()>[
        () => <String, Object?>{'comics': <Object?>[], 'maxPage': 1},
      ];
      final favorite = build(
        'wnacg',
        const JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true, hasLoadFolders: true),
      );

      // 静态表没有它，但运行期读到「All」→ 「全部」这一级用认出来的 id，
      // 而不是永远报「没有全部档」。
      await favorite.loadFolders!();
      await favorite.loadComic(1);
      expect(host.calls.last.args, <Object?>[1, '-2']);
    });
  });

  // ── 10. 收藏动作的多夹/单夹口径 ──────────────────────────────────────────

  group('多夹/单夹的收藏动作口径', () {
    const comic = CustomComic('封面', '标题', 'https://c', 'gid-1234',
        <String>[], '', 'custom_js_$_jsKey');

    test('多文件夹源：不调 JS，直接返回与内置 komiic 同口径的明确提示', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host);
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(
            multiFolder: true, hasLoadComics: true, hasAddOrDelFavorite: true),
      ))!;

      // 加收藏：komiic 的 GraphQL 是 `folderId: ID!`、ehentai 拼 `favcat=...`、
      // wnacg 拼 `favc_id=...`——把 null 发给源只会得到站点原始报错。
      final added = await favorite.addOrDelFavorite!(comic, true);
      expect(added.success, isFalse);
      expect(added.errorMessage, '收藏测试源 为多收藏夹源，请在详情页选择收藏夹');

      // 取消也一样不猜夹（与 komiic.dart:136-138 一字不差的口径）。
      final removed = await favorite.addOrDelFavorite!(comic, false);
      expect(removed.success, isFalse);
      expect(removed.errorMessage, '收藏测试源 为多收藏夹源，请在详情页选择收藏夹');

      // 关键：根本没把 null folder 发给源——没有产生任何 JS 调用。
      expect(host.calls, isEmpty);
    });

    test('单文件夹源：照常调 JS（folderId / favoriteId 传 null，源侧不读它们）',
        () async {
      final host = _FakeFavoritesHost();
      installRuntime(host);
      final favorite = buildJsFavoriteData(const JsFavoriteDataSpec(
        jsKey: _jsKey,
        title: '收藏测试源',
        declaration: JsFavoritesDeclaration(
            multiFolder: false, hasLoadComics: true, hasAddOrDelFavorite: true),
      ))!;

      await favorite.addOrDelFavorite!(comic, true);
      await favorite.addOrDelFavorite!(comic, false);
      // 逐个核过的单夹源（picacg/nhentai/copy_manga/ikmmh/zaimanhua/ccc/
      // hot_manga/baozi）都不读 folderId；manhuagui 取消本来就不支持。
      expect(host.calls[0].args, <Object?>['gid-1234', null, true, null]);
      expect(host.calls[1].args, <Object?>['gid-1234', null, false, null]);
    });
  });

  // ── 11. loadNext 到底之后不再发请求 ────────────────────────────────────────

  group('loadNext 到底之后不再发请求', () {
    // 与上一个 group 同一理由：用静态表里有「全部」id 的 ehentai 形态，
    // `loadComic(1)` 的 null folder 会被换成 `-1` 去请求。
    FavoriteData data() => buildJsFavoriteData(const JsFavoriteDataSpec(
          jsKey: 'ehentai',
          title: '收藏测试源',
          declaration: JsFavoritesDeclaration(
            multiFolder: true,
            hasLoadNext: true,
            hasLoadFolders: true,
          ),
        ))!;

    test('上一页返回 next: null → 空列表收尾，不再调 JS', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host, jsKey: 'ehentai');
      host.results['favorites.loadNext'] = <Object? Function()>[
        () => <String, Object?>{
              'comics': <Object?>[_comic('a', 'A')],
              'next': null,
            },
      ];
      final favorite = data();

      final first = await favorite.loadComic(1);
      expect(first.data, hasLength(1));

      final second = await favorite.loadComic(2);
      // 页面把「空页」当「没有更多」（res.data.isEmpty → _maxPage = _page），
      // 所以返回空列表就是正确的到底信号，不需要改公共契约。
      expect(second.error, isFalse);
      expect(second.data, isEmpty);
      // 关键：没有第二次 JS 调用——ehentai 的 `loadNext(next ?? url)` 在
      // next 为 null 时会回落到**第 1 页**的 URL，不拦就等于反复重拉第一页。
      expect(host.calls, hasLength(1));
    });

    test('hasMorePages 三态：没记录过 = null（照常请求，不伪造「没有更多」）', () {
      final queue = JsFavoriteCursorQueue();
      expect(queue.hasMorePages(1, null), isNull);
      // 一个游标都没记过：第 2 页也是「未知」，宁可请求也别拦。
      expect(queue.hasMorePages(2, null), isNull);

      queue.record(1, null, null);
      expect(queue.hasMorePages(2, null), isFalse); // 第 1 页明确说了没有下一页
      expect(queue.hasMorePages(3, null), isNull); // 只记录到第 1 页，第 3 页未知

      queue.record(2, null, 'c2');
      expect(queue.hasMorePages(3, null), isTrue);
      expect(queue.hasMorePages(4, null), isNull);

      // 有游标时正常放行（不影响既有翻页路径）。
      expect(queue.cursorFor(3, null), 'c2');
    });

    test('不同 folder 的「到底」互不影响', () async {
      final host = _FakeFavoritesHost();
      installRuntime(host, jsKey: 'ehentai');
      host.results['favorites.loadNext'] = <Object? Function()>[
        // '-1'（全部）：一页就到底。
        () => <String, Object?>{'comics': <Object?>[], 'next': null},
        // '3'（具体夹）：还有下一页。
        () => <String, Object?>{'comics': <Object?>[], 'next': 'cat-next'},
        // '3' 的第 2 页：取到 'cat-next' 游标，之后到底。
        () => <String, Object?>{'comics': <Object?>[], 'next': null},
      ];
      final favorite = data();

      await favorite.loadComic(1, '-1');
      await favorite.loadComic(1, '3');
      final allDone = await favorite.loadComic(2, '-1');
      expect(allDone.data, isEmpty);
      expect(host.calls, hasLength(2)); // '-1' 的第 2 页没有再发请求

      final catNext = await favorite.loadComic(2, '3');
      expect(host.calls, hasLength(3)); // '3' 的第 2 页照常请求
      expect(host.calls[2].args[0], 'cat-next');
      expect(catNext.error, isFalse);
    });
  });

  // ── 12. 网络收藏入口的登录前提 ────────────────────────────────────────────
  //
  // 用户要求：JS 源没有登录功能（venera 那边同样不给登录入口）就不显示网络收藏
  // 入口。收藏是账号维度的数据，不能登录的源挂上 FavoriteData 只会得到一个点进去
  // 就报「未登录」的空标签页。
  //
  // ## 为什么判据只改挂载点
  //
  // 两个入口（收藏页折叠区 / 独立网络收藏页）都只按 `favoriteData != null` 筛选，
  // 所以只要 `ComicSource.jsFavoriteDataFor` 返回 null，两处自动都不再列出该源——
  // 不必在两个页面各写一份判据（那才会漂移）。
  //
  // ## 三态（详见 `ComicSource.jsSourceCanLogin` 的注释）
  //
  // * 观测到的账号元信息 → 精确判据（账密 / 网页 / Cookie 任一）；
  // * 老索引（有 `account` 能力位、无元信息）→ 乐观当能登录（不能误杀）；
  // * 能力位里没有 `account` → 明确不能登录，隐藏。
  group('网络收藏入口的登录前提', () {
    /// 造一条安装索引记录；默认能力位声明了 favorites，这样返回 null 只可能来自
    /// 登录判据，而不是「源没有收藏能力」。
    JsSourceRecord record({
      List<String> capabilities = const <String>['comic', 'favorites'],
      JsAccountCapability? account,
      JsFavoritesDeclaration? favorites =
          const JsFavoritesDeclaration(hasLoadComics: true),
    }) =>
        JsSourceRecord(
          key: _jsKey,
          name: '收藏测试源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          declaredCapabilities: capabilities,
          account: account,
          favorites: favorites,
        );

    /// 挂进索引后走真实挂载点（`refreshJsSourceRegistrations` 就是这么调的）。
    FavoriteData? mount(JsSourceRecord r) {
      JsSources.index[_jsKey] = r;
      return ComicSource.jsFavoriteDataFor(_jsKey, '收藏测试源');
    }

    test('账密登录（account.login）→ 挂 FavoriteData', () {
      expect(
        mount(record(account: const JsAccountCapability(hasLogin: true))),
        isNotNull,
      );
    });

    test('只有网页登录（loginWithWebview.url）→ 挂 FavoriteData', () {
      expect(
        mount(record(
          account: const JsAccountCapability(
              webviewUrl: 'https://forums.e-hentai.org/login'),
        )),
        isNotNull,
      );
    });

    test('只有 Cookie 登录 → 挂 FavoriteData（防 ehentai 这类 Cookie 源被误杀）',
        () {
      // ehentai 的站点凭据就是这几个 Cookie。supportsLogin 只算账密+网页，
      // 会把「只声明 Cookie 登录」的源判成不能登录 —— 这就是本判据不能复用它
      // 的原因。
      const cookiesOnly = JsAccountCapability(
        cookieFields: <String>['ipb_member_id', 'ipb_pass_hash'],
      );
      expect(cookiesOnly.supportsLogin, isFalse,
          reason: '旧判据正是在这里漏掉 Cookie 登录的');
      expect(cookiesOnly.canLoginAnything, isTrue);
      expect(mount(record(account: cookiesOnly)), isNotNull);
    });

    test('只有 cookie validate（没有 fields）也算能登录', () {
      expect(
        mount(record(account: const JsAccountCapability(hasCookieValidate: true))),
        isNotNull,
      );
    });

    test('观测到「三种登录方式都没有」→ 不挂', () {
      // observed == true 且三者皆空：源明确声明了自己不能登录。
      expect(mount(record(account: const JsAccountCapability())), isNull);
    });

    test('网页登录声明了却没写 url（空串）→ 当作不能登录', () {
      expect(
        mount(record(account: const JsAccountCapability(webviewUrl: ''))),
        isNull,
      );
    });

    test('能力位里没有 account、也没有元信息（源根本没声明账号）→ 不挂', () {
      // happy / hcomic / hitomi 这一形态：即便哪天它声明了 favorites，也不该有
      // 网络收藏入口——源里根本没有账号对象，收藏页必然一点就报未登录。
      expect(
        mount(record(
            capabilities: const <String>['search', 'comic', 'favorites'])),
        isNull,
      );
    });

    test('索引里查不到这条记录 → 不挂（没有源就没有入口）', () {
      // 与登录入口判据「记录缺失时乐观给入口」不同：那边怕用户没出路，这里
      // 连源都不在索引里，注册链路本来就不会走到它，返回 null 只是保持封闭。
      JsSources.index.remove(_jsKey);
      expect(ComicSource.jsSourceCanLogin(_jsKey), isFalse);
      expect(ComicSource.jsFavoriteDataFor(_jsKey, '收藏测试源'), isNull);
    });

    test('能力位没有 account，但观测到账密声明 → 以观测到的为准（挂）', () {
      expect(
        mount(record(
          capabilities: const <String>['comic', 'favorites'],
          account: const JsAccountCapability(hasLogin: true),
        )),
        isNotNull,
      );
    });

    test('老索引：能力位有 account、没有元信息 → 乐观挂上（不误杀老源）', () {
      expect(
        mount(record(
            capabilities: const <String>['comic', 'favorites', 'account'])),
        isNotNull,
      );
    });

    test('unknown()（还没探过 / 探测失败）→ 退回能力位，不当成「确定不能登录」',
        () {
      // 有 account 能力位 → 乐观给入口。
      expect(
        mount(record(
          capabilities: const <String>['comic', 'favorites', 'account'],
          account: const JsAccountCapability.unknown(),
        )),
        isNotNull,
      );
      // 没有 account 能力位 → 按能力位判为不能登录。
      expect(
        mount(record(account: const JsAccountCapability.unknown())),
        isNull,
      );
    });

    test('登录判据不改变原有收藏判据：没有 favorites 声明仍是 null', () {
      expect(
        mount(record(
          capabilities: const <String>['comic', 'account'],
          account: const JsAccountCapability(hasLogin: true),
          favorites: null,
        )),
        isNull,
      );
    });

    test('内置源零影响：6 个内置源的 favoriteData 一个没少', () {
      // 内置源的 FavoriteData 由各自 built_in/*.dart 直接构造，不经过
      // jsFavoriteDataFor；这条是防「顺手把公共判据套到内置源上」的回归。
      final builtIn = ComicSource.builtIn;
      expect(
        builtIn.map((source) => source.key).toSet(),
        <String>{'picacg', 'jm', 'ehentai', 'nhentai', 'pixiv', 'komiic'},
      );
      for (final source in builtIn) {
        expect(source.favoriteData, isNotNull,
            reason: '${source.key} 的网络收藏入口被登录判据误伤');
      }
    });
  });

  group('JsAccountCapability.canLoginAnything：三种登录方式的并集', () {
    test('账密 / 网页 / Cookie 任一存在即为 true', () {
      expect(const JsAccountCapability(hasLogin: true).canLoginAnything, isTrue);
      expect(
        const JsAccountCapability(webviewUrl: 'https://x/login').canLoginAnything,
        isTrue,
      );
      expect(
        const JsAccountCapability(cookieFields: <String>['a']).canLoginAnything,
        isTrue,
      );
      expect(
        const JsAccountCapability(hasCookieValidate: true).canLoginAnything,
        isTrue,
      );
    });

    test('三者都没有（含空 URL、只声明注册页）→ false', () {
      expect(const JsAccountCapability().canLoginAnything, isFalse);
      expect(const JsAccountCapability(webviewUrl: '').canLoginAnything, isFalse);
      expect(
        const JsAccountCapability(registerWebsite: 'https://x/register')
            .canLoginAnything,
        isFalse,
        reason: '注册页只是「去注册」的链接，不是登录方式',
      );
    });
  });

  // ─────────────────────────────────────────────────────────────────────
  // 回归：安装期 favorites 探测**抛错**必须留「未知」，不能退成空声明
  //
  // ## 真机事故（2026-12-12）
  //
  // 用户报告「绅士网页那边明明有收藏夹，但网络收藏夹里没有」。源确实声明了
  // `favorites`（`wnacg.js:503` 起：multiFolder + loadComics + loadFolders + …），
  // 网页上也有收藏。
  //
  // 但安装期 `_readFavoritesDeclaration` 在 eval 抛错时**返回空声明**（canList
  // == false）。而 `jsFavoriteDataFor` 的判定是：
  //
  //     final declaration = record?.favorites ?? (能力位声明 ? 乐观 : 空);
  //     if (!declaration.canList) return null;
  //
  // 空声明**非 null**，所以走不到乐观分支 → 直接被当成「明确没有」→ 不挂
  // `FavoriteData` → 收藏页的源标签集合里根本没有这个源。用户连入口都看不到，
  // 完全不知道为什么。
  //
  // 修法：探测抛错返回 **null**（未知）；只有探测脚本**正常返回**「源没有
  // favorites 对象」时才写空声明（明确没有）。null 会让能力位兜住 → 挂上入口。
  // ─────────────────────────────────────────────────────────────────────
  group('安装期 favorites 探测：未知不能退化成「明确没有」', () {
    test('索引里 favorites 为 null + 能力位声明了 → 乐观挂入口', () {
      // 这正是「探测抛错」写入索引后的形态（见 `_readFavoritesDeclaration`）。
      final record = JsSourceRecord(
        key: _jsKey,
        name: '绅士漫画',
        version: '1.0.6',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
        // 安装期确实探到了 account（源有 login），收藏入口的第 0 道闸通过。
        account: const JsAccountCapability(hasLogin: true),
        declaredCapabilities: const ['comic', 'account', 'favorites'],
        // ⚠️ 关键：favorites 为 null（未知），不是空声明。
        favorites: null,
      );
      JsSources.index[_jsKey] = record;
      final data = ComicSource.jsFavoriteDataFor(_jsKey, '绅士漫画');
      expect(data, isNotNull,
          reason: '未知 ≠ 没有。能力位声明了 favorites 就该给入口，'
              '否则用户完全看不到这个源的网络收藏（真机事故）');
    });

    test('索引里 favorites 是空声明 + 能力位声明了 → 不给入口（明确没有）', () {
      final record = JsSourceRecord(
        key: _jsKey,
        name: '某源',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
        account: const JsAccountCapability(hasLogin: true),
        declaredCapabilities: const ['comic', 'account', 'favorites'],
        // 空声明 = 探测脚本正常返回「源没有 favorites 对象」。
        favorites: const JsFavoritesDeclaration(),
      );
      JsSources.index[_jsKey] = record;
      expect(ComicSource.jsFavoriteDataFor(_jsKey, '某源'), isNull,
          reason: '明确没有就不该挂一个点开必然报错的入口');
    });

    test('能力位没声明 favorites → 不给入口', () {
      final record = JsSourceRecord(
        key: _jsKey,
        name: '无收藏源',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
        account: const JsAccountCapability(hasLogin: true),
        declaredCapabilities: const ['comic', 'account'],
        favorites: const JsFavoritesDeclaration(),
      );
      JsSources.index[_jsKey] = record;
      expect(ComicSource.jsFavoriteDataFor(_jsKey, '无收藏源'), isNull);
    });
  });
}
