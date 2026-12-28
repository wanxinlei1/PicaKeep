/// JS 源 type 哈希形态回归测试。
///
/// ## 回归的是什么
///
/// `comic_source_type_registry.dart` 曾把两条并列的落库形态误拼成嵌套：
///
/// ```dart
/// '$_veneraCustomTypePrefix$_jsSourcePrefixedKeyPrefix$jsKey'.hashCode
/// // = 'custom_' + 'custom_js_' + jsKey = 'custom_custom_js_<key>'
/// ```
///
/// 而两个常量的值分别是 `custom_` 与 `custom_js_`，所以这条候选串**永远**不会等于
/// 运行期真实形态 `ComicSource.key` = `custom_js_<key>`。后果：
///
/// - `_jsSourceKeyFromInstalledSources` 反查不到运行期形态 → JS 源收藏
///   `sourceKeyOf` 返回 null → 显示名退化成裸数字；
/// - `_addJsSourceTypeVariants` 少登记一条形态 → 同源判定漏掉「App 内收藏」这种
///   落库形态。
///
/// 本文件用**真实索引装载**（临时目录 + `JsSources.load()`）锁住修复后的行为，
/// 不是只断言两个字符串哈希不相等。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('js_type_forms_');
  });

  tearDown(() async {
    JsSources.resetStoreForTesting();
    ComicSourceTypeRegistry.invalidateCaches();
    try {
      await temp.delete(recursive: true);
    } catch (_) {
      // Windows 上偶发文件占用；临时目录残留不影响结论。
    }
  });

  /// 索引里的 `key` 是**源内部裸 key**（安装时从源实例的 `key` 字段读出），
  /// 与 `ComicSource.key` 的 `custom_js_<key>` 是两回事。
  JsSourceRecord record(String key, String name) => JsSourceRecord(
        key: key,
        name: name,
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      );

  Future<void> writeIndex(List<JsSourceRecord> records) async {
    final dir = Directory(p.join(temp.path, 'js_sources'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'installations.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'version': 1,
        'sources': <String, Object?>{
          for (final r in records) r.key: r.toJson(),
        },
      }),
    );
  }

  /// 装载后用真实索引驱动注册表；`load()` 内部走 `_commitIndex`，
  /// 会整体替换 `installedSourceNames`，用例之间不会串。
  Future<void> load() async {
    await JsSources.load(dataPath: temp, initJs: '// 测试用 init.js');
    ComicSourceTypeRegistry.invalidateCaches();
  }

  group('运行期形态 custom_js_<key>', () {
    test('sourceKeyOf 能反查出裸 key（回归 custom_custom_js_ 拼串错误）', () async {
      await writeIndex(<JsSourceRecord>[record('wnacg', '紳士漫畫')]);
      await load();

      // App 内从 JS 源收藏时，DropIt 落库的 type 就是 ComicSource.key 的哈希。
      final runtimeForm = 'custom_js_wnacg'.hashCode;
      expect(
        ComicSourceTypeRegistry.sourceKeyOf(
            SourceTypeDomain.favorite, runtimeForm),
        'wnacg',
      );
    });

    test('displayNameOf 拿到源声明的 name，而不是裸数字', () async {
      await writeIndex(<JsSourceRecord>[record('wnacg', '紳士漫畫')]);
      await load();

      final runtimeForm = 'custom_js_wnacg'.hashCode;
      expect(
        ComicSourceTypeRegistry.displayNameOf(
            SourceTypeDomain.favorite, runtimeForm),
        '紳士漫畫',
      );
      // 退化分支（'$type' 或 '未知来源(#type)'）绝不能出现。
      expect(
        ComicSourceTypeRegistry.displayNameOf(
            SourceTypeDomain.favorite, runtimeForm),
        isNot(contains('$runtimeForm')),
      );
    });

    test('历史域同样能反查（哈希形态与 domain 无关）', () async {
      await writeIndex(<JsSourceRecord>[record('wnacg', '紳士漫畫')]);
      await load();

      expect(
        ComicSourceTypeRegistry.sourceKeyOf(
            SourceTypeDomain.history, 'custom_js_wnacg'.hashCode),
        'wnacg',
      );
    });
  });

  group('两种并列落库形态', () {
    test('equivalentTypesOf 同时含 custom_js_<key> 与 custom_<key>', () async {
      await writeIndex(<JsSourceRecord>[record('wnacg', '紳士漫畫')]);
      await load();

      final runtimeForm = 'custom_js_wnacg'.hashCode;
      final importForm = 'custom_wnacg'.hashCode; // venera 包导入形态
      final equivalents = ComicSourceTypeRegistry.equivalentTypesOf(
          SourceTypeDomain.favorite, runtimeForm);

      expect(equivalents, contains(runtimeForm));
      expect(equivalents, contains(importForm));
    });

    test('曾经误拼的 custom_custom_js_<key> 不在等价集合里', () async {
      await writeIndex(<JsSourceRecord>[record('wnacg', '紳士漫畫')]);
      await load();

      final equivalents = ComicSourceTypeRegistry.equivalentTypesOf(
          SourceTypeDomain.favorite, 'custom_js_wnacg'.hashCode);
      expect(
        equivalents,
        isNot(contains('custom_custom_js_wnacg'.hashCode)),
      );
    });

    test('导入形态 custom_<key> 也能反查（不能被修复改坏）', () async {
      await writeIndex(<JsSourceRecord>[record('wnacg', '紳士漫畫')]);
      await load();

      expect(
        ComicSourceTypeRegistry.sourceKeyOf(
            SourceTypeDomain.favorite, 'custom_wnacg'.hashCode),
        'wnacg',
      );
    });
  });

  group('未安装源', () {
    test('索引为空时 sourceKeyOf 返回 null，不抛也不误判', () async {
      await writeIndex(<JsSourceRecord>[]);
      await load();

      expect(
        ComicSourceTypeRegistry.sourceKeyOf(
            SourceTypeDomain.favorite, 'custom_js_wnacg'.hashCode),
        isNull,
      );
    });
  });

  group('124.26 裸 jsKey 哈希（storageTypeOf 归一后的落库形态）', () {
    test('storageTypeOf 归一 → sourceKeyOf / displayNameOf 仍认得出', () async {
      await writeIndex(<JsSourceRecord>[record('wnacg', '紳士漫畫')]);
      await load();

      final runtimeForm = 'custom_js_wnacg'.hashCode;
      final stored = ComicSourceTypeRegistry.storageTypeOf(
          SourceTypeDomain.favorite, runtimeForm);
      // 落库被归一成裸 jsKey 的 hashCode（storageTypeOf 的既有契约）。
      expect(stored, 'wnacg'.hashCode);
      expect(
        ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.favorite, stored),
        'wnacg',
      );
      expect(
        ComicSourceTypeRegistry.displayNameOf(
            SourceTypeDomain.favorite, stored),
        '紳士漫畫',
      );
    });

    test('等价 type 集合含裸 hash（同源判定 / 去重）', () async {
      await writeIndex(<JsSourceRecord>[record('wnacg', '紳士漫畫')]);
      await load();
      final equivalents = ComicSourceTypeRegistry.equivalentTypesOf(
          SourceTypeDomain.favorite, 'wnacg'.hashCode);
      expect(equivalents, contains('custom_js_wnacg'.hashCode));
      expect(equivalents, contains('custom_wnacg'.hashCode));
    });
  });
}
