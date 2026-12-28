/// JS 源 `explore` 声明的解析测试：安装期探针返回值的模型化，以及
/// 老索引升级用的「源文件文本静态解析」。
///
/// 为什么这些用例必须存在：
/// - `load` 函数无法序列化，安装期只能存 `{title, type}`；这里锁住「解析后没有
///   任何函数/不可序列化值」以及三种持久化状态（null / [] / 非空）的区分；
/// - 老索引没有 `explorePages`，升级走静态解析；解析器只认四种真实 type，
///   错把 load 里的嵌套对象当探索页会让用户看到不存在的页签。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/explore_declaration.dart';
import 'package:picakeep/comic_source/js_source/models.dart';

void main() {
  group('parseExplorePagesFromSource：真实源形态', () {
    test('multiPartPage：数组形态，逐个 title/type', () {
      const text = '''
class Demo extends ComicSource {
  /// explore pages
  explore = [
    {
      title: "禁漫天堂",
      type: "multiPartPage",
      load: async (page) => {
        const parts = [];
        parts.push({ title: "内部块", comics: [] });
        return parts;
      },
    },
  ];
}
''';
      final pages = parseExplorePagesFromSource(text, fallbackTitle: '演示源');
      expect(pages, isNotNull);
      expect(pages, hasLength(1));
      expect(pages!.single.title, '禁漫天堂');
      expect(pages.single.type, JsExplorePageRecord.typeMultiPartPage);
    });

    test('多个探索页 + title 与 type 之间夹着文档注释', () {
      const text = '''
class Demo extends ComicSource {
  explore = [
    {
      // title of the page.
      title: "eh latest",
      /// multiPartPage or multiPageComicList or mixed
      type: "multiPageComicList",
      loadNext: (next) => this.getGalleries(next),
    },
    {
      title: "eh popular",
      /**
       * 块注释里出现 {{}} 也不能把解析带偏
       */
      type: "multiPageComicList",
      loadNext: (next) => this.getGalleries(next),
    },
  ];
}
''';
      final pages = parseExplorePagesFromSource(text, fallbackTitle: '演示源');
      expect(pages, hasLength(2));
      expect(pages!.map((p) => p.title), <String>['eh latest', 'eh popular']);
      expect(
        pages.every((p) => p.type == JsExplorePageRecord.typeMultiPageComicList),
        isTrue,
      );
    });

    test('singlePageWithMultiPart 与 title: this.name 回落到源名', () {
      const text = '''
class Demo extends ComicSource {
  explore = [
    {
      title: this.name,
      type: "singlePageWithMultiPart",
      load: async () => ({}),
    },
  ];
}
''';
      final pages = parseExplorePagesFromSource(text, fallbackTitle: '演示源');
      expect(pages, hasLength(1));
      expect(pages!.single.title, '演示源');
      expect(pages.single.type, JsExplorePageRecord.typeSinglePageWithMultiPart);
    });

    test('mixed 与转义字符还原', () {
      const text = r'''
class Demo extends ComicSource {
  explore = [
    {
      title: "nhentai \"特别版\"",
      type: "mixed",
      load: async (page) => ({ data: [] }),
    },
  ];
}
''';
      final pages = parseExplorePagesFromSource(text, fallbackTitle: '演示源');
      expect(pages, hasLength(1));
      expect(pages!.single.title, 'nhentai "特别版"');
      expect(pages.single.type, JsExplorePageRecord.typeMixed);
    });

    test('load 内部的 { title: ... } 嵌套对象不会被当成探索页', () {
      const text = '''
class Demo extends ComicSource {
  explore = [
    {
      title: "h-comic",
      type: "multiPartPage",
      load: async (page) => {
        return [{ title: "随机漫画", comics: [] }];
      },
    },
    {
      title: "第二个页",
      type: "multiPageComicList",
      load: async (page) => ({ comics: [] }),
    },
  ];
}
''';
      final pages = parseExplorePagesFromSource(text, fallbackTitle: '演示源');
      expect(pages, hasLength(2));
      expect(pages!.map((p) => p.title), <String>['h-comic', '第二个页']);
    });

    test('没有 explore 声明 → 空列表（明确不支持）', () {
      const text = '''
class Demo extends ComicSource {
  category = { title: "x" };
}
''';
      expect(
        parseExplorePagesFromSource(text, fallbackTitle: '演示源'),
        isEmpty,
      );
    });

    test('explore = [] → 空列表，而不是「未知」', () {
      const text = '''
class Demo extends ComicSource {
  explore = [];
}
''';
      final pages = parseExplorePagesFromSource(text, fallbackTitle: '演示源');
      expect(pages, isNotNull);
      expect(pages, isEmpty);
    });

    test('有 explore 但一条都解析不出（类型未知）→ null，交给运行期补探', () {
      const text = '''
class Demo extends ComicSource {
  explore = [
    { title: "未知页", type: "someFutureType" },
  ];
}
''';
      expect(
        parseExplorePagesFromSource(text, fallbackTitle: '演示源'),
        isNull,
      );
    });

    test('未知类型的条目不产出，已知类型的照常产出', () {
      const text = '''
class Demo extends ComicSource {
  explore = [
    { title: "未知页", type: "someFutureType" },
    { title: "可用页", type: "multiPageComicList" },
  ];
}
''';
      final pages = parseExplorePagesFromSource(text, fallbackTitle: '演示源');
      expect(pages, hasLength(1));
      expect(pages!.single.title, '可用页');
    });

    test('解析不依赖文件后续内容（category 等段不会混进来）', () {
      const text = '''
class Demo extends ComicSource {
  explore = [
    { title: "探索页", type: "multiPartPage" },
  ];

  category = {
    title: "分类标题",
    parts: [
      { name: "语言", type: "fixed", categories: ["中文"] },
    ],
  };
}
''';
      final pages = parseExplorePagesFromSource(text, fallbackTitle: '演示源');
      expect(pages, hasLength(1));
      expect(pages!.single.title, '探索页');
    });
  });

  group('安装期探针脚本', () {
    test('只返回 title/type，不读 load 函数本体', () {
      final script = buildExploreProbeScript();
      // 结构判断在 JS 侧做：`explore` 是数组，`hasPath` 只认函数，不能用来判存在。
      expect(script, contains('Array.isArray'));
      expect(script, contains('item.title'));
      expect(script, contains('item.type'));
      // 任何对 load / loadNext 值的读取都会把 `_JSFunction` 带回 Dart 侧，
      // 落盘时 `jsonEncode` 直接抛错——这里用「脚本里没有这两条属性读取」锁住。
      expect(script, isNot(contains('item.load')));
      expect(script, isNot(contains('item.loadNext')));
    });

    test('探针 eval name 固定（测试/安装期/运行期共用同一段脚本）', () {
      expect(exploreProbeEvalName, '<probe explore>');
    });
  });

  group('JsExplorePageRecord 模型', () {
    test('parseProbe 过滤 null 与未知类型', () {
      final pages = JsExplorePageRecord.parseProbe(<Object?>[
        <String, Object?>{'title': 'A', 'type': 'multiPartPage'},
        null,
        'not-a-map',
        <String, Object?>{'title': 'B', 'type': 'someFutureType'},
        <String, Object?>{'title': 'C', 'type': 'multiPageComicList'},
      ]);
      expect(pages.map((p) => p.title), <String>['A', 'C']);
    });

    test('tryParse 拒绝未知类型与缺失字段', () {
      expect(JsExplorePageRecord.tryParse(null), isNull);
      expect(JsExplorePageRecord.tryParse(<String, Object?>{}), isNull);
      expect(
        JsExplorePageRecord.tryParse(
            <String, Object?>{'title': 'A', 'type': 'nope'}),
        isNull,
      );
      expect(
        JsExplorePageRecord.tryParse(
            <String, Object?>{'title': 'A', 'type': 'mixed'})!
            .title,
        'A',
      );
    });

    test('已知类型集合与四种真实写法一致', () {
      expect(JsExplorePageRecord.knownTypes, <String>{
        'multiPartPage',
        'singlePageWithMultiPart',
        'multiPageComicList',
        'mixed',
      });
    });

    test('tryParseList 对非列表返回 null（「未知」，不是「空」）', () {
      expect(JsExplorePageRecord.tryParseList(null), isNull);
      expect(JsExplorePageRecord.tryParseList('x'), isNull);
      expect(JsExplorePageRecord.tryParseList(<Object?>[]), isEmpty);
    });
  });
}
