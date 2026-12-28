/// 112 号计划：AI 工具与思考折叠开关（settings 槽 192）的**读取契约**。
///
/// 为什么要单独立测试：这个开关与 188「显示思考过程」的口径**故意不同**——
/// 188 是「空串 = 关」，192 是「**空串 = 开**」。原因是 192 在 108 号扩容时就是
/// AI 段的空预留值，老用户盘上它早已存在且为 `''`（不是缺失项），只改 `base.dart`
/// 默认值救不了他们。这里把四种输入的映射关系钉死，防止后来的人「顺手统一」
/// 成 188 的写法，把升级用户静默变成「功能关着」。
///
/// 只测归一化与读取，不测 UI（开关的渲染在设置页测试范围内，本计划 P2 未新增）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';

void main() {
  /// 造一份「只含到 192 为止」的合法盘，其它位填空串。
  List<String> withValue(String value) {
    final settings = List<String>.filled(aiToolRunFoldSettingIndex + 1, '');
    settings[aiToolRunFoldSettingIndex] = value;
    return settings;
  }

  group('192 折叠开关的读取', () {
    test("'0' → 关（唯一关闭值）", () {
      expect(normalizeAiToolRunFold('0'), '0');
      expect(readAiToolRunFold(withValue('0')), isFalse);
    });

    test("'' → 开（老盘兼容：108 号扩容时留下的空预留值）", () {
      expect(normalizeAiToolRunFold(''), '1');
      expect(readAiToolRunFold(withValue('')), isTrue,
          reason: '老用户盘上 192 是空串，必须按开启渲染，否则升级后功能等于没上线');
    });

    test("'1' → 开", () {
      expect(normalizeAiToolRunFold('1'), '1');
      expect(readAiToolRunFold(withValue('1')), isTrue);
    });

    test('其它脏值 → 开（含大小写/空白/超长串，不做模糊匹配）', () {
      for (final raw in <String>['0 ', ' 0', 'OFF', 'false', '2', '01', 'x']) {
        expect(normalizeAiToolRunFold(raw), '1', reason: '脏值 $raw 不得判成关闭');
        expect(readAiToolRunFold(withValue(raw)), isTrue,
            reason: '脏值 $raw 必须按开启处理');
      }
      expect(normalizeAiToolRunFold(null), '1', reason: '缺项按开');
    });

    test('短盘（数组长度不足 192）→ 开，不越界', () {
      expect(readAiToolRunFold(const <String>[]), isTrue);
      expect(readAiToolRunFold(List<String>.filled(192, '')), isTrue);
      expect(readAiToolRunFold(withValue('0')), isFalse,
          reason: '长度刚好到 192 时仍按槽位值判读');
    });

    test('常量索引 = 192（与 057 登记表 / 布局表一致）', () {
      expect(aiToolRunFoldSettingIndex, 192);
    });
  });
}