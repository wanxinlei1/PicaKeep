/// 40 号计划 §6.2 / §7.2.1：`ComicSourceSettings` 的 R18 内置源可见性存储与谓词。
///
/// 纯 Dart 测试，不启动 App：只验证 221 版本化 JSON 的字段读写、旧包兼容、
/// 脏值拒绝，以及 `isSourceListed` 的唯一谓词语义。
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';

/// 构造一个长度为 222 的 settings 数组，并可选地把 [encodedJson] 放进 221。
List<String> _settings([String? encodedJson]) {
  final settings = List<String>.filled(comicSourceSettingsIndex + 1, '');
  if (encodedJson != null) settings[comicSourceSettingsIndex] = encodedJson;
  return settings;
}

Map<String, dynamic> _decode(String encoded) =>
    jsonDecode(encoded) as Map<String, dynamic>;

void main() {
  group('默认值与 JSON 往返', () {
    test('默认关闭：ComicSourceSettings() 的 r18SourcesVisible 为 false', () {
      final config = ComicSourceSettings();
      expect(config.r18SourcesVisible, isFalse);
    });

    test('encode 显式写出 false，fromSettings 回读 false', () {
      final config = ComicSourceSettings();
      final encoded = config.encode();
      final decoded = _decode(encoded);
      expect(decoded['version'], 1, reason: '版本必须保持 1，新增字段只是加法兼容');
      expect(decoded['r18SourcesVisible'], isFalse);

      final settings = _settings(encoded);
      expect(
        ComicSourceSettings.fromSettings(settings).r18SourcesVisible,
        isFalse,
      );
    });

    test('true 可以 encode/fromSettings 双向往返', () {
      final config = ComicSourceSettings(r18SourcesVisible: true);
      final encoded = config.encode();
      expect(_decode(encoded)['r18SourcesVisible'], isTrue);
      expect(
        ComicSourceSettings.fromSettings(_settings(encoded)).r18SourcesVisible,
        isTrue,
      );
    });

    test('旧 JSON（无 r18SourcesVisible 字段）回读为 false', () {
      final legacy = jsonEncode({
        'version': 1,
        'enabled': <String, bool>{'jm': true},
      });
      final config = ComicSourceSettings.fromSettings(_settings(legacy));
      expect(config.r18SourcesVisible, isFalse);
      // 旧字段仍正常解析，不因新增可选字段而丢失。
      expect(config.enabled['jm'], isTrue);
    });

    test('脏值（字符串 / 数字 / null）一律按 false 处理', () {
      for (final dirty in <Object?>['true', '1', 1, 0, null]) {
        final json = jsonEncode({
          'version': 1,
          'r18SourcesVisible': dirty,
        });
        expect(
          ComicSourceSettings.fromSettings(_settings(json)).r18SourcesVisible,
          isFalse,
          reason: '只接受 JSON bool，脏值 $dirty 不能被视为开启',
        );
      }
    });

    test('未知字段不影响解析且 version != 1 时回落默认关闭', () {
      final withUnknown = jsonEncode({
        'version': 1,
        'r18SourcesVisible': true,
        'futureField': 'ignored',
      });
      expect(
        ComicSourceSettings.fromSettings(_settings(withUnknown))
            .r18SourcesVisible,
        isTrue,
      );

      final wrongVersion = jsonEncode({
        'version': 2,
        'r18SourcesVisible': true,
      });
      expect(
        ComicSourceSettings.fromSettings(_settings(wrongVersion))
            .r18SourcesVisible,
        isFalse,
      );
    });
  });

  group('isSourceListed 唯一谓词', () {
    test('关闭时四个内置 R18 源隐藏，Pixiv/Komiic/自定义/未知 key 始终可见', () {
      final config = ComicSourceSettings();
      for (final key in ['picacg', 'jm', 'ehentai', 'nhentai']) {
        expect(config.isSourceListed(key), isFalse, reason: '$key 应隐藏');
      }
      for (final key in ['pixiv', 'komiic', 'custom_xxx', 'unknown']) {
        expect(config.isSourceListed(key), isTrue, reason: '$key 应可见');
      }
    });

    test('开启时全部 key 都可见', () {
      final config = ComicSourceSettings(r18SourcesVisible: true);
      for (final key in builtInComicSourceKeys) {
        expect(config.isSourceListed(key), isTrue, reason: '$key 应可见');
      }
      expect(config.isSourceListed('custom_xxx'), isTrue);
    });

    test('大小写不敏感：JM / Picacg 与内置 key 等价', () {
      final off = ComicSourceSettings();
      expect(off.isSourceListed('JM'), isFalse);
      expect(off.isSourceListed('Picacg'), isFalse);
      expect(off.isSourceListed('Nhentai'), isFalse);

      final on = ComicSourceSettings(r18SourcesVisible: true);
      expect(on.isSourceListed('JM'), isTrue);
      expect(on.isSourceListed('Picacg'), isTrue);
      expect(on.isSourceListed('Nhentai'), isTrue);
    });

    test('builtInR18ComicSourceKeys 只包含四个内置 R18 源', () {
      expect(
        builtInR18ComicSourceKeys,
        <String>{'picacg', 'jm', 'ehentai', 'nhentai'},
      );
    });
  });

  group('归一化与写回 221', () {
    test('normalizeComicSourceSettings 保留 true / false 字段', () {
      for (final value in [true, false]) {
        final encoded = ComicSourceSettings(r18SourcesVisible: value).encode();
        final normalized = normalizeComicSourceSettings(_settings(encoded));
        expect(_decode(normalized)['r18SourcesVisible'], value);
        expect(_decode(normalized)['version'], 1);
      }
    });

    test('normalizeComicSourceSettings 对旧 JSON 产出显式 false', () {
      final legacy = jsonEncode({
        'version': 1,
        'enabled': <String, bool>{},
      });
      final normalized = normalizeComicSourceSettings(_settings(legacy));
      expect(_decode(normalized)['r18SourcesVisible'], isFalse);
    });

    test('writeTo 写入 221 槽，且数组长度补到 222', () {
      final settings = <String>[];
      ComicSourceSettings(r18SourcesVisible: true).writeTo(settings);
      expect(settings.length, comicSourceSettingsIndex + 1);
      final decoded = _decode(settings[comicSourceSettingsIndex]);
      expect(decoded['version'], 1);
      expect(decoded['r18SourcesVisible'], isTrue);
    });

    test('writeTo 覆盖 221 已有值并保持其它槽不变', () {
      final settings = List<String>.filled(comicSourceSettingsIndex + 1, '');
      settings[1] = 'da';
      settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: true).encode();

      ComicSourceSettings(r18SourcesVisible: false).writeTo(settings);
      expect(settings[1], 'da', reason: 'writeTo 只写 221，不碰其它槽');
      expect(
        ComicSourceSettings.fromSettings(settings).r18SourcesVisible,
        isFalse,
      );
    });
  });
}
