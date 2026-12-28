/// 老索引升级测试：已有用户的 `installations.json` 里没有 `explorePages`，
/// `JsSources.load()` 必须在**不建引擎**的前提下从磁盘 `.js` 文本补出结构并写回。
///
/// 为什么这组用例重要：这是「用户不用重装源也能在探索页看到 JS 源」的唯一路径。
/// 写回索引失败、把「解析不了」写成空数组、或者覆盖新装源的字段，都会让升级后
/// 的探索页永久缺失该源。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('JsSourceRecord.explorePages 三态持久化', () {
    JsSourceRecord record({List<JsExplorePageRecord>? explorePages}) =>
        JsSourceRecord(
          key: 'demo',
          name: '演示源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          explorePages: explorePages,
        );

    test('null（老索引）→ 不写 JSON 字段 → 解析回 null', () {
      final json = record().toJson();
      expect(json.containsKey('explorePages'), isFalse);
      expect(JsSourceRecord.tryParse(json)!.explorePages, isNull);
    });

    test('[]（明确没有 explore）→ 写空数组 → 解析回空列表', () {
      final json = record(explorePages: const <JsExplorePageRecord>[]).toJson();
      expect(json['explorePages'], isEmpty);
      final parsed = JsSourceRecord.tryParse(json)!;
      expect(parsed.explorePages, isNotNull);
      expect(parsed.explorePages, isEmpty);
    });

    test('非空 → 完整往返，且整条记录可 jsonEncode（无函数）', () {
      final source = record(explorePages: const <JsExplorePageRecord>[
        JsExplorePageRecord(title: '首页', type: 'multiPartPage'),
        JsExplorePageRecord(title: '最新', type: 'multiPageComicList'),
      ]);
      final encoded = jsonEncode(source.toJson());
      final parsed = JsSourceRecord.tryParse(
          jsonDecode(encoded) as Map<dynamic, dynamic>)!;
      expect(parsed.explorePages, hasLength(2));
      expect(parsed.explorePages!.first.title, '首页');
      expect(parsed.explorePages!.last.type, 'multiPageComicList');
    });

    test('copyWith 可替换 explorePages，且不动其它字段', () {
      final source = record(explorePages: const <JsExplorePageRecord>[]);
      final updated = source.copyWith(explorePages: const <JsExplorePageRecord>[
        JsExplorePageRecord(title: 'A', type: 'mixed'),
      ]);
      expect(updated.explorePages, hasLength(1));
      expect(updated.version, source.version);
      expect(updated.installedAt, source.installedAt);
    });
  });

  group('JsSources.load 老索引升级', () {
    late Directory temp;
    late Map<String, JsSourceRecord> originalIndex;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('js_explore_upgrade_');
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
      List<String> capabilities = const <String>['search', 'explore'],
      List<JsExplorePageRecord>? pages,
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
      await File('${dir.path}${Platform.pathSeparator}$key.js').writeAsString(text);
    }

    Future<Map<String, dynamic>> readIndex() async =>
        jsonDecode(await indexFile().readAsString()) as Map<String, dynamic>;

    Future<void> load() =>
        JsSources.load(dataPath: temp, initJs: '// 测试用 init.js');

    test('老索引 + 源文件有 explore → 补出结构并写回索引', () async {
      await writeIndex(<JsSourceRecord>[record('legacy')]);
      await writeSource('legacy', '''
  class Legacy extends ComicSource {
    explore = [
      { title: "首页", type: "multiPartPage" },
      { title: "最新", type: "multiPageComicList" },
    ];
  }
  ''');
      await load();

      final pages = JsSources.index['legacy']!.explorePages;
      expect(pages, hasLength(2));
      expect(pages!.map((p) => p.title), <String>['首页', '最新']);
      expect(pages.last.type, JsExplorePageRecord.typeMultiPageComicList);

      // 写回磁盘：下次冷启动直接读索引，不再解析源文件。
      final persisted = (await readIndex())['sources']['legacy'] as Map;
      expect(persisted['explorePages'], hasLength(2));
    });

    test('老索引 + 源文件没有 explore → 写回空数组（明确「没有」）', () async {
      await writeIndex(<JsSourceRecord>[record('plain')]);
      await writeSource('plain', '''
  class Plain extends ComicSource {
    search = { load: async () => ({ comics: [] }) };
  }
  ''');
      await load();

      final pages = JsSources.index['plain']!.explorePages;
      expect(pages, isNotNull);
      expect(pages, isEmpty);

      final persisted = (await readIndex())['sources']['plain'] as Map;
      expect(persisted['explorePages'], isEmpty);
    });

    test('老索引 + 声明有 explore 但静态解析不了 → 保持 null（运行期补探）', () async {
      await writeIndex(<JsSourceRecord>[record('weird')]);
      await writeSource('weird', '''
  class Weird extends ComicSource {
    explore = [
      { title: "未来类型", type: "someFutureType" },
    ];
  }
  ''');
      await load();

      // 关键：不能写成空数组，否则注册层会永久判成「没有探索页」。
      expect(JsSources.index['weird']!.explorePages, isNull);
      final persisted = (await readIndex())['sources']['weird'] as Map;
      expect(persisted.containsKey('explorePages'), isFalse);
    });

    test('源文件缺失（只有索引）→ 保持 null，不制造空数组', () async {
      await writeIndex(<JsSourceRecord>[record('gone')]);
      await load();
      expect(JsSources.index['gone']!.explorePages, isNull);
    });

    test('已经有 explorePages 的新索引不被覆盖', () async {
      await writeIndex(<JsSourceRecord>[
        record('modern', pages: <JsExplorePageRecord>[
          const JsExplorePageRecord(title: '安装期读到的', type: 'mixed'),
        ]),
      ]);
      // 磁盘上的 .js 故意写成不同结构：升级逻辑不该覆盖已有字段。
      await writeSource('modern', '''
  class Modern extends ComicSource {
    explore = [
      { title: "磁盘上的", type: "multiPartPage" },
    ];
  }
  ''');
      await load();

      final pages = JsSources.index['modern']!.explorePages!;
      expect(pages.single.title, '安装期读到的');
      expect(pages.single.type, JsExplorePageRecord.typeMixed);
    });

    test('多个老源混合：各自按自己的源文件解析，互不影响', () async {
      await writeIndex(<JsSourceRecord>[
        record('a'),
        record('b'),
        record('c', pages: const <JsExplorePageRecord>[]),
      ]);
      await writeSource('a', '''
  class A extends ComicSource {
    explore = [{ title: "A页", type: "multiPartPage" }];
  }
  ''');
      await writeSource('b', '''
  class B extends ComicSource {
    explore = [{ title: "B页", type: "mixed" }];
  }
  ''');
      await writeSource('c', '''
  class C extends ComicSource {
    explore = [{ title: "C页", type: "mixed" }];
  }
  ''');
      await load();

      expect(JsSources.index['a']!.explorePages, hasLength(1));
      expect(JsSources.index['b']!.explorePages!.single.title, 'B页');
      // c 原本就是「明确没有」，不能因为磁盘上有 explore 就被改写。
      expect(JsSources.index['c']!.explorePages, isEmpty);
    });

    test('recordExplorePages：运行期补探结果写回内存与磁盘', () async {
      await writeIndex(<JsSourceRecord>[record('probed')]);
      await load();
      expect(JsSources.index['probed']!.explorePages, isNull);

      await JsSources.recordExplorePages('probed', <JsExplorePageRecord>[
        const JsExplorePageRecord(title: '补探页', type: 'multiPageComicList'),
      ]);

      expect(JsSources.index['probed']!.explorePages, hasLength(1));
      final persisted = (await readIndex())['sources']['probed'] as Map;
      expect(persisted['explorePages'], hasLength(1));
      expect(
        (persisted['explorePages'] as List).single,
        <String, Object?>{'title': '补探页', 'type': 'multiPageComicList'},
      );
    });

    test('recordExplorePages 允许写空数组（明确探过没有）', () async {
      await writeIndex(<JsSourceRecord>[record('empty')]);
      await load();
      await JsSources.recordExplorePages('empty', const <JsExplorePageRecord>[]);
      expect(JsSources.index['empty']!.explorePages, isNotNull);
      expect(JsSources.index['empty']!.explorePages, isEmpty);
    });
  });
}
