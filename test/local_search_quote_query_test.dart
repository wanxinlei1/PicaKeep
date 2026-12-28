// 32 §12 V12/V13：本地搜索必须接受在线搜索的引号查询语法。
//
// 用户路径：本地作品详情页直接点标签 → 详情页按在线语法构造
// `parody:"blue archive"`（该语法对在线正确）→ 本地搜索按空格分词后得到
// `parody:"blue` / `archive"`，任何本地标签都不包含带引号的词 → 必然 0 命中。
// 修复点是**读取侧**规范化（不改详情页、不改在线搜索）：
// `normalizeLocalSearchKeyword` 剥掉引号，下载侧与收藏侧共用同一实现。
//
// V13 用真实 SQLite 收藏库（临时受管根）验证 `LocalFavoritesManager.search`
// 的完整读取路径，而不是只测纯函数；fixture 比 UI 测试轻，但走真实的
// `_matchesFavoriteKeyword` + `getAllComics`。
//
// 12.7 追加 namespace 复数/大小写归一：外部来源常写 `Characters:"mari iochi"`，
// 本地标签以单数 `character:` 存储，必须归一到同一 namespace 才能命中。

import 'dart:ffi';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_search_core.dart';
import 'package:sqlite3/open.dart';

/// `matchesLocalDownloadedItem` 的最小 [DownloadedItem] fixture。
///
/// 与 `local_search_page_scope_test.dart` 的 `_DownloadedFixture` 同形：只实现
/// 搜索会读取的字段，避免触碰封面管线等无关依赖。
class _DownloadedFixture extends DownloadedItem {
  _DownloadedFixture({
    required this.id,
    required this.name,
    required this.tags,
  });

  @override
  final DownloadType type = DownloadType.ehentai;

  @override
  final String id;

  @override
  final String name;

  @override
  final List<String> tags;

  @override
  String get subTitle => '';

  @override
  List<String> get eps => const ['1'];

  @override
  List<int> get downloadedEps => const [1];

  @override
  double? comicSize = 12.0;

  @override
  Map<String, dynamic> toJson() =>
      <String, dynamic>{'id': id, 'name': name, 'tags': tags};

  @override
  Widget createReadingPage({int? ep, int? page}) => const SizedBox.shrink();
}

/// 蓝档案 fixture 的标签集合：值内部含空格，正是引号语法要保护的场景。
const _quoteTags = <String>[
  'parody:blue archive',
  'character:shiroko sunaookami',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));

  group('normalizeLocalSearchKeyword 剥引号', () {
    test('带 namespace 的成对引号', () {
      expect(
        normalizeLocalSearchKeyword('parody:"blue archive"'),
        'parody:blue archive',
      );
    });

    test('纯值成对引号', () {
      expect(normalizeLocalSearchKeyword('"blue archive"'), 'blue archive');
    });

    test('无引号保持不变', () {
      expect(normalizeLocalSearchKeyword('parody:blue archive'),
          'parody:blue archive');
    });

    test('空串保持不变', () {
      expect(normalizeLocalSearchKeyword(''), '');
    });

    test('多个/单个引号全部剥掉', () {
      expect(normalizeLocalSearchKeyword('a"b"c'), 'abc');
      expect(normalizeLocalSearchKeyword('a"b'), 'ab');
    });

    test('全角引号同样剥掉（中文输入法）', () {
      expect(
        normalizeLocalSearchKeyword('parody:“blue archive”'),
        'parody:blue archive',
      );
      expect(normalizeLocalSearchKeyword('＂blue archive＂'), 'blue archive');
    });

    test('引号内与整串末尾的 EH 精确后缀 \$ 剥掉', () {
      expect(
        normalizeLocalSearchKeyword('parody:"blue archive\$"'),
        'parody:blue archive',
      );
      expect(
        normalizeLocalSearchKeyword('parody:blue archive\$'),
        'parody:blue archive',
      );
    });

    test('值中间的 \$ 保留（不是 EH 精确后缀）', () {
      expect(normalizeLocalSearchKeyword('price\$5'), 'price\$5');
      expect(normalizeLocalSearchKeyword('a\$b\$c'), 'a\$b\$c');
    });
  });

  group('matchesLocalDownloadedItem 接受引号查询（V12）', () {
    final item = _DownloadedFixture(
      id: 'eh-quote-1',
      name: 'Blue Archive work',
      tags: _quoteTags,
    );

    test('带引号的 namespace 查询命中', () {
      expect(
        matchesLocalDownloadedItem(item, 'parody:"blue archive"'),
        isTrue,
      );
    });

    test('无引号版本同样命中（对照）', () {
      expect(matchesLocalDownloadedItem(item, 'parody:blue archive'), isTrue);
    });

    test('带引号的不存在值不命中', () {
      expect(
        matchesLocalDownloadedItem(item, 'parody:"nonexistent"'),
        isFalse,
      );
    });

    test('纯值引号查询按空格分词命中', () {
      expect(matchesLocalDownloadedItem(item, '"blue archive"'), isTrue);
    });

    test('全角引号与 \$ 精确后缀同样命中', () {
      expect(
        matchesLocalDownloadedItem(item, 'parody:“blue archive”'),
        isTrue,
      );
      expect(
        matchesLocalDownloadedItem(item, 'parody:"blue archive\$"'),
        isTrue,
      );
    });
  });

  group('namespace 复数归一化（12.7）', () {
    test('复数 namespace 转单数，引号内的值保持原样', () {
      expect(
        normalizeLocalSearchKeyword('Characters:"mari iochi"'),
        'character:mari iochi',
      );
      expect(
        normalizeLocalSearchKeyword('Artists:"foo bar"'),
        'artist:foo bar',
      );
      expect(
        normalizeLocalSearchKeyword('Parodies:"blue archive"'),
        'parody:blue archive',
      );
      expect(normalizeLocalSearchKeyword('Groups:"x"'), 'group:x');
      expect(
        normalizeLocalSearchKeyword('Languages:"chinese"'),
        'language:chinese',
      );
    });

    test('categories 映射为 reclass，tags 保持 tags', () {
      expect(
        normalizeLocalSearchKeyword('Categories:"doujinshi"'),
        'reclass:doujinshi',
      );
      expect(normalizeLocalSearchKeyword('Tags:"x"'), 'tags:x');
    });

    test('单数大写 namespace 也转小写', () {
      expect(normalizeLocalSearchKeyword('Character:"x"'), 'character:x');
    });

    test('已规范或无冒号串保持不变', () {
      expect(
        normalizeLocalSearchKeyword('parody:blue archive'),
        'parody:blue archive',
      );
      expect(normalizeLocalSearchKeyword('blue archive'), 'blue archive');
    });

    test('只归一第一个冒号前的 head，值内的冒号保留', () {
      expect(
        normalizeLocalSearchKeyword('character:foo:bar'),
        'character:foo:bar',
      );
      expect(
        normalizeLocalSearchKeyword('Characters:foo:bar'),
        'character:foo:bar',
      );
    });

    test('与全角引号、\$ 精确后缀叠加时仍归一', () {
      expect(
        normalizeLocalSearchKeyword('Characters:“mari iochi”'),
        'character:mari iochi',
      );
      expect(
        normalizeLocalSearchKeyword('Characters:"mari iochi\$"'),
        'character:mari iochi',
      );
    });

    test('matchesLocalDownloadedItem 接受 Characters 复数引号查询', () {
      final item = _DownloadedFixture(
        id: 'eh-ns-1',
        name: 'Mari work',
        tags: const ['character:mari iochi'],
      );

      expect(
        matchesLocalDownloadedItem(item, 'Characters:"mari iochi"'),
        isTrue,
      );
      expect(matchesLocalDownloadedItem(item, 'character:mari iochi'), isTrue);
      expect(
        matchesLocalDownloadedItem(item, 'Characters:"nonexistent"'),
        isFalse,
      );
    });

    test('中文查询 + 翻译别名命中英文标签（点了就是译文也能搜到）', () {
      final item = _DownloadedFixture(
        id: 'eh-ns-2',
        name: 'Mari work',
        tags: const ['character:mari iochi'],
      );

      // 模拟 `_search('伊落玛丽')` 自动反查得到的英文 key 别名。
      expect(
        matchesLocalDownloadedItem(
          item,
          '伊落玛丽',
          aliases: const ['mari iochi'],
        ),
        isTrue,
      );
      // 无别名时中文不会凭空命中英文标签，证明命中来自别名链路。
      expect(matchesLocalDownloadedItem(item, '伊落玛丽'), isFalse);
    });
  });

  group('LocalFavoritesManager.search 接受引号查询（V13）', () {
    final manager = LocalFavoritesManager();
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('pk_quote_fav_');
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
      try {
        await root.delete(recursive: true);
      } catch (_) {
        // Windows 上 sqlite 句柄有时仍占用临时目录；不把清理失败当业务失败。
      }
    });

    test('带引号关键词命中同一收藏作品', () async {
      await manager.addComic(
        'A',
        FavoriteItem(
          target: 'fav-quote-1',
          name: 'Blue Archive work',
          coverPath: '',
          author: 'Fixture',
          type: FavoriteType.ehentai,
          tags: _quoteTags,
        ),
      );

      expect(manager.search('parody:"blue archive"'), hasLength(1));
      expect(manager.search('parody:blue archive'), hasLength(1));
      expect(manager.search('parody:"nonexistent"'), isEmpty);
    });

    test('namespace 复数大写同样命中（Characters）', () async {
      await manager.addComic(
        'A',
        FavoriteItem(
          target: 'fav-ns-1',
          name: 'Mari work',
          coverPath: '',
          author: 'Fixture',
          type: FavoriteType.ehentai,
          tags: const ['character:mari iochi'],
        ),
      );

      expect(manager.search('Characters:"mari iochi"'), hasLength(1));
      expect(manager.search('character:mari iochi'), hasLength(1));
      expect(manager.search('Characters:"nonexistent"'), isEmpty);
    });
  });
}
