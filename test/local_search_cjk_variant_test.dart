// 45 号计划 §14：作者名跨字型（简/繁/日新字）与空格变体匹配。
//
// 覆盖 V1–V7（2026-12-15 复审扩充）：
// - V1 折叠表样例（原 18 字 + 复审映射/常见简体保护/旧异体回并）、空格变体、
//   代理对安全、链式收敛与真实场景串；
// - V2 NH/JM 混合 fixture 的六种查询写法全部同时命中两类、无关词不命中；
//   覆盖真实 `LocalLibraryComicItem` 包装层（sourceRowJson 链路）；
// - V3 `tagAliasesForTag` 折叠反查（既有「伊落玛丽→mari iochi」不回归）；
// - V4 `authorAliasesForName` 只扫 artist 命名空间；多别名值（`|` 拆段）、
//   多作者 chip（`,，、` 拆段汇总）与缓存随表替换失效；
// - V5 建议：输入 `长濑` / `長瀬` 同时给出 `作者: 长濑彻` 与 `作者: nagase tooru`；
// - V6 作者点击：`authorClick` 模式、表未就绪时重放按最新表重算 artist 别名、
//   显式空别名底层契约保留；页面层见 `local_search_page_scope_test` V5b/V5c、
//   `local_search_shared_widgets_test` 下载页作者点击/表晚到重放；
// - 真实标签表复核：`长濑彻` 六写法、`予報/渋沢/澁澤/格闘/戦闘/南郷/研究` 等
//   真实条目、多别名作者名；
// - V7 收藏搜索（真实 `LocalFavoritesManager` + 临时 sqlite 根）：折叠与别名生效。
//
// 真机场景（2026-12-15）：NH `Artists=['nagase tooru']`（详情页显示 `長瀬 徹`）；
// JM `author='长濑彻'`，标题混有 `[長瀬彻]` 与 `(長瀬 徹)`。
library;

import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/components/local_search/local_search_controller.dart';
import 'package:picakeep/foundation/cjk_variant_fold.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_search_core.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:sqlite3/open.dart';

/// 与真机一致的简/繁表 fixture：artist `nagase tooru → 長瀬 徹`（繁表 `長瀨 徹`）。
///
/// 另含真实 `tags.json` 形态的多别名 author（`|` 分隔）与多作者 chip 用条目：
/// `uran → URAN | 雨兰`、`aya → AYA | 蓝夜`、`ruri → ルリ | るり | 瑠璃`、
/// `author a → A | 甲`、`author b → B | 乙`。
const _fixtureCn = <String, Map<String, String>>{
  'artist': <String, String>{
    'nagase tooru': '長瀬 徹',
    'uran': 'URAN | 雨兰',
    'aya': 'AYA | 蓝夜',
    'ruri': 'ルリ | るり | 瑠璃',
    'author a': 'A | 甲',
    'author b': 'B | 乙',
  },
  'character': <String, String>{'mari iochi': '伊落玛丽'},
  'cosplayer': <String, String>{'ai lei jiang': '少女映画'},
  'parody': <String, String>{'blue archive': '蔚蓝档案'},
};
const _fixtureTw = <String, Map<String, String>>{
  'artist': <String, String>{'nagase tooru': '長瀨 徹'},
  'cosplayer': <String, String>{'ai lei jiang': '少女映畫'},
};

NhentaiDownloadedComic _nh() => NhentaiDownloadedComic(
      comicID: 'nh1',
      title: 'Nagase Tooru no Eromanga-teki na Seikatsu',
      tagList: const <String>[],
      categorizedTags: const <String, List<String>>{
        'Artists': <String>['nagase tooru'],
        'Tags': <String>['single female'],
      },
    );

DownloadedJmComic _jmBracket() => DownloadedJmComic(
      comicId: 'jm1',
      name: '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
      author: '长濑彻',
      downloadedChapters: const <int>[1],
    );

DownloadedJmComic _jmParen() => DownloadedJmComic(
      comicId: 'jm2',
      name: '[白杨汉化组] (長瀬 徹) 猫耳としっぽ 2',
      author: '长濑彻',
      downloadedChapters: const <int>[1],
    );

/// 与真实搜索链路一致：查询词自动反查别名后再交给匹配核心。
bool _hitsWithAutoAliases(DownloadedItem item, String query) {
  final aliases = expandAliasesForSmartMatch(
    tagAliasesForTag(query),
    enabled: false,
  );
  return matchesLocalDownloadedItem(item, query, aliases: aliases);
}

/// `LocalLibraryComicItem` 构造（下载页真实拿到的扫描期包装层）。
LocalLibraryComicItem _localItem({
  required String itemId,
  required String originalId,
  required DownloadType type,
  required String name,
  required String sourceDisplayName,
  required String rowJson,
}) =>
    LocalLibraryComicItem(
      itemId: itemId,
      originalId: originalId,
      type: type,
      name: name,
      subTitle: '',
      tags: const <String>[],
      sourceDisplayName: sourceDisplayName,
      fileSystemPath: '/tmp/$originalId',
      episodeFiles: const <int, List<String>>{},
      downloadedEps: const <int>[1],
      eps: const <String>['第一章'],
      localCoverPath: null,
      localStorageExists: true,
      canDelete: true,
      aliases: const <String>[],
      sourceRowJson: rowJson,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 仅 Windows 需要显式加载项目自带的 sqlite3.dll（与既有收藏测试一致）。
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
  );

  setUp(() {
    resetTagTranslationsForTesting();
    setTagTranslationsForTesting(_fixtureCn, tw: _fixtureTw);
  });
  tearDown(resetTagTranslationsForTesting);

  group('V1 CJK 折叠表', () {
    test('18 个验收样例全部按要求折叠', () {
      const expected = <String, String>{
        '長': '长',
        '瀬': '濑',
        '瀨': '濑',
        '徹': '彻',
        '桜': '樱',
        '沢': '泽',
        '広': '广',
        '黒': '黑',
        '竜': '龙',
        '亜': '亚',
        '絵': '绘',
        '値': '值',
        '兎': '兔',
        '万': '万',
        '与': '与',
        '両': '两',
        '並': '并',
        '乗': '乘',
      };
      for (final entry in expected.entries) {
        expect(
          foldCjkVariants(entry.key),
          entry.value,
          reason: '${entry.key} 应折叠为 ${entry.value}',
        );
      }
    });

    test('复审新增：日新候选优先化简 / 例外 / 旧异体回并', () {
      const expected = <String, String>{
        // JP 候选优先化简 / 显式例外
        '予': '预',
        '渋': '涩', '澁': '涩',
        '郷': '乡', '鄕': '乡',
        '闘': '斗', '鬭': '斗',
        '挙': '举', '擧': '举',
        '弁': '辩',
        '鉱': '矿',
        '姉': '姐', '姊': '姐',
        '敍': '叙', '敘': '叙', '叙': '叙',
        // 常见简体保护后，旧异体反向归并
        '硏': '研', '愼': '慎', '晄': '晃', '槪': '概', '甁': '瓶',
        '飜': '翻', '萠': '萌', '襃': '褒', '郞': '郎',
        // 冲突/落选旧异体
        '竝': '并', '倂': '并', '緖': '绪', '衞': '卫', '餠': '饼',
        '颕': '颖', '頴': '颖', '穎': '颖',
      };
      for (final entry in expected.entries) {
        expect(
          foldCjkVariants(entry.key),
          entry.value,
          reason: '${entry.key} 应折叠为 ${entry.value}',
        );
      }
    });

    test('常见简体保持自身；不同义字/旧落点不误合并', () {
      const preserved = <String>[
        // 复审保护：JP 表本会折成旧异体/异字；真实表影响见生成文件头
        '研', '慎', '晃', '概', '瓶', '翻', '萌', '褒', '郎', '沪',
        // 不同义：不得把 辨/瓣 并入 辩；豫 不并入 预
        '辨', '瓣', '豫',
        // 首轮护栏：TS 自映射候选保持原样
        '坏', '沈', '么', '像', '俱', '覆', '瞭', '藉', '祇', '万', '与',
      ];
      for (final char in preserved) {
        expect(foldCjkVariants(char), char, reason: '$char 应保持自身');
      }
      // 常见词整体不被改坏（防止 研究→硏究、慎重→愼重、固定概念→固定槪念）。
      expect(foldCjkVariants('研究'), '研究');
      expect(foldCjkVariants('研究'), isNot(contains('硏')));
      expect(foldCjkVariants('慎重'), '慎重');
      expect(foldCjkVariants('固定概念'), '固定概念');
      expect(foldCjkVariants('破坏神'), '破坏神');
      expect(foldCjkVariants('沈没'), '沈没');
      expect(foldCjkVariants('什么'), '什么');
      expect(foldCjkVariants('好像'), '好像');
      expect(foldCjkVariants('俱乐部'), '俱乐部');
      // 沪 与 滤 不再被过量合并。
      expect(foldCjkVariants('沪'), isNot('滤'));
      expect(foldCjkVariants('滬'), '沪');
      expect(foldCjkVariants('濾'), '滤');
    });

    test('真实场景串折叠（予報/渋沢/澁澤/格闘/戦闘/南郷/研究 等）', () {
      const cases = <String, String>{
        '雨音連鎖予報': '雨音连锁预报',
        '快晴予報': '快晴预报',
        '渋沢隼人': '涩泽隼人',
        '澁澤鋭樹': '涩泽锐树',
        '苦渋しくろ': '苦涩しくろ',
        '格闘王国': '格斗王国',
        '戦闘的越中': '战斗的越中',
        'ミサキ闘': 'ミサキ斗',
        '南郷じんげる': '南乡じんげる',
        '研究': '研究',
        '慎重': '慎重',
        '二飜三十符': '二翻三十符',
      };
      for (final entry in cases.entries) {
        expect(
          foldCjkForMatch(entry.key),
          entry.value,
          reason: '「${entry.key}」应折叠为「${entry.value}」',
        );
      }
      // 繁体查询与日文原字查询在折叠后都落到同一简体形。
      expect(foldCjkForMatch('預報'), '预报');
      expect(foldCjkForMatch('格鬥'), '格斗');
      expect(foldCjkForMatch('南鄉'), '南乡');
    });

    test('拉丁/假名/无映射汉字原样保留，代理对不被破坏', () {
      expect(foldCjkVariants('nagase tooru'), 'nagase tooru');
      expect(foldCjkVariants('ながせ とおる'), 'ながせ とおる');
      expect(foldCjkVariants('ABC-123_猫'), 'ABC-123_猫');
      // 𠮷（U+20BB7）是 CJK 扩展 B 代理对，不在折叠表中，必须原样保留。
      expect(foldCjkVariants('𠮷野家'), '𠮷野家');
      final mixed = foldCjkVariants('長𠮷瀬 徹');
      expect(mixed, '长𠮷濑 彻');
      expect(mixed.runes.length, 5, reason: '逐 rune 折叠，不能按 code unit 切坏代理对');
      expect(mixed.contains('𠮷'), isTrue);
    });

    test('空格变体：折叠+去空白后 長瀬 徹 ≡ 長瀬彻 ≡ 长濑彻', () {
      expect(foldCjkForMatch('長瀬 徹'), '长濑彻');
      expect(foldCjkForMatch('長瀬彻'), '长濑彻');
      expect(foldCjkForMatch('长濑彻'), '长濑彻');
      expect(compactCjkWhitespace('長瀬　徹\t\n'), '長瀬徹');
      expect(compactCjkWhitespace('nagase\u00A0tooru'), 'nagasetooru');
      expect(cjkMatchEquals('长濑彻', '長瀬 徹'), isTrue);
      expect(cjkMatchContains('(長瀬 徹)', '长濑'), isTrue);
      expect(cjkMatchContains('nagase tooru', 'nagasetooru'), isTrue);
      expect(cjkMatchContains('nagase tooru', '長瀬'), isFalse);
    });

    test('链式映射在生成期收敛到不动点', () {
      // 复审后链：戱→戯→戏、薴→苧→苎、蕓→芸→艺、頴→颕→颖；敘/叙/敍 均收敛到叙。
      expect(foldCjkVariants('戱'), '戏');
      expect(foldCjkVariants('戯'), '戏');
      expect(foldCjkVariants('薴'), '苎');
      expect(foldCjkVariants('苧'), '苎');
      expect(foldCjkVariants('蕓'), '艺');
      expect(foldCjkVariants('芸'), '艺');
      expect(foldCjkVariants('頴'), '颖');
      expect(foldCjkVariants('颕'), '颖');
      expect(foldCjkVariants('穎'), '颖');
      expect(foldCjkVariants('敘'), '叙');
      expect(foldCjkVariants('叙'), '叙');
      expect(foldCjkVariants('敍'), '叙');
      // 幂等：折叠一次即到达最终形。
      for (final sample in const <String>['長瀬 徹', '叙', '沪', '戱', '頴']) {
        final once = foldCjkVariants(sample);
        expect(foldCjkVariants(once), once, reason: '$sample 折叠应幂等');
      }
    });
  });

  group('V2 匹配层：NH/JM 混合 fixture', () {
    const queries = <String>[
      '长濑彻',
      '长濑 彻',
      '長瀬',
      '長瀬彻',
      '長瀬 徹',
      'nagase tooru',
    ];

    test('六种查询写法全部同时命中 NH 与两本 JM', () {
      final items = <DownloadedItem>[_nh(), _jmBracket(), _jmParen()];
      for (final query in queries) {
        for (final item in items) {
          expect(
            _hitsWithAutoAliases(item, query),
            isTrue,
            reason: '查询「$query」应命中 ${item.id}',
          );
        }
      }
    });

    test('无关词不命中', () {
      final items = <DownloadedItem>[_nh(), _jmBracket(), _jmParen()];
      for (final query in const <String>['完全无关的词', '大槻', 'blue archive']) {
        for (final item in items) {
          expect(
            _hitsWithAutoAliases(item, query),
            isFalse,
            reason: '查询「$query」不应命中 ${item.id}',
          );
        }
      }
    });

    test('ASCII 空格变体：nagasetooru 命中 nagase tooru（与 cjkMatchContains 一致）', () {
      expect(cjkMatchContains('nagase tooru', 'nagasetooru'), isTrue);
      expect(matchesLocalDownloadedItem(_nh(), 'nagase tooru'), isTrue);
      // 纯 ASCII 词同样享受「去空白」语义（不是跳过兜底）。
      expect(matchesLocalDownloadedItem(_nh(), 'nagasetooru'), isTrue);
      // JM 无 ASCII 字段：仅靠 CJK 别名才能命中；无别名时不应误中。
      expect(matchesLocalDownloadedItem(_jmBracket(), 'nagasetooru'), isFalse);
      expect(
        matchesLocalDownloadedItem(_jmBracket(), 'nagasetooru',
            aliases: const <String>['長瀬 徹']),
        isTrue,
      );
    });

    test('NH 靠别名命中中文查询；JM 靠别名命中英文查询', () {
      final nh = _nh();
      final jm = _jmBracket();
      // 中文查询 → NH 无中文字段，纯靠 artist 别名 nagase tooru 命中。
      expect(matchesLocalDownloadedItem(nh, '长濑彻', aliases: const []), isFalse);
      final cnAliases = tagAliasesForTag('长濑彻');
      expect(cnAliases, contains('nagase tooru'));
      expect(matchesLocalDownloadedItem(nh, '长濑彻', aliases: cnAliases), isTrue);
      // 英文查询 → JM 标题/作者均无拉丁字，纯靠 長瀬 徹 别名命中。
      expect(matchesLocalDownloadedItem(jm, 'nagase tooru', aliases: const []),
          isFalse);
      final enAliases = tagAliasesForTag('nagase tooru');
      expect(enAliases, contains('長瀬 徹'));
      expect(
        matchesLocalDownloadedItem(jm, 'nagase tooru', aliases: enAliases),
        isTrue,
      );
    });

    test('LocalLibraryComicItem 包装层（sourceRowJson）同样命中', () {
      final nhLocal = _localItem(
        itemId: 'local_download::src::nhentai1',
        originalId: 'nhentai1',
        type: DownloadType.nhentai,
        name: 'Nagase Tooru no Eromanga-teki na Seikatsu',
        sourceDisplayName: 'NHentai',
        rowJson: jsonEncode(<String, dynamic>{
          'comicID': '1',
          'title': 'Nagase Tooru no Eromanga-teki na Seikatsu',
          'tags': <String>['single female'],
          'categorizedTags': <String, List<String>>{
            'Artists': <String>['nagase tooru'],
            'Tags': <String>['single female'],
          },
        }),
      );
      final jmLocal = _localItem(
        itemId: 'local_download::src::jm1466163',
        originalId: 'jm1466163',
        type: DownloadType.jm,
        name: '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
        sourceDisplayName: '禁漫',
        rowJson: jsonEncode(<String, dynamic>{
          'comic': <String, dynamic>{
            'id': '1466163',
            'name': '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
            'author': <String>['长濑彻'],
            'tags': <String>[],
          },
          'downloadedChapters': <int>[1],
          'epNames': <String>[],
        }),
      );
      for (final query in queries) {
        expect(_hitsWithAutoAliases(nhLocal, query), isTrue,
            reason: 'NH 包装层应命中「$query」');
        expect(_hitsWithAutoAliases(jmLocal, query), isTrue,
            reason: 'JM 包装层应命中「$query」');
      }
      expect(_hitsWithAutoAliases(nhLocal, '完全无关'), isFalse);
    });
  });

  group('V3 tagAliasesForTag 折叠反查', () {
    test('简/繁/日新/空格写法互查 artist 表', () {
      expect(tagAliasesForTag('长濑彻'), contains('nagase tooru'));
      expect(tagAliasesForTag('長瀬彻'), contains('nagase tooru'));
      expect(tagAliasesForTag('長瀬 徹'), contains('nagase tooru'));
      expect(tagAliasesForTag('長瀬'), contains('nagase tooru'));
      expect(tagAliasesForTag('nagase tooru'), contains('長瀬 徹'));
    });

    test('既有「伊落玛丽→mari iochi」与单字保护不回归', () {
      expect(tagAliasesForTag('伊落玛丽'), contains('mari iochi'));
      expect(tagAliasesForTag('mari iochi'), contains('伊落玛丽'));
      expect(tagAliasesForTag('少女映画'), contains('ai lei jiang'));
      expect(tagAliasesForTag('女'), isEmpty);
      expect(tagAliasesForTag('完全不存在'), isEmpty);
    });
  });

  group('V4 authorAliasesForName 只扫 artist', () {
    test('中文/繁中/英文作者名都能反查到 artist 别名', () {
      expect(
        authorAliasesForName('长濑彻'),
        containsAll(<String>['nagase tooru', '長瀬 徹']),
      );
      expect(authorAliasesForName('長瀬 徹'), contains('nagase tooru'));
      expect(authorAliasesForName('長瀬彻'), contains('nagase tooru'));
      expect(
        authorAliasesForName('nagase tooru'),
        containsAll(<String>['nagase tooru', '長瀬 徹']),
      );
    });

    test('非 artist 词不返回其它命名空间的 key', () {
      // 这些词在 character / cosplayer / parody 表里，通用标签反查能命中，
      // 但作者点击不应带出它们。
      expect(tagAliasesForTag('伊落玛丽'), contains('mari iochi'));
      expect(tagAliasesForTag('少女映画'), contains('ai lei jiang'));
      expect(tagAliasesForTag('blue archive'), contains('蔚蓝档案'));
      expect(authorAliasesForName('伊落玛丽'), isEmpty);
      expect(authorAliasesForName('少女映画'), isEmpty);
      expect(authorAliasesForName('blue archive'), isEmpty);
    });

    test('单字与未知名保护', () {
      expect(authorAliasesForName('濑'), isEmpty);
      expect(authorAliasesForName('完全不存在'), isEmpty);
      expect(authorAliasesForName(''), isEmpty);
    });

    test('value 按 | 拆段：雨兰/蓝夜/瑠璃 命中 key 并回传可用别名', () {
      expect(
        authorAliasesForName('雨兰'),
        containsAll(<String>['uran', 'URAN', '雨兰']),
      );
      expect(authorAliasesForName('URAN'), contains('雨兰'));
      expect(authorAliasesForName('蓝夜'), contains('aya'));
      expect(authorAliasesForName('瑠璃'), contains('ruri'));
      expect(authorAliasesForName('ruri'), contains('瑠璃'));
      // 整串带空格/分隔符的 value 不作为单个别名返回（会被匹配层按空格拆出 '|' 词）。
      expect(authorAliasesForName('雨兰'), isNot(contains('URAN | 雨兰')));
    });

    test('多作者 chip 按 , ， 、 拆段并逐个匹配、汇总', () {
      for (final query in const <String>['A, B', 'A，B', 'A、B', 'A | B']) {
        expect(
          authorAliasesForName(query),
          containsAll(<String>['author a', 'author b']),
          reason: '多作者查询「$query」应汇总两个 artist 的别名',
        );
      }
      // 多别名整串查询（带 |）同样命中。
      expect(authorAliasesForName('URAN | 雨兰'), contains('uran'));
    });

    test('authorAliasesForName 缓存随标签表替换失效', () {
      expect(authorAliasesForName('雨兰'), contains('uran'));
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'artist': <String, String>{'other artist': '雨兰'},
      });
      final updated = authorAliasesForName('雨兰');
      expect(updated, contains('other artist'));
      expect(updated, isNot(contains('uran')));
    });
  });

  group('V5 建议层折叠', () {
    LocalSearchController buildController() {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      addTearDown(controller.dispose);
      controller.setTagTranslationsReady(true);
      controller.setChips(const <String>[
        '作者: 长濑彻',
        '作者: nagase tooru',
        'parody:blue archive',
      ]);
      return controller;
    }

    for (final input in const <String>['长濑', '長瀬', '長瀬彻', '長瀬 徹', '长濑彻']) {
      test('输入「$input」同时建议 作者: 长濑彻 与 作者: nagase tooru', () {
        final controller = buildController();
        controller.updateSuggestions(input);
        final values = controller.suggestions.map((s) => s.value).toList();
        expect(values, contains('作者: 长濑彻'));
        expect(values, contains('作者: nagase tooru'));
        // 没命中英文标签建议（避免折叠把无关 chips 带出来）。
        expect(values, isNot(contains('parody:blue archive')));
      });
    }

    test('英文输入走直配：nagase 命中 作者: nagase tooru', () {
      final controller = buildController();
      controller.updateSuggestions('nagase');
      expect(
        controller.suggestions.map((s) => s.value),
        contains('作者: nagase tooru'),
      );
    });

    test('标签表替换后折叠缓存失效（不返回旧表结果）', () {
      final controller = buildController();
      controller.updateSuggestions('長瀬');
      expect(
        controller.suggestions.map((s) => s.value),
        contains('作者: nagase tooru'),
      );

      // 替换 artist 表：長瀬 徹 现在只对应 other author。
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'artist': <String, String>{'other author': '長瀬 徹'},
      });
      controller.setChips(const <String>['作者: nagase tooru', '作者: other author']);
      controller.updateSuggestions('長瀬');
      final values = controller.suggestions.map((s) => s.value).toList();
      expect(values, contains('作者: other author'));
      expect(values, isNot(contains('作者: nagase tooru')));
    });

    test('纯中文标签建议仍走原逻辑（蔚蓝 → blue archive 译文）', () {
      final controller = buildController();
      controller.setChips(const <String>['parody:blue archive']);
      controller.updateSuggestions('蔚蓝');
      expect(controller.suggestions.single.value, 'blue archive');
      expect(controller.suggestions.single.cn, '蔚蓝档案');
    });
  });

  group('V6 作者点击：artist 别名 + 匹配核心两类命中', () {
    for (final input in const <String>['长濑彻', 'nagase tooru']) {
      test('点击「$input」：aliases 为 artist 别名，NH 与 JM 同时命中', () async {
        final controller = LocalSearchController(
          triggerMode: LocalSearchTriggerMode.submit,
        );
        addTearDown(controller.dispose);
        controller.setTagTranslationsReady(true);
        final queries = <LocalSearchQuery>[];
        controller.onSearch = queries.add;

        final aliases = authorAliasesForName(input);
        expect(aliases, isNotEmpty);
        await controller.search(keyword: input, aliases: aliases);
        final query = queries.single;
        expect(query.aliasesExplicit, isTrue);
        expect(query.aliases, isNotEmpty);
        expect(
          query.aliases,
          anyOf(contains('nagase tooru'), contains('長瀬 徹')),
        );

        for (final item in <DownloadedItem>[_jmBracket(), _jmParen(), _nh()]) {
          expect(
            matchesLocalDownloadedItem(item, query.keyword,
                aliases: query.aliases),
            isTrue,
            reason: '点击作者「$input」后 ${item.id} 应命中',
          );
        }
      });
    }

    test('未命中 artist 表时按空别名处理，不退化为通用标签反查', () async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      addTearDown(controller.dispose);
      controller.setTagTranslationsReady(true);
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;

      final aliases = authorAliasesForName('少女映画');
      expect(aliases, isEmpty);
      await controller.search(keyword: '少女映画', aliases: aliases);
      expect(queries.single.aliases, isEmpty);
      expect(queries.single.aliasesExplicit, isTrue);
    });

    test('authorClick：表未就绪点作者，重放按最新表重算 artist 别名', () async {
      resetTagTranslationsForTesting();
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      addTearDown(controller.dispose);
      controller.setTagTranslationsReady(false);
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;

      await controller.search(keyword: '长濑彻', authorClick: true);
      final first = queries.single;
      expect(first.aliases, isEmpty, reason: '表未就绪时 artist 反查为空');
      expect(first.aliasesExplicit, isTrue);
      expect(controller.lastWasAuthorClick, isTrue);
      expect(controller.lastSubmittedAliases, isEmpty);

      // 表就绪 + 重放：按最新表重算 authorAliasesForName，而不是复用空列表。
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'artist': <String, String>{'nagase tooru': '長瀬 徹'},
      });
      controller.setTagTranslationsReady(true);
      await controller.replayLastSearch();
      final replay = queries.last;
      expect(replay.keyword, '长濑彻');
      expect(replay.aliases, contains('nagase tooru'));
      expect(replay.aliasesExplicit, isTrue);
      expect(controller.lastSubmittedAliases, contains('nagase tooru'));
      expect(controller.lastWasAuthorClick, isTrue);
      for (final item in <DownloadedItem>[_nh(), _jmBracket(), _jmParen()]) {
        expect(
          matchesLocalDownloadedItem(item, replay.keyword,
              aliases: replay.aliases),
          isTrue,
          reason: '重放后 ${item.id} 应命中',
        );
      }

      // 后续普通搜索：退出作者模式，重放按通用自动别名。
      await controller.search(keyword: '长濑彻');
      expect(controller.lastWasAuthorClick, isFalse);
      expect(queries.last.aliases, contains('nagase tooru'));
    });

    test('显式空别名重放仍保持空（作者模式不改变底层显式契约）', () async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      addTearDown(controller.dispose);
      controller.setTagTranslationsReady(true);
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;

      await controller.search(keyword: '长濑彻', aliases: const <String>[]);
      expect(queries.single.aliases, isEmpty);
      expect(queries.single.aliasesExplicit, isTrue);
      expect(controller.lastWasAuthorClick, isFalse);
      await controller.replayLastSearch();
      expect(queries.last.aliases, isEmpty);
      expect(queries.last.aliasesExplicit, isTrue);
    });
  });

  group('真实标签表复核（assets/tags.json + tags_tw.json）', () {
    test('长濑彻 → nagase tooru，六种写法 NH/JM 全命中', () async {
      resetTagTranslationsForTesting();
      await loadTagTranslations();
      await loadTagTranslationsTW();
      addTearDown(resetTagTranslationsForTesting);

      // 真实表规模护栏：确认加载的是完整表（测试时基准 CN 34537 / TW 34202；2026-12-15 第二批补录后 CN 34896 / TW 34561）。
      final cnCount = tagTranslations.values
          .fold<int>(0, (sum, table) => sum + table.length);
      expect(cnCount, greaterThan(30000));
      expect(tagTranslationsTW, isNotEmpty);

      expect(tagAliasesForTag('长濑彻'), contains('nagase tooru'));
      expect(tagAliasesForTag('長瀬彻'), contains('nagase tooru'));
      expect(tagAliasesForTag('長瀬 徹'), contains('nagase tooru'));
      expect(tagAliasesForTag('長瀬'), contains('nagase tooru'));
      expect(tagAliasesForTag('nagase tooru'), contains('長瀬 徹'));

      expect(
        authorAliasesForName('长濑彻'),
        containsAll(<String>['nagase tooru', '長瀬 徹']),
      );
      expect(authorAliasesForName('nagase tooru'), contains('長瀬 徹'));
      // 真实非 artist 词：character 表能反查，作者路径为空。
      expect(tagAliasesForTag('伊落玛丽'), contains('mari iochi'));
      expect(authorAliasesForName('伊落玛丽'), isEmpty);

      for (final query in const <String>[
        '长濑彻',
        '长濑 彻',
        '長瀬',
        '長瀬彻',
        '長瀬 徹',
        'nagase tooru',
      ]) {
        expect(_hitsWithAutoAliases(_nh(), query), isTrue,
            reason: '真实表：NH 应命中「$query」');
        expect(_hitsWithAutoAliases(_jmBracket(), query), isTrue,
            reason: '真实表：JM 应命中「$query」');
        expect(_hitsWithAutoAliases(_jmParen(), query), isTrue,
            reason: '真实表：JM(空格) 应命中「$query」');
      }
    });

    test('真实表：予報/渋沢/澁澤/格闘/戦闘/南郷/研究 等真实条目命中', () async {
      resetTagTranslationsForTesting();
      await loadTagTranslations();
      await loadTagTranslationsTW();
      addTearDown(resetTagTranslationsForTesting);

      // 护栏：这些值确实来自真实表（避免 fixture 拼写漂移）。
      final groups = tagTranslations['group']!.values.toSet();
      final artists = tagTranslations['artist']!.values.toSet();
      expect(groups, containsAll(<String>['雨音連鎖予報', '快晴予報']));
      expect(
        artists,
        containsAll(<String>[
          '渋沢隼人',
          '澁澤鋭樹',
          '苦渋しくろ',
          '格闘王国',
          '戦闘的越中',
          'ミサキ闘 | ミサキ糖',
          '南郷じんげる',
        ]),
      );

      DownloadedJmComic itemNamed(String name) => DownloadedJmComic(
            comicId: 'real-${name.hashCode}',
            name: name,
            downloadedChapters: const <int>[1],
          );

      // 真实值 → 查询写法（日文原字/简体/繁体）。
      const cases = <String, List<String>>{
        '雨音連鎖予報': <String>['预报', '預報', '予報'],
        '快晴予報': <String>['预报', '預報'],
        '渋沢隼人': <String>['涩泽', '澀澤'],
        '澁澤鋭樹': <String>['涩泽', '涩'],
        '苦渋しくろ': <String>['涩'],
        '格闘王国': <String>['格斗', '格鬥', '闘'],
        '戦闘的越中': <String>['战斗', '戰鬥'],
        'ミサキ闘 | ミサキ糖': <String>['斗', '闘', 'ミサキ闘'],
        '南郷じんげる': <String>['南乡', '南鄉'],
      };
      for (final entry in cases.entries) {
        final item = itemNamed(entry.key);
        for (final query in entry.value) {
          expect(
            _hitsWithAutoAliases(item, query),
            isTrue,
            reason: '真实条目「${entry.key}」应命中「$query」',
          );
        }
      }

      // 「研究」不被折成「硏究」；旧异体「硏究」反向归并后也能命中。
      expect(foldCjkForMatch('研究'), '研究');
      expect(foldCjkForMatch('研究'), isNot(contains('硏')));
      expect(_hitsWithAutoAliases(itemNamed('研究'), '研究'), isTrue);
      expect(_hitsWithAutoAliases(itemNamed('研究'), '硏究'), isTrue);
      expect(_hitsWithAutoAliases(itemNamed('慎重'), '慎重'), isTrue);

      // 别名层同样吃到折叠：涩泽→两个画师 key；预报→两个 group key。
      expect(
        tagAliasesForTag('涩泽'),
        containsAll(<String>['shibusawa hayato', 'sibusawa eiki']),
      );
      // 单字「涩」受 tagAliasesForTag 最短 2 字符保护不产生别名（匹配层直接按字命中）；
      // 两字「苦涩」经折叠匹配「苦渋しくろ」→ kuju shikuro。
      expect(tagAliasesForTag('涩'), isEmpty);
      expect(tagAliasesForTag('苦涩'), contains('kuju shikuro'));
      expect(tagAliasesForTag('格斗'), contains('kakutou oukoku'));
      expect(tagAliasesForTag('战斗'), contains('combat ecchu'));
      expect(tagAliasesForTag('南乡'), contains('nangou jingeru'));
      expect(
        tagAliasesForTag('预报'),
        containsAll(<String>['amaoto rensa yohou', 'kaisei yohou']),
      );
    });

    test('真实表：多别名值/多作者作者名反查', () async {
      resetTagTranslationsForTesting();
      await loadTagTranslations();
      await loadTagTranslationsTW();
      addTearDown(resetTagTranslationsForTesting);

      // 真实 artist value 存在 `|` 分隔多别名（URAN | 雨兰 等）。
      final artists = tagTranslations['artist']!;
      expect(artists['uran'], 'URAN | 雨兰');
      expect(artists['aya'], 'AYA | 蓝夜');
      expect(artists['ruri'], 'ルリ | るり | 瑠璃');

      expect(authorAliasesForName('雨兰'), contains('uran'));
      expect(authorAliasesForName('URAN'), contains('雨兰'));
      expect(authorAliasesForName('蓝夜'), contains('aya'));
      expect(authorAliasesForName('瑠璃'), contains('ruri'));
      expect(authorAliasesForName('URAN | 雨兰'), contains('uran'));
      // 多作者 chip：URAN, AYA 拆段后分别命中并汇总。
      expect(
        authorAliasesForName('URAN, AYA'),
        containsAll(<String>['uran', 'aya']),
      );
      // 整串带分隔符的 value 不再作为「含 | 单词」的别名返回（避免拆词后永不命中）。
      expect(authorAliasesForName('雨兰'), isNot(contains('URAN | 雨兰')));
      // key 本身含 `|` 的真实条目（hitsuji bako | sheepbox）：按 key 段也能命中。
      expect(artists['hitsuji bako | sheepbox'], 'ひつじ箱 | sheepbox');
      expect(
        authorAliasesForName('hitsuji bako'),
        containsAll(<String>['hitsuji bako', 'sheepbox']),
      );
    });
  });

  group('V7 收藏搜索（真实 LocalFavoritesManager）', () {
    late Directory root;
    late List<String> savedSettings;
    final manager = LocalFavoritesManager();

    setUp(() async {
      savedSettings = List.of(appdata.settings);
      root = await Directory.systemTemp.createTemp('pk_cjk_fav_');
      await LocalFavoriteGroupService.instance.debugReset();
      await LocalFavoriteGroupService.instance.init(
        dataRoots: <String>[root.path],
        groupRootPath: p.join(root.path, 'groups'),
        contextIndexDirectory: p.join(root.path, 'pending-context'),
      );
      await manager.init(dataRoots: <String>[root.path]);
      await manager.createFolder('A');
    });

    tearDown(() async {
      await LocalFavoriteGroupService.instance.dispose();
      await manager.dispose();
      await LocalFavoriteGroupService.instance.debugReset();
      appdata.settings
        ..clear()
        ..addAll(savedSettings);
      await root.delete(recursive: true);
    });

    FavoriteItem favorite({
      required String target,
      required String author,
      String name = '猫耳としっぽ',
      FavoriteType type = const FavoriteType(2),
      List<String> tags = const <String>[],
    }) =>
        FavoriteItem(
          target: target,
          name: name,
          coverPath: '',
          author: author,
          type: type,
          tags: tags,
        );

    test('author=长濑彻 的收藏可被 长濑彻 / 長瀬 / 長瀬彻 / 長瀬 徹 / 长濑 命中', () async {
      await manager.addComic('A', favorite(target: '1466163', author: '长濑彻'));
      for (final query in const <String>[
        '长濑彻',
        '長瀬',
        '長瀬彻',
        '長瀬 徹',
        '长濑',
      ]) {
        final hits = manager.search(query);
        expect(
          hits.map((e) => e.comic.target),
          contains('1466163'),
          reason: '收藏搜索「$query」应命中 author=长濑彻',
        );
      }
      expect(manager.search('完全无关').map((e) => e.comic.target), isEmpty);
    });

    test('别名经既有 matchAny 生效：nagase tooru + 長瀬 徹 别名命中收藏', () async {
      await manager.addComic(
        'A',
        favorite(
          target: '999999',
          author: '長瀬 徹',
          name: '作品名',
          type: const FavoriteType(6),
        ),
      );
      // 不带别名：昵称/作者都不含 nagase / tooru，搜不到。
      expect(manager.search('nagase tooru'), isEmpty);

      final aliases = tagAliasesForTag('nagase tooru');
      expect(aliases, contains('長瀬 徹'));
      final hits = manager.search('nagase tooru', aliases: aliases);
      expect(hits.map((e) => e.comic.target), contains('999999'));
    });
  });
}
