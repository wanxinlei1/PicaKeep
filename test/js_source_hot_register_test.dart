// venera 导入「装完 JS 源不重启不生效」的回归测试。
//
// ## 锁的是什么
//
// `JsSources.install()` / `remove()` 在索引提交后会调用 `JsSources.onIndexChanged`，
// 但这个 static 回调过去**从来没有人赋值**（永远是 null）→ 导入链路（foundation 层
// 的 `VeneraImportService`）装上的源要等用户重启应用才出现在来源列表里，表现为
// 「刚导完一批源，匹配全部提示来源未启用 / 不可用」。本文件锁三件事：
//   1. `ComicSource.bindJsSourceIndexCallback()` 把回调接到
//      `ComicSource.refreshJsSourceRegistrations`，且重复接线幂等；
//   2. 索引变化 + 回调被触发后，`ComicSource.sources` / `find('custom_js_x')`
//      立刻能看到新源（这正是 `install` 末尾 `onIndexChanged?.call()` 的效果）；
//   3. 卸载后回调把来源列表里的空壳摘掉。
//
// ## 为什么不用真的 `JsSources.install` 跑一遍
//
// `install` 要建真实 QuickJS 引擎（`flutter_qjs` 原生库在单测环境不可用，见
// `source_setting_callback_test.dart`）。install 对上层**可见的效果**只有两步：
// 提交索引（`_commitIndex`）+ 调 `onIndexChanged`。这里精确复刻这两步，链路等价、
// 又不依赖引擎；`install` 里那行 `onIndexChanged?.call()` 已被源码锁住。

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';

/// 一个安装记录夹具：只填索引需要的最小字段。
JsSourceRecord _record(String key, {String name = '测试源'}) => JsSourceRecord(
      key: key,
      name: name,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    ComicSource.sources.clear();
    JsSources.index = <String, JsSourceRecord>{};
    JsSources.onIndexChanged = null;
  });

  tearDown(() {
    ComicSource.sources.clear();
    JsSources.index = <String, JsSourceRecord>{};
    // static 回调是进程级状态：不清会让下一个用例的 install / remove 误触发本用例
    // 挂上的回调，污染对来源注册表的断言。
    JsSources.onIndexChanged = null;
  });

  group('索引变化回调的接线', () {
    test('bindJsSourceIndexCallback 把回调接到 refreshJsSourceRegistrations', () {
      expect(JsSources.onIndexChanged, isNull,
          reason: '前置：未接线时应为 null（否则测不出"接线"这一步）');

      ComicSource.bindJsSourceIndexCallback();

      expect(JsSources.onIndexChanged, isNotNull);
      // 必须指向本类的注册表刷新；指到别处等于装了源列表也不会变。
      expect(JsSources.onIndexChanged, ComicSource.refreshJsSourceRegistrations);
    });

    test('重复接线幂等：不抛错，仍指向同一刷新函数', () {
      ComicSource.bindJsSourceIndexCallback();
      final first = JsSources.onIndexChanged;

      expect(() => ComicSource.bindJsSourceIndexCallback(), returnsNormally);
      expect(JsSources.onIndexChanged, first);
    });
  });

  group('install 触发回调 → 来源列表立即可见（无需重启）', () {
    test('新源提交索引后触发回调，ComicSource.sources / find 立刻看到它', () {
      ComicSource.bindJsSourceIndexCallback();

      // install 成功末尾的等价两步：提交索引（_commitIndex）→ 通知上层。
      JsSources.index = <String, JsSourceRecord>{
        'newjs': _record('newjs', name: '新导入源'),
      };
      JsSources.onIndexChanged?.call();

      expect(ComicSource.find('custom_js_newjs'), isNotNull,
          reason: '导入装上的源必须立刻注册，否则匹配会一直说「来源未启用或不可用」');
      expect(ComicSource.sources.map((s) => s.key),
          contains('custom_js_newjs'));
      expect(ComicSource.find('custom_js_newjs')!.name, '新导入源');
    });

    test('已有源不受影响，回调只补新源（重复 refresh 不产生重复条目）', () {
      JsSources.index = <String, JsSourceRecord>{'oldjs': _record('oldjs')};
      ComicSource.bindJsSourceIndexCallback();
      // 模拟启动期已注册一次（_loadCustomSources 末尾的 refresh）。
      ComicSource.refreshJsSourceRegistrations();
      final before = ComicSource.sources.length;

      // 导入新源：索引加一条，再走回调（等价 install 末尾）。
      JsSources.index = <String, JsSourceRecord>{
        'oldjs': _record('oldjs'),
        'newjs': _record('newjs'),
      };
      JsSources.onIndexChanged?.call();

      final customKeys = ComicSource.sources
          .map((s) => s.key)
          .where((k) => k.startsWith('custom_js_'))
          .toList();
      // 没有重复条目（同一 key 只一条）。
      expect(customKeys.toSet().length, customKeys.length);
      expect(customKeys,
          containsAll(<String>['custom_js_oldjs', 'custom_js_newjs']));
      expect(ComicSource.sources.length, before + 1);
    });
  });

  group('remove 触发回调 → 来源列表摘掉空壳', () {
    test('卸载后索引移除 + 回调触发，ComicSource 不再能找到该源', () {
      JsSources.index = <String, JsSourceRecord>{'gonejs': _record('gonejs')};
      ComicSource.bindJsSourceIndexCallback();
      ComicSource.refreshJsSourceRegistrations();
      expect(ComicSource.find('custom_js_gonejs'), isNotNull);

      // remove 成功末尾的等价两步：索引移除 → 通知上层。
      JsSources.index = <String, JsSourceRecord>{};
      JsSources.onIndexChanged?.call();

      expect(ComicSource.find('custom_js_gonejs'), isNull,
          reason: '卸载后必须摘掉，否则来源列表会留下点进去报错的空壳');
    });
  });
}
