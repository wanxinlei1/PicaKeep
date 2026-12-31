/// 18 计划**阶段二（收尾）**：设置槽位新布局**真映射**的静态校验。
///
/// ## 本文件校验什么（对应计划 §6.3 步骤 2.1 / 验收 A1）
///
/// 1. 正向表 [kOldToNewSettingsSlot]：90 项、旧索引 95..184 逐项覆盖、值落在
///    95..222 且互不重复、不占用版本槽 226；
/// 2. 反向表 [kNewToOldSettingsSlot]：与正向表**严格互逆**（每个正向 pair
///    在反向表可逆，键集 = 值集），前缀 / 预留 / 226 不出现；
/// 3. 前缀 0..94 冻结：映射表不含 <95 的值，前缀不经过映射表（不参与重排）；
/// 4. 14 段区划表：首尾相接覆盖 95..225；活槽合计 **98**、预留合计 **33**、
///    98 + 33 = 131；每段活槽区 = 收到的映射落点数 + 该段**按实际占用转正**
///    的槽数（转正槽没有旧索引来源，见 [_promotedActiveSlots]）；
/// 5. 33 个预留槽登记：14 段各一条预留登记（零预留段用空区间）、无重叠、贴段尾、
///    与段表算术一致，且只有原 177 空占位的落点（新 109）仍在预留区；预留槽
///    默认值一律为空哨兵；222（旧 167 落点）等已转正的槽单独断言；
/// 6. 语义抽查（不靠数字直觉）：标签族 / 漫画源派生槽 / 阅读器图像组 / 封面
///    动效组 / 95、96 原位 / 167、177 转预留，逐项按语义名断言；
/// 7. `base.dart` 默认数组：233 项、226 为 `''`、33 个预留位为 `''`、
///    扩展槽 227..232 取默认值，并按映射
///    抽样验证「值随语义搬到新位置、旧位置不再保留旧值」；57 计划把布局从 227
///    扩到 231（版本章 `'2'`）、101 计划扩到 232（`'3'`）、108 计划扩到 233
///    （`'4'`，扩展段 227..232）：90 条映射与 14 段覆盖不变，只追加扩展槽与升章；
///    `'a1'`/`'1'`/`'2'`/`'3'` 仅作为历史章保留（供迁移模块识别升级）。
///
/// ## 2026-12-09：按实际占用转正（132 / 133 / 222 / 223 / 224 / 225）
///
/// 这些槽早就在被业务读写（132 JM 重组调度策略、133 阅读器图像管线策略新档、
/// 222 更新下载渠道、223 引导完成标记、224 漫画源「不再提示」、225 系统兜底），
/// 登记表却仍把它们算作「预留」。本次按**实际占用**更新段表：转正后 14 段内是
/// 95 活 + 36 预留，**合计仍是 131**，覆盖区间没变，所以不需要在 226 之后追加
/// 补偿槽。
///
/// ## 2026-12-11：138 按实际占用转正
///
/// 138 承载本地收藏「源打开优先度」（`sourceOpenPrioritySettingIndex`，
/// 默认 `'0'` = 内置源优先），是「收藏与查询」段从低索引起的第一个预留槽。
/// 占用后该段变成 135..138 在用 + 139 预留，尾部预留仍连续；14 段合计不变。
///
/// 由此带来两条断言口径变化，都在下面写清了理由：
/// * ④ 的「在用槽区收到的映射落点数 = 活槽数」→ 改为「落点数 + 无落点的转正槽数
///   = 活槽数」（转正槽没有旧索引，永远不会有落点）；
/// * ⑤ / ⑦ 的「预留槽默认必须为空」：132/133/222–225 已离开预留表，不再是
///   预留槽；但额外补一条反向验证——**默认非空的槽绝不能还在预留表里**，
///   防止把业务槽误登记成预留。
///
/// ## 2026-12-14：192 按实际占用转正（112 号计划）
///
/// 192 承载「AI 工具与思考折叠显示」（`aiToolRunFoldSettingIndex`，默认 `'1'`，
/// **空串视同开**——老盘兼容，见 `foundation/ai/ai_settings.dart`），是 AI 段
/// 从低索引起的第一个预留槽。转正后该段变成 160..192 在用 + 193..199 预留，
/// 尾部 7 格预留仍连续；14 段内变成 **96 活 + 35 预留 = 131**，覆盖区间与合计
/// 不变。⑤ 的「预留槽默认必须为空」循环派生自 `kSettingsLayoutReservedRanges`，
/// 192 改 `startSlot: 193` 后自动离表，**不要**给它加例外。
///
/// ## 2026-12-27：193 / 194 按实际占用转正（127 号计划）
///
/// 193 承载「AI 使用 JS 自定源」能力开关（`aiCapabilityJsSourceSettingIndex`，默认
/// `'0'`），194 承载给 AI 用的 JS 源列表（`aiJsSourceKeysSettingIndex`，默认
/// `'[]'`），是 AI 段从低索引起紧接着 192 的两个预留槽。转正后该段变成
/// 160..194 在用 + 195..199 预留，尾部 5 格预留仍连续；14 段内变成
/// **98 活 + 33 预留 = 131**（10 个按实际占用转正的槽），覆盖区间不变。
/// 两槽均没有旧索引来源，且不在导入白名单里——`covers` 由 false 变 true 只是
/// 「已转正」的结构结果，**实际导入仍不会覆盖本机值**（由白名单保护）。
///
///
/// ## 来源与维护
///
/// 期望值来源：`.tmp-research/slots-03-分区方案.md` §2（区划）、§3（正向映射）、
/// §3.1（反向对照）、§5（预留登记）。改动映射 / 段表 / 预留 / 默认数组后必须
/// 同批更新本文件；正反表互逆与段算术会拦下漏改。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart'
    show
        aiCapabilityJsSourceSettingIndex,
        aiJsSourceKeysSettingIndex,
        aiToolRunFoldSettingIndex,
        readAiToolRunFold;
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/image_pipeline/jm_recombine_schedule_policy.dart';
import 'package:picakeep/foundation/jm_recombine_schedule.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/custom_source_order.dart'
    show kCustomSourceOrderSettingIndex;
import 'package:picakeep/foundation/source_repository.dart'
    show kSourceRepositoryUrlSettingIndex;

/// 旧索引升序记录每项「旧索引 → 新索引」的期望值（仅用于可读性断言）。
///
/// 注意：这里从 [kOldToNewSettingsSlot] 取下标语义（下标 = 旧索引 - 95），
/// 本函数本身不复制映射真相。
int _newSlotOf(int oldIndex) => kOldToNewSettingsSlot[oldIndex - 95];

/// 14 段各自预留区展开后的全部槽位集合（测试内派生，不做第二份真相）。
///
/// 零预留段用空区间登记（`startSlot = endSlot + 1`），展开结果为空。
Set<int> _allReservedSlots() {
  final slots = <int>{};
  for (final range in kSettingsLayoutReservedRanges) {
    for (var slot = range.startSlot; slot <= range.endSlot; slot++) {
      slots.add(slot);
    }
  }
  return slots;
}

/// 按**实际占用**从预留区转正、但没有旧索引来源的槽。
///
/// 为什么必须显式列出：90 条真映射是「旧布局 → 新布局」的产物，而这些槽
/// 本来就没有旧布局对应物（132 是 18 计划新增的阅读器段预留首格；222 是旧 167
/// 空占位；223 是 18 计划 §6.5 指定的引导标记落点；224 是其他/系统段兜底位；
/// 138 是 2026-12-11 启用的本地收藏「源打开优先度」）。它们被业务代码读写之后
/// 仍留在预留表里，[kSettingsLayoutSegments] 的 `activeSlots` 就会少于「在用槽区
/// 实际容纳的槽」，④ 的落点断言也会对不上。
///
/// 维护：转正新槽时，这里 +1，`activeSlots` +1，`reservedSlots` -1，合计 131 不变。
const Map<String, Set<int>> _promotedActiveSlots = <String, Set<int>>{
  '阅读器与图像': {132, 133}, // JM 图片重组调度策略 JSON / 阅读器图像管线策略新档
  '收藏与查询': {138}, // 本地收藏「源打开优先度」（sourceOpenPrioritySettingIndex）
  '其他/系统': {222, 223, 224, 225}, // 更新下载渠道 / 引导完成标记 / 漫画源「不再提示」/ 系统兜底
  // AI 工具与思考折叠显示（112 计划 2026-12-14）/ AI 接入 JS 自定源能力开关与
  // 已选源列表（127 计划 2026-12-27）。
  'AI': {192, 193, 194},
};

/// 旧 167/177 两个**空占位**的落点（新 222 / 109）。
///
/// 它们出现在 [kNewToOldSettingsSlot] 里只为让正反表严格互逆，业务上没有旧值
/// 含义：落在预留区时是「预留区唯一允许的落点例外」，转正后（如 222）就按普通
/// 在用槽处理。
const Set<int> _emptyPlaceholderLandings = <int>{109, 222};

/// [segment] 在用槽区里「按实际占用转正」的槽（必须落在活槽区内）。
Set<int> _promotedSlotsIn(SettingsLayoutSegment segment) =>
    (_promotedActiveSlots[segment.name] ?? const <int>{})
        .where((slot) =>
            slot >= segment.startSlot && slot <= segment.activeEndSlot)
        .toSet();

void main() {
  group('正向映射表 kOldToNewSettingsSlot（设计稿 §3）', () {
    test('① 90 项，旧 95..184 逐项覆盖，值全部落在 95..222 且无重复', () {
      expect(kOldToNewSettingsSlot, hasLength(90));

      // 下标 = 旧索引 - 95；90 项即旧 95..184 每项恰好一次（无缺号由长度保证，
      // 具体落点由下面的值域 / 唯一性 / 语义抽查共同校验）。
      final values = kOldToNewSettingsSlot.toSet();
      expect(values, hasLength(90), reason: '90 个新索引必须互不重复');

      for (var i = 0; i < kOldToNewSettingsSlot.length; i++) {
        final newIndex = kOldToNewSettingsSlot[i];
        expect(newIndex, greaterThanOrEqualTo(95),
            reason: '旧 ${95 + i} 的落点不得进入前缀 0..94');
        expect(newIndex, lessThanOrEqualTo(222),
            reason: '现有槽只落在 95..222；223..225 是预留、226 是版本槽');
        expect(newIndex, lessThan(kSettingsSlotCount), reason: '旧 ${95 + i} 越界');
        expect(newIndex, isNot(kSettingsLayoutVersionSlot),
            reason: '版本槽 226 不得被任何旧槽占用');
      }
    });
  });

  group('反向表 kNewToOldSettingsSlot（设计稿 §3.1）', () {
    test('② 与正向表严格互逆：键集 = 正向值集，值集 = 旧 95..184', () {
      expect(kNewToOldSettingsSlot, hasLength(90));

      for (var i = 0; i < kOldToNewSettingsSlot.length; i++) {
        final oldIndex = 95 + i;
        final newIndex = kOldToNewSettingsSlot[i];
        expect(kNewToOldSettingsSlot[newIndex], oldIndex,
            reason: '正向 $oldIndex→$newIndex 必须可在反向表逆回');
      }

      expect(kNewToOldSettingsSlot.keys.toSet(),
          kOldToNewSettingsSlot.toSet(),
          reason: '反向表的键集必须正好等于正向表的落点集合');
      expect(
        kNewToOldSettingsSlot.values.toSet(),
        {for (var oldIndex = 95; oldIndex < 185; oldIndex++) oldIndex},
        reason: '反向表的值集必须正好覆盖旧重排区 95..184',
      );
    });

    test('③ 前缀 0..94 / 非落点预留槽 / 版本槽 226 不在反向表中', () {
      for (var prefixSlot = 0; prefixSlot < 95; prefixSlot++) {
        expect(kNewToOldSettingsSlot.containsKey(prefixSlot), isFalse,
            reason: '前缀 $prefixSlot 冻结、不经过映射表');
      }
      expect(kNewToOldSettingsSlot.containsKey(kSettingsLayoutVersionSlot),
          isFalse,
          reason: '版本槽 226 没有旧值来源');
      expect(kNewToOldSettingsSlot.keys.every((slot) => slot >= 95), isTrue,
          reason: '反向表不得出现 <95 的新索引');

      // 90 条映射里只有原 167/177 两个空占位的落点（109/222）会碰预留区：
      // 109 仍登记为预留（不随备份改动下载渠道），222 已转正成「更新下载渠道」
      // 的在用槽，所以反向键与预留区的交集只剩 109。
      final reserved = _allReservedSlots();
      final reservedKeys =
          kNewToOldSettingsSlot.keys.where(reserved.contains).toSet();
      expect(reservedKeys, {109},
          reason: '预留区只有 177 空占位落点 109 可反查；222 已按实际占用转正');
      expect(const {109, 222}, containsAll(reservedKeys));
    });
  });

  group('14 段区划表（设计稿 §2）', () {
    test('④ 首尾相接覆盖 95..225；活 98 + 预留 33 = 131', () {
      expect(kSettingsLayoutSegments, hasLength(14));

      var activeTotal = 0;
      var reservedTotal = 0;
      var nextStart = 95;
      var placeholderLanded = 0;
      // 各段「按实际占用转正」的槽（见 [_promotedActiveSlots]），必须都落在
      // 活槽区内、且确实不再出现在预留表里。
      final promotedInSegments = <int>{};

      for (final segment in kSettingsLayoutSegments) {
        expect(segment.startSlot, nextStart,
            reason: '14 段必须按新索引升序首尾相接');
        expect(segment.endSlot, greaterThanOrEqualTo(segment.startSlot));
        expect(segment.length, segment.activeSlots + segment.reservedSlots,
            reason: '${segment.name}：段长必须 = 活槽 + 预留');
        expect(segment.activeEndSlot, segment.startSlot + segment.activeSlots - 1,
            reason: '${segment.name}：在用槽区必须从段首连续排满');
        expect(segment.reservedStartSlot, segment.activeEndSlot + 1,
            reason: '${segment.name}：预留区必须紧跟在用槽区');
        expect(segment.reservedStartSlot,
            segment.endSlot - segment.reservedSlots + 1,
            reason: '${segment.name}：预留区必须贴段尾');

        // 转正槽必须真的落在本段的活槽区内（写错段的名单会在这里被拦下）。
        final promoted = _promotedSlotsIn(segment);
        promotedInSegments.addAll(promoted);
        final allPromotedOfSegment =
            _promotedActiveSlots[segment.name] ?? const <int>{};
        expect(promoted, allPromotedOfSegment,
            reason: '${segment.name}：名单里的转正槽必须全部落在活槽区'
                '（${segment.startSlot}..${segment.activeEndSlot}），'
                '落在预留区说明段表还没改');

        final landed = kOldToNewSettingsSlot
            .where((newIndex) =>
                newIndex >= segment.startSlot && newIndex <= segment.endSlot)
            .toList();
        final landedInActive = landed
            .where((newIndex) => newIndex <= segment.activeEndSlot)
            .toList();
        // 在用槽区里的落点分两种：
        // * 真正的业务旧槽（不管是预留区一个都没落还是全落在区内）；
        // * 空占位落点（109 ← 旧 177、222 ← 旧 167）——它只在**预留区**时算
        //   「预留区例外」，一旦像 222 这样转正、落进在用槽区，它就是普通在用槽。
        final activePlaceholderLandings = landedInActive
            .where((newIndex) => _emptyPlaceholderLandings.contains(newIndex))
            .toSet();
        final activeRealLandings = landedInActive
            .where((newIndex) => !_emptyPlaceholderLandings.contains(newIndex))
            .toSet();
        // 90 条真映射只解释「有旧索引来源」的在用槽：被业务占用但**没有任何
        // 映射落点**的转正槽（132 / 223 / 224）要从活槽数里扣掉再比。
        final promotedWithoutLanding = promoted
            .where((slot) => !landedInActive.contains(slot))
            .toSet();
        expect(
            activeRealLandings
                .union(activePlaceholderLandings)
                .union(promotedWithoutLanding),
            hasLength(segment.activeSlots),
            reason: '${segment.name} 在用槽区 ${segment.activeSlots} 格 = '
                '${activeRealLandings.length} 个旧槽落点 + '
                '${activePlaceholderLandings.length} 个空占位落点 + '
                '${promotedWithoutLanding.length} 个按实际占用转正、无旧索引的槽'
                '（${promotedWithoutLanding.join('/')}）');
        // 落点在预留区时只能是那两个空占位（167/177 的落点仍留在预留）。
        final landedInReserved = landed
            .where((newIndex) => newIndex >= segment.reservedStartSlot)
            .toList();
        for (final newIndex in landedInReserved) {
          expect(_emptyPlaceholderLandings, contains(newIndex),
              reason: '预留区不得承载在用旧槽（仅 167/177 空占位落点例外）');
        }
        placeholderLanded += landedInReserved.length;

        activeTotal += segment.activeSlots;
        reservedTotal += segment.reservedSlots;
        nextStart = segment.endSlot + 1;
      }

      // 168/177 两个空占位：唯一还留在预留区的是 109（「下载与迁移」段），
      // 222 已按实际占用转正（落在「其他/系统」**在用槽区**，不再计入预留）。
      expect(placeholderLanded, 1,
          reason: '旧 177 空占位落点 109 仍在预留区；222 已转正，不在预留区');

      // 名单与真实转正集合完全一致：多写 = 掩盖登记错误，少写 = 转正了没登记。
      expect(promotedInSegments,
          {for (final slots in _promotedActiveSlots.values) ...slots},
          reason: '转正槽名单必须与段表登记一一对应');
      // 全局不变式：已转正的槽不得出现在预留表里（"在用/预留"自相矛盾）。
      // 只看集合交集，不看具体哪一段——段尾预留位会随转正向前挪
      // （例如「其他/系统」的 225 在 224 转正后顶到读者以为是 224 的位置）。
      final reservedAll = _allReservedSlots();
      expect(reservedAll.intersection(promotedInSegments), isEmpty,
          reason: '已转正的槽必须同时从预留表移出（否则“在用/预留”自相矛盾）');

      expect(nextStart, kSettingsLayoutVersionSlot,
          reason: '14 段必须正好覆盖 95..225，版本槽 226 不属于任何段');
      expect(activeTotal, 98,
          reason: '活槽合计 98 = 90 旧槽 - 167/177 两个空占位 + 132/133/222/223/'
              '224/225 六个按实际占用转正的槽 + 138（本地收藏源打开优先度，'
              '2026-12-11 转正）+ 192（AI 工具与思考折叠，2026-12-14 / 112 计划）'
              '+ 193/194（AI 接入 JS 自定源，2026-12-27 / 127 计划；'
              '其中 133/225/192/193/194 原本就在本段预留区，'
              '转正是段内连续重排的结果）；95/96 索引未变，仍计入第 1 段在用槽');
      expect(reservedTotal, 33,
          reason: '预留合计 33 = 原有 43 - 2026-12-09 转正的 6 个'
              '（132/133/222/223/224/225）- 2026-12-11 转正的 138'
              ' - 2026-12-14 转正的 192'
              ' - 2026-12-27 转正的 193/194'
              '（其他/系统段转正后零预留，那条预留登记是空区间）');
      expect(activeTotal + reservedTotal, 131,
          reason: '131 = 95..225 的槽数（226 - 95）；转正只改活/预留比例，'
              '不改变覆盖区间，因此不需要在 226 之后追加补偿槽');

      // 每段覆盖的映射落点合集必须正好是全部 90 个落点（没有落点在段外）。
      final allLanded = <int>{};
      for (final segment in kSettingsLayoutSegments) {
        allLanded.addAll(kOldToNewSettingsSlot.where((newIndex) =>
            newIndex >= segment.startSlot && newIndex <= segment.endSlot));
      }
      expect(allLanded, kOldToNewSettingsSlot.toSet(),
          reason: '90 个落点必须全部落在 14 段范围内');
    });
  });

  group('33 个预留槽登记（设计稿 §5）', () {
    test('⑤ 14 段各一条预留登记：贴段尾、无重叠、合计 33、默认全是空哨兵', () {
      expect(kSettingsLayoutReservedRanges, hasLength(14));
      expect(
        kSettingsLayoutReservedRanges.map((range) => range.segmentName).toSet(),
        kSettingsLayoutSegments.map((segment) => segment.name).toSet(),
        reason: '每段必须恰有一条预留登记，模块名与段表一致',
      );

      final slots = _allReservedSlots();
      expect(slots, hasLength(33),
          reason: '预留区不得重叠，合计必须 33 槽'
              '（原有 43 - 2026-12-09 转正的 132/133/222/223/224/225'
              ' - 2026-12-11 转正的 138 - 2026-12-14 转正的 192'
              ' - 2026-12-27 转正的 193/194）');
      expect(slots.contains(kSettingsLayoutVersionSlot), isFalse,
          reason: '版本槽 226 不属于任何模块预留');

      // 「在用槽 = 有映射落点 ∪ 显式名单里的转正槽」，预留 = 其余。
      // 段内、预留区、转正名单三处的对应关系逐项校验：
      final activeSlotSet = <int>{
        for (final segment in kSettingsLayoutSegments)
          for (var slot = segment.startSlot; slot <= segment.activeEndSlot; slot++)
            slot,
      };
      final mappedInSegments = <int>{
        for (final slot in kOldToNewSettingsSlot)
          if (slot >= 95 && slot <= 225) slot,
      };
      final declaredActive = {
        for (final slots in _promotedActiveSlots.values) ...slots,
      };
      for (final segment in kSettingsLayoutSegments) {
        for (final slot in mappedInSegments) {
          if (slot >= segment.startSlot && slot <= segment.endSlot) {
            if (slot <= segment.activeEndSlot) {
              expect(activeSlotSet.contains(slot), isTrue);
            } else {
              // 落点在预留区：只允许 167/177 两个空占位的落点（109/222）。
              expect(_emptyPlaceholderLandings, contains(slot),
                  reason: '预留区 ${segment.name} 出现了在用旧槽 $slot');
            }
          }
        }
      }
      expect(mappedInSegments, kOldToNewSettingsSlot.toSet(),
          reason: '90 个映射落点必须全部落在 95..225 内');
      expect(activeSlotSet.containsAll(declaredActive), isTrue,
          reason: '转正槽必须落在在用槽区（否则说明段表没跟着改）');
      // 有落点的在用槽只能来自映射表本身（校验「落点 → 在用」不丢项）。
      // 注意排除的四个：109 是落点但仍在预留区（不属在用区），
      // 222 已转正（在用区里有它，且由映射表提供落点）；
      // 反向再校验一次：在用区里**既无落点又不在转正名单**的槽不许存在。
      expect(activeSlotSet.difference(mappedInSegments).difference(declaredActive),
          isEmpty,
          reason: '在用槽要么有映射落点，要么是显式登记过的转正槽');

      var slotCount = 0;
      for (final range in kSettingsLayoutReservedRanges) {
        expect(range.endSlot, lessThanOrEqualTo(225));
        expect(range.ownerNote, contains('057 登记表'),
            reason: '${range.segmentName} 预留必须注明 owner 见 057 登记表');

        final segment = kSettingsLayoutSegments
            .firstWhere((segment) => segment.name == range.segmentName);
        expect(range.startSlot, segment.reservedStartSlot,
            reason: '${range.segmentName} 预留区必须紧跟该段在用槽区');
        expect(range.endSlot, segment.endSlot,
            reason: '${range.segmentName} 预留区必须贴段尾');
        expect(range.slotCount, segment.reservedSlots,
            reason: '${range.segmentName} 预留槽数必须与段表一致');
        if (segment.reservedSlots == 0) {
          // 零预留段：用 start = endSlot + 1 表示空区间（只用于算术）。
          // 这里**不再要求「每段至少留 1 槽」**：「其他/系统」的 219–225 全部
          // 有实际占用（外显工具/漫画源/下载渠道/引导标记/不再提示/兜底），
          // 再强留一槽就会把已经在用的槽重新登记成预留，正是本次要修的问题。
          expect(range.startSlot, range.endSlot + 1,
              reason: '${range.segmentName} 零预留时必须写成空区间');
        } else {
          expect(range.startSlot, greaterThanOrEqualTo(95),
              reason: '${range.segmentName} 预留区起点越界');
          expect(range.startSlot, lessThanOrEqualTo(range.endSlot),
              reason: '${range.segmentName} 有预留时区间不得为空');
        }
        slotCount += range.slotCount;
      }
      expect(slotCount, 33);
      expect(slots.intersection(activeSlotSet), isEmpty,
          reason: '同一槽不得既在用又预留');

      // 预留 = （95..225）-（在用槽区）：不再依赖「41 个无落点槽」这种旧口径，
      // 转正只会改变两边比例，不会改变两边之和。
      expect(slots, {
        for (var slot = 95; slot <= 225; slot++)
          if (!activeSlotSet.contains(slot)) slot,
      }, reason: '预留区必须正好是 95..225 里不在在用槽区的槽');

      final defaults = Appdata.defaultSettingsValues;
      for (final slot in slots) {
        expect(defaults[slot], '',
            reason: '预留槽 $slot 默认值必须是空哨兵'
                '（'' 表示已登记、允许占用；非空说明它已被业务占用，应转正）');
      }

      // 「非空 / 已在用」的槽一律不得留在预留表里（2026-12-09 的反向不变式，
      // 防止再把 132 这种 `'{}'` 的业务槽登记成预留）。
      final nonEmptyDefaultSlots = {
        for (var slot = 95; slot <= 225; slot++)
          if (defaults[slot].isNotEmpty) slot,
      };
      expect(nonEmptyDefaultSlots.intersection(slots), isEmpty,
          reason: '默认已非空的槽必须从预留表移出并计入段表 activeSlots');
      // 这些槽默认是空串，但业务已经在用，必须算在用槽；它们容易被人
      // 按「默认空串 = 预留」又登记回去，所以逐一点名。
      // 222 转正后不再算预留位（判据随登记表走）。它「不随备份改动下载渠道」
      // 靠的是**导入白名单**（`kUserDataImportableHighSettings`，2026-12-30 起
      // 含 AI 160..194），不是预留判据：`covers(222)` 现在为 true，但 222 不在
      // 白名单里，实际导入不会写它。
      // 222 转正后的 covers 行为变化见 ⑥ 的说明。
      final emptyDefaultButActive = <int>{222, 223, 224, 225};
      expect(slots.intersection(emptyDefaultButActive), isEmpty,
          reason: '222 更新下载渠道 / 223 引导标记 / 224 漫画源「不再提示」/ '
              '225 系统兜底默认都是空串，但都已按实际占用在用，不得留在预留登记范围里');
      expect(activeSlotSet.containsAll(emptyDefaultButActive), isTrue,
          reason: '四个默认空串的在用槽必须落在在用槽区');
      for (final slot in emptyDefaultButActive) {
        expect(isSettingsLayoutReservedSlot(slot), isFalse,
            reason: '转正槽 $slot 不再是预留位');
      }
    });
  });

  group('语义抽查（不按数字直觉）', () {
    test('⑥ 标签族 / 派生组 / 原位槽 / 空占位转预留逐项断言', () {
      // 默认数组要在这里多处引用，先取一次（每条断言都能独立解释自己）。
      final defaults = Appdata.defaultSettingsValues;

      // 标签族（旧 132/136/137/180 → 新 180..183；受保护三槽 = 180/182/183）。
      expect(_newSlotOf(132), 180, reason: '旧 132 AI 提示词模板（受保护）→ 新 180');
      expect(_newSlotOf(136), 181, reason: '旧 136 长期标签开关 → 新 181');
      expect(_newSlotOf(137), 182, reason: '旧 137 初始化标记（受保护）→ 新 182');
      expect(_newSlotOf(180), 183, reason: '旧 180 迁移版本（受保护）→ 新 183');
      expect(
        [for (final oldIndex in [132, 136, 137, 180]) _newSlotOf(oldIndex)],
        [180, 181, 182, 183],
        reason: '标签族四槽必须连续且保持族内相对顺序',
      );

      // 漫画源派生槽单迁（legacy 63/67/68/77/82 在前缀原地不动）。
      expect(_newSlotOf(171), 221, reason: '旧 171 漫画源管理派生槽 → 新 221');
      expect(kNewToOldSettingsSlot[221], 171);

      // 阅读器图像组（旧 159/160/165 → 新 128/129/130，连续且相对顺序不变）。
      expect([for (final oldIndex in [159, 160, 165]) _newSlotOf(oldIndex)],
          [128, 129, 130],
          reason: '阅读器图像组必须连续（128/129 为 legacy 输入、130 为派生槽）');
      expect(
        [for (final oldIndex in [159, 160, 165]) kNewToOldSettingsSlot[_newSlotOf(oldIndex)]!],
        [159, 160, 165],
      );

      // 封面动效组（旧 181..184 → 新 200..203，连续升序）。
      expect([for (final oldIndex in [181, 182, 183, 184]) _newSlotOf(oldIndex)],
          [200, 201, 202, 203],
          reason: '封面动效四槽必须连续');

      // 95/96 原位：索引不变（仍属第 1 段在用槽）。
      expect(_newSlotOf(95), 95, reason: '旧 95 本地详情推荐模式保持新 95');
      expect(_newSlotOf(96), 96, reason: '旧 96 无文件也按下载数据库显示保持新 96');

      // 167/177 两个空占位转模块预留（值仍是空串）。
      expect(_newSlotOf(167), 222, reason: '旧 167 空占位转其他/系统段预留 222');
      expect(_newSlotOf(177), 109, reason: '旧 177 空占位转下载与迁移段预留 109');

      // 按实际占用转正的槽（2026-12-09）。它们**没有「旧 132 = JM 调度策略」
      // 这种映射**（旧 132 是 AI 提示词模板，已搬到新 180），所以 90 条真映射的
      // 值集里不该出现 132/223/224。222 是例外：它是旧 167 空占位的落点，
      // 为了让正反表严格互逆而保留在映射里，但业务上已是「更新下载渠道」。
      for (final slot in const <int>[132, 223, 224]) {
        expect(kOldToNewSettingsSlot.contains(slot), isFalse,
            reason: '转正槽 $slot 没有旧布局来源，不该出现在 90 条真映射里');
        expect(kNewToOldSettingsSlot.containsKey(slot), isFalse,
            reason: '转正槽 $slot 不是任何旧槽的落点');
        expect(oldIndexOfNewSettingSlot(slot), isNull,
            reason: '转正槽 $slot 业务上不是预留位，但没有旧值来源，反查仍为 null');
      }
      expect(_newSlotOf(167), 222,
          reason: '222 的结构来源是旧 167 空占位（正反表互逆需要），业务上已是在用槽');
      // 222 转正后不再算预留槽，反查会走到正向表命中 167。这个结果只用于
      // 「正反互逆」，**不得**当成 222 有业务旧值。
      expect(oldIndexOfNewSettingSlot(222), 167,
          reason: '222 不再是预留位，反查按在用槽走正向表');
      expect(isSettingsLayoutReservedSlot(222), isFalse,
          reason: '222 已按实际占用转正，判据随登记表走');
      // ⚠️ 行为变化（本次登记修正的已知副作用）：222 原先靠「预留槽 → 不覆盖」
      // 这条规则保证 `.picadata` 不改用户的下载渠道；转正后 `covers` 会走
      // 「231 新包 → rawLen > 222」分支判为 true。**当前导入白名单
      // （`kUserDataImportableHighSettings`，见 user_data_transfer.dart）不含 222，
      // 所以实际导入行为没有改变**；将来若有人把 222 加进白名单，必须先在这里
      // 的断言与架构文档里同步说明。
      expect(settingsPackageCoversNewSlot(222, kSettingsSlotCount), isTrue,
          reason: '222 已转正：covers 按在用槽判定；实际导入仍受白名单保护');
      expect(defaults[222], '', reason: '空串 = 正式档');
      // 转正槽「是否随备份导入」：没有旧索引来源的槽不论是否在预留区，
      // 对 231 新包都会判为覆盖（covers 只看长度 + 索引），所以这里不该用
      // covers 表达保护；真正的保护来自导入白名单
      // `kUserDataImportableHighSettings`（user_data_transfer.dart）——
      // 222/223/224/225 都不在白名单里，实际导入不会写它们。
      // 这里只断言「没有旧布局来源」这个稳定事实。
      for (final slot in const <int>[132, 133, 223, 224, 225]) {
        expect(oldIndexOfNewSettingSlot(slot), isNull,
            reason: '转正槽 $slot 没有旧布局来源（不随备份导入）');
        expect(isSettingsLayoutReservedSlot(slot), isFalse,
            reason: '转正槽 $slot 不是预留位');
      }
      // 写死的跨计划约定：常量漂移会被这里或它自己的测试先拦下。
      expect(kSettingsGuideCompletionSlot, 223,
          reason: '223 引导完成标记是 18 计划 §6.5 的硬约定');
      expect(Appdata.defaultSettingsValues[222], '',
          reason: '222 更新下载渠道：空串 = 正式档（语义见 update_channel.dart）');
      expect(Appdata.defaultSettingsValues[224], '',
          reason: '224 漫画源「不再提示」：空串 = 全部照常提示');
      // 132 = JM 图片重组调度策略；默认 `'{}'`（全部取默认），不是空哨兵。
      expect(jmRecombineScheduleSettingIndex, 132,
          reason: '132 已转正给 JM 重组调度策略，段表须把它算作在用槽');
      expect(Appdata.defaultSettingsValues[132], '{}');
      // 138 = 本地收藏「源打开优先度」（2026-12-11 转正）；默认 `'0'` = 内置优先。
      expect(sourceOpenPrioritySettingIndex, 138,
          reason: '138 已转正给本地收藏「源打开优先度」，段表须把它算作在用槽');
      expect(Appdata.defaultSettingsValues[138], '0',
          reason: '源打开优先度默认内置源优先（0 = builtInFirst）');
      expect(isSettingsLayoutReservedSlot(138), isFalse,
          reason: '138 已按实际占用转正，不再是预留位');
      expect(
          sourceOpenPriorityFromSettings(Appdata.defaultSettingsValues),
          SourceOpenPriority.builtInFirst,
          reason: '默认数组必须解析为「内置源优先」');

      // 192 = AI 工具与思考折叠显示（112 计划，2026-12-14 从 AI 段预留转正）。
      // 与 222 同型：没有旧索引来源，转正后 `covers` 由 false 变 true。
      // 2026-12-30 起 192 进入导入白名单（`kUserDataImportableAiOrdinarySlots`），
      // 但导入侧只认当前 233+'4' 包的非空值：旧布局 / 227 旧最终包 covers=false，
      // 231/232 旧当前包与 233 早期包里的预留空串保留本机（见 user_data_transfer.dart）。
      expect(aiToolRunFoldSettingIndex, 192,
          reason: '192 已转正给 AI 工具与思考折叠，段表须把它算作在用槽');
      expect(defaults[192], '1',
          reason: '默认折叠成一条（112 计划 D2）；老盘的空串由 getter 归一化为开');
      expect(isSettingsLayoutReservedSlot(192), isFalse,
          reason: '192 已按实际占用转正，不再是预留位');
      expect(oldIndexOfNewSettingSlot(192), isNull,
          reason: '192 没有旧布局来源（旧包 covers=false；旧当前包空串保留本机）');
      expect(settingsPackageCoversNewSlot(192, kSettingsSlotCount), isTrue,
          reason: '192 已转正：covers 按在用槽判定；导入只对当前包的非空值生效');
      expect(readAiToolRunFold(defaults), isTrue,
          reason: '默认数组（新装机）读出来必须是「开」');

      // 193/194 = AI 接入 JS 自定源（127 计划，2026-12-27 从 AI 段预留转正）。
      // 与 192 同型：没有旧索引来源，covers 由 false 变 true 只是转正的结构
      // 结果；2026-12-30 起 193/194 进入导入白名单，导入侧对旧包 / 预留空串
      // 保留本机（同 192，见 user_data_transfer.dart）。
      expect(aiCapabilityJsSourceSettingIndex, 193,
          reason: '193 = AI 使用 JS 自定源的能力开关，段表须把它算作在用槽');
      expect(aiJsSourceKeysSettingIndex, 194,
          reason: '194 = 给 AI 用的 JS 源 sourceKey 列表，段表须把它算作在用槽');
      expect(defaults[193], '0', reason: '能力开关默认关（与其它能力开关一致）');
      expect(defaults[194], '[]', reason: '已选 JS 源默认空数组');
      for (final slot in const <int>[193, 194]) {
        expect(isSettingsLayoutReservedSlot(slot), isFalse,
            reason: '转正槽 $slot 不再是预留位');
        expect(oldIndexOfNewSettingSlot(slot), isNull,
            reason: '转正槽 $slot 没有旧布局来源（旧包 covers=false；旧当前包空串保留本机）');
        expect(settingsPackageCoversNewSlot(slot, kSettingsSlotCount), isTrue,
            reason: '转正槽 $slot 的 covers 按在用槽判定；导入只对当前包的非空值生效');
      }
    });
  });

  group('默认数组按映射搬值（base.dart）', () {
    test('⑦ 233 项、版本槽为空、预留位为空、扩展槽取默认值、值随语义搬到新索引', () {
      final defaults = Appdata.defaultSettingsValues;
      expect(defaults, hasLength(kSettingsSlotCount));
      expect(defaults[kSettingsLayoutVersionSlot], '',
          reason: '默认数组 226 必须是空哨兵；写成当前章会让旧盘在补齐时被静默盖章');
      expect(defaults[95], '0', reason: '旧 95 保持新 95');
      expect(defaults[96], '0', reason: '旧 96 保持新 96');
      // 57 计划扩展槽 227..230：默认值就是拍板值，且 209 预留仍为空。
      expect(defaults[227], '0', reason: '227 计数行显示默认关');
      expect(defaults[228], '0', reason: '228 单条文案显示默认关');
      expect(defaults[229], '2000', reason: '229 完成停留默认 2000ms');
      expect(defaults[230], '0', reason: '230 位置偏移默认 0dp');
      // 101 / 108 计划扩展槽：源仓库地址默认空串（= 官方仓库）、自定源顺序
      // 默认 `'[]'`（= 安装顺序）。
      expect(defaults[231], '', reason: '231 源仓库地址默认空串（回落官方仓库）');
      expect(defaults[232], '[]', reason: '232 自定源显示顺序默认空数组（安装顺序）');
      expect(defaults[193], '0', reason: '193 AI 使用 JS 自定源能力开关默认关');
      expect(defaults[194], '[]',
          reason: '194 给 AI 用的 JS 源列表默认空数组（不预选任何源）');
      expect(defaults[209], '', reason: '209 仍是外观与卡片段预留，不得被占用');

      // 抽样 14 项：新索引的默认值必须等于旧布局下对应旧索引的默认值。
      // 记录形式 (旧索引, 新索引, 期望默认值)，同时验证映射落点与搬值结果。
      const samples = <({int oldIndex, int newIndex, String expected})>[
        (oldIndex: 101, newIndex: 97, expected: '0'), // 安卓 Root 浏览模式
        (oldIndex: 108, newIndex: 112, expected: '[]'), // 压缩包默认密码列表
        (oldIndex: 100, newIndex: 213, expected: '9527'), // 服务端后台端口
        (oldIndex: 159, newIndex: 128, expected: '0'), // 漫画阅读高清模式（legacy）
        (oldIndex: 160, newIndex: 129, expected: '1'), // 插画/图集高清模式（legacy）
        (oldIndex: 165, newIndex: 130, expected: ''), // 阅读器图像管线（派生槽）
        (oldIndex: 132, newIndex: 180, expected: '[]'), // AI 提示词模板（受保护）
        (oldIndex: 137, newIndex: 182, expected: '0'), // 初始化标记（受保护）
        (oldIndex: 180, newIndex: 183, expected: '0'), // 标签迁移版本（受保护）
        (oldIndex: 171, newIndex: 221, expected: ''), // 漫画源管理派生槽
        (oldIndex: 167, newIndex: 222, expected: ''), // 空占位转预留
        (oldIndex: 177, newIndex: 109, expected: ''), // 空占位转预留
        (oldIndex: 181, newIndex: 200, expected: '1'), // 封面动效总开关
        (oldIndex: 184, newIndex: 203, expected: '25'), // 分段弹簧手感
        (oldIndex: 106, newIndex: 219,
            expected: '["service_info","local_files","app_capabilities","trash"]'),
      ];
      for (final sample in samples) {
        expect(_newSlotOf(sample.oldIndex), sample.newIndex,
            reason: '旧 ${sample.oldIndex} 应映射到新 ${sample.newIndex}');
        expect(defaults[sample.newIndex], sample.expected,
            reason: '新 ${sample.newIndex} 的默认值应来自旧 ${sample.oldIndex}');
      }

      // 旧位置不再保留旧值（证明是「搬值」而不是阶段一的原位布局）：
      // * 132：旧模板 '[]' 已搬到 180；132 现在不是空哨兵，而是 JM 图片重组
      //   调度策略的 `'{}'`（2026-12-09 按实际占用从阅读器段预留区转正），
      //   所以这里断言「既不是旧模板值、也不是预留空串」；
      // * 159：旧漫画高清 '0' 已搬到 128，159 现在是 Pixiv 预留 '';
      // * 116：旧阅读宽度 '980' 已搬到 127，116 现在是压缩包预留 '';
      // * 100：旧端口 '9527' 已搬到 213，100 现在是「资源库页来源视图」'local'；
      // * 101：旧 Root 开关 '0' 已搬到 97，101 现在是「删除行为」'trash'；
      // * 181：旧封面开关 '1' 已搬到 200，181 现在是「长期标签开关」'0'。
      expect(defaults[132], '{}',
          reason: '132 已转正为 JM 重组调度策略，默认空 JSON = 全部取默认');
      expect(defaults[132], isNot('[]'), reason: '旧 132 的 AI 模板值不得残留');
      expect(defaults[132], isNot(''), reason: '132 已不是空哨兵预留槽');
      expect(defaults[159], '');
      expect(defaults[116], '');
      expect(defaults[100], 'local');
      expect(defaults[101], 'trash');
      expect(defaults[181], '0');

      // 转正槽的「登记状态」必须与其实现在同一处体现：132 的默认值可以直接
      // 解析成策略（`'{}'` / 脏值 / 空串都落默认），所以它不是「空哨兵预留」。
      // 注意只比字段、不比 [defaultJmRecombineSchedulePolicy] 这个常量：
      // 仓库里「策略默认（768）」与「base.dart 的 132 默认 `'{}'`」目前并不
      // 一致（`'{}'` 会被逐字段吸附成 256），这是既有实现状态，不在本次
      // 槽位登记的范围内，这里只拦「默认值解析不了」这种真回归。
      final defaultPolicy = parseJmRecombineSchedulePolicy(defaults[132]);
      expect(defaultPolicy.mode, JmRecombineScheduleMode.smart);
      expect(defaultPolicy.maxConcurrent, greaterThanOrEqualTo(3));
      expect(defaultPolicy.memoryBudgetMib, greaterThanOrEqualTo(256));
    });
  });

  group('扩展段（57 计划 227..230 + 101 计划 231 + 108 计划 232）', () {
    test('⑨ 恰好 1 段：操作队列通知、源仓库与自定源排序 227..232，6 活 + 0 预留', () {
      expect(kSettingsLayoutExtensionSegments, hasLength(1));
      final segment = kSettingsLayoutExtensionSegments.single;
      // 段名随最新占用方更新（57「操作队列通知」→ 101「与源仓库」→ 108
      // 「、源仓库与自定源排序」）：段尾每追加一个槽就改一次，否则登记表名不副实。
      expect(segment.name, '操作队列通知、源仓库与自定源排序');
      expect(segment.startSlot, 227);
      expect(segment.endSlot, 232);
      expect(segment.activeSlots, 6);
      expect(segment.reservedSlots, 0);
      expect(segment.length, 6);
      expect(segment.activeEndSlot, 232,
          reason: '6 个扩展槽全部在用，活槽区结束于 232（自定源显示顺序槽）');
      expect(segment.reservedStartSlot, 233,
          reason: '无预留段：reservedStartSlot = endSlot + 1，仅用于算术');
      // 扩展段必须紧随版本槽、且不得与 14 段重叠。
      expect(segment.startSlot, kSettingsLayoutVersionSlot + 1,
          reason: '扩展段从版本槽 226 的下一位 227 开始');
      expect(segment.endSlot, kSettingsSlotCount - 1,
          reason: '扩展段结尾 = 总长 233 - 1');
      for (final core in kSettingsLayoutSegments) {
        expect(segment.startSlot > core.endSlot, isTrue,
            reason: '扩展段不得与 14 段 ${core.name} 重叠');
      }
      // 扩展槽没有旧值来源，也不能被当成预留区。
      for (var slot = 227; slot <= 232; slot++) {
        expect(oldIndexOfNewSettingSlot(slot), isNull,
            reason: '扩展槽 $slot 是 57 / 101 / 108 计划新增，没有旧索引来源');
        expect(isSettingsLayoutReservedSlot(slot), isFalse,
            reason: '扩展槽 $slot 是正式在用槽，不属于任何预留区');
      }
      // 101 计划：231 必须是源仓库地址槽（登记表与实现同一常量）。
      expect(kSourceRepositoryUrlSettingIndex, 231,
          reason: '231 = 源仓库地址槽（foundation/source_repository.dart）');
      // 108 计划：232 必须是自定源显示顺序槽（登记表与实现同一常量）。
      expect(kCustomSourceOrderSettingIndex, 232,
          reason: '232 = 自定源显示顺序槽（foundation/custom_source_order.dart）');
      for (final slot in <int>[
        kSourceRepositoryUrlSettingIndex,
        kCustomSourceOrderSettingIndex,
      ]) {
        expect(segment.startSlot <= slot && slot <= segment.endSlot, isTrue,
            reason: '扩展槽 $slot 必须落在扩展段内');
      }
    });
  });

  group('覆盖判据（旧 227 包 vs 新 233 包）', () {
    test('⑩ 旧 227 包对扩展槽 false；233 新包对扩展槽 true；226/209 恒 false',
        () {
      // 旧最终包（227+'1'）：covers 只认 ≤186 与 227 两个旧长度；扩展槽没有旧
      // 索引来源 → false（导入时保本机）。
      for (var slot = 227; slot <= 232; slot++) {
        expect(
          settingsPackageCoversNewSlot(slot, 227, isFinalNewLayout: false),
          isFalse,
          reason: '旧 227 最终包不得覆盖扩展槽 $slot',
        );
      }
      // 当前新包（233+'4'）：rawLen 233 > 槽索引 → true。
      for (var slot = 227; slot <= 232; slot++) {
        expect(
          settingsPackageCoversNewSlot(slot, kSettingsSlotCount,
              isFinalNewLayout: true),
          isTrue,
          reason: '233 新包可以覆盖扩展槽 $slot',
        );
      }
      // 上一轮当前布局包（232+'3' / 231+'2'）：值已在新索引位置，按长度判覆盖。
      // 232 项包覆盖 0..231（含源仓库地址槽），但不含 108 新追加的 232。
      for (var slot = 227; slot <= 231; slot++) {
        expect(
          settingsPackageCoversNewSlot(slot, kSettingsLayoutV3SlotCount,
              isFinalNewLayout: false),
          isTrue,
          reason: '232 旧当前包覆盖扩展槽 $slot',
        );
      }
      expect(
        settingsPackageCoversNewSlot(kCustomSourceOrderSettingIndex,
            kSettingsLayoutV3SlotCount,
            isFinalNewLayout: false),
        isFalse,
        reason: '232 旧当前包里没有 108 新追加的 232 槽',
      );
      for (var slot = 227; slot <= 230; slot++) {
        expect(
          settingsPackageCoversNewSlot(slot, kSettingsLayoutV2SlotCount,
              isFinalNewLayout: false),
          isTrue,
          reason: '231 旧当前包覆盖扩展槽 $slot',
        );
      }
      expect(
        settingsPackageCoversNewSlot(kSourceRepositoryUrlSettingIndex,
            kSettingsLayoutV2SlotCount,
            isFinalNewLayout: false),
        isFalse,
        reason: '231 旧当前包里没有 101 新追加的 231 槽',
      );
      // 版本槽 226 与 209 预留恒 false（任何包都不覆盖）。
      expect(
          settingsPackageCoversNewSlot(
              kSettingsLayoutVersionSlot, kSettingsSlotCount),
          isFalse);
      expect(settingsPackageCoversNewSlot(209, kSettingsSlotCount), isFalse);
      expect(settingsPackageCoversNewSlot(227, 186, isFinalNewLayout: false),
          isFalse,
          reason: '旧布局包（≤186）不得覆盖扩展槽');
      // 旧 227 包对「有旧索引来源」的活槽仍按旧语义覆盖（不得整包跳过）。
      expect(
          settingsPackageCoversNewSlot(108, 227, isFinalNewLayout: false),
          isTrue,
          reason: '新 108 来自旧 172，227 项旧包仍有该旧槽');
      expect(
          settingsPackageCoversNewSlot(95, 227, isFinalNewLayout: false), isTrue,
          reason: '前缀 0..94 任何旧包都恒等覆盖');
      // 228..230 等不是已知布局长度，防御性 false。
      for (final badLen in <int>[187, 226, 228, 229, 230]) {
        expect(settingsPackageCoversNewSlot(108, badLen), isFalse,
            reason: '未知长度 $badLen 不得判为覆盖');
      }
    });
  });

  group('布局常量（18 计划 227 / 57 计划 231 / 101 计划 232 / 108 计划 233）', () {
    test('⑧ 233 槽 / 版本槽固定 226 / 当前章 "4" / 历史章 "3"、"2"、"1" 与 "a1"', () {
      expect(kSettingsSlotCount, 233);
      expect(kSettingsLayoutVersionSlot, 226);
      // 108 计划：当前章 = '4'；'3' 是 101 计划的 232 布局、'2' 是 57 计划的
      // 231 布局（都必须升级）；'1' 是 18 计划旧最终章；'a1' 是阶段一历史过渡章。
      expect(kCurrentSettingsLayoutVersion, kSettingsLayoutVersionV4);
      expect(kCurrentSettingsLayoutVersion, '4');
      expect(kSettingsLayoutVersionV1, '1');
      expect(kSettingsLayoutVersionV2, '2');
      expect(kSettingsLayoutVersionV3, '3');
      expect(kSettingsLayoutVersionV4, '4');
      expect(kSettingsLayoutPreviousSlotCount, 227);
      expect(kSettingsLayoutV2SlotCount, 231,
          reason: "231 = 57 计划的上一轮当前布局长度（章 '2'）");
      expect(kSettingsLayoutV3SlotCount, 232,
          reason: "232 = 101 计划的上一轮当前布局长度（章 '3'）");
      expect(kSettingsLayoutVersionIdentity, 'a1');
      expect(kCurrentSettingsLayoutVersion,
          isNot(kSettingsLayoutVersionIdentity),
          reason: '当前章与过渡章必须可区分：同值会让阶段二误把 a1 盘当最终布局跳过');
      expect(kCurrentSettingsLayoutVersion, isNot(kSettingsLayoutVersionV1),
          reason: '当前章必须与旧最终章可区分，否则 227 旧盘会被当当前布局跳过');
      expect(kCurrentSettingsLayoutVersion, isNot(kSettingsLayoutVersionV2),
          reason: '当前章必须与 57 计划章可区分，否则 231 旧盘会被当当前布局跳过');
      expect(kCurrentSettingsLayoutVersion, isNot(kSettingsLayoutVersionV3),
          reason: '当前章必须与 101 计划章可区分，否则 232 旧盘会被当当前布局跳过');
      // 槽位结构：前缀 95 + 重排区 131 + 版本槽 1 + 扩展段 6 = 233。
      expect(kSettingsLayoutPrefixLength, 95);
      expect(kSettingsLayoutVersionSlot - kSettingsLayoutPrefixLength, 131);
      expect(kSettingsSlotCount - kSettingsLayoutVersionSlot - 1, 6);
      // 四个历史长度必须互不相同，否则「长度 + 章」判读会撞车。
      expect(
        {kSettingsLayoutPreviousSlotCount, kSettingsLayoutV2SlotCount,
            kSettingsLayoutV3SlotCount, kSettingsSlotCount}.length,
        4,
      );
    });
  });
}
