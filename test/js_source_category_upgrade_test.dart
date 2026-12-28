/// `JsSourceRecord.category` 持久化与老索引升级测试。
///
/// 三个必须锁住的行为：
/// 1. **三态不能合并**：`null`（老索引，未知）/ `none`（明确没有）/ 非空。
///    写错任何一边都会让用户要么永远没有分类页签，要么凭空多一个打开就报错的
///    空页签；
/// 2. **老索引升级**：用户已装的 31 个源不重装也要有分类结构；升级只读 `.js`
///    文本、不建引擎，并且不能覆盖安装期已经写好的字段；
/// 3. **动态分组的条目不能落盘**：loader 的结果随环境变化，索引里只保留
///    「这个分组是动态的」，下次冷启动再运行期现算。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('JsSourceRecord.category 三态持久化', () {
    JsSourceRecord record({JsCategoryDeclaration? category}) => JsSourceRecord(
          key: 'demo',
          name: '演示源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          category: category,
        );

    test('null（老索引）→ 不写 JSON 字段 → 解析回 null', () {
      final json = record().toJson();
      expect(json.containsKey('category'), isFalse);
      expect(JsSourceRecord.tryParse(json)!.category, isNull);
    });

    test('none（明确没有分类）→ 写字段 → 解析回「无入口」声明', () {
      final json = record(category: JsCategoryDeclaration.none).toJson();
      expect(json.containsKey('category'), isTrue);
      final parsed = JsSourceRecord.tryParse(json)!.category;
      expect(parsed, isNotNull);
      expect(parsed!.producesEntries, isFalse);
    });

    test('非空 → 完整往返且整条记录可 jsonEncode（无函数）', () {
      final source = record(
        category: const JsCategoryDeclaration(
          title: '演示',
          parts: <JsCategoryPart>[
            JsCategoryPart(
              name: '类型',
              items: <JsCategoryItem>[
                JsCategoryItem(label: '恋爱', category: '恋爱', param: 'lianai'),
              ],
            ),
          ],
        ),
      );
      final encoded = jsonEncode(source.toJson());
      final parsed = JsSourceRecord.tryParse(
          jsonDecode(encoded) as Map<dynamic, dynamic>)!;
      final category = parsed.category!;
      expect(category.parts.single.items.single.param, 'lianai');
    });

    test('copyWith 可替换 category，不动其它字段', () {
      final source = record(category: JsCategoryDeclaration.none);
      final updated = source.copyWith(
        category: const JsCategoryDeclaration(
          parts: <JsCategoryPart>[JsCategoryPart(name: '类型')],
        ),
      );
      expect(updated.category!.parts, hasLength(1));
      expect(updated.explorePages, source.explorePages);
      expect(updated.installedAt, source.installedAt);
    });
  });

  group('JsSources.load 补分类结构', () {
    late Directory temp;
    late Map<String, JsSourceRecord> originalIndex;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('js_category_upgrade_');
      originalIndex = Map<String, JsSourceRecord>.from(JsSources.index);
      JsSources.index = <String, JsSourceRecord>{};
      JsSources.resetStoreForTesting();
    });

    tearDown(() async {
      JsSources.resetStoreForTesting();
      JsSources.index = originalIndex;
      try {
        await temp.delete(recursive: true);
      } catch (_) {
        // Windows 上偶发文件占用；临时目录残留不影响结论。
      }
    });

    String storeDir() => '${temp.path}${Platform.pathSeparator}js_sources';
    File indexFile() =>
        File('${storeDir()}${Platform.pathSeparator}installations.json');

    JsSourceRecord record(
      String key, {
      List<String> capabilities = const <String>['search', 'explore', 'category'],
      List<JsExplorePageRecord>? pages,
      JsCategoryDeclaration? category,
    }) =>
        JsSourceRecord(
          key: key,
          name: '演示源 $key',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          declaredCapabilities: capabilities,
          explorePages: pages,
          category: category,
        );

    Future<void> writeIndex(List<JsSourceRecord> records) async {
      final dir = Directory(storeDir());
      await dir.create(recursive: true);
      await indexFile().writeAsString(jsonEncode(<String, Object?>{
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
        jsonDecode(await indexFile().readAsString()) as Map<String, dynamic>;

    Future<void> load() =>
        JsSources.load(dataPath: temp, initJs: '// 测试用 init.js');

    test('老索引 + 源文件有 category → 补出结构并写回索引', () async {
      await writeIndex(<JsSourceRecord>[record('legacy')]);
      await writeSource('legacy', '''
class Legacy extends ComicSource {
  explore = [{ title: "首页", type: "multiPartPage" }];
  category = {
    title: "演示站",
    parts: [
      { name: "类型", type: "fixed", categories: ["全部", "恋爱"], categoryParams: ["all", "lianai"] },
    ],
    enableRankingPage: true,
  };
  categoryComics = {
    load: async (category, param, options, page) => ({ comics: [], maxPage: 1 }),
    ranking: { options: ["day-日榜"], load: async (option, page) => ({ comics: [], maxPage: 1 }) },
  };
}
''');
      await load();

      final stored = JsSources.index['legacy']!;
      // 探索页与分类在同一次读盘里一起补，互不覆盖。
      expect(stored.explorePages, hasLength(1));
      final category = stored.category;
      expect(category, isNotNull);
      expect(category!.parts.single.name, '类型');
      expect(category.parts.single.items.map((i) => i.param),
          <String>['all', 'lianai']);
      expect(category.hasRanking, isTrue);

      final persisted = ((await readIndex())['sources']['legacy'] as Map);
      expect(persisted['category'], isNotNull);
      expect(persisted['explorePages'], hasLength(1));
    });

    test('老索引 + 源文件没有 category → 写回 none（明确没有）', () async {
      await writeIndex(<JsSourceRecord>[
        record('plain', capabilities: const <String>['explore']),
      ]);
      await writeSource('plain', '''
class Plain extends ComicSource {
  explore = [{ title: "首页", type: "multiPartPage" }];
}
''');
      await load();

      final category = JsSources.index['plain']!.category;
      expect(category, isNotNull);
      expect(category!.producesEntries, isFalse);
      final persisted = ((await readIndex())['sources']['plain'] as Map);
      expect(persisted.containsKey('category'), isTrue);
    });

    test('表达式分类：静态解析不到条目但保留分组名 + needsProbe', () async {
      await writeIndex(<JsSourceRecord>[record('expr')]);
      await writeSource('expr', '''
class Expr extends ComicSource {
  category = {
    parts: [
      { name: "类型", type: "fixed", categories: Object.values(Expr.dict) },
    ],
  };
  categoryComics = {
    load: async (category, param, options, page) => ({ comics: [], maxPage: 1 }),
  };
}
''');
      await load();

      final category = JsSources.index['expr']!.category!;
      expect(category.parts.single.name, '类型');
      expect(category.parts.single.items, isEmpty);
      expect(category.needsProbe, isTrue);
    });

    test('已经有 category 的新索引不被覆盖', () async {
      const installed = JsCategoryDeclaration(
        title: '安装期',
        parts: <JsCategoryPart>[
          JsCategoryPart(
            name: '安装期分组',
            items: <JsCategoryItem>[
              JsCategoryItem(label: 'A', category: 'A'),
            ],
          ),
        ],
      );
      await writeIndex(<JsSourceRecord>[
        record('modern', category: installed),
      ]);
      // 磁盘上的 .js 故意写成不同结构：升级逻辑不该覆盖已有字段。
      await writeSource('modern', '''
class Modern extends ComicSource {
  category = {
    parts: [{ name: "磁盘上的分组", categories: ["B"] }],
  };
}
''');
      await load();

      final category = JsSources.index['modern']!.category!;
      expect(category.title, '安装期');
      expect(category.parts.single.name, '安装期分组');
    });

    test('recordCategoryDeclaration：写回内存与磁盘，且清空动态分组条目', () async {
      await writeIndex(<JsSourceRecord>[record('probed')]);
      await load();
      expect(JsSources.index['probed']!.category, isNull);

      await JsSources.recordCategoryDeclaration(
        'probed',
        const JsCategoryDeclaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(name: '作者', isDynamic: true, items: <JsCategoryItem>[
              JsCategoryItem(label: '某人', category: '某人'),
            ]),
          ],
        ),
      );

      final category = JsSources.index['probed']!.category!;
      expect(category.parts.single.isDynamic, isTrue);
      expect(category.parts.single.items, isEmpty,
          reason: '动态 loader 的结果不能落盘成静态真相');
      final persisted = ((await readIndex())['sources']['probed'] as Map);
      expect(persisted['category'], isNotNull);
    });
  });
}
