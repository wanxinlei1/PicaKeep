/// 032 · P1：`readComicsListMode()` / `readSidePageSelectorEnabled()` 的判据契约。
///
/// 这里钉住的是**归一化规则**：任何非 `'1'` 的值都不得抛异常，也都不算分页。
/// 搜索页重构前用 `settings[25] == '1'` 直判，坏值自然落到连续；如果以后有人
/// 换成 `int.parse`（`base.dart` 的 `comicsListDisplayType` 就是这么写的），
/// 用户机器上一条历史脏设置就能让整页崩在 build 里。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/comics_list_mode.dart';

void main() {
  late List<String> originalSettings;

  setUp(() {
    originalSettings = List.of(appdata.settings);
  });

  tearDown(() {
    appdata.settings = originalSettings;
  });

  group('readComicsListMode', () {
    test("settings[25] == '1' → paginated", () {
      appdata.settings[comicsListModeSettingIndex] = '1';
      expect(readComicsListMode(), ComicsListMode.paginated);
    });

    test("'0' / '' / 'x' / '2' → continuous 且不抛异常", () {
      for (final raw in ['0', '', 'x', '2', ' 1', 'true']) {
        appdata.settings[comicsListModeSettingIndex] = raw;
        expect(
          readComicsListMode(),
          ComicsListMode.continuous,
          reason: '坏值 "$raw" 必须按连续处理，而不是按分页或抛异常',
        );
      }
    });

    test('默认设置是连续', () {
      // 默认数组 `//25` 是 "0"；App.init 之后也一样，除非用户手动切过。
      appdata.settings[comicsListModeSettingIndex] = '0';
      expect(readComicsListMode(), ComicsListMode.continuous);
    });
  });

  group('readSidePageSelectorEnabled', () {
    test("settings[64] == '1' → true", () {
      appdata.settings[sidePageSelectorSettingIndex] = '1';
      expect(readSidePageSelectorEnabled(), isTrue);
    });

    test("'0' / '' / 'x' / '2' → false 且不抛异常", () {
      for (final raw in ['0', '', 'x', '2']) {
        appdata.settings[sidePageSelectorSettingIndex] = raw;
        expect(readSidePageSelectorEnabled(), isFalse,
            reason: '坏值 "$raw" 必须按底部页控件处理');
      }
    });

    test('与模式位互不影响：分页 + 底部 / 连续 + 侧栏都可独立成立', () {
      appdata.settings[comicsListModeSettingIndex] = '1';
      appdata.settings[sidePageSelectorSettingIndex] = '0';
      expect(readComicsListMode(), ComicsListMode.paginated);
      expect(readSidePageSelectorEnabled(), isFalse);

      appdata.settings[comicsListModeSettingIndex] = '0';
      appdata.settings[sidePageSelectorSettingIndex] = '1';
      expect(readComicsListMode(), ComicsListMode.continuous);
      expect(readSidePageSelectorEnabled(), isTrue);
    });
  });
}
